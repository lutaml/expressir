# frozen_string_literal: true

require "spec_helper"
require "expressir"
require "moxml"

# TODO.p28/05: the clause 8 configured XML Schema binding directives
# applied over the clause 7 derivation — attribute representations
# (8.6), tagless aggregate forms (8.2.2), map (8.3.6), keep (10.2.11),
# use (10.2.20), notation (10.2.16), facet (10.2.22), the schema and
# uosElement directives (10.3.7/10.3.8), and the select patterns.
RSpec.describe Expressir::P28::Xsd do
  def parse_express(text)
    Expressir::Express::Parser.from_exp(text).schemas.first
  end

  def parse_config(xml)
    Expressir::P28::Configuration.parse(xml)
  end

  def derive(schema, config, **options)
    Expressir::P28::Xsd.format(schema, configuration: config, **options)
  end

  let(:schema) do
    parse_express(<<~EXPRESS)
      SCHEMA xsd_config_demo;
        TYPE colour = ENUMERATION OF (red, green);
        END_TYPE;
        TYPE code = STRING;
        END_TYPE;
        TYPE label_text = STRING;
        END_TYPE;
        ENTITY person;
          name : STRING;
        END_ENTITY;
        ENTITY shipment;
          name : STRING;
          count : OPTIONAL INTEGER;
          code_value : code;
          hue : colour;
          mover : person;
          agent : person;
          home : OPTIONAL person;
          stops : LIST [1:?] OF person;
          tags : LIST [1:?] OF STRING;
          scores : LIST [1:?] OF INTEGER;
          payload : BINARY;
        END_ENTITY;
        ENTITY xml_note;
          body : STRING;
        END_ENTITY;
      END_SCHEMA;
    EXPRESS
  end

  it "derives attribute-content as xs:attribute accessors (8.6.3)" do
    config = parse_config(<<~XML)
      <configuration xmlns="urn:iso10303-28:ex" id="c1">
        <entity select="shipment">
          <attribute select="name" exp-attribute="attribute-content"/>
          <attribute select="mover" exp-attribute="attribute-content"/>
          <attribute select="scores" exp-attribute="attribute-content"/>
        </entity>
      </configuration>
    XML
    derived = derive(schema, config)
    expect(derived).to include(
      '<xs:attribute name="Name" use="required" type="xs:string">',
    )
    expect(derived).to include(
      '<xs:attribute name="Mover" use="required" type="xs:IDREF">',
    )
    expect(derived).to match(
      %r{<xs:attribute name="Scores" use="required">\s*<xs:simpleType>\s*<xs:list itemType="xs:integer">},
    )
  end

  it "derives double-tag accessors as a sequence over the entity instance element (8.6.4.3)" do
    config = parse_config(<<~XML)
      <configuration xmlns="urn:iso10303-28:ex" id="c1">
        <entity select="shipment" name="Consignment">
          <attribute select="mover" exp-attribute="double-tag"/>
        </entity>
      </configuration>
    XML
    derived = derive(schema, config)
    expect(derived).to match(
      %r{<xs:element name="Mover">\s*<xs:complexType>\s*<xs:sequence>\s*<xs:element ref="[^"]+:Person" minOccurs="0">},
    )
  end

  it "derives type-tag attributes as instance element references (8.6.5)" do
    config = parse_config(<<~XML)
      <configuration xmlns="urn:iso10303-28:ex" id="c1">
        <entity select="shipment">
          <attribute select="agent" exp-attribute="type-tag"/>
        </entity>
      </configuration>
    XML
    derived = derive(schema, config)
    expect(derived).not_to include('name="Agent"')
    expect(derived).to match(/<xs:element ref="[^"]+:Person">/)
  end

  it "derives no-tag-simple as a simpleContent extension (10.5.1.6)" do
    express = <<~EXPRESS
      SCHEMA translation_demo;
        ENTITY translation;
          contents : STRING;
          lang : STRING;
        END_ENTITY;
      END_SCHEMA;
    EXPRESS
    config = parse_config(<<~XML)
      <configuration xmlns="urn:iso10303-28:ex" id="c1">
        <option concrete-attribute="attribute-content"/>
        <entity select="translation" name="Translation">
          <attribute select="contents" exp-attribute="no-tag-simple"/>
          <attribute select="lang" name="lang"/>
        </entity>
      </configuration>
    XML
    derived = derive(parse_express(express), config)
    expect(derived).to match(
      %r{<xs:complexType name="Translation">\s*<xs:simpleContent>\s*<xs:extension base="xs:string">\s*<xs:attribute name="lang" use="required" type="xs:string">},
    )
  end

  it "derives the tagless forms of aggregate accessors (8.2.2)" do
    config = parse_config(<<~XML)
      <configuration xmlns="urn:iso10303-28:ex" id="c1">
        <entity select="shipment" name="Consignment">
          <attribute select="stops" tagless="true"/>
          <attribute select="tags" tagless="false"/>
          <attribute select="scores" tagless="false"/>
        </entity>
      </configuration>
    XML
    derived = derive(schema, config)
    # entity aggregate, tagless=true -> IDREFS (8.2.2.8.1)
    expect(derived).to match(
      %r{<xs:element name="Stops">\s*<xs:simpleType>\s*<xs:restriction base="xs:IDREFS">},
    )
    # string aggregate, tagless=false -> sequence of string-wrapper (9.8.2)
    expect(derived).to match(
      %r{<xs:element name="Tags">\s*<xs:complexType>\s*<xs:sequence>\s*<xs:element ref="exp:string-wrapper" minOccurs="0" maxOccurs="unbounded">},
    )
    # integer aggregate, tagless=false -> sequence of long-wrapper
    expect(derived).to match(
      %r{<xs:element name="Scores">\s*<xs:complexType>\s*<xs:sequence>\s*<xs:element ref="exp:long-wrapper" minOccurs="0" maxOccurs="unbounded">},
    )
  end

  it "defaults tagless to true for simple/enum bases and false for strings (10.2.8)" do
    config = parse_config(<<~XML)
      <configuration xmlns="urn:iso10303-28:ex" id="c1">
        <option naming-convention="camel-case"/>
      </configuration>
    XML
    derived = derive(schema, config)
    expect(derived).to match(
      %r{<xs:element name="Scores">\s*<xs:simpleType>\s*<xs:list itemType="xs:integer">},
    )
    expect(derived).to match(
      %r{<xs:element name="Tags">\s*<xs:complexType>\s*<xs:sequence>\s*<xs:element ref="exp:string-wrapper"},
    )
  end

  it "derives map on defined types (8.3.6) and primitive attributes (8.6.4.1)" do
    config = parse_config(<<~XML)
      <configuration xmlns="urn:iso10303-28:ex" id="c1">
        <type select="code" map="xs:Name"/>
        <entity select="shipment">
          <attribute select="name" map="xs:QName"/>
          <attribute select="payload" map="xs:base64Binary"/>
        </entity>
      </configuration>
    XML
    derived = derive(schema, config)
    expect(derived).to match(
      %r{<xs:simpleType name="Code">\s*<xs:restriction base="xs:Name">},
    )
    expect(derived).to include(
      '<xs:element name="Name" type="xs:QName">',
    )
    expect(derived).to include(
      '<xs:element name="Payload" type="exp:base64Binary">',
    )
  end

  it "rejects a map value not permitted for the fundamental type (10.2.13)" do
    config = parse_config(<<~XML)
      <configuration xmlns="urn:iso10303-28:ex" id="c1">
        <entity select="shipment">
          <attribute select="count" map="xs:Name"/>
        </entity>
      </configuration>
    XML
    expect { derive(schema, config) }
      .to raise_error(Expressir::UsageError, /xs:Name/)
  end

  it "omits entities, types and attributes with keep=false (10.2.11)" do
    config = parse_config(<<~XML)
      <configuration xmlns="urn:iso10303-28:ex" id="c1">
        <type select="colour" keep="false"/>
        <entity select="xml_note" keep="false"/>
        <entity select="shipment">
          <attribute select="hue" keep="false"/>
        </entity>
      </configuration>
    XML
    derived = derive(schema, config)
    expect(derived).not_to include('name="Colour"')
    expect(derived).not_to include("Xml_note")
    expect(derived).not_to include('name="Hue"')
    expect(derived).to include('name="Shipment"')
  end

  it "applies use to the accessor minimum cardinality (10.2.20)" do
    config = parse_config(<<~XML)
      <configuration xmlns="urn:iso10303-28:ex" id="c1">
        <entity select="shipment">
          <attribute select="count" use="required"/>
          <attribute select="name" use="optional"/>
        </entity>
      </configuration>
    XML
    derived = derive(schema, config)
    expect(derived).to include('<xs:element name="Count" type="xs:integer">')
    expect(derived).to include(
      '<xs:element name="Name" minOccurs="0" nillable="true" type="xs:string">',
    )
  end

  it "derives notation as the xml:notation attribute (8.3.1.3/8.6.4.1)" do
    config = parse_config(<<~XML)
      <configuration xmlns="urn:iso10303-28:ex" id="c1">
        <type select="label_text" notation="text/plain"/>
        <entity select="shipment">
          <attribute select="name" notation="application/x-name"/>
        </entity>
      </configuration>
    XML
    derived = derive(schema, config)
    expect(derived).to match(
      %r{<xs:complexType name="Label_text">\s*<xs:simpleContent>\s*<xs:extension base="xs:string">\s*<xs:attribute ref="xml:notation" fixed="text/plain">},
    )
    expect(derived).to match(
      %r{<xs:element name="Name">\s*<xs:complexType>\s*<xs:simpleContent>\s*<xs:extension base="xs:string">\s*<xs:attribute ref="xml:notation" fixed="application/x-name">},
    )
  end

  it "applies facet attributes to the entity complexType (10.2.22)" do
    config = parse_config(<<~XML)
      <configuration xmlns="urn:iso10303-28:ex" id="c1">
        <entity select="person" facet="abstract=true"/>
      </configuration>
    XML
    derived = derive(schema, config)
    expect(derived).to include(
      '<xs:complexType name="Person" abstract="true">',
    )
  end

  it "applies schema directive options and renames the uos element (10.3.7/10.3.8)" do
    config = parse_config(<<~XML)
      <configuration xmlns="urn:iso10303-28:ex" id="c1">
        <schema targetNamespace="urn:example:x"
                elementFormDefault="qualified"
                attributeFormDefault="qualified"
                schema-version="1.1" embed-schema-items="true"/>
        <uosElement name="unit"/>
      </configuration>
    XML
    derived = derive(schema, config, prefix: "p")
    doc = Moxml::Context.new.parse(derived)
    attrs = doc.root.attributes.to_h { |a| [a.name, a.value] }
    expect(attrs["targetNamespace"]).to eq("urn:example:x")
    expect(attrs["elementFormDefault"]).to eq("qualified")
    expect(attrs["attributeFormDefault"]).to eq("qualified")
    expect(attrs["version"]).to eq("1.1")
    # embed-schema-items: the base components are inlined
    expect(derived).not_to include("xs:import")
    expect(derived).to include('name="boolean-wrapper"')
    expect(derived).to include('<xs:element name="unit" type="p:unit"')
    expect(derived).to include('<xs:complexType name="unit">')
  end

  it "maps xml-prefixed identifiers to x-m-l (8.1.2)" do
    config = parse_config(<<~XML)
      <configuration xmlns="urn:iso10303-28:ex" id="c1">
        <option naming-convention="camel-case"/>
      </configuration>
    XML
    derived = derive(schema, config)
    expect(derived).to include('name="x-m-lNote"')
  end

  it "applies facet through select patterns (10.2.26)" do
    pattern_schema = parse_express(<<~EXPRESS)
      SCHEMA pattern_demo;
        ENTITY customer;
          a : STRING;
        END_ENTITY;
        ENTITY supplier;
          b : STRING;
        END_ENTITY;
        ENTITY organization;
          c : STRING;
        END_ENTITY;
      END_SCHEMA;
    EXPRESS
    config = parse_config(<<~XML)
      <configuration xmlns="urn:iso10303-28:ex" id="c1">
        <entity select="?+er" facet="abstract=true"/>
      </configuration>
    XML
    derived = derive(pattern_schema, config)
    expect(derived).to include(
      '<xs:complexType name="Customer" abstract="true">',
    )
    expect(derived).to include(
      '<xs:complexType name="Supplier" abstract="true">',
    )
    expect(derived).to include('<xs:complexType name="Organization">')
  end

  it "derives no-tag attributes as the associated entity's accessors (8.6.6)" do
    config = parse_config(<<~XML)
      <configuration xmlns="urn:iso10303-28:ex" id="c1">
        <entity select="shipment" name="Consignment">
          <attribute select="name" name="Title"/>
          <attribute select="mover" exp-attribute="no-tag"/>
        </entity>
      </configuration>
    XML
    derived = derive(schema, config)
    expect(derived).not_to include('name="Mover"')
    expect(derived).to include('<xs:element name="Title" type="xs:string">')
    expect(derived).to match(
      %r{<xs:complexType name="Consignment">.*<xs:element name="Name" type="xs:string">.*</xs:complexType>}m,
    )
  end
end
