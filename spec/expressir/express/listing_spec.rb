# frozen_string_literal: true

require "spec_helper"
require "tempfile"

RSpec.describe Expressir::Express::Listing do
  def parse_schemas(sources)
    files = sources.map do |name, source|
      f = Tempfile.new(["#{name}1", ".exp"])
      f.write(source)
      f.close
      f
    end
    repository = Expressir::Express::Parser.from_files(files.map(&:path),
                                                       skip_references: true)
    schemas = repository.schemas.compact
    files.each(&:unlink)
    schemas
  end

  let(:schemas) do
    parse_schemas(
      "support" => <<~EXP,
        SCHEMA support;
        TYPE label = STRING; END_TYPE;
        ENTITY thing;
          name : STRING;
        END_ENTITY;
        END_SCHEMA;
      EXP
      "root" => <<~EXP,
        SCHEMA root;
        USE FROM support (label, thing);
        TYPE identifier = label; END_TYPE;
        ENTITY person;
          id : identifier;
        WHERE
          WR1: TRUE;
        END_ENTITY;
        FUNCTION foo : BOOLEAN;
          RETURN (TRUE);
        END_FUNCTION;
        END_SCHEMA;
      EXP
    )
  end

  describe ".list" do
    it "emits SCHEMA header, counts, interfaces, and SCHEMA.name declarations" do
      text = described_class.list(schemas)
      aggregate_failures do
        expect(text).to match(/^SCHEMA root;/)
        expect(text).to match(/^SCHEMA support;/)
        expect(text).to include("USE FROM support(...);")
        expect(text).to include("TYPE ROOT.identifier;")
        expect(text).to include("ENTITY ROOT.person;")
        expect(text).to include("FUNCTION ROOT.foo;")
        expect(text).to match(/\(\* TYPE\s+1 \*\)/)
        expect(text).to match(/\(\* ENTITY\s+1 \*\)/)
      end
    end
  end

  describe ".smrl_xml" do
    it "wraps schemas in concatenated_express_file_content_list" do
      text = described_class.smrl_xml(schemas, source: "fixture.exp")
      aggregate_failures do
        expect(text).to include("<concatenated_express_file_content_list>")
        expect(text).to include("</concatenated_express_file_content_list>")
        expect(text).to include("<schema>root</schema>")
        expect(text).to include("<schema>support</schema>")
        expect(text).to include("<use-from>support(...)</use-from>")
        expect(text).to include("<type>root.identifier</type>")
        expect(text).to include("<entity>root.person</entity>")
        expect(text).to include("<function>root.foo</function>")
        expect(text).to include("<!-- File: fixture.exp -->")
      end
    end
  end

  describe "eengine oracle fixture bodies" do
    [
      %w[empty_schema empty_schema],
      ["examples/cloud_computing_foundation_schema",
       "examples/cloud_computing_foundation_schema"],
      ["examples/nested_functions_test_schema",
       "examples/nested_functions_test_schema"],
      ["examples/cybersecurity_threat_detection_schema",
       "examples/cybersecurity_threat_detection_schema"],
    ].each do |schema_path, fixture_name|
      it "matches the committed eengine list body for #{fixture_name}" do
        exp = File.join(Expressir.root.to_s, "spec", "fixtures",
                        "#{schema_path}.exp")
        fixture = File.join(Expressir.root.to_s, "spec", "fixtures",
                            "#{fixture_name}-list.txt")
        repository = Expressir::Express::Parser.from_files(
          [exp], skip_references: true
        )
        expected = File.read(fixture).lines
          .drop_while { |line| !line.start_with?("SCHEMA ") }.join

        expect(described_class.list(repository.schemas)).to eq(expected)
      end
    end
  end

  describe "XML eengine parity" do
    let(:small_path) do
      File.join(Expressir.root.to_s, "spec", "fixtures", "oracle", "eengine",
                "schemas", "small.exp")
    end

    let(:expected_xml_body) do
      <<~XML
        <concatenated_express_file_content_list>

        <!-- 1 Schema:
           small
        -->

        <schema>small</schema>
          <!-- TYPE                   3 -->
          <!-- ENTITY                 5 -->
          <!-- FUNCTION               1 -->
          <!-- PROCEDURE              0 -->
          <!-- RULE                   0 -->
          <!-- SUBTYPE_CONSTRAINT     0 -->

          <constant>min_weight</constant>
        #{'  '}
          <type>small.colour</type>
          <type>small.label</type>
          <type>small.shape</type>
          <entity>small.Base</entity>
          <entity>small.Child</entity>
          <entity>small.Holder</entity>
          <entity>small.Spare</entity>
          <entity>small.Top</entity>
          <function>small.doubled</function>
        </concatenated_express_file_content_list>
      XML
    end

    it "matches the eengine arm_longform XML body" do
      repository = Expressir::Express::Parser.from_files(
        [small_path], skip_references: true
      )
      xml = described_class.smrl_xml(repository.schemas, source: small_path,
                                                         mode: :arm)
      body = xml[xml.index("<concatenated_express_file_content_list>")..]
      expect(body).to eq(expected_xml_body)
    end

    it "downcases entity names outside ARM mode" do
      repository = Expressir::Express::Parser.from_files(
        [small_path], skip_references: true
      )
      xml = described_class.smrl_xml(repository.schemas, mode: :resource)
      aggregate_failures do
        expect(xml).to include("<entity>small.base</entity>")
        expect(xml).not_to include("<entity>small.Base</entity>")
      end
    end
  end

  describe "nested declarations and interfaces" do
    it "lists nested functions and title-cases arm/mim interface targets" do
      schemas = parse_schemas(
        "mid" => <<~EXP,
          SCHEMA mid_arm;
          ENTITY mid_thing;
            name : STRING;
          END_ENTITY;
          END_SCHEMA;
        EXP
        "root" => <<~EXP,
          SCHEMA root_arm;
          USE FROM mid_arm;
          FUNCTION outer : INTEGER;
            FUNCTION inner : INTEGER;
              RETURN (1);
            END_FUNCTION;
            RETURN (1);
          END_FUNCTION;
          END_SCHEMA;
        EXP
      )
      text = described_class.list(schemas)
      aggregate_failures do
        expect(text).to include("USE FROM Mid_arm;")
        expect(text).to include("  FUNCTION ROOT_ARM.outer;\n    " \
                                "FUNCTION ROOT_ARM.inner;")
      end
    end
  end
end
