# frozen_string_literal: true

require "spec_helper"
require "expressir"
require "moxml"

# TODO.p28/05 (D-04 residuals): the configured clause 8 XML Schema
# derivation for the tag-source (8.5.11), type-tag non-entity (8.6.5/
# 7.4.3), double-tag aggregate (8.6.4.3), attribute-content
# sequence-of-elements aggregate (8.6.3), non-entity content=ref
# (8.6.3), nested aggregate (8.2.2.4/10.3.6), synthetic/new entity
# (8.5.4.5/10.3.3), inverse (10.3.5/8.6.2), implementation (10.2.21),
# ref (10.2.19), inheritance mapping (8.5.4), generate-keys (8.4.6/
# 8.5.9), and the schema/document directives (10.3.7-10.3.10).
RSpec.describe Expressir::P28::Xsd do
  def parse_express(text)
    Expressir::Express::Parser.from_exp(text).schemas.first
  end

  def parse_config(xml)
    Expressir::P28::Configuration.parse(xml)
  end

  def derive(schema, config, **options)
    Expressir::P28::Xsd.format(
      schema, configuration: config, prefix: "p", **options
    )
  end

  describe "no-tag (10.5.1.5/8.6.6)" do
    let(:schema) do
      parse_express(<<~EXPRESS)
        SCHEMA no_tag_xsd;
          ENTITY role;
            role_name : STRING;
          END_ENTITY;
          ENTITY person;
            who : role;
            age : INTEGER;
          END_ENTITY;
        END_SCHEMA;
      EXPRESS
    end

    it "replaces the accessor with the associated entity's accessors" do
      config = parse_config(<<~XML)
        <configuration xmlns="urn:iso10303-28:ex" id="c1">
          <entity select="person">
            <attribute select="who" exp-attribute="no-tag"/>
          </entity>
        </configuration>
      XML
      derived = derive(schema, config)
      expect(derived).not_to include('name="Who"')
      expect(derived).to match(
        %r{<xs:complexType name="Person">.*<xs:element name="Role_name" type="xs:string">.*<xs:element name="Age" type="xs:integer">}m,
      )
    end

    it "raises on an accessor name conflict (10.2.5)" do
      conflict_schema = parse_express(<<~EXPRESS)
        SCHEMA conflict;
          ENTITY role;
            name : STRING;
          END_ENTITY;
          ENTITY person;
            name : STRING;
            who : role;
          END_ENTITY;
        END_SCHEMA;
      EXPRESS
      config = parse_config(<<~XML)
        <configuration xmlns="urn:iso10303-28:ex" id="c1">
          <entity select="person">
            <attribute select="who" exp-attribute="no-tag"/>
          </entity>
        </configuration>
      XML
      expect { derive(conflict_schema, config) }
        .to raise_error(Expressir::UsageError, /conflict/)
    end

    it "raises on a polymorphic associated entity (10.2.5)" do
      poly_schema = parse_express(<<~EXPRESS)
        SCHEMA poly;
          ENTITY base_thing;
            name : STRING;
          END_ENTITY;
          ENTITY sub_thing SUBTYPE OF (base_thing);
            id : STRING;
          END_ENTITY;
          ENTITY owner;
            thing : base_thing;
          END_ENTITY;
        END_SCHEMA;
      EXPRESS
      config = parse_config(<<~XML)
        <configuration xmlns="urn:iso10303-28:ex" id="c1">
          <entity select="owner">
            <attribute select="thing" exp-attribute="no-tag"/>
          </entity>
        </configuration>
      XML
      expect { derive(poly_schema, config) }
        .to raise_error(Expressir::UsageError, /no-tag/)
    end
  end

  describe "tag-source/tag-values (10.2.17/8.5.11)" do
    let(:schema) do
      parse_express(<<~EXPRESS)
        SCHEMA tag_source_xsd;
          ENTITY thing;
            k : STRING;
            label : STRING;
          END_ENTITY;
        END_SCHEMA;
      EXPRESS
    end

    it "emits dynamic subtype elements and makes the tag-source accessor optional" do
      config = parse_config(<<~XML)
        <configuration xmlns="urn:iso10303-28:ex" id="c1">
          <entity select="thing" tag-source="k" tag-values="a_kind b_kind"/>
        </configuration>
      XML
      derived = derive(schema, config)
      expect(derived).to include(
        '<xs:element name="a_kind" type="p:Thing" nillable="true" block="#all">',
      )
      expect(derived).to include(
        '<xs:element name="b_kind" type="p:Thing" nillable="true" block="#all">',
      )
      expect(derived).to include(
        '<xs:element name="K" minOccurs="0" nillable="true" type="xs:string">',
      )
    end

    it "uses the inheritance substitution group when inheritance=true (8.5.11)" do
      config = parse_config(<<~XML)
        <configuration xmlns="urn:iso10303-28:ex" id="c1">
          <option inheritance="true"/>
          <entity select="thing" tag-source="k" tag-values="a_kind"/>
        </configuration>
      XML
      derived = derive(schema, config)
      expect(derived).to include(
        '<xs:element name="a_kind" type="p:Thing" nillable="true" block="extension restriction" substitutionGroup="p:Thing">',
      )
    end
  end

  describe "type-tag on named non-entity data types (8.6.5/7.4.3)" do
    let(:schema) do
      parse_express(<<~EXPRESS)
        SCHEMA type_tag_xsd;
          TYPE code = STRING;
          END_TYPE;
          ENTITY item;
            label : STRING;
          END_ENTITY;
          ENTITY box;
            c : code;
            cs : LIST [1:?] OF code;
            items : LIST [1:?] OF item;
          END_ENTITY;
        END_SCHEMA;
      EXPRESS
    end

    it "declares the defined type instance element and references it (8.4.3)" do
      config = parse_config(<<~XML)
        <configuration xmlns="urn:iso10303-28:ex" id="c1">
          <entity select="box">
            <attribute select="c" exp-attribute="type-tag"/>
            <attribute select="cs" exp-attribute="type-tag"/>
          </entity>
        </configuration>
      XML
      derived = derive(schema, config)
      expect(derived).to include('<xs:element name="Code-wrapper" nillable="true">')
      expect(derived).to include('<xs:extension base="p:Code">')
      expect(derived).to include('<xs:element ref="p:Code-wrapper">')
      expect(derived).to include(
        '<xs:element ref="p:Code-wrapper" minOccurs="0" maxOccurs="unbounded">',
      )
    end

    it "references the component entity instance element for an entity aggregate" do
      config = parse_config(<<~XML)
        <configuration xmlns="urn:iso10303-28:ex" id="c1">
          <entity select="box">
            <attribute select="items" exp-attribute="type-tag"/>
          </entity>
        </configuration>
      XML
      derived = derive(schema, config)
      expect(derived).to include(
        '<xs:element ref="p:Item" minOccurs="0" maxOccurs="unbounded">',
      )
    end
  end

  describe "double-tag on aggregates (8.6.4.3)" do
    let(:schema) do
      parse_express(<<~EXPRESS)
        SCHEMA double_tag_xsd;
          TYPE tags = LIST [1:?] OF STRING;
          END_TYPE;
          ENTITY box;
            t : tags;
            nums : LIST [1:?] OF INTEGER;
          END_ENTITY;
        END_SCHEMA;
      EXPRESS
    end

    it "references the defined aggregate instance element and anonymous Seq elements" do
      config = parse_config(<<~XML)
        <configuration xmlns="urn:iso10303-28:ex" id="c1">
          <entity select="box">
            <attribute select="t" exp-attribute="double-tag"/>
            <attribute select="nums" exp-attribute="double-tag"/>
          </entity>
        </configuration>
      XML
      derived = derive(schema, config)
      expect(derived).to match(
        %r{<xs:element name="T">\s*<xs:complexType>\s*<xs:sequence>\s*<xs:element ref="p:Tags" minOccurs="0">},
      )
      expect(derived).to match(
        %r{<xs:element name="Nums">\s*<xs:complexType>\s*<xs:sequence>\s*<xs:element ref="p:Seq-long-wrapper" minOccurs="0">},
      )
      expect(derived).to include('<xs:element name="Seq-long-wrapper"')
    end
  end

  describe "attribute-content aggregate and non-entity content=ref (8.6.3/9.4.2)" do
    let(:schema) do
      parse_express(<<~EXPRESS)
        SCHEMA attr_content_xsd;
          TYPE code = STRING;
          END_TYPE;
          ENTITY box;
            c : code;
            flags : LIST [1:?] OF STRING;
          END_ENTITY;
        END_SCHEMA;
      EXPRESS
    end

    it "types sequence-of-elements accessor attributes as xs:IDREF" do
      config = parse_config(<<~XML)
        <configuration xmlns="urn:iso10303-28:ex" id="c1">
          <option concrete-attribute="attribute-content"/>
          <entity select="box">
            <attribute select="flags" tagless="false"/>
            <attribute select="c" content="ref"/>
          </entity>
        </configuration>
      XML
      derived = derive(schema, config)
      expect(derived).to include(
        '<xs:attribute name="Flags" use="required" type="xs:IDREF">',
      )
      expect(derived).to include(
        '<xs:attribute name="C" use="required" type="xs:IDREF">',
      )
      expect(derived).to include('<xs:element name="Seq-string-wrapper"')
    end
  end

  describe "nested aggregates (8.2.2.4/10.2.9/10.3.6)" do
    let(:schema) do
      parse_express(<<~EXPRESS)
        SCHEMA nested_xsd;
          TYPE matrix = LIST [1:?] OF LIST [1:?] OF REAL;
          END_TYPE;
          ENTITY box;
            m : matrix;
            raw : LIST [1:?] OF LIST [1:?] OF REAL;
          END_ENTITY;
        END_SCHEMA;
      EXPRESS
    end

    it "derives the multi-dimensional defined type and sequence-of-rows accessors" do
      config = parse_config(<<~XML)
        <configuration xmlns="urn:iso10303-28:ex" id="c1">
          <entity select="box" name="Crate">
            <attribute select="m" flatten="false"/>
            <attribute select="raw" flatten="false">
              <aggregate name="Row"/>
            </attribute>
          </entity>
        </configuration>
      XML
      derived = derive(schema, config)
      expect(derived).to match(
        %r{<xs:complexType name="Matrix">\s*<xs:sequence>\s*<xs:element ref="exp:double-wrapper" minOccurs="0" maxOccurs="unbounded">},
      )
      expect(derived).to match(
        %r{<xs:element name="M">\s*<xs:complexType>\s*<xs:sequence>\s*<xs:element ref="p:Seq-double-wrapper" minOccurs="0" maxOccurs="unbounded">},
      )
      expect(derived).to include(
        '<xs:element ref="p:Row" minOccurs="0" maxOccurs="unbounded">',
      )
      expect(derived).to include('<xs:element name="Row" nillable="true">')
    end

    it "flattens by default as a serialized array (8.2.2.4.2)" do
      config = parse_config(<<~XML)
        <configuration xmlns="urn:iso10303-28:ex" id="c1">
          <entity select="box" name="Crate"/>
        </configuration>
      XML
      derived = derive(schema, config)
      expect(derived).to match(
        %r{<xs:element name="Raw">\s*<xs:complexType>\s*<xs:sequence>\s*<xs:element ref="exp:double-wrapper" minOccurs="0" maxOccurs="unbounded"></xs:element>\s*</xs:sequence>\s*<xs:attribute name="ref" type="xs:IDREF" use="optional">},
      )
    end
  end

  describe "synthetic and new entity types (10.3.3/8.5.4.5)" do
    let(:schema) do
      parse_express(<<~EXPRESS)
        SCHEMA synthetic_xsd;
          ENTITY base_a;
            shared : INTEGER;
          END_ENTITY;
          ENTITY base_b;
            extra : STRING;
          END_ENTITY;
          ENTITY role;
            name : STRING;
          END_ENTITY;
        END_SCHEMA;
      EXPRESS
    end

    it "derives the synthetic complexType and inheritance-free instance element" do
      config = parse_config(<<~XML)
        <configuration xmlns="urn:iso10303-28:ex" id="c1">
          <entity synthetic="base_a base_b" name="Both"/>
        </configuration>
      XML
      derived = derive(schema, config)
      expect(derived).to match(
        %r{<xs:complexType name="Both">\s*<xs:complexContent>\s*<xs:extension base="exp:Entity">\s*<xs:all>.*<xs:element name="Shared" type="xs:integer">.*<xs:element name="Extra" type="xs:string">}m,
      )
      expect(derived).to include(
        '<xs:element name="Both" type="p:Both" nillable="true" block="#all" substitutionGroup="exp:Entity">',
      )
    end

    it "derives a new entity type without replacing the base entity (10.3.3.2)" do
      config = parse_config(<<~XML)
        <configuration xmlns="urn:iso10303-28:ex" id="c1">
          <entity select="role" new="true" name="NewRole" map="Role">
            <attribute new="true" name="label"/>
          </entity>
        </configuration>
      XML
      derived = derive(schema, config)
      expect(derived).to include('<xs:complexType name="Role">')
      expect(derived).to match(
        %r{<xs:complexType name="NewRole">\s*<xs:complexContent>\s*<xs:extension base="p:Role">\s*<xs:all>\s*<xs:element name="label" type="xs:string">},
      )
      expect(derived).to include(
        '<xs:element name="NewRole" type="p:NewRole" nillable="true" substitutionGroup="exp:Entity">',
      )
    end
  end

  describe "implementation and ref (10.2.19/10.2.21)" do
    let(:schema) do
      parse_express(<<~EXPRESS)
        SCHEMA impl_xsd;
          TYPE code = STRING;
          END_TYPE;
          ENTITY role;
            name : STRING;
            c : code;
          END_ENTITY;
        END_SCHEMA;
      EXPRESS
    end

    it "inserts an entity implementation fragment verbatim (10.2.21)" do
      config = parse_config(<<~XML)
        <configuration xmlns="urn:iso10303-28:ex" id="c1">
          <entity select="role" implementation="&lt;xs:complexType name=&quot;Role&quot;&gt;&lt;xs:simpleContent&gt;&lt;xs:extension base=&quot;xs:string&quot;/&gt;&lt;/xs:simpleContent&gt;&lt;/xs:complexType&gt;"/>
        </configuration>
      XML
      derived = derive(schema, config)
      expect(derived).to match(
        %r{<xs:complexType name="Role">\s*<xs:simpleContent>\s*<xs:extension base="xs:string">},
      )
      expect(derived).not_to include('name="Name"')
      expect(derived).to include(
        '<xs:element name="Role" type="p:Role" substitutionGroup="exp:Entity" nillable="true">',
      )
    end

    it "inserts an attribute implementation fragment as the accessor data type (10.2.21)" do
      config = parse_config(<<~XML)
        <configuration xmlns="urn:iso10303-28:ex" id="c1">
          <entity select="role">
            <attribute select="c" implementation="&lt;xs:simpleType&gt;&lt;xs:restriction base=&quot;xs:integer&quot;/&gt;&lt;/xs:simpleType&gt;"/>
          </entity>
        </configuration>
      XML
      derived = derive(schema, config)
      expect(derived).to match(
        %r{<xs:element name="C">\s*<xs:simpleType>\s*<xs:restriction base="xs:integer">},
      )
    end

    it "replaces the accessor mapping with a reference" do
      config = parse_config(<<~XML)
        <configuration xmlns="urn:iso10303-28:ex" id="c1">
          <schema>
            <namespace alias="urn:ext" prefix="ext"/>
          </schema>
          <entity select="role">
            <attribute select="name" ref="ext:foo"/>
            <attribute select="c" exp-attribute="attribute-content"
                       ref="ext:bar"/>
          </entity>
        </configuration>
      XML
      derived = derive(schema, config)
      expect(derived).to include('xmlns:ext="urn:ext"')
      expect(derived).to include('<xs:element ref="ext:foo" minOccurs="1">')
      expect(derived).to include('<xs:attribute ref="ext:bar" use="required">')
    end
  end

  describe "inverse directives (10.3.5/8.6.2)" do
    let(:schema) do
      parse_express(<<~EXPRESS)
        SCHEMA inverse_xsd;
          ENTITY owner;
            name : STRING;
            items : LIST [0:?] OF item;
          END_ENTITY;
          ENTITY item;
            label : STRING;
            INVERSE owners : SET [0:?] OF owner FOR items;
          END_ENTITY;
        END_SCHEMA;
      EXPRESS
    end

    it "keeps declared INVERSE attributes only when selected with keep=true (10.2.11)" do
      omitted = parse_config(<<~XML)
        <configuration xmlns="urn:iso10303-28:ex" id="c1">
          <entity select="item"><inverse select="owners"/></entity>
        </configuration>
      XML
      expect(derive(schema, omitted)).not_to include('name="Owners"')

      kept = parse_config(<<~XML)
        <configuration xmlns="urn:iso10303-28:ex" id="c1">
          <entity select="item">
            <inverse select="owners" keep="true"/>
          </entity>
        </configuration>
      XML
      expect(derive(schema, kept)).to include('<xs:element name="Owners"')
    end

    it "replaces a selected inverse attribute with a ref (10.2.19)" do
      config = parse_config(<<~XML)
        <configuration xmlns="urn:iso10303-28:ex" id="c1">
          <entity select="item">
            <inverse select="owners" keep="true" ref="ext:owners"/>
          </entity>
        </configuration>
      XML
      derived = derive(schema, config)
      expect(derived).to include('<xs:element ref="ext:owners" minOccurs="0">')
    end

    it "creates the inverted attribute on the associated entity with its bounds" do
      config = parse_config(<<~XML)
        <configuration xmlns="urn:iso10303-28:ex" id="c1">
          <entity select="item">
            <inverse name="has" invert="owner.items" keep="true"
                     exp-attribute="attribute-tag" content="ref"
                     minOccurs="1" maxOccurs="2"/>
          </entity>
        </configuration>
      XML
      derived = derive(schema, config)
      expect(derived).to include(
        '<xs:element name="Has" minOccurs="1" maxOccurs="2">',
      )
    end

    it "omits the inverted explicit attribute when keep is not true" do
      config = parse_config(<<~XML)
        <configuration xmlns="urn:iso10303-28:ex" id="c1">
          <entity select="item">
            <inverse name="has" invert="owner.items" keep="false"/>
          </entity>
        </configuration>
      XML
      derived = derive(schema, config)
      expect(derived).not_to include('name="Items"')
    end
  end

  describe "inheritance mapping (10.2.15/8.5.4)" do
    let(:schema) do
      parse_express(<<~EXPRESS)
        SCHEMA inheritance_xsd;
          ENTITY animal;
            name : STRING;
          END_ENTITY;
          ENTITY dog SUBTYPE OF (animal);
            breed : STRING;
          END_ENTITY;
        END_SCHEMA;
      EXPRESS
    end

    it "extends the supertype complexType with the subtype's own accessors" do
      config = parse_config(<<~XML)
        <configuration xmlns="urn:iso10303-28:ex" id="c1">
          <option inheritance="true"/>
        </configuration>
      XML
      derived = derive(schema, config)
      expect(derived).to match(
        %r{<xs:complexType name="Dog">\s*<xs:complexContent>\s*<xs:extension base="p:Animal">\s*<xs:sequence>\s*<xs:element name="Breed" type="xs:string">},
      )
      expect(derived).to include(
        '<xs:element name="Dog" type="p:Dog" substitutionGroup="p:Animal" nillable="true" block="extension restriction">',
      )
    end

    it "falls back to the inheritance-free mapping for multiple supertypes (8.5.4)" do
      multi_schema = parse_express(<<~EXPRESS)
        SCHEMA multi_xsd;
          ENTITY base_a;
            a : STRING;
          END_ENTITY;
          ENTITY base_b;
            b : STRING;
          END_ENTITY;
          ENTITY both SUBTYPE OF (base_a, base_b);
            c : STRING;
          END_ENTITY;
        END_SCHEMA;
      EXPRESS
      config = parse_config(<<~XML)
        <configuration xmlns="urn:iso10303-28:ex" id="c1">
          <option inheritance="true"/>
        </configuration>
      XML
      derived = derive(multi_schema, config)
      expect(derived).to match(
        %r{<xs:complexType name="Both">\s*<xs:complexContent>\s*<xs:extension base="exp:Entity">\s*<xs:all>.*<xs:element name="C" type="xs:string">}m,
      )
    end
  end

  describe "inheritance mapping with attribute redeclarations (8.5.4/8.6.2.4)" do
    let(:schema) do
      parse_express(<<~EXPRESS)
        SCHEMA redecl_xsd;
          TYPE code = STRING;
          END_TYPE;
          ENTITY base_e;
            a : STRING;
            b : INTEGER;
          END_ENTITY;
          ENTITY redecl_sub SUBTYPE OF (base_e);
            SELF\\base_e.a : code;
          END_ENTITY;
          ENTITY add_sub SUBTYPE OF (base_e);
            SELF\\base_e.a : code;
            c : REAL;
          END_ENTITY;
          ENTITY rename_sub SUBTYPE OF (base_e);
            SELF\\base_e.b RENAMED b2 : INTEGER;
          END_ENTITY;
        END_SCHEMA;
      EXPRESS
    end

    def class_one_config
      parse_config(<<~XML)
        <configuration xmlns="urn:iso10303-28:ex" id="c1">
          <option inheritance="true"/>
        </configuration>
      XML
    end

    def class_two_config
      parse_config(<<~XML)
        <configuration xmlns="urn:iso10303-28:ex" id="c1">
          <option inheritance="true" generate-keys="true"/>
        </configuration>
      XML
    end

    it "ignores redeclared attributes in class 1 and extends the supertype (8.5.4 exception)" do
      derived = derive(schema, class_one_config)
      expect(derived).to match(
        %r{<xs:complexType name="Redecl_sub">\s*<xs:complexContent>\s*<xs:extension base="p:Base_e">\s*<xs:sequence></xs:sequence>},
      )
      expect(derived).to match(
        %r{<xs:complexType name="Add_sub">\s*<xs:complexContent>\s*<xs:extension base="p:Base_e">\s*<xs:sequence>\s*<xs:element name="C" type="xs:double">},
      )
      expect(derived).to match(
        %r{<xs:complexType name="Rename_sub">\s*<xs:complexContent>\s*<xs:extension base="p:Base_e">\s*<xs:sequence></xs:sequence>},
      )
      expect(derived).not_to include('name="B2"')
      expect(derived).to include(
        '<xs:element name="Redecl_sub" type="p:Redecl_sub" substitutionGroup="p:Base_e" nillable="true" block="extension restriction">',
      )
    end

    it "derives the 8.5.4.3 restriction type for redeclarations only in class 2" do
      derived = derive(schema, class_two_config)
      expect(derived).to match(
        %r{<xs:complexType name="Redecl_sub">\s*<xs:complexContent>\s*<xs:restriction base="p:Base_e">\s*<xs:sequence>\s*<xs:element name="A" type="p:Code"></xs:element>\s*<xs:element name="B" type="xs:integer"></xs:element>\s*</xs:sequence>\s*</xs:restriction>},
      )
      expect(derived).not_to include('name="Redecl_sub-temp"')
      expect(derived).to include(
        '<xs:element name="Redecl_sub" type="p:Redecl_sub" substitutionGroup="p:Base_e" nillable="true" block="extension restriction">',
      )
    end

    it "derives the 8.5.4.4 intermediate -temp restriction and extension for redeclarations plus additional attributes" do
      derived = derive(schema, class_two_config)
      expect(derived).to match(
        %r{<xs:complexType name="Add_sub-temp" abstract="true">\s*<xs:complexContent>\s*<xs:restriction base="p:Base_e">\s*<xs:sequence>\s*<xs:element name="A" type="p:Code"></xs:element>\s*<xs:element name="B" type="xs:integer"></xs:element>\s*</xs:sequence>\s*</xs:restriction>},
      )
      expect(derived).to match(
        %r{<xs:complexType name="Add_sub">\s*<xs:complexContent>\s*<xs:extension base="p:Add_sub-temp">\s*<xs:sequence>\s*<xs:element name="C" type="xs:double"></xs:element>\s*</xs:sequence>},
      )
      expect(derived).to include(
        '<xs:element name="Add_sub" type="p:Add_sub" substitutionGroup="p:Base_e" nillable="true" block="extension restriction">',
      )
    end

    it "omits the renamed supertype attribute from the restriction and adds the renamed accessor by extension (8.5.4.4)" do
      derived = derive(schema, class_two_config)
      expect(derived).to match(
        %r{<xs:complexType name="Rename_sub-temp" abstract="true">\s*<xs:complexContent>\s*<xs:restriction base="p:Base_e">\s*<xs:sequence>\s*<xs:element name="A" type="xs:string"></xs:element>\s*</xs:sequence>},
      )
      expect(derived).to match(
        %r{<xs:complexType name="Rename_sub">\s*<xs:complexContent>\s*<xs:extension base="p:Rename_sub-temp">\s*<xs:sequence>\s*<xs:element name="B2" type="xs:integer"></xs:element>\s*</xs:sequence>},
      )
      expect(derived).to include(
        '<xs:element name="Rename_sub" type="p:Rename_sub" substitutionGroup="p:Base_e" nillable="true" block="extension restriction">',
      )
    end

    it "nests the restriction sequence particles with the extension levels (8.5.4.3 NOTE)" do
      chain_schema = parse_express(<<~EXPRESS)
        SCHEMA redecl_chain_xsd;
          TYPE code = STRING;
          END_TYPE;
          ENTITY base_e;
            a : STRING;
          END_ENTITY;
          ENTITY mid_e SUBTYPE OF (base_e);
            m : INTEGER;
          END_ENTITY;
          ENTITY leaf_e SUBTYPE OF (mid_e);
            SELF\\base_e.a : code;
          END_ENTITY;
        END_SCHEMA;
      EXPRESS
      derived = derive(chain_schema, class_two_config)
      expect(derived).to match(
        %r{<xs:complexType name="Leaf_e">\s*<xs:complexContent>\s*<xs:restriction base="p:Mid_e">\s*<xs:sequence>\s*<xs:sequence>\s*<xs:element name="A" type="p:Code"></xs:element>\s*</xs:sequence>\s*<xs:sequence>\s*<xs:element name="M" type="xs:integer"></xs:element>\s*</xs:sequence>\s*</xs:sequence>},
      )
    end
  end

  describe "generate-keys (10.2.23/8.4.6/8.5.9)" do
    let(:schema) do
      parse_express(<<~EXPRESS)
        SCHEMA keys_xsd;
          TYPE code = STRING;
          END_TYPE;
          ENTITY role;
            name : STRING;
          END_ENTITY;
          ENTITY person;
            who : role;
            c : code;
          END_ENTITY;
        END_SCHEMA;
      EXPRESS
    end

    it "emits entity keys, allKey and accessor keyrefs when enabled" do
      config = parse_config(<<~XML)
        <configuration xmlns="urn:iso10303-28:ex" id="c1">
          <option generate-keys="true"/>
          <entity select="person">
            <attribute select="who" exp-attribute="attribute-content"/>
            <attribute select="c" content="ref"/>
          </entity>
        </configuration>
      XML
      derived = derive(schema, config)
      expect(derived).to include('<xs:key name="Keys_xsd___Person-key">')
      expect(derived).to include(
        '<xs:key name="Keys_xsd___Role-allKey">',
      )
      expect(derived).to include(
        '<xs:keyref name="Keys_xsd___Person___Who-keyref" refer="p:Keys_xsd___Role-allKey">',
      )
      expect(derived).to include(
        '<xs:selector xpath=".//p:Person"></xs:selector>',
      )
      expect(derived).to include('<xs:field xpath="@Who"></xs:field>')
      expect(derived).to include(
        '<xs:key name="Keys_xsd___Code-wrapper-key">',
      )
      expect(derived).to include(
        '<xs:keyref name="Keys_xsd___Person___C-keyref" refer="p:Keys_xsd___Code-wrapper-key">',
      )
      expect(derived).to include(
        '<xs:selector xpath=".//p:Person/C"></xs:selector>',
      )
      expect(derived).to include('<xs:field xpath="@ref"></xs:field>')
    end

    it "emits no identity constraints by default (8.4.6)" do
      config = parse_config(<<~XML)
        <configuration xmlns="urn:iso10303-28:ex" id="c1">
          <entity select="person"><attribute select="who" name="owner"/></entity>
        </configuration>
      XML
      derived = derive(schema, config)
      expect(derived).not_to include("xs:key ")
      expect(derived).not_to include("xs:keyref ")
    end
  end

  describe "schema/document directives (10.3.7-10.3.10)" do
    let(:schema) do
      parse_express(<<~EXPRESS)
        SCHEMA objects_xsd;
          ENTITY role;
            name : STRING;
          END_ENTITY;
        END_SCHEMA;
      EXPRESS
    end

    it "applies defaultObjectType/defaultRootObjectType and entity extends the root object type" do
      config = parse_config(<<~XML)
        <configuration xmlns="urn:iso10303-28:ex" id="c1">
          <schema targetNamespace="urn:objects"
                  defaultObjectType="Obj" defaultRootObjectType="Rt"/>
        </configuration>
      XML
      derived = derive(schema, config)
      expect(derived).to include('<xs:complexType name="Obj">')
      expect(derived).to include(
        '<xs:element name="Obj" type="p:Obj" abstract="true" substitutionGroup="exp:Entity">',
      )
      expect(derived).to include(
        '<xs:extension base="p:Obj"></xs:extension>',
      )
      expect(derived).to include(
        '<xs:element name="Rt" type="p:Rt" abstract="true" substitutionGroup="p:Obj">',
      )
      expect(derived).to include(
        '<xs:element name="Role" type="p:Role" substitutionGroup="p:Rt" nillable="true">',
      )
    end

    it "renames the generic and root entity types with uosEntity/rootEntity and adds attributes" do
      config = parse_config(<<~XML)
        <configuration xmlns="urn:iso10303-28:ex" id="c1">
          <uosEntity name="Gen">
            <addAttribute name="gid" type="xs:string"/>
          </uosEntity>
          <rootEntity name="RootE">
            <addAttribute name="rid" type="xs:string"/>
          </rootEntity>
        </configuration>
      XML
      derived = derive(schema, config)
      expect(derived).to match(
        %r{<xs:complexType name="Gen">\s*<xs:complexContent>\s*<xs:extension base="exp:Entity">\s*<xs:attribute name="gid" type="xs:string">},
      )
      expect(derived).to include(
        '<xs:element name="Gen" type="p:Gen" abstract="true" substitutionGroup="exp:Entity">',
      )
      expect(derived).to match(
        %r{<xs:complexType name="RootE">\s*<xs:complexContent>\s*<xs:extension base="p:Gen">\s*<xs:attribute name="rid" type="xs:string">},
      )
      expect(derived).to include(
        '<xs:element name="Role" type="p:Role" substitutionGroup="p:RootE" nillable="true">',
      )
      expect(derived).to match(
        %r{<xs:extension base="exp:uos">\s*<xs:choice minOccurs="0" maxOccurs="unbounded">\s*<xs:element ref="p:Gen">},
      )
    end

    it "renames the carrier and supplies attributes with containerObject (10.3.7.3)" do
      config = parse_config(<<~XML)
        <configuration xmlns="urn:iso10303-28:ex" id="c1">
          <schema>
            <containerObject name="container" implementation="&lt;xs:complexType name=&quot;container&quot;&gt;&lt;xs:complexContent&gt;&lt;xs:extension base=&quot;exp:uos&quot;&gt;&lt;xs:attribute name=&quot;kind&quot; type=&quot;xs:string&quot;/&gt;&lt;/xs:extension&gt;&lt;/xs:complexContent&gt;&lt;/xs:complexType&gt;"/>
          </schema>
        </configuration>
      XML
      derived = derive(schema, config)
      expect(derived).to match(
        %r{<xs:extension base="exp:uos">\s*<xs:attribute name="kind" type="xs:string">},
      )
      expect(derived).to include(
        '<xs:element name="container" type="p:container" abstract="true" substitutionGroup="exp:uos">',
      )
      expect(derived).to include(
        '<xs:element name="uos" type="p:uos" substitutionGroup="p:container">',
      )
      expect(derived).to include('<xs:extension base="p:container">')
    end

    it "inserts additionalObject declarations (10.3.7.4)" do
      config = parse_config(<<~XML)
        <configuration xmlns="urn:iso10303-28:ex" id="c1">
          <schema>
            <additionalObject name="extra"/>
            <additionalObject name="Custom" implementation="&lt;xs:complexType name=&quot;Custom&quot; abstract=&quot;true&quot;/&gt;"/>
          </schema>
        </configuration>
      XML
      derived = derive(schema, config)
      expect(derived).to include('<xs:complexType name="extra" abstract="true">')
      expect(derived).to include(
        '<xs:element name="extra" type="p:extra" abstract="true">',
      )
      expect(derived).to include('<xs:complexType name="Custom" abstract="true">')
    end

    it "uses the additionalObject implementation for a matching defaultObjectType" do
      config = parse_config(<<~XML)
        <configuration xmlns="urn:iso10303-28:ex" id="c1">
          <schema defaultObjectType="Obj">
            <additionalObject name="Obj" implementation="&lt;xs:complexType name=&quot;Obj&quot; abstract=&quot;true&quot;&gt;&lt;xs:attribute name=&quot;tag&quot; type=&quot;xs:string&quot;/&gt;&lt;/xs:complexType&gt;"/>
          </schema>
        </configuration>
      XML
      derived = derive(schema, config)
      expect(derived.scan('<xs:complexType name="Obj"').length).to eq(1)
      expect(derived).to include('<xs:attribute name="tag" type="xs:string">')
      expect(derived).to include('<xs:extension base="p:Obj">')
    end

    it "emits schema include and namespace alias declarations (10.3.7.1/10.3.7.2/8.7.3)" do
      config = parse_config(<<~XML)
        <configuration xmlns="urn:iso10303-28:ex" id="c1">
          <schema targetNamespace="urn:aliased">
            <namespace alias="urn:ext" prefix="ext"/>
            <namespace alias="http://www.w3.org/2001/XMLSchema" prefix="s"/>
            <namespace alias="urn:iso:std:iso:10303:-28:ed-2:tech:XMLschema:common" prefix="c"/>
            <include urn="urn:inc" schema-location="inc.xsd"/>
          </schema>
        </configuration>
      XML
      derived = derive(schema, config)
      expect(derived).to include('<s:include namespace="urn:inc" schemaLocation="inc.xsd">')
      expect(derived).to include('xmlns:s="http://www.w3.org/2001/XMLSchema"')
      expect(derived).to include('xmlns:c="urn:iso:std:iso:10303:-28:ed-2:tech:XMLschema:common"')
      expect(derived).to include('xmlns:ext="urn:ext"')
      expect(derived).to start_with("<s:schema")
      expect(derived).to include('<s:complexType name="Role">')
      expect(derived).to include('<s:extension base="c:Entity">')
      expect(derived).to include('type="s:string"')
    end

    it "emits the xs-year extension simpleType and accessor type (10.2.13.2)" do
      year_schema = parse_express(<<~EXPRESS)
        SCHEMA year_xsd;
          ENTITY thing;
            year : INTEGER;
          END_ENTITY;
        END_SCHEMA;
      EXPRESS
      config = parse_config(<<~XML)
        <configuration xmlns="urn:iso10303-28:ex" id="c1">
          <entity select="thing">
            <attribute select="year" map="xs:year"/>
          </entity>
        </configuration>
      XML
      derived = derive(year_schema, config)
      expect(derived).to include('<xs:simpleType name="xs-year">')
      expect(derived).to include(
        '<xs:pattern value="-?(0[0-9]{3}|[1-9][0-9]{3,})">',
      )
      expect(derived).to include('<xs:element name="Year" type="p:xs-year">')
    end
  end

  describe "configuration validation for the residual directives" do
    it "requires at least two entity names for synthetic (10.3.3.1)" do
      expect do
        parse_config(<<~XML)
          <configuration xmlns="urn:iso10303-28:ex" id="c1">
            <entity synthetic="role"/>
          </configuration>
        XML
      end.to raise_error(Expressir::UsageError, /at least two/)
    end

    it "requires a single select entity for new=true (10.3.3.2)" do
      expect do
        parse_config(<<~XML)
          <configuration xmlns="urn:iso10303-28:ex" id="c1">
            <entity select="role role2" new="true" name="NewRole"/>
          </configuration>
        XML
      end.to raise_error(Expressir::UsageError, /single select/)
    end

    it "rejects an unknown attribute on an entity directive (10.3.3)" do
      expect do
        parse_config(<<~XML)
          <configuration xmlns="urn:iso10303-28:ex" id="c1">
            <entity select="role" bogus="true"/>
          </configuration>
        XML
      end.to raise_error(Expressir::UsageError, /unknown attribute/)
    end
  end
end
