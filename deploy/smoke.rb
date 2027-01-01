#!/usr/bin/env ruby
# frozen_string_literal: true

# Smoke test for a running Expressir hosted validation service
# (expressir#1098). Sends valid and invalid schemas and populations to
# the service and checks that responses are deterministic and match the
# local `expressir` engine (receipt, `validate check --json` and
# `validate check --format sarif`) when the CLI is available.
#
# Usage:
#   ruby deploy/smoke.rb [BASE_URL] [BEARER_TOKEN]
#
# Environment:
#   EXPRESSIR_SMOKE_URL    default base URL (http://127.0.0.1:8080)
#   EXPRESSIR_SMOKE_TOKEN  bearer token (alternative to the second argument)
#   EXPRESSIR_BIN          local CLI command (default: expressir; e.g.
#                          "bundle exec expressir")
#   EXPECT_HOSTED=1        also assert that server-side path inputs are
#                          rejected (hosted mode)
#
# Exit status is 0 only when every check passes.

require "json"
require "net/http"
require "open3"
require "shellwords"
require "tmpdir"
require "uri"

BASE_URL = (ARGV[0] || ENV.fetch("EXPRESSIR_SMOKE_URL", "http://127.0.0.1:8080"))
  .chomp("/")
TOKEN = ARGV[1] || ENV.fetch("EXPRESSIR_SMOKE_TOKEN", nil)
EXPECT_HOSTED = ENV["EXPECT_HOSTED"] == "1"
EXPRESSIR_BIN = ENV.fetch("EXPRESSIR_BIN", "expressir")

VALID_SCHEMA = <<~EXPRESS
  SCHEMA demo;
    ENTITY e;
      x : INTEGER;
    END_ENTITY;
  END_SCHEMA;
EXPRESS

INVALID_SCHEMA = <<~EXPRESS
  SCHEMA bad;
    ENTITY e;
      items : LIST [5:2] OF STRING;
    END_ENTITY;
  END_SCHEMA;
EXPRESS

POPULATION_SCHEMA = <<~EXPRESS
  SCHEMA pop_demo;
    ENTITY e;
      x : INTEGER;
    WHERE
      WR1 : x > 0;
    END_ENTITY;
  END_SCHEMA;
EXPRESS

def population(instance)
  "ISO-10303-21;\nHEADER;\n" \
    "FILE_NAME('demo.p21','2026-12-31T00:00:00',('a'),('o'),'p','s','z');\n" \
    "FILE_SCHEMA(('POP_DEMO'));\nENDSEC;\nDATA;\n#{instance}\nENDSEC;\n" \
    "END-ISO-10303-21;\n"
end

VALID_POPULATION = population("#1=E(5);")
INVALID_EXCHANGE = population("#1=E('oops');")
INVALID_SEMANTIC = population("#1=E(-5);")
INVALID_TYPING = population("#1=NOPE(5);")

$failures = 0
$skipped = 0

def check(label)
  yield
  puts "PASS #{label}"
rescue StandardError => e
  $failures += 1
  puts "FAIL #{label}: #{e.class}: #{e.message}"
end

def skip_check(label, reason)
  $skipped += 1
  puts "SKIP #{label}: #{reason}"
end

def assert(condition, message)
  raise message unless condition
end

def request(method, path, body = nil)
  uri = URI.join("#{BASE_URL}/", path.delete_prefix("/"))
  http = Net::HTTP.new(uri.host, uri.port)
  http.use_ssl = uri.scheme == "https"
  klass = method == :get ? Net::HTTP::Get : Net::HTTP::Post
  req = klass.new(uri.request_uri)
  req["Authorization"] = "Bearer #{TOKEN}" if TOKEN
  if body
    req["Content-Type"] = "application/json"
    req.body = JSON.generate(body)
  end
  response = http.request(req)
  {
    status: response.code.to_i,
    headers: response.to_hash,
    body: response.body.to_s,
  }
end

def post(path, body)
  request(:post, path, body)
end

def get(path)
  request(:get, path)
end

def json(response, label)
  JSON.parse(response[:body])
rescue JSON::ParserError => e
  raise "#{label}: response is not JSON (#{e.message}): #{response[:body][0, 200]}"
end

def header(response, name)
  Array(response[:headers][name.downcase]).first
end

def local_cli_available?
  out, _err, status = Open3.capture3(*Shellwords.split(EXPRESSIR_BIN),
                                     "version")
  status.success? && !out.strip.empty?
rescue Errno::ENOENT
  false
end

