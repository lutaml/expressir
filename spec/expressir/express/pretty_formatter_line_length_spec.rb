# frozen_string_literal: true

require "spec_helper"

RSpec.describe Expressir::Express::PrettyFormatter do
  describe "line_length enforcement" do
    def format_source(source, line_length:, indent: 4)
      formatter = described_class.new(
        line_length: line_length,
        indent: indent,
        provenance: false,
      )
      formatter.format(Expressir::Express::Parser.from_exp(source))
    end

    def reformat(output, line_length:, indent: 4)
      formatter = described_class.new(
        line_length: line_length,
        indent: indent,
        provenance: false,
      )
      formatter.format(Expressir::Express::Parser.from_exp(output))
    end

    let(:declaration_source) do
      <<~EXP
        SCHEMA line_length_schema;
          TYPE colour = ENUMERATION OF (red, green, blue, yellow, purple, orange);
          END_TYPE;
          TYPE selection = SELECT (alpha_entity, beta_entity, gamma_entity, delta_entity);
          END_TYPE;
          ENTITY alpha_entity;
            long_attribute_name_here : LIST [1:?] OF colour;
            description : STRING;
          END_ENTITY;
          ENTITY beta_entity;
            value : INTEGER;
          END_ENTITY;
          ENTITY gamma_entity;
            value : INTEGER;
          END_ENTITY;
          ENTITY delta_entity;
            value : INTEGER;
          END_ENTITY;
          FUNCTION describe(prefix : STRING; count : INTEGER; flag : LOGICAL) : STRING;
            LOCAL
              result : STRING;
            END_LOCAL;
            result := prefix;
            IF (count > 0) AND (flag = TRUE) THEN
              result := prefix;
            END_IF;
            RETURN (result);
          END_FUNCTION;
        END_SCHEMA;
      EXP
    end

    let(:remark_source) do
      <<~EXP
        SCHEMA remark_schema;
          (* This untagged remark is long enough that it should be wrapped at a safe boundary while keeping every word *)
          ENTITY remark_entity;
            value : INTEGER;
          END_ENTITY;
          ENTITY tagged_entity;
            (*"remark_schema.tagged_entity" This tagged description is long enough that it should be wrapped at a safe boundary *)
            value : INTEGER;
          END_ENTITY;
        END_SCHEMA;
      EXP
    end

    it "leaves output unchanged when line_length is nil (default)" do
      parsed = Expressir::Express::Parser.from_exp(declaration_source)
      default_out = described_class.new(provenance: false).format(parsed)
      nil_out = described_class.new(line_length: nil, provenance: false)
        .format(parsed)

      expect(described_class.new.config.line_length).to be_nil
      expect(nil_out).to eq(default_out)
      expect(nil_out).to include(
        "    long_attribute_name_here : LIST [1:?] OF colour;",
      )
    end

    it "wraps a long declaration at token boundaries and reparses" do
      output = format_source(declaration_source, line_length: 40)
      reparsed = Expressir::Express::Parser.from_exp(output)
      schema = reparsed.schemas.first
      entity = schema.entities.find { |e| e.id == "alpha_entity" }

      expect(output).not_to include(
        "long_attribute_name_here : LIST [1:?] OF colour;",
      )
      expect(output.split("\n").map(&:length).max).to be <= 40
      expect(schema.id).to eq("line_length_schema")
      expect(entity.attributes.map(&:id)).to eq(
        %w[long_attribute_name_here description],
      )
      expect(reformat(output, line_length: 40)).to eq(output)
    end

    it "changes only whitespace, never tokens" do
      parsed = Expressir::Express::Parser.from_exp(declaration_source)
      default_out = described_class.new(provenance: false).format(parsed)
      wrapped = format_source(declaration_source, line_length: 40)

      expect(wrapped.split.join(" ")).to eq(default_out.split.join(" "))
    end

    it "wraps long comma-separated lists at the whitespace after commas" do
      source = <<~EXP
        SCHEMA comma_schema;
          ENTITY alpha_entity;
            x : INTEGER;
          END_ENTITY;
          RULE check_all FOR (alpha_entity, beta_entity, gamma_entity, delta_entity);
          WHERE
            wr1 : TRUE;
          END_RULE;
        END_SCHEMA;
      EXP

      output = format_source(source, line_length: 40)
      reparsed = Expressir::Express::Parser.from_exp(output)
      rule = reparsed.schemas.first.rules.first

      expect(output).to include("RULE check_all FOR (alpha_entity,\n")
      expect(output.split("\n").map(&:length).max).to be <= 40
      expect(rule.applies_to.map(&:id)).to eq(
        %w[alpha_entity beta_entity gamma_entity delta_entity],
      )
      expect(reformat(output, line_length: 40)).to eq(output)
    end

    it "wraps long statements inside function bodies" do
      output = format_source(declaration_source, line_length: 35)
      reparsed = Expressir::Express::Parser.from_exp(output)
      function = reparsed.schemas.first.functions.first

      expect(output).not_to include(
        "    IF (count > 0) AND (flag = TRUE) THEN",
      )
      expect(output.split("\n").map(&:length).max).to be <= 35
      expect(function.id).to eq("describe")
      expect(reformat(output, line_length: 35)).to eq(output)
    end

    it "never splits a string literal" do
      source = <<~EXP
        SCHEMA literal_schema;
          CONSTANT
            long_text : STRING := 'this string literal contains many spaces and must never be split';
          END_CONSTANT;
        END_SCHEMA;
      EXP
      literal =
        "'this string literal contains many spaces and must never be split'"

      output = format_source(source, line_length: 40)
      reparsed = Expressir::Express::Parser.from_exp(output)
      constant = reparsed.schemas.first.constants.first

      expect(output).to include(literal)
      expect(output.scan(literal).length).to eq(1)
      expect(constant.expression.value).to eq(
        "this string literal contains many spaces and must never be split",
      )
      expect(reformat(output, line_length: 40)).to eq(output)
    end

    it "wraps a standalone block remark at the left margin" do
      output = format_source(remark_source, line_length: 40)
      reparsed = Expressir::Express::Parser.from_exp(output)
      block = output[/\(\*\n.*?\n\*\)/m]
      content = output[/\(\*\n(.*?)\n\*\)/m, 1]

      expect(block).not_to be_nil
      expect(block.split("\n").map(&:length).max).to be <= 40
      expect(content.gsub(/\s+/, " ")).to include(
        "This untagged remark is long enough that it should be wrapped at a " \
        "safe boundary while keeping every word",
      )
      expect(reparsed.schemas.first.id).to eq("remark_schema")
      expect(reformat(output, line_length: 40)).to eq(output)
    end

    it "wraps a tagged description keeping the tag on the opener line" do
      output = format_source(remark_source, line_length: 40)
      block = output[/\(\*"remark_schema\.tagged_entity"\n.*?\n\*\)/m]

      expect(block).not_to be_nil
      expect(block.split("\n").map(&:length).max).to be <= 40
      expect(block.gsub(/\s+/, " ")).to include(
        "This tagged description is long enough that it should be wrapped at " \
        "a safe boundary",
      )
      expect(reformat(output, line_length: 40)).to eq(output)
    end

    it "leaves line comments, indented remarks and trailing remarks intact" do
      source = <<~EXP
        SCHEMA remark_limits_schema;
          -- this line comment is long enough to exceed the limit and is left intact because a newline would end it
          ENTITY remark_limits_entity;
            (* this indented block remark is long enough to exceed the limit and is left intact because indented remarks are not rewrapped *)
            value : INTEGER; -- this trailing remark is long enough to exceed the limit and stays on its declaration line
          END_ENTITY;
        END_SCHEMA;
      EXP

      output = format_source(source, line_length: 40)
      reparsed = Expressir::Express::Parser.from_exp(output)

      expect(output).to include(
        "-- this line comment is long enough to exceed the limit and is " \
        "left intact because a newline would end it",
      )
      expect(output).to include(
        "    (* this indented block remark is long enough to exceed the " \
        "limit and is left intact because indented remarks are not rewrapped *)",
      )
      expect(output).to include(
        "    value : INTEGER; -- this trailing remark is long enough to " \
        "exceed the limit and stays on its declaration line",
      )
      expect(reparsed.schemas.first.id).to eq("remark_limits_schema")
      expect(reformat(output, line_length: 40)).to eq(output)
    end

    it "indents continuation lines by the configured indent" do
      source = <<~EXP
        SCHEMA indent_schema;
          ENTITY indent_entity;
            long_attribute_name_here : LIST [1:?] OF colour;
          END_ENTITY;
        END_SCHEMA;
      EXP

      output = format_source(source, line_length: 40, indent: 2)

      expect(output).to include(
        "  long_attribute_name_here : LIST [1:?]\n    OF colour;",
      )
      expect(reformat(output, line_length: 40, indent: 2)).to eq(output)
    end
  end
end
