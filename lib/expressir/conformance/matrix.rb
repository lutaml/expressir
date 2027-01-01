# frozen_string_literal: true

require "json"
require "yaml"

module Expressir
  module Conformance
    # The public conformance matrix (issue #1068): one deterministic
    # JSON artifact assembled from the repository's own sources of
    # truth — the checker note catalog and clause citations, the
    # evaluator built-in matrix, the audited dialect change list, the
    # Part 21/28 conformance corpora, the interchange round-trip gates,
    # the LSP capability list and the engine-compat pins. Every count
    # is computed from those sources; nothing is hand asserted.
    #
    # Regenerate with `rake conformance:matrix`; the conformance-matrix
    # spec and `rake conformance:matrix:check` fail when the committed
    # artifacts drift.
    module Matrix
      SCHEMA_VERSION = 1
      JSON_PATH = "conformance-matrix.json"
      ADOC_PATH = "docs/_pages/conformance.adoc"

      P21_CORPUS = "spec/fixtures/p21/conformance"
      P21_FIXTURES = "spec/fixtures/p21"
      P28_FIXTURES = "spec/fixtures/p28"
      DIALECT_CHANGES = "spec/fixtures/dialects/iso-10303-11-2004-changes.yaml"

      P21_ANNEX_TITLES = {
        "E" => "Named DATA sections",
        "H" => "Complete exchange structure",
        "I" => "Anchors, references and SCHEMA_POPULATION",
        "J" => "EXPRESS-constant references",
      }.freeze

      P21_GATES = [
        {
          "id" => "parser-conformance",
          "status" => "implemented",
          "evidence" => [
            "lib/expressir/p21/parser.rb",
            "spec/expressir/p21/parser_conformance_spec.rb",
            "spec/expressir/p21/parg_parity_spec.rb",
            "docs/_guides/reference/p21.adoc",
          ],
        },
        {
          "id" => "population-validation",
          "status" => "implemented",
          "evidence" => [
            "lib/expressir/p21/validator.rb",
            "spec/expressir/p21/validator_spec.rb",
            "spec/expressir/p21/validator_annex_h_spec.rb",
            "docs/_guides/reference/p21.adoc",
          ],
        },
        {
          "id" => "archive-stpz",
          "status" => "implemented",
          "evidence" => [
            "lib/expressir/p21/archive.rb",
            "spec/expressir/p21/archive_spec.rb",
            "docs/_guides/reference/p21.adoc",
          ],
        },
        {
          "id" => "json-interchange",
          "status" => "implemented",
          "evidence" => [
            "lib/expressir/p21/json.rb",
            "spec/expressir/p21/json_interchange_spec.rb",
            "docs/_guides/reference/p21.adoc",
          ],
        },
      ].freeze

      # P28 conformance tiers by clause family. The configured binding
      # (clauses 8/10) carries no open residual: D-04 is closed with
      # the xs:year extension (P28::Year) and the external XML Schema
      # validation/declaration hooks (P28::Validation).
      P28_TIERS = [
        {
          "id" => "clause-7-default-binding",
          "clauses" => "7",
          "status" => "implemented",
          "evidence" => [
            "lib/expressir/p28/xsd.rb",
            "spec/expressir/p28/xsd_spec.rb",
            "docs/_pages/p28.adoc",
          ],
        },
        {
          "id" => "clause-8-10-configured-binding",
          "clauses" => "8, 10",
          "status" => "implemented",
          "evidence" => [
            "lib/expressir/p28/configuration.rb",
            "lib/expressir/p28/configured_uos.rb",
            "lib/expressir/p28/year.rb",
            "lib/expressir/p28/validation.rb",
            "spec/expressir/p28/configuration_spec.rb",
            "spec/expressir/p28/configured_uos_spec.rb",
            "spec/expressir/p28/xsd_configured_spec.rb",
            "spec/expressir/p28/configured_uos_residuals_spec.rb",
            "spec/expressir/p28/xsd_configured_residuals_spec.rb",
            "spec/expressir/p28/validation_spec.rb",
            "docs/_pages/p28.adoc",
            "docs/_guides/compat/interchange.adoc",
          ],
        },
        {
          "id" => "clause-9-uos",
          "clauses" => "9",
          "status" => "implemented",
          "evidence" => [
            "lib/expressir/p28/uos.rb",
            "spec/expressir/p28/uos_spec.rb",
            "spec/expressir/p28/uos_reader_spec.rb",
            "docs/_pages/p28.adoc",
          ],
        },
        {
          "id" => "clause-5-9.2.1-document-envelope",
          "clauses" => "5, 9.2.1",
          "status" => "implemented",
          "evidence" => [
            "lib/expressir/p28/document.rb",
            "spec/expressir/p28/document_spec.rb",
            "docs/_pages/p28.adoc",
          ],
        },
      ].freeze

      # Interchange round-trip gates. `status` reflects the documented
      # coverage: partial where the emitted format carries documented
      # mapping losses, implemented where the round-trip gate covers
      # the format's documented scope.
      INTEROP_GATES = [
        {
          "id" => "json-schema",
          "format" => "JSON Schema 2020-12",
          "status" => "implemented",
          "gate" => "Part 21 population JSON interchange validated against the " \
                    "exported schema (Annex H round trip) plus a resource-slice " \
                    "export sweep",
          "evidence" => [
            "lib/expressir/interop/json_schema.rb",
            "spec/expressir/interop/json_schema_spec.rb",
            "docs/_guides/interop/json-schema.adoc",
          ],
        },
        {
          "id" => "owl",
          "format" => "OWL 2 / RDF Turtle",
          "status" => "implemented",
          "gate" => "Entity classes, supertype subClassOf, defined types, " \
                    "attributes, SELECT union classes and enumeration " \
                    "individuals, plus SUPERTYPE OF / SUBTYPE_CONSTRAINT " \
                    "class axioms, DERIVED/INVERSE property characteristics, " \
                    "WHERE/UNIQUE and global Rule nodes (owl:hasKey for " \
                    "UNIQUE) and aggregate bound annotations; Turtle parsed " \
                    "and structurally validated by the deterministic " \
                    "OwlGate over construct fixtures, the SRL " \
                    "shape_aspect_definition_schema fixture and the gated " \
                    "corpus sweep",
          "evidence" => [
            "lib/expressir/interop/owl.rb",
            "spec/expressir/interop/owl_spec.rb",
            "spec/expressir/commands/export_owl_spec.rb",
            "spec/support/owl_gate.rb",
            "spec/fixtures/interop/owl/constructs.exp",
            "spec/fixtures/interop/owl/shape_aspect_definition_schema.exp",
            "docs/_guides/interop/owl-rdf.adoc",
          ],
        },
        {
          "id" => "xsd",
          "format" => "XML Schema (XSD)",
          "status" => "implemented",
          "gate" => "Clause 7 default-binding XSD validating emitted clause 9 " \
                    "uos end-to-end, plus the Expressir::Express::Xsd writer",
          "evidence" => [
            "lib/expressir/express/xsd.rb",
            "lib/expressir/p28/xsd.rb",
            "spec/expressir/commands/xsd_spec.rb",
            "spec/expressir/p28/xsd_spec.rb",
            "docs/_pages/p28.adoc",
          ],
        },
        {
          "id" => "express-g",
          "format" => "EXPRESS-G Annex D (DIM 0.2 + etassia SVG)",
          "status" => "partial",
          "gate" => "Entity-, schema- and page-level DIM 0.2 emitters " \
                    "(Annex D formation vocabulary with constraint and " \
                    "ONEOF/AND branch marks, hotspot links, page plan) " \
                    "validating against dim-0.2.schema.json; SVG is rendered " \
                    "by etassia from DIM 0.2 and the corpus dry-run/check " \
                    "verifies DIM documents, the SVG hotspot contract and " \
                    "manifest drift across ISO 10303 target schemas",
          "residuals" => [
            "SVG rendering and layout require an external etassia engine " \
            "with DIM 0.2 support (etassia/etassia#597, " \
            "etassia/etassia-rs#117); SVG specs skip with a notice on " \
            "engines that predate it",
            "Layout and label placement are owned by etassia/elkr: shared-" \
            "trunk ONEOF/AND branch junctions and the schema-level " \
            "arrow-headed name connectors of Annex D fig-d25 are not DIM " \
            "0.2 formations and are rendered as relationship-line labels",
          ],
          "evidence" => [
            "lib/expressir/express/expressg_exporter.rb",
            "lib/expressir/interop/expressg.rb",
            "lib/expressir/interop/expressg/corpus.rb",
            "lib/expressir/interop/expressg/renderer.rb",
            "lib/expressir/interop/expressg/remark_plan.rb",
            "lib/expressir/interop/expressg_svg.rb",
            "spec/expressir/interop/expressg/annex_d_spec.rb",
            "spec/expressir/interop/expressg/corpus_spec.rb",
            "spec/expressir/interop/expressg/entity_level_spec.rb",
            "spec/expressir/interop/expressg/schema_level_spec.rb",
            "spec/expressir/interop/expressg/pages_spec.rb",
            "spec/expressir/interop/expressg/page_plan_spec.rb",
            "spec/expressir/interop/expressg/renderer_spec.rb",
            "spec/expressir/interop/expressg/remark_plan_spec.rb",
            "spec/expressir/commands/export_expressg_spec.rb",
            "docs/_guides/interop/express-g-svg.adoc",
          ],
        },
        {
          "id" => "xmi",
          "format" => "UML 2.5.1 / XMI 2.5.1",
          "status" => "implemented",
          "gate" => "Deterministic UML classes, generalizations, " \
                    "properties, constraints (WHERE/UNIQUE/derived/subtype), " \
                    "generic types, operations (functions/procedures/rules), " \
                    "constants, package imports and cross-schema stubs, " \
                    "structurally validated against the XMI/UML subset",
          "evidence" => [
            "lib/expressir/interop/uml_xmi.rb",
            "spec/fixtures/uml_xmi/complete_schema.exp",
            "spec/expressir/interop/uml_xmi_spec.rb",
            "spec/expressir/commands/export_uml_xmi_spec.rb",
            "docs/_guides/interop/uml-xmi.adoc",
          ],
        },
        {
          "id" => "shtolo",
          "format" => "ISO 10303-11:2004 Annex G longform",
          "status" => "implemented",
          "gate" => "Annex G rule audit, bidirectional decomposition and " \
                    "equivalence checker, short -> long -> short round-trip " \
                    "corpus gate, eengine option parity against the committed " \
                    "fixtures, plus the corpus differential against the " \
                    "eengine reference longform (gated on the oracle binary)",
          "evidence" => [
            "lib/expressir/express/shtolo.rb",
            "lib/expressir/express/decomposer.rb",
            "lib/expressir/express/equivalence.rb",
            "lib/expressir/commands/decompose.rb",
            "lib/expressir/commands/equivalent.rb",
            "spec/fixtures/shtolo/annex-g-rules.md",
            "spec/expressir/express/shtolo_spec.rb",
            "spec/expressir/express/shtolo_annex_g_rule_audit_spec.rb",
            "spec/expressir/express/shtolo_corpus_differential_spec.rb",
            "spec/expressir/express/decomposer_spec.rb",
            "spec/expressir/express/equivalence_spec.rb",
            "spec/expressir/express/bidirectional_fidelity_spec.rb",
            "spec/expressir/express/shtolo_option_parity_spec.rb",
            "spec/expressir/express/roundtrip_corpus_spec.rb",
            "spec/expressir/commands/decompose_spec.rb",
            "spec/expressir/commands/equivalent_spec.rb",
            "docs/_guides/reference/shtolo.adoc",
            "docs/_guides/cli/decompose-equivalence.adoc",
            "docs/_guides/compat/oracle-verification.adoc",
          ],
        },
        {
          "id" => "mim",
          "format" => "MIM mapping (mapping.yaml / ELF 5006)",
          "status" => "partial",
          "gate" => "Typed mapping.yaml reader, ELF 5006 reference-path " \
                    "parser/validator and ARM-to-MIM instance verification",
          "residuals" => [
            "Classified upstream divergence: " \
            "annotated_3d_model_equivalence_inspection_result maps " \
            "Equivalence_notable_instance.comparing_elements and " \
            ".compared_elements to MAPPING_OF(External_representation_item); " \
            "the type is declared by External_representation_item_arm " \
            "(ISO/TS 10303-1779) and enters the extensible select family only " \
            "through the extender module annotated_3d_model_equivalence_shape " \
            "(ISO/TS 10303-1840), outside the base module's own interface " \
            "closure; the mapping validates cleanly once the extender closure " \
            "is included (ref_path_module_regression_spec.rb)",
          ],
          "evidence" => [
            "lib/expressir/mapping.rb",
            "lib/expressir/mapping/refpath.rb",
            "lib/expressir/mapping/instance_verification.rb",
            "spec/expressir/mapping_spec.rb",
            "spec/expressir/mapping/ref_path_spec.rb",
            "spec/expressir/mapping/ref_path_corpus_differential_spec.rb",
            "spec/expressir/mapping/ref_path_module_regression_spec.rb",
            "spec/expressir/mapping/instance_verification_spec.rb",
            "README.adoc",
          ],
        },
      ].freeze

      module_function

      def build(root: nil)
        root = resolve_root(root)
        sections = {
          "checker" => checker(root),
          "eval_builtins" => eval_builtins,
          "dialects" => dialects(root),
          "p21" => p21(root),
          "p28" => p28(root),
          "interop" => interop,
          "lsp" => lsp,
          "engine_compat" => engine_compat(root),
        }
        matrix = {
          "schema_version" => SCHEMA_VERSION,
          "generated_by" => "rake conformance:matrix",
          "summary" => summary(sections),
        }
        sections.each { |key, value| matrix[key] = value }
        matrix
      end

      def render_json(matrix)
        "#{JSON.pretty_generate(matrix)}\n"
      end

      def render_adoc(matrix)
        lines = [
          "---",
          "title: Conformance matrix",
          "nav_order: 11",
          "---",
          "",
          "= Conformance matrix",
          "",
          "// Generated by `rake conformance:matrix` from the repository's",
          "// sources of truth; the machine-readable twin is",
          "// `conformance-matrix.json` at the repository root.",
          "// Do not edit by hand; the conformance-matrix spec fails when",
          "// this file is stale.",
          "",
          "== Overview",
          "",
          "The per-release conformance snapshot for Expressir. Every count",
          "below is computed from the implementation at generation time.",
          "",
        ]
        summary_section(lines, matrix)
        checker_section(lines, matrix["checker"])
        eval_builtins_section(lines, matrix["eval_builtins"])
        dialects_section(lines, matrix["dialects"])
        p21_section(lines, matrix["p21"])
        p28_section(lines, matrix["p28"])
        interop_section(lines, matrix["interop"])
        lsp_section(lines, matrix["lsp"])
        engine_compat_section(lines, matrix["engine_compat"])
        lines.join("\n") << "\n"
      end

      def summary_section(lines, matrix)
        lines << "== Summary"
        lines << ""
        lines << "[cols=\"2,1\", options=\"header\"]"
        lines << "|==="
        lines << "| Metric | Value"
        matrix["summary"].each do |key, value|
          lines << "| #{humanize(key)} | #{value}"
        end
        lines << "|==="
        lines << ""
      end

      def checker_section(lines, checker)
        lines << "== Checker rules"
        lines << ""
        lines << "Source: `#{checker['source']}` — #{checker['note_count']} note ids, " \
                 "#{checker['call_site_count']} call sites."
        lines << ""
        lines << "[cols=\"2,1,1,3\", options=\"header\"]"
        lines << "|==="
        lines << "| Note id | Clause | Call sites | Description"
        checker["notes"].each do |note|
          lines << "| `#{note['id']}` | #{cell(note['clause'])} | " \
                   "#{note['call_sites']} | #{cell(note['description'])}"
        end
        lines << "|==="
        lines << ""
        families = checker["clause_families"]
          .map { |key, value| "`#{key}` (#{value})" }.join(", ")
        lines << "Clause families: #{families}."
        evidence_block(lines, checker["evidence"])
      end

      def eval_builtins_section(lines, builtins)
        lines << ""
        lines << "== Evaluator built-in matrix"
        lines << ""
        lines << "Source: `#{builtins['source']}` — #{builtins['counts']['standard']} " \
                 "standard built-ins and #{builtins['counts']['extensions']} extensions."
        lines << ""
        append_row_table(lines, "Constant", builtins["constants"])
        append_row_table(lines, "Function", builtins["functions"])
        append_row_table(lines, "Procedure", builtins["procedures"])
        append_row_table(lines, "Extension", builtins["extensions"], clause: false)
        evidence_block(lines, builtins["evidence"])
      end

      def append_row_table(lines, heading, rows, clause: true)
        columns = clause ? "1,1,1,2" : "1,1,2"
        lines << "[cols=\"#{columns}\", options=\"header\"]"
        lines << "|==="
        lines << (clause ? "| #{heading} | Clause | Status | Note" : "| #{heading} | Status | Note")
        rows.each do |row|
          name = "`#{row['name']}`"
          note = cell(row["note"])
          lines << if clause
                     "| #{name} | #{row['clause']} | #{row['status']} | #{note}"
                   else
                     "| #{name} | #{row['status']} | #{note}"
                   end
        end
        lines << "|==="
        lines << ""
      end

      def dialects_section(lines, dialects)
        lines << ""
        lines << "== Dialects"
        lines << ""
        lines << "Editions: #{dialects['editions'].map { |e| "`#{e}`" }.join(', ')}; " \
                 "default `#{dialects['default']}`. " \
                 "Dialect note ids: #{dialects['note_ids'].map { |n| "`#{n}`" }.join(', ')}. " \
                 "Migration mappings: #{dialects['migration_count']}/#{dialects['change_count']} " \
                 "audited changes (`Expressir::Express::DialectMigration`)."
        lines << ""
        lines << "[cols=\"1,2,1,1,2,3\", options=\"header\"]"
        lines << "|==="
        lines << "| Change | Construct | Clause | Edition | Note id | Migration"
        dialects["changes"].each do |change|
          edition = change["introduced_in"] || change["deprecated_in"]
          migration = change["migration"]
          migration_cell = if migration
                             "#{migration['direction']} — #{cell(migration['operation'])} " \
                               "(#{cell(migration['clause'])}, #{migration['status']})"
                           else
                             "—"
                           end
          lines << "| `#{change['id']}` | #{cell(change['construct'])} | " \
                   "#{cell(change['clause'])} | #{edition} | `#{change['note_id']}` | " \
                   "#{migration_cell}"
        end
        lines << "|==="
        evidence_block(lines, dialects["evidence"])
      end

      def p21_section(lines, p21)
        corpus = p21["corpus"]
        lines << ""
        lines << "== Part 21 conformance"
        lines << ""
        lines << "Corpus `#{corpus['path']}`: #{corpus['fixtures']} fixtures, " \
                 "#{corpus['baked_trees']} baked parse trees."
        lines << ""
        lines << "[cols=\"1,2,1,1,1\", options=\"header\"]"
        lines << "|==="
        lines << "| Annex | Scope | Fixtures | Baked trees | Status"
        corpus["tiers"].each do |tier|
          lines << "| #{tier['annex']} | #{cell(tier['title'])} | #{tier['count']} | " \
                   "#{tier['baked_trees']} | #{tier['status']}"
        end
        lines << "|==="
        lines << ""
        validator = p21["validator_fixtures"]
        validator_files = validator["files"].map { |file| "`#{file}`" }.join(", ")
        lines << "Validator fixtures (`#{validator['path']}`): " \
                 "#{validator['count']} files — #{validator_files}."
        lines << ""
        lines << "[cols=\"1,1\", options=\"header\"]"
        lines << "|==="
        lines << "| Gate | Status"
        p21["gates"].each do |gate|
          lines << "| `#{gate['id']}` | #{gate['status']}"
        end
        lines << "|==="
        evidence_block(lines, p21["evidence"])
      end

      def p28_section(lines, p28)
        lines << ""
        lines << "== Part 28 conformance"
        lines << ""
        fixtures = p28["fixtures"]
        fixture_files = fixtures["files"].map { |file| "`#{file}`" }.join(", ")
        lines << "Fixtures `#{fixtures['path']}`: #{fixtures['count']} files — " \
                 "#{fixture_files}."
        lines << ""
        lines << "[cols=\"1,2,1,2\", options=\"header\"]"
        lines << "|==="
        lines << "| Tier | Clauses | Status | Residuals"
        p28["tiers"].each do |tier|
          residuals = Array(tier["residuals"]).join(", ")
          lines << "| `#{tier['id']}` | #{tier['clauses']} | #{tier['status']} | " \
                   "#{residuals.empty? ? '—' : cell(residuals)}"
        end
        lines << "|==="
        lines << ""
        p28["tiers"].each do |tier|
          lines << ("* `#{tier['id']}` evidence: " +
            tier["evidence"].map { |path| "`#{path}`" }.join(", "))
        end
        evidence_block(lines, p28["evidence"])
      end

      def interop_section(lines, interop)
        lines << ""
        lines << "== Interchange round-trip gates"
        lines << ""
        lines << "#{interop['gate_count']} gates."
        lines << ""
        lines << "[cols=\"1,1,1,3,3\", options=\"header\"]"
        lines << "|==="
        lines << "| Gate | Format | Status | Round-trip gate | Residuals"
        interop["gates"].each do |gate|
          residuals = Array(gate["residuals"]).join(" ")
          lines << "| `#{gate['id']}` | #{cell(gate['format'])} | #{gate['status']} | " \
                   "#{cell(gate['gate'])} | #{residuals.empty? ? '—' : cell(residuals)}"
        end
        lines << "|==="
        lines << ""
        interop["gates"].each do |gate|
          lines << ("* `#{gate['id']}` evidence: " +
            gate["evidence"].map { |path| "`#{path}`" }.join(", "))
        end
      end

      def lsp_section(lines, lsp)
        lines << ""
        lines << "== Language server capabilities"
        lines << ""
        capabilities = lsp["capabilities"].map { |cap| "`#{cap}`" }.join(", ")
        lines << "Server `#{lsp['server']}`, position encoding " \
                 "`#{lsp['position_encoding']}`, #{lsp['capability_count']} " \
                 "capabilities: #{capabilities}."
        evidence_block(lines, lsp["evidence"])
      end

      def engine_compat_section(lines, compat)
        lines << ""
        lines << "== Engine compatibility pins"
        lines << ""
        lines << "[cols=\"1,3\", options=\"header\"]"
        lines << "|==="
        lines << "| Pin | Version"
        %w[engine_commit ext crates npm pypi].each do |key|
          lines << "| #{key} | `#{compat[key]}`"
        end
        lines << "|==="
        lines << ""
        lines << compat["note"]
        evidence_block(lines, compat["evidence"])
      end

      def evidence_block(lines, paths)
        lines << ""
        lines << "*Evidence:*"
        lines << ""
        paths.each { |path| lines << "* `#{path}`" }
        lines << ""
      end

      HUMANIZED = {
        "dialect_migrations" => "Dialect migration mappings",
        "eval_builtin_rows" => "Evaluator built-in rows",
        "eval_extensions" => "Evaluator extensions",
        "lsp_capabilities" => "LSP capabilities",
        "p21_corpus_fixtures" => "Part 21 corpus fixtures",
        "p21_baked_trees" => "Part 21 baked parse trees",
        "p28_fixtures" => "Part 28 fixtures",
      }.freeze

      def humanize(key)
        HUMANIZED.fetch(key.to_s) { key.to_s.split("_").join(" ").capitalize }
      end

      def cell(text)
        text.to_s.gsub("|") { "\\|" }.gsub(/\s*\n\s*/, " ")
      end

      def resolve_root(root)
        File.expand_path(root || Expressir.root_path.to_s)
      end

      def checker(_root)
        entries = Expressir::Reference::NoteCatalog.entries
        citations = Expressir::ValidationReceipt::Clauses::CLAUSE_CITATIONS
        rules = Expressir::Express::CheckSarif::RULES
        notes = entries.keys.sort.map do |id|
          {
            "id" => id,
            "clause" => citations[id],
            "call_sites" => entries[id],
            "description" => rules.dig(id, :description),
            "status" => "implemented",
          }
        end
        {
          "source" => "Expressir::Reference::NoteCatalog",
          "status" => "implemented",
          "note_count" => notes.size,
          "call_site_count" => notes.sum { |note| note["call_sites"] },
          "clause_families" => clause_families(notes),
          "notes" => notes,
          "evidence" => [
            "lib/expressir/reference/note_catalog.rb",
            "lib/expressir/validation_receipt.rb",
            "lib/expressir/express/check_sarif.rb",
            "docs/_guides/reference/checker-notes.adoc",
            "spec/expressir/reference/note_catalog_spec.rb",
          ],
        }
      end

      def clause_families(notes)
        notes.group_by { |note| clause_family(note["clause"]) }
          .transform_values(&:size)
          .sort
          .to_h
      end

      def clause_family(clause)
        return "unspecified" if clause.nil? || clause.empty?
        return "Annex K" if clause.start_with?("Annex")

        clause.split(/[,\s]/).first.split(".").first
      end

      def eval_builtins
        matrix = Expressir::Eval::BuiltinMatrix
        constants = builtin_rows(matrix::CONSTANTS)
        functions = builtin_rows(matrix::FUNCTIONS)
        procedures = builtin_rows(matrix::PROCEDURES)
        extensions = matrix::EXTENSIONS.map do |row|
          entry = { "name" => row.name, "status" => row.status }
          entry["note"] = row.note if row.note
          entry
        end
        {
          "source" => "Expressir::Eval::BuiltinMatrix",
          "status" => "implemented",
          "counts" => {
            "constants" => constants.size,
            "functions" => functions.size,
            "procedures" => procedures.size,
            "standard" => constants.size + functions.size + procedures.size,
            "extensions" => extensions.size,
          },
          "constants" => constants,
          "functions" => functions,
          "procedures" => procedures,
          "extensions" => extensions,
          "evidence" => [
            "lib/expressir/eval/builtin_matrix.rb",
            "docs/_guides/compat/eval-builtin-matrix.adoc",
            "spec/expressir/eval/builtin_matrix_spec.rb",
          ],
        }
      end

      def builtin_rows(rows)
        rows.map do |row|
          entry = {
            "name" => row.name,
            "clause" => row.clause,
            "status" => row.status,
          }
          entry["note"] = row.note if row.note
          entry
        end
      end

      def dialects(root)
        dialect = Expressir::Express::Dialect
        document = YAML.load_file(File.join(root, DIALECT_CHANGES))
        changes = document.fetch("changes").map do |change|
          entry = {
            "id" => change["id"],
            "construct" => change["construct"],
            "clause" => change["clause"],
            "note_id" => change["note_id"],
          }
          entry["introduced_in"] = change["introduced_in"] if change["introduced_in"]
          entry["deprecated_in"] = change["deprecated_in"] if change["deprecated_in"]
          if change["migration"]
            migration = change["migration"]
            entry["migration"] = {
              "direction" => migration["direction"],
              "clause" => migration["clause"],
              "status" => migration["status"] || "supported",
              "operation" => migration["operation"],
            }
          end
          entry
        end
        migrated = changes.count { |change| change["migration"] }
        {
          "source" => DIALECT_CHANGES,
          "status" => "implemented",
          "editions" => dialect::DIALECTS.map(&:to_s),
          "default" => dialect::DEFAULT.to_s,
          "note_ids" => dialect::NOTE_IDS.map(&:to_s).sort,
          "change_count" => changes.size,
          "migration_count" => migrated,
          "changes" => changes,
          "evidence" => [
            "lib/expressir/express/dialect.rb",
            "lib/expressir/express/dialect_migration.rb",
            "docs/_guides/reference/checker-notes.adoc",
            "docs/_guides/cli/migrate-schemas.adoc",
            "spec/expressir/express/dialect_spec.rb",
            "spec/expressir/express/dialect_migration_spec.rb",
            "spec/expressir/commands/migrate_spec.rb",
          ],
        }
      end

      def p21(root)
        corpus_dir = File.join(root, P21_CORPUS)
        corpus_files = Dir.glob(File.join(corpus_dir, "*.p21"))
          .map { |path| File.basename(path) }.sort
        trees = Dir.glob(File.join(corpus_dir, "*.tree.json"))
          .map { |path| File.basename(path) }.sort
        tiers = corpus_files.group_by { |name| annex_of(name) }
          .sort
          .map { |annex, files| p21_tier(annex, files, trees) }
        validator = fixture_names(root, P21_FIXTURES, "*.p21")
        {
          "status" => "implemented",
          "corpus" => {
            "path" => P21_CORPUS,
            "fixtures" => corpus_files.size,
            "baked_trees" => trees.size,
            "tiers" => tiers,
          },
          "validator_fixtures" => {
            "path" => P21_FIXTURES,
            "files" => validator,
            "count" => validator.size,
          },
          "gates" => copy_rows(P21_GATES),
          "evidence" => [
            "lib/expressir/p21/parser.rb",
            "docs/_guides/reference/p21.adoc",
          ],
        }
      end

      def p21_tier(annex, files, trees)
        {
          "annex" => annex,
          "title" => P21_ANNEX_TITLES.fetch(annex, "Annex #{annex}"),
          "fixtures" => files,
          "count" => files.size,
          "baked_trees" => files.count { |file| trees.include?(tree_name(file)) },
          "status" => "implemented",
          "evidence" => [
            "spec/expressir/p21/parser_conformance_spec.rb",
            "spec/expressir/p21/parg_parity_spec.rb",
          ],
        }
      end

      def annex_of(name)
        match = name.match(/\Aannex-([a-z])-\d+\.p21\z/)
        match ? match[1].upcase : "other"
      end

      def tree_name(name)
        name.sub(/\.p21\z/, ".tree.json")
      end

      def fixture_names(root, dir, pattern)
        Dir.glob(File.join(root, dir, pattern))
          .map { |path| File.basename(path) }.sort
      end

      def p28(root)
        fixtures = fixture_names(root, P28_FIXTURES, "*")
        tiers = copy_rows(P28_TIERS)
        {
          "status" => tiers.any? { |tier| tier["status"] == "partial" } ? "partial" : "implemented",
          "fixtures" => {
            "path" => P28_FIXTURES,
            "files" => fixtures,
            "count" => fixtures.size,
          },
          "tiers" => tiers,
          "evidence" => [
            "lib/expressir/p28",
            "docs/_pages/p28.adoc",
            "docs/_guides/compat/interchange.adoc",
          ],
        }
      end

      def interop
        gates = copy_rows(INTEROP_GATES)
        {
          "status" => gates.any? { |gate| gate["status"] == "partial" } ? "partial" : "implemented",
          "gate_count" => gates.size,
          "gates" => gates,
        }
      end

      def copy_rows(rows)
        rows.map do |row|
          row.each_with_object({}) do |(key, value), copy|
            copy[key] = value.is_a?(Array) ? value.dup : value
          end
        end
      end

      def lsp
        capabilities = Expressir::Lsp::Server.capabilities
        {
          "server" => "expressir-lsp",
          "position_encoding" => capabilities["positionEncoding"],
          "capability_count" => capabilities.size,
          "capabilities" => capabilities.keys.sort,
          "evidence" => [
            "lib/expressir/lsp/server.rb",
            "spec/expressir/lsp/server_spec.rb",
            "docs/_guides/reference/lsp.adoc",
          ],
        }
      end

      def engine_compat(root)
        manifest = JSON.parse(File.read(File.join(root, "ENGINE-COMPAT.json")))
        {
          "source" => "ENGINE-COMPAT.json",
          "engine_commit" => manifest["engine_commit"],
          "ext" => manifest["ext"],
          "crates" => manifest["crates"],
          "npm" => manifest["npm"],
          "pypi" => manifest["pypi"],
          "note" => "engine tiers only; gem release-train fields " \
                    "(rubygems, released_at) are excluded",
          "evidence" => [
            "ENGINE-COMPAT.json",
            "lib/expressir/tools/check_engine_compat.rb",
            "ext/expressir_core/Cargo.toml",
          ],
        }
      end

      def summary(sections)
        checker = sections["checker"]
        builtins = sections["eval_builtins"]
        dialects = sections["dialects"]
        p21 = sections["p21"]
        p28 = sections["p28"]
        interop = sections["interop"]
        lsp = sections["lsp"]
        {
          "checker_note_ids" => checker["note_count"],
          "checker_call_sites" => checker["call_site_count"],
          "eval_builtin_rows" => builtins["counts"]["standard"],
          "eval_extensions" => builtins["counts"]["extensions"],
          "dialect_changes" => dialects["change_count"],
          "dialect_migrations" => dialects["migration_count"],
          "p21_corpus_fixtures" => p21["corpus"]["fixtures"],
          "p21_baked_trees" => p21["corpus"]["baked_trees"],
          "p28_fixtures" => p28["fixtures"]["count"],
          "interop_gates" => interop["gate_count"],
          "interop_implemented" => interop["gates"].count { |gate| gate["status"] == "implemented" },
          "interop_partial" => interop["gates"].count { |gate| gate["status"] == "partial" },
          "lsp_capabilities" => lsp["capability_count"],
        }
      end
    end
  end
end
