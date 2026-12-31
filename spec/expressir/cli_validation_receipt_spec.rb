# frozen_string_literal: true

require "spec_helper"
require "fileutils"
require "json"
require "openssl"
require "stringio"
require "tmpdir"

RSpec.describe Expressir::Cli do
  let(:dir) { Dir.mktmpdir("receipt-cli-") }
  let(:schema_path) do
    path = File.join(dir, "schema.exp")
    File.write(path, <<~EXP)
      SCHEMA receipt_demo;
      ENTITY thing;
        value : missing_type;
      END_ENTITY;
      END_SCHEMA;
    EXP
    path
  end

  after { FileUtils.rm_rf(dir) }

  def capture(args)
    stdout = StringIO.new
    stderr = StringIO.new
    original_out = $stdout
    original_err = $stderr
    $stdout = stdout
    $stderr = stderr
    code = 0
    begin
      Expressir::Cli.start(args)
    rescue SystemExit => e
      code = e.status
    rescue Thor::Error => e
      code = 1
      stderr.puts(e.message)
    ensure
      $stdout = original_out
      $stderr = original_err
    end
    [stdout.string, stderr.string, code]
  end

  def ed25519_available?
    OpenSSL::PKey.generate_key("ED25519")
    true
  rescue StandardError
    false
  end

  def write_key_pair
    key = OpenSSL::PKey.generate_key("ED25519")
    private_path = File.join(dir, "private.pem")
    public_path = File.join(dir, "public.pem")
    File.write(private_path, key.private_to_pem)
    File.write(public_path, key.public_to_pem)
    [private_path, public_path]
  end

  it "emits a canonical receipt and verifies it" do
    out, _err, code = capture(["receipt", "--no-timestamp", schema_path])
    expect(code).to eq(0)
    receipt = JSON.parse(out)
    expect(receipt["findings"].first["clause"]).to eq("10.2, 12.7.1")
    expect(receipt["summary"]["errors"]).to eq(1)
    expect(out).to eq(Expressir::ValidationReceipt.canonical_json(receipt))

    receipt_path = File.join(dir, "receipt.json")
    out_file, _err, code = capture(
      ["receipt", "--no-timestamp", "-o", receipt_path, schema_path],
    )
    expect(code).to eq(0)
    expect(out_file).to include(receipt_path)
    expect(File.read(receipt_path)).to eq(out)

    verify_out, _err, code = capture(["verify-receipt", receipt_path])
    expect(code).to eq(0)
    expect(verify_out).to include("receipt_digest: ok")
    expect(verify_out).to include("findings: match")
    expect(verify_out).to include("signature: unsigned")
    expect(verify_out).to include("VERIFIED")

    json_out, _err, code = capture(
      ["verify-receipt", "--format", "json", receipt_path],
    )
    expect(code).to eq(0)
    expect(JSON.parse(json_out)["verified"]).to be(true)
  end

  it "exits nonzero when the receipt was tampered with" do
    receipt_path = File.join(dir, "receipt.json")
    capture(["receipt", "--no-timestamp", "-o", receipt_path, schema_path])
    receipt = JSON.parse(File.read(receipt_path))
    receipt["findings"].first["message"] = "rewritten"
    File.write(receipt_path, JSON.generate(receipt))

    out, err, code = capture(["verify-receipt", receipt_path])
    aggregate_failures do
      expect(code).to eq(1)
      expect(out).to include("receipt_digest: mismatch")
      expect(out).to include("NOT VERIFIED")
      expect(err).to include("receipt verification failed")
    end
  end

  it "exits nonzero when the schema content changes or disappears" do
    receipt_path = File.join(dir, "receipt.json")
    capture(["receipt", "--no-timestamp", "-o", receipt_path, schema_path])

    File.write(schema_path, <<~EXP)
      SCHEMA receipt_demo;
      ENTITY thing;
        value : INTEGER;
      END_ENTITY;
      END_SCHEMA;
    EXP
    out, _err, code = capture(["verify-receipt", receipt_path])
    aggregate_failures do
      expect(code).to eq(1)
      expect(out).to include(": mismatch")
      expect(out).to include("findings: mismatch")
    end

    File.delete(schema_path)
    out, _err, code = capture(["verify-receipt", receipt_path])
    aggregate_failures do
      expect(code).to eq(1)
      expect(out).to include(": missing")
      expect(out).to include("findings: skipped")
    end
  end

  it "signs a receipt and verifies the signature" do
    skip "OpenSSL Ed25519 unavailable" unless ed25519_available?

    private_path, public_path = write_key_pair
    wrong_key = OpenSSL::PKey.generate_key("ED25519")
    wrong_path = File.join(dir, "wrong.pem")
    File.write(wrong_path, wrong_key.public_to_pem)
    signed_path = File.join(dir, "signed.json")
    _out, _err, code = capture(
      ["receipt", "--no-timestamp", "--sign", private_path,
       "-o", signed_path, schema_path],
    )
    expect(code).to eq(0)
    expect(JSON.parse(File.read(signed_path))["signature"]["alg"]).to eq("ed25519")

    out, _err, code = capture(
      ["verify-receipt", "--verify-signature", "--key", public_path,
       signed_path],
    )
    aggregate_failures do
      expect(code).to eq(0)
      expect(out).to include("signature: verified")
      expect(out).to include("VERIFIED")
    end

    out, _err, code = capture(
      ["verify-receipt", "--verify-signature", "--key", wrong_path,
       signed_path],
    )
    aggregate_failures do
      expect(code).to eq(1)
      expect(out).to include("signature: invalid")
      expect(out).to include("NOT VERIFIED")
    end
  end

  it "keeps routing YAML workspace manifests to the unified receipt" do
    clean = File.join(dir, "clean.exp")
    File.write(clean, <<~EXP)
      SCHEMA clean_demo;
      ENTITY thing;
        value : INTEGER;
      END_ENTITY;
      END_SCHEMA;
    EXP
    manifest = File.join(dir, "workspace.yml")
    File.write(manifest, "schema_files:\n  - clean.exp\n")

    expect(Expressir::Commands::Receipt.workspace_manifest?(manifest)).to be(true)
    expect(Expressir::Commands::Receipt.workspace_manifest?(schema_path))
      .to be(false)

    receipt_path = File.join(dir, "workspace-receipt.json")
    _out, _err, code = capture(
      ["receipt", "--output", receipt_path, manifest],
    )
    expect(code).to eq(0)
    receipt = JSON.parse(File.read(receipt_path))
    expect(receipt["artifact"]).to eq("expressir-receipt")
    expect(receipt["verdicts"]["schema"]["valid"]).to be(true)
  end

  it "rejects unsupported formats and missing inputs" do
    _out, err, code = capture(
      ["receipt", "--format", "yaml", schema_path],
    )
    expect(code).to eq(1)
    expect(err).to include("unsupported receipt format")

    missing = File.join(dir, "missing.json")
    _out, err, code = capture(["verify-receipt", missing])
    expect(code).to eq(1)
    expect(err).to include("receipt file not found")
  end
end
