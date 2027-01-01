# frozen_string_literal: true

require "spec_helper"
require "expressir"
require "yaml"

RSpec.describe Expressir::Express::DialectMigration do
  let(:changes) do
    YAML.load_file(
      Expressir.root_path.join(
        "spec/fixtures/dialects/iso-10303-11-2004-changes.yaml",
      ),
    ).fetch("changes")
  end

  def change(id)
    changes.find { |entry| entry["id"] == id }
  end

  def fixture_example(id)
    change(id).fetch("example")
  end

  def downgrade(source)
    described_class.downgrade(source)
  end

  def upgrade(source)
    described_class.upgrade(source)
  end

  def notes_for(text, dialect)
    file = Expressir::Express::Parser.from_exp(text)
    Expressir::Express::Checker.new(
      Expressir::Model::Repository.new(files: [file]),
      dialect: dialect,
    ).check.notes
  end

  def comments_in(text)
    text.scan(/\(\*.*?\*\)|--[^\n]*/m)
  end

  def expression_signature(expression)
    case expression
    when Expressir::Model::SupertypeExpressions::OneofSupertypeExpression
      [:oneof, Array(expression.operands).map { |o| expression_signature(o) }]
    when Expressir::Model::SupertypeExpressions::BinarySupertypeExpression
      [expression.operator.to_sym,
       expression_signature(expression.operand1),
       expression_signature(expression.operand2)]
    when Expressir::Model::References::SimpleReference
      [:ref, expression.id]
    end
  end

  describe ".migrate" do
    it "returns a Result with the formatted text and diagnostics" do
      result = described_class.migrate(
        fixture_example("extensible_select"),
        from: "2004", to: "1994",
      )
      expect(result.from).to eq(:"10303-11:2004")
      expect(result.to).to eq(:"10303-11:1994")
      expect(result.complete?).to be(true)
      expect(result.changed?).to be(true)
      expect(result.text).to be_a(String)
      expect(result.to_h).to include(
        "from" => "10303-11:2004",
        "to" => "10303-11:1994",
        "changed" => true,
        "complete" => true,
        "text" => result.text,
      )
      expect(result.to_h["diagnostics"].map { |d| d["id"] })
        .to include("migration_select_folded")
    end

    it "is a no-op when the editions match" do
      source = "SCHEMA same;\nENTITY e;\n  x : INTEGER;\nEND_ENTITY;\nEND_SCHEMA;\n"
      result = described_class.migrate(source, from: "1994", to: "1994")
      aggregate_failures do
        expect(result.changed?).to be(false)
        expect(result.complete?).to be(true)
        expect(result.diagnostics).to be_empty
        expect(result.text).to eq(
          Expressir::Express::Parser.from_exp(source).format,
        )
      end
    end

    it "migrates a parsed Schema, ExpFile or Repository in place" do
      source = fixture_example("extensible_enumeration")
      file = Expressir::Express::Parser.from_exp(source)
      schema = file.schemas.first
      result = described_class.migrate(schema, from: "2004", to: "1994")
      expect(result.changed?).to be(true)
      expect(schema.types.first.underlying_type.extensible).to be_nil
      expect(result.text).to include("ENUMERATION OF")
      expect(result.text).not_to include("EXTENSIBLE")

      repository = Expressir::Model::Repository.new(files: [file])
      again = described_class.migrate(repository, from: "2004", to: "1994")
      expect(again.changed?).to be(false)
      expect(again.text.strip).to eq(file.format.strip)
      expect(again.diagnostics).to be_empty
    end

    it "rejects an unknown edition" do
      expect do
        described_class.migrate("SCHEMA s; END_SCHEMA;", from: "1984",
                                                         to: "2004")
      end.to raise_error(Expressir::InvalidOptionError, /dialect/)
    end

    it "rejects an unsupported input object" do
      expect { described_class.migrate(42, from: "2004", to: "1994") }
        .to raise_error(Expressir::UsageError, /migrate expects/)
    end
  end

  describe "1994 -> 2004 upgrade" do
    it "rewrites the inline subtype constraint fixture to SUBTYPE_CONSTRAINT" do
      result = upgrade(fixture_example("inline_subtype_constraint"))
      aggregate_failures do
        expect(result.changed?).to be(true)
        expect(result.complete?).to be(true)
        expect(result.diagnostics).to be_empty
        expect(result.text).to include(
          "SUBTYPE_CONSTRAINT sup_subtype_constraint FOR sup;",
        )
        expect(result.text).to include("  ONEOF(a, b);")
        expect(result.text).not_to include("SUPERTYPE OF")
        expect(notes_for(result.text, :"10303-11:2004")).to be_empty
      end
    end

    it "keeps ABSTRACT SUPERTYPE on the entity when moving the expression" do
      source = <<~EXP
        SCHEMA pet_model;
        ENTITY pet ABSTRACT SUPERTYPE OF (ONEOF(cat, dog));
        END_ENTITY;
        ENTITY cat SUBTYPE OF (pet);
        END_ENTITY;
        ENTITY dog SUBTYPE OF (pet);
        END_ENTITY;
        END_SCHEMA;
      EXP
      result = upgrade(source)
      aggregate_failures do
        expect(result.complete?).to be(true)
        expect(result.text).to include("ENTITY pet\n  ABSTRACT SUPERTYPE;")
        expect(result.text).to include(
          "SUBTYPE_CONSTRAINT pet_subtype_constraint FOR pet;",
        )
        expect(result.text).to include("  ONEOF(cat, dog);")
        expect(notes_for(result.text, :"10303-11:2004")).to be_empty
      end
    end

    it "moves AND and ANDOR expressions unchanged" do
      source = <<~EXP
        SCHEMA expr_model;
        ENTITY sup SUPERTYPE OF (ONEOF(a, b) AND c);
        END_ENTITY;
        ENTITY a SUBTYPE OF (sup);
        END_ENTITY;
        ENTITY b SUBTYPE OF (sup);
        END_ENTITY;
        ENTITY c SUBTYPE OF (sup);
        END_ENTITY;
        END_SCHEMA;
      EXP
      result = upgrade(source)
      expect(result.text).to include("  ONEOF(a, b) AND c;")
      expect(notes_for(result.text, :"10303-11:2004")).to be_empty
    end

    it "moves a single-reference SUPERTYPE OF expression" do
      source = <<~EXP
        SCHEMA single_ref;
        ENTITY sup SUPERTYPE OF (a);
        END_ENTITY;
        ENTITY a SUBTYPE OF (sup);
        END_ENTITY;
        END_SCHEMA;
      EXP
      result = upgrade(source)
      aggregate_failures do
        expect(result.text).to include("ENTITY sup;")
        expect(result.text).to include(
          "SUBTYPE_CONSTRAINT sup_subtype_constraint FOR sup;",
        )
        expect(result.text).to include("  a;")
        expect(notes_for(result.text, :"10303-11:2004"))
          .not_to include(:check_dialect_deprecated)
      end
    end

    it "disambiguates a generated constraint id against existing names" do
      source = <<~EXP
        SCHEMA collide;
        ENTITY sup SUPERTYPE OF (ONEOF(a, b));
        END_ENTITY;
        ENTITY a SUBTYPE OF (sup);
        END_ENTITY;
        ENTITY b SUBTYPE OF (sup);
        END_ENTITY;
        TYPE sup_subtype_constraint = STRING;
        END_TYPE;
        END_SCHEMA;
      EXP
      result = upgrade(source)
      expect(result.text).to include(
        "SUBTYPE_CONSTRAINT sup_subtype_constraint_2 FOR sup;",
      )
      expect(notes_for(result.text, :"10303-11:2004")).not_to include(
        :check_duplicate_declaration,
      )
    end

    it "is deterministic and idempotent" do
      source = fixture_example("inline_subtype_constraint")
      first = upgrade(source)
      second = upgrade(source)
      again = upgrade(first.text)
      aggregate_failures do
        expect(second.text).to eq(first.text)
        expect(second.diagnostics.map(&:to_h))
          .to eq(first.diagnostics.map(&:to_h))
        expect(again.changed?).to be(false)
        expect(again.text).to eq(first.text)
        expect(again.diagnostics).to be_empty
      end
    end

    it "leaves a plain 1994 schema unchanged and clean under both dialects" do
      source = <<~EXP
        SCHEMA legacy;
        ENTITY shape;
          label : STRING;
        END_ENTITY;
        END_SCHEMA;
      EXP
      result = upgrade(source)
      expect(result.changed?).to be(false)
      expect(result.text).to eq(
        Expressir::Express::Parser.from_exp(source).format,
      )
    end

    it "preserves remarks through the upgrade" do
      source = <<~EXP
        SCHEMA up_remarks;
        -- sup lead
        ENTITY sup SUPERTYPE OF (ONEOF(a, b)); -- sup tail
        END_ENTITY;
        ENTITY a SUBTYPE OF (sup);
        END_ENTITY;
        ENTITY b SUBTYPE OF (sup);
        END_ENTITY;
        END_SCHEMA;
      EXP
      result = upgrade(source)
      expect(comments_in(result.text)).to match_array(comments_in(source))
    end

    it "round-trips back to the 1994 source text" do
      source = fixture_example("inline_subtype_constraint")
      back = downgrade(upgrade(source).text)
      aggregate_failures do
        expect(back.complete?).to be(true)
        expect(back.text).to eq(Expressir::Express::Parser.from_exp(source).format)
        expect(notes_for(back.text, :"10303-11:1994")).to be_empty
      end
    end

    it "also upgrades an inline constraint inside a nested scope" do
      source = <<~EXP
        SCHEMA nested;
        FUNCTION f(x : INTEGER) : INTEGER;
          ENTITY inner SUPERTYPE OF (ONEOF(a, b));
          END_ENTITY;
          RETURN (x);
        END_FUNCTION;
        END_SCHEMA;
      EXP
      result = upgrade(source)
      expect(result.text).to include(
        "SUBTYPE_CONSTRAINT inner_subtype_constraint FOR inner;",
      )
    end
  end

  describe "2004 -> 1994 downgrade on the audited change list" do
    let(:introduced_entries) do
      changes.select { |entry| entry["introduced_in"] == "2004" }
    end

    it "produces checker-clean 1994 output for every 2004-only fixture" do
      introduced_entries.each do |entry|
        result = downgrade(entry.fetch("example"))
        aggregate_failures entry.fetch("id") do
          expect(result.complete?).to be(true), "#{entry['id']}: #{result.diagnostics.map(&:message)}"
          expect(result.changed?).to be(true), entry.fetch("id")
          expect(result.text).not_to match(/\bEXTENSIBLE\b|\bBASED_ON\b|\bGENERIC_ENTITY\b|\bSUBTYPE_CONSTRAINT\b/),
                                     entry.fetch("id")
          expect(notes_for(result.text, :"10303-11:1994")).to be_empty,
                                                              entry.fetch("id")
        end
      end
    end

    it "emits the Annex G semantic-loss warnings for folded trees" do
      enum_result = downgrade(fixture_example("extensible_enumeration"))
      select_result = downgrade(fixture_example("extensible_select"))
      constraint_result = downgrade(
        fixture_example("subtype_constraint_declaration"),
      )
      aggregate_failures do
        expect(enum_result.warnings.map(&:id))
          .to eq([:migration_enumeration_folded])
        expect(enum_result.warnings.first.clause).to eq("8.4.1; Annex G G.2.3")
        expect(select_result.warnings.map(&:id))
          .to eq([:migration_select_folded])
        expect(select_result.warnings.first.clause).to eq("8.4.2; Annex G G.2.4")
        expect(constraint_result.diagnostics).to be_empty
      end
    end

    it "folds EXTENSIBLE ENUMERATION to a plain enumeration" do
      result = downgrade(fixture_example("extensible_enumeration"))
      expect(result.text).to include("TYPE colour = ENUMERATION OF\n  (red);")
    end

    it "folds ENUMERATION BASED_ON into the base domain and a defined type" do
      result = downgrade(fixture_example("based_on_enumeration"))
      aggregate_failures do
        expect(result.text).to include(
          "TYPE colour = ENUMERATION OF\n  (red,\n   blue);",
        )
        expect(result.text).to include("TYPE more_colour = colour;")
      end
    end

    it "folds EXTENSIBLE SELECT to a plain select" do
      result = downgrade(fixture_example("extensible_select"))
      expect(result.text).to include("TYPE s = SELECT\n  (a);")
    end

    it "folds SELECT BASED_ON into the base domain and a defined type" do
      result = downgrade(fixture_example("based_on_select"))
      aggregate_failures do
        expect(result.text).to include(
          "TYPE s1 = SELECT\n  (a,\n   b);",
        )
        expect(result.text).to include("TYPE s2 = s1;")
      end
    end

    it "drops the GENERIC_ENTITY marker from an extensible generic select" do
      result = downgrade(fixture_example("generic_entity_select"))
      expect(result.text).to include("TYPE s = SELECT\n  (a);")
      expect(result.text).not_to include("GENERIC_ENTITY")
    end

    it "moves SUBTYPE_CONSTRAINT back to the entity" do
      result = downgrade(fixture_example("subtype_constraint_declaration"))
      aggregate_failures do
        expect(result.text).to include(
          "ENTITY sup\n  SUPERTYPE OF (ONEOF(a, b));",
        )
        expect(result.text).not_to include("SUBTYPE_CONSTRAINT")
      end
    end

    it "re-upgrades every downgraded fixture to a clean 2004 schema" do
      introduced_entries.each do |entry|
        down = downgrade(entry.fetch("example"))
        up = upgrade(down.text)
        aggregate_failures entry.fetch("id") do
          expect(up.complete?).to be(true), entry.fetch("id")
          expect(notes_for(up.text, :"10303-11:2004")).to be_empty,
                                                          entry.fetch("id")
        end
      end
    end

    it "restores the subtype constraint expression through downgrade and upgrade" do
      source = fixture_example("subtype_constraint_declaration")
      down = downgrade(source)
      up = upgrade(down.text)

      original = Expressir::Express::Parser.from_exp(source)
        .schemas.first.subtype_constraints.first
      restored = Expressir::Express::Parser.from_exp(up.text)
        .schemas.first.subtype_constraints.first
      aggregate_failures do
        expect(up.text).to include(
          "SUBTYPE_CONSTRAINT sup_subtype_constraint FOR sup;",
        )
        expect(restored.id).to eq("sup_subtype_constraint")
        expect(restored.applies_to.id).to eq(original.applies_to.id)
        expect(expression_signature(restored.supertype_expression))
          .to eq(expression_signature(original.supertype_expression))
      end
    end
  end

  describe "2004 -> 1994 Annex G mappings" do
    it "folds an enumeration chain with per-extension exclusion rules" do
      source = <<~EXP
        SCHEMA s4;
          TYPE general_approval = EXTENSIBLE ENUMERATION OF (approved, rejected);
          END_TYPE;
          TYPE domain2_approval = EXTENSIBLE ENUMERATION BASED_ON general_approval WITH (pending);
          END_TYPE;
          TYPE specific_approval = ENUMERATION BASED_ON domain2_approval WITH (rework);
          END_TYPE;
          TYPE domain3_approval = EXTENSIBLE ENUMERATION BASED_ON general_approval WITH (cancelled);
          END_TYPE;
        END_SCHEMA;
      EXP
      result = downgrade(source)
      aggregate_failures do
        expect(result.complete?).to be(true)
        expect(result.text).to include(
          "TYPE general_approval = ENUMERATION OF\n  (approved,\n   rejected,\n   pending,\n   cancelled,\n   rework);",
        )
        expect(result.text).to include(
          "TYPE domain2_approval = general_approval;\nWHERE\n  wr1: SELF <> cancelled;\nEND_TYPE;",
        )
        expect(result.text).to include(
          "TYPE specific_approval = domain2_approval;\nEND_TYPE;",
        )
        expect(result.text).to include(
          "TYPE domain3_approval = general_approval;\nWHERE\n  wr1: SELF <> pending;\n  wr2: SELF <> rework;\nEND_TYPE;",
        )
        expect(notes_for(result.text, :"10303-11:1994")).to be_empty
      end
    end

    it "folds sibling select extensions with TYPEOF exclusions" do
      source = <<~EXP
        SCHEMA attachments;
          TYPE attachment_method = EXTENSIBLE SELECT (nail);
          END_TYPE;
          ENTITY nail; END_ENTITY;
          ENTITY glue; END_ENTITY;
          ENTITY weld; END_ENTITY;
          ENTITY needle; END_ENTITY;
          ENTITY tape; END_ENTITY;
          TYPE permanent_attachment = SELECT BASED_ON attachment_method WITH (glue, weld);
          END_TYPE;
          TYPE simple_attachment = SELECT BASED_ON attachment_method WITH (needle, tape);
          END_TYPE;
        END_SCHEMA;
      EXP
      result = downgrade(source)
      aggregate_failures do
        expect(result.complete?).to be(true)
        expect(result.text).to include(
          "TYPE attachment_method = SELECT\n  (nail,\n   glue,\n   weld,\n   needle,\n   tape);",
        )
        expect(result.text).to include(
          "TYPE permanent_attachment = attachment_method;\nWHERE\n  wr1: NOT ('NEEDLE' IN TYPEOF(SELF));\n  wr2: NOT ('TAPE' IN TYPEOF(SELF));\nEND_TYPE;",
        )
        expect(result.text).to include(
          "TYPE simple_attachment = attachment_method;\nWHERE\n  wr1: NOT ('GLUE' IN TYPEOF(SELF));\n  wr2: NOT ('WELD' IN TYPEOF(SELF));\nEND_TYPE;",
        )
        expect(notes_for(result.text, :"10303-11:1994")).to be_empty
      end
    end

    it "folds a three-level select chain with inherited exclusions" do
      source = <<~EXP
        SCHEMA deep;
          ENTITY a; END_ENTITY;
          ENTITY b; END_ENTITY;
          ENTITY c; END_ENTITY;
          ENTITY d; END_ENTITY;
          TYPE t1 = EXTENSIBLE SELECT (a);
          END_TYPE;
          TYPE t2 = EXTENSIBLE SELECT BASED_ON t1 WITH (b);
          END_TYPE;
          TYPE t3 = SELECT BASED_ON t2 WITH (c);
          END_TYPE;
          TYPE t4 = SELECT BASED_ON t1 WITH (d);
          END_TYPE;
        END_SCHEMA;
      EXP
      result = downgrade(source)
      aggregate_failures do
        expect(result.complete?).to be(true)
        expect(result.text).to include(
          "TYPE t2 = t1;\nWHERE\n  wr1: NOT ('D' IN TYPEOF(SELF));\nEND_TYPE;",
        )
        expect(result.text).to include("TYPE t3 = t2;\nEND_TYPE;")
        expect(result.text).to include(
          "TYPE t4 = t1;\nWHERE\n  wr1: NOT ('B' IN TYPEOF(SELF));\n  wr2: NOT ('C' IN TYPEOF(SELF));\nEND_TYPE;",
        )
        expect(notes_for(result.text, :"10303-11:1994")).to be_empty
      end
    end

    it "folds a generic-entity select extension chain" do
      source = <<~EXP
        SCHEMA generic_chain;
          ENTITY a; END_ENTITY;
          ENTITY b; END_ENTITY;
          ENTITY c; END_ENTITY;
          TYPE base = EXTENSIBLE GENERIC_ENTITY SELECT (a);
          END_TYPE;
          TYPE ext = EXTENSIBLE GENERIC_ENTITY SELECT BASED_ON base WITH (b);
          END_TYPE;
          TYPE plain_ext = SELECT BASED_ON base WITH (c);
          END_TYPE;
        END_SCHEMA;
      EXP
      result = downgrade(source)
      aggregate_failures do
        expect(result.complete?).to be(true)
        expect(result.text).to include("TYPE base = SELECT\n  (a,\n   b,\n   c);")
        expect(result.text).to include(
          "TYPE ext = base;\nWHERE\n  wr1: NOT ('C' IN TYPEOF(SELF));\nEND_TYPE;",
        )
        expect(result.text).to include(
          "TYPE plain_ext = base;\nWHERE\n  wr1: NOT ('B' IN TYPEOF(SELF));\nEND_TYPE;",
        )
        expect(notes_for(result.text, :"10303-11:1994")).to be_empty
      end
    end

    it "handles an extensible enumeration without own items" do
      source = <<~EXP
        SCHEMA empty_base;
          TYPE base = EXTENSIBLE ENUMERATION;
          END_TYPE;
          TYPE ext = ENUMERATION BASED_ON base WITH (a);
          END_TYPE;
        END_SCHEMA;
      EXP
      result = downgrade(source)
      aggregate_failures do
        expect(result.complete?).to be(true)
        expect(result.text).to include("TYPE base = ENUMERATION OF\n  (a);")
        expect(result.text).to include("TYPE ext = base;")
      end
    end

    it "moves ABSTRACT SUPERTYPE and TOTAL_OVER onto the 1994 forms" do
      source = <<~EXP
        SCHEMA constrained;
          ENTITY sup; END_ENTITY;
          ENTITY a SUBTYPE OF (sup); END_ENTITY;
          ENTITY b SUBTYPE OF (sup); END_ENTITY;
          SUBTYPE_CONSTRAINT sup_sc FOR sup;
            ABSTRACT SUPERTYPE;
            TOTAL_OVER (a, b);
            ONEOF(a, b);
          END_SUBTYPE_CONSTRAINT;
        END_SCHEMA;
      EXP
      result = downgrade(source)
      aggregate_failures do
        expect(result.complete?).to be(true)
        expect(result.text).to include(
          "ENTITY sup\n  ABSTRACT SUPERTYPE OF (ONEOF(a, b));",
        )
        expect(result.text).to include("RULE total_over_sup_sc FOR (sup);")
        expect(result.text).to include(
          "wr1: SIZEOF(QUERY(sup_i <* sup | SIZEOF(['A', 'B'] * TYPEOF(sup_i)) = 0)) = 0;",
        )
        expect(result.text).not_to include("SUBTYPE_CONSTRAINT")
        expect(notes_for(result.text, :"10303-11:1994")).to be_empty
      end
    end

    it "renames a colliding TOTAL_OVER rule deterministically with a warning" do
      source = <<~EXP
        SCHEMA collision;
          ENTITY sup; END_ENTITY;
          ENTITY a SUBTYPE OF (sup); END_ENTITY;
          RULE total_over_sup_sc FOR (sup);
          WHERE
            WR1: TRUE;
          END_RULE;
          SUBTYPE_CONSTRAINT sup_sc FOR sup;
            TOTAL_OVER (a);
          END_SUBTYPE_CONSTRAINT;
        END_SCHEMA;
      EXP
      result = downgrade(source)
      aggregate_failures do
        expect(result.complete?).to be(true)
        expect(result.text).to include("RULE total_over_sup_sc_2 FOR (sup);")
        warning = result.warnings.find do |d|
          d.id == :migration_warning_rule_renamed
        end
        expect(warning).not_to be_nil
        expect(warning.clause).to eq("Annex G G.2.5")
      end
    end

    it "combines multiple subtype constraints on one entity via ANDOR" do
      source = <<~EXP
        SCHEMA combined;
          ENTITY sup; END_ENTITY;
          ENTITY a SUBTYPE OF (sup); END_ENTITY;
          ENTITY b SUBTYPE OF (sup); END_ENTITY;
          SUBTYPE_CONSTRAINT sc1 FOR sup;
            ONEOF(a, b);
          END_SUBTYPE_CONSTRAINT;
          SUBTYPE_CONSTRAINT sc2 FOR sup;
            a AND b;
          END_SUBTYPE_CONSTRAINT;
        END_SCHEMA;
      EXP
      result = downgrade(source)
      entity = Expressir::Express::Parser.from_exp(result.text)
        .schemas.first.entities.find { |e| e.id == "sup" }
      aggregate_failures do
        expect(result.complete?).to be(true)
        expect(expression_signature(entity.supertype_expression)).to eq(
          [:ANDOR,
           [:oneof, [[:ref, "a"], [:ref, "b"]]],
           [:AND, [:ref, "a"], [:ref, "b"]]],
        )
        expect(notes_for(result.text, :"10303-11:1994")).to be_empty
      end
    end

    it "converts bare ABSTRACT entities to ABSTRACT SUPERTYPE" do
      source = <<~EXP
        SCHEMA abstract_entity;
          ENTITY root ABSTRACT;
            secret : GENERIC;
          END_ENTITY;
          ENTITY child SUBTYPE OF (root);
          END_ENTITY;
        END_SCHEMA;
      EXP
      result = downgrade(source)
      aggregate_failures do
        expect(result.complete?).to be(true)
        expect(result.text).to include("ENTITY root\n  ABSTRACT SUPERTYPE;")
        expect(notes_for(result.text, :"10303-11:1994")).to be_empty
      end
    end

    it "converts GENERIC_ENTITY parameters, locals and return types to GENERIC" do
      source = <<~EXP
        SCHEMA generic_params;
          FUNCTION f(p : GENERIC_ENTITY) : GENERIC_ENTITY;
            LOCAL
              v : GENERIC_ENTITY;
            END_LOCAL;
            RETURN (p);
          END_FUNCTION;
          PROCEDURE proc(q : GENERIC_ENTITY);
            LOCAL
              w : AGGREGATE OF GENERIC_ENTITY;
            END_LOCAL;
          END_PROCEDURE;
        END_SCHEMA;
      EXP
      result = downgrade(source)
      aggregate_failures do
        expect(result.complete?).to be(true)
        expect(result.text).to include("FUNCTION f(p : GENERIC) : GENERIC;")
        expect(result.text).to include("v : GENERIC;")
        expect(result.text).to include("PROCEDURE proc(q : GENERIC);")
        expect(result.text).to include("w : AGGREGATE OF GENERIC;")
        expect(notes_for(result.text, :"10303-11:1994")).to be_empty
      end
    end

    it "reports GENERIC_ENTITY entity attributes as unsupported" do
      source = <<~EXP
        SCHEMA generic_attr;
          ENTITY holder ABSTRACT;
            value : GENERIC_ENTITY;
          END_ENTITY;
        END_SCHEMA;
      EXP
      result = downgrade(source)
      error = result.errors.find do |d|
        d.id == :migration_unsupported_generic_entity_attribute
      end
      aggregate_failures do
        expect(result.complete?).to be(false)
        expect(error).not_to be_nil
        expect(error.clause).to eq("Annex G G.2.6; 8.4.2")
        expect(error.declaration).to eq("value")
        expect(result.text).to include("value : GENERIC_ENTITY;")
      end
    end

    it "preserves remarks across type folding and constraint downgrade" do
      source = <<~EXP
        SCHEMA remarks;
          (* base lead *)
          TYPE colour = EXTENSIBLE ENUMERATION OF (
            red, -- red item
            green
          ); -- base tail
          END_TYPE;
          TYPE more = ENUMERATION BASED_ON colour WITH (
            blue, -- blue item
            red -- duplicate red
          ); -- ext tail
          END_TYPE;
          (* sup lead *)
          ENTITY sup; -- sup inline
          END_ENTITY;
          ENTITY a SUBTYPE OF (sup);
          END_ENTITY;
          ENTITY b SUBTYPE OF (sup);
          END_ENTITY;
          (* sc lead *)
          SUBTYPE_CONSTRAINT sup_sc FOR sup; -- sc inline
            (* body lead *)
            ONEOF(a, -- after a
                  b); -- body tail
          END_SUBTYPE_CONSTRAINT; -- sc tail
        END_SCHEMA;
      EXP
      result = downgrade(source)
      aggregate_failures do
        expect(result.complete?).to be(true)
        expect(comments_in(result.text)).to match_array(comments_in(source))
        expect(result.text).to include("-- red item")
        expect(result.text).to include("-- blue item")
        expect(result.text).to include("-- duplicate red")
        expect(result.text).to include("-- body tail")
      end
    end

    it "is deterministic and idempotent" do
      source = fixture_example("based_on_select")
      first = downgrade(source)
      second = downgrade(source)
      again = downgrade(first.text)
      aggregate_failures do
        expect(second.text).to eq(first.text)
        expect(second.diagnostics.map(&:to_h))
          .to eq(first.diagnostics.map(&:to_h))
        expect(again.changed?).to be(false)
        expect(again.text).to eq(first.text)
      end
    end
  end

  describe "2004 -> 1994 unsupported constructs" do
    it "reports an unresolved BASED_ON target and leaves the type unchanged" do
      source = <<~EXP
        SCHEMA unresolved;
          TYPE colour = ENUMERATION BASED_ON missing WITH (blue);
          END_TYPE;
        END_SCHEMA;
      EXP
      result = downgrade(source)
      error = result.errors.find do |d|
        d.id == :migration_unsupported_unresolved_based_on
      end
      aggregate_failures do
        expect(result.complete?).to be(false)
        expect(error).not_to be_nil
        expect(error.declaration).to eq("colour")
        expect(error.clause).to eq("8.4.1; Annex G G.2.3")
        expect(result.text).to include("ENUMERATION BASED_ON missing")
      end
    end

    it "reports an empty extensible select with its clause" do
      source = <<~EXP
        SCHEMA empty_select;
          TYPE t = EXTENSIBLE SELECT;
          END_TYPE;
        END_SCHEMA;
      EXP
      result = downgrade(source)
      error = result.errors.find do |d|
        d.id == :migration_unsupported_empty_constructed_type
      end
      aggregate_failures do
        expect(result.complete?).to be(false)
        expect(error).not_to be_nil
        expect(error.clause).to eq("8.4.2; Annex G G.2.4")
        expect(result.text).to include("TYPE t = EXTENSIBLE SELECT;")
      end
    end

    it "reports an empty extensible enumeration without dropping it" do
      source = <<~EXP
        SCHEMA empty_enum;
          TYPE t = EXTENSIBLE ENUMERATION;
          END_TYPE;
        END_SCHEMA;
      EXP
      result = downgrade(source)
      error = result.errors.find do |d|
        d.id == :migration_unsupported_empty_constructed_type
      end
      aggregate_failures do
        expect(result.complete?).to be(false)
        expect(error).not_to be_nil
        expect(error.clause).to eq("8.4.1; Annex G G.2.3")
        expect(result.text).to include("TYPE t = EXTENSIBLE ENUMERATION;")
      end
    end

    it "reports a BASED_ON on a non-extensible base" do
      source = <<~EXP
        SCHEMA non_extensible;
          TYPE colour = ENUMERATION OF (red);
          END_TYPE;
          TYPE more = ENUMERATION BASED_ON colour WITH (blue);
          END_TYPE;
        END_SCHEMA;
      EXP
      result = downgrade(source)
      error = result.errors.find do |d|
        d.id == :migration_unsupported_non_extensible_base
      end
      aggregate_failures do
        expect(result.complete?).to be(false)
        expect(error).not_to be_nil
        expect(error.declaration).to eq("more")
        expect(result.text).to include("ENUMERATION BASED_ON colour")
      end
    end

    it "reports a BASED_ON of the wrong constructed kind" do
      source = <<~EXP
        SCHEMA wrong_kind;
          TYPE s = EXTENSIBLE SELECT (a);
          END_TYPE;
          ENTITY a; END_ENTITY;
          TYPE t = ENUMERATION BASED_ON s WITH (red);
          END_TYPE;
        END_SCHEMA;
      EXP
      result = downgrade(source)
      error = result.errors.find do |d|
        d.id == :migration_unsupported_invalid_based_on
      end
      aggregate_failures do
        expect(result.complete?).to be(false)
        expect(error).not_to be_nil
        expect(error.declaration).to eq("t")
      end
    end

    it "reports a BASED_ON extension cycle" do
      source = <<~EXP
        SCHEMA cyclic;
          TYPE a = EXTENSIBLE ENUMERATION BASED_ON b WITH (x);
          END_TYPE;
          TYPE b = EXTENSIBLE ENUMERATION BASED_ON a WITH (y);
          END_TYPE;
          TYPE c = ENUMERATION BASED_ON a WITH (z);
          END_TYPE;
        END_SCHEMA;
      EXP
      result = downgrade(source)
      ids = result.errors.map(&:id)
      aggregate_failures do
        expect(result.complete?).to be(false)
        expect(ids).to include(:migration_unsupported_cyclic_extension)
        expect(result.text).to include("BASED_ON a")
      end
    end

    it "reports a SUBTYPE_CONSTRAINT targeting an unknown entity" do
      source = <<~EXP
        SCHEMA orphan;
          ENTITY a; END_ENTITY;
          ENTITY b; END_ENTITY;
          SUBTYPE_CONSTRAINT orphan_sc FOR missing;
            ONEOF(a, b);
          END_SUBTYPE_CONSTRAINT;
        END_SCHEMA;
      EXP
      result = downgrade(source)
      error = result.errors.find do |d|
        d.id == :migration_unsupported_constraint_target
      end
      aggregate_failures do
        expect(result.complete?).to be(false)
        expect(error).not_to be_nil
        expect(error.declaration).to eq("orphan_sc")
        expect(error.clause).to eq("9.7; Annex G G.2.5")
        expect(result.text).to include("SUBTYPE_CONSTRAINT orphan_sc FOR missing;")
      end
    end

    it "reports nested-scope 2004-only declarations" do
      source = <<~EXP
        SCHEMA nested;
          FUNCTION f(x : INTEGER) : INTEGER;
            TYPE inner = EXTENSIBLE ENUMERATION OF (red);
            END_TYPE;
            RETURN (x);
          END_FUNCTION;
          RULE r FOR (x);
            ENTITY e; END_ENTITY;
            SUBTYPE_CONSTRAINT inner_sc FOR e;
              ONEOF(e);
            END_SUBTYPE_CONSTRAINT;
            WHERE
              WR1: TRUE;
          END_RULE;
        END_SCHEMA;
      EXP
      result = downgrade(source)
      aggregate_failures do
        expect(result.complete?).to be(false)
        expect(result.errors.map(&:id).uniq)
          .to eq([:migration_unsupported_nested_scope])
        expect(result.errors.map(&:declaration))
          .to match_array(%w[inner inner_sc])
        expect(result.text).to include("EXTENSIBLE ENUMERATION")
        expect(result.text).to include("SUBTYPE_CONSTRAINT inner_sc")
      end
    end

    it "reports cross-schema BASED_ON when migrating a repository" do
      schema_a = Expressir::Model::Declarations::Schema.from_hash(
        "_class" => "Expressir::Model::Declarations::Schema",
        "id" => "schema_a",
        "types" => [{
          "_class" => "Expressir::Model::Declarations::Type",
          "id" => "colour",
          "underlying_type" => {
            "_class" => "Expressir::Model::DataTypes::Enumeration",
            "extensible" => true,
            "items" => [{
              "_class" => "Expressir::Model::DataTypes::EnumerationItem",
              "id" => "red",
            }],
          },
        }],
      )
      schema_b = Expressir::Model::Declarations::Schema.from_hash(
        "_class" => "Expressir::Model::Declarations::Schema",
        "id" => "schema_b",
        "types" => [{
          "_class" => "Expressir::Model::Declarations::Type",
          "id" => "more",
          "underlying_type" => {
            "_class" => "Expressir::Model::DataTypes::Enumeration",
            "based_on" => {
              "_class" => "Expressir::Model::References::SimpleReference",
              "id" => "colour",
            },
            "items" => [{
              "_class" => "Expressir::Model::DataTypes::EnumerationItem",
              "id" => "blue",
            }],
          },
        }],
      )
      repository = Expressir::Model::Repository.new(
        files: [Expressir::Model::ExpFile.new(schemas: [schema_a, schema_b])],
      )
      result = described_class.downgrade(repository)
      aggregate_failures do
        expect(result.complete?).to be(false)
        expect(result.errors.map(&:id).uniq)
          .to eq([:migration_unsupported_cross_schema_based_on])
        expect(result.errors.map(&:declaration)).to match_array(%w[colour more])
        expect(result.text).to include("EXTENSIBLE ENUMERATION")
        expect(result.text).to include("ENUMERATION BASED_ON colour")
      end
    end
  end
end
