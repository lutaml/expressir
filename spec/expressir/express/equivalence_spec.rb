# frozen_string_literal: true

require "spec_helper"
require "tmpdir"

RSpec.describe Expressir::Express::Equivalence do
  def parse_repository(sources)
    Dir.mktmpdir("equivalence-src-") do |dir|
      paths = sources.map do |name, source|
        path = File.join(dir, "#{name}.exp")
        File.write(path, source)
        path
      end
      Expressir::Express::Parser.from_files(paths, skip_references: true)
    end
  end

  def schema_of(repository, id)
    repository.schemas.find { |schema| schema.id.casecmp?(id) }
  end

  def flatten(root, repository, extenders: :all, prune: true,
              typeof: false, longform_name: nil)
    Expressir::Express::Shtolo.new(
      root, repository,
      longform_name: longform_name || "#{root.id}_lf",
      extenders: extenders,
      prune: prune,
      typeof: typeof,
      native: false
    ).flatten.schema
  end

  def reparse(schema)
    Expressir::Express::Parser.from_exp(
      Expressir::Express::Formatter.format(schema), skip_references: true
    ).schemas.first
  end

  def check(repository, longform, root:, **options)
    described_class.new(repository, longform, root: root, **options).check
  end

  let(:sources) do
    {
      "support" => <<~EXP,
        SCHEMA support;
        CONSTANT
          max_len : INTEGER := 10;
        END_CONSTANT;
        TYPE colour = EXTENSIBLE ENUMERATION OF (red, green);
        END_TYPE;
        TYPE colour_ext = ENUMERATION BASED_ON colour WITH (blue);
        END_TYPE;
        TYPE label = STRING;
        END_TYPE;
        ENTITY base_thing;
          x : INTEGER;
        END_ENTITY;
        ENTITY other_thing;
          y : STRING;
        END_ENTITY;
        TYPE pick = EXTENSIBLE SELECT (base_thing);
        END_TYPE;
        TYPE pick_ext = EXTENSIBLE SELECT BASED_ON pick WITH (other_thing);
        END_TYPE;
        FUNCTION helper(n : INTEGER) : INTEGER;
          RETURN (n + 1);
        END_FUNCTION;
        END_SCHEMA;
      EXP
      "root" => <<~EXP,
        SCHEMA root;
        USE FROM support (base_thing, other_thing AS other);
        REFERENCE FROM support (label AS ident, max_len, helper, colour);
        ENTITY child SUBTYPE OF (base_thing);
          name : ident;
          colouring : colour;
          peer : other;
        DERIVE
          doubled : INTEGER := helper(1);
        WHERE
          wr1 : LENGTH(name) <= max_len;
          wr2 : 'ROOT.CHILD' IN TYPEOF(SELF);
        END_ENTITY;
        SUBTYPE_CONSTRAINT thing_sc FOR base_thing;
          ABSTRACT SUPERTYPE;
          TOTAL_OVER (base_thing, child);
          ONEOF (child);
        END_SUBTYPE_CONSTRAINT;
        RULE r FOR (child);
          WHERE ok : helper(1) > 0;
        END_RULE;
        END_SCHEMA;
      EXP
    }
  end

  let(:repository) { parse_repository(sources) }
  let(:root) { schema_of(repository, "root") }
  let(:longform) { flatten(root, repository) }

  describe "equivalent schemas" do
    it "accepts a short-form closure and its flattened longform" do
      result = check(repository, longform, root: root)

      aggregate_failures do
        expect(result).to be_equivalent
        expect(result.differences).to be_empty
        expect(result.root).to eq("root")
        expect(result.longform_name).to eq("root_lf")
        expect(result.report).to include("Equivalent: short-form root matches longform root_lf")
        expect(result.to_h).to include(
          "equivalent" => true,
          "root" => "root",
          "longform_name" => "root_lf",
          "differences" => [],
        )
      end
    end

    it "accepts the longform reparsed from formatted text and an ExpFile" do
      text = Expressir::Express::Formatter.format(longform)
      reparsed = Expressir::Express::Parser.from_exp(
        text, skip_references: true
      )
      result = check(repository, reparsed, root: root)
      expect(result).to be_equivalent
    end

    it "is independent of declaration, select-item and rule ordering and formatting" do
      mutated = reparse(longform)
      mutated.entities = mutated.entities.reverse
      mutated.types = mutated.types.reverse
      mutated.rules = mutated.rules.reverse
      mutated.functions = mutated.functions.reverse
      mutated.types.each do |type|
        select = type.underlying_type
        next unless select.is_a?(Expressir::Model::DataTypes::Select)
        next if Array(select.items).size < 2

        select.items = select.items.reverse
      end
      mutated.entities.each do |entity|
        entity.subtype_of = entity.subtype_of.reverse if entity.subtype_of.size > 1
        entity.where_rules = entity.where_rules.reverse if entity.where_rules.size > 1
      end
      noisy = "(* header noise *)\n\n#{Expressir::Express::Formatter.format(mutated)}\n\n"
      reparsed = Expressir::Express::Parser.from_exp(
        noisy, skip_references: true
      ).schemas.first

      expect(check(repository, mutated, root: root)).to be_equivalent
      expect(check(repository, reparsed, root: root)).to be_equivalent
    end
  end

  describe "difference reporting" do
    it "reports missing, unexpected and re-kinded declarations with clause context" do
      mutated = reparse(longform)
      child = mutated.entities.find { |entity| entity.id == "child" }
      mutated.entities = mutated.entities.reject { |entity| entity.equal?(child) }
      mutated.entities = mutated.entities + [
        Expressir::Model::Declarations::Entity.new(
          id: "ghost_entity",
          attributes: [
            Expressir::Model::Declarations::Attribute.new(
              id: "z", type: Expressir::Model::DataTypes::Integer.new,
            ),
          ],
        ),
      ]
      result = check(repository, mutated, root: root)

      aggregate_failures do
        expect(result).not_to be_equivalent
        missing = result.differences.find { |diff| diff.kind == :missing_declaration }
        expect(missing).not_to be_nil
        expect(missing.path).to eq("root_lf.child")
        expect(missing.clause).to include("Annex G.1.1")
        expect(missing.message).to include("missing entity 'child'")
        expect(missing.to_h.keys).to include("kind", "path", "clause",
                                             "message", "expected", "actual")
        unexpected = result.differences.find do |diff|
          diff.kind == :unexpected_declaration
        end
        expect(unexpected).not_to be_nil
        expect(unexpected.path).to eq("root_lf.ghost_entity")
        expect(unexpected.message).to include("unexpected entity 'ghost_entity'")
        expect(result.report).to include("[missing_declaration]")
        expect(result.report).to include("Annex G.1.1")
      end
    end

    it "reports a declaration kind change" do
      mutated = reparse(longform)
      child = mutated.entities.find { |entity| entity.id == "child" }
      mutated.entities = mutated.entities.reject { |entity| entity.equal?(child) }
      mutated.types = mutated.types + [
        Expressir::Model::Declarations::Type.new(
          id: "child",
          underlying_type: Expressir::Model::DataTypes::String.new,
        ),
      ]
      result = check(repository, mutated, root: root)
      difference = result.differences.find do |diff|
        diff.kind == :declaration_kind_difference
      end

      aggregate_failures do
        expect(difference).not_to be_nil
        expect(difference.path).to eq("root_lf.child")
        expect(difference.message).to include("expected entity, got type")
        expect(difference.clause).to include("9.3")
      end
    end

    it "reports inheritance and subtype-constraint differences" do
      mutated = reparse(longform)
      child = mutated.entities.find { |entity| entity.id == "child" }
      child.subtype_of = []
      result = check(repository, mutated, root: root)
      inheritance = result.differences.find do |diff|
        diff.kind == :inheritance_difference
      end

      aggregate_failures do
        expect(inheritance).not_to be_nil
        expect(inheritance.path).to include("child.subtype_of")
        expect(inheritance.clause).to include("9.2.1")
        expect(inheritance.clause).to include("Annex G.2.5")
      end

      constraint_mut = reparse(longform)
      base = constraint_mut.entities.find { |entity| entity.id == "base_thing" }
      base.abstract = nil
      base.supertype_expression = nil
      rule = constraint_mut.rules.find { |candidate| candidate.id == "total_over_thing_sc" }
      expect(rule).not_to be_nil
      constraint_mut.rules = constraint_mut.rules.reject { |candidate| candidate.equal?(rule) }
      constraint_result = check(repository, constraint_mut, root: root)

      aggregate_failures do
        expect(constraint_result.differences.map(&:kind)).to include(
          :inheritance_difference,
          :missing_declaration,
        )
        missing_rule = constraint_result.differences.find do |diff|
          diff.kind == :missing_declaration
        end
        expect(missing_rule.path).to eq("root_lf.total_over_thing_sc")
      end
    end

    it "reports attribute, constant and function differences" do
      attribute_mut = reparse(longform)
      child = attribute_mut.entities.find { |entity| entity.id == "child" }
      child.attributes.first.type = Expressir::Model::DataTypes::Integer.new
      attribute_result = check(repository, attribute_mut, root: root)
      attribute_diff = attribute_result.differences.find do |diff|
        diff.kind == :attribute_difference
      end

      aggregate_failures do
        expect(attribute_diff).not_to be_nil
        expect(attribute_diff.path).to include("child.attributes")
        expect(attribute_diff.clause).to include("9.2.1.4")
        expect(attribute_diff.expected).to eq("label")
        expect(attribute_diff.actual).to eq(
          "_class" => "Expressir::Model::DataTypes::Integer",
        )
      end

      constant_mut = reparse(longform)
      constant = constant_mut.constants.find { |item| item.id == "max_len" }
      constant.expression = Expressir::Model::Literals::Integer.new(value: 99)
      constant_result = check(repository, constant_mut, root: root)
      constant_diff = constant_result.differences.find do |diff|
        diff.kind == :constant_difference
      end
      aggregate_failures do
        expect(constant_diff).not_to be_nil
        expect(constant_diff.path).to include("max_len")
        expect(constant_diff.clause).to include("9.4")
      end

      function_mut = reparse(longform)
      helper = function_mut.functions.find { |item| item.id == "helper" }
      helper.parameters.first.type = Expressir::Model::DataTypes::String.new
      function_result = check(repository, function_mut, root: root)
      function_diff = function_result.differences.find do |diff|
        diff.kind == :function_difference
      end
      aggregate_failures do
        expect(function_diff).not_to be_nil
        expect(function_diff.path).to include("helper.parameters")
        expect(function_diff.clause).to include("9.5.1")
      end
    end

    it "reports rule differences" do
      mutated = reparse(longform)
      rule = mutated.rules.find { |item| item.id == "r" }
      rule.where_rules.first.id = "changed_label"
      result = check(repository, mutated, root: root)
      difference = result.differences.find { |diff| diff.kind == :rule_difference }

      aggregate_failures do
        expect(difference).not_to be_nil
        expect(difference.path).to include("r.where_rules")
        expect(difference.clause).to include("9.6")
        expect(difference.clause).to include("Annex G.2.5")
      end
    end

    it "reports qualified-string differences" do
      mutated = reparse(longform)
      child = mutated.entities.find { |entity| entity.id == "child" }
      where = child.where_rules.find { |item| item.id == "wr2" }
      replace_string_literal(where.expression, "OTHER.CHILD")
      result = check(repository, mutated, root: root)
      difference = result.differences.find do |diff|
        diff.kind == :rule_difference && diff.expected == "root_lf.child"
      end

      aggregate_failures do
        expect(difference).not_to be_nil
        expect(difference.expected).to eq("root_lf.child")
        expect(difference.actual).to eq("OTHER.CHILD")
      end
    end

    it "resolves interface aliases and G.NM.1 name munging" do
      clash_repo = parse_repository(
        "alpha" => <<~EXP,
          SCHEMA alpha;
          ENTITY thing;
            x : INTEGER;
          END_ENTITY;
          END_SCHEMA;
        EXP
        "beta" => <<~EXP,
          SCHEMA beta;
          ENTITY thing;
            y : STRING;
          END_ENTITY;
          ENTITY extra;
            z : INTEGER;
          END_ENTITY;
          END_SCHEMA;
        EXP
        "app" => <<~EXP,
          SCHEMA app;
          USE FROM alpha (thing AS alpha_thing);
          USE FROM beta (thing, extra);
          ENTITY holder;
            b : thing;
            c : extra;
          END_ENTITY;
          END_SCHEMA;
        EXP
      )
      app = schema_of(clash_repo, "app")
      lf = flatten(app, clash_repo, longform_name: "app_lf")
      holder = lf.entities.find { |entity| entity.id == "holder" }

      aggregate_failures do
        expect((lf.types + lf.entities).map(&:id))
          .to include("alpha_dot_thing", "beta_dot_thing")
        expect(holder.attributes.map { |attribute| attribute.type.id })
          .to eq(%w[beta_dot_thing extra])
        expect(check(clash_repo, lf, root: app)).to be_equivalent
        expect(check(clash_repo, reparse(lf), root: app)).to be_equivalent
      end
    end

    it "resolves aliased clashing imports through their target schema" do
      clash_repo = parse_repository(
        "alpha" => <<~EXP,
          SCHEMA alpha;
          ENTITY thing;
            x : INTEGER;
          END_ENTITY;
          END_SCHEMA;
        EXP
        "beta" => <<~EXP,
          SCHEMA beta;
          ENTITY thing;
            y : STRING;
          END_ENTITY;
          END_SCHEMA;
        EXP
        "app" => <<~EXP,
          SCHEMA app;
          USE FROM alpha (thing AS alpha_thing);
          USE FROM beta (thing AS beta_thing);
          ENTITY holder;
            a : alpha_thing;
            b : beta_thing;
          END_ENTITY;
          END_SCHEMA;
        EXP
      )
      app = schema_of(clash_repo, "app")
      lf = flatten(app, clash_repo, longform_name: "app_lf")
      holder = lf.entities.find { |entity| entity.id == "holder" }

      aggregate_failures do
        expect(holder.attributes.map { |attribute| attribute.type.id })
          .to eq(%w[alpha_dot_thing beta_dot_thing])
        expect(check(clash_repo, lf, root: app)).to be_equivalent
        expect(check(clash_repo, reparse(lf), root: app)).to be_equivalent

        # A longform binding the alias to the wrong clashing declaration
        # is reported through the attribute type check.
        mutated = reparse(lf)
        mutated_holder = mutated.entities.find { |entity| entity.id == "holder" }
        mutated_holder.attributes.first.type =
          Expressir::Model::References::SimpleReference.new(id: "beta_dot_thing")
        result = check(clash_repo, mutated, root: app)
        difference = result.differences.find do |diff|
          diff.kind == :attribute_difference
        end
        expect(result).not_to be_equivalent
        expect(difference.expected).to eq("alpha_dot_thing")
        expect(difference.actual).to eq("beta_dot_thing")
      end
    end
  end

  describe "remarks" do
    it "compares declaration remarks and accepts storage-format variations" do
      repo = parse_repository(sources)
      source_root = schema_of(repo, "root")
      child = source_root.entities.first
      child.remarks = ["entity doc"]
      child.remark_items = [
        Expressir::Model::Declarations::RemarkItem.new(
          id: "__note", remarks: ["first note", "second note"],
        ),
      ]
      lf = flatten(source_root, repo)
      expect(check(repo, lf, root: source_root)).to be_equivalent

      # The same remark text split across two tagged items still
      # compares equal: item ids/grouping are presentation.
      split = reparse(lf)
      split_child = split.entities.find { |entity| entity.id == "child" }
      split_child.remark_items = [
        Expressir::Model::Declarations::RemarkItem.new(
          id: "__a", remarks: ["first note"],
        ),
        Expressir::Model::Declarations::RemarkItem.new(
          id: "__b", remarks: ["second note"],
        ),
      ]
      expect(check(repo, split, root: source_root)).to be_equivalent

      changed = reparse(lf)
      changed_child = changed.entities.find { |entity| entity.id == "child" }
      changed_child.remarks = ["different entity doc"]
      result = check(repo, changed, root: source_root)
      difference = result.differences.find do |diff|
        diff.kind == :remarks_difference
      end

      aggregate_failures do
        expect(difference).not_to be_nil
        expect(difference.path).to include("child.__remarks__")
        expect(difference.clause).to include("7.1.6")
        expect(result.differences.map(&:kind)).not_to include(
          :attribute_difference,
        )
        ignored = check(repo, changed, root: source_root,
                                       ignore_remarks: true)
        expect(ignored).to be_equivalent
      end
    end
  end

  describe "interface resolution" do
    it "reports an interface item missing from the target schema" do
      repo = parse_repository(
        "support" => "SCHEMA support;\nTYPE label = STRING; END_TYPE;\nEND_SCHEMA;\n",
        "root" => "SCHEMA root;\nUSE FROM support (label, ghost_thing);\nEND_SCHEMA;\n",
      )
      root_schema = schema_of(repo, "root")
      lf = flatten(root_schema, repo)
      result = check(repo, lf, root: root_schema)
      difference = result.differences.find do |diff|
        diff.kind == :unresolved_interface
      end

      aggregate_failures do
        expect(result).not_to be_equivalent
        expect(difference).not_to be_nil
        expect(difference.path).to eq("root.support.ghost_thing")
        expect(difference.clause).to include("11.2")
        expect(difference.message).to include("ghost_thing")
      end
    end

    it "reports a missing interface schema" do
      repo = parse_repository(
        "root" => "SCHEMA root;\nUSE FROM missing_schema (thing);\nENTITY e;\n  x : INTEGER;\nEND_ENTITY;\nEND_SCHEMA;\n",
      )
      root_schema = schema_of(repo, "root")
      lf = flatten(root_schema, repo)
      result = check(repo, lf, root: root_schema)
      difference = result.differences.find do |diff|
        diff.kind == :unresolved_interface
      end

      aggregate_failures do
        expect(difference).not_to be_nil
        expect(difference.path).to eq("root.missing_schema")
        expect(difference.message).to include("not found")
        expect(difference.clause).to include("Annex G.1.2")
      end
    end
  end

  describe "extender options" do
    it "checks :all and :none foldings separately" do
      lf_all = flatten(root, repository, extenders: :all)
      lf_none = flatten(root, repository, extenders: :none)

      aggregate_failures do
        colour = lf_all.types.find { |type| type.id == "colour" }
        expect(colour.underlying_type.items.map(&:id))
          .to eq(%w[red green blue])
        colour_ext = lf_all.types.find { |type| type.id == "colour_ext" }
        expect(colour_ext.where_rules.map(&:id)).to eq(%w[wr1 wr2])
        pick = lf_all.types.find { |type| type.id == "pick" }
        expect(pick.underlying_type.items.map(&:id))
          .to include("base_thing", "other_thing")
        pick_ext = lf_all.types.find { |type| type.id == "pick_ext" }
        expect(pick_ext.underlying_type.items.map(&:id))
          .to include("base_thing", "other_thing")
        expect(pick_ext.where_rules).not_to be_empty

        none_colour = lf_none.types.find { |type| type.id == "colour" }
        expect(none_colour.underlying_type.extensible).to be(true)
        none_ext = lf_none.types.find { |type| type.id == "colour_ext" }
        expect(none_ext.underlying_type.based_on).not_to be_nil
        expect(none_ext.where_rules).to be_empty
      end

      expect(check(repository, lf_all, root: root, extenders: :all))
        .to be_equivalent
      expect(check(repository, lf_none, root: root, extenders: :none))
        .to be_equivalent
      mismatched = check(repository, lf_none, root: root, extenders: :all)
      aggregate_failures do
        expect(mismatched).not_to be_equivalent
        expect(mismatched.differences.map(&:kind)).to include(:type_difference)
      end
    end

    it "accepts a folded enumeration that keeps its BASED_ON reference" do
      lf = flatten(root, repository, extenders: :all)
      ext = lf.types.find { |type| type.id == "colour_ext" }
      ext.underlying_type.based_on =
        Expressir::Model::References::SimpleReference.new(id: "colour")
      expect(check(repository, lf, root: root, extenders: :all))
        .to be_equivalent
    end
  end

  describe "TYPEOF remarks" do
    it "validates the --typeof comments when asked" do
      repo = parse_repository(sources)
      source_root = schema_of(repo, "root")
      source_root.entities.first.remarks = ["entity doc"]
      lf = flatten(source_root, repo, typeof: true)
      child = lf.entities.find { |entity| entity.id == "child" }

      aggregate_failures do
        expect(child.remarks.first).to start_with("TYPEOF => (")
        expect(child.remarks.first).to include("'ROOT_LF.CHILD'")
        expect(child.remarks.first).to include("'ROOT_LF.BASE_THING'")
        expect(child.remarks.first).to include("'ROOT_LF.PICK'")
        expect(child.remarks).to include("entity doc")
        expect(check(repo, lf, root: source_root, typeof: true))
          .to be_equivalent
        expect(check(repo, lf, root: source_root)).to be_equivalent
        expect(check(repo, reparse(lf), root: source_root, typeof: true))
          .to be_equivalent
      end

      no_typeof = flatten(source_root, repo, typeof: false)
      result = check(repo, no_typeof, root: source_root, typeof: true)
      difference = result.differences.find do |diff|
        diff.kind == :typeof_remark_difference
      end
      aggregate_failures do
        expect(result).not_to be_equivalent
        expect(difference).not_to be_nil
        expect(difference.path).to end_with(".remarks")
        expect(difference.expected).to start_with("TYPEOF => (")
        expect(difference.actual).to eq([])
      end

      corrupted = reparse(lf)
      corrupted_child = corrupted.entities.find { |entity| entity.id == "child" }
      corrupted_child.remarks = corrupted_child.remarks.map do |remark|
        remark.start_with?("TYPEOF") ? "TYPEOF => ('WRONG')" : remark
      end
      corrupted_result = check(repo, corrupted, root: source_root,
                                                typeof: true)
      expect(corrupted_result.differences.map(&:kind))
        .to include(:typeof_remark_difference)
    end
  end

  describe "prune option" do
    let(:prune_sources) do
      {
        "p" => <<~EXP,
          SCHEMA p;
          ENTITY e;
            v : INTEGER;
          END_ENTITY;
          FUNCTION orphan(x : INTEGER) : INTEGER;
            RETURN (x);
          END_FUNCTION;
          RULE ghost_rule FOR (missing_entity);
            WHERE wr1 : TRUE;
          END_RULE;
          TYPE mixed = SELECT (e, ghost_type);
          END_TYPE;
          TYPE emptied = SELECT (ghost_type);
          END_TYPE;
          END_SCHEMA;
        EXP
      }
    end

    it "models the G.1.9 prune pass and honours prune: false" do
      repo = parse_repository(prune_sources)
      root_schema = schema_of(repo, "p")
      pruned = flatten(root_schema, repo, prune: true)
      unpruned = flatten(root_schema, repo, prune: false)

      aggregate_failures do
        expect(pruned.functions).to be_empty
        expect(pruned.rules).to be_empty
        expect(pruned.types.map(&:id)).to eq(["mixed"])
        expect(pruned.types.first.underlying_type.items.map(&:id)).to eq(["e"])

        expect(unpruned.functions.map(&:id)).to eq(["orphan"])
        expect(unpruned.rules.map(&:id)).to eq(["ghost_rule"])
        expect(unpruned.types.map(&:id)).to include("mixed", "emptied")
        mixed = unpruned.types.find { |type| type.id == "mixed" }
        expect(mixed.underlying_type.items.map(&:id))
          .to eq(%w[e ghost_type])
      end

      expect(check(repo, pruned, root: root_schema, prune: true))
        .to be_equivalent
      expect(check(repo, unpruned, root: root_schema, prune: false))
        .to be_equivalent

      mismatched = check(repo, unpruned, root: root_schema, prune: true)
      aggregate_failures do
        expect(mismatched).not_to be_equivalent
        unexpected = mismatched.differences.select do |diff|
          diff.kind == :unexpected_declaration
        end.map(&:path)
        expect(unexpected).to include(
          "p_lf.orphan",
          "p_lf.ghost_rule",
          "p_lf.emptied",
        )
      end
    end
  end

  describe "G.1.6 dependently-instantiable entities" do
    it "models the generated rule and function for REFERENCE entity imports" do
      repo = parse_repository(
        "support" => <<~EXP,
          SCHEMA support;
          ENTITY shared;
            v : INTEGER;
          END_ENTITY;
          END_SCHEMA;
        EXP
        "root" => <<~EXP,
          SCHEMA root;
          REFERENCE FROM support (shared);
          ENTITY viewer;
            target : shared;
          END_ENTITY;
          END_SCHEMA;
        EXP
      )
      root_schema = schema_of(repo, "root")
      lf = flatten(root_schema, repo)

      aggregate_failures do
        expect(lf.rules.map(&:id))
          .to include("validate_dependently_instantiable_entity_data_types")
        expect(lf.functions.map(&:id)).to include("dependently_instantiated")
        expect(check(repo, lf, root: root_schema)).to be_equivalent
        expect(check(repo, reparse(lf), root: root_schema)).to be_equivalent
      end
    end
  end

  describe "input validation" do
    it "infers the root for a single-schema repository and validates inputs" do
      single = parse_repository(
        "only" => "SCHEMA only;\nENTITY e;\n  x : INTEGER;\nEND_ENTITY;\nEND_SCHEMA;\n",
      )
      root_schema = schema_of(single, "only")
      lf = flatten(root_schema, single)

      aggregate_failures do
        result = described_class.new(single, lf).check
        expect(result).to be_equivalent
        expect(result.root).to eq("only")

        expect do
          described_class.new(repository, longform).check
        end.to raise_error(described_class::InputError, /root schema could not be inferred/)
        expect do
          described_class.new(repository, longform, root: root,
                                                    extenders: :some).check
        end.to raise_error(described_class::InputError, /extenders must be :all or :none/)
        expect do
          described_class.new(repository, "not a schema", root: root).check
        end.to raise_error(described_class::InputError, /longform must be a Schema/)
      end
    end
  end

  def replace_string_literal(node, replacement)
    return unless node.is_a?(Expressir::Model::ModelElement)

    if node.is_a?(Expressir::Model::Literals::String)
      node.value = replacement
      return
    end
    node.class.attributes.each_key do |attr|
      next if Expressir::Model::ModelElement::SKIP_ATTRIBUTES.include?(attr) ||
        attr == :parent

      value = node.public_send(attr)
      case value
      when Array
        value.each { |item| replace_string_literal(item, replacement) }
      when Expressir::Model::ModelElement
        replace_string_literal(value, replacement)
      end
    end
  end
end
