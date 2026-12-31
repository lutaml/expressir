# frozen_string_literal: true

module Expressir
  module Eval
    # A writable location (ISO 10303-11 13.3 assignment targets and
    # 9.5.3 VAR procedure parameters): a scope variable, an aggregate
    # element, or an entity instance attribute over a Part 21 record.
    module LValue
      module_function

      def of(node, message: nil)
        case node
        when Model::References::SimpleReference
          Variable.new(node.id)
        when Model::References::IndexReference
          Index.new(node)
        when Model::References::AttributeReference
          Attribute.new(node)
        else
          raise Error, message || "assignment target is not a variable (13.3)"
        end
      end

      # A local variable, parameter or outer-scope variable bound in an
      # Environment. Writing re-applies the declared type of the
      # variable (bounds and named-type identity) and updates the
      # innermost frame that already binds the name (9.5.2: nested
      # procedures modify outer-scope variables).
      class Variable
        attr_reader :name

        def initialize(name)
          @name = name
        end

        def read(env)
          value = env.lookup(@name)
          raise Error, "unbound identifier '#{@name}'" if value.nil?

          value
        end

        def write(value, env)
          declared = env.declared_type(@name)
          if declared
            schema = TypeResolver.schema_of(declared) || env.schema
            value = Expression.apply_declared_type(value, declared, schema)
          end
          env.assign(@name, value, type: declared)
        end
      end

      # An aggregate element (12.6.1): an ARRAY index is offset by its
      # declared lower index; the aggregate's bounds and declared type
      # are preserved through the update.
      class Index
        def initialize(node)
          @node = node
        end

        def read(env)
          Expression.evaluate(@node, env)
        end

        def write(value, env)
          raise Error, "aggregate indexing selects one element (12.6.1)" if @node.index2

          aggregate = Expression.evaluate(@node.ref, env)
          unless aggregate.is_a?(Values::Aggregate)
            raise Error, "indexed assignment requires an aggregate (12.6.1)"
          end

          index = Values.unwrap(Expression.evaluate(@node.index1, env))
          unless index.is_a?(Integer)
            raise Error, "aggregate index shall be an integer (12.6.1)"
          end

          position = index - aggregate.index_offset
          unless position.between?(0, aggregate.elements.size - 1)
            raise Error, "aggregate index #{index} is out of range (12.6.1)"
          end

          elements = aggregate.elements.dup
          elements[position] = value
          updated = Values::Aggregate.of(aggregate.kind, elements,
                                         bounds: aggregate.bounds,
                                         declared_type: aggregate.declared_type)
          LValue.of(@node.ref).write(updated, env)
        end
      end

      # An entity instance attribute (13.3: `p.x := 1.1`). The owning
      # population record is updated in place, so entity argument
      # mutation reaches the caller (9.5.1 NOTE: instances are
      # assigned by reference).
      class Attribute
        def initialize(node)
          @node = node
        end

        def read(env)
          Expression.evaluate(@node, env)
        end

        def write(value, env)
          owner = Expression.evaluate(@node.ref, env)
          unless owner.is_a?(Values::Instance)
            raise Error, "attribute assignment requires an instance (13.3)"
          end

          name = @node.attribute&.id
          record = instance_record(owner, name, env)
          entity = env.entity_for_keyword(record.keyword)
          raise Error, "unknown entity '#{record.keyword}'" unless entity

          index = env.slots_for(entity)[name&.safe_downcase]
          unless index
            raise Error, "attribute '#{name}' is not mapped on " \
                         "'#{record.keyword}'"
          end

          record.params[index] = Expression.to_p21_value(value)
          env
        end

        private

        def instance_record(instance, name, env)
          record = instance.record
          if record.is_a?(Expressir::P21::ComplexRecord)
            record = Expression.simple_record_of(record, name, env)
          end
          raise Error, "attribute '#{name}' is not mapped (13.3)" unless record

          record
        end
      end
    end
  end
end
