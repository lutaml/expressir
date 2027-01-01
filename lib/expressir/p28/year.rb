# frozen_string_literal: true

module Expressir
  module P28
    # 10.2.13.2 map="xs:year" lexical mapping (D-04).
    #
    # The standard lists xs:year as a permitted map value for EXPRESS
    # INTEGER and records that choosing year also affects the encoding,
    # but the 9.5 preamble hook points at XML Schema Part 2, which
    # defines no year datatype, and clause 9 defines no lexical form
    # for xs:year; 9.5.3 covers the XML Schema integer subtypes, which
    # xs:year is not. Expressir closes the residual with an explicit,
    # documented extension:
    #
    # - the derived schema declares a target-namespace simpleType
    #   "xs-year" restricting xs:string with the LEXICAL_PATTERN
    #   (-?(0[0-9]{3}|[1-9][0-9]{3,}): an optional minus sign and a
    #   four-digit year 0000-0999, or four or more digits from 1000 —
    #   the W3C XML Schema gYear lexical core without a timezone);
    # - the uos writer encodes the INTEGER value in that lexical form:
    #   2026 -> "2026", 5 -> "0005", -5 -> "-0005", 12345 -> "12345";
    # - the uos reader accepts the canonical year lexical form and the
    #   9.5.3 integer fallback form (-?[0-9]+), raising UsageError for
    #   any other lexical value.
    #
    # The sign is the EXPRESS integer sign (not an ISO 8601 expanded
    # year or proleptic BCE year offset): -5 encodes as "-0005".
    module Year
      # The xs:year lexical pattern (XML Schema regex syntax: no
      # non-capturing groups).
      LEXICAL_PATTERN = "-?(0[0-9]{3}|[1-9][0-9]{3,})"
      LEXICAL = /\A#{LEXICAL_PATTERN}\z/
      INTEGER_FALLBACK = /\A-?[0-9]+\z/

      # The target-namespace simpleType declaration name bound to the
      # map value xs:year. "xs-year" cannot collide with an
      # EXPRESS-derived name (EXPRESS identifiers have no hyphen).
      TYPE_NAME = "xs-year"

      module_function

      # Encodes an EXPRESS INTEGER value as the xs:year lexical form.
      def encode(value)
        number = value.is_a?(Integer) ? value : Integer(value.to_s.strip, 10)
        sign = number.negative? ? "-" : ""
        "#{sign}#{number.abs.to_s.rjust(4, '0')}"
      rescue ArgumentError, TypeError
        raise Expressir::UsageError,
              "invalid INTEGER value #{value.inspect} for map=\"xs:year\""
      end

      # Decodes an xs:year lexical value (or the 9.5.3 integer
      # fallback form) to an Integer.
      def decode(text)
        lexical = text.to_s.strip
        return lexical.to_i if lexical.match?(LEXICAL)
        return lexical.to_i if lexical.match?(INTEGER_FALLBACK)

        raise Expressir::UsageError,
              "invalid xs:year lexical value '#{text}' " \
              "(expected #{LEXICAL_PATTERN})"
      end
    end
  end
end
