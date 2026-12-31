# frozen_string_literal: true

module Expressir
  module Eval
    # EXPRESS value model (ISO 10303-11 ch.8/12): indeterminate,
    # logical, enumeration, binary and aggregates are dedicated
    # values; NUMBER-family members, strings map to Ruby natives.
    #
    # Values are frozen; aggregate operators return new values.
    module Values
      # The indeterminate value `?` (ISO 10303-11 8.6? — the
      # indeterminate sign). A singleton: comparisons and arithmetic
      # propagate it per clause instead of treating it as nil.
      INDETERMINATE = Object.new.freeze

      # EXPRESS logical values are the symbols true/false/unknown as
      # values, not Ruby booleans (ISO 10303-11 8.2).
      LOGICAL_TRUE = :true # rubocop:disable Lint/BooleanSymbol
      LOGICAL_FALSE = :false # rubocop:disable Lint/BooleanSymbol
      LOGICAL_UNKNOWN = :unknown

      # A NUMBER-family member or STRING carrying declaration identity
      # (15.25): Ruby natives have no declaration identity, so a simple
      # value declared through a defined type (`TYPE posint = INTEGER;`)
      # or a SELECT over a simple type keeps the declaration here.
      # declared_type is the named Type declaration; simple_type is the
      # declared simple data type kind (:integer, :real, :number,
      # :string) when it differs from the value's own kind. Value
      # semantics are the wrapped native's: arithmetic, ordering,
      # equality and hashing ignore the declaration metadata.
      Simple = Struct.new(:value, :declared_type, :simple_type,
                          keyword_init: true) do
        def self.of(value, declared_type = nil, simple_type = nil)
          new(value: value, declared_type: declared_type,
              simple_type: simple_type).freeze
        end

        def ==(other)
          other = other.value if other.is_a?(Simple)
          value == other
        end
        alias eql? ==

        def hash
          value.hash
        end

        def to_s
          value.to_s
        end

        def inspect
          value.inspect
        end
      end

      # 15.25: the simple value (or declared leaf kind) behind a
      # wrapper; declaration metadata never changes value semantics.
      def self.unwrap(value)
        value.is_a?(Simple) ? value.value : value
      end

      Logical = Struct.new(:value, :declared_type, keyword_init: true) do
        # The logical values are ISO 10303-11 logical literals
        # (true/false/unknown as values), not Ruby booleans.
        def self.true_value # rubocop:disable Lint/BooleanSymbol
          new(value: LOGICAL_TRUE).freeze
        end

        def self.false_value # rubocop:disable Lint/BooleanSymbol
          new(value: LOGICAL_FALSE).freeze
        end

        def self.unknown
          new(value: LOGICAL_UNKNOWN).freeze
        end

        # Value equality is the logical value (12.2): declared_type
        # carries TYPEOF identity (15.25), not value content.
        def ==(other)
          other.is_a?(Logical) && value == other.value
        end
        alias eql? ==

        def hash
          value.hash
        end

        def to_s
          value.to_s.upcase
        end
      end

      # type is the enumeration type declaration id (as before);
      # declared_type carries the resolved Type declaration at the
      # binding boundary for TYPEOF (15.25): defined-type chains,
      # enumeration extensions and interface-renamed names. Value
      # equality compares the type id and item, not declaration
      # metadata (12.2).
      Enumeration = Struct.new(:type, :item, :declared_type,
                               keyword_init: true) do
        def ==(other)
          other.is_a?(Enumeration) && type == other.type &&
            item == other.item
        end
        alias eql? ==

        def hash
          [type, item].hash
        end

        def to_s
          ".#{item}."
        end
      end

      # declared_type carries the named-type declaration identity for
      # TYPEOF (15.25); equality is the bit string (12.2).
      Binary = Struct.new(:bits, :declared_type, keyword_init: true) do
        def ==(other)
          other.is_a?(Binary) && bits == other.bits
        end
        alias eql? ==

        def hash
          bits.hash
        end

        def to_s
          "%#{bits}"
        end
      end

      # A Part 21 instance: the population record plus its #id. The
      # declared_type (a named type declaration, when the instance
      # was read through a declared attribute) carries TYPEOF identity
      # (15.25).
      Instance = Struct.new(:id, :record, :declared_type, keyword_init: true) do
        # Value equality is the instance reference (12.2); the
        # declared type is declaration metadata for TYPEOF.
        def ==(other)
          other.is_a?(Instance) && id == other.id && record == other.record
        end
        alias eql? ==

        def hash
          [id, record].hash
        end

        def to_s
          "##{id}"
        end
      end

      # Declared bounds of an aggregate value (ISO 10303-11 8.2):
      # for an ARRAY, the lower and upper index; for a LIST, SET or
      # BAG, the lower and upper element count. A nil +high+ means the
      # upper bound is indeterminate (`?`) or not declared; a nil
      # +low+ means an unknown lower bound (ARRAY only: list/set/bag
      # treat an undeclared lower bound as 0, 8.2.2-8.2.4).
      Bounds = Struct.new(:low, :high, keyword_init: true) do
        def unbounded?
          high.nil?
        end
      end

      # kind: :list, :set, :bag or :array — union/difference/
      # intersection semantics depend on it (12.6). bounds carries the
      # declared bounds (15.10, 15.13) and declared_type the named
      # type declaration the value was declared as (15.25), both when
      # supplied by a declaration boundary (attribute, local variable).
      Aggregate = Struct.new(:kind, :elements, :bounds, :declared_type,
                             keyword_init: true) do
        def self.of(kind, elements, bounds: nil, declared_type: nil)
          new(kind: kind, elements: elements.freeze, bounds: bounds,
              declared_type: declared_type).freeze
        end

        # Value equality is kind plus elements (12.2): bounds and the
        # declared named type are type metadata, not value content.
        def ==(other)
          other.is_a?(Aggregate) && kind == other.kind &&
            elements == other.elements
        end
        alias eql? ==

        def hash
          [kind, elements].hash
        end

        def size
          elements.size
        end

        # Index offset for an ARRAY: its declared lower index when
        # known (12.6.1), one otherwise.
        def index_offset
          return 1 unless kind == :array && bounds&.low

          bounds.low
        end
      end
    end
  end
end
