# frozen_string_literal: true

module Expressir
  module Eval
    # Lexical scope chain: a name resolves to a value through the
    # innermost scope that declares it. The schema provides type
    # context; the population (step 3) provides instances for the
    # instance-aware builtins. Each frame also remembers the declared
    # type node of its local variables (9.5.4), so assignments re-apply
    # declared aggregate bounds and named-type identity.
    #
    # Constants (9.4) live in the scope of the function, procedure,
    # rule or schema in which they are declared (10.3.3). They are
    # resolved lazily on first reference so interdependent declarations
    # need not appear in evaluation order; a cycle is an error (9.4).
    class Environment
      # Shared constant-resolution state across the environments derived
      # from one evaluation root: resolved values keyed by declaration
      # identity, and the declarations currently being initialized for
      # acyclic-dependency detection.
      ConstantState = Struct.new(:resolved, :resolving, keyword_init: true)

      attr_reader :schema, :population, :algorithms

      def initialize(schema:, population: nil, frames: [{}], declared: nil,
                     algorithms: [], constant_state: nil)
        @schema = schema
        @population = population
        @frames = frames
        @declared = declared || Array.new(frames.length) { {} }
        @algorithms = algorithms
        @constant_state = constant_state ||
          ConstantState.new(resolved: {}, resolving: {})
      end

      def push(frame)
        derived(frames: @frames + [frame], declared: @declared + [{}])
      end

      def define(name, value, type: nil)
        key = name.safe_downcase
        frame = @frames.last.dup
        frame[key] = value
        declared = @declared.dup
        declared[-1] = declared.last.merge(key => type)
        derived(frames: @frames[0..-2] + [frame], declared: declared)
      end

      # Assignment updates the innermost frame that already binds the
      # name (an outer-scope variable is modified, not shadowed), or
      # the innermost frame when the name is not yet bound (13.3).
      def assign(name, value, type: nil)
        key = name.safe_downcase
        index = @frames.rindex { |frame| frame.key?(key) } ||
          (@frames.length - 1)
        frames = @frames.dup
        frame = frames[index].dup
        frame[key] = value
        frames[index] = frame
        declared = @declared.dup
        if type
          declared[index] = declared[index].merge(key => type)
        end
        Environment.new(schema: @schema, population: @population,
                        frames: frames, declared: declared,
                        algorithms: @algorithms,
                        constant_state: @constant_state)
      end

      # Drops the innermost scope frame (leaving a nested procedure's
      # body or an alias block while keeping modifications of
      # outer-scope variables).
      def drop_frame
        return self if @frames.length <= 1

        derived(frames: @frames[0..-2], declared: @declared[0..-2])
      end

      # The environment of an enclosing algorithm nested inside the
      # current scope: its declarations (constants) are visible inside
      # and shadow the outer algorithm's.
      def with_algorithm(declaration)
        return self if declaration.nil? || @algorithms.include?(declaration)

        derived(algorithms: [declaration] + @algorithms)
      end

      # The declared type node (9.5.4) a local variable was bound with.
      def declared_type(name)
        key = name.safe_downcase
        @declared.reverse_each do |frame|
          return frame[key] if frame.key?(key)
        end
        nil
      end

      def lookup(name)
        key = name.safe_downcase
        @frames.reverse_each do |frame|
          return frame[key] if frame.key?(key)
        end
        nil
      end

      def bound?(name)
        !lookup(name).nil? || @frames.any? { |f| f.key?(name.safe_downcase) }
      end

      # Resolves a constant identifier (9.4): algorithm-scoped
      # declarations of the enclosing function/procedure/rule
      # (innermost first, 10.2), then the schema's own CONSTANT
      # declarations, then constants visible through REFERENCE
      # interfaces (11.2). Returns nil when +name+ names no constant.
      def constant(name)
        key = name.to_s.safe_downcase
        algorithm_constant(key) ||
          schema_constant(key) ||
          interface_constant(name)
      end

      def interpreter
        @interpreter ||= Interpreter.new(schema: @schema,
                                         population: @population)
      end

      def resolver
        @resolver ||= TypeResolver.new(@schema)
      end

      # Part 21 attribute slots for an entity: inherited explicit
      # attributes (supertype closure order) then the entity's own —
      # the same order the P21 validator maps values by.
      def slots_for(entity)
        @slots ||= {}
        @slots[entity] ||= attribute_entries_for(entity)
          .each_with_index.to_h do |attribute, index|
            [attribute.id&.safe_downcase, index]
          end
      end

      def explicit_attributes(entity)
        Array(entity.attributes)
          .select { |a| a.instance_of?(Model::Declarations::Attribute) }
      end

      # The attribute declaration behind a mapped slot (its type drives
      # declared bounds and TYPEOF names on read).
      def attribute_for(entity, name)
        @attributes ||= {}
        @attributes[entity] ||= attribute_entries_for(entity).to_h do |attribute|
          [attribute.id&.safe_downcase, attribute]
        end
        @attributes[entity][name&.safe_downcase]
      end

      def entity_for_keyword(keyword)
        resolved = resolver.entity(keyword)
        return resolved.declaration if resolved

        Array(@schema&.entities).find do |entity|
          entity.id&.safe_downcase == keyword&.safe_downcase
        end
      end

      def instance_for(reference)
        return nil unless @population && reference.is_a?(String)
        return nil unless reference.start_with?("#")

        record = @population.instances[reference]
        record && Values::Instance.new(id: reference[1..], record: record)
      end

      private

      def derived(frames: @frames, declared: @declared,
                  algorithms: @algorithms)
        Environment.new(schema: @schema, population: @population,
                        frames: frames, declared: declared,
                        algorithms: algorithms,
                        constant_state: @constant_state)
      end

      def algorithm_constant(key)
        @algorithms.each do |algorithm|
          next unless algorithm.respond_to?(:constants)

          declaration = Array(algorithm.constants).find do |constant|
            constant.id&.safe_downcase == key
          end
          return resolve_constant(declaration, self) if declaration
        end
        nil
      end

      def schema_constant(key)
        declaration = Array(@schema&.constants).find do |constant|
          constant.id&.safe_downcase == key
        end
        return nil unless declaration

        owner = TypeResolver.schema_of(declaration) || @schema
        resolve_constant(declaration, constant_environment(owner))
      end

      # Constants interfaced by REFERENCE (11.2; USE does not expose
      # constants) resolve in their declaring schema's scope.
      def interface_constant(name)
        resolved = resolver.resolve(name)
        declaration = resolved&.declaration
        return nil unless declaration.is_a?(Model::Declarations::Constant)

        owner = TypeResolver.schema_of(declaration) || @schema
        resolve_constant(declaration, constant_environment(owner))
      end

      def constant_environment(owner)
        Environment.new(schema: owner, population: @population,
                        algorithms: [],
                        constant_state: @constant_state)
      end

      def resolve_constant(declaration, env)
        key = declaration.object_id
        resolved = @constant_state.resolved
        return resolved[key] if resolved.key?(key)
        if @constant_state.resolving[key]
          raise Error, "constant '#{declaration.id}' initialization is " \
                       "cyclic (9.4)"
        end

        @constant_state.resolving[key] = true
        begin
          owner = TypeResolver.schema_of(declaration) || env.schema
          value = Expression.evaluate(declaration.expression, env)
          if declaration.type
            value = Expression.apply_declared_type(value, declaration.type,
                                                   owner)
          end
          resolved[key] = value
        ensure
          @constant_state.resolving.delete(key)
        end
      end

      def attribute_entries_for(entity)
        inherited = entity.supertype_closure.flat_map do |supertype|
          explicit_attributes(supertype)
        end
        inherited + explicit_attributes(entity)
      end
    end
  end
end
