# frozen_string_literal: true

require "spec_helper"
require "expressir"
require "moxml"

# TODO.p28/05 (D-04 residuals): configured clause 9 encodings for the
# tag-source (10.2.17/9.3.1.2), type-tag on named non-entity data types
# (8.6.5/9.4.5), double-tag on aggregates (8.6.4.3/9.4.4), content="ref"
# on non-entity values (9.4.1/9.10.2), attribute-content on
# sequence-of-elements aggregates (8.6.3/9.4.2), nested aggregates and
# their directives (10.2.4/10.2.9/10.3.6/9.8.5), ragged flatten
# (9.8.5.3/9.8.5.4), synthetic/new entity types (10.3.3/8.5.4.5),
# inverse values (10.3.5/9.3.1.3), ref and implementation (10.2.19/
# 10.2.21), attribute redeclarations (8.6.2.4), and map=xs:year
# (10.2.13.2, the P28::Year extension lexical mapping).
RSpec.describe Expressir::P28::ConfiguredUos do
  def parse_express(text)
    Expressir::Express::Parser.from_exp(text).schemas.first
  end

  def parse_population(text)
    Expressir::P21::Parser.parse(text)
  end

  def parse_config(xml)
    Expressir::P28::Configuration.parse(xml)
  end

  def emit(population, schema, config, **options)
    Expressir::P28::Uos.emit(
      population, schema, configuration: config, prefix: "own", **options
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

  # Structural multiset for populations whose nested vs independent
  # instance split is representation-defined (9.3.1/9.4.6).
  def resolved(population, pid, seen = {})
    return [:cycle] if seen[pid]

    record = population.instances[pid]
    return nil unless record

    seen = seen.merge(pid => true)
    if record.is_a?(Expressir::P21::ComplexRecord)
      record.records.map do |part|
        [part.keyword, resolve_params(population, part.params, seen)]
      end
    else
      [record.keyword, resolve_params(population, record.params, seen)]
    end
  end

  def resolve_params(population, params, seen)
    params.map do |value|
      case value
      when String
        value.start_with?("#") ? resolved(population, value, seen) : value
      when Array
        resolve_params(population, value, seen)
      when Expressir::P21::Enumeration
        [:enum, value.name]
      when Expressir::P21::Binary
        [:binary, value.hex]
      else
        value
      end
    end
  end

  def resolved_multiset(population)
    population.instances.keys.map do |pid|
      Marshal.dump(resolved(population, pid))
    end.sort
  end

  def p21(data)
    <<~P21
      ISO-10303-21;
      HEADER;
      FILE_NAME('r.pop','2026-12-30T00:00:00',(''),(''),'','','');
      FILE_SCHEMA(('DEMO'));
      ENDSEC;
      DATA;
      #{data}
      ENDSEC;
      END-ISO-10303-21;
    P21
  end

  describe "exp-attribute=no-tag (10.5.1.5/8.6.6/9.4.6)" do
    let(:schema) do
      parse_express(<<~EXPRESS)
        SCHEMA no_tag_demo;
          ENTITY role;
            name : STRING;
          END_ENTITY;
          ENTITY person;
            who : role;
            age : INTEGER;
          END_ENTITY;
        END_SCHEMA;
      EXPRESS
    end
    let(:population) { parse_population(p21("#1=PERSON(#2,3);\n#2=ROLE('boss');")) }
    let(:config) do
      parse_config(<<~XML)
        <configuration xmlns="urn:iso10303-28:ex" id="c1">
          <entity select="person">
            <attribute select="who" exp-attribute="no-tag"/>
          </entity>
        </configuration>
      XML
    end

    it "inlines the associated entity's accessors and omits the accessor element" do
      xml = emit(population, schema, config)
      expect(xml).to include('<own:Person id="id1">')
      expect(xml).to include("<Name>boss</Name>")
      expect(xml).to include("<Age>3</Age>")
      expect(xml).not_to include("<Who>")
      expect(xml).not_to include("own:Role")
    end

    it "round-trips value-identically (9.4.6)" do
      xml = emit(population, schema, config)
      parsed = parse(xml, schema, config)
      expect(resolved_multiset(parsed))
        .to eq(resolved_multiset(population))
      person = parsed.instances["#1"]
      expect(person.params[0]).to match(/\A#\d+\z/)
    end

    it "rejects no-tag on a polymorphic entity data type (10.2.5)" do
      polymorphic = parse_express(<<~EXPRESS)
        SCHEMA poly;
          ENTITY base_thing;
            name : STRING;
          END_ENTITY;
          ENTITY sub_thing SUBTYPE OF (base_thing);
            extra : STRING;
          END_ENTITY;
          ENTITY owner;
            thing : base_thing;
          END_ENTITY;
        END_SCHEMA;
      EXPRESS
      pop = parse_population(p21("#1=OWNER(#2);\n#2=BASE_THING('x');"))
      conf = parse_config(<<~XML)
        <configuration xmlns="urn:iso10303-28:ex" id="c1">
          <entity select="owner">
            <attribute select="thing" exp-attribute="no-tag"/>
          </entity>
        </configuration>
      XML
      expect { emit(pop, polymorphic, conf) }
        .to raise_error(Expressir::UsageError, /no-tag/)
    end

    it "falls back to double-tag when the attribute is OPTIONAL (10.5.1.5)" do
      optional_schema = parse_express(<<~EXPRESS)
        SCHEMA opt;
          ENTITY role;
            name : STRING;
          END_ENTITY;
          ENTITY person;
            who : OPTIONAL role;
          END_ENTITY;
        END_SCHEMA;
      EXPRESS
      pop = parse_population(p21("#1=PERSON(#2);\n#2=ROLE('ann');"))
      conf = parse_config(<<~XML)
        <configuration xmlns="urn:iso10303-28:ex" id="c1">
          <entity select="person">
            <attribute select="who" exp-attribute="no-tag"/>
          </entity>
        </configuration>
      XML
      xml = emit(pop, optional_schema, conf)
      expect(xml).to include("<Who>")
      expect(xml).to include("<own:Role")
    end
  end

  describe "entity tag-source / tag-values (10.2.17/9.3.1.2)" do
    let(:schema) do
      parse_express(<<~EXPRESS)
        SCHEMA tag_source_demo;
          TYPE kind = ENUMERATION OF (a_kind, b_kind);
          END_TYPE;
          ENTITY thing;
            k : kind;
            label : STRING;
          END_ENTITY;
        END_SCHEMA;
      EXPRESS
    end
    let(:config) do
      parse_config(<<~XML)
        <configuration xmlns="urn:iso10303-28:ex" id="c1">
          <entity select="thing" tag-source="k" tag-values="a_kind b_kind"/>
        </configuration>
      XML
    end

    it "names the instance element from the tag-value and omits the tag-source attribute" do
      population = parse_population(p21("#1=THING(.a_kind.,'x');"))
      xml = emit(population, schema, config)
      expect(xml).to include('<own:a_kind id="id1">')
      expect(xml).to include("<Label>x</Label>")
      expect(xml).not_to include("<K>")
    end

    it "round-trips the tag-source value from the element name" do
      population = parse_population(p21("#1=THING(.a_kind.,'x');"))
      xml = emit(population, schema, config)
      parsed = parse(xml, schema, config)
      expect(canonical(parsed)).to eq(canonical(population))
    end

    it "keeps the accessor when the value is outside tag-values (9.3.1.2)" do
      population = parse_population(p21("#1=THING(.other.,'x');"))
      xml = emit(population, schema, config)
      expect(xml).to include('<own:Thing id="id1">')
      expect(xml).to include("<K>other</K>")
    end
  end

  describe "type-tag on named non-entity data types (8.6.5/9.4.5)" do
    let(:schema) do
      parse_express(<<~EXPRESS)
        SCHEMA type_tag_demo;
          TYPE code = STRING;
          END_TYPE;
          TYPE codes = LIST [0:?] OF code;
          END_TYPE;
          ENTITY item;
            label : STRING;
          END_ENTITY;
          ENTITY box;
            c : code;
            cs : codes;
            items : LIST [1:?] OF item;
          END_ENTITY;
        END_SCHEMA;
      EXPRESS
    end
    let(:population) do
      parse_population(p21("#1=BOX('abc',('x','y'),(#2,#3));\n#2=ITEM('a');\n#3=ITEM('b');"))
    end

    it "replaces the accessor element with the defined type instance element" do
      config = parse_config(<<~XML)
        <configuration xmlns="urn:iso10303-28:ex" id="c1">
          <entity select="box">
            <attribute select="c" exp-attribute="type-tag"/>
          </entity>
        </configuration>
      XML
      xml = emit(population, schema, config)
      expect(xml).to include("<own:Code-wrapper>abc</own:Code-wrapper>")
      expect(xml).not_to include("<C>")
      expect(canonical(parse(xml, schema, config))).to eq(canonical(population))
    end

    it "emits one instance element per component for an aggregate of a named type" do
      config = parse_config(<<~XML)
        <configuration xmlns="urn:iso10303-28:ex" id="c1">
          <entity select="box">
            <attribute select="cs" exp-attribute="type-tag"/>
          </entity>
        </configuration>
      XML
      xml = emit(population, schema, config)
      expect(xml).to include(
        "<own:Code-wrapper>x</own:Code-wrapper>\n    " \
        "<own:Code-wrapper>y</own:Code-wrapper>",
      )
      expect(canonical(parse(xml, schema, config))).to eq(canonical(population))
    end

    it "emits entity instance elements for an aggregate of entity values" do
      config = parse_config(<<~XML)
        <configuration xmlns="urn:iso10303-28:ex" id="c1">
          <entity select="box">
            <attribute select="items" exp-attribute="type-tag"/>
          </entity>
        </configuration>
      XML
      xml = emit(population, schema, config)
      expect(xml).to include('<own:Item ref="id2" xsi:nil="true">')
      expect(canonical(parse(xml, schema, config))).to eq(canonical(population))
    end
  end

  describe "double-tag on aggregates (8.6.4.3/9.4.4)" do
    let(:schema) do
      parse_express(<<~EXPRESS)
        SCHEMA double_tag_demo;
          TYPE tags = LIST [1:?] OF STRING;
          END_TYPE;
          ENTITY box;
            t : tags;
            nums : LIST [1:?] OF INTEGER;
          END_ENTITY;
        END_SCHEMA;
      EXPRESS
    end
    let(:population) do
      parse_population(p21("#1=BOX(('a','b'),(1,2));"))
    end

    it "wraps a defined aggregate value in its instance element (9.4.4.2)" do
      config = parse_config(<<~XML)
        <configuration xmlns="urn:iso10303-28:ex" id="c1">
          <entity select="box">
            <attribute select="t" exp-attribute="double-tag" tagless="false"/>
          </entity>
        </configuration>
      XML
      xml = emit(population, schema, config)
      expect(xml).to match(
        %r{<T>\s*<own:Tags>\s*<exp:string-wrapper>a</exp:string-wrapper>\s*<exp:string-wrapper>b</exp:string-wrapper>\s*</own:Tags>\s*</T>},
      )
      expect(canonical(parse(xml, schema, config))).to eq(canonical(population))
    end

    it "wraps an anonymous aggregate value in its Seq-* instance element" do
      config = parse_config(<<~XML)
        <configuration xmlns="urn:iso10303-28:ex" id="c1">
          <entity select="box">
            <attribute select="nums" exp-attribute="double-tag"/>
          </entity>
        </configuration>
      XML
      xml = emit(population, schema, config)
      expect(xml).to match(
        %r{<Nums>\s*<own:Seq-long-wrapper>1 2</own:Seq-long-wrapper>\s*</Nums>},
      )
      expect(canonical(parse(xml, schema, config))).to eq(canonical(population))
    end
  end

  describe "content=ref on non-entity values (9.4.1/9.4.3.1/9.10.2)" do
    let(:schema) do
      parse_express(<<~EXPRESS)
        SCHEMA content_ref_demo;
          TYPE code = STRING;
          END_TYPE;
          ENTITY box;
            c : code;
            nums : LIST [1:?] OF INTEGER;
          END_ENTITY;
        END_SCHEMA;
      EXPRESS
    end
    let(:population) do
      parse_population(p21("#1=BOX('abc',(1,2));"))
    end

    it "encodes the value in a by-value instance element referenced by the accessor" do
      config = parse_config(<<~XML)
        <configuration xmlns="urn:iso10303-28:ex" id="c1">
          <entity select="box">
            <attribute select="c" content="ref"/>
          </entity>
        </configuration>
      XML
      xml = emit(population, schema, config)
      expect(xml).to include('<C ref="id2" xsi:nil="true">')
      expect(xml).to include('<own:Code-wrapper id="id2">abc</own:Code-wrapper>')
      expect(canonical(parse(xml, schema, config))).to eq(canonical(population))
    end

    it "encodes a list-of-values aggregate by reference" do
      config = parse_config(<<~XML)
        <configuration xmlns="urn:iso10303-28:ex" id="c1">
          <entity select="box">
            <attribute select="nums" content="ref"/>
          </entity>
        </configuration>
      XML
      xml = emit(population, schema, config)
      expect(xml).to include('<Nums ref="id2" xsi:nil="true">')
      expect(xml).to include('<own:Seq-long-wrapper id="id2">1 2</own:Seq-long-wrapper>')
      expect(canonical(parse(xml, schema, config))).to eq(canonical(population))
    end

    it "encodes attribute-content by-reference ids (9.4.2)" do
      config = parse_config(<<~XML)
        <configuration xmlns="urn:iso10303-28:ex" id="c1">
          <option concrete-attribute="attribute-content"/>
          <entity select="box">
            <attribute select="c" content="ref"/>
            <attribute select="nums" tagless="false"/>
          </entity>
        </configuration>
      XML
      xml = emit(population, schema, config)
      expect(xml).to include('C="id2"')
      expect(xml).to include('<own:Code-wrapper id="id2">abc</own:Code-wrapper>')
      expect(xml).to include('Nums="id3"')
      expect(xml).to include('<own:Seq-long-wrapper id="id3">')
      expect(canonical(parse(xml, schema, config))).to eq(canonical(population))
    end
  end

  describe "nested aggregates (8.2.2.4/9.8.5/10.3.6)" do
    let(:schema) do
      parse_express(<<~EXPRESS)
        SCHEMA nested_demo;
          ENTITY box;
            m : LIST [1:?] OF LIST [1:?] OF REAL;
          END_ENTITY;
          ENTITY item;
            label : STRING;
          END_ENTITY;
          ENTITY holder;
            items : LIST [1:?] OF item;
          END_ENTITY;
        END_SCHEMA;
      EXPRESS
    end

    it "flattens by default as a serialized array with arraySize (9.8.5.4)" do
      population = parse_population(
        p21("#1=BOX(((1.0,2.0),(3.0,4.0)));"),
      )
      config = parse_config(<<~XML)
        <configuration xmlns="urn:iso10303-28:ex" id="c1">
          <entity select="box" name="Crate"/>
        </configuration>
      XML
      xml = emit(population, schema, config)
      expect(xml).to include('<M arraySize="2 2">')
      expect(xml).to include("<exp:double-wrapper>1.0</exp:double-wrapper>")
      expect(canonical(parse(xml, schema, config))).to eq(canonical(population))
    end

    it "uses sequence-of-rows for flatten=false (9.8.5.1)" do
      population = parse_population(
        p21("#1=BOX(((1.0,2.0),(3.0,4.0,5.0)));"),
      )
      config = parse_config(<<~XML)
        <configuration xmlns="urn:iso10303-28:ex" id="c1">
          <entity select="box" name="Crate">
            <attribute select="m" flatten="false"/>
          </entity>
        </configuration>
      XML
      xml = emit(population, schema, config)
      expect(xml).to include("<own:Seq-double-wrapper>1.0 2.0</own:Seq-double-wrapper>")
      expect(xml).to include(
        "<own:Seq-double-wrapper>3.0 4.0 5.0</own:Seq-double-wrapper>",
      )
      expect(canonical(parse(xml, schema, config))).to eq(canonical(population))
    end

    it "names sequence-of-rows from the aggregate name option (10.3.6)" do
      population = parse_population(
        p21("#1=BOX(((1.0,2.0),(3.0,4.0)));"),
      )
      config = parse_config(<<~XML)
        <configuration xmlns="urn:iso10303-28:ex" id="c1">
          <entity select="box" name="Crate">
            <attribute select="m" flatten="false">
              <aggregate name="Row"/>
            </attribute>
          </entity>
        </configuration>
      XML
      xml = emit(population, schema, config)
      expect(xml).to include("<own:Row>1.0 2.0</own:Row>")
      expect(canonical(parse(xml, schema, config))).to eq(canonical(population))
    end

    it "encodes entity aggregate components by value for aggregate-content=value (10.2.4/9.8.7)" do
      population = parse_population(
        p21("#1=HOLDER((#2,#3));\n#2=ITEM('a');\n#3=ITEM('b');"),
      )
      config = parse_config(<<~XML)
        <configuration xmlns="urn:iso10303-28:ex" id="c1">
          <entity select="holder">
            <attribute select="items" aggregate-content="value"/>
          </entity>
        </configuration>
      XML
      xml = emit(population, schema, config)
      expect(xml).to include("<Label>a</Label>")
      expect(xml).to include("<Label>b</Label>")
      expect(xml).not_to include('ref="id2"')
      parsed = parse(xml, schema, config)
      expect(resolved_multiset(parsed)).to eq(resolved_multiset(population))
    end

    it "encodes entity aggregate components by reference by default (9.8.4)" do
      population = parse_population(
        p21("#1=HOLDER((#2,#3));\n#2=ITEM('a');\n#3=ITEM('b');"),
      )
      config = parse_config(<<~XML)
        <configuration xmlns="urn:iso10303-28:ex" id="c1">
          <entity select="holder">
            <attribute select="items" aggregate-content="ref"/>
          </entity>
        </configuration>
      XML
      xml = emit(population, schema, config)
      expect(xml).to include('<own:Item ref="id2" xsi:nil="true">')
      expect(canonical(parse(xml, schema, config))).to eq(canonical(population))
    end
  end

  describe "synthetic entity types (10.3.3.1/8.5.4.5)" do
    let(:schema) do
      parse_express(<<~EXPRESS)
        SCHEMA synthetic_demo;
          ENTITY org;
            name : STRING;
          END_ENTITY;
          ENTITY supplier SUBTYPE OF (org);
            sid : STRING;
          END_ENTITY;
          ENTITY customer SUBTYPE OF (org);
            cid : STRING;
          END_ENTITY;
        END_SCHEMA;
      EXPRESS
    end
    let(:config) do
      parse_config(<<~XML)
        <configuration xmlns="urn:iso10303-28:ex" id="c1">
          <entity synthetic="customer supplier" name="Customer-and-supplier"/>
        </configuration>
      XML
    end

    it "emits the synthetic instance element with the union of accessors once" do
      population = parse_population(
        p21("#1=(CUSTOMER('Acme','c1')SUPPLIER('Acme','s1'));"),
      )
      xml = emit(population, schema, config)
      expect(xml).to include('<own:Customer-and-supplier id="id1">')
      expect(xml.scan("<Name>Acme</Name>").length).to eq(1)
      expect(xml).to include("<Cid>c1</Cid>")
      expect(xml).to include("<Sid>s1</Sid>")
    end

    it "round-trips the complex record roles" do
      population = parse_population(
        p21("#1=(CUSTOMER('Acme','c1')SUPPLIER('Acme','s1'));"),
      )
      xml = emit(population, schema, config)
      parsed = parse(xml, schema, config)
      expect(canonical(parsed)).to eq(canonical(population))
    end
  end

  describe "inverse directives (10.3.5/9.3.1.3)" do
    let(:schema) do
      parse_express(<<~EXPRESS)
        SCHEMA inverse_demo;
          ENTITY owner;
            name : STRING;
            item : item;
          END_ENTITY;
          ENTITY item;
            label : STRING;
          END_ENTITY;
        END_SCHEMA;
      EXPRESS
    end
    let(:population) do
      parse_population(p21("#1=OWNER('n',#2);\n#2=ITEM('l');"))
    end

    it "omits the inverted explicit attribute when keep is not true (10.5.9) and encodes the created inverse attribute (9.3.1.3)" do
      config = parse_config(<<~XML)
        <configuration xmlns="urn:iso10303-28:ex" id="c1">
          <entity select="item">
            <inverse name="has" invert="owner.item"/>
          </entity>
        </configuration>
      XML
      xml = emit(population, schema, config)
      expect(xml).not_to include("<Item>")
      expect(xml).to include("<Has>")
      expect(xml).to include('<own:Owner ref="id1" xsi:nil="true"')
      expect(canonical(parse(xml, schema, config))).to eq(canonical(population))
    end

    it "keeps the inverted explicit attribute and encodes the created inverse attribute by reference (9.3.1.3)" do
      config = parse_config(<<~XML)
        <configuration xmlns="urn:iso10303-28:ex" id="c1">
          <entity select="item">
            <inverse name="has" invert="owner.item" keep="true"/>
          </entity>
        </configuration>
      XML
      xml = emit(population, schema, config)
      expect(xml).to include("<Item>")
      expect(xml).to include('<own:Item ref="id2" xsi:nil="true"')
      expect(xml).to include("<Has>")
      expect(canonical(parse(xml, schema, config))).to eq(canonical(population))
    end

    it "encodes an invert-created SET attribute when maxOccurs is not 1 (10.3.5)" do
      config = parse_config(<<~XML)
        <configuration xmlns="urn:iso10303-28:ex" id="c1">
          <entity select="item">
            <inverse name="has" invert="owner.item" maxOccurs="unbounded"/>
          </entity>
        </configuration>
      XML
      xml = emit(population, schema, config)
      expect(xml).to match(
        %r{<Has>\s*<own:Seq-Owner>.*<own:Owner ref="id1" xsi:nil="true"}m,
      )
      expect(canonical(parse(xml, schema, config))).to eq(canonical(population))
    end

    it "omits an inverted explicit attribute whose related set is empty (9.3.1.3 NOTE)" do
      empty_schema = parse_express(<<~EXPRESS)
        SCHEMA inverse_empty_demo;
          ENTITY owner;
            name : STRING;
            items : OPTIONAL LIST [0:?] OF item;
          END_ENTITY;
          ENTITY item;
            label : STRING;
          END_ENTITY;
        END_SCHEMA;
      EXPRESS
      empty = parse_population(p21("#1=OWNER('n',$);\n#2=ITEM('l');"))
      config = parse_config(<<~XML)
        <configuration xmlns="urn:iso10303-28:ex" id="c1">
          <entity select="item">
            <inverse name="has" invert="owner.items" keep="true"/>
          </entity>
        </configuration>
      XML
      xml = emit(empty, empty_schema, config)
      expect(xml).to include('<own:Owner id="id1">')
      expect(xml).not_to include("<Items>")
      expect(xml).to include('<own:Item id="id2">')
    end
  end

  describe "kept declared INVERSE attributes (10.2.11/10.3.5/9.3.1.3)" do
    let(:schema) do
      parse_express(<<~EXPRESS)
        SCHEMA kept_inverse_demo;
          ENTITY owner;
            name : STRING;
            items : LIST [0:?] OF item;
          END_ENTITY;
          ENTITY item;
            label : STRING;
            INVERSE owners : SET [0:?] OF owner FOR items;
            one : owner FOR items;
          END_ENTITY;
        END_SCHEMA;
      EXPRESS
    end
    let(:population) do
      parse_population(
        p21("#1=OWNER('n',(#2,#3));\n#2=ITEM('a');\n#3=ITEM('b');"),
      )
    end

    it "encodes a declared INVERSE selected by keep=true by reference (9.3.1.3)" do
      config = parse_config(<<~XML)
        <configuration xmlns="urn:iso10303-28:ex" id="c1">
          <entity select="item">
            <inverse select="owners" keep="true"/>
          </entity>
        </configuration>
      XML
      xml = emit(population, schema, config)
      expect(xml).to include("<Owners")
      expect(xml).to include('<own:Owner ref="id1" xsi:nil="true"')
      expect(xml.scan('<own:Owner ref="id1" xsi:nil="true"').length).to eq(2)
      expect(canonical(parse(xml, schema, config))).to eq(canonical(population))
    end

    it "encodes kept INVERSE attributes under keep-all=inverse (10.2.12)" do
      config = parse_config(<<~XML)
        <configuration xmlns="urn:iso10303-28:ex" id="c1">
          <option keep-all="inverse"/>
        </configuration>
      XML
      xml = emit(population, schema, config)
      expect(xml).to include("<Owners")
      expect(xml).to include("<One>")
      expect(canonical(parse(xml, schema, config))).to eq(canonical(population))
    end

    it "honours the inverse directive name on a selected INVERSE (10.3.5)" do
      config = parse_config(<<~XML)
        <configuration xmlns="urn:iso10303-28:ex" id="c1">
          <entity select="item">
            <inverse select="owners" keep="true" name="holders"/>
          </entity>
        </configuration>
      XML
      xml = emit(population, schema, config)
      expect(xml).to include("<Holders")
      expect(xml).not_to include("<Owners")
      expect(canonical(parse(xml, schema, config))).to eq(canonical(population))
    end
  end

  describe "new=true entity types in uos (10.3.3.2/9.3)" do
    let(:schema) do
      parse_express(<<~EXPRESS)
        SCHEMA new_entity_demo;
          ENTITY role;
            name : STRING;
            code : INTEGER;
          END_ENTITY;
        END_SCHEMA;
      EXPRESS
    end
    let(:config) do
      parse_config(<<~XML)
        <configuration xmlns="urn:iso10303-28:ex" id="c1">
          <entity select="role" new="true" name="NewRole" map="Role">
            <attribute new="true" name="label"/>
            <attribute select="name"/>
          </entity>
        </configuration>
      XML
    end
    let(:population) do
      parse_population(
        p21("#1=NEWROLE('x','Ronald');\n#2=ROLE('y',7);"),
      )
    end

    it "emits the new entity instance element without replacing the base entity (10.3.3.2)" do
      xml = emit(population, schema, config)
      expect(xml).to include('<own:NewRole id="id1">')
      expect(xml).to include("<label>x</label>")
      expect(xml).to include("<Name>Ronald</Name>")
      expect(xml).to include('<own:Role id="id2">')
      expect(xml).to include("<Name>y</Name>")
      expect(xml).to include("<Code>7</Code>")
    end

    it "round-trips the new entity's configured attribute list (10.3.3.2)" do
      xml = emit(population, schema, config)
      parsed = parse(xml, schema, config)
      expect(canonical(parsed)).to eq(canonical(population))
      expect(parsed.instances["#1"].keyword).to eq("NEWROLE")
      expect(parsed.instances["#1"].params).to eq(["x", "Ronald"])
    end
  end

  describe "ragged nested LIST aggregates (10.2.9/9.8.5.3/9.8.5.4)" do
    let(:schema) do
      parse_express(<<~EXPRESS)
        SCHEMA ragged_demo;
          ENTITY box;
            m : LIST [1:?] OF LIST [1:?] OF REAL;
          END_ENTITY;
        END_SCHEMA;
      EXPRESS
    end
    let(:config) do
      parse_config(<<~XML)
        <configuration xmlns="urn:iso10303-28:ex" id="c1">
          <entity select="box" name="Crate"/>
        </configuration>
      XML
    end

    it "uses 9.8.5.3 positions and maximum arraySize for a non-rectangular value" do
      population = parse_population(
        p21("#1=BOX(((1.0,2.0),(3.0,4.0,5.0)));"),
      )
      xml = emit(population, schema, config)
      expect(xml).to include('<M arraySize="2 3">')
      expect(xml).to include('<exp:double-wrapper pos="1 1">1.0</exp:double-wrapper>')
      expect(xml).to include('<exp:double-wrapper pos="2 3">5.0</exp:double-wrapper>')
      expect(canonical(parse(xml, schema, config))).to eq(canonical(population))
    end

    it "keeps the 9.8.5.4 serialized-array form for rectangular values" do
      population = parse_population(
        p21("#1=BOX(((1.0,2.0),(3.0,4.0)));"),
      )
      xml = emit(population, schema, config)
      expect(xml).to include('<M arraySize="2 2">')
      expect(xml).not_to include("pos=")
      expect(canonical(parse(xml, schema, config))).to eq(canonical(population))
    end
  end

  describe "ref and implementation in uos (10.2.19/10.2.21)" do
    let(:schema) do
      parse_express(<<~EXPRESS)
        SCHEMA ref_demo;
          TYPE code = STRING;
          END_TYPE;
          ENTITY role;
            name : STRING;
            c : code;
          END_ENTITY;
        END_SCHEMA;
      EXPRESS
    end
    let(:population) do
      parse_population(p21("#1=ROLE('Ronald','abc');"))
    end

    it "emits an element ref accessor under the referenced QName (10.2.19)" do
      config = parse_config(<<~XML)
        <configuration xmlns="urn:iso10303-28:ex" id="c1">
          <schema>
            <namespace alias="urn:ext" prefix="ext"/>
          </schema>
          <entity select="role">
            <attribute select="name" ref="ext:foo"/>
          </entity>
        </configuration>
      XML
      xml = emit(population, schema, config)
      expect(xml).to include('xmlns:ext="urn:ext"')
      expect(xml).to include("<ext:foo>Ronald</ext:foo>")
      expect(xml).not_to include("<Name>")
      expect(canonical(parse(xml, schema, config))).to eq(canonical(population))
    end

    it "emits an attribute ref accessor as a referenced XML attribute (10.2.19/9.4.2)" do
      config = parse_config(<<~XML)
        <configuration xmlns="urn:iso10303-28:ex" id="c1">
          <schema>
            <namespace alias="urn:ext" prefix="ext"/>
          </schema>
          <entity select="role">
            <attribute select="c" exp-attribute="attribute-content"
                       ref="ext:bar"/>
          </entity>
        </configuration>
      XML
      xml = emit(population, schema, config)
      expect(xml).to include('xmlns:ext="urn:ext"')
      expect(xml).to include('ext:bar="abc"')
      expect(canonical(parse(xml, schema, config))).to eq(canonical(population))
    end

    it "keeps the nominal 9.4 encoding for an attribute implementation (10.2.21)" do
      config = parse_config(<<~XML)
        <configuration xmlns="urn:iso10303-28:ex" id="c1">
          <entity select="role">
            <attribute select="c" implementation="&lt;xs:simpleType&gt;&lt;xs:restriction base=&quot;xs:integer&quot;/&gt;&lt;/xs:simpleType&gt;"/>
          </entity>
        </configuration>
      XML
      xml = emit(population, schema, config)
      expect(xml).to include("<C>abc</C>")
      expect(canonical(parse(xml, schema, config))).to eq(canonical(population))
    end

    it "keeps the 9.3.1.1 attribute encoding for an entity implementation (10.2.21)" do
      config = parse_config(<<~XML)
        <configuration xmlns="urn:iso10303-28:ex" id="c1">
          <entity select="role" implementation="&lt;xs:complexType name=&quot;Role&quot;&gt;&lt;xs:simpleContent&gt;&lt;xs:extension base=&quot;xs:string&quot;/&gt;&lt;/xs:simpleContent&gt;&lt;/xs:complexType&gt;"/>
        </configuration>
      XML
      xml = emit(population, schema, config)
      expect(xml).to include("<Name>Ronald</Name>")
      expect(canonical(parse(xml, schema, config))).to eq(canonical(population))
    end
  end

  describe "attribute redeclarations in configured uos (8.6.2.4)" do
    let(:schema) do
      parse_express(<<~EXPRESS)
        SCHEMA redecl_uos_demo;
          TYPE code = STRING;
          END_TYPE;
          ENTITY base_e;
            a : STRING;
            b : INTEGER;
          END_ENTITY;
          ENTITY redecl_sub SUBTYPE OF (base_e);
            SELF\\base_e.a : code;
          END_ENTITY;
          ENTITY rename_sub SUBTYPE OF (base_e);
            SELF\\base_e.b RENAMED b2 : INTEGER;
          END_ENTITY;
        END_SCHEMA;
      EXPRESS
    end
    let(:population) do
      parse_population(
        p21("#1=REDECL_SUB('x',5);\n#2=RENAME_SUB('y',6);"),
      )
    end

    it "maps the redeclared attribute into its inherited slot (8.5.4.1/8.6.2.4)" do
      config = parse_config(<<~XML)
        <configuration xmlns="urn:iso10303-28:ex" id="c1">
          <option naming-convention="camel-case"/>
        </configuration>
      XML
      xml = emit(population, schema, config)
      expect(xml).to include('<own:RedeclSub id="id1">')
      expect(xml).to include("<A>x</A>")
      expect(xml).to include("<B>5</B>")
      expect(xml).to include('<own:RenameSub id="id2">')
      expect(xml).to include("<B2>6</B2>")
      expect(canonical(parse(xml, schema, config))).to eq(canonical(population))
    end
  end

  describe "map=xs:year (10.2.13.2, P28::Year extension)" do
    let(:schema) do
      parse_express(<<~EXPRESS)
        SCHEMA year_demo;
          ENTITY thing;
            year : INTEGER;
          END_ENTITY;
        END_SCHEMA;
      EXPRESS
    end
    let(:config) do
      parse_config(<<~XML)
        <configuration xmlns="urn:iso10303-28:ex" id="c1">
          <entity select="thing">
            <attribute select="year" map="xs:year"/>
          </entity>
        </configuration>
      XML
    end

    it "encodes the year lexical form: four-digit zero-padded, optional minus sign (10.2.13.2)" do
      population = parse_population(
        p21("#1=THING(2026);\n#2=THING(5);\n#3=THING(-5);\n#4=THING(12345);"),
      )
      xml = emit(population, schema, config)
      expect(xml).to include("<Year>2026</Year>")
      expect(xml).to include("<Year>0005</Year>")
      expect(xml).to include("<Year>-0005</Year>")
      expect(xml).to include("<Year>12345</Year>")
      expect(canonical(parse(xml, schema, config))).to eq(canonical(population))
    end

    it "reads the canonical year lexical form and the 9.5.3 integer fallback" do
      population = parse_population(p21("#1=THING(-5);"))
      xml = emit(population, schema, config)
      expect(xml).to include("<Year>-0005</Year>")
      expect(canonical(parse(xml, schema, config))).to eq(canonical(population))
      fallback = xml.sub("<Year>-0005</Year>", "<Year>-5</Year>")
      expect(canonical(parse(fallback, schema, config))).to eq(canonical(population))
    end

    it "rejects a lexical form outside xs:year and the integer fallback" do
      xml = emit(parse_population(p21("#1=THING(2026);")), schema, config)
      invalid = xml.sub("<Year>2026</Year>", "<Year>+2026</Year>")
      expect { parse(invalid, schema, config) }
        .to raise_error(Expressir::UsageError, /xs:year/)
    end
  end
end
