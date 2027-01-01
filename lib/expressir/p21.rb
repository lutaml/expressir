# frozen_string_literal: true

module Expressir
  # ISO 10303-21 exchange-structure support (TODO.eengine/06).
  module P21
    autoload :Population, "#{__dir__}/p21/population"
    autoload :Record, "#{__dir__}/p21/population"
    autoload :ComplexRecord, "#{__dir__}/p21/population"
    autoload :TypedValue, "#{__dir__}/p21/population"
    autoload :Enumeration, "#{__dir__}/p21/population"
    autoload :Binary, "#{__dir__}/p21/population"
    autoload :Builder, "#{__dir__}/p21/builder"
    autoload :SchemaIndex, "#{__dir__}/p21/schema_index"
    autoload :Validator, "#{__dir__}/p21/validator"
    autoload :Typing, "#{__dir__}/p21/typing"
    autoload :DatasetManifest, "#{__dir__}/p21/dataset_manifest"
    autoload :Receipt, "#{__dir__}/p21/receipt"
    autoload :Diff, "#{__dir__}/p21/diff"
    autoload :Parser, "#{__dir__}/p21/parser"
    autoload :Writer, "#{__dir__}/p21/writer"
    autoload :Json, "#{__dir__}/p21/json"
    autoload :Archive, "#{__dir__}/p21/archive"
    autoload :ArchiveError, "#{__dir__}/p21/archive"
    autoload :InvalidArchiveError, "#{__dir__}/p21/archive"
    autoload :MissingRootError, "#{__dir__}/p21/archive"
    autoload :MissingEntryError, "#{__dir__}/p21/archive"
    autoload :PathEscapeError, "#{__dir__}/p21/archive"
  end
end
