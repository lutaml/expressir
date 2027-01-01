# frozen_string_literal: true

require "spec_helper"
require "tmpdir"

RSpec.describe Expressir::Interop::Expressg::PagePlan do
  def parse_fixture(name)
    path = File.expand_path(
      "../../../fixtures/expressg/#{name}.exp", __dir__
    )
    Expressir::Express::Parser.from_file(path)
  end

  def svgmap_block(anchor: nil, image: "sample.svg", entries: [],
                   svgmap: true)
    lines = []
    lines << "[[#{anchor}]]" if anchor
    lines << "[.svgmap]" if svgmap
    lines << "===="
    lines << "image::#{image}[]" if image
    lines << "" if svgmap
    entries.each do |entry|
      lines << (entry.start_with?("*") ? entry : "* #{entry}")
    end
    lines << "===="
    lines.join("\n")
  end

  describe "explicit __expressg remark blocks" do
    let(:repo) { parse_fixture("set_theory_schema") }
    let(:schema) { repo.schemas.first }
    let(:known) do
      %w[set_theory_schema classification_schema support_resource_schema]
    end
    let(:plan) do
      described_class.from_schema(schema, base_dir: nil,
                                          known_schemas: known,
                                          repository: repo)
    end
    let(:diagram) { plan.diagrams.first }

    it "parses the diagram anchor, image, svgmap and occurrences" do
      expect(plan.diagrams.length).to eq(1)
      expect(diagram.schema_id).to eq("set_theory_schema")
      expect(diagram.index).to eq(1)
      expect(diagram.anchor).to eq("set_theory_schema_expg1")
      expect(diagram.has_anchor).to be(true)
      expect(diagram.image).to eq("set_theory_schemaexpg1.svg")
      expect(diagram.has_svgmap).to be(true)
      expect(diagram.occurrences.length).to eq(21)
      expect(diagram.numeric_ordinals).to eq((1..21).to_a)
      expect(plan.diagnostics).to be_empty
      expect(diagram.entity_level?).to be(true)
    end

    it "round-trips the remark block exactly" do
      expect(diagram.to_remark).to eq(diagram.raw)
      reparsed = described_class.from_remarks(
        schema_id: "set_theory_schema", remarks: [diagram.to_remark],
        base_dir: nil, known_schemas: known
      ).diagrams.first
      expect(reparsed.image).to eq(diagram.image)
      expect(reparsed.ordinals).to eq(diagram.ordinals)
      expect(reparsed.occurrences.map(&:target))
        .to eq(diagram.occurrences.map(&:target))
      expect(reparsed.has_anchor).to eq(diagram.has_anchor)
    end

    it "groups duplicate external targets in source order" do
      groups = diagram.occurrences_by_target
      expect(groups["express:classification_schema.class"].map(&:ordinal))
        .to eq([1, 2, 3])
      expect(
        groups["express:support_resource_schema.identifier"].map(&:ordinal),
      ).to eq([4, 5, 6, 7])
      expect(
        groups["express:support_resource_schema.label"].map(&:ordinal),
      ).to eq([8, 9, 10, 11])
      expect(groups["express:support_resource_schema.text"].map(&:ordinal))
        .to eq([12, 13])
      local = diagram.occurrences.find { |entry| entry.ordinal == 14 }
      expect(local).to have_attributes(
        kind: :definition, schema: "set_theory_schema",
        definition: "complement"
      )
    end

    it "reports unknown schemas relative to the known schema set" do
      partial = described_class.from_schema(
        schema, base_dir: nil, known_schemas: ["set_theory_schema"],
                repository: repo
      )
      codes = partial.diagnostics.map(&:code).tally
      expect(codes[:unknown_schema]).to eq(13)
      expect(partial.unknown_schemas.first.message)
        .to include("classification_schema")
      expect(plan.diagnostics.select { |d| d.code == :unknown_schema })
        .to be_empty
    end
  end

  describe "parsing variants and diagnostics" do
    it "handles plain blocks without [.svgmap]" do
      block = svgmap_block(anchor: "plain_expg1", image: "plain.svg",
                           svgmap: false)
      diagram = described_class.from_remarks(
        schema_id: "plain", remarks: [block], base_dir: nil,
      ).diagrams.first
      expect(diagram.has_svgmap).to be(false)
      expect(diagram.image).to eq("plain.svg")
      expect(diagram.occurrences).to eq([])
      expect(diagram.diagnostics.map(&:code)).to eq([:missing_svgmap])
      expect(diagram.to_remark).to eq(block)
    end

    it "synthesizes an anchor when the block carries none" do
      block = svgmap_block(anchor: nil, image: "noanchor.svg",
                           entries: ["<<express:sample.a>>; 1"])
      diagram = described_class.from_remarks(
        schema_id: "sample", remarks: [block], base_dir: nil,
        known_schemas: ["sample"]
      ).diagrams.first
      expect(diagram.has_anchor).to be(false)
      expect(diagram.anchor).to eq("sample_expg1")
      expect(diagram.to_remark).to eq(block)
      expect(diagram.to_remark).not_to include("[[")
    end

    it "handles blocks with zero and one ordinals" do
      empty = svgmap_block(anchor: "zero_expg1", image: "zero.svg",
                           entries: [])
      single = svgmap_block(anchor: "one_expg1", image: "one.svg",
                            entries: ["<<express:sample.a>>; 1"])
      plan = described_class.from_remarks(
        schema_id: "sample", remarks: [empty, single], base_dir: nil,
        known_schemas: ["sample"]
      )
      expect(plan.diagrams.first.diagnostics.map(&:code))
        .to eq([:empty_svgmap])
      expect(plan.diagrams.first.occurrences).to eq([])
      expect(plan.diagrams.last.diagnostics).to eq([])
      expect(plan.diagrams.last.numeric_ordinals).to eq([1])
    end

    it "reports non-contiguous and duplicate ordinals without dropping entries" do
      gap = svgmap_block(anchor: "gap_expg1", image: "gap.svg",
                         entries: [
                           "<<express:sample.a>>; 1",
                           "<<express:sample.b>>; 3",
                         ])
      duplicate = svgmap_block(anchor: "dup_expg1", image: "dup.svg",
                               entries: [
                                 "<<express:sample.a>>; 1",
                                 "<<express:sample.a>>; 1",
                                 "<<express:sample.b>>; 2",
                               ])
      plan = described_class.from_remarks(
        schema_id: "sample", remarks: [gap, duplicate], base_dir: nil,
        known_schemas: ["sample"]
      )
      gap_diagram, dup_diagram = plan.diagrams
      expect(gap_diagram.occurrences.map(&:ordinal)).to eq([1, 3])
      diagnostic = gap_diagram.diagnostics
        .find { |entry| entry.code == :non_contiguous_ordinals }
      expect(diagnostic.details).to include(missing: [2], extra: [3])
      dup_codes = dup_diagram.diagnostics.map(&:code)
      expect(dup_codes).to include(:duplicate_ordinal,
                                   :non_contiguous_ordinals)
      expect(dup_diagram.occurrences.length).to eq(3)
      expect(plan.non_contiguous.length).to eq(2)
      expect(plan.diagrams.map(&:to_remark))
        .to eq([gap, duplicate])
    end

    it "reports missing images when a base directory is supplied" do
      Dir.mktmpdir("expressg-plan") do |dir|
        File.write(File.join(dir, "present.svg"), "<svg/>")
        present = svgmap_block(anchor: "present_expg1",
                               image: "present.svg",
                               entries: ["<<express:sample.a>>; 1"])
        missing = svgmap_block(anchor: "missing_expg1",
                               image: "missing.svg",
                               entries: ["<<express:sample.a>>; 1"])
        plan = described_class.from_remarks(
          schema_id: "sample", remarks: [present, missing], base_dir: dir,
          known_schemas: ["sample"]
        )
        expect(plan.diagrams.first.diagnostics).to eq([])
        diagnostic = plan.missing_images.first
        expect(diagnostic).to have_attributes(schema_id: "sample",
                                              anchor: "missing_expg1")
        expect(diagnostic.details[:image]).to eq("missing.svg")
        expect(plan.missing_images.length).to eq(1)

        unchecked = described_class.from_remarks(
          schema_id: "sample", remarks: [missing], base_dir: nil,
          known_schemas: ["sample"]
        )
        expect(unchecked.missing_images).to eq([])
      end
    end

    it "reports unknown schemas case-insensitively" do
      block = svgmap_block(anchor: "sample_expg1", image: "sample.svg",
                           entries: [
                             "<<express:other.a>>; 1",
                             "<<express:sample.a>>; 2",
                           ])
      plan = described_class.from_remarks(
        schema_id: "sample", remarks: [block], base_dir: nil,
        known_schemas: ["SAMPLE"]
      )
      expect(plan.unknown_schemas.length).to eq(1)
      expect(plan.unknown_schemas.first.details[:schema]).to eq("other")
      known = described_class.from_remarks(
        schema_id: "sample", remarks: [block], base_dir: nil,
        known_schemas: ["sample", "other"]
      )
      expect(known.unknown_schemas).to eq([])
    end

    it "parses malformed targets without silent drops and round-trips " \
       "the legacy lines" do
      entries = [
        "<<express:sample.a>>; 1",
        "* <<express:Physical_unit_design_view_arm" \
        ">Connection_zone_in_design_view>; 25",
        "* <<express:Ap239_management_resource_information_arm." \
        "ap239_mri_classified_attribute_select>; 5",
        "* <<express:sample.b; 2>>",
      ]
      block = svgmap_block(anchor: "bad_expg1", image: "bad.svg",
                           entries: entries)
      diagram = described_class.from_remarks(
        schema_id: "sample", remarks: [block], base_dir: nil,
        known_schemas: ["sample", "sampl"]
      ).diagrams.first
      expect(diagram.occurrences.length).to eq(3)
      expect(diagram.occurrences.map(&:target)).to eq([
                                                        "express:sample.a",
                                                        "express:Physical_unit_design_view_arm" \
                                                        ">Connection_zone_in_design_view",
                                                        "express:Ap239_management_resource_information_arm." \
                                                        "ap239_mri_classified_attribute_select",
                                                      ])
      expect(diagram.occurrences.map(&:well_formed?))
        .to eq([true, false, false])
      expect(diagram.diagnostics.map(&:code).tally).to include(
        malformed_target: 2, malformed_svgmap_line: 1,
      )
      expect(diagram.unparsed_lines).to eq(["* <<express:sample.b; 2>>"])
      reparsed = described_class.from_remarks(
        schema_id: "sample", remarks: [diagram.to_remark],
        base_dir: nil, known_schemas: ["sample", "sampl"]
      ).diagrams.first
      expect(reparsed.occurrences.map(&:target))
        .to eq(diagram.occurrences.map(&:target))
      expect(reparsed.occurrences.map(&:ordinal_token))
        .to eq(diagram.occurrences.map(&:ordinal_token))
      expect(reparsed.unparsed_lines).to eq(diagram.unparsed_lines)
    end

    it "keeps legacy name-form ordinals and parses schema and diagram targets" do
      block = svgmap_block(
        anchor: "variants_expg1", image: "variants.svg",
        entries: [
          "<<express:sample.a>>; variant_name",
          "<<express:sample>>; 1",
          "<<sample_expg2>>; 2",
        ]
      )
      diagram = described_class.from_remarks(
        schema_id: "sample", remarks: [block], base_dir: nil,
        known_schemas: ["sample"]
      ).diagrams.first
      name_entry, schema_entry, anchor_entry = diagram.occurrences
      expect(name_entry).to have_attributes(
        ordinal: "variant_name", ordinal_token: "variant_name",
        kind: :definition, schema: "sample", definition: "a"
      )
      expect(name_entry.numeric?).to be(false)
      expect(schema_entry).to have_attributes(
        kind: :schema, schema: "sample", definition: nil,
      )
      expect(anchor_entry).to have_attributes(
        kind: :diagram, schema: "sample", anchor: "sample_expg2",
      )
      expect(diagram.non_numeric_ordinals).to eq(["variant_name"])
      expect(diagram.diagnostics).to eq([])
      expect(diagram.to_remark).to eq(block)
    end

    it "reads the schema remark items via from_schema" do
      repo = Expressir::Express::Parser.from_exp(<<~EXP)
        SCHEMA sample;
          (*"sample.__expressg"
          [[sample_expg1]]
          [.svgmap]
          ====
          image::sample.svg[]

          * <<express:sample.a>>; 1
          ====
          *)
          ENTITY a; END_ENTITY;
        END_SCHEMA;
      EXP
      schema = repo.schemas.first
      plan = described_class.from_schema(
        schema, base_dir: nil, known_schemas: ["sample"]
      )
      expect(plan.diagrams.length).to eq(1)
      expect(plan.diagrams.first.occurrences.map(&:target))
        .to eq(["express:sample.a"])
      expect(plan.diagnostics).to eq([])
    end
  end

  describe "automatic plan" do
    let(:schema) { parse_fixture("annex_j1").schemas.first }

    it "partitions definitions into deterministic pages by budget" do
      plan = described_class.auto(schema, max_nodes: 2)
      expect(plan.auto?).to be(true)
      expect(plan.pages.map(&:page_number)).to eq([1, 2, 3])
      expect(plan.pages.map(&:anchor)).to eq(
        %w[example_expg1 example_expg2 example_expg3],
      )
      keys = plan.pages.flat_map(&:definition_keys)
      expect(keys).to contain_exactly(
        "entity:person", "entity:female", "entity:male", "type:date",
        "type:hair_type", "sc:sc_person"
      )
      expect(keys.uniq.length).to eq(keys.length)
      repeat = described_class.auto(schema, max_nodes: 2)
      expect(repeat.pages.map(&:to_h)).to eq(plan.pages.map(&:to_h))
      expect(plan.max_nodes).to eq(2)
    end

    it "puts a connected component larger than the budget on chunks " \
       "so cross-page connectors are needed" do
      plan = described_class.auto(schema, max_nodes: 2)
      expect(plan.pages.map(&:kind)).to eq(%i[entity entity entity])
    end

    it "prepends a schema-level page when include_schema_level is set" do
      plan = described_class.auto(schema, max_nodes: 2,
                                          include_schema_level: true)
      first = plan.pages.first
      expect(first.kind).to eq(:schema)
      expect(first.page_number).to eq(1)
      expect(first.anchor).to eq("example_expg1")
      expect(first.schema_ids).to include("example")
      expect(first.definition_keys).to eq([])
      entity_pages = plan.pages.drop(1)
      expect(entity_pages.map(&:page_number)).to eq((2..4).to_a)
      keys = entity_pages.flat_map(&:definition_keys)
      expect(keys).to contain_exactly(
        "entity:person", "entity:female", "entity:male", "type:date",
        "type:hair_type", "sc:sc_person"
      )
    end
  end

  it "reproduces every iso-10303 __expressg block", :production_scale do
    root = ENV["ISO_10303_SCHEMAS"] ||
      "/Users/mulgogi/src/mn/iso-10303/schemas"
    skip "iso-10303 schemas checkout not available" unless Dir.exist?(root)

    files = Dir.glob(File.join(root, "**", "*.exp"))
    known = {}
    files.each do |path|
      File.read(path).scan(/^\s*SCHEMA\s+([A-Za-z_][A-Za-z0-9_]*)/i) do |match|
        known[match[0].downcase] = match[0]
      end
    end
    known_ids = known.values.uniq
    block_re = /\(\*"([^"]*__expressg)"(.*?)\*\)/m
    total = 0
    targets = 0
    plain = 0
    roundtrip_failures = []
    missing_images = 0
    non_contiguous = 0
    duplicate_ordinals = 0
    malformed = 0
    unknown = 0

    files.each do |path|
      text = File.read(path)
      text.scan(block_re) do |tag, body|
        schema_id = tag.split(".").first
        plan = described_class.from_remarks(
          schema_id: schema_id, remarks: [body.strip],
          base_dir: File.dirname(path), known_schemas: known_ids
        )
        plan.diagrams.each do |diagram|
          total += 1
          targets += diagram.occurrences.length
          plain += 1 unless diagram.has_svgmap
          reparsed = described_class.from_remarks(
            schema_id: schema_id, remarks: [diagram.to_remark],
            base_dir: nil, known_schemas: nil
          ).diagrams.first
          unless reparsed.image == diagram.image &&
              reparsed.ordinals == diagram.ordinals &&
              reparsed.occurrences.map(&:target) ==
                  diagram.occurrences.map(&:target)
            roundtrip_failures << [path, diagram.anchor]
          end
          codes = diagram.diagnostics.map(&:code)
          missing_images += 1 if codes.include?(:missing_image)
          non_contiguous += 1 if codes.include?(:non_contiguous_ordinals)
          duplicate_ordinals += 1 if codes.include?(:duplicate_ordinal)
          malformed += 1 if codes.include?(:malformed_target)
          unknown += 1 if codes.include?(:unknown_schema)
        end
      end
    end

    expect(total).to eq(3356)
    expect(targets).to eq(38_187)
    expect(plain).to eq(20)
    expect(roundtrip_failures).to eq([])
    expect(missing_images).to eq(4)
    expect(non_contiguous).to eq(40)
    expect(duplicate_ordinals).to eq(2)
    expect(malformed).to eq(4)
    expect(unknown).to eq(8)
  end
end
