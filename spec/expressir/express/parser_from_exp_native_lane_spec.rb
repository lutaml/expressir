# frozen_string_literal: true

require "json"
require "open3"
require "rbconfig"
require "spec_helper"

# Issue #1060: Parser.from_exp routes source strings through the native
# attached lane (Core.parse_to_model_attached — the lane the LSP
# document already uses) when the core extension binds it, keeping the
# Ruby Builder lane for use_native: false and no-native runs. The two
# lanes must agree on the serialized model and the attached remarks.
RSpec.describe Expressir::Express::Parser, ".from_exp native lane" do
  def walk(node, acc = [])
    return acc unless node.is_a?(Expressir::Model::ModelElement)

    acc << node
    node.class.traversal_attributes.each do |attr|
      value = node.public_send(attr)
      case value
      when Array
        value.each { |child| walk(child, acc) }
      when Expressir::Model::ModelElement
        walk(value, acc)
      end
    end
    acc
  end

  def remark_signature(model)
    walk(model).flat_map do |node|
      Array(node.untagged_remarks).map do |remark|
        [node.class.name, remark.text, remark.format, remark.placement,
         remark.region, remark.source_offset]
      end
    end
  end

  def native_lane?
    Expressir::Express::Core.bind?(:parse_to_model) &&
      Expressir::Model::ExpFile.respond_to?(:instantiate)
  end

  let(:syntax_fixtures) do
    Dir[File.expand_path("../../syntax/*.exp", __dir__)].sort
  end

  it "matches the Ruby Builder lane's model and remarks on the fixture corpus", :ruby_lane do
    skip "native attached lane unavailable" unless native_lane?

    mismatches = syntax_fixtures.filter_map do |file|
      source = File.read(file)
      lanes = begin
        [described_class.from_exp(source),
         described_class.from_exp(source, use_native: false)]
      rescue Expressir::Express::Error::SchemaParseFailure
        # Fixtures other specs use for failure behavior: both lanes
        # report SchemaParseFailure (covered below).
        next
      end
      same = lanes[0].to_hash == lanes[1].to_hash &&
        remark_signature(lanes[0]) == remark_signature(lanes[1])
      File.basename(file) unless same
    end
    expect(mismatches).to be_empty
  end

  it "matches the Ruby Builder lane on annotated and remarked source", :ruby_lane do
    skip "native attached lane unavailable" unless native_lane?

    source = <<~EXP
      SCHEMA docs_schema;
        (** an inline annotation on the entity *)
        ENTITY documented;
          value : INTEGER; -- a trailing remark
        WHERE
          WR1: value > 0; (* a block remark on the rule *)
        END_ENTITY;
        --- a tail annotation in the schema scope
      END_SCHEMA;
    EXP
    native = described_class.from_exp(source, annotations: true)
    ruby = described_class.from_exp(source, annotations: true, use_native: false)

    expect(native.to_hash).to eq(ruby.to_hash)
    expect(remark_signature(native)).to eq(remark_signature(ruby))
    formats = walk(native).flat_map do |node|
      Array(node.untagged_remarks).map(&:format)
    end
    expect(formats).to include(Expressir::Model::RemarkFormat::TAIL_ANNOTATION)
  end

  it "attaches a single-line compound trailing remark like the Ruby Builder lane", :ruby_lane do
    skip "native attached lane unavailable" unless native_lane?

    source = <<~EXPRESS
      SCHEMA s;
      FUNCTION f(n : INTEGER) : BOOLEAN;
        LOCAL x : INTEGER := 0; END_LOCAL;
        CASE n OF 1 : x := 2; END_CASE; -- why
        RETURN (TRUE);
      END_FUNCTION;
      END_SCHEMA;
    EXPRESS
    native = described_class.from_exp(source)
    ruby = described_class.from_exp(source, use_native: false)

    expect(native.to_s).to eq(ruby.to_s)
    expect(native.to_s).to include("END_CASE; -- why")
  end

  it "returns a pathless model whose base_path matches the Ruby Builder lane", :ruby_lane do
    skip "native attached lane unavailable" unless native_lane?

    source = "SCHEMA s; ENTITY a; x : b; END_ENTITY; " \
             "ENTITY b; y : INTEGER; END_ENTITY; END_SCHEMA;"
    native = described_class.from_exp(source)
    ruby = described_class.from_exp(source, use_native: false)
    schema = native.schemas.first

    expect([native.path, schema.file, schema.file_basename])
      .to eq([nil, nil, nil])
    expect(schema.entities.first.attributes.first.type.base_path).to eq(".s.b")
    expect(native.to_hash).to eq(ruby.to_hash)
  end

  it "keeps byte-exact declaration spans past multibyte content" do
    skip "native attached lane unavailable" unless native_lane?

    source = <<~EXP
      SCHEMA span_schema;
      (* drift ééééé *)
      ENTITY late_entity;
        a : STRING;
      END_ENTITY;
      END_SCHEMA;
    EXP
    model = described_class.from_exp(source, include_source: true)
    entities = model.schemas.first.entities
    start_b = source.b.index("ENTITY late_entity;")
    expected = source.b.index("END_ENTITY;", start_b) +
      "END_ENTITY;".length - start_b

    expect(entities.first.source_offset).to eq(start_b)
    expect(entities.first.source_length).to eq(expected)
  end

  it "matches the Ruby Builder lane on comment-free and comment-like string sources", :ruby_lane do
    skip "native attached lane unavailable" unless native_lane?

    [
      "SCHEMA s; ENTITY e; a : INTEGER; END_ENTITY; END_SCHEMA;",
      "SCHEMA s; CONSTANT c : STRING := '-- (* not a remark *)'; " \
      "END_CONSTANT; END_SCHEMA;",
    ].each do |source|
      expect(described_class.from_exp(source).to_hash)
        .to eq(described_class.from_exp(source, use_native: false).to_hash)
    end
  end

  it "raises SchemaNotFoundError for a remark-only source" do
    skip "native attached lane unavailable" unless native_lane?

    expect { described_class.from_exp("-- only a remark\n") }
      .to raise_error(Expressir::SchemaNotFoundError, /no schema found/)
  end

  it "wraps native parse failures as SchemaParseFailure" do
    skip "native attached lane unavailable" unless native_lane?

    source = "SCHEMA s; ENTITY a; x : ; END_ENTITY; END_SCHEMA;"
    expect { described_class.from_exp(source) }
      .to raise_error(Expressir::Express::Error::SchemaParseFailure,
                      /\(from string\)/)
  end

  it "keeps use_native: false on the Ruby Builder lane", :ruby_lane do
    source = "SCHEMA s; CONSTANT c : BOOLEAN := 4 ** 2; " \
             "END_CONSTANT; END_SCHEMA;"
    model = described_class.from_exp(source, use_native: false)
    expression = model.schemas.first.constants.first.expression

    expect(expression)
      .to be_a(Expressir::Model::Expressions::BinaryExpression)
    expect(expression.operator)
      .to eq(Expressir::Model::Expressions::BinaryExpression::EXPONENTIATION)
    expect(described_class.from_exp(source).to_hash).to eq(model.to_hash)
  end

  it "falls back to the Ruby Builder lane under EXPRESSIR_DISABLE_NATIVE=1", :ruby_lane do
    source = <<~EXP
      SCHEMA fallback_schema;
        ENTITY parent;
          x : INTEGER;
        END_ENTITY;
        ENTITY child SUBTYPE OF (parent);
          y : STRING; -- child remark
        END_ENTITY;
      END_SCHEMA;
    EXP
    expected = described_class.from_exp(source)
    script = <<~RUBY
      require "expressir"
      require "json"

      def walk(node, acc = [])
        return acc unless node.is_a?(Expressir::Model::ModelElement)

        acc << node
        node.class.traversal_attributes.each do |attr|
          value = node.public_send(attr)
          case value
          when Array then value.each { |child| walk(child, acc) }
          when Expressir::Model::ModelElement then walk(value, acc)
          end
        end
        acc
      end

      model = Expressir::Express::Parser.from_exp(ARGF.read)
      remarks = walk(model).flat_map do |node|
        Array(node.untagged_remarks).map do |remark|
          [node.class.name, remark.text, remark.format, remark.placement,
           remark.region, remark.source_offset]
        end
      end
      puts JSON.generate(
        hash: model.to_hash,
        native: Expressir::Express::Core::NATIVE_AVAILABLE,
        path: model.path,
        entity_file: model.schemas.first.file,
        base_path: model.schemas.first.entities.last.subtype_of.first.base_path,
        remarks: remarks,
      )
    RUBY
    out, err, status = Open3.capture3(
      { "EXPRESSIR_DISABLE_NATIVE" => "1" },
      RbConfig.ruby,
      "-e",
      script,
      stdin_data: source,
    )
    raise "lane failed: #{err}" unless status.success?

    result = JSON.parse(out)
    expect(result["native"]).to be(false)
    expect(result["hash"]).to eq(expected.to_hash)
    expect(result["path"]).to be_nil
    expect(result["entity_file"]).to be_nil
    expect(result["base_path"]).to eq(".fallback_schema.parent")
    expect(result["remarks"])
      .to eq(JSON.parse(JSON.generate(remark_signature(expected))))
    expect(result["remarks"].map { |row| row[1] }).to eq(["child remark"])
  end
end
