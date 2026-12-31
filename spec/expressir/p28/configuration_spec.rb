# frozen_string_literal: true

require "spec_helper"
require "expressir"
require "moxml"

# TODO.p28/05: the clause 10 configuration language and the clause 8
# configured binding over the clause 7 default binding. The end-to-end
# invariant: a configuration with no directive deviating from the
# defaults derives the default binding byte-for-byte (clause 8 preamble);
# naming-convention, renames and the target namespace apply per clause 8;
# the clause 10 directives parse, validate and resolve with the
# clause 10.2 precedence.
RSpec.describe Expressir::P28::Configuration do
  def parse_express(text)
    Expressir::Express::Parser.from_exp(text).schemas.first
  end

  # The TODO.p28/03 corpus schema (values_demo) — defined types,
  # enumerations, aggregates, entity references.
  let(:values_demo) do
    parse_express(<<~EXPRESS)
      SCHEMA values_demo;
        TYPE colour = ENUMERATION OF (red, green);
      END_TYPE;
        ENTITY box;
          label : STRING;
          count : INTEGER;
          hue : colour;
          bits : BINARY;
          tags : LIST [1:?] OF STRING;
        END_ENTITY;
        ENTITY widget;
          size : box;
        END_ENTITY;
      END_SCHEMA;
    EXPRESS
  end

  # A second corpus schema: supertype closure over renamed attributes.
  let(:shaped) do
    parse_express(<<~EXPRESS)
      SCHEMA shaped;
        ENTITY base_thing;
          base_label : STRING;
        END_ENTITY;
        ENTITY wide_thing SUBTYPE OF (base_thing);
          extra : INTEGER;
        END_ENTITY;
      END_SCHEMA;
    EXPRESS
  end

  def derive(schema, **options)
    Expressir::P28::Xsd.format(schema, **options)
  end

  it "derives byte-identically to the default binding when no directives are set" do
    [values_demo, shaped].each do |schema|
      expect(derive(schema, configuration: described_class.empty))
        .to eq(derive(schema))
    end
  end

  it "treats a configuration with only default-valued directives as the default binding" do
    config = described_class.parse(<<~XML)
      <configuration xmlns="urn:iso10303-28:ex" id="c1">
        <option naming-convention="initial-upper" inheritance="false"
                entity-attribute="double-tag" concrete-attribute="attribute-tag"
                tagless="unspecified" generate-keys="false"/>
        <schema elementFormDefault="unqualified"
                attributeFormDefault="unqualified"
                embed-schema-items="false"/>
        <entity select="box"/>
      </configuration>
    XML
    expect(config).to be_empty
    expect(config).not_to be_configured
    expect(derive(values_demo, configuration: config))
      .to eq(derive(values_demo))
  end

  describe "naming conventions (10.2.14/8.1.2)" do
    it "applies initial-upper by default" do
      config = described_class.parse(
        <<~XML,
          <configuration xmlns="urn:iso10303-28:ex" id="c1"/>
        XML
      )
      expect(config.xml_name("base_thing")).to eq("Base_thing")
      expect(config.xml_name("colour")).to eq("Colour")
    end

    it "applies camel-case with the initial letter upper-cased" do
      config = described_class.parse(
        <<~XML,
          <configuration xmlns="urn:iso10303-28:ex" id="c1">
            <option naming-convention="camel-case"/>
          </configuration>
        XML
      )
      expect(config.xml_name("base_thing")).to eq("BaseThing")
      expect(config.xml_name("car_model")).to eq("CarModel")
    end

    it "applies preserve-case without case mapping" do
      config = described_class.parse(
        <<~XML,
          <configuration xmlns="urn:iso10303-28:ex" id="c1">
            <option naming-convention="preserve-case"/>
          </configuration>
        XML
      )
      expect(config.xml_name("base_Thing")).to eq("base_Thing")
    end

    it "maps identifiers beginning with xml to x-m-l (8.1.2)" do
      config = described_class.parse(
        <<~XML,
          <configuration xmlns="urn:iso10303-28:ex" id="c1"/>
        XML
      )
      expect(config.xml_name("xml_note")).to eq("x-m-l_note")
      expect(config.xml_name("XMLThing")).to eq("x-m-lthing")
    end

    it "applies the camel-case convention in the derived schema" do
      config = described_class.parse(
        <<~XML,
          <configuration xmlns="urn:iso10303-28:ex" id="c1">
            <option naming-convention="camel-case"/>
          </configuration>
        XML
      )
      derived = derive(shaped, configuration: config)
      expect(derived).to include(%(name="BaseThing"))
      expect(derived).to include(%(name="BaseLabel"))
      expect(derived).not_to include(%(name="Base_thing"))
    end

    it "applies preserve-case without case mapping in the derived schema" do
      config = described_class.parse(
        <<~XML,
          <configuration xmlns="urn:iso10303-28:ex" id="c1">
            <option naming-convention="preserve-case"/>
          </configuration>
        XML
      )
      derived = derive(shaped, configuration: config)
      expect(derived).to include(%(name="base_thing"))
    end
  end

  describe "select patterns (10.2.26)" do
    let(:config) do
      described_class.parse(
        <<~XML,
          <configuration xmlns="urn:iso10303-28:ex" id="c1">
            <entity select="?+er" name="Party"/>
          </configuration>
        XML
      )
    end

    it "matches identifier lists, wildcards, digits and underscores" do
      expect(config.select_matches?("Customer Supplier", "Supplier")).to be(true)
      expect(config.select_matches?("?+er", "Customer")).to be(true)
      expect(config.select_matches?("?+er", "Supplier")).to be(true)
      expect(config.select_matches?("?+er", "Organization")).to be(false)
      expect(config.select_matches?("c#r", "c4r")).to be(true)
      expect(config.select_matches?("a@b", "a_b")).to be(true)
      expect(config.select_matches?("?x", "ax")).to be(true)
      expect(config.select_matches?("!x", "y")).to be(true)
      expect(config.select_matches?("!x", "x")).to be(false)
    end

    it "is case-insensitive unless preserve-case is configured" do
      expect(config.select_matches?("Party", "party")).to be(true)
      preserve = described_class.parse(
        <<~XML,
          <configuration xmlns="urn:iso10303-28:ex" id="c1">
            <option naming-convention="preserve-case"/>
            <entity select="Party"/>
          </configuration>
        XML
      )
      expect(preserve.select_matches?("Party", "party")).to be(false)
      expect(preserve.select_matches?("Party", "Party")).to be(true)
    end

    it "applies entity directives through the pattern list" do
      expect(config.name_for("customer", kind: :entity)).to eq("Party")
      expect(config.name_for("supplier", kind: :entity)).to eq("Party")
      expect(config.name_for("organization", kind: :entity))
        .to eq("Organization")
    end
  end

  it "overrides the target namespace from the configuration element" do
    config = described_class.parse(
      <<~XML,
        <configuration xmlns="urn:iso10303-28:ex" id="c1"
                       targetNamespace="urn:example:configured"/>
      XML
    )
    derived = derive(values_demo, configuration: config)
    doc = Moxml::Context.new.parse(derived)
    expect(doc.root.attribute("targetNamespace").value)
      .to eq("urn:example:configured")
  end

  it "reads the target namespace from the schema directive (10.3.7)" do
    config = described_class.parse(
      <<~XML,
        <configuration xmlns="urn:iso10303-28:ex" id="c1">
          <schema targetNamespace="urn:example:schema-directive"/>
        </configuration>
      XML
    )
    derived = derive(values_demo, configuration: config)
    doc = Moxml::Context.new.parse(derived)
    expect(doc.root.attribute("targetNamespace").value)
      .to eq("urn:example:schema-directive")
  end

  it "applies explicit entity, type and attribute renames through type references" do
    config = described_class.parse(
      <<~XML,
        <configuration xmlns="urn:iso10303-28:ex" id="c1">
          <type select="colour" name="Hue"/>
          <entity select="box" name="Crate">
            <attribute select="label" name="mark"/>
          </entity>
        </configuration>
      XML
    )
    derived = derive(values_demo, configuration: config)
    expect(derived).to include(%(name="Crate"))
    expect(derived).to include(%(name="Hue"))
    expect(derived).to include(%(name="mark"))
    expect(derived).not_to include(%(name="Box"))
    # the widget's entity reference follows the rename
    expect(derived).to include(%(ref="vd:Crate"))
    # the accessor's enumeration type reference follows the rename
    expect(derived).to include(%(type="vd:Hue"))
  end

  it "matches a qualified attribute select through the declaring entity" do
    schema = parse_express(<<~EXPRESS)
      SCHEMA qualified_demo;
        ENTITY base_thing;
          base_label : STRING;
        END_ENTITY;
        ENTITY wide_thing SUBTYPE OF (base_thing);
          extra : INTEGER;
        END_ENTITY;
      END_SCHEMA;
    EXPRESS
    config = described_class.parse(
      <<~XML,
        <configuration xmlns="urn:iso10303-28:ex" id="c1">
          <entity select="wide_thing">
            <attribute select="base_thing.base_label" name="renamed_base"/>
          </entity>
        </configuration>
      XML
    )
    expect(derive(schema, configuration: config))
      .to include(%(name="renamed_base"))
  end

  describe "directive resolution and precedence (10.2/10.5)" do
    let(:schema) do
      parse_express(<<~EXPRESS)
        SCHEMA precedence_demo;
          TYPE labels = LIST [1:?] OF STRING;
          END_TYPE;
          ENTITY person;
            name : STRING;
          END_ENTITY;
          ENTITY box;
            label : STRING;
            count : INTEGER;
            mover : person;
            tags : labels;
          END_ENTITY;
        END_SCHEMA;
      EXPRESS
    end

    let(:config) do
      described_class.parse(<<~XML)
        <configuration xmlns="urn:iso10303-28:ex" id="c1">
          <option concrete-attribute="attribute-content" tagless="false"
                  naming-convention="camel-case"/>
          <type select="labels" tagless="true"/>
          <entity select="box" exp-attribute="attribute-tag" content="ref"
                  tagless="true">
            <attribute select="label" exp-attribute="double-tag"/>
            <attribute select="tags" tagless="false" map="xs:Name"/>
            <attribute select="count" use="required" keep="false"/>
          </entity>
        </configuration>
      XML
    end

    it "gives attribute directives precedence over the entity scope" do
      expect(config.exp_attribute_for(
               type_kind: :other, entity_ids: ["box"], attribute_id: "label",
             )).to eq("double-tag")
      expect(config.exp_attribute_for(
               type_kind: :other, entity_ids: ["box"], attribute_id: "count",
             )).to eq("attribute-tag")
      expect(config.tagless_for(
               type_ids: ["labels"], entity_ids: ["box"],
               attribute_id: "tags", default: false
             )).to be(false)
      expect(config.content_for(entity_ids: ["box"], attribute_id: "mover"))
        .to eq("ref")
      expect(config.explicit_attribute_map(
               entity_ids: ["box"], attribute_id: "tags",
             )).to eq("xs:Name")
      expect(config.use_for(entity_ids: ["box"], attribute_id: "count"))
        .to eq("required")
      expect(config.attribute_kept?(
               entity_ids: ["box"], attribute_id: "count",
             )).to be(false)
    end

    it "does not apply entity attribute-tag to entity-typed attributes (10.5.1.3)" do
      expect(config.exp_attribute_for(
               type_kind: :entity, entity_ids: ["box"], attribute_id: "mover",
             )).to eq("double-tag")
    end

    it "falls through to the type and option scopes when no entity directive applies" do
      expect(config.exp_attribute_for(
               type_kind: :other, entity_ids: ["person"], attribute_id: "name",
             )).to eq("attribute-content")
      expect(config.tagless_for(
               type_ids: ["labels"], entity_ids: ["person"],
               attribute_id: "tags", default: false
             )).to be(true)
    end
  end

  describe "configuration language validation (clause 10)" do
    it "rejects an unknown naming convention" do
      expect do
        described_class.parse(
          <<~XML,
            <configuration xmlns="urn:iso10303-28:ex" id="c1">
              <option naming-convention="shouting"/>
            </configuration>
          XML
        )
      end.to raise_error(Expressir::UsageError, /naming-convention/)
    end

    it "rejects unknown directive values and unknown attributes" do
      expect do
        described_class.parse(
          <<~XML,
            <configuration xmlns="urn:iso10303-28:ex" id="c1">
              <entity select="box" exp-attribute="shouting"/>
            </configuration>
          XML
        )
      end.to raise_error(Expressir::UsageError, /exp-attribute/)

      expect do
        described_class.parse(
          <<~XML,
            <configuration xmlns="urn:iso10303-28:ex" id="c1">
              <option sparse="true"/>
            </configuration>
          XML
        )
      end.to raise_error(Expressir::UsageError, /sparse/)
    end

    it "rejects a configuration element without an id" do
      expect do
        described_class.parse(
          '<configuration xmlns="urn:iso10303-28:ex"/>',
        )
      end.to raise_error(Expressir::UsageError, /id/)
    end

    it "requires select or synthetic on entity, and exactly one" do
      expect do
        described_class.parse(
          <<~XML,
            <configuration xmlns="urn:iso10303-28:ex" id="c1">
              <entity/>
            </configuration>
          XML
        )
      end.to raise_error(Expressir::UsageError, /select and synthetic/)
      expect do
        described_class.parse(
          <<~XML,
            <configuration xmlns="urn:iso10303-28:ex" id="c1">
              <entity select="box" synthetic="widget"/>
            </configuration>
          XML
        )
      end.to raise_error(Expressir::UsageError, /select and synthetic/)
    end

    it "requires select on attribute unless new=true" do
      expect do
        described_class.parse(
          <<~XML,
            <configuration xmlns="urn:iso10303-28:ex" id="c1">
              <entity select="box">
                <attribute name="x"/>
              </entity>
            </configuration>
          XML
        )
      end.to raise_error(Expressir::UsageError, /select/)
    end

    it "requires either select or invert on inverse, and one only" do
      expect do
        described_class.parse(
          <<~XML,
            <configuration xmlns="urn:iso10303-28:ex" id="c1">
              <entity select="box">
                <inverse/>
              </entity>
            </configuration>
          XML
        )
      end.to raise_error(Expressir::UsageError, /select and invert/)
    end

    it "rejects duplicate option attributes across option elements" do
      expect do
        described_class.parse(
          <<~XML,
            <configuration xmlns="urn:iso10303-28:ex" id="c1">
              <option naming-convention="camel-case"/>
              <option naming-convention="preserve-case"/>
            </configuration>
          XML
        )
      end.to raise_error(Expressir::UsageError, /naming-convention/)
    end

    it "merges disjoint option elements" do
      config = described_class.parse(
        <<~XML,
          <configuration xmlns="urn:iso10303-28:ex" id="c1">
            <option naming-convention="camel-case"/>
            <option generate-keys="false"/>
          </configuration>
        XML
      )
      expect(config.naming_convention).to eq("camel-case")
      expect(config.generate_keys?).to be(false)
    end

    it "permits only one schema element per configuration" do
      expect do
        described_class.parse(
          <<~XML,
            <configuration xmlns="urn:iso10303-28:ex" id="c1">
              <schema/>
              <schema/>
            </configuration>
          XML
        )
      end.to raise_error(Expressir::UsageError, /schema/)
    end

    it "accepts a by-reference configuration element when empty" do
      config = described_class.parse(
        <<~XML,
          <configuration xmlns="urn:iso10303-28:ex" id="c1"
                         schema="exp01"
                         configuration-location="urn:example:cfg"/>
        XML
      )
      expect(config.configuration_location).to eq("urn:example:cfg")
      expect(config).to be_empty
      expect do
        described_class.parse(
          <<~XML,
            <configuration xmlns="urn:iso10303-28:ex" id="c1"
                           configuration-location="urn:example:cfg">
              <option naming-convention="camel-case"/>
            </configuration>
          XML
        )
      end.to raise_error(Expressir::UsageError, /empty/)
    end

    it "rejects a document that is not a configuration" do
      expect do
        described_class.parse("<other xmlns='urn:iso10303-28:ex'/>")
      end.to raise_error(Expressir::UsageError, /configuration/)
    end

    it "parses every clause 10 scoping element and directive" do
      config = described_class.parse(<<~XML)
        <configuration xmlns="urn:iso10303-28:ex" id="c1" schema="exp01">
          <uosElement name="unit"/>
          <uosEntity name="Entity1"/>
          <rootEntity name="Root"/>
          <schema targetNamespace="urn:x" elementFormDefault="unqualified"
                  attributeFormDefault="unqualified"
                  defaultRootObjectType="Root" defaultObjectType="Obj"
                  schema-version="1.0" embed-schema-items="true">
            <namespace alias="urn:n" prefix="n"/>
            <include urn="urn:inc" schema-location="inc.xsd"/>
            <containerObject name="container"/>
            <additionalObject name="extra"/>
          </schema>
          <type select="colour" name="Hue" map="xs:Name"
                exp-type="value" tagless="false" notation="text/plain"
                keep="true" flatten="false">
            <aggregate name="inner" content="ref" tagless="true"
                       use-id="true" flatten="false"/>
          </type>
          <entity select="box" name="Crate" inheritance="true"
                  tag-source="make" tag-values="a b" exp-type="root"
                  content="ref" exp-attribute="attribute-tag"
                  tagless="false" map="xs:Name" keep="true"
                  implementation="&lt;x/&gt;" facet="abstract=true">
            <attribute new="true" name="mark"
                       exp-attribute="double-tag" content="value"
                       aggregate-content="ref" map="xs:Name" use-id="true"
                       keep="true" tagless="false" notation="text/plain"
                       flatten="false" ref="xml:lang" use="required"
                       implementation="&lt;y/&gt;">
              <aggregate name="nested" content="value" tagless="false"
                         use-id="false" flatten="true"/>
            </attribute>
            <inverse select="owned" name="owns" exp-attribute="type-tag"
                     content="ref" tagless="true" map="xs:Name" keep="true"
                     minOccurs="1" maxOccurs="2" ref="owned"/>
          </entity>
        </configuration>
      XML
      expect(config.uos_element_name).to eq("unit")
      expect(config.schema_directive.target_namespace).to eq("urn:x")
      expect(config.schema_directive.embed_schema_items).to be(true)
      expect(config.schema_directive.namespaces.first.prefix).to eq("n")
      expect(config.schema_directive.includes.first.urn).to eq("urn:inc")
      expect(config.schema_directive.container_object.name).to eq("container")
      expect(config.schema_directive.additional_objects.first.name).to eq("extra")

      type = config.types.first
      expect(type.name).to eq("Hue")
      expect(type.map).to eq("xs:Name")
      expect(type.aggregates.first.tagless).to eq("true")

      entity = config.entities.first
      expect(entity.tag_source).to eq("make")
      expect(entity.tag_values).to eq(%w[a b])
      expect(entity.inheritance).to be(true)
      attribute = entity.attributes.first
      expect(attribute.new).to be(true)
      expect(attribute.aggregates.first.name).to eq("nested")
      inverse = entity.inverses.first
      expect(inverse.select).to eq("owned")
      expect(inverse.min_occurs).to eq(1)
      expect(inverse.max_occurs).to eq(2)
    end

    it "validates map values against the fundamental EXPRESS type (10.2.13)" do
      config = described_class.empty
      expect { config.validate_map!("xs:Name", :string) }.not_to raise_error
      expect { config.validate_map!("xs:base64Binary", :binary) }
        .not_to raise_error
      expect { config.validate_map!("xs:decimal", :real) }.not_to raise_error
      expect { config.validate_map!("xs:duration", :string) }
        .to raise_error(Expressir::UsageError, /duration/)
      expect { config.validate_map!("xs:Name", :integer) }
        .to raise_error(Expressir::UsageError, /Name/)
      expect { config.validate_map!("xs:Name", nil) }
        .to raise_error(Expressir::UsageError, /not permitted/)
    end
  end

  describe "include resolution (10.1)" do
    let(:envelope) do
      <<~XML
        <iso_10303_28 xmlns="urn:iso:std:iso:10303:-28:ed-2:tech:XMLschema:common">
          <configuration xmlns="urn:iso10303-28:ex" id="base">
            <schema targetNamespace="urn:example:base"/>
            <option naming-convention="camel-case"/>
            <entity select="box" name="Crate"/>
          </configuration>
          <configuration xmlns="urn:iso10303-28:ex" id="derived"
                         schema="exp01">
            <include configuration="base"/>
            <type select="colour" name="Hue"/>
          </configuration>
        </iso_10303_28>
      XML
    end

    it "incorporates the directives of the included configuration" do
      raw = described_class.parse_envelope(envelope)
      resolved = raw.transform_values { |config| config.resolve_includes(raw) }
      derived = resolved["derived"]
      expect(derived.naming_convention).to eq("camel-case")
      expect(derived.name_for("box", kind: :entity)).to eq("Crate")
      expect(derived.name_for("colour", kind: :type)).to eq("Hue")
      expect(derived.target_namespace).to eq("urn:example:base")
    end

    it "parses a configuration by id from the envelope" do
      config = described_class.parse(envelope, id: "derived")
      expect(config.id).to eq("derived")
      expect(config.name_for("box", kind: :entity)).to eq("Crate")
    end

    it "rejects an unknown include" do
      expect do
        described_class.parse(
          <<~XML,
            <configuration xmlns="urn:iso10303-28:ex" id="c1">
              <include configuration="missing"/>
            </configuration>
          XML
        )
      end.to raise_error(Expressir::UsageError, /unknown configuration/)
    end

    it "rejects an include cycle" do
      raw = described_class.parse_envelope(<<~XML)
        <iso_10303_28 xmlns="urn:iso:std:iso:10303:-28:ed-2:tech:XMLschema:common">
          <configuration xmlns="urn:iso10303-28:ex" id="a">
            <include configuration="b"/>
          </configuration>
          <configuration xmlns="urn:iso10303-28:ex" id="b">
            <include configuration="a"/>
          </configuration>
        </iso_10303_28>
      XML
      expect { raw["a"].resolve_includes(raw) }
        .to raise_error(Expressir::UsageError, /cycle/)
    end

    it "rejects including a by-reference configuration" do
      raw = described_class.parse_envelope(<<~XML)
        <iso_10303_28 xmlns="urn:iso:std:iso:10303:-28:ed-2:tech:XMLschema:common">
          <configuration xmlns="urn:iso10303-28:ex" id="ext"
                         configuration-location="urn:example:external"/>
          <configuration xmlns="urn:iso10303-28:ex" id="c1">
            <include configuration="ext"/>
          </configuration>
        </iso_10303_28>
      XML
      expect { raw["c1"].resolve_includes(raw) }
        .to raise_error(Expressir::UsageError, /by-reference/)
    end
  end

  describe "residual directive validation and defaults" do
    it "defaults generate-keys to false (8.4.6) and treats true as configured" do
      default_config = described_class.parse(
        <<~XML,
          <configuration xmlns="urn:iso10303-28:ex" id="c1">
            <option naming-convention="camel-case"/>
          </configuration>
        XML
      )
      expect(default_config.generate_keys?).to be(false)

      enabled = described_class.parse(
        <<~XML,
          <configuration xmlns="urn:iso10303-28:ex" id="c1">
            <option generate-keys="true"/>
          </configuration>
        XML
      )
      expect(enabled.generate_keys?).to be(true)
      expect(enabled).to be_configured
    end

    it "requires at least two entity names on a synthetic entity (10.3.3.1)" do
      expect do
        described_class.parse(
          <<~XML,
            <configuration xmlns="urn:iso10303-28:ex" id="c1">
              <entity synthetic="box"/>
            </configuration>
          XML
        )
      end.to raise_error(Expressir::UsageError, /at least two/)
    end

    it "requires a single select entity for new=true (10.3.3.2)" do
      expect do
        described_class.parse(
          <<~XML,
            <configuration xmlns="urn:iso10303-28:ex" id="c1">
              <entity select="box widget" new="true" name="NewBox"/>
            </configuration>
          XML
        )
      end.to raise_error(Expressir::UsageError, /single select/)
    end

    it "does not rename the base entity with a new=true directive name (10.3.3.2)" do
      config = described_class.parse(
        <<~XML,
          <configuration xmlns="urn:iso10303-28:ex" id="c1">
            <entity select="box" new="true" name="NewBox"/>
          </configuration>
        XML
      )
      expect(config.name_for("box", kind: :entity)).to eq("Box")
    end
  end
end
