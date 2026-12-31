# frozen_string_literal: true

module Expressir
  module Eval
    # The ISO 10303-11 built-in layer: clause 15 functions and clause
    # 16 procedures (TODO.sota/02 steps 2/3; issue #1005 coverage
    # audit). Clause 14 built-in constants (CONST_E, PI, TRUE, FALSE,
    # UNKNOWN, SELF, ?) are resolved in Expression.
    #
    # Both clauses state that when a built-in is passed an
    # indeterminate (?) parameter the function returns indeterminate
    # and the procedure is not performed, unless the clause specifies
    # otherwise.
    class Builtins
      V = Expressir::Eval::Values
      EX = Expressir::Eval::Expression

      # Clause 15 functions whose clauses define their own ? result:
      # EXISTS (15.7), NVL (15.18), ROLESOF (15.20), TYPEOF (15.25),
      # USEDIN (15.26), VALUE_IN (15.28), VALUE_UNIQUE (15.29).
      INDETERMINATE_HANDLERS = %w[
        EXISTS NVL ROLESOF TYPEOF USEDIN VALUE_IN VALUE_UNIQUE
      ].freeze

      # 15.9.1 symbolic format: [sign]width[.decimals]type.
      SYMBOLIC_FORMAT = /\A([+-]?)([0-9]+)(?:\.([0-9]+))?([IFE])\z/

      # 7.5.3 literal grammar used by VALUE (15.27): integer and real
      # literals carry no sign (the sign is a unary operator).
      INTEGER_LITERAL = /\A[0-9]+\z/
      REAL_LITERAL = /\A[0-9]+\.[0-9]*(?:[eE][+-]?[0-9]+)?\z/

      def initialize(schema: nil, population: nil)
        @schema = schema
        @population = population
      end

      # Clause 15 dispatcher. EXPRESS identifiers are case-insensitive.
      def call(name, arguments)
        function = name.to_s.upcase
        args = Array(arguments)
        if propagates_indeterminate?(function, args)
          return V::INDETERMINATE
        end

        dispatch_function(function, args)
      end

      # Clause 16.1:
      #   PROCEDURE INSERT (VAR L:LIST OF GENERIC:GEN; E:GENERIC:GEN;
      #                     P:INTEGER);
      # The insertion follows the existing element at position P, so
      # P = 0 places E first; 0 <= P <= SIZEOF(L). Returns the new LIST
      # value; the VAR rebinding belongs to the caller's environment.
      def insert_list(list, element, position)
        list = expect_list("INSERT", list, "16.1")
        pos = expect_integer("INSERT", position, "16.1")
        unless pos.between?(0, list.elements.size)
          raise Error, "INSERT: condition 0 <= P <= SIZEOF(L) violated (16.1)"
        end

        elements = list.elements.dup
        elements.insert(pos, element)
        V::Aggregate.of(:list, elements)
      end

      # Clause 16.2:
      #   PROCEDURE REMOVE (VAR L:LIST OF GENERIC; P:INTEGER);
      # Removes the element at position P; 1 <= P <= SIZEOF(L).
      def remove_from_list(list, position)
        list = expect_list("REMOVE", list, "16.2")
        pos = expect_integer("REMOVE", position, "16.2")
        unless pos.between?(1, list.elements.size)
          raise Error, "REMOVE: condition 1 <= P <= SIZEOF(L) violated (16.2)"
        end

        elements = list.elements.dup
        elements.delete_at(pos - 1)
        V::Aggregate.of(:list, elements)
      end

      private

      def dispatch_function(function, args)
        case function
        when "ABS" then abs(args)
        when "ACOS" then acos(args)
        when "ASIN" then asin(args)
        when "ATAN" then atan(args)
        when "BLENGTH" then blength(args)
        when "COS" then cos(args)
        when "EXISTS" then exists(args)
        when "EXP" then exp(args)
        when "FORMAT" then format_value(args)
        when "HIBOUND" then hibound(args)
        when "HIINDEX" then hiindex(args)
        when "LENGTH" then length_of(args)
        when "LOBOUND" then lobound(args)
        when "LOG" then log(args)
        when "LOG2" then log2(args)
        when "LOG10" then log10(args)
        when "LOINDEX" then loindex(args)
        when "NVL" then nvl(args)
        when "ODD" then odd(args)
        when "ROLESOF" then rolesof(args)
        when "SIN" then sin(args)
        when "SIZEOF" then sizeof(args)
        when "SQRT" then sqrt(args)
        when "TAN" then tan(args)
        when "TYPEOF" then typeof_value(args)
        when "USEDIN" then usedin(args)
        when "VALUE" then value_of(args)
        when "VALUE_IN" then value_in(args)
        when "VALUE_UNIQUE" then value_unique(args)
        when "ATAN2" then atan2(args)
        when "BOUNDS" then bounds(args)
        else
          raise Error, "builtin '#{function}' is not implemented"
        end
      end

      # ---- clause 15 functions ----

      # 15.1 ABS (V:NUMBER) : NUMBER
      def abs(args)
        unary_number(args, "ABS", "15.1").abs
      end

      # 15.2 ACOS (V:NUMBER) : REAL; condition -1.0 <= V <= 1.0
      def acos(args)
        value = unary_number(args, "ACOS", "15.2")
        unless value.between?(-1.0, 1.0)
          raise Error, "ACOS: condition -1.0 <= V <= 1.0 violated (15.2)"
        end

        Math.acos(value)
      end

      # 15.3 ASIN (V:NUMBER) : REAL; condition -1.0 <= V <= 1.0
      def asin(args)
        value = unary_number(args, "ASIN", "15.3")
        unless value.between?(-1.0, 1.0)
          raise Error, "ASIN: condition -1.0 <= V <= 1.0 violated (15.3)"
        end

        Math.asin(value)
      end

      # 15.4 ATAN (V1:NUMBER; V2:NUMBER) : REAL — the angle whose
      # tangent is V1/V2 in [-pi/2, pi/2]; V2 = 0 yields +/-pi/2 from
      # the sign of V1; V1 and V2 shall not both be zero. The
      # single-argument form is a pre-audit extension kept for
      # compatibility; ATAN2 is a non-standard extension.
      def atan(args)
        return Math.atan(unary_number(args, "ATAN", "15.4")) if args.length == 1

        expect_arity("ATAN", args, 2, "15.4")
        v1 = expect_number("ATAN", args[0], "15.4")
        v2 = expect_number("ATAN", args[1], "15.4")
        if v1.zero? && v2.zero?
          raise Error, "ATAN: condition V1 and V2 shall not both be zero (15.4)"
        end
        return v1.positive? ? Math::PI / 2 : -Math::PI / 2 if v2.zero?

        Math.atan(v1.to_f / v2)
      end

      # Non-standard extension: quadrant-aware two-argument arctangent.
      def atan2(args)
        expect_arity("ATAN2", args, 2, "extension")
        first = expect_number("ATAN2", args[0], "extension")
        second = expect_number("ATAN2", args[1], "extension")
        Math.atan2(first.to_f, second.to_f)
      end

      # 15.5 BLENGTH (V:BINARY) : INTEGER
      def blength(args)
        expect_arity("BLENGTH", args, 1, "15.5")
        expect_binary("BLENGTH", args[0], "15.5").bits.length
      end

      # 15.6 COS (V:NUMBER) : REAL
      def cos(args)
        Math.cos(unary_number(args, "COS", "15.6"))
      end

      # 15.7 EXISTS (V:GENERIC) : BOOLEAN — false for an unset
      # optional attribute (?) or nil; true for any actual value,
      # including the logical value unknown.
      def exists(args)
        expect_arity("EXISTS", args, 1, "15.7")
        value = args[0]
        logical(!(value.equal?(V::INDETERMINATE) || value.nil?))
      end

      # 15.8 EXP (V:NUMBER) : REAL
      def exp(args)
        Math.exp(unary_number(args, "EXP", "15.8"))
      end

      # 15.9 FORMAT (N:NUMBER; F:STRING) : STRING. The format string is
      # symbolic (15.9.1), picture (15.9.2), or empty for the standard
      # representation (15.9.3).
      def format_value(args)
        expect_arity("FORMAT", args, 2, "15.9")
        number = expect_number("FORMAT", args[0], "15.9")
        pattern = expect_string("FORMAT", args[1], "15.9")
        return format_standard(number) if pattern.empty?

        match = SYMBOLIC_FORMAT.match(pattern)
        return format_symbolic(number, match) if match

        format_picture(number, pattern)
      end

      # 15.10 HIBOUND (V:AGGREGATE OF GENERIC) : INTEGER. ARRAY: the
      # declared upper index; BAG/LIST/SET: the declared upper bound,
      # indeterminate when no upper bound is declared or it is `?`.
      def hibound(args)
        aggregate = unary_aggregate(args, "HIBOUND", "15.10")
        aggregate.bounds&.high || V::INDETERMINATE
      end

      # 15.11 HIINDEX (V:AGGREGATE OF GENERIC) : INTEGER. ARRAY: the
      # declared upper index; BAG/LIST/SET: the actual number of
      # elements in the aggregate value.
      def hiindex(args)
        aggregate = unary_aggregate(args, "HIINDEX", "15.11")
        if aggregate.kind == :array
          return aggregate.bounds&.high || V::INDETERMINATE
        end

        aggregate.elements.size
      end

      # 15.12 LENGTH (V:STRING) : INTEGER
      def length_of(args)
        expect_arity("LENGTH", args, 1, "15.12")
        expect_string("LENGTH", args[0], "15.12").length
      end

      # 15.13 LOBOUND (V:AGGREGATE OF GENERIC) : INTEGER. ARRAY: the
      # declared lower index; BAG/LIST/SET: the declared lower bound,
      # zero (0) when no lower bound is declared.
      def lobound(args)
        aggregate = unary_aggregate(args, "LOBOUND", "15.13")
        if aggregate.kind == :array
          return aggregate.bounds&.low || V::INDETERMINATE
        end

        aggregate.bounds ? (aggregate.bounds.low || 0) : 0
      end

      # 15.14 LOG (V:NUMBER) : REAL; condition V > 0.0
      def log(args)
        value = unary_number(args, "LOG", "15.14")
        raise Error, "LOG: condition V > 0.0 violated (15.14)" unless value.positive?

        Math.log(value)
      end

      # 15.15 LOG2 (V:NUMBER) : REAL; condition V > 0.0
      def log2(args)
        value = unary_number(args, "LOG2", "15.15")
        raise Error, "LOG2: condition V > 0.0 violated (15.15)" unless value.positive?

        Math.log2(value)
      end

      # 15.16 LOG10 (V:NUMBER) : REAL; condition V > 0.0
      def log10(args)
        value = unary_number(args, "LOG10", "15.16")
        raise Error, "LOG10: condition V > 0.0 violated (15.16)" unless value.positive?

        Math.log10(value)
      end

      # 15.17 LOINDEX (V:AGGREGATE OF GENERIC) : INTEGER. ARRAY: the
      # declared lower index; BAG/LIST/SET: 1 (one).
      def loindex(args)
        aggregate = unary_aggregate(args, "LOINDEX", "15.17")
        if aggregate.kind == :array
          return aggregate.bounds&.low || V::INDETERMINATE
        end

        1
      end

      # 15.18 NVL (V:GENERIC; SUBSTITUTE:GENERIC) : GENERIC
      def nvl(args)
        expect_arity("NVL", args, 2, "15.18")
        args[0].equal?(V::INDETERMINATE) ? args[1] : args[0]
      end

      # 15.19 ODD (V:INTEGER) : LOGICAL
      def odd(args)
        expect_arity("ODD", args, 1, "15.19")
        value = expect_integer("ODD", args[0], "15.19")
        logical(value.odd?)
      end

      # 15.20 ROLESOF (V:GENERIC ENTITY) : SET OF STRING. The roles
      # are the fully qualified attribute names SCHEMA.ENTITY.ATTRIBUTE
      # of the population instances whose attribute values reference V,
      # across every schema-qualified name the entity carries through
      # the USE / REFERENCE interface chain (clause 11). An
      # indeterminate V yields the empty set.
      def rolesof(args)
        expect_arity("ROLESOF", args, 1, "15.20")
        value = args[0]
        return V::Aggregate.of(:set, []) if value.equal?(V::INDETERMINATE)
        return V::Aggregate.of(:set, []) unless value.is_a?(V::Instance) && @population

        roles = @population.instances.each_value.flat_map do |record|
          reference_roles(record, value.id)
        end
        V::Aggregate.of(:set, roles.uniq.sort)
      end

      # 15.21 SIN (V:NUMBER) : REAL
      def sin(args)
        Math.sin(unary_number(args, "SIN", "15.21"))
      end

      # 15.22 SIZEOF (V:AGGREGATE OF GENERIC) : INTEGER. ARRAY: the
      # declared number of elements in the aggregation data type;
      # BAG/LIST/SET: the actual number of elements.
      def sizeof(args)
        aggregate = unary_aggregate(args, "SIZEOF", "15.22")
        return aggregate.elements.size unless aggregate.kind == :array

        declared_array_size(aggregate)
      end

      def declared_array_size(aggregate)
        bounds = aggregate.bounds
        return V::INDETERMINATE unless bounds&.low && bounds.high

        bounds.high - bounds.low + 1
      end

      # 15.23 SQRT (V:NUMBER) : REAL; condition V >= 0.0
      def sqrt(args)
        value = unary_number(args, "SQRT", "15.23")
        raise Error, "SQRT: condition V >= 0.0 violated (15.23)" if value.negative?

        Math.sqrt(value)
      end

      # 15.24 TAN (V:NUMBER) : REAL. At an angle n*pi/2 with n odd the
      # result is indeterminate.
      def tan(args)
        angle = unary_number(args, "TAN", "15.24")
        return V::INDETERMINATE if odd_right_angle?(angle)

        Math.tan(angle)
      end

      # 15.25 TYPEOF (V:GENERIC) : SET OF STRING. Values answer their
      # simple and aggregation data types; entity instances answer the
      # entity keyword and supertype closure plus SELECT membership and
      # the declared named-type chain; aggregates and enumerations
      # answer their defined-type chains, interface-qualified names
      # and enumeration extensions (named types are qualified by their
      # schema through the USE / REFERENCE interface chain). An
      # indeterminate V yields the empty set.
      def typeof_value(args)
        expect_arity("TYPEOF", args, 1, "15.25")
        value = args[0]
        return V::Aggregate.of(:set, []) if value.equal?(V::INDETERMINATE)

        V::Aggregate.of(:set, type_names(value).uniq)
      end

      # 15.26 USEDIN (T:GENERIC ENTITY; R:STRING) : BAG OF GENERIC
      # ENTITY. R is a fully qualified role SCHEMA.ENTITY.ATTRIBUTE;
      # the empty string reports every usage. An indeterminate T or R
      # yields the empty bag.
      def usedin(args)
        expect_arity("USEDIN", args, 2, "15.26")
        target = args[0]
        role = args[1]
        empty = V::Aggregate.of(:bag, [])
        return empty if target.equal?(V::INDETERMINATE) || role.equal?(V::INDETERMINATE)
        return empty unless target.is_a?(V::Instance) && @population

        role_name = expect_string("USEDIN", role, "15.26").upcase
        users = @population.instances.filter_map do |id, record|
          roles = reference_roles(record, target.id)
          next if roles.empty?
          next unless role_name.empty? || roles.include?(role_name)

          V::Instance.new(id: id.delete_prefix("#"), record: record)
        end
        V::Aggregate.of(:bag, users)
      end

      # 15.27 VALUE (V:STRING) : NUMBER. V shall contain an integer or
      # real literal (7.5.3); anything else yields indeterminate.
      def value_of(args)
        expect_arity("VALUE", args, 1, "15.27")
        text = expect_string("VALUE", args[0], "15.27")
        return text.to_i if INTEGER_LITERAL.match?(text)
        return real_literal_value(text) if REAL_LITERAL.match?(text)

        V::INDETERMINATE
      end

      # 15.28 VALUE_IN (C:AGGREGATE OF GENERIC; V:GENERIC) : LOGICAL.
      # Indeterminate C or V yields unknown; a matching element yields
      # true; an indeterminate element yields unknown; else false.
      def value_in(args)
        expect_arity("VALUE_IN", args, 2, "15.28")
        aggregate = args[0]
        value = args[1]
        return V::Logical.unknown if aggregate.equal?(V::INDETERMINATE) || value.equal?(V::INDETERMINATE)

        elements = expect_aggregate("VALUE_IN", aggregate, "15.28").elements
        if elements.any? { |e| !e.equal?(V::INDETERMINATE) && EX.values_equal?(e, value) }
          return V::Logical.true_value
        end

        return V::Logical.unknown if elements.any? { |e| e.equal?(V::INDETERMINATE) }

        V::Logical.false_value
      end

      # 15.29 VALUE_UNIQUE (V:AGGREGATE OF GENERIC) : LOGICAL. An
      # indeterminate V yields unknown; value-equal elements yield
      # false; an indeterminate element yields unknown; else true.
      def value_unique(args)
        expect_arity("VALUE_UNIQUE", args, 1, "15.29")
        aggregate = args[0]
        return V::Logical.unknown if aggregate.equal?(V::INDETERMINATE)

        elements = expect_aggregate("VALUE_UNIQUE", aggregate, "15.29").elements
        known = elements.reject { |element| element.equal?(V::INDETERMINATE) }
        return V::Logical.false_value if duplicate_values?(known)
        return V::Logical.unknown if known.length != elements.length

        V::Logical.true_value
      end

      # Non-standard legacy extension: the [low, high] bound pair of an
      # evaluated aggregate (not in ISO 10303-11:2004 clause 15).
      def bounds(args)
        aggregate = unary_aggregate(args, "BOUNDS", "extension")
        V::Aggregate.of(:list, [1, aggregate.elements.size])
      end

      # ---- 15.9 FORMAT: symbolic representation ----

      def format_standard(number)
        number = V.unwrap(number)
        spec = number.is_a?(Integer) ? "7I" : "10.1E"
        format_symbolic(number, SYMBOLIC_FORMAT.match(spec))
      end

      # 15.9.1 [sign]width[.decimals]type. The width is the total number
      # of characters in the returned string (sign included, padding
      # with spaces unless the width starts with 0); if the body needs
      # more characters the body length wins. The sign character starts
      # the body: '-' for negatives, '+' for positive with sign '+',
      # a space for zero with sign '+'.
      def format_symbolic(number, match)
        sign_flag = match[1]
        width_text = match[2]
        decimals_text = match[3]
        type = match[4]
        width = width_text.to_i
        decimals = decimals_text&.to_i
        validate_symbolic_format!(type, width, decimals_text)
        zero_prefixed = width_text.start_with?("0") && width_text.length > 1
        magnitude = number.abs
        body = symbolic_body(type, magnitude, decimals, zero_prefixed)
        prefix = sign_prefix(number, sign_flag)
        pad_symbolic(prefix, body, width, zero_prefixed && type != "E")
      end

      def validate_symbolic_format!(type, width, decimals_text)
        case type
        when "I"
          if decimals_text
            raise Error, "FORMAT: I format shall not specify decimals (15.9.1)"
          end
          if width < 2
            raise Error, "FORMAT: I width shall be at least two (15.9.1)"
          end
        when "F"
          validate_fixed_width!(width, decimals_text)
        when "E"
          validate_exponential_width!(width, decimals_text)
        end
      end

      def validate_fixed_width!(width, decimals_text)
        if width < 4
          raise Error, "FORMAT: F width shall be at least four (15.9.1)"
        end
        return unless decimals_text && decimals_text.to_i < 1

        raise Error, "FORMAT: F decimals shall be at least one (15.9.1)"
      end

      def validate_exponential_width!(width, decimals_text)
        unless decimals_text
          raise Error, "FORMAT: E format requires decimals (15.9.1)"
        end
        if decimals_text.to_i < 1
          raise Error, "FORMAT: E decimals shall be at least one (15.9.1)"
        end
        return unless width < 7

        raise Error, "FORMAT: E width shall be at least seven (15.9.1)"
      end

      def symbolic_body(type, magnitude, decimals, zero_prefixed)
        case type
        when "I" then magnitude.round.to_s
        when "F" then format("%.#{decimals || 2}f", magnitude)
        when "E" then format_exponential(magnitude, decimals, zero_prefixed)
        end
      end

      # 15.9.1 E format: normalized mantissa with one digit before the
      # decimal point, uppercase E, signed exponent of at least two
      # digits. A zero-prefixed width forces the first two characters
      # of the mantissa to "0." (Table 20: 08.2E of 123.456789 is
      # 0.12E+02).
      def format_exponential(magnitude, decimals, zero_prefixed)
        mantissa, exponent = format("%.#{decimals}e", magnitude).split("e")
        mantissa = "0.#{mantissa.delete('.')[0, decimals]}" if zero_prefixed
        "#{mantissa}E#{exponent}"
      end

      def sign_prefix(number, sign_flag)
        return "-" if number.negative?
        return "+" if sign_flag == "+" && number.positive?
        return " " if sign_flag == "+"

        ""
      end

      def pad_symbolic(prefix, body, width, zero_fill)
        content = prefix + body
        return content if content.length >= width

        padding = width - content.length
        if zero_fill
          prefix + ("0" * padding) + body
        else
          (" " * padding) + content
        end
      end

      # ---- 15.9 FORMAT: picture representation ----

      def format_picture(number, picture)
        template, signed = picture_template(number, picture)
        decimal = picture_decimal(picture)
        integer_template, fraction_template = picture_parts(template, decimal)
        formatted = format("%.#{fraction_template.count('#')}f", number.abs)
        integer_digits, fraction_digits = formatted.split(".")
        result = fill_slots(integer_template, integer_digits || "0")
        if decimal
          fraction = fill_fraction(fraction_template, fraction_digits || "")
          result = "#{result}#{decimal}#{fraction}"
        end
        result = "-#{result}" if number.negative? && !signed
        result
      end

      # Table 21/22: '(' and ')' represent negation. Negative numbers
      # keep the parentheses; for non-negative numbers the parentheses
      # are ignored (Table 22: (###) of 10 displays ' 10 '). '+' and
      # '-' mark a sign position.
      def picture_template(number, picture)
        if picture.include?("(") && picture.include?(")")
          return [picture, true] if number.negative?

          [picture.sub("(", "").sub(")", " "), true]
        elsif (index = picture.index(/[+-]/))
          sign = picture_sign(number, picture[index])
          [picture[0...index] + sign + picture[(index + 1)..], true]
        else
          [picture, false]
        end
      end

      def picture_sign(number, placeholder)
        return "-" if number.negative?
        return " " if number.zero?

        placeholder == "+" ? "+" : " "
      end

      # 15.9.2: with both separators present, the first one is the
      # grouping character and the other is the decimal character;
      # with a single separator it is the decimal character.
      def picture_decimal(picture)
        dot = picture.index(".")
        comma = picture.index(",")
        return nil if dot.nil? && comma.nil?
        return dot ? "." : "," if dot.nil? || comma.nil?

        dot < comma ? "," : "."
      end

      def picture_parts(template, decimal)
        return [template, ""] unless decimal

        index = template.index(decimal)
        [template[0...index], template[(index + 1)..] || ""]
      end

      def fill_slots(template, digits)
        chars = template.chars
        slots = chars.each_index.select { |index| chars[index] == "#" }
        return template if slots.empty?

        overflow, filled = split_integer_digits(digits, slots.length)
        slots.each_with_index { |slot, position| chars[slot] = filled[position] }
        return chars.join if overflow.empty?

        chars.insert(slots.first, *overflow.chars).join
      end

      def split_integer_digits(digits, slot_count)
        return [digits, ""] if slot_count.zero?
        if digits.length > slot_count
          return [digits[0...(digits.length - slot_count)],
                  digits[(digits.length - slot_count)..]]
        end

        ["", digits.rjust(slot_count, " ")]
      end

      def fill_fraction(template, digits)
        chars = template.chars
        slots = chars.each_index.select { |index| chars[index] == "#" }
        return template if slots.empty?

        filler = digits.ljust(slots.length, "0")
        slots.each_with_index { |slot, position| chars[slot] = filler[position] || "0" }
        chars.join
      end

      # ---- 15.25 TYPEOF helpers ----

      def type_names(value)
        case value
        when V::Simple then simple_type_names(value)
        when V::Instance then instance_type_names(value)
        when Integer then %w[INTEGER NUMBER]
        when Float then %w[REAL NUMBER]
        when String then ["STRING"]
        when V::Binary then binary_type_names(value)
        when V::Logical then logical_type_names(value)
        when V::Aggregate then aggregate_type_names(value)
        when V::Enumeration then enumeration_type_names(value)
        else []
        end
      end

      def logical_type_names(value)
        names = value.value == V::LOGICAL_UNKNOWN ? ["LOGICAL"] : %w[BOOLEAN LOGICAL]
        leaf = value.value == V::LOGICAL_UNKNOWN ? :logical : :boolean
        (names + named_simple_declared_names(value, leaf)).uniq
      end

      def binary_type_names(value)
        (["BINARY"] + named_simple_declared_names(value, :binary)).uniq
      end

      # 15.25 for a simple value carrying declaration identity: the
      # defined-type chain names (schema-qualified through the interface
      # chain), the declared simple kind when it differs from the
      # value's own kind, the value's own simple type and its
      # generalizations; SELECT declarations in the chain add the
      # member types actually instantiated by the value.
      def simple_type_names(value)
        leaf = simple_value_leaf(value)
        names = named_simple_declared_names(value, leaf)
        names.concat(simple_leaf_names(value.simple_type))
        names.concat(simple_leaf_names(leaf))
        names.uniq
      end

      def simple_value_leaf(value)
        raw = V.unwrap(value)
        case raw
        when Integer then :integer
        when Float then :real
        when String then :string
        when V::Binary then :binary
        when V::Logical
          raw.value == V::LOGICAL_UNKNOWN ? :logical : :boolean
        end
      end

      # Simple simple-type names per 8.1: NUMBER generalizes INTEGER and
      # REAL; LOGICAL generalizes BOOLEAN.
      def simple_leaf_names(leaf)
        case leaf
        when :integer then %w[INTEGER NUMBER]
        when :real then %w[REAL NUMBER]
        when :number then %w[NUMBER]
        when :string then %w[STRING]
        when :binary then %w[BINARY]
        when :boolean then %w[BOOLEAN LOGICAL]
        when :logical then %w[LOGICAL]
        else []
        end
      end

      def named_simple_declared_names(value, leaf)
        declaration = value.declared_type
        return [] unless declaration

        chain = type_chain(declaration)
        names = chain.flat_map { |decl| resolver.names_for(decl) }
        chain.each do |decl|
          next unless select_declaration?(decl)

          names.concat(select_simple_member_names(decl, leaf))
        end
        names.uniq
      end

      # 15.25: for a SELECT declaration, the names of the select-list
      # types actually instantiated by the simple value: members whose
      # underlying simple type accepts the value's simple kind (12.11),
      # their defined-type chain names plus the member's simple data
      # type and generalizations.
      def select_simple_member_names(select_declaration, leaf)
        return [] if leaf.nil?

        select_member_declarations(select_declaration).flat_map do |member|
          select_simple_member_names_for(member, leaf, [])
        end.uniq
      end

      def select_simple_member_names_for(member, leaf, seen)
        return [] unless member.is_a?(Model::Declarations::Type)
        return [] if seen.include?(member)

        if member.underlying_type.is_a?(Model::DataTypes::Select)
          return select_member_declarations(member).flat_map do |inner|
            select_simple_member_names_for(inner, leaf, seen + [member])
          end
        end

        member_leaf = simple_leaf_of_declaration(member)
        return [] unless simple_accepts_kind?(member_leaf, leaf)

        type_chain(member).flat_map { |decl| resolver.names_for(decl) } +
          simple_leaf_names(member_leaf)
      end

      # The terminal simple data type kind of a defined type chain, or
      # nil when the chain does not reach a simple data type (8.1, 8.3.1).
      def simple_leaf_of_declaration(declaration, seen = [])
        return nil unless declaration.is_a?(Model::Declarations::Type)
        return nil if seen.include?(declaration)

        case declaration.underlying_type
        when Model::DataTypes::Integer then :integer
        when Model::DataTypes::Real then :real
        when Model::DataTypes::Number then :number
        when Model::DataTypes::String then :string
        when Model::DataTypes::Binary then :binary
        when Model::DataTypes::Boolean then :boolean
        when Model::DataTypes::Logical then :logical
        when Model::References::SimpleReference
          owner = TypeResolver.schema_of(declaration) || @schema
          resolved = resolver_for(owner).resolve(declaration.underlying_type.id)
          return nil unless resolved

          simple_leaf_of_declaration(resolved.declaration,
                                     seen + [declaration])
        end
      end

      # 12.11 assignment compatibility: INTEGER is compatible with REAL
      # and NUMBER, REAL with NUMBER.
      def simple_accepts_kind?(declared, value)
        return false if declared.nil? || value.nil?
        return true if declared == value
        return true if value == :integer && %i[real number].include?(declared)
        return true if value == :real && declared == :number

        false
      end

      def aggregate_type_name(kind)
        { list: "LIST", set: "SET", bag: "BAG", array: "ARRAY" }
          .fetch(kind) { kind.to_s.upcase }
      end

      def instance_type_names(value)
        names = record_keywords(value.record).flat_map do |keyword|
          entity_type_names(keyword)
        end
        names.concat(select_type_names(entity_keys(value.record)))
        names.concat(instance_declared_names(value))
        names.uniq
      end

      def record_keywords(record)
        if record.is_a?(Expressir::P21::ComplexRecord)
          Array(record.records).map(&:keyword)
        else
          [record.keyword]
        end
      end

      def entity_type_names(keyword)
        resolved = resolver.entity(keyword)
        return [keyword.to_s.upcase] unless resolved

        entity_closure_names(resolved.declaration)
      end

      def entity_closure_names(entity)
        ([entity] + Array(entity.supertype_closure)).flat_map do |candidate|
          [candidate.id.upcase] + type_names_for(candidate)
        end.uniq
      end

      def entity_keys(record)
        record_keywords(record).flat_map do |keyword|
          resolved = resolver.entity(keyword)
          if resolved
            ([resolved.declaration] +
              Array(resolved.declaration.supertype_closure))
              .map { |entity| entity.id.safe_downcase }
          else
            [keyword.to_s.safe_downcase]
          end
        end.uniq
      end

      # 15.25 SELECT membership: every select type visible in the
      # schema (local, interfaced and extensible extensions) whose
      # domain contains the value's entity.
      def select_type_names(entity_keys)
        names = []
        resolver.visible_types.each do |resolved|
          declaration = resolved.declaration
          next unless select_declaration?(declaration)
          next unless select_includes_entity?(declaration, entity_keys)

          names.concat(type_names_for(declaration))
        end
        names.uniq
      end

      def select_declaration?(declaration)
        declaration.is_a?(Model::Declarations::Type) &&
          declaration.underlying_type.is_a?(Model::DataTypes::Select)
      end

      def select_includes_entity?(declaration, entity_keys, seen = [])
        return false if seen.include?(declaration)

        select = declaration.underlying_type
        return false unless select.is_a?(Model::DataTypes::Select)

        members = select_member_declarations(declaration)
        return true if members.any? do |member|
          member_reaches_entity?(member, entity_keys)
        end

        return false unless select.extensible

        extension_declarations(declaration, Model::DataTypes::Select)
          .any? do |extension|
            select_includes_entity?(extension, entity_keys,
                                    seen + [declaration])
          end
      end

      # Leaf member declarations of a select: its own select list plus
      # the items of every select reached through BASED_ON (8.4.2).
      def select_member_declarations(declaration, seen = [])
        return [] if seen.include?(declaration)

        select = declaration.underlying_type
        return [] unless select.is_a?(Model::DataTypes::Select)

        owner = TypeResolver.schema_of(declaration) || @schema
        owner_resolver = resolver_for(owner)
        members = Array(select.items).filter_map do |item|
          name = item.respond_to?(:id) ? item.id : nil
          next unless name

          owner_resolver.resolve(name)&.declaration
        end
        base_ref = select.based_on
        if base_ref.respond_to?(:id) && base_ref.id
          base = owner_resolver.resolve(base_ref.id)&.declaration
          if base.is_a?(Model::Declarations::Type)
            members.concat(
              select_member_declarations(base, seen + [declaration]),
            )
          end
        end
        members
      end

      def member_reaches_entity?(member, entity_keys)
        case member
        when Model::Declarations::Entity
          entity_keys.include?(member.id.safe_downcase)
        when Model::Declarations::Type
          type_reaches_entity?(member, entity_keys, [])
        else false
        end
      end

      def type_reaches_entity?(member, entity_keys, seen)
        return false if seen.include?(member)

        underlying = member.underlying_type
        case underlying
        when Model::DataTypes::Select
          select_includes_entity?(member, entity_keys, seen)
        when Model::References::SimpleReference
          owner = TypeResolver.schema_of(member) || @schema
          resolved = resolver_for(owner).resolve(underlying.id)
          return false unless resolved

          member_reaches_entity?(resolved.declaration, entity_keys)
        else false
        end
      end

      # Declarations of +kind+ (Enumeration or Select) in the schemas
      # visible from the current schema that extend +base_declaration+
      # through a BASED_ON chain (8.4.1, 8.4.2).
      def extension_declarations(base_declaration, kind)
        resolver.visible_schemas.flat_map do |schema|
          Array(schema.types).select do |type|
            type.is_a?(Model::Declarations::Type) &&
              type.underlying_type.is_a?(kind) &&
              based_on_chain_includes?(type, base_declaration, [])
          end
        end.uniq
      end

      def based_on_chain_includes?(type, base_declaration, seen)
        return false if seen.include?(type)

        underlying = type.underlying_type
        base_ref = underlying.respond_to?(:based_on) ? underlying.based_on : nil
        name = base_ref.respond_to?(:id) ? base_ref.id : nil
        return false unless name

        owner = TypeResolver.schema_of(type) || @schema
        base_resolved = resolver_for(owner).resolve(name)
        return false unless base_resolved

        declaration = base_resolved.declaration
        return true if declaration.equal?(base_declaration)
        return false unless declaration.is_a?(Model::Declarations::Type)

        based_on_chain_includes?(declaration, base_declaration, seen + [type])
      end

      # The defined-type chain from +declaration+ following underlying
      # SimpleReference edges (cycle-safe).
      def type_chain(declaration)
        chain = []
        seen = {}.compare_by_identity
        current = declaration
        while current && !seen[current]
          seen[current] = true
          chain << current
          break unless current.is_a?(Model::Declarations::Type)

          underlying = current.underlying_type
          break unless underlying.is_a?(Model::References::SimpleReference)

          owner = TypeResolver.schema_of(current) || @schema
          resolved = resolver_for(owner).resolve(underlying.id)
          break unless resolved

          current = resolved.declaration
        end
        chain
      end

      # Qualified names of a declaration through the schema interface
      # chain; local declarations also keep their unqualified name (the
      # evaluator's established convention).
      def type_names_for(declaration)
        names = resolver.names_for(declaration)
        if local_declaration?(declaration)
          names = [declaration.id.upcase] + names
        end
        names.uniq
      end

      def local_declaration?(declaration)
        TypeResolver.schema_of(declaration).equal?(@schema)
      end

      def instance_declared_names(value)
        declaration = value.declared_type
        return [] unless declaration

        type_chain(declaration).flat_map do |decl|
          if decl.is_a?(Model::Declarations::Entity)
            entity_closure_names(decl)
          else
            type_names_for(decl)
          end
        end.uniq
      end

      def aggregate_type_names(value)
        names = []
        declaration = value.declared_type
        if declaration
          chain = type_chain(declaration)
          names.concat(chain.flat_map { |decl| resolver.names_for(decl) })
          chain.each do |decl|
            next unless select_declaration?(decl)

            names.concat(select_aggregate_member_names(decl, value.kind))
          end
        end
        names << aggregate_type_name(value.kind)
        names.uniq
      end

      def select_aggregate_member_names(select_declaration, kind)
        select_member_declarations(select_declaration).flat_map do |member|
          next [] unless member.is_a?(Model::Declarations::Type)
          next [] unless aggregate_type_chain?(member, kind)

          type_chain(member).flat_map { |decl| resolver.names_for(decl) }
        end
      end

      def aggregate_type_chain?(declaration, kind)
        underlying = declaration.underlying_type
        case underlying
        when Model::DataTypes::Array then kind == :array
        when Model::DataTypes::List then kind == :list
        when Model::DataTypes::Set then kind == :set
        when Model::DataTypes::Bag then kind == :bag
        when Model::References::SimpleReference
          owner = TypeResolver.schema_of(declaration) || @schema
          resolved = resolver_for(owner).resolve(underlying.id)
          resolved&.declaration.is_a?(Model::Declarations::Type) &&
            aggregate_type_chain?(resolved.declaration, kind)
        else false
        end
      end

      def enumeration_type_names(value)
        declaration = enum_entry_declaration(value)
        return [] unless declaration

        chain = type_chain(declaration)
        names = chain.flat_map { |decl| type_names_for(decl) }
        terminals = []
        chain.each do |decl|
          next unless decl.is_a?(Model::Declarations::Type)

          underlying = decl.underlying_type
          if underlying.is_a?(Model::DataTypes::Enumeration)
            terminals << decl
          elsif underlying.is_a?(Model::DataTypes::Select)
            terminals.concat(select_enum_members(decl, value.item))
          end
        end
        terminals.uniq(&:object_id).each do |terminal|
          names.concat(enumeration_family_names(terminal))
        end
        names.uniq
      end

      def enum_entry_declaration(value)
        declared = value.declared_type
        return declared if declared.is_a?(Model::Declarations::Type)

        return nil unless value.type

        resolver.type(value.type)&.declaration
      end

      # 15.25: the BASED_ON chain adds the base enumeration type
      # names; an extensible enumeration adds the names of all
      # enumeration data types extending it, recursively.
      def enumeration_family_names(terminal)
        names = []
        current = terminal
        seen = {}.compare_by_identity
        while current && !seen[current]
          seen[current] = true
          names.concat(type_names_for(current))
          underlying = current.underlying_type
          break unless underlying.is_a?(Model::DataTypes::Enumeration)

          based_on = underlying.based_on
          name = based_on.respond_to?(:id) ? based_on.id : nil
          break unless name

          owner = TypeResolver.schema_of(current) || @schema
          base = resolver_for(owner).resolve(name)&.declaration
          break unless base.is_a?(Model::Declarations::Type)

          current = base
        end
        names.concat(enumeration_extension_names(terminal))
        names.uniq
      end

      def enumeration_extension_names(terminal)
        enum = terminal.underlying_type
        return [] unless enum.is_a?(Model::DataTypes::Enumeration) &&
          enum.extensible

        names = []
        bases = [terminal]
        seen = {}.compare_by_identity
        until bases.empty?
          base = bases.shift
          next if seen[base]

          seen[base] = true
          extension_declarations(base, Model::DataTypes::Enumeration)
            .each do |extension|
              names.concat(type_names_for(extension))
              bases << extension if extension.underlying_type.extensible
            end
        end
        names
      end

      def select_enum_members(select_declaration, item)
        select_member_declarations(select_declaration).select do |member|
          member.is_a?(Model::Declarations::Type) &&
            enumeration_includes_item?(member, item, [])
        end
      end

      def enumeration_includes_item?(declaration, item, seen)
        return false if seen.include?(declaration)

        enum = declaration.underlying_type
        return false unless enum.is_a?(Model::DataTypes::Enumeration)
        if Array(enum.items).any? do |entry|
             entry.id&.safe_downcase == item&.safe_downcase
           end
          return true
        end

        based_on = enum.based_on
        name = based_on.respond_to?(:id) ? based_on.id : nil
        return false unless name

        owner = TypeResolver.schema_of(declaration) || @schema
        base = resolver_for(owner).resolve(name)&.declaration
        base.is_a?(Model::Declarations::Type) &&
          enumeration_includes_item?(base, item, seen + [declaration])
      end

      def find_entity(keyword)
        resolver.entity(keyword)&.declaration
      end

      def find_type(name)
        resolver.type(name)&.declaration
      end

      # ---- schema / interface resolution helpers ----

      def resolver
        @resolver ||= TypeResolver.new(@schema)
      end

      def resolver_for(schema)
        return resolver if schema.nil? || schema.equal?(@schema)

        (@resolvers ||= {}.compare_by_identity)[schema] ||=
          TypeResolver.new(schema)
      end

      # ---- 15.20 ROLESOF / 15.26 USEDIN role references ----

      def reference_roles(record, target_id)
        reference = "##{target_id}"
        partials = if record.is_a?(Expressir::P21::ComplexRecord)
                     record.records.map { |partial| [partial, true] }
                   else
                     [[record, false]]
                   end
        partials.flat_map do |partial, complex|
          values = Array(partial.params)
          role_slots(partial, complex).flat_map do |roles, index|
            params_reference?(values[index], reference) ? roles : []
          end
        end.uniq
      end

      # [role names, param index] in Part 21 slot order: a simple record
      # lists inherited attributes before the entity's own; a complex
      # partial record lists its own entity's explicit attributes.
      # Role names are the fully qualified SCHEMA.ENTITY.ATTRIBUTE names
      # of 15.20 for every schema-qualified name the entity carries
      # through the USE / REFERENCE interface chain (the
      # THIS_SCHEMA.LINE.START + THAT_SCHEMA.LINE.START duplication of
      # the 15.20 example).
      def role_slots(partial, complex)
        entity = find_entity(partial.keyword)
        return [] unless entity

        entries = if complex
                    explicit_attributes(entity).map { |attr| [entity, attr] }
                  else
                    (Array(entity.supertype_closure) + [entity]).flat_map do |owner|
                      explicit_attributes(owner).map { |attr| [owner, attr] }
                    end
                  end
        entries.each_with_index.map do |(owner, attribute), index|
          [role_names(owner, attribute), index]
        end
      end

      def explicit_attributes(entity)
        Array(entity.attributes)
          .select { |attr| attr.instance_of?(Model::Declarations::Attribute) }
      end

      def role_names(entity, attribute)
        resolver.names_for(entity).map do |name|
          "#{name}.#{attribute.id.upcase}"
        end.uniq
      end

      def params_reference?(param, reference)
        case param
        when String then param == reference
        when Array then param.any? { |item| params_reference?(item, reference) }
        when Expressir::P21::TypedValue
          params_reference?(param.value, reference)
        else false
        end
      end

      # ---- VALUE (15.27) literal parsing ----

      def real_literal_value(text)
        normalized = text.sub(/\.(?=[eE]|\z)/, ".0")
        Float(normalized)
      rescue ArgumentError
        V::INDETERMINATE
      end

      # ---- 15.29 VALUE_UNIQUE helper ----

      def duplicate_values?(elements)
        elements.each_with_index.any? do |element, index|
          elements[0...index].any? { |previous| EX.values_equal?(previous, element) }
        end
      end

      # 15.24 TAN helper: an odd multiple of pi/2 has a zero cosine.
      def odd_right_angle?(angle)
        return false unless angle.finite?

        Math.cos(angle).abs < 1e-12
      end

      # ---- shared argument helpers ----

      def propagates_indeterminate?(function, args)
        return false if INDETERMINATE_HANDLERS.include?(function)

        args.any? { |argument| argument.equal?(V::INDETERMINATE) }
      end

      def unary_number(args, name, clause)
        expect_arity(name, args, 1, clause)
        expect_number(name, args[0], clause)
      end

      def unary_aggregate(args, name, clause)
        expect_arity(name, args, 1, clause)
        expect_aggregate(name, args[0], clause)
      end

      def expect_arity(name, args, count, clause)
        return if args.length == count

        raise Error, "#{name}: expects #{count} argument(s), got " \
                     "#{args.length} (#{clause})"
      end

      def expect_number(name, value, clause)
        raw = V.unwrap(value)
        return raw if raw.is_a?(Numeric)

        raise Error, "#{name}: expected NUMBER, got #{EX.describe(value)} (#{clause})"
      end

      def expect_integer(name, value, clause)
        raw = V.unwrap(value)
        return raw if raw.is_a?(Integer)

        raise Error, "#{name}: expected INTEGER, got #{EX.describe(value)} (#{clause})"
      end

      def expect_string(name, value, clause)
        raw = V.unwrap(value)
        return raw if raw.is_a?(String)

        raise Error, "#{name}: expected STRING, got #{EX.describe(value)} (#{clause})"
      end

      def expect_binary(name, value, clause)
        return value if value.is_a?(V::Binary)

        raise Error, "#{name}: expected BINARY, got #{EX.describe(value)} (#{clause})"
      end

      def expect_aggregate(name, value, clause)
        return value if value.is_a?(V::Aggregate)

        raise Error, "#{name}: expected an aggregate, got #{EX.describe(value)} (#{clause})"
      end

      def expect_list(name, value, clause)
        return value if value.is_a?(V::Aggregate) && value.kind == :list

        got = value.is_a?(V::Aggregate) ? value.kind : EX.describe(value)
        raise Error, "#{name}: L shall be a LIST, got #{got} (#{clause})"
      end

      def logical(condition)
        condition ? V::Logical.true_value : V::Logical.false_value
      end
    end
  end
end
