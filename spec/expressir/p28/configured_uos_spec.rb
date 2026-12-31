# frozen_string_literal: true

require "spec_helper"
require "expressir"
require "moxml"

# TODO.p28/05: the configured uos writer/reader faces over the clause
# 8/10 corpus — read/write parity for the fixtures and the applied
# clause 10 directive matrix (naming, exp-attribute, content/use-id,
# tagless, map, keep, exp-type, complex entities).
RSpec.describe Expressir::P28::ConfiguredUos do
  def fixtures_dir
    File.expand_path("../../fixtures/p28", __dir__)
  end

  def fixture(name)
    File.read(File.join(fixtures_dir, name))
  end

  def fixture_path(name)
    File.join(fixtures_dir, name)
  end

  def parse_express(text)
    Expressir::Express::Parser.from_exp(text).schemas.first
  end

  def parse_population(text)
    Expressir::P21::Parser.parse(text)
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

  def emit(population, schema, config = nil, **options)
    Expressir::P28::Uos.emit(
      population, schema, configuration: config, **options
    )
  end

  def parse(xml, schema, config)
    Expressir::P28::Uos.parse(xml, schema, configuration: config)
  end

  describe "configured_demo clause 8/10 corpus" do
    let(:schema) do
      Expressir::Express::Parser.from_file(
        File.join(fixtures_dir, "configured_demo.exp"),
      ).schemas.first
    end
    let(:config) do
      Expressir::P28::Configuration.parse(fixture("configured_demo.config.xml"))
    end
    let(:population) { parse_population(fixture("configured_demo.p21")) }

    it "reads the configured uos fixture to the Part 21 population" do
      parsed = parse(fixture("configured_demo.uos.xml"), schema, config)
      expect(canonical(parsed)).to eq(canonical(population))
    end

    it "emits the configured clause 9 encodings" do
      xml = emit(population, schema, config, id: "expdata01",
                                             schema_ref: "exp01",
                                             configuration_ref: "conf1",
                                             prefix: "own")
      expect(xml).to include(
        'xmlns:own="urn:example:p28:configured"',
      )
      expect(xml).to include('configuration="conf1"')
      # naming-convention camel-case plus verbatim renames
      expect(xml).to include('<own:Place id="id1" road="Main St">')
      expect(xml).to include('<own:Consignment id="id3" Name="box">')
      expect(xml).to include("<CodeValue>abc</CodeValue>")
      expect(xml).to include("<Count>4</Count>")
      expect(xml).to include("<Hue>green</Hue>")
      # double-tag entity attribute, by reference
      expect(xml).to match(
        %r{<Mover>\s*<own:Place ref="id1" xsi:nil="true"></own:Place>\s*</Mover>},
      )
      # type-tag entity attribute: the instance element replaces the
      # accessor element
      expect(xml).to include('<own:Place ref="id2" xsi:nil="true"></own:Place>')
      expect(xml).not_to include("<Agent")
      # content=value + use-id=true nested by-value instance
      expect(xml).to include(
        '<own:Place id="id4" road="Home Rd">',
      )
      # tagless=true: IDREFS and whitespace lists
      expect(xml).to include("<Stops>id2</Stops>")
      expect(xml).to include("<Scores>1 2</Scores>")
      # tagless=false: sequence of Base XML Schema wrapper elements
      expect(xml).to match(
        %r{<Tags>\s*<exp:string-wrapper>a</exp:string-wrapper>\s*<exp:string-wrapper>b</exp:string-wrapper>\s*</Tags>},
      )
      # the nested id4 instance is represented by value only once
      expect(xml.scan('id="id4"').length).to eq(1)
    end

    it "emits deterministically" do
      options = { id: "expdata01", schema_ref: "exp01",
                  configuration_ref: "conf1", prefix: "own" }
      first = emit(population, schema, config, **options)
      second = emit(population, schema, config, **options)
      expect(first).to eq(second)
    end

    it "round-trips value-identically" do
      xml = emit(population, schema, config, id: "expdata01",
                                             schema_ref: "exp01",
                                             configuration_ref: "conf1",
                                             prefix: "own")
      parsed = parse(xml, schema, config)
      expect(canonical(parsed)).to eq(canonical(population))
    end

    it "re-emits a parsed fixture round-trip" do
      parsed = parse(fixture("configured_demo.uos.xml"), schema, config)
      emitted = emit(parsed, schema, config, id: "expdata01",
                                             schema_ref: "exp01",
                                             configuration_ref: "conf1",
                                             prefix: "own")
      reparsed = parse(emitted, schema, config)
      expect(canonical(reparsed)).to eq(canonical(population))
    end
  end

  describe "translation_demo no-tag-simple corpus" do
    let(:schema) do
      Expressir::Express::Parser.from_file(
        File.join(fixtures_dir, "translation_demo.exp"),
      ).schemas.first
    end
    let(:config) do
      Expressir::P28::Configuration.parse(
        fixture("translation_demo.config.xml"),
      )
    end
    let(:population) { parse_population(fixture("translation_demo.p21")) }

    it "reads the clause 10.3.4 example shape" do
      parsed = parse(fixture("translation_demo.uos.xml"), schema, config)
      expect(canonical(parsed)).to eq(canonical(population))
    end

    it "emits the text-node plus accessor-attribute shape" do
      xml = emit(population, schema, config, id: "expdata02",
                                             schema_ref: "exp02",
                                             prefix: "own")
      expect(xml).to include(
        '<own:Translation id="id1" lang="de-DE">Luftsack</own:Translation>',
      )
      parsed = parse(xml, schema, config)
      expect(canonical(parsed)).to eq(canonical(population))
    end
  end

  describe "applied directive matrix" do
    it "keeps the default binding byte-identical for an inactive configuration" do
      schema = parse_express(<<~EXPRESS)
        SCHEMA plain_demo;
          ENTITY person;
            name : STRING;
            owns : car;
          END_ENTITY;
          ENTITY car;
            make : STRING;
          END_ENTITY;
        END_SCHEMA;
      EXPRESS
      population = parse_population(<<~P21)
        ISO-10303-21;
        HEADER;
        FILE_NAME('p.pop','2026-12-30T00:00:00',(''),(''),'','','');
        FILE_SCHEMA(('PLAIN_DEMO'));
        ENDSEC;
        DATA;
        #1=PERSON('Ann',#2);
        #2=CAR('BMW');
        ENDSEC;
        END-ISO-10303-21;
      P21
      config = Expressir::P28::Configuration.parse(
        <<~XML,
          <configuration xmlns="urn:iso10303-28:ex" id="c1">
            <option naming-convention="initial-upper"/>
          </configuration>
        XML
      )
      expect(emit(population, schema, config)).to eq(emit(population, schema))
    end

    it "encodes attribute-tag entity references with ref and xsi:nil (9.4.3.3)" do
      schema, population = car_owner_fixture
      config = Expressir::P28::Configuration.parse(<<~XML)
        <configuration xmlns="urn:iso10303-28:ex" id="c1">
          <entity select="car">
            <attribute select="owner" exp-attribute="attribute-tag"
                       content="ref"/>
          </entity>
        </configuration>
      XML
      xml = emit(population, schema, config, prefix: "own")
      expect(xml).to include('<Owner ref="id2" xsi:nil="true"></Owner>')
      expect(canonical(parse(xml, schema, config)))
        .to eq(canonical(population))
    end

    it "defaults entity attributes to double-tag in the configured binding (10.2.5)" do
      schema, population = car_owner_fixture
      config = Expressir::P28::Configuration.parse(<<~XML)
        <configuration xmlns="urn:iso10303-28:ex" id="c1">
          <entity select="car" name="Auto"/>
        </configuration>
      XML
      xml = emit(population, schema, config, prefix: "own")
      expect(xml).to match(
        %r{<Owner>\s*<own:Person ref="id2" xsi:nil="true"></own:Person>\s*</Owner>},
      )
      expect(canonical(parse(xml, schema, config)))
        .to eq(canonical(population))
    end

    it "encodes content=value for double-tag with use-id=true" do
      schema, population = car_owner_fixture
      config = Expressir::P28::Configuration.parse(<<~XML)
        <configuration xmlns="urn:iso10303-28:ex" id="c1">
          <entity select="car">
            <attribute select="owner" exp-attribute="double-tag"
                       content="value" use-id="true"/>
          </entity>
        </configuration>
      XML
      xml = emit(population, schema, config, prefix: "own")
      expect(xml).to match(
        %r{<Owner>\s*<own:Person id="id2">\s*<Name>Ann</Name>\s*</own:Person>\s*</Owner>},
      )
      parsed = parse(xml, schema, config)
      expect(canonical(parsed)).to eq(canonical(population))
    end

    it "honours exp-type=value on the entity data type (10.2.2)" do
      schema, population = car_owner_fixture
      config = Expressir::P28::Configuration.parse(<<~XML)
        <configuration xmlns="urn:iso10303-28:ex" id="c1">
          <entity select="person" exp-type="value"/>
          <entity select="car"/>
        </configuration>
      XML
      xml = emit(population, schema, config, prefix: "own")
      expect(xml).to match(
        %r{<Owner>\s*<own:Person>\s*<Name>Ann</Name>\s*</own:Person>\s*</Owner>},
      )
      expect(xml).not_to include("<own:Person id=")
      parsed = parse(xml, schema, config)
      car = parsed.instances.values.find { |r| r.keyword == "CAR" }
      # the inline person is represented by value; no original id carried
      expect(car.params[1]).to match(/\A#\d+\z/)
      person = parsed.instances[car.params[1]]
      expect(person.params).to eq(["Ann"])
    end

    it "encodes attribute-content for a list-of-values aggregate" do
      schema = parse_express(<<~EXPRESS)
        SCHEMA counts_demo;
          ENTITY box;
            counts : LIST [1:?] OF INTEGER;
          END_ENTITY;
        END_SCHEMA;
      EXPRESS
      population = parse_population(<<~P21)
        ISO-10303-21;
        HEADER;
        FILE_NAME('c.pop','2026-12-30T00:00:00',(''),(''),'','','');
        FILE_SCHEMA(('COUNTS_DEMO'));
        ENDSEC;
        DATA;
        #1=BOX((1,2,3));
        ENDSEC;
        END-ISO-10303-21;
      P21
      config = Expressir::P28::Configuration.parse(<<~XML)
        <configuration xmlns="urn:iso10303-28:ex" id="c1">
          <option concrete-attribute="attribute-content"/>
        </configuration>
      XML
      xml = emit(population, schema, config, prefix: "own")
      expect(xml).to include('<own:Box id="id1" Counts="1 2 3">')
      expect(canonical(parse(xml, schema, config)))
        .to eq(canonical(population))
    end

    it "encodes attribute-content on a sequence-of-elements aggregate as a by-reference instance id (9.4.2)" do
      schema = parse_express(<<~EXPRESS)
        SCHEMA tags_demo;
          ENTITY box;
            tags : LIST [1:?] OF STRING;
          END_ENTITY;
        END_SCHEMA;
      EXPRESS
      population = parse_population(<<~P21)
        ISO-10303-21;
        HEADER;
        FILE_NAME('t.pop','2026-12-30T00:00:00',(''),(''),'','','');
        FILE_SCHEMA(('TAGS_DEMO'));
        ENDSEC;
        DATA;
        #1=BOX(('a','b'));
        ENDSEC;
        END-ISO-10303-21;
      P21
      config = Expressir::P28::Configuration.parse(<<~XML)
        <configuration xmlns="urn:iso10303-28:ex" id="c1">
          <option concrete-attribute="attribute-content"/>
        </configuration>
      XML
      xml = emit(population, schema, config, prefix: "own")
      expect(xml).to match(
        %r{<own:Box id="id1" Tags="id2">\s*</own:Box>\s*<own:Seq-string-wrapper id="id2">\s*<exp:string-wrapper>a</exp:string-wrapper>},
      )
      expect(canonical(parse(xml, schema, config)))
        .to eq(canonical(population))
    end

    it "encodes tagless=false entity aggregates as component instance elements" do
      schema = parse_express(<<~EXPRESS)
        SCHEMA fleet_demo;
          ENTITY person;
            name : STRING;
          END_ENTITY;
          ENTITY car;
            passengers : LIST [1:?] OF person;
          END_ENTITY;
        END_SCHEMA;
      EXPRESS
      population = parse_population(<<~P21)
        ISO-10303-21;
        HEADER;
        FILE_NAME('f.pop','2026-12-30T00:00:00',(''),(''),'','','');
        FILE_SCHEMA(('FLEET_DEMO'));
        ENDSEC;
        DATA;
        #1=CAR((#2,#3));
        #2=PERSON('Ann');
        #3=PERSON('Bob');
        ENDSEC;
        END-ISO-10303-21;
      P21
      config = Expressir::P28::Configuration.parse(<<~XML)
        <configuration xmlns="urn:iso10303-28:ex" id="c1">
          <entity select="car" name="Auto"/>
        </configuration>
      XML
      xml = emit(population, schema, config, prefix: "own")
      expect(xml).to match(
        %r{<Passengers>\s*<own:Person ref="id2" xsi:nil="true"></own:Person>\s*<own:Person ref="id3" xsi:nil="true"></own:Person>\s*</Passengers>},
      )
      expect(canonical(parse(xml, schema, config)))
        .to eq(canonical(population))
    end

    it "encodes tagless=true entity aggregates as IDREFS lists" do
      schema = parse_express(<<~EXPRESS)
        SCHEMA fleet_demo;
          ENTITY person;
            name : STRING;
          END_ENTITY;
          ENTITY car;
            passengers : LIST [1:?] OF person;
          END_ENTITY;
        END_SCHEMA;
      EXPRESS
      population = parse_population(<<~P21)
        ISO-10303-21;
        HEADER;
        FILE_NAME('f.pop','2026-12-30T00:00:00',(''),(''),'','','');
        FILE_SCHEMA(('FLEET_DEMO'));
        ENDSEC;
        DATA;
        #1=CAR((#2,#3));
        #2=PERSON('Ann');
        #3=PERSON('Bob');
        ENDSEC;
        END-ISO-10303-21;
      P21
      config = Expressir::P28::Configuration.parse(<<~XML)
        <configuration xmlns="urn:iso10303-28:ex" id="c1">
          <entity select="car">
            <attribute select="passengers" tagless="true"/>
          </entity>
        </configuration>
      XML
      xml = emit(population, schema, config, prefix: "own")
      expect(xml).to include("<Passengers>id2 id3</Passengers>")
      expect(canonical(parse(xml, schema, config)))
        .to eq(canonical(population))
    end

    it "encodes map=xs:base64Binary as base64 text (10.2.13.1) and round-trips" do
      schema = parse_express(<<~EXPRESS)
        SCHEMA binary_demo;
          ENTITY blob;
            data : BINARY;
          END_ENTITY;
        END_SCHEMA;
      EXPRESS
      population = parse_population(<<~P21)
        ISO-10303-21;
        HEADER;
        FILE_NAME('b.pop','2026-12-30T00:00:00',(''),(''),'','','');
        FILE_SCHEMA(('BINARY_DEMO'));
        ENDSEC;
        DATA;
        #1=BLOB("0AFF");
        ENDSEC;
        END-ISO-10303-21;
      P21
      config = Expressir::P28::Configuration.parse(<<~XML)
        <configuration xmlns="urn:iso10303-28:ex" id="c1">
          <entity select="blob">
            <attribute select="data" map="xs:base64Binary"/>
          </entity>
        </configuration>
      XML
      xml = emit(population, schema, config, prefix: "own")
      expect(xml).to include("<Data>Cv8=</Data>")
      expect(canonical(parse(xml, schema, config)))
        .to eq(canonical(population))
    end

    it "omits kept=false attributes (10.2.11)" do
      schema = parse_express(<<~EXPRESS)
        SCHEMA keep_demo;
          ENTITY box;
            label : STRING;
            count : INTEGER;
          END_ENTITY;
        END_SCHEMA;
      EXPRESS
      population = parse_population(<<~P21)
        ISO-10303-21;
        HEADER;
        FILE_NAME('k.pop','2026-12-30T00:00:00',(''),(''),'','','');
        FILE_SCHEMA(('KEEP_DEMO'));
        ENDSEC;
        DATA;
        #1=BOX('hidden',7);
        ENDSEC;
        END-ISO-10303-21;
      P21
      config = Expressir::P28::Configuration.parse(<<~XML)
        <configuration xmlns="urn:iso10303-28:ex" id="c1">
          <entity select="box">
            <attribute select="label" keep="false"/>
          </entity>
        </configuration>
      XML
      xml = emit(population, schema, config, prefix: "own")
      expect(xml).not_to include("Label")
      expect(xml).to include("<Count>7</Count>")
      parsed = parse(xml, schema, config)
      expect(parsed.instances["#1"].params).to eq([:unset, 7])
    end

    it "renames complexEntity role element names with the configured naming" do
      schema = parse_express(<<~EXPRESS)
        SCHEMA pair_demo;
          ENTITY base_a;
            shared : INTEGER;
          END_ENTITY;
          ENTITY base_b;
            extra : STRING;
          END_ENTITY;
        END_SCHEMA;
      EXPRESS
      population = parse_population(<<~P21)
        ISO-10303-21;
        HEADER;
        FILE_NAME('c.pop','2026-12-30T00:00:00',(''),(''),'','','');
        FILE_SCHEMA(('PAIR_DEMO'));
        ENDSEC;
        DATA;
        #1=(BASE_A(3)BASE_B('x'));
        ENDSEC;
        END-ISO-10303-21;
      P21
      config = Expressir::P28::Configuration.parse(<<~XML)
        <configuration xmlns="urn:iso10303-28:ex" id="c1">
          <option naming-convention="camel-case"/>
        </configuration>
      XML
      xml = emit(population, schema, config, prefix: "own")
      expect(xml).to include("<own:BaseA>")
      expect(xml).to include("<own:BaseB>")
      expect(xml).to include("exp:complexEntity")
      expect(canonical(parse(xml, schema, config)))
        .to eq(canonical(population))
    end

    it "rejects unknown element names in configured documents" do
      schema, population = car_owner_fixture
      config = Expressir::P28::Configuration.parse(<<~XML)
        <configuration xmlns="urn:iso10303-28:ex" id="c1">
          <entity select="car" name="Auto"/>
        </configuration>
      XML
      xml = emit(population, schema, config, prefix: "own")
      broken = xml.sub("</own:Auto>", "<Bogus id=\"id9\"></Bogus></own:Auto>")
      expect { parse(broken, schema, config) }
        .to raise_error(Expressir::Error, /no attribute for element/)
    end
  end

  def car_owner_fixture
    schema = parse_express(<<~EXPRESS)
      SCHEMA cars_demo;
        ENTITY person;
          name : STRING;
        END_ENTITY;
        ENTITY car;
          make : STRING;
          owner : person;
        END_ENTITY;
      END_SCHEMA;
    EXPRESS
    population = parse_population(<<~P21)
      ISO-10303-21;
      HEADER;
      FILE_NAME('c.pop','2026-12-30T00:00:00',(''),(''),'','','');
      FILE_SCHEMA(('CARS_DEMO'));
      ENDSEC;
      DATA;
      #1=CAR('BMW',#2);
      #2=PERSON('Ann');
      ENDSEC;
      END-ISO-10303-21;
    P21
    [schema, population]
  end
end
