# frozen_string_literal: true

module Expressir
  module Eval
    # Lexical scope chain: a name resolves to a value through the
    # innermost scope that declares it. The schema provides type
    # context; the population (step 3) provides instances for the
    # instance-aware builtins. Each frame also remembers the declared
    # type node of its local variables (9.5.4), so assignments re-apply
    # declared aggregate bounds and named-type identity.
    class Environment
      attr_reader :schema, :population

      def initialize(schema:, population: nil, frames: [{}], declared: nil)
        @schema = schema
        @population = population
        @frames = frames
        @declared = declared || Array.new(frames.length) { {} }
      end

      def push(frame)
        Environment.new(schema: @schema, population: @population,
                        frames: @frames + [frame],
                        declared: @declared + [{}])
      end

      def define(name, value, type: nil)
        key = name.safe_downcase
        frame = @frames.last.dup
        frame[key] = value
        declared = @declared.dup
        declared[-1] = declared.last.merge(key => type)
        Environment.new(schema: @schema, population: @population,
                        frames: @frames[0..-2] + [frame], declared: declared)
      end

      # Assignment updates the innermost frame that already binds the
      # name (an outer-scope variable is modified, not shadowed), or
      # the innermost frame when the name is not yet bound (13.2).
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
                        frames: frames, declared: declared)
      end

      # Drops the innermost scope frame (leaving a nested procedure's
      # body while keeping its modifications of outer-scope variables).
      def drop_frame
        return self if @frames.length <= 1

        Environment.new(schema: @schema, population: @population,
                        frames: @frames[0..-2], declared: @declared[0..-2])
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

      def attribute_entries_for(entity)
        inherited = entity.supertype_closure.flat_map do |supertype|
          explicit_attributes(supertype)
        end
        inherited + explicit_attributes(entity)
      end
    end
  end
end
