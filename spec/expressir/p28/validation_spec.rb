# frozen_string_literal: true

require "spec_helper"
require "expressir"
require "moxml"

# TODO.p28/05 (D-04 residuals closed): fixtures and goldens for the
# map="xs:year" lexical mapping (10.2.13.2), implementation (10.2.21),
# ref (10.2.19) and the containerObject implementation root
# enumeration split (10.3.7.3), plus the external XML Schema
# validation/declaration hooks in Expressir::P28::Validation.
RSpec.describe Expressir::P28::Validation do
  def fixtures_dir
    File.expand_path("../../fixtures/p28", __dir__)
  end

  def fixture(name)
    File.read(File.join(fixtures_dir, name))
  end

  def load_schema(name)
    Expressir::Express::Parser.from_file(
      File.join(fixtures_dir, "#{name}.exp"),
    ).schemas.first
  end

  def load_config(name)
    Expressir::P28::Configuration.parse(fixture("#{name}.config.xml"))
  end

  def load_population(name)
    Expressir::P21::Parser.parse(fixture("#{name}.p21"))
  end

  def parse_express(text)
    Expressir::Express::Parser.from_exp(text).schemas.first
  end

  def parse_config(xml)
    Expressir::P28::Configuration.parse(xml)
  end

  def parse_population(text)
    Expressir::P21::Parser.parse(text)
  end

  def emit(population, schema, config, **options)
    Expressir::P28::Uos.emit(
      population, schema, configuration: config, **options
    )
  end

  def parse(xml, schema, config)
    Expressir::P28::Uos.parse(xml, schema, configuration: config)
  end

  def canonical(population)
    population.instances.to_h do |pid, record|
      values =
        if record.is_a?(Expressir::P21::ComplexRecord)
          record.records.map { |part| [part.keyword, part.params] }
        else
          [record.keyword, record.params]
        end
      [pid, values]
    end
  end

  def p21(data)
    <<~P21
      ISO-10303-21;
      HEADER;
      FILE_NAME('v.pop','2027-01-01T00:00:00',(''),(''),'','','');
      FILE_SCHEMA(('DEMO'));
      ENDSEC;
      DATA;
      #{data}
      ENDSEC;
      END-ISO-10303-21;
    P21
  end

  def xml_escape(text)
    text.gsub("&", "&amp;").gsub("<", "&lt;").gsub(">", "&gt;")
      .gsub('"', "&quot;")
  end

  def xsd_engine?
    Moxml::Context.new.config.adapter.to_s.include?("Leptris")
  rescue StandardError
    false
  end

  describe "map=xs:year fixture and golden (10.2.13.2)" do
    let(:schema) { load_schema("year_map") }
    let(:config) { load_config("year_map") }
    let(:population) { load_population("year_map") }

    it "emits the year lexical golden and round-trips the population" do
      xml = emit(population, schema, config)
      expect(xml).to eq(fixture("year_map.uos.xml"))
      expect(xml).to include("<Year>2026</Year>")
      expect(xml).to include("<Year>0005</Year>")
      expect(xml).to include("<Year>-0005</Year>")
      expect(canonical(parse(fixture("year_map.uos.xml"), schema, config)))
        .to eq(canonical(population))
    end

    it "derives the xs-year extension simpleType golden" do
      expect(Expressir::P28::Xsd.format(schema, configuration: config))
        .to eq(fixture("year_map.xsd"))
    end

    it "validates the golden uos and rejects an invalid year lexical" do
      skip "no XSD-capable moxml adapter" unless xsd_engine?

      handle = described_class.compile(schema, configuration: config)
      expect(handle.compile_error).to be_nil
      expect(handle.valid?(fixture("year_map.uos.xml"))).to be(true)
      bad = fixture("year_map.uos.xml")
        .sub("<Year>2026</Year>", "<Year>+2026</Year>")
      expect(handle.valid?(bad)).to be(false)
      expect(handle.validate(bad)).not_to be_empty
    end

    it "maps a defined type with the xs:year fundamental to the year lexical form" do
      type_schema = parse_express(<<~EXPRESS)
        SCHEMA year_type_demo;
          TYPE year_code = INTEGER;
          END_TYPE;
          ENTITY thing;
            y : year_code;
          END_ENTITY;
        END_SCHEMA;
      EXPRESS
      type_config = parse_config(<<~XML)
        <configuration xmlns="urn:iso10303-28:ex" id="c1">
          <type select="year_code" map="xs:year"/>
        </configuration>
      XML
      population = parse_population(p21("#1=THING(5);\n#2=THING(-5);"))
      xml = emit(population, type_schema, type_config, prefix: "p")
      expect(xml).to include("<Y>0005</Y>")
      expect(xml).to include("<Y>-0005</Y>")
      expect(canonical(parse(xml, type_schema, type_config)))
        .to eq(canonical(population))
      derived = Expressir::P28::Xsd.format(
        type_schema, configuration: type_config, prefix: "p"
      )
      expect(derived).to include('<xs:restriction base="p:xs-year">')
      expect(derived).to include('<xs:element name="Y" type="p:Year_code">')
      skip "no XSD-capable moxml adapter" unless xsd_engine?

      handle = described_class.compile(
        type_schema, configuration: type_config, prefix: "p"
      )
      expect(handle.valid?(xml)).to be(true)
    end

    it "documents the year lexical mapping and its pattern" do
      expect(Expressir::P28::Year.encode(2026)).to eq("2026")
      expect(Expressir::P28::Year.encode(5)).to eq("0005")
      expect(Expressir::P28::Year.encode(-5)).to eq("-0005")
      expect(Expressir::P28::Year.decode("-0005")).to eq(-5)
      expect(Expressir::P28::Year.decode("0005")).to eq(5)
      expect { Expressir::P28::Year.decode("+2026") }
        .to raise_error(Expressir::UsageError, /xs:year/)
    end
  end

  describe "implementation fixture and golden (10.2.21)" do
    let(:schema) { load_schema("implementation_demo") }
    let(:config) { load_config("implementation_demo") }
    let(:population) { load_population("implementation_demo") }

    it "emits the golden uos with the nominal clause 9 encoding" do
      xml = emit(population, schema, config)
      expect(xml).to eq(fixture("implementation_demo.uos.xml"))
      expect(xml).to include("<Name>Ronald</Name>")
      expect(canonical(parse(xml, schema, config)))
        .to eq(canonical(population))
    end

    it "derives the golden XSD aligning the instance element to the declared type name" do
      derived = Expressir::P28::Xsd.format(schema, configuration: config)
      expect(derived).to eq(fixture("implementation_demo.xsd"))
      expect(derived).to include('<xs:complexType name="RoleImpl">')
      expect(derived).to include(
        '<xs:element name="Role" type="id:RoleImpl" ' \
        'substitutionGroup="exp:Entity" nillable="true">',
      )
    end

    it "validates the golden uos against the user implementation construct" do
      skip "no XSD-capable moxml adapter" unless xsd_engine?

      handle = described_class.compile(schema, configuration: config)
      expect(handle.compile_error).to be_nil
      expect(handle.valid?(fixture("implementation_demo.uos.xml"))).to be(true)
    end

    it "records deterministic validation against a user attribute implementation" do
      skip "no XSD-capable moxml adapter" unless xsd_engine?

      attr_schema = parse_express(<<~EXPRESS)
        SCHEMA attr_impl_demo;
          ENTITY role;
            c : STRING;
            n : STRING;
          END_ENTITY;
        END_SCHEMA;
      EXPRESS
      implementation = '<xs:simpleType><xs:restriction base="xs:integer"/>' \
                       "</xs:simpleType>"
      attr_config = parse_config(<<~XML)
        <configuration xmlns="urn:iso10303-28:ex" id="c1">
          <entity select="role">
            <attribute select="c" implementation="#{xml_escape(implementation)}"/>
            <attribute select="n" implementation="#{xml_escape(implementation)}"/>
          </entity>
        </configuration>
      XML
      population = parse_population(p21("#1=ROLE('abc','42');"))
      xml = emit(population, attr_schema, attr_config, prefix: "p")
      # clause 9 keeps the nominal STRING encoding; validity against the
      # user type is the user's responsibility (10.2.21 NOTE)
      expect(xml).to include("<C>abc</C>")
      expect(xml).to include("<N>42</N>")
      handle = described_class.compile(
        attr_schema, configuration: attr_config, prefix: "p"
      )
      errors = handle.validate(xml)
      expect(errors).not_to be_empty
      expect(errors.map(&:message).join).to include("'C'")
      expect(handle.valid?(xml.sub("<C>abc</C>", "<C>7</C>"))).to be(true)
    end

    it "records deterministic validation when an entity implementation changes the content model" do
      skip "no XSD-capable moxml adapter" unless xsd_engine?

      entity_schema = parse_express(<<~EXPRESS)
        SCHEMA entity_impl_demo;
          ENTITY role;
            name : STRING;
          END_ENTITY;
        END_SCHEMA;
      EXPRESS
      implementation =
        '<xs:complexType name="Role"><xs:simpleContent>' \
        '<xs:extension base="xs:string"/></xs:simpleContent></xs:complexType>'
      entity_config = parse_config(<<~XML)
        <configuration xmlns="urn:iso10303-28:ex" id="c1">
          <entity select="role" implementation="#{xml_escape(implementation)}"/>
        </configuration>
      XML
      population = parse_population(p21("#1=ROLE('Ronald');"))
      xml = emit(population, entity_schema, entity_config, prefix: "p")
      expect(xml).to include("<Name>Ronald</Name>")
      # A simpleContent implementation does not derive from exp:Entity:
      # strict engines reject the schema at compile time, permissive
      # ones reject the instance at validation time.
      rejected = begin
        handle = described_class.compile(
          entity_schema, configuration: entity_config, prefix: "p"
        )
        errors = handle.validate(xml)
        !handle.valid?(xml) && !errors.empty?
      rescue Moxml::XSD::SchemaError
        true
      end
      expect(rejected).to be(true)
    end

    it "parses an implementation fragment into its type declaration" do
      declaration = Expressir::P28::Xsd.implementation_declaration(
        '<xs:complexType name="RoleImpl"/>',
      )
      expect(declaration).to eq(kind: :complex_type, name: "RoleImpl")
      simple = Expressir::P28::Xsd.implementation_declaration(
        '<xs:simpleType name="Code"><xs:restriction base="xs:string"/></xs:simpleType>',
      )
      expect(simple).to eq(kind: :simple_type, name: "Code")
    end

    it "requires a single named type definition for an entity implementation" do
      entity_schema = parse_express(<<~EXPRESS)
        SCHEMA bad_impl_demo;
          ENTITY role;
            name : STRING;
          END_ENTITY;
        END_SCHEMA;
      EXPRESS
      unnamed = "<xs:complexType><xs:complexContent>" \
                "<xs:extension base=\"exp:Entity\"/></xs:complexContent>" \
                "</xs:complexType>"
      unnamed_config = parse_config(<<~XML)
        <configuration xmlns="urn:iso10303-28:ex" id="c1">
          <entity select="role" implementation="#{xml_escape(unnamed)}"/>
        </configuration>
      XML
      expect { Expressir::P28::Xsd.format(entity_schema, configuration: unnamed_config) }
        .to raise_error(Expressir::UsageError, /declare a name/)

      multiple = '<xs:complexType name="Role"/><xs:complexType name="Other"/>'
      multiple_config = parse_config(<<~XML)
        <configuration xmlns="urn:iso10303-28:ex" id="c1">
          <entity select="role" implementation="#{xml_escape(multiple)}"/>
        </configuration>
      XML
      expect { Expressir::P28::Xsd.format(entity_schema, configuration: multiple_config) }
        .to raise_error(Expressir::UsageError, /single xs:complexType/)

      wrong = '<xs:element name="Role" type="xs:string"/>'
      wrong_config = parse_config(<<~XML)
        <configuration xmlns="urn:iso10303-28:ex" id="c1">
          <entity select="role" implementation="#{xml_escape(wrong)}"/>
        </configuration>
      XML
      expect { Expressir::P28::Xsd.format(entity_schema, configuration: wrong_config) }
        .to raise_error(Expressir::UsageError, /complexType or xs:simpleType/)
    end
  end

  describe "ref external declaration content model fixture (10.2.19)" do
    let(:schema) { load_schema("ref_demo") }
    let(:config) { load_config("ref_demo") }
    let(:population) { load_population("ref_demo") }
    let(:external) { { "urn:ext" => fixture("ref_demo.external.xsd") } }

    it "emits the golden uos with the referenced accessor QNames" do
      xml = emit(population, schema, config)
      expect(xml).to eq(fixture("ref_demo.uos.xml"))
      expect(xml).to include('ext:bar="abc"')
      expect(xml).to include("<ext:foo>Ronald</ext:foo>")
      expect(canonical(parse(xml, schema, config)))
        .to eq(canonical(population))
    end

    it "derives the golden XSD with the external namespace import" do
      derived = Expressir::P28::Xsd.format(
        schema, configuration: config,
                external_schema_locations: {
                  "urn:ext" => "ref_demo.external.xsd",
                }
      )
      expect(derived).to eq(fixture("ref_demo.xsd"))
      expect(derived).to include(
        '<xs:import namespace="urn:ext" schemaLocation="ref_demo.external.xsd">',
      )
      expect(derived).to include('<xs:element ref="ext:foo" minOccurs="1">')
      expect(derived).to include('<xs:attribute ref="ext:bar" use="required">')
    end

    it "resolves the external element and attribute declarations" do
      element = described_class.external_declaration(
        "ext:foo", external_schemas: external, configuration: config
      )
      expect(element).to include(
        name: "foo", kind: :element, type: "xs:string",
        namespace: "urn:ext", target_namespace: "urn:ext"
      )
      attribute = described_class.external_declaration(
        "ext:bar", external_schemas: external, configuration: config
      )
      expect(attribute).to include(
        name: "bar", kind: :attribute, type: "xs:string",
      )
      expect(
        described_class.external_declaration(
          "ext:missing", external_schemas: external, configuration: config
        ),
      ).to be_nil
    end

    it "rejects an external schema that does not declare the ref target" do
      skip "no XSD-capable moxml adapter" unless xsd_engine?

      incomplete = <<~XSD
        <xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema"
                   targetNamespace="urn:ext" xmlns:ext="urn:ext"
                   elementFormDefault="qualified">
          <xs:attribute name="bar" type="xs:string"/>
        </xs:schema>
      XSD
      expect do
        described_class.compile(
          schema, configuration: config,
                  external_schemas: { "urn:ext" => incomplete }
        )
      end.to raise_error(Moxml::XSD::SchemaError)
    end

    it "validates the golden uos against the user-supplied external schema" do
      skip "no XSD-capable moxml adapter" unless xsd_engine?

      handle = described_class.compile(
        schema, configuration: config, external_schemas: external
      )
      expect(handle.compile_error).to be_nil
      expect(handle.valid?(fixture("ref_demo.uos.xml"))).to be(true)
    end

    it "records a deterministic failure when the external declaration rejects the nominal encoding" do
      skip "no XSD-capable moxml adapter" unless xsd_engine?

      incompatible = <<~XSD
        <xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema"
                   targetNamespace="urn:ext" xmlns:ext="urn:ext"
                   elementFormDefault="qualified">
          <xs:element name="foo" type="xs:integer"/>
          <xs:attribute name="bar" type="xs:string"/>
        </xs:schema>
      XSD
      handle = described_class.compile(
        schema, configuration: config,
                external_schemas: { "urn:ext" => incompatible }
      )
      expect(handle.valid?(fixture("ref_demo.uos.xml"))).to be(false)
      expect(handle.validate(fixture("ref_demo.uos.xml")).map(&:message).join)
        .to include("'foo'")
    end
  end

  describe "containerObject implementation root enumeration split fixture (10.3.7.3)" do
    let(:schema) { load_schema("container_demo") }
    let(:config) { load_config("container_demo") }
    let(:population) { load_population("container_demo") }

    it "emits the golden uos" do
      xml = emit(population, schema, config)
      expect(xml).to eq(fixture("container_demo.uos.xml"))
      expect(canonical(parse(xml, schema, config)))
        .to eq(canonical(population))
    end

    it "derives the golden XSD splitting the implementation type from the root choice" do
      derived = Expressir::P28::Xsd.format(schema, configuration: config)
      expect(derived).to eq(fixture("container_demo.xsd"))
      expect(derived).to include('<xs:complexType name="ContainerImpl">')
      expect(derived).to include(
        '<xs:element name="container" type="cd:ContainerImpl" ' \
        'abstract="true" substitutionGroup="exp:uos">',
      )
      expect(derived).to include(
        '<xs:element name="uos" type="cd:uos" substitutionGroup="cd:container">',
      )
      expect(derived).to match(
        %r{<xs:complexType name="uos">\s*<xs:complexContent>\s*<xs:extension base="cd:ContainerImpl">\s*<xs:choice minOccurs="0" maxOccurs="unbounded">}m,
      )
      implementation_node = derived[
        %r{<xs:complexType name="ContainerImpl">.*?</xs:complexType>}m,
      ]
      expect(implementation_node).not_to include("<xs:choice")
      expect(implementation_node).to include('<xs:attribute name="kind"')
    end

    it "validates the golden uos against the container replacement type" do
      skip "no XSD-capable moxml adapter" unless xsd_engine?

      handle = described_class.compile(schema, configuration: config)
      expect(handle.compile_error).to be_nil
      expect(handle.valid?(fixture("container_demo.uos.xml"))).to be(true)
    end

    it "rejects an implementation that enumerates root elements itself (10.3.7.3)" do
      implementation =
        '<xs:complexType name="container"><xs:complexContent>' \
        '<xs:extension base="exp:uos">' \
        '<xs:choice minOccurs="0" maxOccurs="unbounded">' \
        '<xs:element ref="p:Role"/></xs:choice>' \
        "</xs:extension></xs:complexContent></xs:complexType>"
      bad_config = parse_config(<<~XML)
        <configuration xmlns="urn:iso10303-28:ex" id="c1">
          <schema>
            <containerObject name="container" implementation="#{xml_escape(implementation)}"/>
          </schema>
        </configuration>
      XML
      expect { Expressir::P28::Xsd.format(schema, configuration: bad_config) }
        .to raise_error(Expressir::UsageError, /root elements/)
    end

    it "requires a named complexType container implementation (10.3.7.3)" do
      simple = '<xs:simpleType name="container">' \
               '<xs:restriction base="xs:string"/></xs:simpleType>'
      simple_config = parse_config(<<~XML)
        <configuration xmlns="urn:iso10303-28:ex" id="c1">
          <schema>
            <containerObject name="container" implementation="#{xml_escape(simple)}"/>
          </schema>
        </configuration>
      XML
      expect { Expressir::P28::Xsd.format(schema, configuration: simple_config) }
        .to raise_error(Expressir::UsageError, /complexType/)

      unnamed = "<xs:complexType><xs:complexContent>" \
                "<xs:extension base=\"exp:uos\"/></xs:complexContent>" \
                "</xs:complexType>"
      unnamed_config = parse_config(<<~XML)
        <configuration xmlns="urn:iso10303-28:ex" id="c1">
          <schema>
            <containerObject name="container" implementation="#{xml_escape(unnamed)}"/>
          </schema>
        </configuration>
      XML
      expect { Expressir::P28::Xsd.format(schema, configuration: unnamed_config) }
        .to raise_error(Expressir::UsageError, /declare a name/)
    end

    it "records deterministic validation when the container implementation requires an attribute" do
      skip "no XSD-capable moxml adapter" unless xsd_engine?

      implementation =
        '<xs:complexType name="ContainerImpl"><xs:complexContent>' \
        '<xs:extension base="exp:uos">' \
        '<xs:attribute name="kind" type="xs:string" use="required"/>' \
        "</xs:extension></xs:complexContent></xs:complexType>"
      required_config = parse_config(<<~XML)
        <configuration xmlns="urn:iso10303-28:ex" id="c1">
          <schema>
            <containerObject name="container" implementation="#{xml_escape(implementation)}"/>
          </schema>
        </configuration>
      XML
      handle = described_class.compile(schema, configuration: required_config)
      golden = fixture("container_demo.uos.xml")
      expect(handle.valid?(golden)).to be(false)
      expect(handle.validate(golden).map(&:message).join)
        .to include("'kind'")
      with_kind = golden.sub("<cd:uos ", '<cd:uos kind="k" ')
      expect(handle.valid?(with_kind)).to be(true)
    end
  end
end
