# frozen_string_literal: true

require "spec_helper"
require "expressir"
require "json"
require "tmpdir"

RSpec.describe "bidirectional short-form/long-form MCP tools" do # rubocop:disable RSpec/DescribeClass
  let(:registry) { Expressir::Mcp::ToolRegistry.new }
  let(:longform_source) do
    <<~EXP
      SCHEMA root_lf;

      CONSTANT
        max_len : INTEGER := 10;
      END_CONSTANT;

      TYPE label = STRING;
      END_TYPE;

      ENTITY base_thing;
        x : INTEGER;
      END_ENTITY;

      ENTITY child
        SUBTYPE OF (base_thing);
        name : label;
      END_ENTITY;

      FUNCTION helper(n : INTEGER) : INTEGER;
        RETURN (n + 1);
      END_FUNCTION;

      RULE r FOR (child);
      WHERE
        ok: helper(1) > 0;
      END_RULE;

      END_SCHEMA;
    EXP
  end

  def tool_json(name, args = {})
    result = registry.call(name, args)
    expect(result["isError"]).to be_falsey
    JSON.parse(result["content"][0]["text"])
  end

  def tool_error(name, args = {})
    result = registry.call(name, args)
    expect(result["isError"]).to be(true)
    result["content"][0]["text"]
  end

  def write_file(dir, name, content)
    path = File.join(dir, name)
    File.write(path, content)
    path
  end

  def shortform_text
    <<~EXP
      SCHEMA support;
      TYPE label = STRING;
      END_TYPE;
      ENTITY base_thing;
        x : INTEGER;
      END_ENTITY;
      FUNCTION helper(n : INTEGER) : INTEGER;
        RETURN (n + 1);
      END_FUNCTION;
      END_SCHEMA;

      SCHEMA root;
      USE FROM support (base_thing);
      REFERENCE FROM support (label AS ident, helper);
      ENTITY child SUBTYPE OF (base_thing);
        name : ident;
      END_ENTITY;
      RULE r FOR (child);
        WHERE ok : helper(1) > 0;
      END_RULE;
      END_SCHEMA;
    EXP
  end

  def shortform_files(dir)
    support = write_file(dir, "support.exp", <<~EXP)
      SCHEMA support;
      TYPE label = STRING;
      END_TYPE;
      ENTITY base_thing;
        x : INTEGER;
      END_ENTITY;
      FUNCTION helper(n : INTEGER) : INTEGER;
        RETURN (n + 1);
      END_FUNCTION;
      END_SCHEMA;
    EXP
    root = write_file(dir, "root.exp", <<~EXP)
      SCHEMA root;
      USE FROM support (base_thing);
      REFERENCE FROM support (label AS ident, helper);
      ENTITY child SUBTYPE OF (base_thing);
        name : ident;
      END_ENTITY;
      RULE r FOR (child);
        WHERE ok : helper(1) > 0;
      END_RULE;
      END_SCHEMA;
    EXP
    [root, support]
  end

  def flatten_text(root_path, **options)
    dir = File.dirname(root_path)
    files = Dir.glob(File.join(dir, "*.exp"))
    repo = Expressir::Express::Parser.from_files(files, skip_references: true)
    declared = File.read(root_path)[/^SCHEMA\s+(\w+)/i, 1]
    root = repo.schemas.find { |schema| schema.id.casecmp?(declared) }
    schema = Expressir::Express::Shtolo.new(
      root, repo,
      longform_name: options[:longform_name] || "#{root.id}_lf",
      extenders: options[:extenders] || :all,
      prune: options.fetch(:prune, true),
      typeof: options.fetch(:typeof, false),
      native: false
    ).flatten.schema
    yield schema if block_given?
    Expressir::Express::Formatter.format(schema)
  end

  it "registers both tools" do
    aggregate_failures do
      expect(registry.names).to include("decompose_schema", "check_equivalence")
      descriptor = registry.list.find { |tool| tool["name"] == "decompose_schema" }
      expect(descriptor["description"]).to include("long-form")
      expect(descriptor["inputSchema"]).to be_a(Hash)
    end
  end

  describe "decompose_schema" do
    it "splits a longform source with a plan" do
      result = tool_json(
        "decompose_schema",
        {
          "source" => longform_source,
          "plan" => {
            "root" => %w[child r],
            "support_x" => %w[base_thing label max_len helper],
          },
        },
      )

      aggregate_failures do
        expect(result["root"]).to eq("root")
        expect(result["schemas"].map { |item| item["id"] }).to eq(%w[root support_x])
        root = result["schemas"].find { |item| item["id"] == "root" }
        expect(root["declarations"]).to eq(%w[child r])
        expect(root["interfaces"]).to eq(
          [
            {
              "kind" => "USE",
              "schema" => "support_x",
              "items" => [{ "name" => "base_thing", "as" => nil }],
            },
            {
              "kind" => "REFERENCE",
              "schema" => "support_x",
              "items" => [
                { "name" => "helper", "as" => nil },
                { "name" => "label", "as" => nil },
              ],
            },
          ],
        )
        expect(result["interfaces"]).to eq(
          "root" => root["interfaces"],
          "support_x" => [],
        )
        expect(result["text"]).to include("SCHEMA root;")
        expect(result["text"]).to include("SCHEMA support_x;")
        reparsed = Expressir::Express::Parser.from_exp(
          result["text"], skip_references: true
        )
        expect(reparsed.schemas.map(&:id)).to eq(%w[root support_x])
      end
    end

    it "decomposes a longform path automatically, un-munging clashes" do
      dir = Dir.mktmpdir("decompose-mcp-")
      begin
        path = write_file(dir, "main_lf.exp", <<~EXP)
          SCHEMA main_lf;
          ENTITY farming_dot_dog;
            name : STRING;
          END_ENTITY;
          ENTITY herder;
            dogs : SET OF farming_dot_dog;
          END_ENTITY;
          ENTITY pet_shows_dot_dog;
            breed : STRING;
          END_ENTITY;
          ENTITY show;
            dogs : SET [1:?] OF pet_shows_dot_dog;
          END_ENTITY;
          END_SCHEMA;
        EXP
        result = tool_json("decompose_schema", { "path" => path })

        aggregate_failures do
          expect(result["schemas"].map { |item| item["id"] })
            .to eq(%w[main_lf farming pet_shows])
          farming = result["schemas"].find { |item| item["id"] == "farming" }
          expect(farming["declarations"]).to eq(["dog"])
          root = result["schemas"].find { |item| item["id"] == "main_lf" }
          expect(root["interfaces"].map { |iface| iface["schema"] })
            .to eq(%w[farming pet_shows])
          pet_shows = root["interfaces"].find do |iface|
            iface["schema"] == "pet_shows"
          end
          expect(pet_shows["items"]).to eq(
            [{ "name" => "dog", "as" => "pet_shows_dot_dog" }],
          )
        end
      ensure
        FileUtils.remove_entry(dir)
      end
    end

    it "selects the named schema from a multi-schema longform input" do
      source = <<~EXP
        SCHEMA first;
        ENTITY a;
          x : INTEGER;
        END_ENTITY;
        END_SCHEMA;

        SCHEMA second;
        ENTITY b;
          y : STRING;
        END_ENTITY;
        END_SCHEMA;
      EXP
      result = tool_json(
        "decompose_schema",
        { "source" => source, "schema" => "second" },
      )
      aggregate_failures do
        expect(result["root"]).to eq("second")
        expect(result["text"]).to include("ENTITY b;")
        expect(result["text"]).not_to include("ENTITY a;")
      end
    end

    it "reports bad inputs and plans as tool errors" do
      aggregate_failures do
        expect(tool_error("decompose_schema", {})).to include("provide")
        expect(tool_error("decompose_schema",
                          { "source" => longform_source,
                            "plan" => "bad" }))
          .to include("plan must be an object")
        expect(tool_error("decompose_schema",
                          { "source" => longform_source,
                            "plan" => { "root" => ["ghost"] } }))
          .to include("unknown declaration 'ghost'")
        expect(tool_error("decompose_schema",
                          { "source" => longform_source,
                            "schema" => "missing" }))
          .to include("no schema 'missing'")
        expect(tool_error("decompose_schema",
                          { "source" => longform_source,
                            "root_name" => 42 }))
          .to include("root_name must be a string")
        expect(tool_error("decompose_schema",
                          { "source" => longform_source,
                            "unmunge" => "yes" }))
          .to include("unmunge must be a boolean")
      end
    end
  end

  describe "check_equivalence" do
    it "checks a shortform path against its flattened longform path" do
      dir = Dir.mktmpdir("equivalence-mcp-")
      begin
        root_path, = shortform_files(dir)
        longform_path = write_file(dir, "root_lf.exp",
                                   flatten_text(root_path))
        result = tool_json(
          "check_equivalence",
          { "path" => root_path, "longform_path" => longform_path },
        )

        aggregate_failures do
          expect(result["equivalent"]).to be(true)
          expect(result["root"]).to eq("root")
          expect(result["longform_name"]).to eq("root_lf")
          expect(result["differences"]).to eq([])
          expect(result["report"]).to include("Equivalent:")
        end
      end
    end

    it "generates the longform when none is supplied" do
      dir = Dir.mktmpdir("equivalence-mcp-")
      begin
        root_path, = shortform_files(dir)
        result = tool_json(
          "check_equivalence",
          { "path" => root_path, "engine" => "ruby" },
        )
        aggregate_failures do
          expect(result["equivalent"]).to be(true)
          expect(result["longform_name"]).to eq("root_lf")
        end
      end
    end

    it "accepts short-form and longform source text" do
      source = <<~EXP
        SCHEMA demo;
        ENTITY e;
          x : INTEGER;
        END_ENTITY;
        END_SCHEMA;
      EXP
      repository = Expressir::Express::Parser.from_exp(
        source, skip_references: true
      )
      longform = Expressir::Express::Shtolo.new(
        repository.schemas.first, repository,
        longform_name: "demo_lf", native: false
      ).flatten.schema
      result = tool_json(
        "check_equivalence",
        {
          "source" => source,
          "longform" => Expressir::Express::Formatter.format(longform),
        },
      )
      aggregate_failures do
        expect(result["equivalent"]).to be(true)
        expect(result["root"]).to eq("demo")
        expect(result["longform_name"]).to eq("demo_lf")
      end
    end

    it "reports differences with clause context" do
      dir = Dir.mktmpdir("equivalence-mcp-")
      begin
        root_path, = shortform_files(dir)
        mutated = flatten_text(root_path) do |schema|
          child = schema.entities.find { |entity| entity.id == "child" }
          child.attributes.first.type =
            Expressir::Model::DataTypes::Integer.new
        end
        result = tool_json(
          "check_equivalence",
          {
            "path" => root_path,
            "longform" => mutated,
          },
        )
        difference = result["differences"].find do |item|
          item["kind"] == "attribute_difference"
        end

        aggregate_failures do
          expect(result["equivalent"]).to be(false)
          expect(result["report"]).to include("Not equivalent:")
          expect(difference).not_to be_nil
          expect(difference["path"]).to include("child.attributes")
          expect(difference["clause"]).to include("9.2.1.4")
          expect(difference["message"]).to include("attribute")
        end
      end
    end

    it "honours extenders, prune, typeof and ignore_remarks" do
      dir = Dir.mktmpdir("equivalence-mcp-")
      begin
        root_path = write_file(dir, "root.exp", <<~EXP)
          SCHEMA root;
          ENTITY base_thing;
            x : INTEGER;
          END_ENTITY;
          TYPE pick = EXTENSIBLE SELECT (base_thing);
          END_TYPE;
          ENTITY box;
            p : pick;
          END_ENTITY;
          END_SCHEMA;
        EXP
        none_text = flatten_text(root_path, extenders: :none)
        result = tool_json(
          "check_equivalence",
          {
            "path" => root_path,
            "longform" => none_text,
            "extenders" => "none",
          },
        )
        expect(result["equivalent"]).to be(true)

        mismatched = tool_json(
          "check_equivalence",
          { "path" => root_path, "longform" => none_text },
        )
        expect(mismatched["equivalent"]).to be(false)
        expect(mismatched["differences"].map { |item| item["kind"] })
          .to include("type_difference")

        typeof_text = flatten_text(root_path, typeof: true)
        typed = tool_json(
          "check_equivalence",
          { "path" => root_path, "longform" => typeof_text, "typeof" => true },
        )
        expect(typed["equivalent"]).to be(true)

        unpruned_dir = Dir.mktmpdir("equivalence-mcp-prune-")
        begin
          pruned_root = write_file(unpruned_dir, "prune.exp", <<~EXP)
            SCHEMA prune_demo;
            ENTITY e;
              v : INTEGER;
            END_ENTITY;
            FUNCTION orphan(x : INTEGER) : INTEGER;
              RETURN (x);
            END_FUNCTION;
            END_SCHEMA;
          EXP
          pruned_longform = flatten_text(pruned_root, prune: true)
          strict = tool_json(
            "check_equivalence",
            {
              "path" => pruned_root,
              "longform" => pruned_longform,
              "schema" => "prune_demo",
              "prune" => false,
            },
          )
          expect(strict["equivalent"]).to be(false)
          expect(strict["differences"].map { |item| item["kind"] })
            .to include("missing_declaration")

          default_check = tool_json(
            "check_equivalence",
            {
              "path" => pruned_root,
              "longform" => pruned_longform,
              "schema" => "prune_demo",
            },
          )
          expect(default_check["equivalent"]).to be(true)
        ensure
          FileUtils.remove_entry(unpruned_dir)
        end
      ensure
        FileUtils.remove_entry(dir)
      end
    end

    it "reports input errors" do
      aggregate_failures do
        expect(tool_error("check_equivalence", {})).to include("provide source or path")
        expect(tool_error("check_equivalence",
                          { "source" => "SCHEMA s; END_SCHEMA;",
                            "extenders" => "some" }))
          .to include("extenders must be one of")
        expect(tool_error("check_equivalence",
                          { "source" => "SCHEMA s; END_SCHEMA;",
                            "engine" => "bogus" }))
          .to include("engine must be one of")
        expect(tool_error("check_equivalence",
                          { "path" => "/no/such/root.exp" }))
          .to include("file not found")
        expect(tool_error("check_equivalence",
                          { "source" => "SCHEMA s; END_SCHEMA;",
                            "longform_path" => "/no/such/lf.exp" }))
          .to include("file not found")
      end
    end
  end
end
