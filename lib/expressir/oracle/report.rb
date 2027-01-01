# frozen_string_literal: true

require "fileutils"
require "json"

module Expressir
  module Oracle
    # Deterministic parity report for the live oracle differential
    # (issue #1096).
    #
    # The operation catalog and classified divergences mirror
    # docs/_guides/compat/oracle-verification.adoc. Live example results
    # are attached by `oracle_operation` RSpec metadata (see
    # tools/oracle_formatter.rb); examples without that metadata are the
    # binary-less golden checks and are summarized separately.
    module Report
      SCHEMA = "expressir-oracle-parity-report/v1"
      JSON_FILENAME = "oracle-parity-report.json"
      MARKDOWN_FILENAME = "oracle-parity-report.md"

      REQUIRED_OPERATIONS = [
        {
          "id" => "eengine.dot.interface",
          "oracle" => "eengine",
          "operation" => "interface graph",
          "invocation" => "eengine --dot -graph interface -mode arm_shortform " \
                          "-schema ... -stepmod ... [-iface use|ref] [-depth 1] " \
                          "[-prune leaf]",
          "expressir" => "Expressir::Express::InterfaceDot",
          "scope" => "required",
        }.freeze,
        {
          "id" => "eengine.dot.path",
          "oracle" => "eengine",
          "operation" => "path graph",
          "invocation" => "eengine --dot -graph path -mode arm_longform " \
                          "-schema small.exp -entity ...",
          "expressir" => "Expressir::Express::PathDot",
          "scope" => "required",
        }.freeze,
        {
          "id" => "eengine.dot.supertype",
          "oracle" => "eengine",
          "operation" => "supertype graph",
          "invocation" => "eengine --dot -graph supertype -mode arm_longform " \
                          "-schema small.exp -entity ...",
          "expressir" => "Expressir::Express::SupertypeDot",
          "scope" => "required",
        }.freeze,
        {
          "id" => "eengine.pretty",
          "oracle" => "eengine",
          "operation" => "pretty",
          "invocation" => "eengine --pretty -mode arm_longform -schema small.exp",
          "expressir" => "Expressir::Express::PrettyFormatter",
          "scope" => "required",
        }.freeze,
        {
          "id" => "eengine.cleanup_parens",
          "oracle" => "eengine",
          "operation" => "cleanup parens",
          "invocation" => "eengine --cleanup_parens -schema small.exp",
          "expressir" => "Expressir::Express::CleanupParens",
          "scope" => "required",
        }.freeze,
        {
          "id" => "eengine.compare",
          "oracle" => "eengine",
          "operation" => "compare",
          "invocation" => "eengine --compare -mode arm_longform " \
                          "-trial_schema ... -reference_schema ...",
          "expressir" => "Expressir::Express::SchemaCompare",
          "scope" => "required",
        }.freeze,
        {
          "id" => "eengine.patch",
          "oracle" => "eengine",
          "operation" => "patch",
          "invocation" => "eengine --patch -mode arm_longform " \
                          "-schema ... -patch_schema ...",
          "expressir" => "Expressir::Express::PatchSchema",
          "scope" => "required",
        }.freeze,
        {
          "id" => "eengine.patch_references",
          "oracle" => "eengine",
          "operation" => "patch references",
          "invocation" => "eengine --patch -mode arm_longform " \
                          "-schema rename-references.exp " \
                          "-patch_schema rename-references-patch.exp",
          "expressir" => "Expressir::Express::PatchSchema + PatchReferenceRewriter",
          "scope" => "required",
        }.freeze,
        {
          "id" => "eengine.validate",
          "oracle" => "eengine",
          "operation" => "population validation",
          "invocation" => "eengine --validate -schema validate_schema.exp " \
                          "-population population.p21",
          "expressir" => "Expressir::P21::Validator",
          "scope" => "required",
        }.freeze,
        {
          "id" => "eep.edition_gating",
          "oracle" => "eep",
          "operation" => "edition gating",
          "invocation" => "eep -2|-t|-o file.exp",
          "expressir" => "Expressir::Express::Dialect + Checker",
          "scope" => "required",
        }.freeze,
        {
          "id" => "eep.pretty",
          "oracle" => "eep",
          "operation" => "pretty",
          "invocation" => "eep -2|-t|-o -f file.exp",
          "expressir" => "Expressir::Express::PrettyFormatter",
          "scope" => "required",
        }.freeze,
        {
          "id" => "eep.comments",
          "oracle" => "eep",
          "operation" => "comment parsing (pretty export)",
          "invocation" => "eep -2 -c -f comments.exp",
          "expressir" => "remark preservation",
          "scope" => "required",
        }.freeze,
        {
          "id" => "eengine.corpus.srl_pretty",
          "oracle" => "eengine",
          "operation" => "SRL resource subset pretty",
          "invocation" => "eengine --pretty -mode resource -stepmod <corpus> " \
                          "-schema schemas/resources/<name>/<name>.exp",
          "expressir" => "Expressir::Express::PrettyFormatter + Parser",
          "scope" => "required",
        }.freeze,
        {
          "id" => "eengine.corpus.module_shtolo",
          "oracle" => "eengine",
          "operation" => "module subset SHTOLO longform",
          "invocation" => "eengine --concat_schema -mode arm_shortform ...; " \
                          "eengine --concat_compare -mode arm_concatenated ...",
          "expressir" => "Expressir::Express::Shtolo",
          "scope" => "required",
        }.freeze,
        {
          "id" => "eengine.corpus.module_longform",
          "oracle" => "eengine",
          "operation" => "module longform (description_assignment)",
          "invocation" => "eengine --concat_schema / --compare " \
                          "(description_assignment module)",
          "expressir" => "Expressir::Express::Shtolo",
          "scope" => "required",
        }.freeze,
      ].freeze

      EXCLUDED_OPERATIONS = [
        {
          "id" => "eep.legacy_xml",
          "oracle" => "eep",
          "operation" => "legacy EXPRESS XML export (-x, including -c -x)",
          "invocation" => "eep -2 [-c] -x file.exp",
          "expressir" => "Expressir::P28 (ISO 10303-28:2007 binding)",
          "scope" => "excluded",
          "reason" => "excluded from CI scope: non-required legacy EEP XML surface",
        }.freeze,
        {
          "id" => "eep.information",
          "oracle" => "eep",
          "operation" => "information messages (-i)",
          "invocation" => "eep -2 -i file.exp",
          "expressir" => "(no expressir counterpart)",
          "scope" => "excluded",
          "reason" => "excluded from CI scope: non-required EEP information surface",
        }.freeze,
        {
          "id" => "eep.reference_errors",
          "oracle" => "eep",
          "operation" => "reference error diagnostics (errors.em)",
          "invocation" => "eep -2 reference_error.exp",
          "expressir" => "Expressir::Express::Checker (check_unresolved_ref)",
          "scope" => "excluded",
          "reason" => "excluded from CI scope: non-required EEP errors.em compatibility",
        }.freeze,
      ].freeze

      CLASSIFIED_DIVERGENCES = [
        {
          "id" => "eengine-dot-supertype-cluster-layout",
          "oracle" => "eengine",
          "operation" => "eengine.dot.supertype",
          "classification" => "presentation_only",
          "resolution" => "canonical supertype graph comparison; semantically identical",
          "summary" => "eengine emits one subgraph cluster block per entity; " \
                       "expressir groups the schema's entities in one block — " \
                       "Graphviz merges duplicate subgraph names.",
        }.freeze,
        {
          "id" => "eengine-pretty-formatting",
          "oracle" => "eengine",
          "operation" => "eengine.pretty",
          "classification" => "presentation_only",
          "resolution" => "structural fingerprint contract",
          "summary" => "eengine sorts declarations, title-cases entity ids and " \
                       "aligns attributes; the round-trip fingerprint is the " \
                       "contract.",
        }.freeze,
        {
          "id" => "eengine-cleanup-parens-and-grouping",
          "oracle" => "eengine",
          "operation" => "eengine.cleanup_parens",
          "classification" => "standard_wins",
          "resolution" => "expressir emits canonical minimal parentheses " \
                          "(cleanup_parens contract)",
          "summary" => "inside AND grouping eengine keeps both paren layers of " \
                       "a doubly-parenthesized operand; expressir collapses to " \
                       "the canonical single layer.",
        }.freeze,
        {
          "id" => "eengine-patch-reference-rewrite",
          "oracle" => "eengine",
          "operation" => "eengine.patch_references",
          "classification" => "oracle_defect",
          "resolution" => "expressir rewrites RULE FOR / enumeration-member " \
                          "qualifiers and RENAME CONSTANT; required for a " \
                          "checker-clean schema",
          "summary" => "eengine 5.1.0 does not rewrite RULE ... FOR entity " \
                       "references or enumeration-member qualifiers " \
                       "(colour.red), and RENAME CONSTANT fails to find a " \
                       "declared constant; entity id case-folding is " \
                       "presentation only.",
        }.freeze,
        {
          "id" => "eengine-compare-patch-output-terminator",
          "oracle" => "eengine",
          "operation" => "eengine.compare",
          "classification" => "oracle_defect",
          "resolution" => "expressir patch schema requires the terminating ';'",
          "summary" => "eengine 5.1.0 writes a modified CONSTANT replacement " \
                       "without its terminating ';', so the emitted patch " \
                       "document cannot be re-parsed.",
        }.freeze,
        {
          "id" => "eengine-patch-pass2-command-order",
          "oracle" => "eengine",
          "operation" => "eengine.patch",
          "classification" => "oracle_limitation",
          "resolution" => "the committed patch fixture orders declarations " \
                          "before DELETE/RENAME commands",
          "summary" => "eengine 5.1.0 pass-2 parser fails when a patch " \
                       "command (DELETE/RENAME) precedes a declaration.",
        }.freeze,
        {
          "id" => "eengine-validate-parse-mode",
          "oracle" => "eengine",
          "operation" => "eengine.validate",
          "classification" => "oracle_defect",
          "resolution" => "recorded; expressir P21::Validator expectations " \
                          "pinned in golden validate.json",
          "summary" => "eengine --validate aborts with " \
                       "\"*PARSE-MODE* has invalid value NIL\" (exit 255) " \
                       "in 5.1.0: run-op :validate calls load-file without " \
                       "binding *parse-mode*.",
        }.freeze,
        {
          "id" => "eep-edition-deprecation-diagnostic",
          "oracle" => "eep",
          "operation" => "eep.edition_gating",
          "classification" => "standard_wins",
          "resolution" => "expressir emits check_dialect_deprecated per " \
                          "ISO 10303-11:2004 Annex K",
          "summary" => "EEP emits no deprecation diagnostic for inline " \
                       "SUPERTYPE OF under -2; expressir emits the Annex K " \
                       "deprecation warning.",
        }.freeze,
        {
          "id" => "eep-pretty-formatting",
          "oracle" => "eep",
          "operation" => "eep.pretty",
          "classification" => "presentation_only",
          "resolution" => "structural fingerprint contract",
          "summary" => "EEP pretty output differs in indentation and spacing " \
                       "around function return types; declaration inventory " \
                       "and structure match.",
        }.freeze,
        {
          "id" => "eep-comment-trailing-remark",
          "oracle" => "eep",
          "operation" => "eep.comments",
          "classification" => "expressir_superset",
          "resolution" => "expressir preserves all three remarks in place",
          "summary" => "EEP preserves declaration-attached line and block " \
                       "remarks but drops the trailing remark on an attribute " \
                       "declaration.",
        }.freeze,
        {
          "id" => "eep-legacy-xml-form",
          "oracle" => "eep",
          "operation" => "eep.legacy_xml",
          "classification" => "excluded_legacy_surface",
          "resolution" => "documented only; P28 covers ISO 10303-28:2007 " \
                          "default/configured binding",
          "summary" => "EEP -x emits the legacy <express language_version=\"2\"> " \
                       "XML form; expressir has no legacy exporter. Schema " \
                       "inventory agrees.",
        }.freeze,
        {
          "id" => "eep-information-lines",
          "oracle" => "eep",
          "operation" => "eep.information",
          "classification" => "excluded_legacy_surface",
          "resolution" => "documented only; tool surface difference",
          "summary" => "EEP -i prints four phase lines plus progress ticks; " \
                       "expressir has no counterpart.",
        }.freeze,
        {
          "id" => "eep-reference-error-stream",
          "oracle" => "eep",
          "operation" => "eep.reference_errors",
          "classification" => "excluded_legacy_surface",
          "resolution" => "expressir Checker flags the same schema with " \
                          "check_unresolved_ref",
          "summary" => "EEP exits 1 with a REFERENCE ERROR diagnostic on " \
                       "errors.em; the diagnostic stream compatibility is not " \
                       "required.",
        }.freeze,
      ].freeze

      ALL_OPERATIONS = (REQUIRED_OPERATIONS + EXCLUDED_OPERATIONS).freeze

      module_function

      def build(examples:)
        entries = Array(examples).map { |example| normalize_example(example) }
        known = ALL_OPERATIONS.to_h { |op| [op["id"], op] }
        unknown = entries.select do |example|
          id = example["oracle_operation"]
          id && !known.key?(id)
        end
        oracle_examples = entries.select do |example|
          id = example["oracle_operation"]
          id && known.key?(id)
        end
        golden_examples = entries.reject { |example| example["oracle_operation"] }

        covered = []
        skipped = []
        REQUIRED_OPERATIONS.each do |op|
          matched = matching_examples(oracle_examples, op["id"])
          if matched.empty?
            skipped << skipped_entry(
              op, "not executed in this run (oracle binary or corpus unavailable)"
            )
          elsif matched.any? { |example| example["status"] == "failed" }
            covered << covered_entry(op, matched, "failed")
          elsif matched.all? { |example| example["status"] == "pending" }
            reason = matched.filter_map { |example| example["skip_reason"] }.first ||
              "skipped"
            skipped << skipped_entry(op, reason)
          else
            covered << covered_entry(op, matched, "passed")
          end
        end

        EXCLUDED_OPERATIONS.each do |op|
          matched = matching_examples(oracle_examples, op["id"])
          entry = skipped_entry(op, op["reason"])
          if matched.any?
            entry["optional_examples"] = matched.map do |example|
              example_payload(example)
            end
          end
          skipped << entry
        end

        unknown.each do |example|
          skipped << {
            "id" => example["oracle_operation"],
            "oracle" => "unknown",
            "operation" => "unregistered oracle operation",
            "scope" => "unregistered",
            "reason" => "no catalog entry in Expressir::Oracle::Report",
            "examples" => [example_payload(example)],
          }
        end

        covered.sort_by! { |entry| entry["id"] }
        skipped.sort_by! { |entry| [entry["id"].to_s, entry["scope"].to_s] }
        divergences = CLASSIFIED_DIVERGENCES.sort_by { |entry| entry["id"] }

        {
          "schema" => SCHEMA,
          "oracles" => oracles,
          "summary" => build_summary(
            covered, skipped, oracle_examples, golden_examples, unknown, divergences
          ),
          "covered_operations" => covered,
          "skipped_operations" => skipped,
          "classified_divergences" => divergences,
        }
      end

      def render_json(report)
        "#{JSON.pretty_generate(report)}\n"
      end

      def render_markdown(report)
        lines = []
        lines << "# Oracle differential parity report"
        lines << ""
        lines << "Pinned oracles: #{oracle_line(report)}."
        lines << ""
        lines << "## Summary"
        lines << ""
        lines << "| Metric | Value |"
        lines << "| --- | --- |"
        summary_lines(report["summary"]).each do |label, value|
          lines << "| #{label} | #{value} |"
        end
        lines << ""
        lines << "## Covered operations"
        lines << ""
        lines << "| Operation | Oracle | Status | Examples |"
        lines << "| --- | --- | --- | --- |"
        report["covered_operations"].each do |op|
          lines << "| #{md(op['id'])} | #{md(op['oracle'])} | " \
                   "#{md(op['status'])} | #{op['examples'].size} |"
        end
        lines << "| — | — | — | — |" if report["covered_operations"].empty?
        lines << ""
        lines << "## Skipped operations"
        lines << ""
        lines << "| Operation | Oracle | Scope | Reason |"
        lines << "| --- | --- | --- | --- |"
        report["skipped_operations"].each do |op|
          lines << "| #{md(op['id'])} | #{md(op['oracle'])} | " \
                   "#{md(op['scope'])} | #{md(op['reason'])} |"
        end
        lines << "| — | — | — | — |" if report["skipped_operations"].empty?
        lines << ""
        lines << "## Classified divergences"
        lines << ""
        lines << "| ID | Oracle | Operation | Classification | Resolution |"
        lines << "| --- | --- | --- | --- | --- |"
        report["classified_divergences"].each do |entry|
          lines << "| #{md(entry['id'])} | #{md(entry['oracle'])} | " \
                   "#{md(entry['operation'])} | " \
                   "#{md(entry['classification'])} | " \
                   "#{md(entry['resolution'])} |"
        end
        lines << ""
        append_drift(lines, report)
        "#{lines.join("\n").rstrip}\n"
      end

      def write(report, dir:)
        FileUtils.mkdir_p(dir)
        json_path = File.join(dir, JSON_FILENAME)
        markdown_path = File.join(dir, MARKDOWN_FILENAME)
        File.write(json_path, render_json(report))
        File.write(markdown_path, render_markdown(report))
        { json: json_path, markdown: markdown_path }
      end

      def normalize_example(example)
        status = normalize_status(value(example, "status"))
        pending_message = value(example, "pending_message")
        exception = value(example, "exception")
        payload = {
          "oracle_operation" => value(example, "oracle_operation"),
          "full_description" => value(example, "full_description").to_s,
          "status" => status,
          "skip_reason" => normalize_text(pending_message),
        }
        if exception
          payload["failure"] = {
            "class" => value(exception, "class"),
            "message" => normalize_text(value(exception, "message")),
          }
        end
        payload
      end

      def normalize_status(status)
        case status.to_s
        when "passed", "failed" then status.to_s
        else "pending"
        end
      end

      def normalize_text(text)
        return nil if text.nil? || text.to_s.strip.empty?

        text.to_s
          .gsub(%r{(?<![\w./:~])/(?:[^\s"'`<>()\[\],;]+)}, "<path>")
          .strip
      end

      def matching_examples(examples, operation_id)
        examples
          .select { |example| example["oracle_operation"] == operation_id }
          .sort_by { |example| example["full_description"].to_s }
      end

      def covered_entry(operation, matched, status)
        {
          "id" => operation["id"],
          "oracle" => operation["oracle"],
          "operation" => operation["operation"],
          "invocation" => operation["invocation"],
          "expressir" => operation["expressir"],
          "scope" => operation["scope"],
          "status" => status,
          "divergences" => divergence_ids(operation["id"]),
          "examples" => matched.map { |example| example_payload(example) },
        }
      end

      def skipped_entry(operation, reason)
        {
          "id" => operation["id"],
          "oracle" => operation["oracle"],
          "operation" => operation["operation"],
          "invocation" => operation["invocation"],
          "expressir" => operation["expressir"],
          "scope" => operation["scope"],
          "reason" => reason,
        }
      end

      def example_payload(example)
        payload = {
          "description" => example["full_description"],
          "status" => example["status"],
        }
        payload["skip_reason"] = example["skip_reason"] if example["skip_reason"]
        payload["failure"] = example["failure"] if example["failure"]
        payload
      end

      def divergence_ids(operation_id)
        CLASSIFIED_DIVERGENCES.select do |entry|
          entry["operation"] == operation_id
        end.map { |entry| entry["id"] }
      end

      def oracles
        {
          "eengine" => {
            "version" => Pins::EENGINE_VERSION,
            "release_tag" => Pins::EENGINE_TAG,
            "release_source" => Pins::EENGINE_RELEASE_SOURCE,
          },
          "eep" => {
            "version" => Pins::EEP_VERSION,
            "release_tag" => Pins::EEP_TAG,
            "release_source" => Pins::EEP_RELEASE_SOURCE,
          },
        }
      end

      def build_summary(covered, skipped, oracle_examples, golden_examples,
                        unknown, divergences)
        failed = covered.select { |entry| entry["status"] == "failed" }
        {
          "drift_detected" => !failed.empty? || !unknown.empty?,
          "covered_operations" => covered.size,
          "passed_operations" => covered.size - failed.size,
          "failed_operations" => failed.size,
          "skipped_required_operations" =>
            skipped.count { |entry| entry["scope"] == "required" },
          "excluded_operations" =>
            skipped.count { |entry| entry["scope"] == "excluded" },
          "unregistered_operations" => unknown.size,
          "classified_divergences" => divergences.size,
          "oracle_examples" => status_counts(oracle_examples),
          "golden_checks" => status_counts(golden_examples),
        }
      end

      def status_counts(examples)
        {
          "total" => examples.size,
          "passed" => examples.count { |example| example["status"] == "passed" },
          "failed" => examples.count { |example| example["status"] == "failed" },
          "pending" => examples.count { |example| example["status"] == "pending" },
        }
      end

      def oracle_line(report)
        report["oracles"].map do |id, oracle|
          "#{id} #{oracle['version']} (`#{oracle['release_tag']}`)"
        end.join("; ")
      end

      def summary_lines(summary)
        [
          ["Drift detected", summary["drift_detected"] ? "yes" : "no"],
          ["Covered operations", summary["covered_operations"]],
          ["Passed operations", summary["passed_operations"]],
          ["Failed operations", summary["failed_operations"]],
          ["Skipped required operations", summary["skipped_required_operations"]],
          ["Excluded operations", summary["excluded_operations"]],
          ["Classified divergences", summary["classified_divergences"]],
          ["Oracle examples", example_count_line(summary["oracle_examples"])],
          ["Golden checks", example_count_line(summary["golden_checks"])],
        ]
      end

      def example_count_line(counts)
        "#{counts['total']} total, #{counts['passed']} passed, " \
          "#{counts['failed']} failed, #{counts['pending']} pending"
      end

      def append_drift(lines, report)
        failures = report["covered_operations"].select do |op|
          op["status"] == "failed"
        end
        unregistered = report["skipped_operations"].select do |op|
          op["scope"] == "unregistered"
        end
        return if failures.empty? && unregistered.empty?

        lines << ""
        lines << "## Drift"
        lines << ""
        failures.each do |op|
          op["examples"].each do |example|
            next unless example["status"] == "failed"

            message = example.dig("failure", "message").to_s.lines.first.to_s.strip
            lines << "- `#{op['id']}` — #{example['description']}: #{md(message)}"
          end
        end
        unregistered.each do |op|
          lines << "- unregistered oracle operation `#{op['id']}`"
        end
        lines << ""
      end

      def md(text)
        text.to_s.gsub("|", "\\|").gsub(/\s+/, " ").strip
      end

      def value(hash, key)
        if hash.key?(key.to_s)
          hash[key.to_s]
        else
          hash[key.to_sym]
        end
      end
    end
  end
end
