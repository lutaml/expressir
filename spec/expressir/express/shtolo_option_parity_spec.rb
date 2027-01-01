# frozen_string_literal: true

require "spec_helper"
require "stringio"
require "tmpdir"

# eengine option parity for the SHTOLO flatten / expand surfaces
# (expressir#1087), pinned against the committed eengine fixtures and
# goldens so no oracle binary is required.
#
# Available eengine flatten artifacts:
#   * spec/fixtures/eeng/oracle-smoke-description-assignment-arm.flat
#     — eengine 5.0.20-Beta1 --flat -mode arm_shortform output (the
#       extenders: :none shape; `-typeof option set to 'no'`).
#   * spec/fixtures/eeng/oracle/description-assignment-arm-concatenated.exp
#     and description-assignment-mim-concatenated.exp — eengine
#     --concat_schema output.
#   * spec/fixtures/oracle/eengine/golden/manifest.json — the 5.1.0
#     oracle capture manifest (pretty/compare/patch/dot/validate); the
#     5.1.0 releases carry no separate --flat golden, so the option
#     parity below pins the 5.0.20 --flat smoke golden plus the
#     concatenated fixtures, which define the same eengine option
#     semantics.
RSpec.describe "eengine flatten option parity" do # rubocop:disable RSpec/DescribeClass
  def fixture(*parts)
    File.expand_path("../../fixtures/#{parts.join('/')}", __dir__)
  end

  def golden_none_schema
    text = File.read(fixture("eeng", "oracle-smoke-description-assignment-arm.flat"))
    # eengine prints an empty select list as `SELECT ( )`; the ISO
    # 10303-11 select_list production requires at least one item, so
    # normalize the oracle quirk before parsing.
    normalized = text.gsub(/SELECT\s*\(\s*\)/, "SELECT")
    Expressir::Express::Parser.from_exp(
      normalized, skip_references: true
    ).schemas.first
  end

  def concat_arm_repository
    Expressir::Express::Parser.from_file(
      fixture("eeng", "oracle", "description-assignment-arm-concatenated.exp"),
      skip_references: true,
    )
  end

  def flatten(root, repository, extenders: :all, typeof: false,
              longform_name: nil)
    Expressir::Express::Shtolo.new(
      root, repository,
      longform_name: longform_name || root.id,
      extenders: extenders,
      typeof: typeof,
      native: false
    ).flatten.schema
  end

  def eengine_mim_subset
    source = File.read(
      fixture("eeng", "oracle", "description-assignment-mim-concatenated.exp"),
    )
    blocks = %w[basic_attribute_schema support_resource_schema action_schema]
      .filter_map do |name|
        source[/^SCHEMA #{Regexp.escape(name)}\b.*?^END_SCHEMA;[^\n]*\n/m]
      end
    Expressir::Express::Parser.from_exp(
      blocks.join("\n"), skip_references: true
    )
  end

  describe "longform naming" do
    it "names the longform after the root schema, matching eengine --flat" do
      repo = concat_arm_repository
      root = repo.schemas.first
      golden = golden_none_schema

      aggregate_failures do
        expect(root.id).to eq("Description_assignment_arm")
        expect(golden.id).to eq(root.id)
        expect(flatten(root, repo).id).to eq(root.id)
        expect(flatten(root, repo, longform_name: "custom_lf").id)
          .to eq("custom_lf")
        expect(File.read(fixture("eeng", "notes", "00check.txt")))
          .to include("Form a longform: SCHEMA must be the same as the longform schema")
        # The eengine --concat_schema artifact and the --flat output
        # carry the same root schema id.
        expect(repo.schemas.first.version.value)
          .to include("iso standard 10303 part(1473)")
      end
    end
  end

  describe "--extenders none" do
    it "matches the eengine --flat default shape" do
      repo = concat_arm_repository
      root = repo.schemas.first
      golden = golden_none_schema
      longform = flatten(root, repo, extenders: :none)
      item = longform.types.find { |type| type.id == "description_item" }

      aggregate_failures do
        expect(item.underlying_type).to be_a(
          Expressir::Model::DataTypes::Select,
        )
        expect(item.underlying_type.items).to be_empty
        expect(item.underlying_type.extensible).to be(true)
        expect(item.underlying_type.generic_entity).to be(true)
        expect(
          Expressir::Express::Equivalence.new(
            repo, golden,
            root: root,
            extenders: :none,
            ignore_remarks: true
          ).check,
        ).to be_equivalent
        golden_item = golden.types.find { |type| type.id == "description_item" }
        expect(golden_item.underlying_type.items).to be_empty
      end
    end

    it "leaves eengine MIM extensible selects as declared" do
      repo = eengine_mim_subset
      root = repo.schemas.find { |schema| schema.id == "action_schema" }
      longform = flatten(root, repo, extenders: :none,
                                     longform_name: "action_lf")
      base = longform.types.find { |type| type.id == "description_attribute_select" }
      ext = longform.types.find do |type|
        type.id == "as_description_attribute_select"
      end

      aggregate_failures do
        expect(base.underlying_type.extensible).to be(true)
        expect(base.underlying_type.generic_entity).to be(true)
        expect(base.underlying_type.items).to be_empty
        expect(ext.underlying_type.based_on.id)
          .to eq("description_attribute_select")
        expect(ext.underlying_type.items.map(&:id))
          .to eq(["action_request_solution"])
        expect(
          Expressir::Express::Equivalence.new(
            repo, longform, root: root, extenders: :none
          ).check,
        ).to be_equivalent
      end
    end
  end

  describe "--extenders all" do
    it "folds the closure's entities into an empty generic-entity select" do
      repo = concat_arm_repository
      root = repo.schemas.first
      longform = flatten(root, repo, extenders: :all)
      item = longform.types.find { |type| type.id == "description_item" }

      aggregate_failures do
        expect(item.underlying_type.items.map(&:id)).to contain_exactly(
          "Description_text",
          "Description_text_assignment",
          "Description_text_assignment_relationship",
        )
        expect(item.underlying_type.extensible).to be(true)
        expect(item.underlying_type.generic_entity).to be(true)
        expect(
          Expressir::Express::Equivalence.new(
            repo, longform, root: root, extenders: :all, ignore_remarks: true
          ).check,
        ).to be_equivalent
        # The eengine default (--extenders none shape) leaves the select
        # empty; checking it as an :all longform must report the delta.
        golden = golden_none_schema
        mismatch = Expressir::Express::Equivalence.new(
          repo, golden, root: root, extenders: :all, ignore_remarks: true
        ).check
        expect(mismatch).not_to be_equivalent
        expect(mismatch.differences.map(&:kind)).to include(:type_difference)
      end
    end

    it "folds an eengine MIM extensible select chain into the full domain" do
      repo = eengine_mim_subset
      root = repo.schemas.find { |schema| schema.id == "action_schema" }
      longform = flatten(root, repo, extenders: :all,
                                     longform_name: "action_lf")
      base = longform.types.find { |type| type.id == "description_attribute_select" }
      ext = longform.types.find do |type|
        type.id == "as_description_attribute_select"
      end

      aggregate_failures do
        base_items = base.underlying_type.items.map(&:id)
        expect(base_items).to include(
          "action",
          "action_directive",
          "action_request_solution",
        )
        expect(base.underlying_type.extensible).to be(true)
        expect(ext.underlying_type.based_on).to be_nil
        ext_items = ext.underlying_type.items.map(&:id)
        expect(ext_items).to include(
          "action",
          "action_request_solution",
        )
        expect(ext.underlying_type.extensible).to be_falsey
        expect(
          Expressir::Express::Equivalence.new(
            repo, longform, root: root, extenders: :all
          ).check,
        ).to be_equivalent
      end
    end
  end

  describe "--typeof" do
    it "matches the eengine -typeof option off shape and emits TYPEOF when on" do
      golden_text = File.read(
        fixture("eeng", "oracle-smoke-description-assignment-arm.flat"),
      )
      repo = concat_arm_repository
      root = repo.schemas.first
      plain = flatten(root, repo, extenders: :all)
      typed = flatten(root, repo, extenders: :all, typeof: true)

      aggregate_failures do
        # eengine records the option state per entity when off.
        expect(golden_text.scan("-- -typeof option set to 'no'").size)
          .to eq(3)
        expect(golden_text).not_to include("TYPEOF =>")
        expect(plain.entities.flat_map { |entity| Array(entity.remarks) })
          .to all(satisfy { |remark| !remark.start_with?("TYPEOF") })

        expect(typed.entities.size).to eq(3)
        typed.entities.each do |entity|
          typeof = Array(entity.remarks).find do |remark|
            remark.start_with?("TYPEOF =>")
          end
          expect(typeof).not_to be_nil
          expect(typeof).to include(
            "'DESCRIPTION_ASSIGNMENT_ARM.#{entity.id.upcase}'",
          )
        end
        text_entity = typed.entities.find { |entity| entity.id == "Description_text" }
        expect(text_entity.remarks.first).to eq(
          "TYPEOF => ('DESCRIPTION_ASSIGNMENT_ARM.DESCRIPTION_TEXT', " \
          "'DESCRIPTION_ASSIGNMENT_ARM.DESCRIPTION_ITEM')",
        )
        expect(
          Expressir::Express::Equivalence.new(
            repo, typed, root: root, extenders: :all, typeof: true,
                         ignore_remarks: false
          ).check,
        ).to be_equivalent
        expect(
          Expressir::Express::Equivalence.new(
            repo, flattened_reparse(typed), root: root, extenders: :all,
                                            typeof: true
          ).check,
        ).to be_equivalent
      end
    end
  end

  def flattened_reparse(schema)
    Expressir::Express::Parser.from_exp(
      Expressir::Express::Formatter.format(schema), skip_references: true
    ).schemas.first
  end

  describe "compare-concatenated behaviour" do
    it "expands the eengine concatenated ARM artifact with the same section body" do
      oracle = File.read(
        fixture("eeng", "oracle",
                "description-assignment-arm-concatenated.exp"),
      )
      separator = /^-- [A-Za-z_0-9]+ \(.*\)\n--\n/
      oracle_sections = oracle.split(separator).drop(1)

      Dir.mktmpdir("concat-parity-") do |dir|
        source_path = File.join(dir, "description_assignment_arm.exp")
        File.write(source_path, oracle_sections.first)
        repo = Expressir::Express::Parser.from_file(
          source_path, skip_references: true
        )
        root = repo.schemas.first
        schemas = Expressir::Express::Concatenator.closure(root, repo)
        io = StringIO.new(+"")
        Expressir::Express::Concatenator.write(io, schemas)
        our_sections = io.string.split(separator).drop(1)

        aggregate_failures do
          expect(schemas.map(&:id)).to eq(["Description_assignment_arm"])
          expect(our_sections.size).to eq(oracle_sections.size)
          # The writer appends spacing around sections; bodies match
          # modulo trailing newlines.
          expect(our_sections.first.rstrip).to eq(
            oracle_sections.first.rstrip,
          )
        end
      end
    end

    it "checks a concatenated shortform against the eengine flat golden" do
      repo = concat_arm_repository
      root = repo.schemas.first
      golden = golden_none_schema

      aggregate_failures do
        equivalent = Expressir::Express::Equivalence.new(
          repo, golden, root: root, extenders: :none, ignore_remarks: true
        ).check
        expect(equivalent).to be_equivalent

        mutated = Expressir::Express::Parser.from_exp(
          File.read(fixture("eeng",
                            "oracle-smoke-description-assignment-arm.flat"))
            .gsub(/SELECT\s*\(\s*\)/, "SELECT")
            .sub("ENTITY Description_text;", "ENTITY Description_text_renamed;"),
          skip_references: true,
        ).schemas.first
        mismatch = Expressir::Express::Equivalence.new(
          repo, mutated, root: root, extenders: :none, ignore_remarks: true
        ).check
        expect(mismatch).not_to be_equivalent
        expect(mismatch.differences.map(&:kind))
          .to include(:missing_declaration, :unexpected_declaration)
      end
    end
  end
end
