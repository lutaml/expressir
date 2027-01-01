# frozen_string_literal: true

require "spec_helper"
require "fileutils"
require "tmpdir"

# Issue #1079 (eengine --patch parity): a PatchSchema RENAME follows the
# renamed declaration through every scoped reference, not just through
# the declaration id.
RSpec.describe Expressir::Express::PatchSchema do
  def parse_exp(source, skip_references: false)
    Expressir::Express::Parser.from_exp(source,
                                        skip_references: skip_references)
  end

  def checker_errors(repository)
    Expressir::Express::Checker.new(repository, use_core: false).check.errors
  end

  def unresolved_errors(repository)
    checker_errors(repository).select do |note|
      note.id == :check_unresolved_ref
    end
  end

  def reference_nodes_in(node)
    references = []
    if node.is_a?(Array)
      node.each { |item| references.concat(reference_nodes_in(item)) }
    else
      Expressir::Express::ModelTraversal.each_node(node, "node") do |child, _key|
        if child.is_a?(Expressir::Model::References::SimpleReference)
          references << child
        end
      end
    end
    references
  end

  def reference_ids_in(node)
    reference_nodes_in(node).filter_map(&:id)
  end

  def type_id(type)
    type = type.base_type if type.respond_to?(:base_type) && type.base_type
    return type.id if type.respond_to?(:id)

    type.class.name.split("::").last.downcase
  end

  def entity_attributes(entity)
    [
      *Array(entity.attributes),
      *Array(entity.derived_attributes),
      *Array(entity.inverse_attributes),
    ]
  end

  describe "RENAME reference rewriting" do
    let(:source) do
      <<~EXPRESS
        SCHEMA rename_refs;
        CONSTANT
          limit : INTEGER := 5;
        END_CONSTANT;
        TYPE label = STRING; END_TYPE;
        TYPE colour = ENUMERATION OF (red, green); END_TYPE;
        TYPE shape = SELECT (base, top); END_TYPE;
        TYPE derived_label = label; END_TYPE;
        ENTITY base;
          id : label;
          parts : SET [1:?] OF base;
          grid : ARRAY [1:limit] OF label;
        END_ENTITY;
        ENTITY top; END_ENTITY;
        ENTITY child
          SUBTYPE OF (base);
          w : label;
          tint : colour;
          s : shape;
        DERIVE
          doubled : INTEGER := limit * 2;
        WHERE
          wr1 : SIZEOF(parts) > 0;
          wr2 : tint <> colour.red;
        END_ENTITY;
        ENTITY parent ABSTRACT SUPERTYPE OF (ONEOF(base, child));
        END_ENTITY;
        FUNCTION f(x : label; y : base) : label;
          LOCAL
            z : label;
          END_LOCAL;
          RETURN (x);
        END_FUNCTION;
        FUNCTION caller(a : label) : label;
          RETURN (f(a, base));
        END_FUNCTION;
        PROCEDURE p(x : label);
          LOCAL
            y : label;
          END_LOCAL;
          y := x;
        END_PROCEDURE;
        PROCEDURE caller_p(a : label);
          p(a);
        END_PROCEDURE;
        RULE r FOR (child, base);
        WHERE
          wr1 : SIZEOF(child) > 0;
        END_RULE;
        SUBTYPE_CONSTRAINT sc FOR base;
          ABSTRACT SUPERTYPE;
          TOTAL_OVER (child, top);
        END_SUBTYPE_CONSTRAINT;
        END_SCHEMA;
      EXPRESS
    end
    let(:patch) do
      <<~PATCH
        PATCH_SCHEMA rename_refs_patch TARGET rename_refs;
          RENAME CONSTANT limit AS cap;
          RENAME TYPE label AS caption;
          RENAME TYPE colour AS hue;
          RENAME TYPE shape AS silhouette;
          RENAME ENTITY base AS node;
          RENAME ENTITY top AS apex;
          RENAME ENTITY child AS kid;
          RENAME FUNCTION f AS g;
          RENAME PROCEDURE p AS q;
        END_PATCH_SCHEMA;
      PATCH
    end
    let(:repository) { parse_exp(source) }
    let(:schema) { repository.schemas.first }

    it "rewrites declaration references across the model" do
      expect(checker_errors(repository)).to be_empty
      described_class.apply(repository, patch)
      expect(checker_errors(repository)).to be_empty

      derived = schema.types.find { |type| type.id == "derived_label" }
      expect(derived.underlying_type.id).to eq("caption")

      silhouette = schema.types.find { |type| type.id == "silhouette" }
      expect(silhouette.underlying_type.items.map(&:id)).to eq(%w[node apex])

      node_entity = schema.entities.find { |entity| entity.id == "node" }
      expect(node_entity.attributes.map(&:id)).to eq(%w[id parts grid])
      expect(node_entity.attributes.map { |attr| type_id(attr.type) })
        .to eq(%w[caption node caption])
      expect(reference_ids_in(node_entity)).to include("cap")

      kid = schema.entities.find { |entity| entity.id == "kid" }
      expect(kid.subtype_of.map(&:id)).to eq(["node"])
      expect(kid.attributes.map(&:id)).to eq(%w[w tint s doubled])
      expect(kid.attributes.first(3).map { |attr| attr.type.id })
        .to eq(%w[caption hue silhouette])
      expect(reference_ids_in(kid)).to include("hue", "red", "cap", "node")
      expect(reference_ids_in(kid)).not_to include("colour", "label")

      parent = schema.entities.find { |entity| entity.id == "parent" }
      expect(reference_ids_in(parent.supertype_expression))
        .to eq(%w[node kid])

      rule = schema.rules.find { |r| r.id == "r" }
      expect(rule.applies_to.map(&:id)).to eq(%w[kid node])
      expect(reference_ids_in(rule.where_rules)).to include("kid")

      constraint = schema.subtype_constraints.find { |sc| sc.id == "sc" }
      expect(constraint.applies_to.id).to eq("node")
      expect(constraint.total_over.map(&:id)).to eq(%w[kid apex])

      function = schema.functions.find { |fn| fn.id == "g" }
      expect(function.parameters.map { |param| type_id(param.type) })
        .to eq(%w[caption node])
      expect(function.return_type.id).to eq("caption")
      expect(function.variables.map { |var| var.type.id }).to eq(["caption"])
      expect(reference_ids_in(function.statements)).to include("x")

      caller = schema.functions.find { |fn| fn.id == "caller" }
      expect(caller.parameters.map { |param| type_id(param.type) })
        .to eq(["caption"])
      expect(caller.return_type.id).to eq("caption")
      call = reference_nodes_in(caller.statements)
        .find { |ref| ref.parent.is_a?(Expressir::Model::Expressions::FunctionCall) && ref.parent.function.equal?(ref) }
      expect(call.id).to eq("g")
      expect(reference_ids_in(caller.statements)).to include("a", "node")

      procedure = schema.procedures.find { |pr| pr.id == "q" }
      expect(procedure.parameters.map { |param| type_id(param.type) })
        .to eq(["caption"])
      expect(procedure.variables.map { |var| var.type.id }).to eq(["caption"])

      caller_p = schema.procedures.find { |pr| pr.id == "caller_p" }
      expect(caller_p.parameters.map { |param| type_id(param.type) })
        .to eq(["caption"])
      procedure_call = reference_nodes_in(caller_p.statements)
        .find do |ref|
          ref.parent.is_a?(Expressir::Model::Statements::ProcedureCall) &&
            ref.parent.procedure.equal?(ref)
        end
      expect(procedure_call.id).to eq("q")

      expect(schema.declaration_order).to include(
        "caption", "hue", "silhouette", "node", "apex", "kid", "g", "q"
      )
      %w[label colour shape base top child f p].each do |old_id|
        expect(schema.declaration_order).not_to include(old_id)
      end
    end

    it "moves resolved base paths to the renamed declarations" do
      described_class.apply(repository, patch)
      kid = schema.entities.find { |entity| entity.id == "kid" }

      expect(kid.subtype_of.first.base_path).to end_with(".node")
      expect(kid.attributes.first.type.base_path).to end_with(".caption")

      rule = schema.rules.find { |r| r.id == "r" }
      expect(rule.applies_to.last.base_path).to end_with(".node")
    end

    it "keeps declaration order and round-trips the patched model" do
      described_class.apply(repository, patch)
      expect(schema.declaration_order).to include("caption", "node", "kid")

      text = Expressir::Express::PrettyFormatter.new.format(repository)
      reparsed = Expressir::Express::Parser.from_exp(text)
      expect(checker_errors(reparsed)).to be_empty
      expect(Expressir::Express::SchemaCompare.compare(
               schema, reparsed.schemas.first
             )).to be_empty

      default_text = Expressir::Express::Formatter.format(schema)
      default_reparsed = parse_exp(default_text, skip_references: true)
      expect(default_text).to include("TYPE caption = STRING")
      expect(Expressir::Express::SchemaCompare.compare(
               schema, default_reparsed.schemas.first
             )).to be_empty

      rebuilt = repository.class.from_hash(repository.to_hash)
      rebuilt_schema = rebuilt.schemas.first
      expect(rebuilt_schema.entities.map(&:id))
        .to eq(schema.entities.map(&:id))
      expect(rebuilt_schema.entities.find { |entity| entity.id == "kid" }
        .subtype_of.map(&:id)).to eq(["node"])
      expect(rebuilt_schema.types.find { |type| type.id == "derived_label" }
        .underlying_type.id).to eq("caption")
    end

    it "is deterministic across repeated applications" do
      described_class.apply(repository, patch)
      first = Expressir::Express::PrettyFormatter.new.format(repository)

      second_repository = parse_exp(source)
      described_class.apply(second_repository, patch)
      second = Expressir::Express::PrettyFormatter.new.format(second_repository)

      expect(second).to eq(first)
    end
  end

  describe "lexical scope and declaration namespace" do
    let(:source) do
      <<~EXPRESS
        SCHEMA shadowed;
        TYPE label = STRING; END_TYPE;
        TYPE parts = INTEGER; END_TYPE;
        TYPE id = STRING; END_TYPE;
        ENTITY base;
          id : label;
          parts : SET [1:?] OF base;
        END_ENTITY;
        ENTITY thing;
          label : INTEGER;
          base : base;
        DERIVE
          d : INTEGER := label;
        WHERE
          wr1 : label > 0;
          wr2 : SELF\\base.id <> '';
          wr3 : base.id <> '';
        END_ENTITY;
        ENTITY child
          SUBTYPE OF (base);
        UNIQUE
          ur1 : parts;
        WHERE
          wr1 : SIZEOF(parts) > 0;
        END_ENTITY;
        FUNCTION f(label : label; base : base) : label;
          LOCAL
            z : label;
          END_LOCAL;
          RETURN (label);
        END_FUNCTION;
        FUNCTION g(x : INTEGER) : INTEGER;
          RETURN (SIZEOF(QUERY (label <* [1, 2] | label = 1)));
        END_FUNCTION;
        END_SCHEMA;
      EXPRESS
    end
    let(:patch) do
      <<~PATCH
        PATCH_SCHEMA shadowed_patch TARGET shadowed;
          RENAME TYPE label AS caption;
          RENAME TYPE parts AS pieces;
          RENAME TYPE id AS ident;
          RENAME ENTITY base AS node;
        END_PATCH_SCHEMA;
      PATCH
    end
    let(:repository) { parse_exp(source) }
    let(:schema) { repository.schemas.first }

    it "keeps shadowing bindings and rewrites type-namespace references" do
      described_class.apply(repository, patch)
      expect(unresolved_errors(repository)).to be_empty

      node_entity = schema.entities.find { |entity| entity.id == "node" }
      expect(node_entity.attributes.map(&:id)).to eq(%w[id parts])
      expect(node_entity.attributes.first.type.id).to eq("caption")
      expect(node_entity.attributes.last.type.base_type.id).to eq("node")

      thing = schema.entities.find { |entity| entity.id == "thing" }
      expect(entity_attributes(thing).map(&:id))
        .to eq(%w[label base d])
      expect(thing.attributes.first.type)
        .to be_a(Expressir::Model::DataTypes::Integer)
      expect(thing.attributes[1].type.id).to eq("node")

      derived = entity_attributes(thing).find { |attr| attr.id == "d" }
      expect(reference_ids_in(derived.expression)).to eq(["label"])

      wr1 = thing.where_rules.find { |rule| rule.id.downcase == "wr1" }
      expect(reference_ids_in(wr1.expression)).to eq(["label"])

      wr2 = thing.where_rules.find { |rule| rule.id.downcase == "wr2" }
      group = wr2.expression.operand1.ref
      expect(group.entity.id).to eq("node")
      expect(group.ref.id).to eq("SELF")
      expect(wr2.expression.operand1.attribute.id).to eq("id")

      wr3 = thing.where_rules.find { |rule| rule.id.downcase == "wr3" }
      expect(wr3.expression.operand1.ref.id).to eq("base")
      expect(wr3.expression.operand1.attribute.id).to eq("id")

      child = schema.entities.find { |entity| entity.id == "child" }
      expect(reference_ids_in(child.where_rules)).to include("parts")
      expect(reference_ids_in(child.where_rules)).not_to include("pieces")
      expect(child.unique_rules.first.attributes.map(&:id)).to eq(["parts"])

      function = schema.functions.find { |fn| fn.id == "f" }
      expect(function.parameters.map { |param| type_id(param.type) })
        .to eq(%w[caption node])
      expect(function.return_type.id).to eq("caption")
      expect(function.variables.map { |var| var.type.id }).to eq(["caption"])
      expect(reference_ids_in(function.statements)).to eq(["label"])

      query_function = schema.functions.find { |fn| fn.id == "g" }
      expect(reference_ids_in(query_function.statements))
        .not_to include("caption")

      expect(schema.types.map(&:id)).to include("caption", "pieces", "ident")
    end

    it "never renames attribute names or enumeration members" do
      enum_source = <<~EXPRESS
        SCHEMA enum_shadow;
        TYPE red = STRING; END_TYPE;
        TYPE colour = ENUMERATION OF (red, green); END_TYPE;
        ENTITY thing; c : colour; END_ENTITY;
        ENTITY child SUBTYPE OF (thing);
        WHERE
          wr1 : c <> colour.red;
        END_ENTITY;
        FUNCTION pick(c : colour) : INTEGER;
          CASE c OF
            red : RETURN (1);
            green : RETURN (2);
            OTHERWISE : RETURN (0);
          END_CASE;
        END_FUNCTION;
        END_SCHEMA;
      EXPRESS
      enum_patch = <<~PATCH
        PATCH_SCHEMA enum_patch TARGET enum_shadow;
          RENAME TYPE red AS crimson;
          RENAME TYPE colour AS hue;
        END_PATCH_SCHEMA;
      PATCH
      enum_repo = parse_exp(enum_source)
      described_class.apply(enum_repo, enum_patch)
      enum_schema = enum_repo.schemas.first

      expect(checker_errors(enum_repo)).to be_empty
      thing = enum_schema.entities.find { |entity| entity.id == "thing" }
      expect(thing.attributes.first.type.id).to eq("hue")

      child = enum_schema.entities.find { |entity| entity.id == "child" }
      comparison = child.where_rules.first.expression.operand2
      expect(comparison.ref.id).to eq("hue")
      expect(comparison.attribute.id).to eq("red")

      pick = enum_schema.functions.find { |function| function.id == "pick" }
      expect(pick.parameters.first.type.id).to eq("hue")
      label = pick.statements.first.actions.first.labels.first
      expect(label.id).to eq("red")
      expect(label.base_path).to end_with(".hue.red")

      text = Expressir::Express::PrettyFormatter.new.format(enum_repo)
      expect(text).to include("hue.red")
      expect(text).not_to include("hue.crimson")
    end
  end

  describe "interface references" do
    let(:dir) { Dir.mktmpdir("patch-iface-") }

    after { FileUtils.remove_entry(dir) }

    def write_file(dir, name, content)
      path = File.join(dir, name)
      File.write(path, content)
      path
    end

    it "updates USE and REFERENCE imports while keeping interface aliases" do
      base = write_file(dir, "base.exp", <<~EXPRESS)
        SCHEMA base_schema;
        TYPE label = STRING; END_TYPE;
        ENTITY thing; a : label; END_ENTITY;
        FUNCTION fn(x : INTEGER) : INTEGER; RETURN (x); END_FUNCTION;
        END_SCHEMA;
      EXPRESS
      user = write_file(dir, "user.exp", <<~EXPRESS)
        SCHEMA user_schema;
        USE FROM base_schema (label, thing);
        USE FROM base_schema (thing AS local_thing);
        REFERENCE FROM base_schema (fn AS f_alias);
        ENTITY uses;
          t : thing;
          l : label;
          lt : local_thing;
        END_ENTITY;
        FUNCTION g : INTEGER; RETURN (f_alias(1)); END_FUNCTION;
        END_SCHEMA;
      EXPRESS
      implicit = write_file(dir, "implicit.exp", <<~EXPRESS)
        SCHEMA implicit_schema;
        USE FROM base_schema;
        ENTITY uses_implicit;
          t : thing;
          l : label;
        END_ENTITY;
        END_SCHEMA;
      EXPRESS
      repository = Expressir::Express::Parser.from_files([base, user, implicit])
      patch = <<~PATCH
        PATCH_SCHEMA p TARGET base_schema;
          RENAME TYPE label AS caption;
          RENAME ENTITY thing AS object;
          RENAME FUNCTION fn AS fn2;
        END_PATCH_SCHEMA;
      PATCH
      described_class.apply(repository, patch)

      base_schema = repository.schemas.find { |s| s.id == "base_schema" }
      expect(base_schema.types.first.id).to eq("caption")
      expect(base_schema.entities.first.id).to eq("object")
      expect(base_schema.entities.first.attributes.first.type.id)
        .to eq("caption")

      user_schema = repository.schemas.find { |s| s.id == "user_schema" }
      interface_items = user_schema.interfaces.flat_map(&:items)
      expect(interface_items.map { |item| [item.ref.id, item.id] }).to eq(
        [
          ["caption", nil],
          ["object", nil],
          ["object", "local_thing"],
          ["fn2", "f_alias"],
        ],
      )
      expect(user_schema.interfaces.map { |iface| iface.schema.id }.uniq)
        .to eq(["base_schema"])

      uses = user_schema.entities.first
      expect(uses.attributes.map { |attr| attr.type.id })
        .to eq(%w[object caption local_thing])
      call = reference_nodes_in(user_schema.functions.first.statements)
        .find do |ref|
          ref.parent.is_a?(Expressir::Model::Expressions::FunctionCall) &&
            ref.parent.function.equal?(ref)
        end
      expect(call.id).to eq("f_alias")
      expect(call.base_path).to end_with(".fn2")
      aliased = uses.attributes.last.type
      expect(aliased.id).to eq("local_thing")
      expect(aliased.base_path).to end_with(".object")

      implicit_schema = repository.schemas.find { |s| s.id == "implicit_schema" }
      implicit_uses = implicit_schema.entities.first
      expect(implicit_uses.attributes.map { |attr| attr.type.id })
        .to eq(%w[object caption])

      text = Expressir::Express::PrettyFormatter.new.format(repository)
      reparsed = Expressir::Express::Parser.from_exp(text)
      expect(checker_errors(reparsed)).to be_empty
      expect(text).to include("(caption,")
      expect(text).to include("(object AS local_thing)")
      expect(text).to include("(fn2 AS f_alias)")
    end

    it "keeps an explicit alias that spells the imported original name" do
      base = write_file(dir, "base.exp", <<~EXPRESS)
        SCHEMA base_alias;
        TYPE label = STRING; END_TYPE;
        END_SCHEMA;
      EXPRESS
      user = write_file(dir, "user.exp", <<~EXPRESS)
        SCHEMA user_alias;
        USE FROM base_alias (label AS label);
        ENTITY e; x : label; END_ENTITY;
        END_SCHEMA;
      EXPRESS
      repository = Expressir::Express::Parser.from_files([base, user])
      patch = <<~PATCH
        PATCH_SCHEMA p TARGET base_alias;
          RENAME TYPE label AS caption;
        END_PATCH_SCHEMA;
      PATCH
      described_class.apply(repository, patch)

      user_schema = repository.schemas.find { |s| s.id == "user_alias" }
      item = user_schema.interfaces.first.items.first
      expect([item.ref.id, item.id]).to eq(["caption", "label"])
      expect(user_schema.entities.first.attributes.first.type.id).to eq("label")
      text = Expressir::Express::PrettyFormatter.new.format(repository)
      expect(text).to include("(caption AS label)")
      reparsed = Expressir::Express::Parser.from_exp(text)
      expect(checker_errors(reparsed)).to be_empty
    end
  end

  describe "inserted and replaced declarations" do
    it "wires parents, updates declaration order and resolves added references" do
      repository = parse_exp(<<~EXPRESS)
        SCHEMA small_rt;
        TYPE label = STRING; END_TYPE;
        ENTITY thing;
          a : label;
        END_ENTITY;
        END_SCHEMA;
      EXPRESS
      patch = <<~PATCH
        PATCH_SCHEMA p TARGET small_rt;
          RENAME TYPE label AS caption;
          ENTITY added;
            note : caption;
          END_ENTITY;
          ENTITY thing;
            a : caption;
            b : INTEGER;
          END_ENTITY;
        END_PATCH_SCHEMA;
      PATCH
      described_class.apply(repository, patch)
      schema = repository.schemas.first

      expect(schema.declaration_order).to eq(%w[added caption thing])
      added = schema.entities.find { |entity| entity.id == "added" }
      expect(added.parent).to equal(schema)
      expect(added.path).to eq(".small_rt.added")
      expect(added.attributes.first.parent).to equal(added)
      expect(added.attributes.first.type.base_path).to end_with(".caption")

      thing = schema.entities.find { |entity| entity.id == "thing" }
      expect(thing.parent).to equal(schema)
      expect(thing.attributes.map { |attr| type_id(attr.type) })
        .to eq(%w[caption integer])

      text = Expressir::Express::PrettyFormatter.new.format(repository)
      reparsed = Expressir::Express::Parser.from_exp(text)
      expect(checker_errors(reparsed)).to be_empty
      expect(text).to include("ENTITY added;")
      expect(text).to include("note : caption;")

      default_text = Expressir::Express::Formatter.format(schema)
      expect(default_text).to include("ENTITY added;")
      expect(Expressir::Express::SchemaCompare.compare(
               schema,
               parse_exp(default_text, skip_references: true).schemas.first,
             )).to be_empty
    end
  end
end
