# frozen_string_literal: true

require "digest"
require "fileutils"
require "json"

module Expressir
  module Profiles
    # Runs one profile manifest over schema and population files. Thin
    # orchestration over the existing library APIs: Interop exporters,
    # Express::Checker (including edition gating via Dialect), the
    # Part 21 Validator/Typing, P28 Xsd/Uos, and ValidationReceipt.
    class Runner
      Input = Struct.new(:label, :read, keyword_init: true)

      Context = Struct.new(
        :schema_inputs, :population_inputs, :corpus_display,
        :repository, :schemas, :parse_failures,
        :exported, :receipt, :artifacts, :missing_artifacts,
        :artifact_contents,
        keyword_init: true
      )

      SCHEMA_EXTENSIONS = %w[.exp].freeze
      POPULATION_EXTENSIONS = %w[.p21 .stp .stpz].freeze

      ARTIFACT_DEFAULTS = {
        "json_schema" => {
          "filename" => "{schema}.schema.json",
          "media_type" => "application/schema+json",
        },
        "owl" => {
          "filename" => "{schema}.owl.ttl",
          "media_type" => "text/turtle",
        },
        "shacl" => {
          "filename" => "{schema}.shacl.ttl",
          "media_type" => "text/turtle",
        },
        "jsonld_context" => {
          "filename" => "{schema}.jsonld.context.json",
          "media_type" => "application/ld+json",
        },
        "p28_xsd" => {
          "filename" => "{schema}.p28.xsd",
          "media_type" => "application/xml",
        },
        "validation_receipt" => {
          "filename" => "validation-receipt.json",
          "media_type" => "application/json",
        },
      }.freeze

      EXPORT_FORMATS = %w[json_schema owl shacl jsonld_context p28_xsd].freeze

      attr_reader :profile, :paths, :corpus, :artifact_dir

      def initialize(profile, paths: [], corpus: nil, artifact_dir: nil)
        @profile = profile
        @paths = Array(paths).flatten.compact.map(&:to_s)
        @corpus = corpus
        @artifact_dir = artifact_dir
      end

      def run
        inputs = resolve_inputs
        context = build_context(inputs)
        check_results = profile.checks.map { |check| run_check(check, context) }
        artifacts = ensure_artifacts(context)
        write_artifacts(context)
        Report.new(report_data(inputs, check_results, artifacts))
      end

      private

      # ---- inputs ----

      def resolve_inputs
        explicit_schemas, explicit_populations = partition_inputs(
          paths.map { |path| input_for(path) },
        )
        corpus_value = resolve_corpus
        corpus_schemas, corpus_populations = corpus_inputs(corpus_value)
        schemas = explicit_schemas + corpus_schemas
        populations = explicit_populations + corpus_populations

        if paths.empty? && corpus_value.nil?
          schemas = fixture_inputs(profile.fixture_schemas)
          populations = fixture_inputs(profile.fixture_populations)
        end

        if schemas.empty?
          raise Expressir::Error,
                "no schema files given (pass .exp schemas, a --corpus path, " \
                "or omit arguments to use the #{profile.id} fixtures)"
        end

        {
          schemas: dedupe(schemas),
          populations: dedupe(populations),
          corpus: corpus_value,
        }
      end

      def input_for(path)
        unless File.file?(path)
          raise Expressir::Error, "file not found: #{path}"
        end

        Input.new(label: path, read: File.expand_path(path))
      end

      def partition_inputs(inputs)
        schemas = []
        populations = []
        inputs.each do |input|
          extension = File.extname(input.read).downcase
          if SCHEMA_EXTENSIONS.include?(extension)
            schemas << input
          elsif POPULATION_EXTENSIONS.include?(extension)
            populations << input
          else
            raise Expressir::Error,
                  "unsupported input file '#{input.label}' " \
                  "(expected: #{SCHEMA_EXTENSIONS.join(', ')} or " \
                  "#{POPULATION_EXTENSIONS.join(', ')})"
          end
        end
        [schemas, populations]
      end

      def resolve_corpus
        return corpus.to_s unless corpus.nil? || corpus.to_s.empty?

        env_name = profile.corpus_env
        return nil if env_name.nil? || env_name.empty?

        value = ENV.fetch(env_name, nil)
        value.nil? || value.empty? ? nil : value
      end

      def corpus_inputs(corpus_value)
        return [[], []] if corpus_value.nil?

        root = File.expand_path(corpus_value)
        unless Dir.exist?(root)
          raise Expressir::Error, "corpus path not found: #{corpus_value}"
        end

        inputs = Dir[File.join(root, "**", "*")].filter_map do |file|
          next unless File.file?(file)

          extension = File.extname(file).downcase
          next unless SCHEMA_EXTENSIONS.include?(extension) ||
            POPULATION_EXTENSIONS.include?(extension)

          Input.new(label: display_path(file), read: File.expand_path(file))
        end
        partition_inputs(inputs)
      end

      def fixture_inputs(relative_paths)
        relative_paths.map do |relative|
          read = File.expand_path(relative, Expressir.root_path.to_s)
          unless File.file?(read)
            raise Expressir::Error, "profile fixture not found: #{relative}"
          end

          Input.new(label: relative, read: read)
        end
      end

      def dedupe(inputs)
        inputs.uniq(&:read)
      end

      def display_path(path)
        Expressir::ValidationReceipt.display_path(File.expand_path(path))
      end

      # ---- context ----

      def build_context(inputs)
        repository = Expressir::Express::Parser.from_files(
          inputs[:schemas].map(&:read),
        )
        parse_failures = inputs[:schemas].each_with_index.filter_map do |input, index|
          input.label if repository.files[index].nil?
        end
        Context.new(
          schema_inputs: inputs[:schemas],
          population_inputs: inputs[:populations],
          corpus_display: inputs[:corpus],
          repository: repository,
          schemas: Array(repository.schemas).compact,
          parse_failures: parse_failures,
          exported: {},
          artifact_contents: {},
        )
      end

      # ---- checks ----

      def run_check(check, context)
        case check["kind"].to_s
        when "checker" then checker_result(check, context)
        when "dialect" then dialect_result(check, context)
        when "p21" then p21_result(check, context)
        when "p28" then p28_result(check, context)
        when "exports" then exports_result(check, context)
        when "receipt" then receipt_result(check, context)
        when "artifacts" then artifacts_result(check, context)
        else
          check_entry(
            check, check["kind"].to_s, "failed",
            [finding("profile_unknown_check", "error",
                     "unknown check kind '#{check['kind']}'")]
          )
        end
      end

      def checker_result(check, context)
        dialect = check["dialect"]&.to_s
        findings = parse_failure_findings(context)
        if context.parse_failures.empty?
          result = Expressir::Express::Checker.new(
            context.repository, dialect: dialect
          ).check
          findings.concat(serialize_notes(result.notes))
        end
        status = error?(findings) ? "failed" : "passed"
        check_entry(check, "checker", status, sort_findings(findings),
                    extra: { "dialect" => dialect })
      end

      def dialect_result(check, context)
        dialect = (check["dialect"] || profile.dialect)&.to_s
        findings = parse_failure_findings(context)
        if context.parse_failures.empty?
          result = Expressir::Express::Checker.new(
            context.repository, dialect: dialect
          ).check
          notes = result.notes.select do |note|
            Expressir::Express::Dialect::NOTE_IDS.include?(note.id)
          end
          findings.concat(serialize_notes(notes))
        end
        # A dialect profile requires its edition: any dialect note
        # (deprecated Annex K syntax or out-of-edition constructs)
        # fails the check even though the checker marks it a warning.
        status = findings.empty? ? "passed" : "failed"
        check_entry(check, "dialect", status, sort_findings(findings),
                    extra: { "dialect" => dialect })
      end

      def p21_result(check, context)
        if context.population_inputs.empty?
          return skipped_entry(check, "p21",
                               "no Part 21 populations provided")
        end
        if context.schemas.empty?
          return skipped_entry(check, "p21",
                               "no schema available to validate populations")
        end

        findings = []
        context.population_inputs.each do |input|
          validate_population(input, context, findings)
        end
        status = error?(findings) ? "failed" : "passed"
        check_entry(check, "p21", status, sort_findings(findings),
                    extra: { "populations" => context.population_inputs.size })
      end

      def validate_population(input, context, findings)
        population = parse_population(input, findings)
        return if population.nil?

        schema = schema_for_population(population, context.schemas)
        if schema.nil?
          findings << finding(
            "profile_p21_schema_missing", "error",
            "#{input.label}: no schema input matches the population's FILE_SCHEMA"
          )
          return
        end

        notes = Expressir::P21::Validator.validate(population, schema)
        notes.each do |note|
          findings << {
            "id" => note.id.to_s,
            "severity" => note.severity.to_s,
            "schema" => schema.id,
            "instance" => note.instance,
            "message" => note.message,
          }
        end
      rescue StandardError => e
        findings << finding("profile_p21_validation", "error",
                            "#{input.label}: #{e.message}")
      end

      def parse_population(input, findings)
        Expressir::P21::Parser.parse_file(input.read)
      rescue StandardError => e
        findings << finding("profile_p21_parse", "error",
                            "#{input.label}: #{e.message}")
        nil
      end

      def p28_result(check, context)
        if context.schemas.empty?
          return skipped_entry(check, "p28",
                               "no schema available for P28 derivation")
        end

        findings = []
        info = []
        context.schemas.each { |schema| derive_p28_xsd(schema, findings, info) }
        if context.population_inputs.empty?
          info << "no Part 21 populations provided; uos round-trip skipped"
        else
          context.population_inputs.each do |input|
            roundtrip_p28_uos(input, context, findings, info)
          end
        end
        status = error?(findings) ? "failed" : "passed"
        check_entry(check, "p28", status, sort_findings(findings), notes: info)
      end

      def derive_p28_xsd(schema, findings, info)
        xsd = Expressir::P28::Xsd.format(schema)
        Moxml::Context.new.parse(xsd)
        info << "P28 XSD derived for schema '#{schema.id}' (#{xsd.bytesize} bytes)"
      rescue StandardError => e
        findings << finding(
          "profile_p28_xsd", "error",
          "schema '#{schema.id}': P28 XSD derivation failed: #{e.message}"
        )
      end

      def roundtrip_p28_uos(input, context, findings, info)
        population = parse_population(input, findings)
        return if population.nil?

        schema = schema_for_population(population, context.schemas)
        if schema.nil?
          findings << finding(
            "profile_p28_uos", "error",
            "#{input.label}: no schema input matches the population's FILE_SCHEMA"
          )
          return
        end

        uos = Expressir::P28::Uos.emit(population, schema)
        parsed = Expressir::P28::Uos.parse(uos, schema)
        if parsed.instances.size != population.instances.size
          findings << finding(
            "profile_p28_uos", "error",
            "#{input.label}: uos round-trip changed instance count " \
            "(#{population.instances.size} -> #{parsed.instances.size})"
          )
        end
        Expressir::P21::Validator.validate(parsed, schema)
          .select { |note| note.severity == :error }
          .each do |note|
            findings << finding("profile_p28_uos", "error",
                                "#{input.label}: #{note.message}")
          end
        info << "P28 uos round-trip: #{input.label} " \
                "(#{parsed.instances.size} instances)"
      rescue StandardError => e
        findings << finding("profile_p28_uos", "error",
                            "#{input.label}: P28 uos check failed: #{e.message}")
      end

      def exports_result(check, context)
        if context.schemas.empty?
          return skipped_entry(check, "exports",
                               "no schema available for interop exports")
        end

        findings = []
        info = []
        Array(check["formats"]).map(&:to_s).each do |format|
          unless EXPORT_FORMATS.include?(format)
            findings << finding("profile_export_format", "error",
                                "unsupported export format '#{format}'")
            next
          end
          context.schemas.each do |schema|
            export_schema(format, schema, context, findings, info)
          end
        end
        status = error?(findings) ? "failed" : "passed"
        check_entry(check, "exports", status, sort_findings(findings), notes: info)
      end

      def export_schema(format, schema, context, findings, info)
        content = export_content(format, schema)
        validate_export(format, content)
        (context.exported[format] ||= {})[schema.id] = content
        info << "exported #{format} for schema '#{schema.id}' " \
                "(#{content.bytesize} bytes)"
      rescue StandardError => e
        findings << finding(
          "profile_export_failed", "error",
          "#{format} export failed for schema '#{schema.id}': #{e.message}"
        )
      end

      def export_content(format, schema)
        case format
        when "json_schema" then Expressir::Interop::JsonSchema.new(schema).to_json
        when "owl" then Expressir::Interop::Owl.new(schema).export
        when "shacl" then Expressir::Interop::Shacl.new(schema).export
        when "jsonld_context" then Expressir::Interop::JsonLd.new(schema).export
        when "p28_xsd" then Expressir::P28::Xsd.format(schema)
        end
      end

      def validate_export(format, content)
        raise Expressir::Error, "empty export" if content.to_s.empty?

        JSON.parse(content) if %w[json_schema jsonld_context].include?(format)
      end

      def receipt_result(check, context)
        findings = []
        if context.schema_inputs.empty?
          return skipped_entry(check, "receipt",
                               "no schema files for a validation receipt")
        end

        begin
          receipt = Expressir::ValidationReceipt.generate(
            context.schema_inputs.map(&:read),
            dialect: profile.dialect,
            timestamp: false,
          )
          JSON.parse(receipt)
          context.receipt = receipt
        rescue StandardError => e
          findings << finding("profile_receipt_failed", "error",
                              "validation receipt generation failed: #{e.message}")
        end
        status = error?(findings) ? "failed" : "passed"
        check_entry(check, "receipt", status, findings)
      end

      def artifacts_result(check, context)
        ensure_artifacts(context)
        findings = context.missing_artifacts.map do |entry|
          finding("profile_artifact_missing", "error",
                  "expected artifact was not produced: #{entry}")
        end
        status = error?(findings) ? "failed" : "passed"
        check_entry(check, "artifacts", status, findings)
      end

      # ---- artifacts ----

      def ensure_artifacts(context)
        return context.artifacts if context.artifacts

        records = []
        missing = []
        context.artifact_contents.clear
        profile.artifacts.each do |declaration|
          format = declaration["format"].to_s
          defaults = ARTIFACT_DEFAULTS[format] || {}
          filename = (declaration["filename"] || defaults["filename"]).to_s
          media_type = (declaration["media_type"] || defaults["media_type"]).to_s
          producers = artifact_producers(format, context)
          if producers.empty?
            missing << "#{format} (#{filename})"
            next
          end
          producers.each do |schema_id, content|
            records << record_artifact(
              schema_id, content,
              format: format, filename: filename, media_type: media_type,
              contents: context.artifact_contents
            )
          end
        end
        context.missing_artifacts = missing
        context.artifacts = records
      end

      def artifact_producers(format, context)
        if format == "validation_receipt"
          return context.receipt ? [[nil, context.receipt]] : []
        end

        exported = context.exported[format] || {}
        context.schemas.filter_map do |schema|
          content = exported[schema.id]
          [schema.id, content] if content
        end
      end

      def record_artifact(schema_id, content, format:, filename:, media_type:,
                          contents:)
        name = schema_id ? filename.gsub("{schema}", schema_id.to_s) : filename
        contents[name] = content
        record = {
          "name" => name,
          "format" => format,
          "media_type" => media_type,
        }
        record["schema"] = schema_id if schema_id
        record["bytes"] = content.bytesize
        record["sha256"] = Digest::SHA256.hexdigest(content)
        record
      end

      def write_artifacts(context)
        return if artifact_dir.nil? || artifact_dir.to_s.empty?

        FileUtils.mkdir_p(artifact_dir)
        context.artifact_contents.each do |name, content|
          File.binwrite(File.join(artifact_dir.to_s, name), content)
        end
      end

      # ---- helpers ----

      def schema_for_population(population, schemas)
        declared = Array(population.header["FILE_SCHEMA"]).flatten.first
        if declared
          match = schemas.find do |schema|
            schema.id.to_s.casecmp?(declared.to_s)
          end
          return match if match
        end
        schemas.size == 1 ? schemas.first : nil
      end

      def parse_failure_findings(context)
        context.parse_failures.map do |display|
          finding("profile_schema_parse", "error",
                  "failed to parse schema file '#{display}'")
        end
      end

      def serialize_notes(notes)
        notes.map do |note|
          {
            "id" => note.id.to_s,
            "severity" => note.severity.to_s,
            "schema" => note.schema,
            "message" => note.message,
          }
        end
      end

      def sort_findings(findings)
        findings.sort_by do |entry|
          [
            entry["schema"].to_s,
            entry["id"].to_s,
            entry["severity"].to_s,
            entry["instance"].to_s,
            entry["message"].to_s,
          ]
        end
      end

      def finding(id, severity, message)
        { "id" => id, "severity" => severity, "message" => message }
      end

      def error?(findings)
        findings.any? { |entry| entry["severity"] == "error" }
      end

      def skipped_entry(check, kind, reason)
        check_entry(check, kind, "skipped", [], notes: [reason])
      end

      def check_entry(check, kind, status, findings, notes: [], extra: {})
        entry = {
          "id" => check["id"].to_s,
          "kind" => kind,
          "description" => check["description"].to_s,
        }
        extra.each { |key, value| entry[key] = value unless value.nil? }
        entry["status"] = status
        entry["errors"] = findings.count { |f| f["severity"] == "error" }
        entry["warnings"] = findings.count { |f| f["severity"] == "warning" }
        entry["notes"] = notes
        entry["findings"] = findings
        entry
      end

      # ---- report ----

      def report_data(inputs, check_results, artifacts)
        counts = check_results.group_by { |entry| entry["status"] }
        failed = counts.fetch("failed", []).size
        {
          "profile" => profile.id,
          "title" => profile.title,
          "dialect" => profile.dialect,
          "standards" => profile.standards,
          "roadmap" => profile.roadmap,
          "boundaries" => profile.boundaries,
          "inputs" => {
            "schemas" => inputs[:schemas].map(&:label),
            "populations" => inputs[:populations].map(&:label),
            "corpus" => inputs[:corpus],
          },
          "checks" => check_results,
          "artifacts" => artifacts,
          "summary" => {
            "status" => failed.zero? ? "passed" : "failed",
            "checks" => check_results.size,
            "passed" => counts.fetch("passed", []).size,
            "failed" => failed,
            "skipped" => counts.fetch("skipped", []).size,
          },
        }
      end
    end
  end
end
