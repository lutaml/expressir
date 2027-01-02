require "pathname"

module Expressir
  module Model
    # Base model element
    class ModelElement < Lutaml::Model::Serializable
      # ---- Collection-attributes macro (TODO.bugs/12) ----
      #
      # Each model class declares which attributes hold child collections
      # via `collection_attributes :foo, :bar, ...`. The declarations
      # auto-register into the global registry, eliminating the need for
      # a hand-maintained hash in NodePositionIndex.

      # Per-Ractor registry storage, seeded on workers from the latest
      # shareable snapshot published by the main Ractor.
      COLLECTION_REGISTRY_SLOT = :__expressir_model_collection_registry__
      COLLECTION_SNAPSHOT_SLOT = :__expressir_model_collection_registry_snapshot__
      CHILD_ATTRIBUTES_REGISTRY_SLOT = :__expressir_model_child_attributes_registry__
      CHILD_ATTRIBUTES_SNAPSHOT_SLOT = :__expressir_model_child_attributes_registry_snapshot__

      # Returns the registry: class → array of attr symbols.
      def self.collection_registry
        Expressir::Context.local_seeded(
          COLLECTION_REGISTRY_SLOT, COLLECTION_SNAPSHOT_SLOT, {}
        )
      end

      # Publish the collection registry as global read-only content.
      def self.publish_collection_registry!
        Expressir::Context.publish_global(
          COLLECTION_SNAPSHOT_SLOT, collection_registry
        )
      end

      # Returns the collection attributes declared on this class (empty
      # if none declared).
      def self.collection_attributes_list
        @collection_attributes || []
      end

      # Declare which attributes on this model class hold child collections
      # that should be traversed by tree-walkers (NodePositionIndex,
      # RemarkAttacher, ScopeResolver). Also registers this class in the
      # global collection registry so NodePositionIndex can derive its
      # COLLECTION_REGISTRY from the model instead of duplicating it.
      def self.collection_attributes(*attrs)
        attrs = Expressir::Context.shareable_value(attrs.freeze)
        @collection_attributes = attrs
        collection_registry[self] = attrs
        publish_collection_registry!
        attrs
      end

      # ---- End collection-attributes macro ----

      # ---- Child-attributes macro (TODO.bugs/15) ----
      #
      # Similar to collection_attributes, but for single-value ModelElement
      # children (non-collection attributes that hold a ModelElement, like
      # BinaryExpression#operand1). Used by RemarkAttacher for query
      # traversal so the EXPRESSION_CHILDREN hash lives on the model.

      # Returns the registry: class → array of attr symbols.
      def self.child_attributes_registry
        Expressir::Context.local_seeded(
          CHILD_ATTRIBUTES_REGISTRY_SLOT, CHILD_ATTRIBUTES_SNAPSHOT_SLOT, {}
        )
      end

      # Publish the child-attributes registry as global read-only content.
      def self.publish_child_attributes_registry!
        Expressir::Context.publish_global(
          CHILD_ATTRIBUTES_SNAPSHOT_SLOT, child_attributes_registry
        )
      end

      # Returns the child attributes declared on this class (empty if none).
      def self.child_attributes_list
        @child_attributes || []
      end

      # Declare which attributes on this model class hold single-value
      # ModelElement children that should be traversed by the remark
      # attacher's query-search.
      def self.child_attributes(*attrs)
        attrs = Expressir::Context.shareable_value(attrs.freeze)
        @child_attributes = attrs
        child_attributes_registry[self] = attrs
        publish_child_attributes_registry!
        attrs
      end

      # ---- End child-attributes macro ----

      # Per-Ractor cache of the per-class traversal attribute lists.
      def self.traversal_attributes_cache
        Expressir::Context.local(:__expressir_traversal_attributes__) { {} }
      end

      # Attribute symbols whose value can hold ModelElement children (a
      # single model element or a collection of them), in declaration
      # order. Cached per class in the Ractor-local context: the
      # structural walkers descend only into these, so scalar and
      # RemarkInfo attributes — most declared attributes of a node —
      # are never read on a walk (issue #985). The type test reads the
      # declared type (`unresolved_type` is a Class for every
      # model-typed attribute in this model); it never resolves a type
      # name, so it is safe in worker Ractors.
      def self.traversal_attributes(cache = nil)
        cache ||= traversal_attributes_cache
        cache[self] ||= attributes.each_with_object([]) do |(name, attr), list|
          next if SKIP_ATTRIBUTES.include?(name)

          type = attr.unresolved_type
          list << name if type.is_a?(Class) && type <= ModelElement
        end.freeze
      end

      # ---- Wire hydration fast path (issue #985) ----
      #
      # The core hydrator builds every node bottom-up and hands the
      # already-built attribute values to `instantiate`. lutaml's
      # generic `instantiate` walks every declared attribute of every
      # node through its absent-attribute/default machinery and runs
      # the constructor branch (walk-seed defaults, #initialize, dense
      # reset) — measured ~92% of the warm-load CPU on the SRL compiled
      # set. This override reaches the same end state (attribute
      # values, defaults, using_default? marks, to_hash output,
      # unknown-key errors) through the sparse deserialization seed and
      # the compiled parsed writers (`__assign_parsed_<name>=`), and
      # delegates the absent-attribute defaults it does seed to
      # lutaml's own seed_absent_attribute.
      #
      # Non-default registers, and classes with a constructor of their
      # own or an attribute shape this path does not handle, fall back
      # to lutaml's implementation.
      #
      # Issue #1023: the attribute pass is compiled per class into one
      # instance method (sparse state seed, compiled writer stores,
      # using-default bit marks) and the using-default marks live in one
      # immediate Integer bitmask instead of a per-node Hash.
      HydrationPlan = Struct.new(:hydrate_method, :writers, :declared_names,
                                 :defaults, :register_id,
                                 :accepts_nil_register) # :nodoc:
      WIRE_HYDRATE_METHOD = :__expressir_wire_hydrate__
      IDENTIFIER_NAME = /\A[a-zA-Z_][a-zA-Z0-9_]*\z/
      RUBY_KEYWORDS = %w[
        alias and begin break case class def defined do else elsif end
        ensure false for if in module next nil not or redo rescue retry
        return self super then true undef unless until when while yield
        __FILE__ __LINE__ __ENCODING__ BEGIN END
      ].freeze
      RESERVED_IVARS = %i[
        using_default lutaml_register lutaml_sparse_state
        __mutated_after_parse__ order_tracking __order_tracking__
        __lutaml_default_owner__ __lutaml_default_attribute_name__
      ].freeze

      class << self
        def instantiate(attrs = {}, register = nil)
          plan = @wire_hydration_plan
          unless plan &&
              ((register.nil? && plan.accepts_nil_register) ||
               register == :default || register == "default")
            register_id = extract_register_id(register)
            return super unless register_id == :default

            plan = wire_hydration_plan(register_id)
            return super if plan.nil?
          end

          instance = allocate
          hydrate_method = plan.hydrate_method
          given =
            if hydrate_method
              instance.public_send(hydrate_method, attrs)
            else
              instance.finalize_deserialization(plan.register_id)
              hydrate_wire_attributes(instance, attrs, plan)
            end
          return super if given.nil?

          seeded_defaults = false
          plan.defaults.each do |name, name_str, writer, raw_reader|
            next if attrs.key?(name) || attrs.key?(name_str)

            attr = attributes(plan.register_id)[name]
            instance.seed_absent_attribute(name, attr, plan.register_id,
                                           writer, raw_reader)
            seeded_defaults = true
          end

          if given < attrs.size
            reserved = (attrs.key?(:lutaml_register) ? 1 : 0) +
              (attrs.key?("lutaml_register") ? 1 : 0)
            if given + reserved < attrs.size
              unknown = attrs.keys.find { |k| !plan.declared_names[k] }
              raise Lutaml::Model::Error,
                    "unknown attribute '#{unknown}' for #{self}"
            end
          end

          if hydrate_method
            # The compiled hydrator ends with the post-parse mutation
            # marker cleared; only an absent-default seed writes through
            # a public writer afterwards.
            instance.clear_mutated_after_parse! if seeded_defaults
          else
            instance.clear_mutated_after_parse!
          end
          instance
        end

        # Attribute name → single-bit Integer mask for the using-default
        # bitmask state. Built once in the main Ractor and published
        # frozen; a worker without it keeps a Ractor-local copy.
        def wire_hydration_bits
          bits = @wire_hydration_bits
          return bits if bits

          if Expressir::Context.main?
            @wire_hydration_bits =
              Expressir::Context.shareable_value(build_wire_hydration_bits(:default))
          else
            cache = Expressir::Context.local(:__expressir_wire_hydration_bits__) { {} }
            cache[self] ||= build_wire_hydration_bits(:default)
          end
        end

        private

        # Per-class plan, published on the class in the main Ractor (a
        # shareable value workers may read) and cached in the
        # Ractor-local context for workers; nil when the class must use
        # lutaml's generic instantiate.
        def wire_hydration_plan(register_id)
          plan = @wire_hydration_plan
          return plan if plan

          cache = Expressir::Context.local(:__expressir_wire_hydration_plans__) { {} }
          plan = cache[self] ||= build_wire_hydration_plan(register_id)
          if plan && Expressir::Context.main?
            shared = Expressir::Context.shareable_value(plan)
            @wire_hydration_plan = shared
            cache[self] = shared
            plan = shared
          end
          plan
        end

        # Data-driven attribute pass used when no compiled hydrator is
        # available (worker Ractors that did not receive a published
        # plan).
        def hydrate_wire_attributes(instance, attrs, plan)
          given = 0
          attrs.each do |key, value|
            writer = plan.writers[key]
            next unless writer

            # Both spellings of one key: the symbol is the key, as in
            # lutaml's walk.
            next if key.is_a?(String) && attrs.key?(key.to_sym)

            given += 1
            instance.public_send(writer, value)
          end
          given
        end

        def build_wire_hydration_bits(register_id)
          bits = {}
          attributes(register_id).each_with_index do |(name, _attr), index|
            bits[name] = 1 << index
          end
          bits.freeze
        end

        def build_wire_hydration_plan(register_id)
          # Classes with a constructor of their own (Repository) carry
          # state outside the attribute tables; the generic path runs
          # that constructor.
          return nil unless instance_method(:initialize).owner == ModelElement
          # lutaml resolves references through the global Store; with
          # reference-typed attributes in use, keep the generic path's
          # registration.
          return nil if Lutaml::Model::Store.reference_types_in_use?
          return nil unless respond_to?(:sparse_state_defaults_name!)

          attrs = attributes(register_id)
          accepts_nil_register = extract_register_id(nil) == :default
          bits = {}
          writers = {}
          declared_names = {}
          defaults = []
          branches = []
          attrs.each_with_index do |(name, attr), index|
            bit = 1 << index
            bits[name] = bit
            attr_name = name.to_s
            return nil unless attr_name.match?(IDENTIFIER_NAME)
            return nil if RUBY_KEYWORDS.include?(attr_name)
            return nil if RESERVED_IVARS.include?(name)

            frozen_name = attr_name.dup.freeze
            declared_names[name] = true
            declared_names[frozen_name] = true
            next if attr.derived?

            return nil if attr.reference_type? || attr.delegate
            return nil if attr.enum? && attr.collection?

            writer =
              if !attr.enum? && method_defined?(:"__assign_parsed_#{name}=")
                :"__assign_parsed_#{name}="
              elsif attr.enum? || method_defined?(:"#{name}=")
                # Enum setters wrap the stored value in a one-element
                # Array; the generated branch reproduces that storage.
                :"#{name}="
              else
                return nil
              end
            writers[name] = writer
            writers[frozen_name] = writer
            if attr.default_kind != :none &&
                !(attr.collection? && attr.lazy_collection_default?)
              defaults << [name, frozen_name, :"#{name}=",
                           :"__lutaml_raw_#{name}"].freeze
            end
            branches << [name, bit, attr, writer]
          end

          hydrate_method = nil
          if Expressir::Context.main?
            @wire_hydration_bits =
              Expressir::Context.shareable_value(bits.freeze)
            hydrate_method = compile_wire_hydrator(register_id, branches,
                                                   defaults,
                                                   accepts_nil_register)
          end
          HydrationPlan.new(hydrate_method, writers.freeze,
                            declared_names.freeze, defaults.freeze,
                            register_id, accepts_nil_register).freeze
        end

        # Compile the per-class attribute pass into one instance method,
        # and (when the class does not already define one) a class-level
        # instantiate that calls it directly (no plan lookup or
        # attribute-pass dispatch) with the class's absent defaults
        # inlined. The instance method seeds the sparse deserialization
        # state and reproduces the state of each compiled parsed writer
        # (using-default bit, ivar store, collection sentinel guard)
        # without the per-attribute writer dispatch; unknown keys return
        # nil so the caller falls back to lutaml's generic instantiate for
        # the exact error.
        #
        # Both methods compile in a single class_eval (issue #1099) and the
        # raw-state readers are only recompiled when the declaration path
        # did not provide one, trimming the per-class fixed cost without
        # adding checks to the steady-state attribute pass.
        def compile_wire_hydrator(register_id, branches, defaults,
                                  accepts_nil_register)
          state_defaults_method =
            if raw_state_readers_ready?(register_id)
              nil
            else
              sparse_state_defaults_name!(register_id)
            end
          lines = []
          lines << "def #{WIRE_HYDRATE_METHOD}(attrs)"
          lines << "  @using_default = 0"
          lines << "  @lutaml_register = #{register_id.inspect}"
          lines << "  @lutaml_sparse_state = true"
          lines << "  #{state_defaults_method}" if state_defaults_method
          lines << "  given = 0"
          lines << "  attrs.each do |key, value|"
          lines << "    case key"
          branches.each do |name, bit, attr, writer|
            body = wire_hydrator_body(name, bit, attr, writer)
            lines << "    when #{name.inspect}"
            body.each { |line| lines << "      #{line}" }
            lines << "    when #{name.to_s.inspect}"
            lines << "      next if attrs.key?(#{name.inspect})"
            body.each { |line| lines << "      #{line}" }
          end
          lines << "    when :lutaml_register"
          lines << "      next"
          lines << "    when \"lutaml_register\""
          lines << "      next"
          lines << "    else"
          lines << "      return nil"
          lines << "    end"
          lines << "  end"
          lines << "  @__mutated_after_parse__ = false"
          lines << "  given"
          lines << "end"
          if name && !singleton_class.method_defined?(:instantiate, false)
            lines.concat(wire_instantiate_lines(register_id, defaults,
                                                accepts_nil_register))
          end
          class_eval(lines.join("\n"), __FILE__, __LINE__ + 1)
          public WIRE_HYDRATE_METHOD
          WIRE_HYDRATE_METHOD
        end

        # The stores of one hydrated attribute: the sparse using-default
        # bit, the ivar write (with the collection sentinel guard), and
        # the `given` counter.
        def wire_hydrator_body(name, bit, attr, writer)
          body = []
          if attr.enum?
            body << "value = [] if value.nil?"
            body << "value = [value] unless value.is_a?(Array)"
            body << "@using_default |= #{bit}"
            body << "@#{name} = value"
          elsif writer == :"__assign_parsed_#{name}="
            body << "@using_default |= #{bit}"
            if attr.collection? && !attr.lazy_collection_default?
              ivar = :"@#{name}"
              body << "current = #{ivar}"
              body << "unless (current.equal?(" \
                      "::Lutaml::Model::Serialize::LAZY_EMPTY_COLLECTION) ||"
              body << "        (current.nil? && !instance_variable_defined?(#{ivar.inspect}))) &&"
              body << "       (value.nil? || ::Lutaml::Model::Utils.uninitialized?(value))"
              body << "  #{ivar} = value"
              body << "end"
            else
              body << "@#{name} = value"
            end
          else
            body << "self.#{name} = value"
          end
          body << "given += 1"
          body
        end

        # Every declared attribute already carries its `__lutaml_raw_*`
        # reader from define_attribute_methods (on the declaring class,
        # inherited by subclasses); the sparse-state seed call only has
        # to compile them for late-merged attributes that bypassed the
        # declaration path.
        def raw_state_readers_ready?(register_id)
          attributes(register_id).each_key.all? do |attr_name|
            method_defined?(:"__lutaml_raw_#{attr_name}")
          end
        end

        def wire_instantiate_lines(register_id, defaults,
                                   accepts_nil_register)
          accepted = accepts_nil_register ? "register.nil? || " : ""
          lines = []
          lines << "def self.instantiate(attrs = {}, register = nil)"
          lines << "  unless #{accepted}register == :default || register == \"default\""
          lines << "    return super(attrs, register)"
          lines << "  end"
          lines << "  return super(attrs, register) unless self.equal?(::#{name})"
          lines << "  instance = allocate"
          lines << "  given = instance.#{WIRE_HYDRATE_METHOD}(attrs)"
          lines << "  return super(attrs, register) if given.nil?"
          if defaults.any?
            lines << "  seeded = false"
            defaults.each do |attr_name, attr_name_str, writer, raw_reader|
              lines << "  unless attrs.key?(#{attr_name.inspect}) || " \
                       "attrs.key?(#{attr_name_str.inspect})"
              lines << "    instance.seed_absent_attribute(" \
                       "#{attr_name.inspect}, " \
                       "attributes(#{register_id.inspect})[#{attr_name.inspect}], " \
                       "#{register_id.inspect}, #{writer.inspect}, " \
                       "#{raw_reader.inspect})"
              lines << "    seeded = true"
              lines << "  end"
            end
            lines << "  return super(attrs, register) if given < attrs.size"
            lines << "  instance.clear_mutated_after_parse! if seeded"
          else
            lines << "  return super(attrs, register) if given < attrs.size"
          end
          lines << "  instance"
          lines << "end"
          lines
        end
      end

      # ---- Using-default marks (issue #1023) ----
      #
      # A sparse-deserialized node records which attributes were set as
      # one immediate Integer bitmask (bit set = not using default)
      # instead of a Hash per node, answering using_default? with the
      # same values as lutaml's Hash state. Constructor-built and
      # dense-seeded instances keep lutaml's Hash (or nil) state and
      # take the branches lutaml's methods take.
      def using_default?(attribute_name)
        mask = @using_default
        if mask.is_a?(Integer)
          bit = self.class.wire_hydration_bits[attribute_name]
          return true unless bit

          mask.nobits?(bit)
        elsif mask.nil?
          true
        else
          mask[attribute_name]
        end
      end

      def value_set_for(attribute_name)
        mask = @using_default
        if mask.is_a?(Integer)
          bit = self.class.wire_hydration_bits[attribute_name]
          if bit
            @using_default = mask | bit
          else
            @using_default = wire_bitmask_to_hash(mask)
            @using_default[attribute_name] = false
          end
        elsif mask.nil?
          bit = self.class.wire_hydration_bits[attribute_name]
          if bit
            @using_default = bit
          else
            @using_default = ::Hash.new(true)
            @using_default[attribute_name] = false
          end
        else
          if mask.frozen?
            mask = @using_default = mask.dup
          end
          mask[attribute_name] = false
        end
      end

      def values_set_for(attribute_names)
        mask = @using_default
        if mask.is_a?(Integer)
          bits = self.class.wire_hydration_bits
          unknown = false
          attribute_names.each do |name|
            bit = bits[name]
            if bit
              mask |= bit
            else
              unknown = true
            end
          end
          if unknown
            @using_default = wire_bitmask_to_hash(mask)
            attribute_names.each do |name|
              @using_default[name] = false unless bits[name]
            end
          else
            @using_default = mask
          end
        else
          attribute_names.each { |name| value_set_for(name) }
        end
      end

      def using_default_for(attribute_name)
        mask = @using_default
        if mask.is_a?(Integer)
          bit = self.class.wire_hydration_bits[attribute_name]
          @using_default = mask & ~bit if bit
          true
        elsif mask
          mask = @using_default = mask.dup if mask.frozen?
          mask[attribute_name] = true
        end
      end

      # :source is skipped deliberately: its reader formats the node,
      # and reading it during construction (attach_parent_to_children on
      # a from_hash-built object whose attributes are not yet applied)
      # would memoize an incomplete rendering forever.
      SKIP_ATTRIBUTES = %i[parent _class source].freeze
      # :parent is a special attribute that is used to store the parent of the current element
      # It is not a real attribute
      # attribute :parent, ModelElement
      attr_accessor :parent

      attribute :_class, :string, default: -> { self.class.name },
                                  polymorphic_class: true
      attribute :source, :string
      attribute :source_offset, :integer
      # How many paren pairs the source wrote around this expression
      # (#707): the printer keeps them all. Nested paren groups
      # collapse onto the innermost node, so the count is the depth.
      attribute :parenthesized, :integer
      # Length of the ORIGINAL source span (what the parser captured,
      # stripped), set at build time. Remark attachment must measure spans
      # with this, not with the rendered `source`: the reader formats the
      # node, so formatter policy changes (e.g. #652's paren policy) would
      # drift every derived end position (#653).
      attribute :source_length, :integer
      attribute :untagged_remarks, RemarkInfo, collection: true, initialize_empty: true

      POLYMORPHIC_CLASS_MAP = {
        "Expressir::Model::Cache" => "Expressir::Model::Cache",
        "Expressir::Model::ExpFile" => "Expressir::Model::ExpFile",
        "Expressir::Model::Repository" => "Expressir::Model::Repository",
        "Expressir::Model::RemarkInfo" => "Expressir::Model::RemarkInfo",
        "Expressir::Model::DataTypes::Aggregate" => "Expressir::Model::DataTypes::Aggregate",
        "Expressir::Model::DataTypes::Array" => "Expressir::Model::DataTypes::Array",
        "Expressir::Model::DataTypes::Bag" => "Expressir::Model::DataTypes::Bag",
        "Expressir::Model::DataTypes::Binary" => "Expressir::Model::DataTypes::Binary",
        "Expressir::Model::DataTypes::Boolean" => "Expressir::Model::DataTypes::Boolean",
        "Expressir::Model::DataTypes::EnumerationItem" => "Expressir::Model::DataTypes::EnumerationItem",
        "Expressir::Model::DataTypes::Enumeration" => "Expressir::Model::DataTypes::Enumeration",
        "Expressir::Model::DataTypes::GenericEntity" => "Expressir::Model::DataTypes::GenericEntity",
        "Expressir::Model::DataTypes::Generic" => "Expressir::Model::DataTypes::Generic",
        "Expressir::Model::DataTypes::Integer" => "Expressir::Model::DataTypes::Integer",
        "Expressir::Model::DataTypes::List" => "Expressir::Model::DataTypes::List",
        "Expressir::Model::DataTypes::Logical" => "Expressir::Model::DataTypes::Logical",
        "Expressir::Model::DataTypes::Number" => "Expressir::Model::DataTypes::Number",
        "Expressir::Model::DataTypes::Real" => "Expressir::Model::DataTypes::Real",
        "Expressir::Model::DataTypes::Select" => "Expressir::Model::DataTypes::Select",
        "Expressir::Model::DataTypes::Set" => "Expressir::Model::DataTypes::Set",
        "Expressir::Model::DataTypes::String" => "Expressir::Model::DataTypes::String",
        "Expressir::Model::Declarations::DerivedAttribute" => "Expressir::Model::Declarations::DerivedAttribute",
        "Expressir::Model::Declarations::Attribute" => "Expressir::Model::Declarations::Attribute",
        "Expressir::Model::Declarations::Constant" => "Expressir::Model::Declarations::Constant",
        "Expressir::Model::Declarations::Entity" => "Expressir::Model::Declarations::Entity",
        "Expressir::Model::Declarations::Function" => "Expressir::Model::Declarations::Function",
        "Expressir::Model::Declarations::InterfaceItem" => "Expressir::Model::Declarations::InterfaceItem",
        "Expressir::Model::Declarations::InverseAttribute" => "Expressir::Model::Declarations::InverseAttribute",
        "Expressir::Model::Declarations::Interface" => "Expressir::Model::Declarations::Interface",
        "Expressir::Model::Declarations::InterfacedItem" => "Expressir::Model::Declarations::InterfacedItem",
        "Expressir::Model::Declarations::Parameter" => "Expressir::Model::Declarations::Parameter",
        "Expressir::Model::Declarations::Procedure" => "Expressir::Model::Declarations::Procedure",
        "Expressir::Model::Declarations::RemarkItem" => "Expressir::Model::Declarations::RemarkItem",
        "Expressir::Model::Declarations::InformalPropositionRule" => "Expressir::Model::Declarations::InformalPropositionRule",
        "Expressir::Model::Declarations::Rule" => "Expressir::Model::Declarations::Rule",
        "Expressir::Model::Declarations::SchemaVersionItem" => "Expressir::Model::Declarations::SchemaVersionItem",
        "Expressir::Model::Declarations::SchemaVersion" => "Expressir::Model::Declarations::SchemaVersion",
        "Expressir::Model::Declarations::Schema" => "Expressir::Model::Declarations::Schema",
        "Expressir::Model::Declarations::SubtypeConstraint" => "Expressir::Model::Declarations::SubtypeConstraint",
        "Expressir::Model::Declarations::Type" => "Expressir::Model::Declarations::Type",
        "Expressir::Model::Declarations::UniqueRule" => "Expressir::Model::Declarations::UniqueRule",
        "Expressir::Model::Declarations::Variable" => "Expressir::Model::Declarations::Variable",
        "Expressir::Model::Declarations::WhereRule" => "Expressir::Model::Declarations::WhereRule",
        "Expressir::Model::Expressions::AggregateInitializerItem" => "Expressir::Model::Expressions::AggregateInitializerItem",
        "Expressir::Model::Expressions::AggregateInitializer" => "Expressir::Model::Expressions::AggregateInitializer",
        "Expressir::Model::Expressions::BinaryExpression" => "Expressir::Model::Expressions::BinaryExpression",
        "Expressir::Model::Expressions::EntityConstructor" => "Expressir::Model::Expressions::EntityConstructor",
        "Expressir::Model::Expressions::FunctionCall" => "Expressir::Model::Expressions::FunctionCall",
        "Expressir::Model::Expressions::Interval" => "Expressir::Model::Expressions::Interval",
        "Expressir::Model::Expressions::QueryExpression" => "Expressir::Model::Expressions::QueryExpression",
        "Expressir::Model::Expressions::UnaryExpression" => "Expressir::Model::Expressions::UnaryExpression",
        "Expressir::Model::Literals::Binary" => "Expressir::Model::Literals::Binary",
        "Expressir::Model::Literals::Integer" => "Expressir::Model::Literals::Integer",
        "Expressir::Model::Literals::Logical" => "Expressir::Model::Literals::Logical",
        "Expressir::Model::Literals::Real" => "Expressir::Model::Literals::Real",
        "Expressir::Model::Literals::String" => "Expressir::Model::Literals::String",
        "Expressir::Model::References::AttributeReference" => "Expressir::Model::References::AttributeReference",
        "Expressir::Model::References::GroupReference" => "Expressir::Model::References::GroupReference",
        "Expressir::Model::References::IndexReference" => "Expressir::Model::References::IndexReference",
        "Expressir::Model::References::SimpleReference" => "Expressir::Model::References::SimpleReference",
        "Expressir::Model::Statements::Alias" => "Expressir::Model::Statements::Alias",
        "Expressir::Model::Statements::Assignment" => "Expressir::Model::Statements::Assignment",
        "Expressir::Model::Statements::CaseAction" => "Expressir::Model::Statements::CaseAction",
        "Expressir::Model::Statements::Case" => "Expressir::Model::Statements::Case",
        "Expressir::Model::Statements::Compound" => "Expressir::Model::Statements::Compound",
        "Expressir::Model::Statements::Escape" => "Expressir::Model::Statements::Escape",
        "Expressir::Model::Statements::If" => "Expressir::Model::Statements::If",
        "Expressir::Model::Statements::Null" => "Expressir::Model::Statements::Null",
        "Expressir::Model::Statements::ProcedureCall" => "Expressir::Model::Statements::ProcedureCall",
        "Expressir::Model::Statements::Repeat" => "Expressir::Model::Statements::Repeat",
        "Expressir::Model::Statements::Return" => "Expressir::Model::Statements::Return",
        "Expressir::Model::Statements::Skip" => "Expressir::Model::Statements::Skip",
        "Expressir::Model::SupertypeExpressions::BinarySupertypeExpression" => "Expressir::Model::SupertypeExpressions::BinarySupertypeExpression",
        "Expressir::Model::SupertypeExpressions::OneofSupertypeExpression" => "Expressir::Model::SupertypeExpressions::OneofSupertypeExpression",
      }.freeze

      key_value do
        map "_class", to: :_class, render_default: true,
                      polymorphic_map: POLYMORPHIC_CLASS_MAP
        # Hydrate-only: byte positions ride the wire (Rust core path)
        # without ever appearing in to_hash — the serialized shape stays
        # identical to the Ruby-built model.
        map "source_offset", to: :source_offset, serialize: false
        map "parenthesized", to: :parenthesized, render_default: false
        map "source_length", to: :source_length, serialize: false
        # Hydrate-only too: an unmapped "source" wire key would be captured
        # by lutaml's KV complement (0.12.19) and re-emitted by to_hash.
        map "source", to: :source, serialize: false
      end

      def source
        # Formatting is not free and callers probe `source` repeatedly while
        # walking the tree (position index, remark attachment), so the text is
        # computed once per node. Deliberately NOT @source: that ivar holds
        # the raw source span lutaml's `source=` stores when
        # include_source is on, and readers must keep seeing formatted text.
        @formatted_source ||= Expressir::Express::SourceFormatter.format(self) # rubocop:disable Naming/MemoizedInstanceVariableName
      end

      # @param [Hash] options
      def initialize(_options = {})
        super
        attach_parent_to_children
      end

      # @return [String]
      def path
        # this creates an implicit scope
        return if is_a?(Statements::Alias) || is_a?(Statements::Repeat) || is_a?(Expressions::QueryExpression)

        current_node = self
        path_parts = []
        loop do
          # Skip adding the id if this is a RemarkItem that belongs to an InformalPropositionRule
          # and has the same id as its parent
          if !(current_node.is_a? References::SimpleReference) && current_node.is_a?(HasId) &&
              !(is_a?(Declarations::RemarkItem) &&
                parent.is_a?(Declarations::InformalPropositionRule) &&
                id == parent.id)
            path_parts << current_node.id
          end

          current_node = current_node.parent
          break unless current_node
        end

        return if path_parts.empty?

        path_parts.reverse.join(".")
      end

      # @param [String] path
      # @return [ModelElement]
      def find(path)
        return self if path.nil? || path.empty?

        path_parts = path.safe_downcase.split(".").map do |current_path|
          # `__note:two` is a remark item id, not a prefixed name
          next current_path if current_path.start_with?("__")

          _, _, current_path = current_path.rpartition(":") # ignore prefix
          current_path
        end

        current_scope = self
        target_node = nil
        loop do
          target_node = resolve_path_in_scope(current_scope, path_parts)
          break if target_node

          current_scope = current_scope.parent
          break unless current_scope
        end

        if target_node.is_a? Model::Declarations::InterfacedItem
          target_node = target_node.base_item
        end

        target_node
      end

      # Walk `path_parts` through `scope`, resolving one part at a time.
      # Handles `SELF\<supertype>.<attr>` qualifiers inline: when a part
      # starts with `self\`, the next part is matched against the scope's
      # redeclared attributes and disambiguated by the supertype name
      # (issues #130 and #267).
      def resolve_path_in_scope(scope, path_parts)
        current_node = scope
        pending_supertype = nil

        path_parts.each do |current_path|
          if current_path.start_with?("self\\")
            pending_supertype = current_path.split("\\", 2).last
            next
          end

          if pending_supertype
            child = find_redeclared_by_supertype(current_node, current_path,
                                                 pending_supertype)
            return nil unless child

            current_node = child
            pending_supertype = nil
          else
            current_node = current_node.children_by_id[current_path]
            return nil unless current_node
          end
        end

        # If the path ended on a SELF qualifier (no attr name followed),
        # resolution is incomplete.
        pending_supertype ? nil : current_node
      end

      # Find a redeclared attribute among `scope`'s children whose id matches
      # `attr_name` and whose supertype_attribute references the given
      # `supertype` name. Returns nil if `scope` is not an Attribute container
      # or no such child exists.
      def find_redeclared_by_supertype(scope, attr_name, supertype)
        attrs = scope.respond_to?(:attributes) ? scope.attributes : nil
        return nil unless attrs

        attrs.find do |child|
          next false unless child.is_a?(Model::Declarations::Attribute)
          next false unless child.id&.safe_downcase == attr_name

          supertype_attr = child.supertype_attribute
          next false unless supertype_attr.respond_to?(:ref)

          group_ref = supertype_attr.ref
          next false unless group_ref.respond_to?(:entity)

          entity_ref = group_ref.entity
          entity_ref&.id&.safe_downcase == supertype
        end
      end

      # Wire the parent pointers of this node's entire subtree. Needed
      # for models materialized outside the builders (e.g. hydrated
      # from the Rust core path), whose parents start unset.
      def wire_parents(parent = nil, attributes_cache = nil)
        self.parent = parent
        attributes_cache ||= self.class.traversal_attributes_cache
        self.class.traversal_attributes(attributes_cache).each do |attr|
          value = public_send(attr)
          case value
          when Array
            value.each do |v|
              v.wire_parents(self, attributes_cache) if v.is_a?(ModelElement)
            end
          when ModelElement
            value.wire_parents(self, attributes_cache)
          end
        end
      end

      # Any attribute write after a core parse invalidates the retained
      # wire the model was hydrated from (ExpFile#core_wire): the model
      # no longer matches it, so consumers (the native checker, the Rust
      # formatter) must work from the model. Nodes are parented by
      # #wire_parents right after hydration, so the walk reaches the
      # enclosing ExpFile; unparented nodes have no retained wire to
      # clear.
      def record_mutation(attribute_name, value = nil)
        result = super
        current = @parent
        current.invalidate_retained_wire! if current.is_a?(ModelElement)
        result
      end

      def record_mutation_collection(attribute_name, value)
        result = super
        current = @parent
        current.invalidate_retained_wire! if current.is_a?(ModelElement)
        result
      end

      # Clears the retained wire on the nearest enclosing ExpFile; the
      # base implementation climbs the parent chain.
      def invalidate_retained_wire!
        current = @parent
        current.invalidate_retained_wire! if current.is_a?(ModelElement)
      end

      # @return [Array<Declaration>]
      def children
        []
      end

      # @return [Hash<String, Declaration>]
      def children_by_id
        @children_by_id ||= children.select(&:id).to_h do |x|
          [x.id.safe_downcase, x]
        end
      end

      # @return [nil]
      def reset_children_by_id
        @children_by_id = nil
        nil
      end

      # Format this element back into EXPRESS source text.
      # @param no_remarks [Boolean] omit remarks from the output
      # @param formatter [Express::Formatter, nil] use a specific formatter
      # @return [String]
      def format(no_remarks: false, keep_untagged_remarks: false, formatter: nil)
        f = formatter || Express::Formatter.new(no_remarks: no_remarks,
                                                keep_untagged_remarks: keep_untagged_remarks)
        f.format(self)
      end

      # No-arg delegator so string interpolation ("#{element}") still
      # produces EXPRESS source rather than the default Object#to_s.
      # Remark-free output is requested explicitly through
      # #format(no_remarks: true); it is not this method's default.
      def to_s
        format
      end

      # Add a remark to this element
      # @param remark_info [RemarkInfo] Remark to add
      def add_remark(remark_info)
        self.untagged_remarks ||= []
        return unless remark_info.is_a?(RemarkInfo)

        untagged_remarks << remark_info
      end

      private

      # @return [nil]
      def attach_parent_to_children
        self.class.attributes.each_pair do |symbol, _lutaml_attr|
          next if SKIP_ATTRIBUTES.include?(symbol)

          value = public_send(symbol)

          case value
          when Array
            value.each do |val|
              if val.is_a?(ModelElement)
                val.parent = self
              end
            end
          when ModelElement
            value.parent = self
          end
        end

        nil
      end

      # lutaml's Hash using-default form for the rare unknown-attribute
      # mark on a sparse bitmask instance.
      def wire_bitmask_to_hash(mask)
        hash = ::Hash.new(true)
        self.class.wire_hydration_bits.each do |name, bit|
          hash[name] = false if mask.anybits?(bit)
        end
        hash
      end
    end
  end
end
