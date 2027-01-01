# frozen_string_literal: true

require "spec_helper"
require "base64"
require "digest"
require "fileutils"
require "json"
require "openssl"
require "tmpdir"

RSpec.describe Expressir::ValidationReceipt do
  let(:clean_schema) do
    File.expand_path("../fixtures/schemas/test_schema.exp", __dir__)
  end
  let(:unresolved_schema) do
    File.expand_path(
      "../fixtures/schemas/schema_with_unresolved_use.exp", __dir__
    )
  end

  def parse(json)
    JSON.parse(json)
  end

  def ed25519_available?
    OpenSSL::PKey.generate_key("ED25519")
    true
  rescue StandardError
    false
  end

  def write_key_pair(dir)
    key = OpenSSL::PKey.generate_key("ED25519")
    private_path = File.join(dir, "private.pem")
    public_path = File.join(dir, "public.pem")
    File.write(private_path, key.private_to_pem)
    File.write(public_path, key.public_to_pem)
    [private_path, public_path]
  end

  it "emits byte-identical canonical receipts with clause-cited findings" do
    first = described_class.generate(
      [clean_schema, unresolved_schema], timestamp: false
    )
    second = described_class.generate(
      [unresolved_schema, clean_schema], timestamp: false
    )
    expect(second).to eq(first)

    receipt = parse(first)
    expect(first).to eq(described_class.canonical_json(receipt))
    expect(receipt.keys).to eq(receipt.keys.sort)
    expect(receipt["receipt_version"]).to eq(1)
    expect(receipt["tool"]).to eq(
      "name" => "expressir", "version" => Expressir::VERSION,
    )
    expect(receipt["grammar_digest"]).to eq(
      Expressir::Express::Core.grammar_digest,
    )
    expect(receipt["grammar_digest"]).to match(/\A[0-9a-f]{64}\z/)
    expect(receipt).not_to have_key("generated_at")
    expect(receipt["dialect"]).to be_nil

    expect(receipt["files"].map { |f| f["path"] }).to eq(
      receipt["files"].map { |f| f["path"] }.sort,
    )
    expect(receipt["files"]).to all(
      include(
        "sha256" => match(/\A[0-9a-f]{64}\z/),
        "bytes" => be_positive,
      ),
    )

    expect(receipt["findings"].size).to eq(2)
    finding = receipt["findings"].first
    aggregate_failures do
      expect(finding["id"]).to eq("check_unresolved_ref")
      expect(finding["severity"]).to eq("error")
      expect(finding["schema"]).to eq("schema_with_unresolved_use")
      expect(finding["clause"]).to eq("10.2, 12.7.1")
      expect(finding["path"]).to end_with(
        "spec/fixtures/schemas/schema_with_unresolved_use.exp",
      )
      expect(finding["line"]).to eq(2)
      expect(finding["column"]).to be_a(Integer)
      expect(finding["message"]).to include("nonexistent_schema")
    end
    expect(receipt["summary"]).to eq(
      "errors" => 2, "warnings" => 0, "notes" => 0, "total" => 2,
      "ok" => false
    )

    payload = receipt.except("receipt_digest", "signature")
    expect(receipt["receipt_digest"]).to eq(
      Digest::SHA256.hexdigest(described_class.canonical_json(payload)),
    )
  end

  it "stamps generated_at by default and records a clean run" do
    receipt = parse(described_class.generate([clean_schema], timestamp: true))
    expect(receipt["generated_at"]).to match(
      /\A\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z\z/,
    )
    expect(receipt["findings"]).to eq([])
    expect(receipt["summary"]).to eq(
      "errors" => 0, "warnings" => 0, "notes" => 0, "total" => 0,
      "ok" => true
    )
    expect(described_class.verify(receipt)["verified"]).to be(true)
  end

  it "passes the dialect to the checker and records it" do
    Dir.mktmpdir("dialect-receipt-") do |dir|
      path = File.join(dir, "dialect.exp")
      File.write(path, <<~EXP)
        SCHEMA dialect_demo;
        TYPE colour = EXTENSIBLE ENUMERATION OF (red);
        END_TYPE;
        END_SCHEMA;
      EXP
      receipt = parse(
        described_class.generate(
          [path], dialect: "10303-11:1994", timestamp: false
        ),
      )
      expect(receipt["dialect"]).to eq("10303-11:1994")
      finding = receipt["findings"].find do |f|
        f["id"] == "check_dialect_2004_only"
      end
      expect(finding).to include(
        "clause" => "8.4.1, 8.4.2, 9.7",
        "severity" => "error",
      )
      expect(described_class.verify(receipt)["verified"]).to be(true)
    end
    expect do
      described_class.generate([clean_schema], dialect: "bogus", timestamp: false)
    end.to raise_error(Expressir::ReceiptError, /dialect/)
  end

  it "verifies a matching receipt and reports every check" do
    receipt = parse(
      described_class.generate(
        [clean_schema, unresolved_schema], timestamp: false
      ),
    )
    result = described_class.verify(receipt)
    expect(result["verified"]).to be(true)
    expect(result["errors"]).to be_empty
    expect(result["checks"]["receipt_digest"]).to eq("ok")
    expect(result["checks"]["findings"]).to eq("match")
    expect(result["checks"]["summary"]).to eq("match")
    expect(result["checks"]["signature"]).to eq("unsigned")
    expect(result["checks"]["files"].map { |f| f["status"] }).to eq(%w[ok ok])
  end

  it "verifies when current paths override the recorded paths" do
    Dir.mktmpdir("override-receipt-") do |dir|
      original = File.join(dir, "orig", "schema.exp")
      FileUtils.mkdir_p(File.dirname(original))
      File.write(original, File.read(clean_schema))
      receipt = parse(described_class.generate([original], timestamp: false))
      moved = File.join(dir, "moved", "schema.exp")
      FileUtils.mkdir_p(File.dirname(moved))
      FileUtils.cp(original, moved)
      File.delete(original)

      result = described_class.verify(receipt, files: [moved])
      expect(result["verified"]).to be(true)
      expect(result["checks"]["files"].first["current_path"])
        .to include("moved/schema.exp")
    end
  end

  it "detects receipt tampering" do
    receipt = parse(described_class.generate([unresolved_schema], timestamp: false))
    tampered = JSON.parse(JSON.generate(receipt))
    tampered["findings"].first["message"] = "rewritten"
    result = described_class.verify(tampered)
    aggregate_failures do
      expect(result["verified"]).to be(false)
      expect(result["checks"]["receipt_digest"]).to eq("mismatch")
      expect(result["checks"]["findings"]).to eq("mismatch")
      expect(result["errors"].join("\n")).to include("receipt_digest mismatch")
    end
  end

  it "detects changed file content and changed findings" do
    Dir.mktmpdir("changed-receipt-") do |dir|
      path = File.join(dir, "schema.exp")
      File.write(path, <<~EXP)
        SCHEMA demo;
        ENTITY e;
          x : missing_type;
        END_ENTITY;
        END_SCHEMA;
      EXP
      receipt = parse(described_class.generate([path], timestamp: false))
      expect(receipt["findings"].size).to eq(1)

      File.write(path, <<~EXP)
        SCHEMA demo;
        ENTITY e;
          x : INTEGER;
        END_ENTITY;
        END_SCHEMA;
      EXP
      result = described_class.verify(receipt)
      file = result["checks"]["files"].first
      aggregate_failures do
        expect(result["verified"]).to be(false)
        expect(file["status"]).to eq("mismatch")
        expect(file["expected_sha256"]).not_to eq(file["actual_sha256"])
        expect(result["checks"]["findings"]).to eq("mismatch")
        expect(result["checks"]["summary"]).to eq("mismatch")
        expect(result["errors"].join("\n")).to include("file digest mismatch")
      end
    end
  end

  it "reports missing files" do
    Dir.mktmpdir("missing-receipt-") do |dir|
      path = File.join(dir, "schema.exp")
      File.write(path, File.read(clean_schema))
      receipt = parse(described_class.generate([path], timestamp: false))
      File.delete(path)

      result = described_class.verify(receipt)
      aggregate_failures do
        expect(result["verified"]).to be(false)
        expect(result["checks"]["files"].first["status"]).to eq("missing")
        expect(result["checks"]["findings"]).to eq("skipped")
        expect(result["errors"].join("\n")).to include("file missing")
      end
    end
  end

  it "signs and verifies with Ed25519 and rejects wrong keys" do
    skip "OpenSSL Ed25519 unavailable" unless ed25519_available?

    Dir.mktmpdir("signed-receipt-") do |dir|
      private_path, public_path = write_key_pair(dir)
      wrong_key = OpenSSL::PKey.generate_key("ED25519")
      wrong_path = File.join(dir, "wrong.pem")
      File.write(wrong_path, wrong_key.public_to_pem)

      signed = parse(
        described_class.generate(
          [unresolved_schema], timestamp: false, sign_key: private_path
        ),
      )
      expect(signed["signature"]).to include("alg" => "ed25519")
      expect(Base64.strict_decode64(signed["signature"]["value"]).bytesize)
        .to eq(64)

      verified = described_class.verify(signed, key: public_path)
      expect(verified["verified"]).to be(true)
      expect(verified["checks"]["signature"]).to eq("verified")

      with_private = described_class.verify(signed, key: private_path)
      expect(with_private["checks"]["signature"]).to eq("verified")

      no_key = described_class.verify(signed)
      expect(no_key["verified"]).to be(false)
      expect(no_key["checks"]["signature"]).to eq("missing_key")

      wrong = described_class.verify(signed, key: wrong_path)
      expect(wrong["verified"]).to be(false)
      expect(wrong["checks"]["signature"]).to eq("invalid")

      tampered = JSON.parse(JSON.generate(signed))
      tampered["findings"].first["severity"] = "warning"
      tampered_result = described_class.verify(tampered, key: public_path)
      aggregate_failures do
        expect(tampered_result["verified"]).to be(false)
        expect(tampered_result["checks"]["receipt_digest"]).to eq("mismatch")
        expect(tampered_result["checks"]["signature"]).to eq("invalid")
      end
    end
  end

  it "requires a signature when verify_signature is requested" do
    receipt = parse(described_class.generate([clean_schema], timestamp: false))
    result = described_class.verify(receipt, verify_signature: true)
    expect(result["verified"]).to be(false)
    expect(result["checks"]["signature"]).to eq("unsigned")
    expect(result["errors"].join("\n")).to include("not signed")
  end

  it "rejects malformed input and non-private signing keys" do
    Dir.mktmpdir("invalid-receipt-") do |dir|
      expect { described_class.generate([], timestamp: false) }
        .to raise_error(Expressir::ReceiptError, /at least one/)
      missing = File.join(dir, "missing.exp")
      expect { described_class.generate([missing], timestamp: false) }
        .to raise_error(Expressir::ReceiptError, /file not found/)
      expect { described_class.verify_json("{not json") }
        .to raise_error(Expressir::ReceiptError, /invalid receipt JSON/)
      missing_receipt = File.join(dir, "missing.json")
      expect { described_class.verify_file(missing_receipt) }
        .to raise_error(Expressir::ReceiptError, /receipt file not found/)
    end

    skip "OpenSSL Ed25519 unavailable" unless ed25519_available?

    Dir.mktmpdir("public-key-receipt-") do |dir|
      _, public_path = write_key_pair(dir)
      expect do
        described_class.generate(
          [clean_schema], timestamp: false, sign_key: public_path
        )
      end.to raise_error(Expressir::ReceiptError, /private key/)
    end
  end

  describe "inline sources" do
    let(:clean_source) { File.read(clean_schema) }
    let(:broken_source) { File.read(unresolved_schema) }

    it "emits receipts byte-identical to file receipts for valid and invalid schemas" do
      Dir.mktmpdir("inline-receipt-") do |dir|
        valid_expected = Dir.chdir(dir) do
          File.binwrite("demo.exp", clean_source)
          described_class.generate(["demo.exp"], timestamp: false)
        end
        broken_expected = Dir.chdir(dir) do
          File.binwrite("broken.exp", broken_source)
          described_class.generate(["broken.exp"], timestamp: false)
        end
        valid = described_class.generate_sources(
          [{ "path" => "demo.exp", "source" => clean_source }], timestamp: false
        )
        broken = described_class.generate_sources(
          [{ "path" => "broken.exp", "source" => broken_source }],
          timestamp: false,
        )
        aggregate_failures do
          expect(valid).to eq(valid_expected)
          expect(broken).to eq(broken_expected)
          receipt = parse(broken)
          expect(receipt.dig("summary", "ok")).to be(false)
          expect(receipt.dig("findings", 0, "clause")).to eq("10.2, 12.7.1")
          expect(receipt.dig("files", 0, "path")).to eq("broken.exp")
          expect(
            Dir.chdir(dir) { described_class.verify(receipt) }["verified"],
          ).to be(true)
        end
      end
    end

    it "sorts multiple sources by recorded path like file receipts" do
      Dir.mktmpdir("inline-multi-") do |dir|
        expected = Dir.chdir(dir) do
          File.binwrite("a.exp", clean_source)
          File.binwrite("b.exp", broken_source)
          described_class.generate(["b.exp", "a.exp"], timestamp: false)
        end
        inline = described_class.generate_sources([
                                                    { "path" => "b.exp", "source" => broken_source },
                                                    { "path" => "a.exp", "source" => clean_source },
                                                  ], timestamp: false)
        expect(inline).to eq(expected)
      end
    end

    it "defaults labels, records dialect and stamps generated_at on request" do
      source = "SCHEMA dialect_demo; END_SCHEMA;"
      receipt = parse(described_class.generate_sources(
                        [{ "source" => source }],
                        dialect: "10303-11:1994", timestamp: true,
                      ))
      aggregate_failures do
        expect(receipt.dig("files", 0, "path")).to eq("source-1.exp")
        expect(receipt["dialect"]).to eq("10303-11:1994")
        expect(receipt["generated_at"]).to match(
          /\A\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z\z/,
        )
      end
    end

    it "preserves inline source bytes exactly, including CRLF line endings" do
      crlf_source = clean_source.gsub("\r\n", "\n").gsub("\n", "\r\n")
      Dir.mktmpdir("inline-crlf-") do |dir|
        expected = Dir.chdir(dir) do
          File.binwrite("crlf.exp", crlf_source)
          described_class.generate(["crlf.exp"], timestamp: false)
        end
        inline = described_class.generate_sources(
          [{ "path" => "crlf.exp", "source" => crlf_source }], timestamp: false
        )
        receipt = parse(inline)
        aggregate_failures do
          expect(inline).to eq(expected)
          expect(receipt.dig("files", 0, "bytes")).to eq(crlf_source.bytesize)
          expect(receipt.dig("files", 0, "sha256"))
            .to eq(Digest::SHA256.hexdigest(crlf_source))
        end
      end
    end

    it "normalizes label separators and signs deterministically" do
      normalized = parse(described_class.generate_sources([
                                                            { "path" => "schemas\\demo.exp", "source" => clean_source },
                                                          ], timestamp: false))
      expect(normalized.dig("files", 0, "path")).to eq("schemas/demo.exp")

      skip "OpenSSL Ed25519 unavailable" unless ed25519_available?

      Dir.mktmpdir("inline-signed-") do |dir|
        private_path, public_path = write_key_pair(dir)
        expected = Dir.chdir(dir) do
          File.binwrite("demo.exp", clean_source)
          described_class.generate(
            ["demo.exp"], timestamp: false, sign_key: private_path
          )
        end
        inline = described_class.generate_sources(
          [{ "path" => "demo.exp", "source" => clean_source }],
          timestamp: false, sign_key: private_path,
        )
        aggregate_failures do
          expect(inline).to eq(expected)
          verified = Dir.chdir(dir) do
            described_class.verify_json(inline, key: public_path)
          end
          expect(verified["verified"]).to be(true)
        end
      end
    end

    it "rejects malformed source entries and unsafe label paths" do
      source = "SCHEMA demo; END_SCHEMA;"
      aggregate_failures do
        expect { described_class.generate_sources([]) }
          .to raise_error(Expressir::ReceiptError, /non-empty array/)
        expect { described_class.generate_sources("demo.exp") }
          .to raise_error(Expressir::ReceiptError, /non-empty array/)
        expect { described_class.generate_sources(["demo.exp"]) }
          .to raise_error(Expressir::ReceiptError, /must be an object/)
        expect { described_class.generate_sources([{ "path" => "demo.exp" }]) }
          .to raise_error(Expressir::ReceiptError, /source must be a string/)
        expect { described_class.generate_sources([{ "source" => 7 }]) }
          .to raise_error(Expressir::ReceiptError, /source must be a string/)
        expect do
          described_class.generate_sources([{ "source" => source, "path" => 7 }])
        end.to raise_error(Expressir::ReceiptError, /path must be a non-empty string/)
        expect do
          described_class.generate_sources([{ "source" => source, "path" => "/abs.exp" }])
        end.to raise_error(Expressir::ReceiptError, /relative path/)
        expect do
          described_class.generate_sources([{ "source" => source, "path" => "C:\\abs.exp" }])
        end.to raise_error(Expressir::ReceiptError, /relative path/)
        expect do
          described_class.generate_sources([{ "source" => source,
                                              "path" => "\\\\server\\share\\x.exp" }])
        end.to raise_error(Expressir::ReceiptError, /relative path/)
        expect do
          described_class.generate_sources([{ "source" => source, "path" => "../up.exp" }])
        end.to raise_error(Expressir::ReceiptError, /normalized relative path/)
        expect do
          described_class.generate_sources([{ "source" => source, "path" => "a//b.exp" }])
        end.to raise_error(Expressir::ReceiptError, /normalized relative path/)
        expect do
          described_class.generate_sources([{ "source" => source, "path" => "./demo.exp" }])
        end.to raise_error(Expressir::ReceiptError, /normalized relative path/)
        expect do
          described_class.generate_sources([{ "source" => source, "path" => "a\nb.exp" }])
        end.to raise_error(Expressir::ReceiptError, /control characters/)
        expect do
          described_class.generate_sources([
                                             { "path" => "demo.exp", "source" => source },
                                             { "path" => "demo.exp", "source" => source },
                                           ])
        end.to raise_error(Expressir::ReceiptError, /duplicate source path/)
      end
    end
  end
end
