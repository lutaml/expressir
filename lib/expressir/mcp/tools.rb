# frozen_string_literal: true

module Expressir
  module Mcp
    # The MCP tool implementations, one class per tool.
    module Tools
      autoload :ParseSchema, "#{__dir__}/tools/parse_schema"
      autoload :Check, "#{__dir__}/tools/check"
      autoload :Format, "#{__dir__}/tools/format"
      autoload :ValidatePopulation, "#{__dir__}/tools/validate_population"
      autoload :ValidatePopulationSemantic,
               "#{__dir__}/tools/validate_population_semantic"
      autoload :TypePopulation, "#{__dir__}/tools/type_population"
      autoload :Xref, "#{__dir__}/tools/xref"
      autoload :Compare, "#{__dir__}/tools/compare"
      autoload :Patch, "#{__dir__}/tools/patch"
      autoload :Interop, "#{__dir__}/tools/interop"
      autoload :Evaluate, "#{__dir__}/tools/evaluate"
      autoload :P28, "#{__dir__}/tools/p28"
      autoload :Remarks, "#{__dir__}/tools/remarks"
      autoload :Session, "#{__dir__}/tools/session"
      autoload :SchemaInventory, "#{__dir__}/tools/schema_inventory"
      autoload :Coverage, "#{__dir__}/tools/coverage"
      autoload :ConcatSchema, "#{__dir__}/tools/concat_schema"
      autoload :CheckEquivalence, "#{__dir__}/tools/check_equivalence"
      autoload :DecomposeSchema, "#{__dir__}/tools/decompose_schema"
      autoload :FlattenSchema, "#{__dir__}/tools/flatten_schema"
      autoload :SliceSchema, "#{__dir__}/tools/slice_schema"
      autoload :Migrate, "#{__dir__}/tools/migrate"
      autoload :LspSymbols, "#{__dir__}/tools/lsp_symbols"
      autoload :LspInventory, "#{__dir__}/tools/lsp_inventory"
      autoload :LspRenameEdits, "#{__dir__}/tools/lsp_rename_edits"
    end
  end
end
