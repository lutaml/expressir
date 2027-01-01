# frozen_string_literal: true

require "base64"
require "digest"
require "json"
require "openssl"
require "time"
require "tmpdir"

module Expressir
  # Clause-cited validation receipts (expressir#1041): a deterministic,
  # portable artifact recording what was validated, with which engine
  # and grammar, the clause-cited findings, the content digests of the
  # validated files, a receipt digest, and an optional Ed25519
  # signature. CI, agents and counterparties verify a receipt offline.
  #
  # Canonical JSON: recursively sorted object keys, UTF-8, compact
  # separators (`Expressir::Receipt.canonicalize`). `receipt_digest` is
  # the SHA-256 of the canonical receipt without `receipt_digest` and
  # `signature`; the signature covers the canonical receipt without
  # `signature` (that is, including `receipt_digest`).
  module ValidationReceipt
    RECEIPT_VERSION = 1
    TOOL_NAME = "expressir"
    CANONICALIZATION =
      "canonical JSON: recursively sorted object keys, UTF-8, compact " \
      "separators; receipt_digest is SHA-256 over the canonical receipt " \
      "without receipt_digest and signature; signature covers the " \
      "canonical receipt without signature"

    # Clause citations for the checker note ids, grounded in the
    # ISO 10303-11:2004 clause numbering (the edition the checker
    # cites). `check_expr_operand_domain` carries its clause in the
    # note message and is extracted there.
    module Clauses
      CLAUSE_CITATIONS = {
        "check_agg_type" => "8.2.1, 8.2.2, 8.2.3, 8.2.4",
        "check_attrib_name_fun" => "10.1, 10.2",
        "check_attribute_redeclaration" => "9.2.3.4",
        "check_constant_type" => "9.4",
        "check_dialect_2004_only" => "8.4.1, 8.4.2, 9.7",
        "check_dialect_deprecated" => "Annex K",
        "check_dialect_mixed" => "Annex K",
        "check_duplicate_declaration" => "10.1",
        "check_enumeration_extended_type" => "8.4.1",
        "check_expr_assignment_type" => "13.3.2",
        "check_expr_initializer_type" => "12.11",
        "check_expr_operand_domain" => "12",
        "check_expr_return" => "13.10",
        "check_expr_unique_duplicate" => "9.2.2.1",
        "check_expr_where_boolean" => "9.2.2.2, 9.6",
        "check_fun_return_type" => "9.5.1",
        "check_interface_kind_restriction" => "11.1, 11.2",
        "check_inverse_attrib_ref" => "9.2.1.3",
        "check_inverse_derive" => "9.2.1.3",
        "check_inverse_entity" => "9.2.1.3",
        "check_inverse_inverse" => "9.2.1.3",
        "check_local_type" => "9.5.4",
        "check_parameter_type" => "9.5.3",
        "check_schema_iface_resource_duplicate" => "11.1, 11.2",
        "check_schema_interface_redundant" => "11.1, 11.2",
        "check_select_extended_type" => "8.4.2",
        "check_select_named_type" => "8.4.2",
        "check_self_schema_reference" => "10.1, 10.2",
        "check_string_no_attribute" => "12.7.3",
        "check_string_no_entity" => "12.7.1, 12.7.2",
        "check_string_no_schema" => "12.7.2",
        "check_string_reference" => "12.7.1, 12.7.2, 12.7.3",
        "check_subtype_cycle" => "9.2.3.1, 9.2.3.2",
        "check_subtype_ref" => "9.2.3.1",
        "check_subtypeof_invalid" => "9.2.3.1",
        "check_supertype_ref" => "9.2.3.2, 9.2.5",
        "check_unique_name_pattern" => "9.2.2.1",
        "check_unresolved_ref" => "10.2, 12.7.1",
        "check_where_name_pattern" => "9.2.2.2, 9.6",
        "qualified_attrib_attr_not_found" => "12.7.4",
        "qualified_attrib_group_not_ancestor" => "12.7.4",
        "qualified_attrib_group_not_found" => "12.7.4",
      }.freeze
      CLAUSE_IN_MESSAGE = /\((\d+(?:\.\d+)*(?:,\s*\d+(?:\.\d+)*)*)\)/

      module_function

      def for(note)
        id = note.id.to_s
        if id == "check_expr_operand_domain"
          match = note.message.to_s.match(CLAUSE_IN_MESSAGE)
          return match[1].gsub(/,\s*/, ", ") if match
        end
        CLAUSE_CITATIONS[id]
      end
    end

    # Ed25519 key loading through Ruby OpenSSL. Degrades with a clear
    # error where the build lacks Ed25519 support.
    module Keys
      module_function

      def load_signing(path)
        key = read_key(path)
        unless ed25519?(key)
          raise Expressir::ReceiptError,
                "signing key #{path} is not an Ed25519 key " \
                "(#{key.respond_to?(:oid) ? key.oid : key.class})"
        end

        begin
          key.private_to_pem
        rescue OpenSSL::PKey::PKeyError, NoMethodError
          raise Expressir::ReceiptError,
                "signing key #{path} is a public key; an Ed25519 private key PEM is required"
        end
        key
      rescue Expressir::ReceiptError
        raise
      rescue OpenSSL::PKey::PKeyError, LoadError, NameError => e
        raise Expressir::ReceiptError,
              "Ed25519 signing is unavailable in this Ruby/OpenSSL build " \
              "(#{OpenSSL::OPENSSL_VERSION}): #{e.message}"
      end

      def load_verification(path)
        key = read_key(path)
        unless ed25519?(key)
          raise Expressir::ReceiptError,
                "verification key #{path} is not an Ed25519 key " \
                "(#{key.respond_to?(:oid) ? key.oid : key.class})"
        end

        key
      rescue Expressir::ReceiptError
        raise
      rescue OpenSSL::PKey::PKeyError, LoadError, NameError => e
        raise Expressir::ReceiptError,
              "Ed25519 verification is unavailable in this Ruby/OpenSSL " \
              "build (#{OpenSSL::OPENSSL_VERSION}): #{e.message}"
      end

      def read_key(path)
        unless path && File.file?(path)
          raise Expressir::ReceiptError, "key file not found: #{path}"
        end

        OpenSSL::PKey.read(File.read(path))
      rescue OpenSSL::PKey::PKeyError => e
        raise Expressir::ReceiptError, "invalid key file #{path}: #{e.message}"
      end

      def ed25519?(key)
        return true if key.class.name.to_s.include?("ED25519")

        key.respond_to?(:oid) && key.oid.to_s == "ED25519"
      end
    end

    # Normalizes inline EXPRESS sources for the hosted validation
    # surface (expressir#1098). Each entry is {"path" => recorded,
    # "source" => text}; the path is only a relative document label
    # recorded in the receipt (never read from or written to the server
    # filesystem), and the text is staged in a private temporary
    # directory for the parser and checker.
    module Sources
      module_function

      def normalize(value)
        unless value.is_a?(Array) && !value.empty?
          raise Expressir::ReceiptError,
                "sources must be a non-empty array of {path, source} objects"
        end

        entries = value.each_with_index.map do |entry, index|
          normalize_entry(entry, index)
        end
        counts = entries.each_with_object(Hash.new(0)) do |entry, map|
          map[entry["path"]] += 1
        end
        duplicate = entries.find { |entry| counts[entry["path"]] > 1 }
        if duplicate
          raise Expressir::ReceiptError,
                "duplicate source path: #{duplicate['path']}"
        end

        entries.sort_by { |entry| entry["path"] }
      end

      def normalize_entry(entry, index)
        unless entry.is_a?(Hash)
          raise Expressir::ReceiptError,
                "sources[#{index}] must be an object with source (and optional path)"
        end

        source = entry["source"]
        unless source.is_a?(String)
          raise Expressir::ReceiptError, "sources[#{index}].source must be a string"
        end

        path = entry.key?("path") && !entry["path"].nil? ? entry["path"] : default_path(index)
        unless path.is_a?(String) && !path.empty?
          raise Expressir::ReceiptError,
                "sources[#{index}].path must be a non-empty string"
        end

        { "path" => normalize_path(path, index), "source" => source }
      end

      def default_path(index)
        "source-#{index + 1}.exp"
      end

      def normalize_path(path, index)
        if path.include?("\0") || path.include?("\n") || path.include?("\r")
          raise Expressir::ReceiptError,
                "sources[#{index}].path must not contain control characters"
        end

        normalized = path.tr("\\", "/")
        if normalized.start_with?("/") || normalized.match?(/\A[A-Za-z]:\//)
          raise Expressir::ReceiptError,
                "sources[#{index}].path must be a relative path, got #{path.inspect}"
        end

        segments = normalized.split("/", -1)
        if segments.empty? ||
            segments.any? { |seg| seg.empty? || seg == "." || seg == ".." }
          raise Expressir::ReceiptError,
                "sources[#{index}].path must be a normalized relative path, " \
                "got #{path.inspect}"
        end

        normalized
      end
    end

    # Runs the parser and checker over one [read_path, recorded_path]
    # pair list; turns notes into sorted, clause-cited findings with
    # source locations. The Ruby checker walk is forced so every note
    # carries its model node (the core checker returns nodes-less notes).
    class Analyzer
      def initialize(file_pairs, dialect: nil)
        @pairs = file_pairs
        @dialect = dialect
        @read_to_recorded = @pairs.to_h { |read, recorded| [read, recorded] }
        @recorded_to_read = @pairs.to_h { |read, recorded| [recorded, read] }
      end

      def file_entries
        @pairs.map do |read_path, recorded|
          bytes = File.binread(read_path)
          {
            "path" => recorded,
            "sha256" => Digest::SHA256.hexdigest(bytes),
            "bytes" => bytes.bytesize,
          }
        end
      end

      def findings
        @findings ||= serialize_findings(checker_notes)
      end

      def summary
        ValidationReceipt.summarize(findings)
      end

      private

      def repository
        @repository ||= begin
          repository = Expressir::Express::Parser.from_files(
            @pairs.map(&:first),
          )
          failed = repository.files.each_with_index.filter_map do |file, index|
            @pairs[index]&.last if file.nil?
          end
          if failed.any?
            raise Expressir::ReceiptError,
                  "#{failed.size} file(s) failed to parse: #{failed.join(', ')}"
          end

          repository
        end
      end

      def checker_notes
        repository = self.repository
        Expressir::Express::Checker.new(
          repository, dialect: @dialect, use_core: false
        ).check.notes
      end

      def serialize_findings(notes)
        index = schema_index
        sources = {}
        line_maps = {}
        notes.map do |note|
          finding_entry(note, index, sources, line_maps)
        end.sort_by do |finding|
          [
            finding["path"].to_s,
            finding["line"].to_i,
            finding["column"].to_i,
            finding["id"].to_s,
            finding["severity"].to_s,
            finding["schema"].to_s,
            finding["message"].to_s,
          ]
        end
      end

      def schema_index
        index = {}
        repository.schemas.compact.each do |schema|
          next unless schema.id && schema.file

          key = schema.id.to_s.downcase
          recorded = recorded_for(schema.file)
          (index[key] ||= []) << recorded unless (index[key] || []).include?(recorded)
        end
        index.each_value(&:sort!)
        index
      end

      def finding_entry(note, schema_index, sources, line_maps)
        read_path, path = resolve_note_file(note, schema_index)
        line, column = location_for(note.node, read_path, sources, line_maps)
        entry = {
          "id" => note.id.to_s,
          "severity" => note.severity.to_s,
          "schema" => note.schema&.to_s,
          "message" => note.message.to_s,
          "path" => path,
        }
        clause = Clauses.for(note)
        entry["clause"] = clause if clause
        if line
          entry["line"] = line
          entry["column"] = column
        end
        entry
      end

      def resolve_note_file(note, schema_index)
        schema = enclosing_schema(note.node)
        if schema&.file
          read_path = schema.file
          return [read_path, recorded_for(read_path)]
        end

        if note.schema
          recorded = schema_index[note.schema.to_s.downcase]&.first
          return [@recorded_to_read[recorded], recorded] if recorded
        end

        return @pairs.first if @pairs.size == 1

        [nil, nil]
      end

      def recorded_for(read_path)
        return @read_to_recorded[read_path] if @read_to_recorded.key?(read_path)

        expanded = File.expand_path(read_path.to_s)
        @read_to_recorded[expanded] ||
          ValidationReceipt.display_path(expanded)
      end

      def enclosing_schema(node)
        seen = {}.compare_by_identity
        current = node
        while current.is_a?(Expressir::Model::ModelElement) &&
            !seen.key?(current)
          return current if current.is_a?(Expressir::Model::Declarations::Schema)

          seen[current] = true
          current = current.parent
        end
        nil
      end

      def location_for(node, read_path, sources, line_maps)
        return [nil, nil] unless node.is_a?(Expressir::Model::ModelElement)
        return [nil, nil] unless read_path && File.file?(read_path)

        offset = node.source_offset
        return [nil, nil] unless offset.is_a?(Integer) && offset >= 0

        line_map = line_maps[read_path] ||=
          Expressir::Express::LineMap.new(sources[read_path] ||= File.binread(read_path))
        line = line_map.line_number(offset)
        column = offset - (line_map.line_start(line) || 0) + 1
        [line, column]
      end
    end

    # Builds one receipt hash (canonicalization is applied at output).
    class Builder
      def initialize(files, dialect: nil, timestamp: true, sign_key: nil,
                     pairs: nil)
        @files = files
        @pairs = pairs
        @dialect = dialect
        @timestamp = timestamp
        @sign_key = sign_key
      end

      def build
        pairs = @pairs || normalize_inputs
        dialect = normalized_dialect
        signing_key = @sign_key ? Keys.load_signing(@sign_key) : nil
        analyzer = Analyzer.new(pairs, dialect: dialect)
        payload = {
          "receipt_version" => RECEIPT_VERSION,
          "canonicalization" => CANONICALIZATION,
          "tool" => { "name" => TOOL_NAME, "version" => Expressir::VERSION },
          "grammar_digest" => Expressir::Express::Core.grammar_digest,
          "dialect" => dialect,
          "files" => analyzer.file_entries,
          "findings" => analyzer.findings,
          "summary" => analyzer.summary,
        }
        payload["generated_at"] = Time.now.utc.iso8601 if @timestamp
        sign_payload(payload, signing_key)
      end

      private

      def normalize_inputs
        paths = Array(@files).flatten.compact
        if paths.empty?
          raise Expressir::ReceiptError, "at least one EXPRESS file is required"
        end

        by_expanded = {}
        paths.each do |path|
          unless File.file?(path)
            raise Expressir::ReceiptError, "file not found: #{path}"
          end

          expanded = File.expand_path(path)
          display = ValidationReceipt.display_path(expanded)
          existing = by_expanded[expanded]
          by_expanded[expanded] = existing && existing < display ? existing : display
        end
        by_expanded.sort_by { |_, display| display }
      end

      def normalized_dialect
        return nil if @dialect.nil?

        Expressir::Express::Dialect.normalize(@dialect).to_s
      rescue Expressir::InvalidOptionError => e
        raise Expressir::ReceiptError, e.message
      end

      def sign_payload(payload, key)
        signed_payload = payload.merge(
          "receipt_digest" => ValidationReceipt.digest_for(payload),
        )
        return signed_payload unless key

        signature = key.sign(nil, ValidationReceipt.canonical_json(signed_payload))
        signed_payload.merge(
          "signature" => {
            "alg" => "ed25519",
            "value" => Base64.strict_encode64(signature),
          },
        )
      rescue OpenSSL::PKey::PKeyError => e
        raise Expressir::ReceiptError,
              "Ed25519 signing is unavailable in this Ruby/OpenSSL build " \
              "(#{OpenSSL::OPENSSL_VERSION}): #{e.message}"
      end
    end

    # Verifies a parsed receipt: digest, file digests, re-run findings
    # equality, summary equality, optional Ed25519 signature.
    class Verifier
      def initialize(receipt, files: [], key: nil, verify_signature: false,
                     receipt_dir: nil)
        @receipt = receipt
        @overrides = files
        @key = key
        @verify_signature = verify_signature
        @receipt_dir = receipt_dir
        @errors = []
      end

      def verify
        unless @receipt.is_a?(Hash)
          return failure("receipt must be a JSON object")
        end

        checks = {}
        check_version
        checks["receipt_digest"] = verify_digest
        checks["signature"] = verify_signature
        file_results, current_pairs = verify_files
        checks["files"] = file_results
        findings_status, summary_status = verify_findings(current_pairs)
        checks["findings"] = findings_status
        checks["summary"] = summary_status
        {
          "verified" => @errors.empty?,
          "checks" => checks,
          "errors" => @errors,
        }
      end

      private

      def failure(message)
        {
          "verified" => false,
          "checks" => {},
          "errors" => [message],
        }
      end

      def check_version
        version = @receipt["receipt_version"]
        if version.nil?
          @errors << "receipt_version is missing"
        elsif version != RECEIPT_VERSION
          @errors << "unsupported receipt_version #{version.inspect} " \
                     "(expected #{RECEIPT_VERSION})"
        end
      end

      def verify_digest
        recorded = @receipt["receipt_digest"]
        unless recorded.is_a?(String) && !recorded.empty?
          @errors << "receipt_digest is missing"
          return "missing"
        end

        payload = @receipt.except("receipt_digest", "signature")
        recomputed = ValidationReceipt.digest_for(payload)
        return "ok" if recorded == recomputed

        @errors << "receipt_digest mismatch (receipt content was modified): " \
                   "recorded #{recorded}, recomputed #{recomputed}"
        "mismatch"
      end

      def verify_signature
        signature = @receipt["signature"]
        return verify_unsigned if signature.nil?

        unless signature.is_a?(Hash)
          @errors << "receipt signature is malformed"
          return "invalid"
        end
        return verify_with_key(signature) if @key && !@key.to_s.empty?

        @errors << "receipt is signed; provide --key to verify the signature"
        "missing_key"
      end

      def verify_unsigned
        return "unsigned" unless @verify_signature

        @errors << "receipt is not signed (--verify-signature requires a signature)"
        "unsigned"
      end

      def verify_with_key(signature)
        alg = signature["alg"].to_s
        unless alg == "ed25519"
          @errors << "unsupported signature algorithm '#{alg}'"
          return "unsupported"
        end

        bytes = decode_signature(signature["value"])
        return "invalid" unless bytes

        key = Keys.load_verification(@key)
        signed_payload = @receipt.except("signature")
        canonical = ValidationReceipt.canonical_json(signed_payload)
        return "verified" if key.verify(nil, bytes, canonical)

        @errors << "signature verification failed: receipt content or " \
                   "signature was modified"
        "invalid"
      rescue Expressir::ReceiptError, OpenSSL::PKey::PKeyError => e
        @errors << e.message
        "invalid"
      end

      def decode_signature(value)
        unless value.is_a?(String)
          @errors << "receipt signature value is missing"
          return nil
        end

        Base64.strict_decode64(value)
      rescue ArgumentError => e
        @errors << "receipt signature is not valid base64: #{e.message}"
        nil
      end

      def verify_files
        records = @receipt["files"]
        validate_files_list(records)
        return [[], []] unless records.is_a?(Array) && records.any?

        current = resolve_current_paths(records)
        results = records.each_with_index.map do |record, index|
          verify_file_entry(record, current[index])
        end
        pairs = results.each_with_index.filter_map do |result, index|
          next if result["status"] == "missing"

          [current[index], result["path"]]
        end
        [results, pairs]
      end

      def validate_files_list(records)
        unless records.is_a?(Array)
          @errors << "receipt has no files list"
          return
        end
        @errors << "receipt lists no files" if records.empty?
      end

      def verify_file_entry(record, read_path)
        recorded_path = record.is_a?(Hash) ? record["path"] : nil
        expected = record.is_a?(Hash) ? record["sha256"] : nil
        if read_path.nil? || !File.file?(read_path)
          @errors << "file missing: #{recorded_path || read_path}"
          return missing_file_result(recorded_path, read_path, expected)
        end

        actual = Digest::SHA256.hexdigest(File.binread(read_path))
        status = expected == actual ? "ok" : "mismatch"
        unless status == "ok"
          @errors << "file digest mismatch for #{recorded_path}: " \
                     "expected #{expected.inspect}, got #{actual}"
        end
        {
          "path" => recorded_path,
          "current_path" => ValidationReceipt.display_path(File.expand_path(read_path)),
          "status" => status,
          "expected_sha256" => expected,
          "actual_sha256" => actual,
        }
      end

      def missing_file_result(recorded_path, read_path, expected)
        {
          "path" => recorded_path,
          "current_path" => read_path && ValidationReceipt.display_path(read_path),
          "status" => "missing",
          "expected_sha256" => expected,
          "actual_sha256" => nil,
        }
      end

      def resolve_current_paths(records)
        overrides = Array(@overrides).flatten.compact
          .map { |path| File.expand_path(path) }
        return records.map { |r| default_current_path(record_path(r)) } if overrides.empty?

        mapping = match_overrides(records, overrides)
        records.each_with_index.map do |record, index|
          mapping[index] || default_current_path(record_path(record))
        end
      end

      def record_path(record)
        record.is_a?(Hash) ? record["path"] : nil
      end

      def match_overrides(records, overrides)
        paths = records.map { |record| record_path(record).to_s }
        mapping = {}
        used = {}
        if overrides.size == paths.size
          match_by_basename(paths, overrides, mapping, used)
          pair_remaining(paths, overrides, mapping, used)
        else
          match_by_basename(paths, overrides, mapping, used, unique_only: true)
        end
        mapping
      end

      def match_by_basename(paths, overrides, mapping, used, unique_only: false)
        paths.each_with_index do |recorded, index|
          base = File.basename(recorded)
          candidates = overrides.each_index.select do |j|
            !used[j] && File.basename(overrides[j]) == base
          end
          next if unique_only && candidates.size != 1
          next if candidates.empty?

          mapping[index] = overrides[candidates.first]
          used[candidates.first] = true
        end
      end

      def pair_remaining(paths, overrides, mapping, used)
        remaining = overrides.each_index.reject { |j| used[j] }
        paths.each_index do |index|
          next if mapping[index] || remaining.empty?

          mapping[index] = overrides[remaining.shift]
        end
      end

      def default_current_path(recorded_path)
        path = recorded_path.to_s
        return nil if path.empty?
        return path if absolute_path?(path)

        candidates = []
        candidates << File.expand_path(path, @receipt_dir) if @receipt_dir
        candidates << File.expand_path(path)
        candidates.find { |candidate| File.file?(candidate) } || candidates.first
      end

      def absolute_path?(path)
        path.start_with?("/") || path.match?(/\A[A-Za-z]:[\\\/]/)
      end

      def verify_findings(pairs)
        return ["skipped", "skipped"] if pairs.empty?

        generated = Analyzer.new(pairs, dialect: @receipt["dialect"]).findings
        compare_findings(generated)
      rescue StandardError => e
        @errors << "re-run validation failed: #{e.message}"
        ["error", "skipped"]
      end

      def compare_findings(generated)
        recorded = @receipt["findings"]
        unless recorded.is_a?(Array)
          @errors << "receipt findings list is malformed"
          return ["mismatch", "skipped"]
        end

        findings_status = compare_lists("findings", recorded, generated)
        generated_summary = ValidationReceipt.summarize(generated)
        summary_status = compare_lists(
          "summary", @receipt["summary"], generated_summary
        )
        [findings_status, summary_status]
      end

      def compare_lists(label, recorded, generated)
        return "match" if recorded == generated

        @errors << "#{label} mismatch: #{difference_detail(recorded, generated)}"
        "mismatch"
      end

      def difference_detail(recorded, generated)
        if recorded.is_a?(Array) && generated.is_a?(Array)
          return "receipt has #{recorded.size} item(s), re-run produced " \
                 "#{generated.size}"
        end

        "receipt has #{JSON.generate(recorded)}, re-run produced " \
          "#{JSON.generate(generated)}"
      end
    end

    module_function

    def build(files, dialect: nil, timestamp: true, sign_key: nil)
      Builder.new(
        files, dialect: dialect, timestamp: timestamp, sign_key: sign_key
      ).build
    end

    def generate(files, dialect: nil, timestamp: true, sign_key: nil)
      canonical_json(
        build(files, dialect: dialect, timestamp: timestamp, sign_key: sign_key),
      )
    end

    # Builds the receipt hash for inline EXPRESS sources (expressir#1098):
    # each entry is {"path" => relative_label, "source" => text}. The
    # recorded path is a label only; the source text is staged in a
    # temporary directory and parsed and checked exactly like a file of
    # the same name and bytes. With timestamp: false the result is
    # byte-identical to `build([path], ...)` for a file holding `source`
    # at `path`.
    def build_sources(sources, dialect: nil, timestamp: true, sign_key: nil)
      entries = Sources.normalize(sources)
      Dir.mktmpdir("expressir-receipt") do |dir|
        pairs = entries.each_with_index.map do |entry, index|
          read_path = File.join(dir, "source-#{index + 1}.exp")
          File.binwrite(read_path, entry["source"])
          [read_path, entry["path"]]
        end
        Builder.new(
          nil, dialect: dialect, timestamp: timestamp, sign_key: sign_key,
               pairs: pairs
        ).build
      end
    end

    def generate_sources(sources, dialect: nil, timestamp: true, sign_key: nil)
      canonical_json(
        build_sources(
          sources, dialect: dialect, timestamp: timestamp, sign_key: sign_key
        ),
      )
    end

    def verify(receipt, files: [], key: nil, verify_signature: false,
               receipt_dir: nil)
      Verifier.new(
        receipt, files: files, key: key, verify_signature: verify_signature,
                 receipt_dir: receipt_dir
      ).verify
    end

    def verify_json(text, files: [], key: nil, verify_signature: false,
                    receipt_dir: nil)
      receipt = JSON.parse(text)
      verify(
        receipt, files: files, key: key, verify_signature: verify_signature,
                 receipt_dir: receipt_dir
      )
    rescue JSON::ParserError => e
      raise Expressir::ReceiptError, "invalid receipt JSON: #{e.message}"
    end

    def verify_file(path, files: [], key: nil, verify_signature: false)
      unless path && File.file?(path)
        raise Expressir::ReceiptError, "receipt file not found: #{path}"
      end

      verify_json(
        File.read(path), files: files, key: key,
                         verify_signature: verify_signature,
                         receipt_dir: File.dirname(File.expand_path(path))
      )
    end

    def canonical_json(value)
      Expressir::Receipt.generate(value)
    end

    def digest_for(payload)
      Digest::SHA256.hexdigest(canonical_json(payload))
    end

    def summarize(findings)
      errors = findings.count { |f| f["severity"] == "error" }
      warnings = findings.count { |f| f["severity"] == "warning" }
      notes = findings.size - errors - warnings
      {
        "errors" => errors,
        "warnings" => warnings,
        "notes" => notes,
        "total" => findings.size,
        "ok" => errors.zero?,
      }
    end

    def display_path(expanded)
      base = File.expand_path(Dir.pwd)
      prefix = base.end_with?(File::SEPARATOR) ? base : "#{base}#{File::SEPARATOR}"
      relative = expanded.start_with?(prefix) ? expanded.delete_prefix(prefix) : expanded
      relative.tr("\\", "/")
    end

    def clause_for(note)
      Clauses.for(note)
    end

    def load_signing_key(path)
      Keys.load_signing(path)
    end

    def load_verification_key(path)
      Keys.load_verification(path)
    end
  end
end
