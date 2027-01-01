# frozen_string_literal: true

require "thor"

module Expressir
  module Commands
    # `expressir concat-compare REFERENCE REVISED` (eengine
    # `--concat_compare` parity): compare two concatenated or expanded
    # EXPRESS artifacts — files carrying several SCHEMA sections, such as
    # `expressir expand` output — as schema sets.
    #
    # A thin alias over `Compare`: all schemas of each file are compared
    # by schema id, so schema additions/removals and the declaration-level
    # differences inside shared schemas land in the same `schema.changes`
    # report as `compare`. In eengine terms REFERENCE is
    # `-reference_schema` and REVISED is `-trial_schema`.
    class ConcatCompare < Compare
      def run(base_path, revised_path)
        ensure_file!(base_path, label: "reference file")
        ensure_file!(revised_path, label: "revised file")
        super
      end
    end
  end
end
