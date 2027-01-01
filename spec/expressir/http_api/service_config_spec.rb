# frozen_string_literal: true

require "spec_helper"
require "expressir"
require "tmpdir"
require "yaml"

RSpec.describe Expressir::HttpApi::ServiceConfig do
  around do |example|
    keys = %w[EXPRESSIR_SERVE_CONFIG EXPRESSIR_TEST_TOKEN]
    saved = keys.to_h { |key| [key, ENV.fetch(key, nil)] }
    keys.each { |key| ENV.delete(key) }
    example.run
  ensure
    keys.each do |key|
      saved[key].nil? ? ENV.delete(key) : ENV[key] = saved[key]
    end
  end

  def parse(text, path: "service.yml")
    described_class.new(YAML.safe_load(text), path: path)
  end

  it "parses a complete hosted validation configuration" do
    Dir.mktmpdir do |dir|
      ENV["EXPRESSIR_TEST_TOKEN"] = "env-secret"
      token_file = File.join(dir, "beta.token")
      File.write(token_file, "file-secret\n")
      config = parse(<<~YAML)
        hosted: true
        server:
          host: 0.0.0.0
          port: 9090
          max_body: 2048
          timeout: 15
          allowed_origins:
            - https://ci.example
        auth:
          tokens:
            - tenant: acme
              token: acme-secret
            - tenant: demo
              token_env: EXPRESSIR_TEST_TOKEN
            - token_file: #{token_file}
        rate_limit:
          requests: 10
          window_seconds: 60
      YAML
      aggregate_failures do
        expect(config.hosted?).to be(true)
        expect(config.path).to eq("service.yml")
        expect(config.server).to eq(
          "host" => "0.0.0.0", "port" => 9090, "max_body" => 2048,
          "timeout" => 15.0, "allowed_origins" => ["https://ci.example"]
        )
        expect(config.allowed_origins).to eq(["https://ci.example"])
        expect(config.tokens).to eq(
          "acme-secret" => "acme",
          "env-secret" => "demo",
          "file-secret" => "default",
        )
        expect(config.rate_limit).to eq(
          "requests" => 10, "window_seconds" => 60.0,
        )
        expect(config.rate_limiter).to be_a(Expressir::HttpApi::RateLimiter)
        expect(config.rate_limiter.requests).to eq(10)
      end
    end
  end

  it "defaults every section when the document is empty" do
    config = described_class.new({})
    aggregate_failures do
      expect(config.hosted?).to be(false)
      expect(config.server).to eq({})
      expect(config.tokens).to eq({})
      expect(config.rate_limit).to be_nil
      expect(config.rate_limiter).to be_nil
      expect(config.allowed_origins).to eq([])
    end
  end

  it "rejects unknown keys in every section" do
    aggregate_failures do
      expect { described_class.new({ "bogus" => true }) }
        .to raise_error(described_class::ConfigError, /unknown config key.*bogus/)
      expect { parse("server:\n  threads: 4\n") }
        .to raise_error(described_class::ConfigError, /unknown server key.*threads/)
      expect { parse("auth:\n  tokens:\n    - token: x\n      role: admin\n") }
        .to raise_error(described_class::ConfigError, /unknown auth\.tokens\[0\] key.*role/)
      expect { parse("rate_limit:\n  requests: 1\n  window_seconds: 60\n  burst: 2\n") }
        .to raise_error(described_class::ConfigError, /unknown rate_limit key.*burst/)
    end
  end

  it "requires exactly one token source per auth entry" do
    aggregate_failures do
      expect { parse("auth:\n  tokens:\n    - tenant: a\n") }
        .to raise_error(described_class::ConfigError, /exactly one of/)
      expect do
        parse("auth:\n  tokens:\n    - token: a\n      token_env: B\n")
      end.to raise_error(described_class::ConfigError, /exactly one of/)
      expect { parse("auth:\n  tokens:\n    - token: \"\"\n") }
        .to raise_error(described_class::ConfigError, /non-empty string/)
      expect { parse("auth:\n  tokens:\n    - token_env: EXPRESSIR_TEST_TOKEN\n") }
        .to raise_error(described_class::ConfigError, /not set or empty/)
      expect do
        parse("auth:\n  tokens:\n    - token_file: /no/such/token\n")
      end.to raise_error(described_class::ConfigError, /not found/)
      expect { parse("auth:\n  tokens: []\n") }
        .to raise_error(described_class::ConfigError, /non-empty array/)
      expect { parse("auth: {}\n") }
        .to raise_error(described_class::ConfigError, /auth\.tokens/)
    end
  end

  it "rejects duplicate tokens and malformed tenants" do
    aggregate_failures do
      expect do
        parse(<<~YAML)
          auth:
            tokens:
              - tenant: a
                token: same
              - tenant: b
                token: same
        YAML
      end.to raise_error(described_class::ConfigError, /repeats an earlier token/)
      expect do
        parse("auth:\n  tokens:\n    - tenant: \"\"\n      token: x\n")
      end.to raise_error(described_class::ConfigError, /tenant/)
    end
  end

  it "validates server, rate_limit and hosted values" do
    aggregate_failures do
      expect { parse("server:\n  port: 70000\n") }
        .to raise_error(described_class::ConfigError, /between 0 and 65535/)
      expect { parse("server:\n  max_body: 0\n") }
        .to raise_error(described_class::ConfigError, /must be positive/)
      expect { parse("server:\n  timeout: -1\n") }
        .to raise_error(described_class::ConfigError, /zero or positive/)
      expect { parse("server:\n  host: \"\"\n") }
        .to raise_error(described_class::ConfigError, /server\.host/)
      expect { parse("server:\n  allowed_origins: https://x\n") }
        .to raise_error(described_class::ConfigError, /allowed_origins/)
      expect { parse("rate_limit:\n  requests: 1\n") }
        .to raise_error(described_class::ConfigError, /window_seconds is required/)
      expect { parse("rate_limit:\n  requests: 0\n  window_seconds: 60\n") }
        .to raise_error(described_class::ConfigError, /positive integer/)
      expect { parse("rate_limit:\n  requests: 1\n  window_seconds: -1\n") }
        .to raise_error(described_class::ConfigError, /positive number/)
      expect { parse("hosted: maybe\n") }
        .to raise_error(described_class::ConfigError, /hosted must be true or false/)
    end
  end

  it "loads from a file and resolves --config and EXPRESSIR_SERVE_CONFIG" do
    Dir.mktmpdir do |dir|
      path = File.join(dir, "service.yml")
      File.write(path, "hosted: true\nserver:\n  port: 9100\n")
      loaded = described_class.load(path)
      by_option = described_class.resolve({ "config" => path })
      ENV["EXPRESSIR_SERVE_CONFIG"] = path
      by_env = described_class.resolve({})
      option_wins = described_class.resolve({ "config" => path })
      ENV.delete("EXPRESSIR_SERVE_CONFIG")
      aggregate_failures do
        expect(loaded.server).to eq("port" => 9100)
        expect(by_option.server).to eq("port" => 9100)
        expect(by_env.server).to eq("port" => 9100)
        expect(option_wins.hosted?).to be(true)
        expect(described_class.resolve({})).to be_nil
      end
    end
  end

  it "reports missing and malformed config files" do
    Dir.mktmpdir do |dir|
      malformed = File.join(dir, "bad.yml")
      File.write(malformed, "server: [unclosed\n")
      aggregate_failures do
        expect { described_class.load(File.join(dir, "missing.yml")) }
          .to raise_error(described_class::ConfigError, /config file not found/)
        expect { described_class.load(malformed) }
          .to raise_error(described_class::ConfigError, /invalid YAML/)
        expect { described_class.new(["not", "a", "mapping"]) }
          .to raise_error(described_class::ConfigError, /YAML mapping/)
      end
    end
  end
end
