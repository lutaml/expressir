# frozen_string_literal: true

require "spec_helper"
require "json"
require "moxml"
require "tmpdir"
require "yaml"

# EEP oracle differential (issue #1067): Eurostep EXPRESS Parser
# V1.4.45 (binary-only releases, expresslang/eep-releases).
#
# The always-on examples compare expressir with the committed EEP
# golden outputs under spec/fixtures/oracle/eep/golden/ without any
# binary present. The gated examples run a live EEP binary (EEP_BIN,
# default ~/bin/eep or eep on PATH) and skip with a notice when absent.
module EepOracleFixtures
  module_function

  def child_elements(node, name = nil)
    node.children.grep(Moxml::Element).select do |child|
      name.nil? || child.name == name
    end
  end

  def attr(element, name)
    element.attributes.to_h { |attribute| [attribute.name, attribute.value] }[name]
  end

  def description_texts(xml)
    document = Moxml::Context.new.parse(xml)
    texts = []
    walk = lambda do |node|
      node.children.grep(Moxml::Element).each do |child|
        texts << child.text.to_s.strip if child.name == "description"
        walk.call(child)
      end
    end
    walk.call(document.root)
    texts
  end

  def xml_inventory(xml)
    document = Moxml::Context.new.parse(xml)
    schema = child_elements(document.root, "schema").first
    {
      "schema" => attr(schema, "name").to_s.downcase,
      "types" => child_elements(schema, "type").map { |node| type_entry(node) }
        .sort_by { |entry| entry["name"] },
      "entities" => child_elements(schema, "entity").map { |node| entity_entry(node) }
        .sort_by { |entry| entry["name"] },
      "functions" => child_elements(schema, "function").map { |node| function_entry(node) }
        .sort_by { |entry| entry["name"] },
    }
  end

  def type_entry(node)
    kind = child_elements(node).first
    detail =
      case kind&.name
      when "builtintype" then attr(kind, "type").to_s.downcase
      when "enumeration" then attr(kind, "items").to_s.split.map(&:downcase).sort
      when "select" then attr(kind, "selectitems").to_s.split.map(&:downcase).sort
      else kind&.name
      end
    { "name" => attr(node, "name").to_s.downcase, "kind" => kind&.name, "detail" => detail }
  end

  def entity_entry(node)
    {
      "name" => attr(node, "name").to_s.downcase,
      "supertypes" => attr(node, "supertypes").to_s.split.map(&:downcase).sort,
      "attributes" => child_elements(node, "explicit").map { |child| attribute_entry(child) },
    }
  end

  def attribute_entry(node)
    {
      "name" => attr(node, "name").to_s.downcase,
      "optional" => attr(node, "optional") == "YES",
      "type" => xml_type_shape(child_elements(node)),
    }
  end

  def xml_type_shape(elements)
    type_node = elements.first
    case type_node&.name
    when "builtintype"
      { "kind" => "builtintype", "name" => attr(type_node, "type").to_s.downcase }
    when "typename"
      { "kind" => "typename", "name" => attr(type_node, "name").to_s.downcase }
    when "aggregate"
      base = elements.find { |child| child.name == "typename" }
      {
        "kind" => "aggregate",
        "aggregate" => attr(type_node, "type").to_s.upcase,
        "lower" => attr(type_node, "lower").to_s,
        "upper" => attr(type_node, "upper").to_s,
        "base" => attr(base, "name").to_s.downcase,
      }
    end
  end

  def function_entry(node)
    parameters = child_elements(node, "parameter").map do |param|
      type_node = child_elements(param).first
      {
        "name" => attr(param, "name").to_s.downcase,
        "type" => attr(type_node, "type").to_s.downcase,
      }
    end
    {
      "name" => attr(node, "name").to_s.downcase,
      "parameters" => parameters,
      "return" => attr(child_elements(node, "builtintype").first, "type").to_s.downcase,
    }
  end
end