def local_cli(dir, *args, allow_failure: false)
  out, err, status = Open3.capture3(*Shellwords.split(EXPRESSIR_BIN), *args,
                                    chdir: dir)
  unless status.success? || allow_failure
    raise "local `#{EXPRESSIR_BIN} #{args.join(' ')}` failed " \
          "(exit #{status.exitstatus}): #{err.strip}"
  end
  out
end

LOCAL_ENGINE = local_cli_available?

puts "expressir hosted validation smoke test"
puts "  target: #{BASE_URL}"
puts "  auth:   #{TOKEN ? 'bearer token' : 'none'}"
puts "  local engine: #{LOCAL_ENGINE ? EXPRESSIR_BIN : 'unavailable (parity checks skipped)'}"
puts

check("GET /v1/health reports ok") do
  response = get("/v1/health")
  assert(response[:status] == 200, "status #{response[:status]}: #{response[:body]}")
  body = json(response, "health")
  assert(body["status"] == "ok", "status field #{body['status'].inspect}")
  assert(body["service"] == "expressir", "service #{body['service'].inspect}")
end

check("GET /openapi.json serves the OpenAPI 3.1 contract") do
  response = get("/openapi.json")
  assert(response[:status] == 200,
         "status #{response[:status]}: #{response[:body][0, 200]}")
  body = json(response, "openapi")
  assert(body["openapi"].to_s.start_with?("3.1"),
         "openapi #{body['openapi'].inspect}")
  %w[/v1/check /v1/validate /v1/receipt].each do |path|
    assert(body.fetch("paths").key?(path), "missing path #{path}")
  end
end

check("POST /v1/validate exchange valid and invalid populations are deterministic") do
  valid_payload = {
    "mode" => "exchange", "schema_source" => POPULATION_SCHEMA,
    "population_source" => VALID_POPULATION
  }
  invalid_payload = valid_payload.merge("population_source" => INVALID_EXCHANGE)
  valid_first = post("/v1/validate", valid_payload)
  valid_second = post("/v1/validate", valid_payload)
  invalid_first = post("/v1/validate", invalid_payload)
  invalid_second = post("/v1/validate", invalid_payload)
  [valid_first, invalid_first].each do |response|
    assert(response[:status] == 200,
           "status #{response[:status]}: #{response[:body][0, 200]}")
  end
  assert(valid_first[:body] == valid_second[:body], "valid response not deterministic")
  assert(invalid_first[:body] == invalid_second[:body],
         "invalid response not deterministic")
  valid = json(valid_first, "exchange valid")
  invalid = json(invalid_first, "exchange invalid")
  assert(valid["valid"] == true, "valid population reported invalid: #{valid}")
  assert(invalid["valid"] == false, "invalid population reported valid")
  assert(invalid.fetch("errors").any? { |e| e["id"] == "check_p21_value_domain" },
         "missing clause 8.1.3 exchange error: #{invalid['errors']}")
end

check("POST /v1/validate semantic rules distinguish valid and invalid populations") do
  base = { "mode" => "semantic", "schema_source" => POPULATION_SCHEMA }
  valid_payload = base.merge("population_source" => VALID_POPULATION)
  invalid_payload = base.merge("population_source" => INVALID_SEMANTIC)
  valid_first = post("/v1/validate", valid_payload)
  valid_second = post("/v1/validate", valid_payload)
  invalid_first = post("/v1/validate", invalid_payload)
  assert(valid_first[:body] == valid_second[:body],
         "valid semantic response not deterministic")
  valid = json(valid_first, "semantic valid")
  invalid = json(invalid_first, "semantic invalid")
  assert(valid["valid"] == true, "valid population reported invalid: #{valid}")
  assert(invalid["valid"] == false, "WHERE violation reported valid")
  finding = invalid.fetch("findings").first
  assert(finding && finding["rule_id"] == "WR1" && finding["instance"] == "#1",
         "unexpected semantic finding: #{finding.inspect}")
end

check("POST /v1/validate typing reports instance typing issues") do
  base = { "mode" => "typing", "schema_source" => POPULATION_SCHEMA }
  valid = json(post("/v1/validate",
                    base.merge("population_source" => VALID_POPULATION)),
               "typing valid")
  invalid = json(post("/v1/validate",
                      base.merge("population_source" => INVALID_TYPING)),
                 "typing invalid")
  assert(valid["valid"] == true, "valid typing population reported invalid")
  assert(valid.dig("instances", 0, "entities") == ["e"],
         "unexpected typed entities: #{valid['instances'].inspect}")
  assert(invalid["valid"] == false, "unknown keyword reported valid")
  issues = invalid.dig("instances", 0, "issues")
  assert(issues.is_a?(Array) && !issues.empty?, "missing typing issues")
