# frozen_string_literal: true

module Expressir
  module Eval
    # The built-in conformance matrix (TODO.compat/07; audited in
    # issue #1005): the ISO 10303-11:2004 built-ins — clause 14
    # constants, clause 15 functions and clause 16 procedures — each
    # row cited per clause with its coverage status in Expressir::Eval.
    # Non-standard dispatches (ATAN2, BOUNDS) are listed separately as
    # extensions. The generated matrix
    # (docs/_guides/compat/eval-builtin-matrix.adoc) is produced by
    # this table; the spec mutation-tests every implemented function
    # and procedure against its clause example.
    module BuiltinMatrix
      Row = Struct.new(:name, :clause, :status, :note, keyword_init: true)

      IMPLEMENTED = "implemented"
      EXTENSION = "extension"

      CONSTANTS = [
        Row.new(name: "CONST_E", clause: "14.1", status: IMPLEMENTED),
        Row.new(name: "?", clause: "14.2", status: IMPLEMENTED,
                note: "indeterminate value"),
        Row.new(name: "FALSE", clause: "14.3", status: IMPLEMENTED),
        Row.new(name: "PI", clause: "14.4", status: IMPLEMENTED),
        Row.new(name: "SELF", clause: "14.5", status: IMPLEMENTED,
                note: "bound by Rules and instance contexts"),
        Row.new(name: "TRUE", clause: "14.6", status: IMPLEMENTED),
        Row.new(name: "UNKNOWN", clause: "14.7", status: IMPLEMENTED),
      ].freeze

      FUNCTIONS = [
        Row.new(name: "ABS", clause: "15.1", status: IMPLEMENTED),
        Row.new(name: "ACOS", clause: "15.2", status: IMPLEMENTED),
        Row.new(name: "ASIN", clause: "15.3", status: IMPLEMENTED),
        Row.new(name: "ATAN", clause: "15.4", status: IMPLEMENTED,
                note: "V1/V2 arctangent; single-argument extension kept"),
        Row.new(name: "BLENGTH", clause: "15.5", status: IMPLEMENTED),
        Row.new(name: "COS", clause: "15.6", status: IMPLEMENTED),
        Row.new(name: "EXISTS", clause: "15.7", status: IMPLEMENTED),
        Row.new(name: "EXP", clause: "15.8", status: IMPLEMENTED),
        Row.new(name: "FORMAT", clause: "15.9", status: IMPLEMENTED,
                note: "symbolic 15.9.1, picture 15.9.2, standard 15.9.3"),
        Row.new(name: "HIBOUND", clause: "15.10", status: IMPLEMENTED,
                note: "declared upper index (ARRAY) / upper bound (BAG, LIST, SET); " \
                      "indeterminate when unbounded or undeclared"),
        Row.new(name: "HIINDEX", clause: "15.11", status: IMPLEMENTED,
                note: "declared upper index (ARRAY) / actual element count"),
        Row.new(name: "LENGTH", clause: "15.12", status: IMPLEMENTED),
        Row.new(name: "LOBOUND", clause: "15.13", status: IMPLEMENTED,
                note: "declared lower index (ARRAY) / lower bound (BAG, LIST, SET), 0 if undeclared"),
        Row.new(name: "LOG", clause: "15.14", status: IMPLEMENTED),
        Row.new(name: "LOG2", clause: "15.15", status: IMPLEMENTED),
        Row.new(name: "LOG10", clause: "15.16", status: IMPLEMENTED),
        Row.new(name: "LOINDEX", clause: "15.17", status: IMPLEMENTED,
                note: "declared lower index (ARRAY) / 1 (BAG, LIST, SET)"),
        Row.new(name: "NVL", clause: "15.18", status: IMPLEMENTED),
        Row.new(name: "ODD", clause: "15.19", status: IMPLEMENTED),
        Row.new(name: "ROLESOF", clause: "15.20", status: IMPLEMENTED,
                note: "SCHEMA.ENTITY.ATTRIBUTE roles incl. USE/REFERENCE interface chains"),
        Row.new(name: "SIN", clause: "15.21", status: IMPLEMENTED),
        Row.new(name: "SIZEOF", clause: "15.22", status: IMPLEMENTED,
                note: "declared element count (ARRAY) / actual element count"),
        Row.new(name: "SQRT", clause: "15.23", status: IMPLEMENTED),
        Row.new(name: "TAN", clause: "15.24", status: IMPLEMENTED,
                note: "odd multiples of pi/2 yield indeterminate"),
        Row.new(name: "TYPEOF", clause: "15.25", status: IMPLEMENTED,
                note: "simple (incl. defined-type chains over simple types), aggregate, " \
                      "entity closure + SELECT membership, extensible enumerations, " \
                      "USE/REFERENCE interface names"),
        Row.new(name: "USEDIN", clause: "15.26", status: IMPLEMENTED,
                note: "role filter SCHEMA.ENTITY.ATTRIBUTE (interface-chained); empty R reports " \
                      "every usage"),
        Row.new(name: "VALUE", clause: "15.27", status: IMPLEMENTED,
                note: "7.5.3 literal grammar; non-literals yield ?"),
        Row.new(name: "VALUE_IN", clause: "15.28", status: IMPLEMENTED,
                note: "unknown on an indeterminate element"),
        Row.new(name: "VALUE_UNIQUE", clause: "15.29", status: IMPLEMENTED,
                note: "false beats unknown on duplicate elements"),
      ].freeze

      PROCEDURES = [
        Row.new(name: "INSERT", clause: "16.1", status: IMPLEMENTED,
                note: "0 <= P <= SIZEOF(L)"),
        Row.new(name: "REMOVE", clause: "16.2", status: IMPLEMENTED,
                note: "1 <= P <= SIZEOF(L)"),
      ].freeze

      EXTENSIONS = [
        Row.new(name: "ATAN2", clause: "extension", status: EXTENSION,
                note: "quadrant-aware two-argument arctangent"),
        Row.new(name: "BOUNDS", clause: "extension", status: EXTENSION,
                note: "evaluated aggregates: [1, size]"),
      ].freeze

      ROWS = (CONSTANTS + FUNCTIONS + PROCEDURES).freeze

      module_function

      def to_adoc
        lines = [
          "= Eval built-in function matrix",
          "",
          "Coverage of the ISO 10303-11 clause 14 constants, clause 15",
          "functions and clause 16 procedures in `Expressir::Eval`,",
          "generated from `Expressir::Eval::BuiltinMatrix`.",
          "Non-standard extensions are listed separately.",
          "",
        ]
        lines.concat(table("Constant", CONSTANTS))
        lines << ""
        lines.concat(table("Function", FUNCTIONS))
        lines << ""
        lines.concat(table("Procedure", PROCEDURES))
        lines << ""
        lines.concat(extension_table)
        lines.join("\n") << "\n"
      end

      def table(heading, rows)
        lines = [
          "[cols=\"1,1,1,2\"]",
          "|===",
          "| #{heading} | Clause | Status | Note",
        ]
        rows.each do |row|
          lines << "| `#{row.name}` | #{row.clause} | #{row.status} | #{row.note} |"
        end
        lines << "|==="
        lines
      end

      def extension_table
        lines = [
          "[cols=\"1,1,2\"]",
          "|===",
          "| Extension | Status | Note",
        ]
        EXTENSIONS.each do |row|
          lines << "| `#{row.name}` | #{row.status} | #{row.note} |"
        end
        lines << "|==="
        lines
      end
    end
  end
end
