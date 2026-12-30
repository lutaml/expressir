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

      # 15.10 HIBOUND (V:AGGREGATE OF GENERIC) : INTEGER. Evaluated
      # aggregate values do not carry declared bounds metadata; for
      # the values the evaluator builds this answers the element count
      # (the evaluated upper index), like HIINDEX.
      def hibound(args)
        unary_aggregate(args, "HIBOUND", "15.10").elements.size
      end

      # 15.11 HIINDEX (V:AGGREGATE OF GENERIC) : INTEGER
      def hiindex(args)
        unary_aggregate(args, "HIINDEX", "15.11").elements.size
      end

      # 15.12 LENGTH (V:STRING) : INTEGER
      def length_of(args)
        expect_arity("LENGTH", args, 1, "15.12")
        expect_string("LENGTH", args[0], "15.12").length
      end

      # 15.13 LOBOUND (V:AGGREGATE OF GENERIC) : INTEGER. Evaluated
      # aggregates have no declared lower index; bag/list/set answer
      # 1 (arrays' declared lower index is not tracked).
      def lobound(args)
        unary_aggregate(args, "LOBOUND", "15.13")
        1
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

      # 15.17 LOINDEX (V:AGGREGATE OF GENERIC) : INTEGER
      def loindex(args)
        unary_aggregate(args, "LOINDEX", "15.17")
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
      # of the population instances whose attribute values reference V.
      # An indeterminate V yields the empty set.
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

      # 15.22 SIZEOF (V:AGGREGATE OF GENERIC) : INTEGER
      def sizeof(args)
        unary_aggregate(args, "SIZEOF", "15.22").elements.size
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
      # entity keyword and supertype closure, plus the SELECT types
      # that include them. Declared defined-type names are not tracked
      # by the value model (documented limitation). An indeterminate V
      # yields the empty set.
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
        when V::Instance then instance_type_names(value)
        when Integer then %w[INTEGER NUMBER]
        when Float then %w[REAL NUMBER]
        when String then ["STRING"]
        when V::Binary then ["BINARY"]
        when V::Logical then logical_type_names(value)
        when V::Aggregate then [aggregate_type_name(value.kind)]
        when V::Enumeration then enumeration_type_names(value)
        else []
        end
      end

      def logical_type_names(value)
        value.value == V::LOGICAL_UNKNOWN ? ["LOGICAL"] : %w[BOOLEAN LOGICAL]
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
        entity = find_entity(keyword)
        return [keyword.to_s.upcase] unless entity

        ([entity] + Array(entity.supertype_closure)).flat_map do |candidate|
          [candidate.id.upcase, qualified_name(candidate)]
        end.uniq
      end

      def entity_keys(record)
        record_keywords(record).flat_map do |keyword|
          entity = find_entity(keyword)
          if entity
            ([entity] + Array(entity.supertype_closure)).map { |e| e.id.safe_downcase }
          else
            [keyword.to_s.safe_downcase]
          end
        end.uniq
      end

      def select_type_names(entity_keys)
        Array(@schema&.types).flat_map do |type_decl|
          next [] unless type_decl.underlying_type.is_a?(Model::DataTypes::Select)
          next [] unless select_members(type_decl).any? do |member|
            type_reaches_entity?(member, entity_keys)
          end

          [type_decl.id.upcase, qualified_name(type_decl)]
        end.uniq
      end

      def select_members(type_decl, seen = [])
        return [] if seen.include?(type_decl)

        select = type_decl.underlying_type
        return [] unless select.is_a?(Model::DataTypes::Select)

        names = Array(select.items).filter_map do |item|
          item.id&.safe_downcase if item.respond_to?(:id)
        end
        based_on = select.based_on
        if based_on.respond_to?(:id) && based_on.id
          parent = find_type(based_on.id)
          names.concat(select_members(parent, seen + [type_decl])) if parent
        end
        names.uniq
      end

      def type_reaches_entity?(name, entity_keys, seen = [])
        return true if entity_keys.include?(name)
        return false if seen.include?(name)

        type_decl = find_type(name)
        underlying = type_decl&.underlying_type
        return false unless underlying.is_a?(Model::References::SimpleReference)

        type_reaches_entity?(underlying.id.safe_downcase, entity_keys, seen + [name])
      end

      def enumeration_type_names(value)
        declaration = value.type && find_type(value.type)
        return [] unless declaration

        names = []
        seen = []
        current = declaration
        while current && !seen.include?(current)
          seen << current
          names << current.id.upcase
          names << qualified_name(current)
          underlying = current.underlying_type
          based_on = underlying.is_a?(Model::DataTypes::Enumeration) && underlying.based_on
          current = based_on.respond_to?(:id) && based_on.id ? find_type(based_on.id) : nil
        end
        names.uniq
      end

      def find_entity(keyword)
        Array(@schema&.entities).find do |entity|
          entity.id&.safe_downcase == keyword&.safe_downcase
        end
      end

      def find_type(name)
        Array(@schema&.types).find do |type|
          type.id&.safe_downcase == name&.safe_downcase
        end
      end

      def qualified_name(declaration)
        return declaration.id.upcase unless @schema&.id

        "#{@schema.id.upcase}.#{declaration.id.upcase}"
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
          role_slots(partial, complex).filter_map do |role, index|
            role if params_reference?(values[index], reference)
          end
        end.uniq
      end

      # [role, param index] in Part 21 slot order: a simple record
      # lists inherited attributes before the entity's own; a complex
      # partial record lists its own entity's explicit attributes.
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
          [role_name(owner, attribute), index]
        end
      end

      def explicit_attributes(entity)
        Array(entity.attributes)
          .select { |attr| attr.instance_of?(Model::Declarations::Attribute) }
      end

      def role_name(entity, attribute)
        [@schema&.id&.upcase, entity.id.upcase, attribute.id.upcase]
          .compact.join(".")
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
        return value if value.is_a?(Numeric)

        raise Error, "#{name}: expected NUMBER, got #{EX.describe(value)} (#{clause})"
      end

      def expect_integer(name, value, clause)
        return value if value.is_a?(Integer)

        raise Error, "#{name}: expected INTEGER, got #{EX.describe(value)} (#{clause})"
      end

      def expect_string(name, value, clause)
        return value if value.is_a?(String)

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
