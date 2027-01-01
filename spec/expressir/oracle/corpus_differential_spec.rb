# frozen_string_literal: true

require "spec_helper"
require "tmpdir"

# SRL resource corpus subset differential (issue #1096): eengine
# `--pretty -mode resource` over a bounded resources.lst subset when a
# STEPmod/iso-10303 checkout is present. Tagged :production_scale so the
# default suite stays fast; `rake oracle:differential` enables it.
RSpec.describe "oracle corpus subset differential" do # rubocop:disable RSpec/DescribeClass
  let(:corpus) do
    ENV.fetch("ORACLE_CORPUS_ROOT", nil) ||
      ENV.fetch("STEPMOD_ROOT", nil) ||
      ENV.fetch("STEPMOD", nil) ||
      File.expand_path("~/src/mn/iso-10303")
  end
  let(:limit) { Integer(ENV.fetch("ORACLE_SRL_LIMIT", "5"), 10) }

  before do
    unless ENV["ORACLE_CORPUS"]
      skip "set ORACLE_CORPUS=1 to run the SRL corpus subset differential"
    end
    unless File.directory?(corpus)
      skip "STEPmod checkout not present at #{corpus} (set STEPMOD_ROOT)"
    end
    unless OracleHelper.eengine_bin
      skip "eengine oracle not present (set EENGINE_BIN or run rake oracle:fetch)"
    end
  end

  it "matches eengine's pretty structure over the SRL resource subset",
     :production_scale, oracle_operation: "eengine.corpus.srl_pretty" do
    chosen = resource_subset
    if chosen.empty?
      skip "no resources.lst entries found under #{corpus} " \
           "(expected schemas/resources or data/resources)"
    end

    with_stepmod_root do |stepmod|
      mismatches = chosen.filter_map do |name, path|
        check_resource(stepmod, name, path)
      end
      expect(mismatches).to be_empty, mismatches.join("\n")
    end
  end

  def resource_subset
    list = Expressir.root_path.join("spec/fixtures/eeng/resources.lst")
    return [] unless File.file?(list)

    File.readlines(list).map(&:strip).reject(&:empty?).first(limit).filter_map do |name|
      path = resource_path(name)
      [name, path] if path
    end
  end

  def resource_path(name)
    [
      File.join(corpus, "schemas", "resources", name, "#{name}.exp"),
      File.join(corpus, "data", "resources", name, "#{name}.exp"),
    ].find { |path| File.file?(path) }
  end

  # eengine resolves interfaces from <stepmod>/data/{modules,resources};
  # iso-10303 checkouts keep the tree under schemas/, so expose a
  # temporary data symlink when the checkout lacks one.
  def with_stepmod_root
    return yield(corpus) if File.directory?(File.join(corpus, "data"))

    Dir.mktmpdir("oracle-stepmod-") do |dir|
      File.symlink(File.join(corpus, "schemas"), File.join(dir, "data"))
      yield(dir)
    end
  end

  def check_resource(stepmod, name, path)
    source = File.read(path)
    expected = OracleHelper.fingerprint(source)

    Dir.mktmpdir("eengine-corpus-") do |dir|
      _, err, status = OracleHelper.run(
        OracleHelper.eengine_bin, "--pretty", "-mode", "resource",
        "-stepmod", stepmod, "-schema", path, "-out-dir", dir
      )
      unless status.success?
        return "#{name}: eengine --pretty failed (#{status.exitstatus}): " \
               "#{err.to_s.strip[0, 200]}"
      end

      exported_path = File.join(dir, "#{File.basename(path, '.exp')}-pretty.exp")
      unless File.file?(exported_path)
        return "#{name}: eengine did not emit #{File.basename(exported_path)}"
      end

      exported = File.read(exported_path)
      unless OracleHelper.fingerprint(exported) == expected
        return "#{name}: eengine pretty output changed the schema structure"
      end

      schema = Expressir::Express::Parser.from_exp(
        source, skip_references: true
      ).schemas.first
      formatted = Expressir::Express::PrettyFormatter.new.format(schema)
      unless OracleHelper.fingerprint(formatted) == expected
        return "#{name}: expressir pretty output changed the schema structure"
      end

      nil
    end
  rescue StandardError => e
    "#{name}: #{e.class}: #{e.message}"
  end
end
