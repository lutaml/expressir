# frozen_string_literal: true

require "spec_helper"
require "tmpdir"

# Round-trip fidelity cases exercised by the bidirectional short/long
# conversion work (expressir#1087): remarks that used to be dropped by the
# formatter, declaration expressions that must survive Annex G stage 2,
# and qualified string handling in the decomposer.
RSpec.describe "bidirectional short/long fidelity" do # rubocop:disable RSpec/DescribeClass
  def parse_repository(sources)
    Dir.mktmpdir("bidirectional-fidelity-") do |dir|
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

  def format_and_reparse(source)
    parsed = Expressir::Express::Parser.from_exp(source, skip_references: true)
    formatted = Expressir::Express::Formatter.format(parsed)
    reparsed = Expressir::Express::Parser.from_exp(formatted,
                                                   skip_references: true)
    [parsed, formatted, reparsed]
  end

  it "preserves a TYPE informal proposition across format and reparse" do
    source = <<~EXP
      SCHEMA s;
      TYPE angular_value = REAL;
      END_TYPE;
      END_SCHEMA;

      (*"s.angular_value.wr:IP1"
      the axis shall be the Z-axis.
      *)
    EXP
    _parsed, formatted, reparsed = format_and_reparse(source)
    type = reparsed.schemas.first.types.first

    aggregate_failures do
      expect(formatted).to include("IP1")
      expect(type.informal_propositions.map(&:id)).to include("IP1")
      expect(type.informal_propositions.flat_map(&:remark_items).flat_map(&:remarks))
        .to include("the axis shall be the Z-axis.")
    end
  end

  it "keeps grouped parameter remarks attached to their parameters" do
    source = <<~EXP
      SCHEMA s;
      FUNCTION atan2(y, x : REAL) : REAL;
        RETURN (y);
      END_FUNCTION;
      END_SCHEMA;

      (*"s.atan2.y" (input) The y coordinate of the point. *)
      (*"s.atan2.x" (input) The x coordinate of the point. *)
    EXP
    _parsed, formatted, reparsed = format_and_reparse(source)
    fn = reparsed.schemas.first.functions.first
    params = fn.parameters.to_h { |p| [p.id, p.remarks.map(&:to_s)] }

    aggregate_failures do
      expect(formatted).to include("FUNCTION atan2(y, x : REAL")
      expect(params["y"]).to include("(input) The y coordinate of the point.")
      expect(params["x"]).to include("(input) The x coordinate of the point.")
    end
  end

  it "keeps an embedded ELSE remark on its IF inside a REPEAT body" do
    source = <<~EXP
      SCHEMA s;
      FUNCTION f : BOOLEAN;
        REPEAT i := 1 TO 2;
          IF x THEN
            RETURN (TRUE);
          ELSE (* zero reps *)
            RETURN (FALSE);
          END_IF;
        END_REPEAT;
        RETURN (TRUE);
      END_FUNCTION;
      END_SCHEMA;
    EXP
    _parsed, _formatted, reparsed = format_and_reparse(source)
    fn = reparsed.schemas.first.functions.first
    repeat = fn.statements.first
    if_stmt = repeat.statements.first

    aggregate_failures do
      expect(if_stmt.untagged_remarks.map(&:text)).to include("zero reps")
      expect(repeat.untagged_remarks.map(&:text)).not_to include("zero reps")
    end
  end

  it "keeps a trailing enumeration-item remark on the item beside its blocks" do
    source = <<~EXP
      SCHEMA s;
      TYPE colour = ENUMERATION OF
        (red,
         green); -- cold
      END_TYPE;
      END_SCHEMA;

      (*"s.colour.green.__note" the green note *)
    EXP
    _parsed, _formatted, reparsed = format_and_reparse(source)
    type = reparsed.schemas.first.types.first
    green = type.underlying_type.items.last

    aggregate_failures do
      expect(type.untagged_remarks).to be_empty
      expect(green.untagged_remarks.map(&:text)).to include("cold")
      expect(green.remark_items.flat_map(&:remarks)).to include("the green note")
    end
  end

  it "keeps legacy remarks on assignments and returns" do
    source = <<~EXP
      SCHEMA s;
      FUNCTION f(n : INTEGER) : INTEGER;
        LOCAL x : INTEGER; END_LOCAL;
        x := n + 1; (* loop for each item *)
        RETURN (x); -- derived
      END_FUNCTION;
      END_SCHEMA;
    EXP
    _parsed, _formatted, reparsed = format_and_reparse(source)
    fn = reparsed.schemas.first.functions.first

    aggregate_failures do
      expect(fn.statements[0].untagged_remarks.map(&:text))
        .to include("loop for each item")
      expect(fn.statements[1].untagged_remarks.map(&:text))
        .to include("derived")
    end
  end

  it "keeps the schema name in a standalone Schema's remark tags" do
    parsed = Expressir::Express::Parser.from_exp(<<~EXP, skip_references: true)
      SCHEMA s;
      TYPE unit = INTEGER;
      END_TYPE;
      END_SCHEMA;

      (*"s.unit.__note" the unit of measure *)
    EXP
    schema = parsed.schemas.first
    formatted = Expressir::Express::Formatter.format(schema)

    expect(formatted).to include('(*"s.unit.__note"')
  end

  it "preserves a DERIVED supertype attribute expression through flatten" do
    sources = {
      "root" => <<~EXP,
        SCHEMA root;
        ENTITY edge;
          edge_start : INTEGER;
        END_ENTITY;
        ENTITY oriented_edge SUBTYPE OF (edge);
          orientation : BOOLEAN;
        DERIVE
          SELF\\edge.edge_start : INTEGER := SELF.orientation + 1;
        END_ENTITY;
        END_SCHEMA;
      EXP
    }
    repository = parse_repository(sources)
    longform = Expressir::Express::Shtolo.new(
      schema_of(repository, "root"), repository, longform_name: "root_lf",
                                                 native: false
    ).flatten.schema
    entity = longform.entities.find { |e| e.id == "oriented_edge" }
    derived = entity.attributes.find do |attr|
      attr.kind == Expressir::Model::Declarations::Attribute::DERIVED
    end

    expect(Expressir::Express::Formatter.new.format(derived.expression))
      .not_to include("SELF\\edge.edge_start")
  end

  it "resolves an implicit REFERENCE FROM across duplicate names" do
    sources = {
      "topology" => <<~EXP,
        SCHEMA topology;
        ENTITY advanced_face;
          x : INTEGER;
        END_ENTITY;
        END_SCHEMA;
      EXP
      "aic" => <<~EXP,
        SCHEMA aic;
        ENTITY advanced_face;
          y : STRING;
        END_ENTITY;
        END_SCHEMA;
      EXP
      "root" => <<~EXP,
        SCHEMA root;
        REFERENCE FROM topology;
        REFERENCE FROM aic;
        ENTITY holder;
          face : advanced_face;
        END_ENTITY;
        END_SCHEMA;
      EXP
    }
    repository = parse_repository(sources)
    root = schema_of(repository, "root")
    longform = Expressir::Express::Shtolo.new(
      root, repository, longform_name: "root_lf", native: false
    ).flatten.schema
    holder = longform.entities.find { |e| e.id == "holder" }
    check = Expressir::Express::Equivalence.new(
      repository, longform, root: root
    ).check

    aggregate_failures do
      expect(holder.attributes.first.type.id).to eq("topology_dot_advanced_face")
      expect(check).to be_equivalent
    end
  end

  it "keeps trailing-dot qualified strings through decompose and equivalence" do
    sources = {
      "root" => <<~EXP,
        SCHEMA root;
        ENTITY child;
          name : STRING;
        WHERE
          wr1 : 'ROOT.CHILD.' + 'NAME' <> '';
        END_ENTITY;
        END_SCHEMA;
      EXP
    }
    repository = parse_repository(sources)
    root = schema_of(repository, "root")
    longform = Expressir::Express::Shtolo.new(
      root, repository, longform_name: "root", native: false
    ).flatten.schema
    decomposed = Expressir::Express::Decomposer.new(longform).decompose
    reparsed = Expressir::Express::Parser.from_exp(
      decomposed.text, skip_references: true
    )
    decomposed_root = reparsed.schemas.find do |schema|
      schema.id.casecmp?(decomposed.root_schema.id)
    end
    check = Expressir::Express::Equivalence.new(
      reparsed, longform, root: decomposed_root
    ).check

    aggregate_failures do
      expect(decomposed.text).to include("'root.child.'")
      expect(check).to be_equivalent
    end
  end
end
