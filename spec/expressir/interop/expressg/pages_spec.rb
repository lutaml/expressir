# frozen_string_literal: true

require "spec_helper"
require "tmpdir"

RSpec.describe Expressir::Interop::Expressg::Pages do
  def parse_fixture(name)
    path = File.expand_path(
      "../../../fixtures/expressg/#{name}.exp", __dir__
    )
    Expressir::Express::Parser.from_file(path)
  end

  def linked_nodes(document)
    document["graph"]["children"].select { |node| node.dig("link", "href") }
  end

  def node_label(node)
    node["content"].first["text"]
  end

  def page_number_of(document)
    document["graph"]["id"][/-page-(\d+)\z/, 1].to_i
  end

  let(:known_set_theory) do
    %w[set_theory_schema classification_schema support_resource_schema]
  end

  describe "explicit __expressg plan" do
    let(:repo) { parse_fixture("set_theory_schema") }
    let(:schema) { repo.schemas.first }
    let(:plan) do
      Expressir::Interop::Expressg::PagePlan.from_schema(
        schema, base_dir: nil, known_schemas: known_set_theory,
                repository: repo
      )
    end
    let(:documents) do
      described_class.new(schema, plan: plan, repository: repo).export
    end
    let(:document) { documents.first }

    it "emits one valid DIM 0.2 document per diagram block" do
      expect(documents.length).to eq(1)
      expect(Expressir::Interop::Expressg::Dim.errors(document)).to be_empty
      expect(document["title"]).to eq(
        "Complete entity level diagram of set_theory_schema (Page 1 of 1)",
      )
      expect(document["description"]).to include("set_theory_schema_expg1")
      expect(document["graph"]["id"]).to eq(
        "schema-set_theory_schema-page-1",
      )
    end

    it "wraps each listed ordinal in an occurrence of its listed target" do
      occurrence_by_ordinal = plan.diagrams.first.occurrences
        .to_h { |occurrence| [occurrence.ordinal_token, occurrence] }
      linked = linked_nodes(document)
      expect(linked.map { |node| node.dig("link", "href") }.sort_by(&:to_i))
        .to eq(occurrence_by_ordinal.keys.sort_by(&:to_i))

      linked.each do |node|
        occurrence = occurrence_by_ordinal.fetch(node.dig("link", "href"))
        expected = if occurrence.schema.casecmp?(schema.id)
                     occurrence.definition
                   else
                     "#{occurrence.schema}.#{occurrence.definition}"
                   end
        expect(node_label(node)).to eq(expected)
        prefix = if occurrence.schema.casecmp?(schema.id)
                   "entity-#{occurrence.definition}"
                 else
                   "xref-#{occurrence.schema}.#{occurrence.definition}"
                 end
        expect(node["id"]).to start_with(prefix)
      end
    end

    it "creates one symbol instance per duplicate listed target" do
      expect(linked_nodes(document).length).to eq(21)
      by_label = linked_nodes(document).group_by { |node| node_label(node) }
      expect(by_label["classification_schema.class"].map do |node|
        node.dig("link", "href")
      end).to eq(%w[1 2 3])
      expect(by_label["support_resource_schema.identifier"].map do |node|
        node.dig("link", "href")
      end).to eq(%w[4 5 6 7])
      expect(by_label["support_resource_schema.label"].map do |node|
        node.dig("link", "href")
      end).to eq(%w[8 9 10 11])
      expect(by_label["support_resource_schema.text"].map do |node|
        node.dig("link", "href")
      end).to eq(%w[12 13])
    end

    it "distributes relationship lines across duplicate symbol instances" do
      linked_by_label = linked_nodes(document).group_by { |node| node_label(node) }
      targets = document["graph"]["edges"].flat_map { |edge| edge["targets"] }
      %w[
        classification_schema.class support_resource_schema.identifier
        support_resource_schema.label support_resource_schema.text
      ].each do |label|
        instance_ids = linked_by_label.fetch(label).map { |node| node["id"] }
        expect(instance_ids.length).to be > 1
        instance_ids.each do |id|
          expect(targets).to include(id)
        end
      end
      expect(document["graph"]["edges"].length).to eq(37)
    end

    it "is deterministic for the same schema and plan" do
      first = described_class.new(schema, plan: plan, repository: repo).export_json
      second = described_class.new(schema, plan: plan, repository: repo).export_json
      expect(second).to eq(first)
    end
  end

  describe "schema-level pages from remarks" do
    let(:repo) do
      Expressir::Express::Parser.from_exp(<<~EXP)
        SCHEMA lib;
          ENTITY widget; END_ENTITY;
          ENTITY gadget; END_ENTITY;
        END_SCHEMA;
        SCHEMA app;
          USE FROM lib (widget AS w);
          REFERENCE FROM lib (gadget);
          (*"app.__expressg"
          [[app_expg1]]
          [.svgmap]
          ====
          image::appexpg1.svg[]

          * <<express:app>>; 1
          * <<express:lib>>; 2
          * <<express:lib>>; 3
          ====
          *)
        END_SCHEMA;
      EXP
    end
    let(:schema) { repo.schemas.find { |entry| entry.id == "app" } }
    let(:plan) do
      Expressir::Interop::Expressg::PagePlan.from_schema(
        schema, base_dir: nil, known_schemas: repo.schemas.map(&:id),
                repository: repo
      )
    end
    let(:document) do
      described_class.new(schema, plan: plan, repository: repo).export.first
    end

    it "emits the schema-level diagram with hotspot links on schema symbols" do
      expect(Expressir::Interop::Expressg::Dim.errors(document)).to be_empty
      expect(document["title"]).to eq(
        "Complete schema level diagram of app (Page 1 of 1)",
      )
      nodes = document["graph"]["children"]
      expect(nodes.map { |node| node["id"] }).to eq(
        %w[schema-app schema-lib schema-lib-occ2],
      )
      expect(nodes.map { |node| node.dig("link", "href") }).to eq(%w[1 2 3])
      expect(nodes).to all(include("divider" => true, "shape" => "rect"))
      edges = document["graph"]["edges"]
      expect(edges.map { |edge| [edge["line"], edge["targets"]] }).to eq([
                                                                           ["solid", ["schema-lib"]],
                                                                           ["dashed", ["schema-lib-occ2"]],
                                                                         ])
      expect(edges.first["labels"].map { |label| label["text"] })
        .to eq(["widget > w"])
      expect(edges.last["labels"].map { |label| label["text"] })
        .to eq(["gadget"])
    end
  end

  describe "automatic pagination" do
    let(:schema) { parse_fixture("annex_j1").schemas.first }
    let(:plan) do
      Expressir::Interop::Expressg::PagePlan.auto(schema, max_nodes: 2)
    end
    let(:documents) { described_class.new(schema, plan: plan).export }
    let(:documents_by_page) do
      documents.to_h { |document| [page_number_of(document), document] }
    end

    def connector_kind(node)
      return nil unless node["shape"] == "rounded"

      text = node_label(node)
      return :target if text.match?(/\A\d+,\d+ \([\d,]+\)\z/)
      return :origin if text.match?(/\A\d+,\d+ \S.*\z/)

      nil
    end

    it "places every entity, type and subtype constraint exactly once" do
      definition_ids = documents.flat_map do |document|
        document["graph"]["children"].filter_map do |node|
          id = node["id"]
          id if id.match?(/\A(entity|type|sc)-/)
        end
      end
      expect(definition_ids).to contain_exactly(
        "entity-person", "entity-female", "entity-male", "type-date",
        "type-hair_type", "sc-sc_person"
      )
      expect(definition_ids.uniq.length).to eq(definition_ids.length)
      expect(documents.map { |document| document.dig("graph", "id") })
        .to eq(%w[schema-example-page-1 schema-example-page-2 schema-example-page-3])
      expect(documents.map { |document| document["title"] }).to eq([
                                                                     "Complete entity level diagram of example (Page 1 of 3)",
                                                                     "Complete entity level diagram of example (Page 2 of 3)",
                                                                     "Complete entity level diagram of example (Page 3 of 3)",
                                                                   ])
      documents.each do |document|
        expect(Expressir::Interop::Expressg::Dim.errors(document)).to be_empty
      end
    end

    it "emits consistent bidirectional page connectors" do
      origins = {}
      targets = {}
      documents_by_page.each do |page, document|
        document["graph"]["children"].each do |node|
          case connector_kind(node)
          when :origin
            match = node_label(node).match(/\A(\d+),(\d+) (.+)\z/)
            origins[[page, node["id"]]] = {
              target_page: match[1].to_i, ref: match[2],
              name: match[3], document: document, node: node
            }
          when :target
            match = node_label(node).match(/\A(\d+),(\d+) \(([\d,]+)\)\z/)
            targets[[page, node["id"]]] = {
              page: match[1].to_i, ref: match[2],
              origins: match[3].split(",").map(&:to_i),
              document: document, node: node
            }
          end
        end
      end
      expect(origins).not_to be_empty
      expect(targets).not_to be_empty

      origins.each_value do |origin|
        expect(origin[:target_page]).not_to eq(
          page_number_of(origin[:document]),
        )
        target_document = documents_by_page.fetch(origin[:target_page])
        target = targets.values.find do |entry|
          entry[:document].equal?(target_document) &&
            entry[:ref] == origin[:ref] &&
            entry[:page] == origin[:target_page]
        end
        expect(target).not_to be_nil
        expect(target[:origins]).to include(page_number_of(origin[:document]))
        expect(origin[:name]).not_to be_empty
        origin_edges = origin[:document]["graph"]["edges"]
          .select { |edge| edge["targets"] == [origin[:node]["id"]] }
        expect(origin_edges).not_to be_empty
        attach_edges = target_document["graph"]["edges"]
          .select { |edge| edge["sources"] == [target[:node]["id"]] }
        expect(attach_edges.length).to eq(1)
        attach = attach_edges.first
        attached = target_document["graph"]["children"]
          .find { |node| node["id"] == attach["targets"].first }
        expect(node_label(attached)).to eq(origin[:name])
        expect(attach["ends"]).to eq("target" => "open-circle")
      end

      targets.each_value do |target|
        target[:origins].each do |origin_page|
          expect(origins.values.any? do |origin|
            page_number_of(origin[:document]) == origin_page &&
              origin[:target_page] == target[:page] &&
              origin[:ref] == target[:ref]
          end).to be(true)
        end
      end
    end

    it "is deterministic: same schema and plan yield byte-identical DIM" do
      first = described_class.new(schema, plan: plan).export_json
      second_plan = Expressir::Interop::Expressg::PagePlan.auto(
        schema, max_nodes: 2
      )
      second = described_class.new(schema, plan: second_plan).export_json
      expect(second).to eq(first)
    end

    it "prepends a schema-level page when requested" do
      plan = Expressir::Interop::Expressg::PagePlan.auto(
        schema, max_nodes: 3, include_schema_level: true
      )
      documents = described_class.new(schema, plan: plan).export
      first = documents.first
      expect(first["title"]).to eq(
        "Complete schema level diagram of example (Page 1 of 1)",
      )
      expect(first["graph"]["children"].first).to include(
        "id" => "schema-example", "divider" => true,
      )
      expect(Expressir::Interop::Expressg::Dim.errors(first)).to be_empty
      entity_documents = documents.drop(1)
      expect(entity_documents).not_to be_empty
      expect(entity_documents.first["title"]).to eq(
        "Complete entity level diagram of example (Page 1 of #{entity_documents.length})",
      )
      definition_ids = entity_documents.flat_map do |document|
        document["graph"]["children"].filter_map do |node|
          node["id"] if node["id"].match?(/\A(entity|type|sc)-/)
        end
      end
      expect(definition_ids.sort).to eq(
        %w[
          entity-female entity-male entity-person sc-sc_person type-date
          type-hair_type
        ],
      )
      entity_documents.each do |document|
        expect(Expressir::Interop::Expressg::Dim.errors(document)).to be_empty
      end
    end
  end

  describe "duplicate local targets in a page plan" do
    let(:repo) do
      Expressir::Express::Parser.from_exp(<<~EXP)
        SCHEMA sample;
        ENTITY a; END_ENTITY;
        ENTITY b;
          attr : a;
        END_ENTITY;
        (*"sample.__expressg"
        [[sample_expg1]]
        [.svgmap]
        ====
        image::sample.svg[]

        * <<express:sample.a>>; 1
        * <<express:sample.a>>; 2
        * <<express:sample.b>>; 3
        ====
        *)
        END_SCHEMA;
      EXP
    end
    let(:schema) { repo.schemas.first }
    let(:plan) do
      Expressir::Interop::Expressg::PagePlan.from_schema(
        schema, base_dir: nil, known_schemas: ["sample"],
                repository: repo
      )
    end
    let(:document) do
      described_class.new(schema, plan: plan, repository: repo).export.first
    end

    it "creates one linked symbol occurrence per listed ordinal, local " \
       "and external sharing the same rule" do
      expect(Expressir::Interop::Expressg::Dim.errors(document)).to be_empty
      linked = linked_nodes(document)
      expect(linked.map { |node| [node["id"], node.dig("link", "href")] })
        .to eq([
                 ["entity-a", "1"],
                 ["entity-a-occ2", "2"],
                 ["entity-b", "3"],
               ])
      edge = document["graph"]["edges"].find do |entry|
        entry["id"] == "attr-b-attr"
      end
      expect(edge["targets"]).to eq(["entity-a"])
    end
  end

  describe "anchor page references in remarks" do
    let(:repo) do
      Expressir::Express::Parser.from_exp(<<~EXP)
        SCHEMA app;
        ENTITY a; END_ENTITY;
        ENTITY b; END_ENTITY;
        (*"app.__expressg"
        [[app_expg1]]
        [.svgmap]
        ====
        image::a.svg[]

        * <<express:app.a>>; 1
        * <<app_expg2>>; 2
        ====
        *)
        (*"app.__expressg"
        [[app_expg2]]
        [.svgmap]
        ====
        image::b.svg[]

        * <<express:app.b>>; 1
        * <<app_expg1>>; 2
        ====
        *)
        END_SCHEMA;
      EXP
    end
    let(:schema) { repo.schemas.first }
    let(:plan) do
      Expressir::Interop::Expressg::PagePlan.from_schema(
        schema, base_dir: nil, known_schemas: ["app"], repository: repo
      )
    end
    let(:documents) do
      described_class.new(schema, plan: plan, repository: repo).export
    end

    it "emits rounded page connector nodes carrying the hotspot link" do
      expect(documents.length).to eq(2)
      documents.each do |document|
        expect(Expressir::Interop::Expressg::Dim.errors(document)).to be_empty
      end
      first = documents.first
      anchor = first["graph"]["children"]
        .find { |node| node.dig("link", "href") == "2" }
      expect(anchor).to include("shape" => "rounded")
      expect(node_label(anchor)).to eq("2, 2")
      expect(first["graph"]["children"]
        .find { |node| node.dig("link", "href") == "1" }["id"])
        .to eq("entity-a")
      second = documents.last
      expect(second["graph"]["children"]
        .find { |node| node.dig("link", "href") == "2" }["id"])
        .to eq("pageref-app_expg1")
      expect(node_label(second["graph"]["children"]
        .find { |node| node["id"] == "pageref-app_expg1" })).to eq("2, 2 (1)")
      expect(second["graph"]["children"]
        .find { |node| node.dig("link", "href") == "1" }["id"])
        .to eq("entity-b")
    end
  end

  describe "default plan selection" do
    let(:schema) { parse_fixture("annex_j1").schemas.first }

    it "uses automatic pagination when the schema has no __expressg remarks" do
      auto = Expressir::Interop::Expressg::PagePlan.auto(
        schema, max_nodes: 2
      )
      expected = described_class.new(schema, plan: auto).export_json
      actual = described_class.new(schema, max_nodes: 2).export_json
      expect(actual).to eq(expected)
    end
  end
end
