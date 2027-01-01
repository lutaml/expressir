require "thor"
require "yaml"

module Expressir
  class Cli < Thor
    # Exit with error code on command failures
    def self.exit_on_failure?
      true
    end

    desc "format PATH", "pretty print EXPRESS schema located at PATH"
    method_option :profile, type: :string,
                            desc: "Formatting profile: 'iso' (ISO/TC 184/SC 4) or 'elf' (ELF Pretty Print)",
                            default: "iso"
    method_option :indent, type: :numeric,
                           desc: "Indentation width (ELF profile only)",
                           default: 4
    method_option :provenance, type: :boolean,
                               desc: "Include provenance information (ELF profile only)",
                               default: true
    def format(path, _thor_options = nil)
      Expressir::Commands::Format.new(options).run(path)
    end

    desc "clean PATH", "Strip remarks and prettify EXPRESS schema at PATH"
    method_option :output, type: :string,
                           desc: "Output file path (defaults to stdout)"
    def clean(path, _thor_options = nil)
      Expressir::Commands::Clean.new(options).run(path)
    end

    desc "fix PATH",
         "Rewrite self-schema-qualified references (#125) in the EXPRESS schema at PATH"
    method_option :output, type: :string,
                           aliases: "-o",
                           desc: "Output file path (defaults to stdout)"
    def fix(path, _thor_options = nil)
      Expressir::Commands::Fix.new(options).run(path)
    end

    desc "migrate PATH",
         "Migrate an EXPRESS schema between ISO 10303-11 editions (1994 <-> 2004)"
    long_desc <<~DESC
      Rewrites an EXPRESS schema from one ISO 10303-11 edition to the other.

      1994 -> 2004 rewrites the Annex K deprecated inline supertype
      constraints (`SUPERTYPE OF (...)`) to SUBTYPE_CONSTRAINT declarations.

      2004 -> 1994 folds EXTENSIBLE/BASED_ON enumerations and selects
      (Annex G G.2.3/G.2.4), moves SUBTYPE_CONSTRAINT supertype
      expressions, ABSTRACT SUPERTYPE and TOTAL_OVER back to the entity
      (G.2.5), converts bare ABSTRACT and GENERIC_ENTITY parameters and
      locals (G.2.6), and reports unsupported constructs with clause
      citations instead of guessing.

      Exits 1 when an unsupported construct leaves the migration
      incomplete; diagnostics go to stderr (or the JSON report).
    DESC
    method_option :from, type: :string,
                         desc: "Source edition: '1994' or '2004' (or 10303-11:1994/2004)"
    method_option :to, type: :string,
                       desc: "Target edition: '1994' or '2004' (or 10303-11:1994/2004)"
    method_option :output, type: :string,
                           aliases: "-o",
                           desc: "Output file path (defaults to stdout)"
    method_option :format, type: :string, default: "express",
                           desc: "Output format: express (default) or json"
    def migrate(path, _thor_options = nil)
      Expressir::Commands::Migrate.new(options).run(path)
    end

    desc "expand PATH",
         "Concatenate the interface closure of PATH into one .exp artifact"
    method_option :output, type: :string,
                           aliases: "-o",
                           desc: "Output file path (defaults to stdout)"
    method_option :manifest, type: :string,
                             desc: "ELF schema manifest YAML defining where schemas live " \
                                   "(primary resolution mode)"
    method_option :stepmod, type: :string,
                            desc: "STEPmod checkout root — explicit opt-in to directory-" \
                                  "convention resolution as the fallback"
    def expand(path, _thor_options = nil)
      Expressir::Commands::Expand.new(options).run(path)
    end

    desc "flatten PATH",
         "Flatten the interface closure of PATH into an ISO 10303-11:1994 longform schema"
    method_option :output, type: :string,
                           aliases: "-o",
                           desc: "Output file path (defaults to stdout)"
    method_option :longform_name, type: :string,
                                  desc: "Longform SCHEMA id (default: <root>_lf)"
    method_option :extenders, type: :string,
                              desc: "Extensible type handling: 'all' (default, fold every " \
                                    "extender in the closure per Annex G.2.3/G.2.4) or " \
                                    "'none' (leave extensible types as declared)"
    method_option :manifest, type: :string,
                             desc: "ELF schema manifest YAML defining where schemas live " \
                                   "(primary resolution mode)"
    method_option :stepmod, type: :string,
                            desc: "STEPmod checkout root — explicit opt-in to directory-" \
                                  "convention resolution as the fallback"
    method_option :typeof, type: :boolean, default: false,
                           desc: "Prepend a TYPEOF comment to every entity (the " \
                                 "supertype chain plus admitting SELECT types)"
    def flatten(path, _thor_options = nil)
      Expressir::Commands::Flatten.new(options).run(path)
    end

    desc "slice PATH",
         "Extract the minimal declaration closure (slice) of PATH as short-form EXPRESS"
    method_option :roots, type: :string, aliases: "-r",
                          desc: "Comma-separated root declarations " \
                                "(name, kind:name, or Schema.name)"
    method_option :select, type: :string,
                           desc: "Selection spec file (YAML/JSON): root list or kind to names map"
    method_option :schema, type: :string,
                           desc: "Root schema id (default: the schema declared in PATH)"
    method_option :manifest, type: :string,
                             desc: "ELF schema manifest YAML defining where schemas live " \
                                   "(primary resolution mode)"
    method_option :stepmod, type: :string,
                            desc: "STEPmod checkout root — explicit opt-in to directory-" \
                                  "convention resolution as the fallback"
    method_option :output, type: :string, aliases: "-o",
                           desc: "Output file path (defaults to stdout)"
    method_option :format, type: :string, default: "express",
                           desc: "Output format: express (short-form EXPRESS, default) " \
                                 "or json (slice document with manifest)"
    method_option :metadata, type: :string,
                             desc: "Write optional metadata to PATH (dependency manifest " \
                                   "JSON, or DIM 0.2 with --metadata-format dim)"
    method_option :metadata_format, type: :string, default: "json",
                                    desc: "Metadata format: json (dependency manifest) or " \
                                          "dim (EXPRESS-G DIM 0.2 schema-level document)"
    method_option :strict, type: :boolean, default: false,
                           desc: "Fail when included declarations contain unresolved references"
    def slice(path)
      Expressir::Commands::Slice.new(options).run(path)
    end

    desc "decompose PATH",
         "Decompose a long-form EXPRESS schema into modular short-form schemas (USE FROM / REFERENCE FROM)"
    method_option :output, type: :string,
                           aliases: "-o",
                           desc: "Write the multi-schema document to PATH (defaults to stdout)"
    method_option :output_dir, type: :string,
                               desc: "Write one <schema>.exp file per decomposed schema into DIR"
    method_option :plan, type: :string,
                         desc: "YAML/JSON decomposition plan mapping schema ids to longform declaration names"
    method_option :root_name, type: :string,
                              desc: "Root schema id (default: the longform schema id or plan root)"
    method_option :unmunge, type: :boolean,
                            desc: "Restore <schema>_dot_<name> declarations to their original names"
    method_option :schema, type: :string,
                           desc: "Longform schema id to decompose when PATH declares several"
    def decompose(path, _thor_options = nil)
      Expressir::Commands::Decompose.new(options).run(path)
    end

    desc "equivalent SHORT [LONGFORM]",
         "Check semantic equivalence between a short-form closure and its longform schema"
    method_option :extenders, type: :string, default: "all",
                              desc: "Extensible type handling the longform was flattened with: all|none"
    method_option :prune, type: :boolean, default: true,
                          desc: "Whether the G.1.9 prune pass was applied (--no-prune disables)"
    method_option :typeof, type: :boolean, default: false,
                           desc: "Validate TYPEOF remarks on the longform entities"
    method_option :ignore_remarks, type: :boolean, default: false,
                                   desc: "Skip declaration remark comparison"
    method_option :format, type: :string, default: "text",
                           desc: "Report format: text or json"
    method_option :output, type: :string, aliases: "-o",
                           desc: "Write the report to PATH (defaults to stdout)"
    method_option :longform_name, type: :string,
                                  desc: "Longform SCHEMA id when LONGFORM is generated (default: <root>_lf)"
    method_option :engine, type: :string, default: "auto",
                           desc: "Flatten engine when LONGFORM is generated: auto, ruby or native"
    method_option :manifest, type: :string,
                             desc: "ELF schema manifest YAML defining where schemas live"
    method_option :stepmod, type: :string,
                            desc: "STEPmod checkout root — explicit opt-in to directory-convention resolution"
    method_option :schema, type: :string,
                           desc: "Short-form root schema id to compare (default: the schema declared in SHORT)"
    def equivalent(short_path, longform_path = nil)
      Expressir::Commands::Equivalent.new(options).run(short_path, longform_path)
    end

    desc "benchmark FILE_OR_YAML",
         "Benchmark schema loading performance for a file or list of files from YAML"
    method_option :ips, type: :boolean,
                        desc: "Use benchmark-ips for detailed statistics"
    method_option :verbose, type: :boolean, desc: "Show verbose output"
    method_option :save, type: :boolean, desc: "Save benchmark results to file"
    method_option :format, type: :string,
                           desc: "Output format (json, csv, default)"
    def benchmark(path, _thor_options = nil)
      Expressir::Commands::Benchmark.new(options).run(path)
    end

    desc "benchmark-cache FILE_OR_YAML", "Benchmark schema loading with caching"
    method_option :ips, type: :boolean,
                        desc: "Use benchmark-ips for detailed statistics"
    method_option :verbose, type: :boolean, desc: "Show verbose output"
    method_option :save, type: :boolean, desc: "Save benchmark results to file"
    method_option :format, type: :string,
                           desc: "Output format (json, csv, default)"
    method_option :cache_path, type: :string,
                               desc: "Path to store the cache file"
    def benchmark_cache(path, _thor_options = nil)
      Expressir::Commands::BenchmarkCache.new(options).run(path)
    end

    desc "mapping_validate PATH", "Validate <<express:...>> links in a module mapping.yaml against its ARM/MIM closure"
    def mapping_validate(path)
      Expressir::Commands::MappingValidate.new(options).run(path)
    end

    desc "xsd PATH", "Write an XML Schema rendering of the EXPRESS schema at PATH"
    method_option :output, type: :string, aliases: "-o",
                           desc: "Output file path (defaults to stdout)"
    def xsd(path)
      Expressir::Commands::Xsd.new(options).run(path)
    end

    desc "p28 SUBCOMMAND",
         "ISO 10303-28 XML binding commands (clause 7 default; clauses 8/10 configured)"
    subcommand "p28", Expressir::Commands::P28

    desc "export-json-schema PATH",
         "Write a JSON Schema rendering of the first EXPRESS schema at PATH"
    method_option :output, type: :string, aliases: "-o",
                           desc: "Output file path (defaults to stdout)"
    def export_json_schema(path)
      Expressir::Commands::ExportJsonSchema.new(options).run(path)
    end

    desc "export-owl PATH",
         "Write an OWL/Turtle rendering of the first EXPRESS schema at PATH"
    method_option :output, type: :string, aliases: "-o",
                           desc: "Output file path (defaults to stdout)"
    method_option :base_iri, type: :string,
                             desc: "Ontology IRI base (default: expressir.org/owl/<schema>#)"
    def export_owl(path)
      Expressir::Commands::ExportOwl.new(options).run(path)
    end

    desc "export-shacl PATH",
         "Write a W3C SHACL 1.0 shapes graph (or JSON-LD context) of the first EXPRESS schema at PATH"
    method_option :output, type: :string, aliases: "-o",
                           desc: "Output file path (defaults to stdout)"
    method_option :base_iri, type: :string,
                             desc: "IRI base (default: expressir.org/owl/<schema>#, OWL-compatible)"
    method_option :format, type: :string, default: "turtle",
                           desc: "Output format: turtle (SHACL shapes), jsonld (shapes in JSON-LD), context (JSON-LD @context)"
    def export_shacl(path)
      Expressir::Commands::ExportShacl.new(options).run(path)
    end

    desc "export-uml-xmi PATH",
         "Write a UML 2.5.1 / XMI 2.5.1 rendering of the first EXPRESS schema at PATH"
    method_option :output, type: :string, aliases: "-o",
                           desc: "Output file path (defaults to stdout)"
    def export_uml_xmi(path)
      Expressir::Commands::ExportUmlXmi.new(options).run(path)
    end

    desc "export-expressg-svg PATH",
         "Write an EXPRESS-G SVG diagram of the first EXPRESS schema at PATH (etassia-rendered)"
    method_option :output, type: :string, aliases: "-o",
                           desc: "Output file path (defaults to stdout)"
    def export_expressg_svg(path)
      Expressir::Commands::ExportExpressgSvg.new(options).run(path)
    end

    desc "export-expressg PATH",
         "Write an EXPRESS-G Annex D DIM 0.2 document (or its etassia-rendered SVG) for a schema at PATH"
    method_option :format, type: :string,
                           desc: "Output format: dim (DIM 0.2 JSON, default) or svg (etassia-rendered)"
    method_option :schema, type: :string,
                           desc: "Schema id to export when PATH declares several"
    method_option :scope, type: :string,
                          desc: "Scope: entity (entity-level diagram, default) or schema (schema-level diagram)"
    method_option :page, type: :string,
                         desc: "Page selection: N (1-based page number) or all"
    method_option :all_pages, type: :boolean, default: false,
                              desc: "Emit every page of the automatic page plan"
    method_option :remark_plan, type: :boolean, default: false,
                                desc: "Emit one SVG per __expressg remark block at its image:: path, with a manifest"
    method_option :dry_run, type: :boolean, default: false,
                            desc: "With --remark-plan, validate and render pages without writing; print the manifest"
    method_option :output_dir, type: :string,
                               desc: "Directory root for generated page files and manifest"
    method_option :output, type: :string, aliases: "-o",
                           desc: "Output file path (single document only; defaults to stdout)"
    method_option :manifest, type: :string,
                             desc: "Manifest JSON path (default: <output-dir>/manifest.json, or stdout)"
    def export_expressg(path)
      Expressir::Commands::ExportExpressg.new(options).run(path)
    end

    desc "cleanup-parens PATH", "Minimize redundant parentheses in where rules; write the paren-clean EXPRESS"
    option :output, type: :string, aliases: "-o",
                    desc: "Output path (defaults to <path>-paren-clean.exp beside PATH)"
    def cleanup_parens(path)
      Expressir::Commands::CleanupParens.new(options).run(path)
    end

    desc "compare BASE REVISED", "Compare two EXPRESS files; write the schema.changes interchange report"
    option :output, type: :string, aliases: "-o",
                    desc: "Report path (defaults to stdout)"
    option :patch, type: :string,
                   desc: "Also write a PATCH_SCHEMA derived from the diff to PATH"
    def compare(base_path, revised_path)
      Expressir::Commands::Compare.new(options).run(base_path, revised_path)
    end

    desc "concat-compare BASE REVISED",
         "Compare two concatenated or expanded EXPRESS files (alias of compare over multi-schema artifacts)"
    option :output, type: :string, aliases: "-o",
                    desc: "Report path (defaults to stdout)"
    option :patch, type: :string,
                   desc: "Also write a PATCH_SCHEMA derived from the diff to PATH"
    def concat_compare(base_path, revised_path)
      Expressir::Commands::ConcatCompare.new(options).run(base_path, revised_path)
    end

    desc "patch BASE PATCH", "Apply an eengine-style patch schema to BASE; write the patched EXPRESS"
    option :output, type: :string, aliases: "-o",
                    desc: "Output path (defaults to <base>-patched.exp beside BASE)"
    def patch(base_path, patch_path)
      Expressir::Commands::Patch.new(options).run(base_path, patch_path)
    end

    desc "compare-arm-mim BASE_ARM REV_ARM BASE_MIM REV_MIM", "Compare the arm/mim pairs; write the module.xml-shaped changes document"
    option :output, type: :string, aliases: "-o",
                    desc: "Document path (defaults to stdout)"
    def compare_arm_mim(base_arm, revised_arm, base_mim, revised_mim)
      Expressir::Commands::CompareArmMim.new(options)
        .run(base_arm, revised_arm, base_mim, revised_mim)
    end

    desc "doctor DIR", "Assess a workspace for expressir readiness"
    option :emit_manifest, type: :string, desc: "Write a starter schema manifest listing the ready schemas"
    def doctor(path)
      Expressir::Commands::Doctor.new(options).run(path)
    end

    desc "xml-index DIR", "Write the SMRL index XML for every EXPRESS schema under DIR"
    method_option :output, type: :string, aliases: "-o",
                           desc: "Output file path (defaults to stdout)"
    def xml_index(path)
      Expressir::Commands::SmrlXmlIndex.new(options).run(path)
    end

    desc "dot PATH",
         "Write a GraphViz dot graph for the EXPRESS schema at PATH (eengine --dot parity)"
    method_option :graph, type: :string, default: "interface",
                          desc: "Graph type: interface (default), path, supertype, schema, or data (population)"
    method_option :output, type: :string, aliases: "-o",
                           desc: "Output file path (defaults to stdout)"
    method_option :schema, type: :string,
                           desc: "Schema id to graph when PATH declares several"
    method_option :iface, type: :string,
                          desc: "Interface edges to draw: use, ref, or both (default: both)"
    method_option :depth, type: :numeric,
                          desc: "Maximum interface levels to walk (integer >= 1)"
    method_option :prune, type: :string,
                          desc: "Comma-separated schema names to omit from the interface graph"
    method_option :entity, type: :string,
                           desc: "Declaration names: the path entities (path) or the entity (supertype)"
    method_option :population, type: :string,
                               desc: "Part 21 population file for --graph data"
    method_option :uf_color, type: :string,
                             desc: "USE FROM edge color (interface graph)"
    method_option :rf_color, type: :string,
                             desc: "REFERENCE FROM edge color (interface graph)"
    method_option :sub_color, type: :string,
                              desc: "Subtype edge color (path graph)"
    method_option :super_color, type: :string,
                                desc: "Supertype edge color (path graph)"
    method_option :attribute_color, type: :string,
                                    desc: "Attribute edge color (path graph)"
    method_option :select_color, type: :string,
                                 desc: "SELECT type color (path graph)"
    method_option :manifest, type: :string,
                             desc: "ELF schema manifest YAML defining where schemas live " \
                                   "(primary resolution mode)"
    method_option :stepmod, type: :string,
                            desc: "STEPmod checkout root — explicit opt-in to directory-" \
                                  "convention resolution as the fallback"
    method_option :dialect, type: :string,
                            desc: "ISO 10303-11 dialect (10303-11:1994 or 10303-11:2004)"
    def dot(path)
      Expressir::Commands::Dot.new(options).run(path)
    end

    desc "list PATH",
         "List the declarations of the EXPRESS schema at PATH (eengine --list parity)"
    method_option :output, type: :string, aliases: "-o",
                           desc: "Output file path (defaults to stdout)"
    method_option :xml_output, type: :boolean, default: false,
                               desc: "Emit the SMRL index XML " \
                                     "(<concatenated_express_file_content_list>) instead of " \
                                     "the text listing"
    method_option :mode, type: :string,
                         desc: "eengine mode for XML entity casing (arm_longform, " \
                               "mim_longform, ...; default: resource)"
    method_option :schema, type: :string,
                           desc: "List only the named schema when PATH declares several"
    method_option :manifest, type: :string,
                             desc: "ELF schema manifest YAML defining where schemas live " \
                                   "(primary resolution mode)"
    method_option :stepmod, type: :string,
                            desc: "STEPmod checkout root — explicit opt-in to directory-" \
                                  "convention resolution as the fallback"
    method_option :dialect, type: :string,
                            desc: "ISO 10303-11 dialect (10303-11:1994 or 10303-11:2004)"
    def list(path)
      Expressir::Commands::List.new(options).run(path)
    end

    desc "xref SCHEMA POPULATION",
         "Render the cross-reference report for an EXPRESS schema and a Part 21 population"
    method_option :format, type: :string, default: "eengine",
                           desc: "Report format: eengine (default), human/text, or json"
    method_option :output, type: :string, aliases: "-o",
                           desc: "Output file path (defaults to stdout)"
    method_option :manifest, type: :string,
                             desc: "ELF schema manifest YAML defining where schemas live " \
                                   "(primary resolution mode)"
    method_option :stepmod, type: :string,
                            desc: "STEPmod checkout root — explicit opt-in to directory-" \
                                  "convention resolution as the fallback"
    method_option :dialect, type: :string,
                            desc: "ISO 10303-11 dialect (10303-11:1994 or 10303-11:2004)"
    def xref(schema_path, population_path)
      Expressir::Commands::Xref.new(options).run(schema_path, population_path)
    end

    desc "validate SUBCOMMAND", "EXPRESS schema validation commands"
    subcommand "validate", Expressir::Commands::Validate

    desc "profile SUBCOMMAND",
         "Vertical profile commands (DPP/ESPR, AP242, IFC/IDS)"
    subcommand "profile", Expressir::Commands::Profile

    desc "population SUBCOMMAND", "Part 21 dataset validation commands"
    subcommand "population", Expressir::Commands::Population

    desc "receipt PATH...",
         "Emit a canonical-JSON clause-cited validation receipt for " \
         "EXPRESS files, or the unified workspace receipt for a YAML " \
         "workspace manifest"
    method_option :output, type: :string, aliases: "-o",
                           desc: "Receipt path (defaults to stdout)"
    method_option :dialect, type: :string,
                            desc: "ISO 10303-11 dialect (10303-11:1994 or 10303-11:2004)"
    method_option :no_timestamp, type: :boolean, default: false,
                                 desc: "Omit generated_at so identical inputs give byte-identical receipts"
    method_option :format, type: :string, default: "json",
                           desc: "Receipt format (json)"
    method_option :sign, type: :string,
                         desc: "Sign the receipt with an Ed25519 private key PEM file"
    def receipt(*paths)
      if paths.size == 1 &&
          Expressir::Commands::Receipt.workspace_manifest?(paths.first)
        Expressir::Commands::Receipt.new(options).run(paths.first)
      else
        Expressir::Commands::ValidationReceipt.new(options).run(*paths)
      end
    end

    desc "verify-receipt RECEIPT [FILES...]",
         "Verify a validation receipt: canonical digest, file digests, " \
         "re-run findings, and optional Ed25519 signature"
    method_option :key, type: :string, aliases: "-k",
                        desc: "Ed25519 public (or private) key PEM file"
    method_option :public_key, type: :string,
                               desc: "Alias for --key"
    method_option :format, type: :string, default: "text",
                           desc: "Output format (text, json)"
    method_option :verify_signature, type: :boolean, default: false,
                                     desc: "Require a valid embedded Ed25519 signature (needs --key)"
    def verify_receipt(receipt_path, *files)
      Expressir::Commands::VerifyReceipt.new(options).run(receipt_path, *files)
    end

    desc "coverage *PATH",
         "List EXPRESS entities and check documentation coverage"
    method_option :format, type: :string,
                           desc: "Output format (text, json, yaml)", default: "text"
    method_option :exclude, type: :string,
                            desc: "Comma-separated list of EXPRESS entity types to skip from coverage (e.g., TYPE,CONSTANT,TYPE:SELECT)"
    method_option :output, type: :string,
                           desc: "Output file path for JSON/YAML formats (defaults to coverage_report.json/yaml)"
    method_option :ignore_files, type: :string,
                                 desc: "Path to YAML file containing array of files to ignore from overall coverage calculation"
    method_option :max_processes, type: :numeric,
                                  default: Expressir::Express::ParallelFiles::DEFAULT_MAX_PROCESSES,
                                  desc: "Parallel parse workers (1 = sequential; falls back to sequential where fork is unavailable)"
    def coverage(*paths)
      Expressir::Commands::Coverage.new(options).run(paths)
    end

    desc "changes SUBCOMMAND", "Commands for EXPRESS Changes files"
    subcommand "changes", Expressir::Commands::Changes

    desc "manifest SUBCOMMAND", "Schema manifest management commands"
    subcommand "manifest", Expressir::Commands::Manifest

    desc "package SUBCOMMAND", "LER package management commands"
    subcommand "package", Expressir::Commands::Package

    desc "version", "Expressir Version"
    def version
      Expressir::Commands::Version.new(options).run
    end

    desc "mcp",
         "Start the Model Context Protocol (MCP) server (stdio by default; --http serves Streamable HTTP)"
    method_option :http, type: :boolean, default: false,
                         desc: "Serve the MCP Streamable HTTP transport at /mcp instead of stdio"
    method_option :host, type: :string, default: "127.0.0.1",
                         desc: "Host for --http (default: 127.0.0.1, loopback only)"
    method_option :port, type: :numeric, default: 8081,
                         desc: "Port for --http (default: 8081; 0 picks an ephemeral port)"
    method_option :max_body, type: :numeric, default: 10_485_760,
                             desc: "Maximum --http request body size in bytes (default: 10 MiB)"
    method_option :timeout, type: :numeric, default: 60,
                            desc: "Per-request read and execution timeout in seconds for --http (default: 60; 0 disables)"
    method_option :token_env, type: :string,
                              desc: "Environment variable holding a bearer token required on --http requests (default: EXPRESSIR_HTTP_TOKEN when set)"
    method_option :allow_origin, type: :string,
                                 desc: "Comma-separated extra Origin values allowed by the Origin check (localhost origins are always allowed)"
    def mcp
      Expressir::Commands::Mcp.new(options).run
    end

    desc "serve",
         "HTTP JSON API server (endpoints mirror the MCP tools; OpenAPI at /openapi.json)"
    method_option :host, type: :string,
                         desc: "Host to bind (default: 127.0.0.1, loopback only)"
    method_option :port, type: :numeric,
                         desc: "TCP port (default: 8080; 0 picks an ephemeral port)"
    method_option :max_body, type: :numeric,
                             desc: "Maximum request body size in bytes (default: 10485760, 10 MiB)"
    method_option :timeout, type: :numeric,
                            desc: "Per-request read and execution timeout in seconds (default: 60; 0 disables)"
    method_option :token_env, type: :string,
                              desc: "Environment variable holding a bearer token required on every request except GET /v1/health (default: EXPRESSIR_HTTP_TOKEN when set)"
    method_option :allow_origin, type: :string,
                                 desc: "Comma-separated extra Origin values allowed by the Origin check (localhost origins are always allowed)"
    method_option :config, type: :string,
                           desc: "YAML service configuration for the hosted validation service: auth tokens/tenants, rate limit, hosted mode (default: EXPRESSIR_SERVE_CONFIG when set)"
    def serve
      Expressir::Commands::Serve.new(options).run
    end
  end
end