RSpec.describe "EEP oracle differential" do # rubocop:disable RSpec/DescribeClass
  def golden(name)
    File.read(OracleHelper.eep_fixture("golden", name))
  end

  def schema_fixture(name)
    File.read(OracleHelper.eep_fixture("schemas", name))
  end

  def changes
    @changes ||= YAML.load_file(
      Expressir.root_path.join("spec/fixtures/dialects/iso-10303-11-2004-changes.yaml"),
    ).fetch("changes")
  end

  def checker_for(source, dialect: nil)
    repository = Expressir::Express::Parser.from_exp(source)
    Expressir::Express::Checker.new(
      Expressir::Model::Repository.new(files: [repository]),
      dialect: dialect,
    ).check
  end

  def checker_valid?(source, dialect)
    checker_for(source, dialect: dialect).valid?
  end

  def checker_note_ids(source, dialect)
    checker_for(source, dialect: dialect).notes.map(&:id)
  end

  describe "committed EEP golden outputs" do
    it "maps the golden EEP XML export to the expressir model inventory" do
      schema = Expressir::Express::Parser.from_exp(
        schema_fixture("simple.exp"), skip_references: true
      ).schemas.first
      expect(EepOracleFixtures.xml_inventory(golden("simple.xml")))
        .to eq(OracleHelper.model_inventory(schema))
    end

    it "keeps the golden EEP pretty output structurally equal to the source" do
      source = schema_fixture("simple.exp")
      expected = OracleHelper.fingerprint(source)
      expect(OracleHelper.fingerprint(golden("simple-pretty.exp"))).to eq(expected)

      schema = Expressir::Express::Parser.from_exp(source, skip_references: true)
        .schemas.first
      own = Expressir::Express::PrettyFormatter.new.format(schema)
      expect(OracleHelper.fingerprint(own)).to eq(expected)
    end

    it "records the EEP comment behaviour and expressir's full remark preservation" do
      pretty = golden("comments-pretty.exp")
      expect(pretty).to include("a line comment", "a block comment")
      expect(pretty).not_to include("a trailing comment")
      without_comments = golden("comments-pretty-without-c.exp")
      expect(without_comments).not_to include("a line comment")
      expect(without_comments).not_to include("a block comment")
      expect(without_comments).not_to include("a trailing comment")

      descriptions = EepOracleFixtures.description_texts(golden("comments.xml"))
      expect(descriptions).to contain_exactly("a line comment", "a block comment")

      schema = Expressir::Express::Parser.from_exp(
        schema_fixture("comments.exp"), skip_references: true
      ).schemas.first
      own = Expressir::Express::PrettyFormatter.new.format(schema)
      expect(own).to include("a line comment", "a block comment", "a trailing comment")
      expect(OracleHelper.fingerprint(pretty)).to eq(OracleHelper.fingerprint(own))
    end

    it "agrees with the recorded EEP edition acceptance matrix" do
      matrix = JSON.parse(golden("dialect-matrix.json"))
      expect(matrix.keys.sort).to eq(changes.map { |change| change["id"] }.sort)

      changes.each do |change|
        id = change["id"]
        flags = matrix.fetch(id).fetch("flags")
        expect(flags.fetch("-2")["accepted"]).to be(true), "#{id}: EEP -2"
        ed1_accepts = change["note_id"] != "check_dialect_2004_only"
        expect(flags.fetch("-t")["accepted"]).to be(ed1_accepts), "#{id}: EEP -t"
        expect(flags.fetch("-o")["accepted"]).to be(ed1_accepts), "#{id}: EEP -o"

        expect(checker_valid?(change["example"], :"10303-11:2004"))
          .to be(true), "#{id}: expressir 2004"
        expect(checker_valid?(change["example"], :"10303-11:1994"))
          .to be(ed1_accepts), "#{id}: expressir 1994"

        if change["note_id"] == "check_dialect_2004_only"
          expect(checker_note_ids(change["example"], :"10303-11:1994"))
            .to include(:check_dialect_2004_only), id
        else
          # EEP accepts inline SUPERTYPE OF silently under -2; expressir
          # warns per Annex K (standard wins).
          expect(checker_note_ids(change["example"], :"10303-11:2004"))
            .to include(:check_dialect_deprecated), id
          expect(flags.fetch("-2")["errors"]).to be_empty
        end
      end
    end

    it "records the EEP reference error and expressir flags the same schema" do
      manifest = JSON.parse(golden("manifest.json"))
      expect(manifest.dig("reference_error", "exit")).to eq(1)
      expect(manifest.dig("reference_error", "diagnostic"))
        .to include('REFERENCE ERROR: at line 3 "NOSUCHTYPE" not found')

      checker = checker_for(schema_fixture("reference_error.exp"))
      expect(checker.valid?).to be(false)
      expect(checker.notes.map(&:id)).to include(:check_unresolved_ref)
    end
  end

  describe "live EEP binary" do
    before do
      unless OracleHelper.eep_bin
        skip "EEP oracle not present (set EEP_BIN, run rake oracle:fetch_eep; " \
             "binary-only releases at https://github.com/expresslang/eep-releases)"
      end
    end

    def run_eep(dir, label, flags, file)
      run_dir = File.join(dir, label)
      FileUtils.mkdir_p(run_dir)
      FileUtils.cp(OracleHelper.eep_fixture("schemas", file), run_dir)
      out, err, status = OracleHelper.run(
        OracleHelper.eep_bin, *Array(flags), file, chdir: run_dir
      )
      {
        dir: run_dir,
        stdout: out.tr("\r", "\n"),
        stderr: err.tr("\r", "\n"),
        status: status,
      }
    end

    it "reproduces the edition acceptance matrix for every dialect fixture",
       oracle_operation: "eep.edition_gating" do
      matrix = JSON.parse(golden("dialect-matrix.json"))
      edition_flags = %w[-2 -t -o]
      Dir.mktmpdir("eep-oracle-") do |dir|
        changes.each do |change|
          id = change["id"]
          example_dir = File.join(dir, id)
          FileUtils.mkdir_p(example_dir)
          source = File.join(example_dir, "#{id}.exp")
          File.write(source, change.fetch("example"))

          edition_flags.each do |flag|
            run_dir = File.join(dir, "#{id}#{flag}")
            FileUtils.mkdir_p(run_dir)
            FileUtils.cp(source, run_dir)
            out, err, status = OracleHelper.run(
              OracleHelper.eep_bin, flag, File.basename(source), chdir: run_dir
            )
            recorded = matrix.fetch(id).fetch("flags").fetch(flag)
            expect(status.success?).to be(recorded["accepted"]),
                                       "#{id} #{flag}: #{out} #{err}"
            next if status.success?

            diagnostic = if File.exist?(File.join(run_dir, "errors.em"))
                           File.read(File.join(run_dir, "errors.em"))
                         else
                           ""
                         end
            expect("#{out}\n#{diagnostic}").to include("ERROR")
          end
        end
      end
    end

    it "reproduces the golden pretty export across the edition flags",
       oracle_operation: "eep.pretty" do
      Dir.mktmpdir("eep-oracle-") do |dir|
        %w[-2 -t -o].each do |flag|
          result = run_eep(dir, "pretty#{flag}", [flag, "-f"], "simple.exp")
          expect(result[:status].success?).to be(true), result[:stdout]
          exported = File.read(File.join(result[:dir], "Model.exp"))
          expect(exported).to eq(golden("simple-pretty.exp")), flag
          expect(OracleHelper.fingerprint(exported))
            .to eq(OracleHelper.fingerprint(schema_fixture("simple.exp")))
        end
      end
    end

    it "reproduces the golden XML export and its inventory",
       :eep_legacy, oracle_operation: "eep.legacy_xml" do
      Dir.mktmpdir("eep-oracle-") do |dir|
        result = run_eep(dir, "xml", ["-2", "-x"], "simple.exp")
        expect(result[:status].success?).to be(true), result[:stdout]
        exported = File.read(File.join(result[:dir], "Model.xml"))
        expect(exported).to eq(golden("simple.xml"))
        schema = Expressir::Express::Parser.from_exp(
          schema_fixture("simple.exp"), skip_references: true
        ).schemas.first
        expect(EepOracleFixtures.xml_inventory(exported))
          .to eq(OracleHelper.model_inventory(schema))
      end
    end

    it "reproduces the golden comment parsing for the pretty export",
       oracle_operation: "eep.comments" do
      Dir.mktmpdir("eep-oracle-") do |dir|
        with_comments = run_eep(dir, "comments-c-f", ["-2", "-c", "-f"], "comments.exp")
        expect(with_comments[:status].success?).to be(true), with_comments[:stdout]
        pretty = File.read(File.join(with_comments[:dir], "Model.exp"))
        expect(pretty).to eq(golden("comments-pretty.exp"))
        expect(pretty).not_to include("a trailing comment")

        without = run_eep(dir, "comments-f", ["-2", "-f"], "comments.exp")
        expect(without[:status].success?).to be(true), without[:stdout]
        expect(File.read(File.join(without[:dir], "Model.exp")))
          .to eq(golden("comments-pretty-without-c.exp"))
      end
    end

    it "reproduces the golden comment XML export",
       :eep_legacy, oracle_operation: "eep.legacy_xml" do
      Dir.mktmpdir("eep-oracle-") do |dir|
        xml = run_eep(dir, "comments-c-x", ["-2", "-c", "-x"], "comments.exp")
        expect(xml[:status].success?).to be(true), xml[:stdout]
        expect(File.read(File.join(xml[:dir], "Model.xml")))
          .to eq(golden("comments.xml"))
      end
    end

    it "emits the recorded information lines only with -i",
       :eep_legacy, oracle_operation: "eep.information" do
      manifest = JSON.parse(golden("manifest.json"))
      Dir.mktmpdir("eep-oracle-") do |dir|
        quiet = run_eep(dir, "quiet", "-2", "simple.exp")
        expect(quiet[:stdout]).not_to include("INFORMATION:")
        expect(clean_stdout(quiet[:stdout])).to eq("")

        info = run_eep(dir, "info", ["-2", "-i"], "simple.exp")
        expect(info[:status].success?).to be(true),
                                          "#{info[:stdout]} #{info[:stderr]}"
        manifest.fetch("info_lines").each do |line|
          expect(info[:stdout]).to include(line)
        end
      end
    end

    it "emits the recorded reference error for the unresolved type fixture",
       :eep_legacy, oracle_operation: "eep.reference_errors" do
      manifest = JSON.parse(golden("manifest.json"))
      Dir.mktmpdir("eep-oracle-") do |dir|
        run_dir = File.join(dir, "ref")
        FileUtils.mkdir_p(run_dir)
        FileUtils.cp(
          OracleHelper.eep_fixture("schemas", "reference_error.exp"), run_dir
        )
        out, err, status = OracleHelper.run(
          OracleHelper.eep_bin, "-2", "reference_error.exp", chdir: run_dir
        )
        expect(status.exitstatus).to eq(manifest["reference_error"]["exit"])
        diagnostics = "#{out.tr("\r", "\n")}\n" +
          File.read(File.join(run_dir, "errors.em")) + "\n#{err}"
        expect(diagnostics)
          .to include(manifest["reference_error"]["diagnostic"])
      end
    end
  end

  def clean_stdout(text)
    text.lines.map(&:strip).reject do |line|
      line.empty? ||
        line.start_with?("Eurostep EXPRESS Parser") ||
        line.start_with?("(C) Eurostep Limited") ||
        line.match?(/\A\d+\z/)
    end.join("\n")
  end
end