end

Dir.mktmpdir("expressir-smoke-") do |dir|
  File.binwrite(File.join(dir, "demo.exp"), VALID_SCHEMA)
  File.binwrite(File.join(dir, "bad.exp"), INVALID_SCHEMA)

  {
    "demo.exp" => VALID_SCHEMA,
    "bad.exp" => INVALID_SCHEMA,
  }.each do |name, source|
    check("POST /v1/receipt sources matches local receipt for #{name}") do
      payload = { "sources" => [{ "path" => name, "source" => source }] }
      first = post("/v1/receipt", payload)
      second = post("/v1/receipt", payload)
      assert(first[:status] == 200,
             "status #{first[:status]}: #{first[:body][0, 200]}")
      assert(first[:body] == second[:body], "receipt response not deterministic")
      receipt = json(first, "receipt #{name}")
      assert(receipt["receipt_version"] == 1, "receipt_version missing")
      assert(receipt.dig("files", 0, "path") == name,
             "recorded path #{receipt.dig('files', 0, 'path').inspect}")
      expected_ok = name == "demo.exp"
      assert(receipt.dig("summary", "ok") == expected_ok,
             "summary.ok #{receipt.dig('summary', 'ok').inspect}")
      unless expected_ok
        assert(receipt.fetch("findings").any? { |f| f["clause"] },
               "invalid receipt findings lack clause citations")
      end
      if LOCAL_ENGINE
        expected = local_cli(dir, "receipt", "--no-timestamp", name)
        assert(first[:body] == expected,
               "service receipt differs from local engine receipt")
      else
        skip_check("local receipt parity for #{name}", "expressir CLI unavailable")
      end
    end

    check("POST /v1/check matches local validate check for #{name}") do
      response = post("/v1/check", { "source" => source })
      assert(response[:status] == 200,
             "status #{response[:status]}: #{response[:body][0, 200]}")
      report = json(response, "check #{name}")
      assert(report["valid"] == (name == "demo.exp"),
             "valid #{report['valid'].inspect}")
      if LOCAL_ENGINE
        local = JSON.parse(local_cli(dir, "validate", "check", "--json", name,
                                     allow_failure: true))
        subset = report.slice("valid", "errors", "warnings")
        assert(subset == local.slice("valid", "errors", "warnings"),
               "check report differs from `expressir validate check --json`")
      else
        skip_check("local validate check parity for #{name}",
                   "expressir CLI unavailable")
      end
    end

    check("POST /v1/check format sarif matches local SARIF for #{name}") do
      payload = {
        "source" => source, "format" => "sarif", "artifact_path" => name
      }
      first = post("/v1/check", payload)
      second = post("/v1/check", payload)
      assert(first[:status] == 200,
             "status #{first[:status]}: #{first[:body][0, 200]}")
      assert(header(first, "content-type").to_s.start_with?("application/sarif+json"),
             "content-type #{header(first, 'content-type').inspect}")
      assert(first[:body] == second[:body], "SARIF response not deterministic")
      document = json(first, "sarif #{name}")
      assert(document["version"] == "2.1.0", "SARIF version #{document['version'].inspect}")
      uri = document.dig("runs", 0, "results", 0, "locations", 0,
                         "physicalLocation", "artifactLocation", "uri")
      assert(uri.nil? || uri == name, "artifact URI #{uri.inspect}")
      if LOCAL_ENGINE
        local = JSON.parse(local_cli(dir, "validate", "check", "--format",
                                     "sarif", name, allow_failure: true))
        assert(document == local,
               "SARIF document differs from `expressir validate check --format sarif`")
      else
        skip_check("local SARIF parity for #{name}", "expressir CLI unavailable")
      end
    end
  end
end

if EXPECT_HOSTED
  check("hosted mode rejects server-side path inputs") do
    check_path = post("/v1/check", { "path" => "/etc/hosts" })
    parse_paths = post("/v1/parse", { "paths" => ["/etc/hosts"] })
    receipt_paths = post("/v1/receipt", { "paths" => ["/etc/hosts"] })
    [check_path, parse_paths, receipt_paths].each do |response|
      assert(response[:status] == 400,
             "expected 400, got #{response[:status]}: #{response[:body][0, 200]}")
      error = json(response, "hosted rejection").fetch("error")
      assert(error["code"] == "invalid_input",
             "expected invalid_input, got #{error['code'].inspect}")
      assert(error["message"].to_s.include?("hosted"),
             "unexpected error message #{error['message'].inspect}")
    end
  end
end

puts
puts "failures: #{$failures}, skipped: #{$skipped}"
exit($failures.zero? ? 0 : 1)
