# frozen_string_literal: true

module Expressir
  module Reference
    # Catalog of Checker note ids, generated from the checker source so
    # the published guide cannot drift from the implementation.
    class NoteCatalog
      CHECKER_PATH = File.expand_path("../express/checker.rb", __dir__)
      NOTE_CALL = /note!\(:([a-z0-9_]+)/
      CHECK_SYMBOL = /:(check_[a-z0-9_]+)/
      # Symbols starting with check_ that are not note ids: the Core
      # bind predicate named in checker.rb.
      NON_NOTE_SYMBOLS = %w[check_model_hash].freeze

      class << self
        def checker_path
          CHECKER_PATH
        end

        # Note ids are either literal note!(:id) arguments or check_*
        # symbols handed to the check_type_ref / check_entity_ref
        # helpers (which forward them to note!). Both shapes are tallied
        # from code lines (comments stripped).
        def entries
          tally = Hash.new(0)
          File.read(CHECKER_PATH).each_line do |line|
            code = line.split("#", 2).first
            code.scan(CHECK_SYMBOL).flatten.each do |id|
              tally[id] += 1 unless NON_NOTE_SYMBOLS.include?(id)
            end
            code.scan(NOTE_CALL).flatten.each do |id|
              tally[id] += 1 unless id.start_with?("check_")
            end
          end
          tally.sort.to_h
        end

        def ids
          entries.keys
        end

        def render_adoc
          lines = [
            "= Checker note-id catalog",
            "",
            "// Generated from lib/expressir/express/checker.rb by",
            "// `rake reference:notes`. Do not edit by hand; the reference",
            "// spec fails when this file is stale.",
            "",
            "== Purpose",
            "",
            "Every note id the Checker can raise, with the number of call",
            "sites in the implementation. New checks use `:check_*` ids;",
            "the conformance-derived ids (`:check_expr_*`, `:check_dialect_*`)",
            "cite their clause in the note message.",
            "",
            '[cols="3,1", options="header"]',
            "|===",
            "| Note id | Call sites",
            "",
            *entries.map { |id, count| "| `#{id}` | #{count}" },
            "|===",
            "",
            "The catalog covers #{ids.size} note ids.",
            "",
          ]
          lines.join("\n")
        end
      end
    end
  end
end
