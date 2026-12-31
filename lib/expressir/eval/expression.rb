# frozen_string_literal: true

module Expressir
  module Eval
    # Pure expression evaluation (TODO.sota/02 step 1): ISO 10303-11
    # ch.12 over the value model. Instance-aware operations (attribute
    # access on entities, TYPEOF/USEDIN/EXISTS) arrive with step 3 and
    # raise Error here.
    module Expression
      V = Expressir::Eval::Values

      # ISO 10303-11 clause 14 built-in constants. TRUE, FALSE,
      # UNKNOWN and SELF are literals or the current-instance binding;
      # the indeterminate sign `?` is handled here too.
      BUILTIN_CONSTANTS = {
        "CONST_E" => Math::E,
        "PI" => Math::PI,
      }.freeze

      module_function

      def evaluate(node, env)
        case node
        when Model::Literals::Integer then node.value.to_i
        when Model::Literals::Real then node.value.to_f
        when Model::Literals::String then node.value.to_s
        when Model::Literals::Binary
          V::Binary.new(bits: node.value.to_s.delete_prefix("%"))
        when Model::Literals::Logical then logical_literal(node)
        when Model::Expressions::BinaryExpression then evaluate_binary(node, env)
        when Model::Expressions::UnaryExpression then evaluate_unary(node, env)
        when Model::Expressions::Interval then evaluate_interval(node, env)
        when Model::Expressions::AggregateInitializer
          evaluate_aggregate_initializer(node, env)
        when Model::Expressions::QueryExpression then evaluate_query(node, env)
        when Model::Expressions::FunctionCall then evaluate_call(node, env)
        when Model::References::SimpleReference then evaluate_reference(node, env)
        when Model::References::AttributeReference
          evaluate_attribute_reference(node, env)
        when Model::References::IndexReference then evaluate_index(node, env)
        when Model::References::GroupReference then evaluate_group_reference(node, env)
        else
          raise Error, "unsupported expression #{node.class.name}"
        end
      end

      def logical_literal(node)
        case node.value
        when Model::Literals::Logical::TRUE then V::Logical.true_value
        when Model::Literals::Logical::FALSE then V::Logical.false_value
        else V::Logical.unknown
        end
      end

      def evaluate_reference(node, env)
        value = env.lookup(node.id)
        return value unless value.nil?

        constant = env.constant(node.id)
        return constant unless constant.nil?

        key = node.id.to_s.upcase
        return V::INDETERMINATE if key == "?"
        return BUILTIN_CONSTANTS[key] if BUILTIN_CONSTANTS.key?(key)
        raise Error, "SELF requires an instance context" if key == "SELF"

        raise Error, "unbound identifier '#{node.id}'"
      end

      def evaluate_group_reference(node, env)
        base = node.ref
        if base.is_a?(Model::References::SimpleReference) &&
            base.id&.safe_downcase == "self"
          value = env.lookup("self")
          return value if value

          raise Error, "SELF requires an instance context (step 4)"
        end

        raise Error, "instance access requires a population"
      end

      # `color.red` (enumeration members) or `instance.attr`.
      def evaluate_attribute_reference(node, env)
        base = node.ref
        if base.is_a?(Model::References::SimpleReference)
          resolved = env.resolver.type(base.id)
          terminal = resolved && enumeration_declaration(resolved.declaration)
          if terminal
            return V::Enumeration.new(type: terminal.id,
                                      item: node.attribute.id,
                                      declared_type: resolved.declaration)
          end
        end

        owner = evaluate(base, env)
        if owner.is_a?(V::Instance)
          return instance_attribute(owner, node.attribute&.id, env)
        end

        raise Error, "instance attribute access requires a population"
      end

      def instance_attribute(instance, attribute_name, env)
        record = instance.record
        record = simple_record_of(record, attribute_name, env) if
          record.is_a?(Expressir::P21::ComplexRecord)
        unless record
          raise Error, "attribute '#{attribute_name}' is not mapped on " \
                       "#{record.keyword}"
        end

        entity = env.entity_for_keyword(record.keyword)
        raise Error, "unknown entity '#{record.keyword}'" unless entity

        index = env.slots_for(entity)[attribute_name.safe_downcase]
        unless index
          raise Error, "attribute '#{attribute_name}' is not mapped on " \
                       "'#{record.keyword}'"
        end

        attribute = env.attribute_for(entity, attribute_name)
        schema = attribute_schema(attribute, entity, env)
        instance_value(record.params[index], env,
                       type: attribute&.type, schema: schema)
      end

      def attribute_schema(attribute, entity, env)
        TypeResolver.schema_of(attribute) ||
          TypeResolver.schema_of(entity) ||
          env.schema
      end

      # P21 record parameters are plain Ruby data; convert them to the
      # evaluator's value model at the instance boundary. When the
      # declared type is known (attribute or aggregate element
      # declaration, or a typed parameter), it supplies aggregate
      # kind/bounds (8.2, 15.10-15.17, 15.22), enumeration identity and
      # the named-type identity TYPEOF reports (15.25).
      def instance_value(raw, env, type: nil, schema: nil)
        value = raw_instance_value(raw, env)
        type ? apply_declared_type(value, type, schema || env.schema) : value
      end

      def raw_instance_value(raw, env)
        case raw
        when :unset, :derived then V::INDETERMINATE
        when Array
          V::Aggregate.of(:list,
                          raw.map { |item| raw_instance_value(item, env) })
        when String
          if raw.start_with?("#")
            env.instance_for(raw) || raw
          else
            raw
          end
        when Expressir::P21::Enumeration
          V::Enumeration.new(type: nil, item: raw.name)
        when Expressir::P21::Binary
          V::Binary.new(bits: hex_to_bits(raw.hex))
        when Expressir::P21::TypedValue
          typed_value(raw, env)
        else raw
        end
      end

      # A Part 21 typed parameter names the data type explicitly
      # (ISO 10303-21 12.2.6): resolve it and apply it to the value.
      def typed_value(raw, env)
        value = raw_instance_value(raw.value, env)
        resolved = env.resolver.resolve(raw.keyword)
        return value unless resolved

        apply_declared_declaration(value, resolved.declaration, env.schema,
                                   env.resolver)
      end

      # Part 21 binary literals encode four bits per hexadecimal digit.
      def hex_to_bits(hex)
        digits = hex.to_s
        return "" if digits.empty?

        digits.to_i(16).to_s(2).rjust(digits.length * 4, "0")
      end

      # Four bits per hexadecimal digit (Part 21 binary literal).
      def bits_to_hex(bits)
        digits = bits.to_s
        pad = (4 - (digits.length % 4)) % 4
        (("0" * pad) + digits).to_i(2).to_s(16).upcase
      end

      # Evaluator values back to the plain Ruby shape a Part 21 record
      # stores (used when an assignment writes an entity attribute).
      # A simple value's declaration identity is not Part 21 content:
      # it is re-applied from the attribute declaration on read.
      def to_p21_value(value)
        case value
        when V::INDETERMINATE then :unset
        when V::Instance then "##{value.id}"
        when V::Enumeration then Expressir::P21::Enumeration.new(value.item)
        when V::Binary then Expressir::P21::Binary.new(bits_to_hex(value.bits))
        when V::Logical then Expressir::P21::Enumeration.new(logical_item(value))
        when V::Aggregate
          value.elements.map { |element| to_p21_value(element) }
        when V::Simple then to_p21_value(value.value)
        else value
        end
      end

      def logical_item(logical)
        case logical.value
        when V::LOGICAL_TRUE then "T"
        when V::LOGICAL_FALSE then "F"
        else "U"
        end
      end

      def simple_record_of(complex_record, attribute_name, env)
        Array(complex_record.records).find do |record|
          entity = env.entity_for_keyword(record.keyword)
          entity &&
            env.slots_for(entity).key?(attribute_name.safe_downcase)
        end
      end

      # The terminal enumeration type declaration of a defined-type
      # chain, or nil when the chain does not reach an enumeration
      # data type (8.4.1).
      def enumeration_declaration(declaration)
        seen = {}.compare_by_identity
        current = declaration
        while current.is_a?(Model::Declarations::Type) && !seen[current]
          seen[current] = true
          underlying = current.underlying_type
          return current if underlying.is_a?(Model::DataTypes::Enumeration)
          return nil unless underlying.is_a?(Model::References::SimpleReference)

          owner = TypeResolver.schema_of(current)
          return nil unless owner

          resolved = TypeResolver.new(owner).resolve(underlying.id)
          return nil unless resolved&.declaration.is_a?(Model::Declarations::Type)

          current = resolved.declaration
        end
        nil
      end

      def evaluate_aggregate_initializer(node, env)
        V::Aggregate.of(:list, Array(node.items).map do |item|
          evaluate(item.respond_to?(:expression) ? item.expression : item, env)
        end)
      end

      # ---- declared type application (8.2, 15.10-15.17, 15.22, 15.25) ----

      # Applies a declared data type to a value at a binding boundary
      # (attribute read, local variable initialization or assignment,
      # function result). An aggregate takes the declared aggregation
      # kind, declared bounds and named-type identity; an enumeration
      # takes the declared enumeration type; an instance reference
      # takes the declared entity / select / defined type for TYPEOF.
      def apply_declared_type(value, type_node, schema, resolver = nil)
        return value if type_node.nil? || schema.nil? || value.nil?
        return value if value.equal?(V::INDETERMINATE)

        resolver ||= TypeResolver.new(schema)
        if type_node.is_a?(Model::References::SimpleReference)
          resolved = resolver.resolve(type_node.id)
          return value unless resolved

          apply_declared_declaration(value, resolved.declaration, schema,
                                     resolver)
        else
          apply_type_node(value, type_node, schema, nil, resolver, [])
        end
      end

      def apply_declared_declaration(value, declaration, schema, resolver,
                                     head: nil)
        apply_resolved_declaration(value, declaration, schema, head, resolver,
                                   [])
      end

      def apply_resolved_declaration(value, declaration, schema, head,
                                     resolver, seen)
        case declaration
        when Model::Declarations::Type
          return value if seen.include?(declaration.object_id)

          owner = TypeResolver.schema_of(declaration) || schema
          apply_type_node(value, declaration.underlying_type, owner,
                          head || declaration,
                          resolver_for_schema(owner, resolver),
                          seen + [declaration.object_id])
        when Model::Declarations::Entity
          attach_declared_instance(value, head || declaration)
        else
          value
        end
      end

      def apply_type_node(value, type_node, schema, head, resolver, seen)
        return value if type_node.nil? || value.nil?
        return value if value.equal?(V::INDETERMINATE)

        case type_node
        when Model::References::SimpleReference
          resolved = resolver.resolve(type_node.id)
          return value unless resolved

          apply_resolved_declaration(value, resolved.declaration, schema, head,
                                     resolver, seen)
        when Model::DataTypes::Array
          apply_aggregate_type(value, :array, type_node, schema, head, resolver)
        when Model::DataTypes::List
          apply_aggregate_type(value, :list, type_node, schema, head, resolver)
        when Model::DataTypes::Set
          apply_aggregate_type(value, :set, type_node, schema, head, resolver)
        when Model::DataTypes::Bag
          apply_aggregate_type(value, :bag, type_node, schema, head, resolver)
        when Model::DataTypes::Aggregate
          apply_general_aggregate_type(value, type_node, schema, resolver)
        when Model::DataTypes::Integer, Model::DataTypes::Real,
             Model::DataTypes::Number, Model::DataTypes::String
          attach_simple_type(value, head, simple_kind(type_node))
        when Model::DataTypes::Binary
          attach_binary_type(value, head)
        when Model::DataTypes::Boolean, Model::DataTypes::Logical
          coerce_logical(value, head)
        when Model::DataTypes::Enumeration
          attach_declared_enumeration(value, head)
        when Model::DataTypes::Select
          apply_select_type(value, head)
        else
          value
        end
      end

      # 15.25: simple values carry their declared type. A named defined
      # type over a simple type supplies declaration identity; a declared
      # simple type also records its own simple kind when it differs
      # from the value's kind (assignment compatibility widens INTEGER
      # to REAL/NUMBER, 12.11). Plain simple declarations matching the
      # value kind leave the Ruby native untouched.
      def simple_kind(node)
        case node
        when Model::DataTypes::Integer then :integer
        when Model::DataTypes::Real then :real
        when Model::DataTypes::Number then :number
        when Model::DataTypes::String then :string
        end
      end

      def simple_value_kind(value)
        case value
        when Integer then :integer
        when Float then :real
        when String then :string
        end
      end

      # Assignment compatibility of the value's simple kind with the
      # declared simple kind (12.11): INTEGER is compatible with REAL
      # and NUMBER, REAL with NUMBER.
      def simple_accepts?(declared_kind, value_kind)
        return false if declared_kind.nil? || value_kind.nil?
        return true if declared_kind == value_kind
        return true if value_kind == :integer && %i[real number].include?(declared_kind)
        return true if value_kind == :real && declared_kind == :number

        false
      end

      def attach_simple_type(value, declaration, declared_kind)
        raw = V.unwrap(value)
        runtime = simple_value_kind(raw)
        return value unless runtime

        leaf = nil
        if simple_accepts?(declared_kind, runtime) && declared_kind != runtime
          leaf = declared_kind
        end
        if declaration.nil? && leaf.nil?
          return value.is_a?(V::Simple) ? raw : value
        end

        V::Simple.of(raw, declaration, leaf)
      end

      def attach_binary_type(value, declaration)
        return value unless value.is_a?(V::Binary)
        return value if declaration.nil? && value.declared_type.nil?

        V::Binary.new(bits: value.bits, declared_type: declaration)
      end

      def resolver_for_schema(schema, fallback)
        return fallback if fallback&.schema.equal?(schema)

        TypeResolver.new(schema)
      end

      def apply_aggregate_type(value, kind, type_node, schema, head, resolver)
        return value unless value.is_a?(V::Aggregate)

        bounds = aggregate_bounds(type_node, schema)
        base_type = type_node.base_type
        elements = value.elements.map do |element|
          base_type ? apply_type_node(element, base_type, schema, nil, resolver, []) : element
        end
        V::Aggregate.of(kind, elements, bounds: bounds, declared_type: head)
      end

      # AGGREGATE OF (general aggregation type, 8.2.5): no declared
      # bounds of its own; the element base type still applies.
      def apply_general_aggregate_type(value, type_node, schema, resolver)
        return value unless value.is_a?(V::Aggregate)

        base_type = type_node.base_type
        elements = value.elements.map do |element|
          base_type ? apply_type_node(element, base_type, schema, nil, resolver, []) : element
        end
        V::Aggregate.of(value.kind, elements,
                        bounds: value.bounds, declared_type: value.declared_type)
      end

      def apply_select_type(value, head)
        case value
        when V::Instance then attach_declared_instance(value, head)
        when V::Enumeration then attach_declared_enumeration(value, head)
        when V::Aggregate
          return value if head.nil?

          V::Aggregate.of(value.kind, value.elements,
                          bounds: value.bounds, declared_type: head)
        else
          attach_select_simple(value, head)
        end
      end

      # A simple value selected by a SELECT type carries the SELECT
      # declaration; TYPEOF expands the members actually instantiated
      # by the value (15.25).
      def attach_select_simple(value, declaration)
        return value if declaration.nil?

        raw = V.unwrap(value)
        case raw
        when Integer, Float, String
          V::Simple.of(raw, declaration, nil)
        when V::Binary
          V::Binary.new(bits: raw.bits, declared_type: declaration)
        when V::Logical
          V::Logical.new(value: raw.value, declared_type: declaration)
        else value
        end
      end

      def attach_declared_instance(value, declaration)
        return value unless value.is_a?(V::Instance) && declaration

        V::Instance.new(id: value.id, record: value.record,
                        declared_type: declaration)
      end

      def attach_declared_enumeration(value, declaration)
        return value unless value.is_a?(V::Enumeration)
        return value unless declaration.is_a?(Model::Declarations::Type)

        type = value.type
        if type.nil? &&
            declaration.underlying_type.is_a?(Model::DataTypes::Enumeration)
          type = declaration.id
        end
        V::Enumeration.new(type: type, item: value.item,
                           declared_type: declaration)
      end

      # 8.1.5/8.1.4 logical literals use .T./.F./.U., which the Part 21
      # reader produces as enumeration-like tokens; map them when the
      # declared attribute type is BOOLEAN or LOGICAL. A named type
      # over BOOLEAN/LOGICAL carries its declaration identity (15.25).
      def coerce_logical(value, declaration = nil)
        logical = if value.is_a?(V::Logical)
                    value
                  elsif value.is_a?(V::Enumeration)
                    logical_from_item(value)
                  end
        return value unless logical.is_a?(V::Logical)
        return logical if declaration.nil? && logical.declared_type.nil?

        V::Logical.new(value: logical.value, declared_type: declaration)
      end

      def logical_from_item(value)
        case value.item.to_s.upcase
        when "T" then V::Logical.true_value
        when "F" then V::Logical.false_value
        when "U" then V::Logical.unknown
        else value
        end
      end

      # ---- declared type of a target expression (13.2/13.3) ----

      # The declared type node behind an alias target expression
      # (`general_ref {qualifier}`, 13.2), so the implicitly declared
      # alias variable is appropriately typed (it re-applies its bounds
      # and named-type identity when assigned). Returns
      # [type_node, schema], or nil when the target has no declared
      # type node available.
      def declared_type_of(node, env)
        case node
        when Model::References::SimpleReference
          simple_declared_type(node, env)
        when Model::References::AttributeReference
          attribute_declared_type(node, env)
        when Model::References::IndexReference
          index_declared_type(node, env)
        end
      end

      def simple_declared_type(node, env)
        type = env.declared_type(node.id)
        return nil unless type

        [type, TypeResolver.schema_of(type) || env.schema]
      end

      def attribute_declared_type(node, env)
        owner = evaluate(node.ref, env)
        return nil unless owner.is_a?(V::Instance)

        record = owner.record
        record = simple_record_of(record, node.attribute&.id, env) if
          record.is_a?(Expressir::P21::ComplexRecord)
        return nil unless record

        entity = env.entity_for_keyword(record.keyword)
        return nil unless entity

        attribute = env.attribute_for(entity, node.attribute&.id)
        return nil unless attribute&.type

        schema = attribute_schema(attribute, entity, env)
        [attribute.type, TypeResolver.schema_of(attribute.type) || schema]
      end

      def index_declared_type(node, env)
        base = declared_type_of(node.ref, env)
        return nil unless base

        element_type = aggregate_element_type(base[0], base[1])
        return nil unless element_type

        schema = TypeResolver.schema_of(element_type) ||
          TypeResolver.schema_of(base[0]) || base[1]
        [element_type, schema]
      end

      # The element base type of an aggregate type node: follows
      # defined-type chains (8.3.1) to the aggregation data type.
      def aggregate_element_type(type_node, schema, seen = [])
        current = type_node
        resolver = TypeResolver.new(schema)
        loop do
          return nil if current.nil? || seen.include?(current.object_id)

          seen += [current.object_id]
          case current
          when Model::DataTypes::Array, Model::DataTypes::List,
               Model::DataTypes::Set, Model::DataTypes::Bag,
               Model::DataTypes::Aggregate
            return current.base_type
          when Model::References::SimpleReference
            resolved = resolver.resolve(current.id)
            unless resolved&.declaration.is_a?(Model::Declarations::Type)
              return nil
            end

            declaration = resolved.declaration
            owner = TypeResolver.schema_of(declaration) || schema
            resolver = TypeResolver.new(owner) unless owner.equal?(resolver.schema)
            current = declaration.underlying_type
          else
            return nil
          end
        end
      end

      # Declared bounds of an aggregate data type (8.2.1-8.2.4): for
      # an ARRAY the lower and upper index; for LIST/SET/BAG the lower
      # and upper element count, with an omitted lower bound treated
      # as 0 and `?` (or an omitted upper bound) as unbounded (nil).
      def aggregate_bounds(type_node, schema)
        return nil unless type_node.respond_to?(:bound1) &&
          type_node.respond_to?(:bound2)

        low = bound_integer(type_node.bound1, schema)
        high = bound_integer(type_node.bound2, schema)
        return nil if low.nil? && high.nil? &&
          type_node.is_a?(Model::DataTypes::Array)

        low = 0 if low.nil? && type_node.bound1.nil?
        V::Bounds.new(low: low, high: high)
      end

      def bound_integer(node, schema)
        return nil if node.nil?

        value = V.unwrap(evaluate(node, Environment.new(schema: schema)))
        value.is_a?(Integer) ? value : nil
      rescue Error
        nil
      end

      def evaluate_index(node, env)
        base = evaluate(node.ref, env)
        index1 = V.unwrap(evaluate(node.index1, env))
        index2 = node.index2 ? V.unwrap(evaluate(node.index2, env)) : nil
        return V::INDETERMINATE if indeterminate?(base, index1, index2)

        base = V.unwrap(base)
        case base
        when String then string_slice(base, index1, index2)
        when V::Binary then V::Binary.new(bits: string_slice(base.bits, index1, index2))
        when V::Aggregate
          raise Error, "aggregate indexing selects one element (12.6.1)" if index2

          aggregate_element(base, index1)
        else
          raise Error, "cannot index #{describe(base)}"
        end
      end

      # 12.6.1: the index shall be an integer within LOINDEX..HIINDEX;
      # otherwise indeterminate is returned. ARRAY indices run from the
      # declared lower index (12.6.1, 8.2.1).
      def aggregate_element(aggregate, index)
        index = V.unwrap(index)
        unless index.is_a?(Integer)
          raise Error, "aggregate index shall be an integer (12.6.1)"
        end

        low, high = aggregate_index_range(aggregate)
        return V::INDETERMINATE unless index.between?(low, high)

        position = index - aggregate.index_offset
        return V::INDETERMINATE unless position.between?(0, aggregate.elements.size - 1)

        aggregate.elements[position]
      end

      def aggregate_index_range(aggregate)
        if aggregate.kind == :array
          bounds = aggregate.bounds
          low = bounds&.low || 1
          high = bounds&.high || (low + aggregate.elements.size - 1)
          [low, high]
        else
          [1, aggregate.elements.size]
        end
      end

      def string_slice(value, index1, index2)
        return value[index1 - 1] unless index2

        value[index1 - 1, index2 - index1 + 1] || ""
      end

      def evaluate_query(node, env)
        source = evaluate(node.aggregate_source, env)
        unless source.is_a?(V::Aggregate)
          raise Error, "QUERY source shall be an aggregate (12.6.7)"
        end

        kept = source.elements.select do |element|
          inner = env.push({ node.id.safe_downcase => element })
          logical?(evaluate(node.expression, inner))
        end
        V::Aggregate.of(source.kind, kept)
      end

      def evaluate_call(node, env)
        callee = node.function
        name = callee.is_a?(Model::References::SimpleReference) ? callee.id : nil
        raise Error, "unsupported call target #{callee.class.name}" unless name

        arguments = Array(node.parameters).map { |arg| evaluate(arg, env) }
        env.interpreter.call(name, arguments)
      end

      def evaluate_unary(node, env)
        operand = evaluate(node.operand, env)
        return negate(as_logical(operand)) if node.operator == "NOT"
        return V::INDETERMINATE if indeterminate?(operand)

        case node.operator
        when "PLUS" then to_number!(operand)
        when "MINUS" then -to_number!(operand)
        end
      end

      def evaluate_interval(node, env)
        left = relational(evaluate(node.low, env), node.operator1,
                          evaluate(node.item, env))
        right = relational(evaluate(node.item, env), node.operator2,
                           evaluate(node.high, env))
        evaluate_logical("AND", left, right)
      end

      LOGICAL_OPS = %w[AND OR XOR].freeze

      def evaluate_binary(node, env)
        operator = node.operator
        left = evaluate(node.operand1, env)
        right = evaluate(node.operand2, env)
        if LOGICAL_OPS.include?(operator)
          return evaluate_logical(operator, left, right)
        end

        return V::Logical.unknown if indeterminate?(left, right)

        case operator
        when "ADDITION" then evaluate_addition(left, right)
        when "SUBTRACTION" then evaluate_difference(left, right)
        when "MULTIPLICATION" then evaluate_intersection(left, right)
        when "REAL_DIVISION" then to_number!(left).to_f / to_number!(right)
        when "INTEGER_DIVISION", "MODULO" then evaluate_div_mod(operator, left, right)
        when "EXPONENTIATION" then to_number!(left)**to_number!(right)
        when "COMBINE"
          raise Error, "complex entity construction requires instances (step 3)"
        else
          evaluate_relational(operator, left, right)
        end
      end

      def evaluate_div_mod(operator, left, right)
        first = truncate(left)
        second = truncate(right)
        operator == "INTEGER_DIVISION" ? first / second : first % second
      end

      # ---- arithmetic (12.1) ----

      def numeric_pair?(left, right)
        left = V.unwrap(left)
        right = V.unwrap(right)
        left.is_a?(Numeric) && right.is_a?(Numeric)
      end

      def string_pair?(left, right)
        left = V.unwrap(left)
        right = V.unwrap(right)
        left.is_a?(String) && right.is_a?(String)
      end

      def binary_pair?(left, right)
        left.is_a?(V::Binary) && right.is_a?(V::Binary)
      end

      def aggregate_pair?(left, right)
        left.is_a?(V::Aggregate) && right.is_a?(V::Aggregate)
      end

      def arithmetic(left, right, operator)
        result = to_number!(left).send(operator, to_number!(right))
        both_integer?(left, right) ? result : result.to_f
      end

      def truncate(value)
        value = V.unwrap(value)
        value.is_a?(Integer) ? value : to_number!(value).to_f.truncate
      end

      def to_number!(value)
        value = V.unwrap(value)
        return value if value.is_a?(Numeric)

        raise Error, "expected a numeric operand, got #{describe(value)}"
      end

      def integer?(value)
        V.unwrap(value).is_a?(Integer)
      end

      def both_integer?(left, right)
        integer?(left) && integer?(right)
      end

      def evaluate_addition(left, right)
        return arithmetic(left, right, :+) if numeric_pair?(left, right)
        return V.unwrap(left) + V.unwrap(right) if string_pair?(left, right)
        return V::Binary.new(bits: left.bits + right.bits) if binary_pair?(left, right)
        return union(left, right) if left.is_a?(V::Aggregate) || right.is_a?(V::Aggregate)

        raise Error,
              "addition requires numeric, string, binary or aggregate " \
              "operands (12.1, 12.3.2, 12.5.2, 12.6)"
      end

      def evaluate_difference(left, right)
        return arithmetic(left, right, :-) if numeric_pair?(left, right)
        if left.is_a?(V::Aggregate) || right.is_a?(V::Aggregate)
          return aggregate_difference(left, right)
        end

        raise Error,
              "difference requires numeric or aggregate operands (12.1, 12.6)"
      end

      def evaluate_intersection(left, right)
        return arithmetic(left, right, :*) if numeric_pair?(left, right)
        return aggregate_intersection(left, right) if aggregate_pair?(left, right)

        raise Error,
              "intersection requires numeric or aggregate operands (12.1, 12.6)"
      end

      # ---- logical operators (12.4) ----

      # 12.4 three-valued logic: false AND unknown is false, true OR
      # unknown is true; XOR with unknown is unknown. An indeterminate
      # (?) operand is treated as the logical value unknown.
      def evaluate_logical(operator, left, right)
        left = as_logical(left).value
        right = as_logical(right).value
        case operator
        when "AND"
          return V::Logical.false_value if [left, right].include?(V::LOGICAL_FALSE)
          return V::Logical.true_value if left == V::LOGICAL_TRUE && right == V::LOGICAL_TRUE

          V::Logical.unknown
        when "OR"
          return V::Logical.true_value if [left, right].include?(V::LOGICAL_TRUE)
          return V::Logical.false_value if left == V::LOGICAL_FALSE && right == V::LOGICAL_FALSE

          V::Logical.unknown
        else # XOR
          return V::Logical.unknown if [left, right].include?(V::LOGICAL_UNKNOWN)

          left == right ? V::Logical.false_value : V::Logical.true_value
        end
      end

      def as_logical(value)
        return V::Logical.unknown if value.equal?(V::INDETERMINATE)
        return value if value.is_a?(V::Logical)

        raise Error, "logical operator requires logical operands (12.4)"
      end

      def logical?(value)
        value.is_a?(V::Logical) && value.value == V::LOGICAL_TRUE
      end

      # ---- relational (12.2) ----

      def evaluate_relational(operator, left, right)
        case operator
        when "IN" then evaluate_in(left, right)
        when "LIKE" then evaluate_like(left, right)
        when "INSTANCE_EQUAL", "INSTANCE_NOT_EQUAL"
          raise Error, "instance comparison requires instances (step 3)"
        else
          result = relational(left, relational_operator(operator), right)
          operator == "NOT_EQUAL" ? negate(result) : result
        end
      end

      def evaluate_like(left, right)
        hit = like_match?(left, right)
        V::Logical.new(value: hit ? V::LOGICAL_TRUE : V::LOGICAL_FALSE)
      end

      def evaluate_in(element, aggregate)
        return V::Logical.unknown if indeterminate?(element, aggregate)
        unless aggregate.is_a?(V::Aggregate)
          raise Error, "membership requires an aggregate right operand (12.2.3)"
        end

        return V::Logical.true_value if aggregate.elements.any? { |e| values_equal?(element, e) }

        hole = aggregate.elements.any? { |e| indeterminate?(e) }
        V::Logical.new(value: hole ? V::LOGICAL_UNKNOWN : V::LOGICAL_FALSE)
      end

      def relational_operator(operator)
        { "EQUAL" => :"=", "NOT_EQUAL" => :"=", "LESS_THAN" => :<,
          "LESS_THAN_OR_EQUAL" => :"<=", "GREATER_THAN" => :>,
          "GREATER_THAN_OR_EQUAL" => :">=" }.fetch(operator)
      end

      def relational(left, operator, right)
        return V::Logical.unknown if indeterminate?(left, right)

        ordering = order(left, right)
        result = case operator
                 when :"=" then ordering.zero?
                 when :< then ordering.negative?
                 when :"<=" then ordering <= 0
                 when :> then ordering.positive?
                 when :">=" then ordering >= 0
                 end
        V::Logical.new(value: result ? V::LOGICAL_TRUE : V::LOGICAL_FALSE)
      end

      def negate(logical)
        case logical.value
        when V::LOGICAL_TRUE then V::Logical.false_value
        when V::LOGICAL_FALSE then V::Logical.true_value
        else V::Logical.unknown
        end
      end

      # 12.2.1 orderings: numeric, string (code point), binary (bit),
      # logical (false < unknown < true), enumeration (item name;
      # declaration position is the caller's refinement).
      def order(left, right)
        left = V.unwrap(left)
        right = V.unwrap(right)
        return left <=> right if left.is_a?(Numeric) && right.is_a?(Numeric)
        return left <=> right if left.is_a?(String) && right.is_a?(String)
        return left.bits <=> right.bits if left.is_a?(V::Binary) && right.is_a?(V::Binary)
        return logical_order(left) <=> logical_order(right) if
          left.is_a?(V::Logical) && right.is_a?(V::Logical)
        return left.item <=> right.item if
          left.is_a?(V::Enumeration) && right.is_a?(V::Enumeration)

        raise Error, "cannot compare #{describe(left)} with #{describe(right)}"
      end

      LOGICAL_ORDER = {
        V::LOGICAL_FALSE => 0,
        V::LOGICAL_UNKNOWN => 1,
        V::LOGICAL_TRUE => 2,
      }.freeze

      def logical_order(logical)
        LOGICAL_ORDER.fetch(logical.value)
      end

      # ---- LIKE (12.2.5, table 11) ----

      def like_match?(target, pattern)
        target = V.unwrap(target)
        pattern = V.unwrap(pattern)
        unless target.is_a?(String) && pattern.is_a?(String)
          raise Error, "like requires string operands (12.2.5)"
        end

        match_sequence?(target, pattern.chars, 0)
      end

      def match_sequence?(target, pattern, offset)
        return offset == target.length if pattern.empty?

        char = pattern[0]
        rest = pattern[1..]
        case char
        when "\\" then match_escaped?(target, rest, offset)
        when "*" then match_star?(target, rest, offset)
        when "&" then match_sequence?(target, rest, target.length)
        when "$" then match_dollar?(target, rest, offset)
        when "!" then match_negation?(target, rest, offset)
        else
          match_single?(target, rest, offset) { |tc| char_matches?(char, tc) }
        end
      end

      def match_escaped?(target, rest, offset)
        char = rest[0]
        return false if char.nil?

        match_single?(target, rest[1..], offset) { |tc| tc == char }
      end

      def match_star?(target, rest, offset)
        (offset..target.length).any? do |split|
          match_sequence?(target, rest, split)
        end
      end

      def match_dollar?(target, rest, offset)
        index = target.index(" ", offset) || target.length
        prefix = target[offset...index] || ""
        remaining = target[index..] || ""
        match_sequence?(prefix, rest, 0) && match_sequence?(remaining, [], 0)
      end

      def match_negation?(target, rest, offset)
        negated = rest[0]
        return false if negated.nil? || offset >= target.length

        target_char = target[offset]
        matches = case negated
                  when "@" then target_char.match?(/[[:alpha:]]/)
                  when "^" then target_char.match?(/[[:upper:]]/)
                  when "#" then target_char.match?(/[[:digit:]]/)
                  when "?" then true
                  else target_char == negated
                  end
        return false if matches

        match_sequence?(target, rest[1..], offset + 1)
      end

      def match_single?(target, rest, offset)
        return false if offset >= target.length

        yield(target[offset]) && match_sequence?(target, rest, offset + 1)
      end

      def char_matches?(pattern_char, target_char)
        case pattern_char
        when "@" then target_char.match?(/[[:alpha:]]/)
        when "^" then target_char.match?(/[[:upper:]]/)
        when "#" then target_char.match?(/[[:digit:]]/)
        when "?" then true
        else pattern_char == target_char
        end
      end

      # ---- aggregates (12.6, tables 16-18) ----

      # Table 17: union results take the promoted kind (bag absorbs
      # everything; set over set/element; list over list/element).
      def union(left, right)
        left_agg = left.is_a?(V::Aggregate) ? left : nil
        right_agg = right.is_a?(V::Aggregate) ? right : nil
        kind = union_kind(left_agg&.kind, right_agg&.kind)
        elements = (left_agg&.elements || [left]) +
          (right_agg&.elements || [right])
        V::Aggregate.of(kind, dedup_if_set(kind, elements))
      end

      def union_kind(left_kind, right_kind)
        return :bag if [left_kind, right_kind].include?(:bag)
        return :set if [left_kind, right_kind].include?(:set)

        :list
      end

      def dedup_if_set(kind, elements)
        return elements unless kind == :set

        seen = []
        elements.reject do |element|
          duplicate = seen.any? { |s| values_equal?(s, element) }
          seen << element
          duplicate
        end
      end

      # Tables 18: difference covers bag and set operands; the right
      # operand may be an element singleton. The result keeps the left
      # operand's kind.
      def aggregate_difference(left, right)
        kind = left.is_a?(V::Aggregate) ? left.kind : right.kind
        unless %i[bag set].include?(kind)
          raise Error,
                "difference requires bag or set operands (12.6, table 18)"
        end

        left_elements = left.is_a?(V::Aggregate) ? left.elements : [left]
        right_elements = right.is_a?(V::Aggregate) ? right.elements : [right]
        remaining = left_elements.reject do |element|
          right_elements.any? { |r| values_equal?(r, element) }
        end
        V::Aggregate.of(kind, remaining)
      end

      # Table 16: intersection covers bag and set operands only;
      # bag∩bag → bag, anything else → set.
      def aggregate_intersection(left, right)
        unless aggregate_pair?(left, right) &&
            %i[bag set].include?(left.kind) &&
            %i[bag set].include?(right.kind)
          raise Error,
                "intersection requires bag or set operands (12.6, table 16)"
        end

        kind = left.kind == :bag && right.kind == :bag ? :bag : :set
        kept = left.elements.select do |element|
          right.elements.any? { |r| values_equal?(r, element) }
        end
        V::Aggregate.of(kind, dedup_if_set(kind, kept))
      end

      def values_equal?(one, other)
        one = V.unwrap(one)
        other = V.unwrap(other)
        return true if one.equal?(other)
        return false if one.class != other.class

        case one
        when V::Enumeration then one.item == other.item
        when V::Logical then one.value == other.value
        when V::Binary then one.bits == other.bits
        when V::Aggregate
          one.elements.size == other.elements.size &&
            one.elements.zip(other.elements).all? { |x, y| values_equal?(x, y) }
        else one == other
        end
      end

      # ---- indeterminate propagation ----

      def indeterminate?(*values)
        values.any? { |value| value.equal?(V::INDETERMINATE) }
      end

      def describe(value)
        return describe(value.value) if value.is_a?(V::Simple)

        case value
        when V::Logical then "LOGICAL"
        when V::Enumeration then "ENUMERATION"
        when V::Binary then "BINARY"
        when V::Aggregate then "aggregate"
        when String then "string"
        when Numeric then "number"
        else value.equal?(V::INDETERMINATE) ? "?" : value.class.name
        end
      end
    end
  end
end
