# frozen_string_literal: true

require "spec_helper"
require "tempfile"

RSpec.describe Expressir::Express::CleanupParens do
  def parse_and_clean(source)
    file = Tempfile.new(["cp9", ".exp"])
    file.write(source)
    file.close
    repository = Expressir::Express::Parser.from_file(file.path, skip_references: true)
    file.unlink
    schema = repository.schemas.first
    described_class.call(schema)
    schema
  end

  def where_text(schema, index = 0)
    schema.entities.first.where_rules[index].expression.format
  end

  it "unwraps non-kept parens and keeps one layer for relational ops" do
    schema = parse_and_clean(<<~EXP)
      SCHEMA t;
        ENTITY e;
          x : INTEGER;
        WHERE
          wr1 : (1 + 2) > 3;
          wr2 : ((1 = 2)) = 3;
          wr3 : (SIZEOF(QUERY(v <* x | v > 1)) > 0);
        END_ENTITY;
      END_SCHEMA;
    EXP
    aggregate_failures do
      # non-relational interior unwraps fully
      expect(where_text(schema, 0)).to eq("1 + 2 > 3")
      # a parenthesized relational keeps exactly one layer
      expect(where_text(schema, 1)).to eq("(1 = 2) = 3")
      # the where rule's outermost parens strip unconditionally
      expect(where_text(schema, 2)).to eq("SIZEOF(QUERY(v <* x | v > 1)) > 0")
    end
  end

  it "keeps grouping-operand parens and strips the rule's outer layer" do
    schema = parse_and_clean(<<~EXP)
      SCHEMA t;
        ENTITY e;
          a : BOOLEAN;
          b : BOOLEAN;
          c : BOOLEAN;
        WHERE
          wr1 : ((a AND b) OR c);
          wr2 : ((a OR b));
        END_ENTITY;
      END_SCHEMA;
    EXP
    aggregate_failures do
      # the AND operand keeps its paren; the rule's outer layer strips
      expect(where_text(schema, 0)).to eq("(a AND b) OR c")
      # the outer strips; the kept OR layer remains
      expect(where_text(schema, 1)).to eq("a OR b")
    end
  end

  it "strips the QUERY body's outermost parens" do
    schema = parse_and_clean(<<~EXP)
      SCHEMA t;
        ENTITY e;
          items : LIST OF INTEGER;
        WHERE
          wr1 : SIZEOF(QUERY (v <* items | (v > 1) AND (v < 9))) > 0;
        END_ENTITY;
      END_SCHEMA;
    EXP
    text = where_text(schema)
    # the relational operands of the AND keep their parens
    expect(text).to include("(v > 1) AND (v < 9)")
    expect(text).not_to include("((v > 1)")
  end
end
