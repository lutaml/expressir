# frozen_string_literal: true

require "spec_helper"
require "fileutils"
require "json"
require "tmpdir"

# eengine GraphViz differential (issue #1067): the `--dot` graphs
# (`interface`, `path`, `supertype`) against
# lib/expressir/express/dot/* and lib/expressir/express/interface_dot.rb.
#
# The always-on examples hold expressir to the committed eengine 5.1.0
# goldens (spec/fixtures/oracle/eengine/golden/); the live examples run
# EENGINE_BIN (default ~/bin/eengine, tmp/oracle/eengine, or PATH) and
# skip with a notice when no binary is present.
RSpec.describe "eengine dot graph differential" do # rubocop:disable RSpec/DescribeClass
  def golden(name)
    File.read(OracleHelper.eengine_fixture("golden", name))
  end

  def schema_fixture(*parts)
    OracleHelper.eengine_fixture("schemas", *parts)
  end

  def interface_repository
    files = [
      schema_fixture("stepmod", "data", "resources", "leaf", "leaf.exp"),
      schema_fixture("stepmod", "data", "modules", "mid", "arm.exp"),
      schema_fixture("stepmod", "data", "modules", "root", "arm.exp"),
    ]
    repository = Expressir::Express::Parser.from_files(files, skip_references: true)
    root = repository.schemas.find { |schema| schema.id == "root_arm" }
    [repository, root]
  end

  def path_repository
    repository = Expressir::Express::Parser.from_file(
      schema_fixture("small.exp"), skip_references: true
    )
    schema = repository.schemas.find { |entry| entry.id == "small" }
    [repository, schema]
  end

  def entity(schema, name)
    schema.entities.find { |entry| entry.id.downcase == name }
  end

  def interface_bodies
    repository, root = interface_repository
    {
      "root_arm-interface.dot" =>
        Expressir::Express::InterfaceDot.new(root, repository).write,
      "root_arm-interface-use.dot" =>
        Expressir::Express::InterfaceDot.new(root, repository, iface: :use).write,
      "root_arm-interface-ref.dot" =>
        Expressir::Express::InterfaceDot.new(root, repository, iface: :ref).write,
      "root_arm-interface-depth1.dot" =>
        Expressir::Express::InterfaceDot.new(root, repository, depth: 1).write,
      "root_arm-interface-prune.dot" =>
        Expressir::Express::InterfaceDot.new(root, repository, prune: ["leaf"]).write,
    }
  end

  def path_bodies
    repository, schema = path_repository
    {
      "base-path.dot" =>
        Expressir::Express::PathDot.new(schema, %w[base child], repository).write,
      "child-path.dot" =>
        Expressir::Express::PathDot.new(schema, %w[child base], repository).write,
      "holder-path.dot" =>
        Expressir::Express::PathDot.new(schema, %w[holder base], repository).write,
    }
  end

  def supertype_graphs
    repository, schema = path_repository
    {
      "child-supertype.json" => OracleHelper.supertype_graph(
        Expressir::Express::SupertypeDot.new(entity(schema, "child"), repository).write,
      ),
      "base-supertype.json" => OracleHelper.supertype_graph(
        Expressir::Express::SupertypeDot.new(entity(schema, "base"), repository).write,
      ),
    }
  end

  def eengine_dot(out_dir, *args)
    _out, err, status = OracleHelper.run(
      OracleHelper.eengine_bin, "--dot", *args, "-out-dir", out_dir
    )
    expect(status.success?).to be(true), "eengine --dot #{args.join(' ')}: #{err}"
  end

  describe "committed eengine goldens" do
    it "matches the interface graph golden bodies" do
      interface_bodies.each do |name, text|
        expect(OracleHelper.dot_body(text))
          .to eq(OracleHelper.dot_body(golden(name))), name
      end
    end

    it "matches the path graph golden bodies" do
      path_bodies.each do |name, text|
        expect(OracleHelper.dot_body(text))
          .to eq(OracleHelper.dot_body(golden(name))), name
      end
    end

    it "matches the canonical supertype graph goldens" do
      supertype_graphs.each do |name, graph|
        expect(graph).to eq(JSON.parse(golden(name))), name
      end
    end
  end

  describe "live eengine binary" do
    before do
      unless OracleHelper.eengine_bin
        skip "eengine oracle not present (set EENGINE_BIN, default ~/bin/eengine, " \
             "or run rake oracle:fetch)"
      end
    end

    let(:root_arm) { schema_fixture("stepmod", "data", "modules", "root", "arm.exp") }
    let(:stepmod) { schema_fixture("stepmod") }
    let(:small) { schema_fixture("small.exp") }

    def interface_live(out_dir, *extra)
      eengine_dot(out_dir, "-graph", "interface", "-mode", "arm_shortform",
                  "-schema", root_arm, "-stepmod", stepmod, *extra)
      File.read(File.join(out_dir, "root_arm-interface.dot"))
    end

    it "matches the live interface graph and its option variants",
       oracle_operation: "eengine.dot.interface" do
      variants = {
        "root_arm-interface.dot" => [],
        "root_arm-interface-use.dot" => ["-iface", "use"],
        "root_arm-interface-ref.dot" => ["-iface", "ref"],
        "root_arm-interface-depth1.dot" => ["-depth", "1"],
        "root_arm-interface-prune.dot" => ["-prune", "leaf"],
      }
      expected = interface_bodies
      variants.each do |name, extra|
        Dir.mktmpdir("eengine-oracle-") do |dir|
          live = interface_live(dir, *extra)
          expect(OracleHelper.dot_body(live))
            .to eq(OracleHelper.dot_body(expected.fetch(name))), name
        end
      end
    end

    it "matches the live path graphs", oracle_operation: "eengine.dot.path" do
      requests = {
        "base-path.dot" => %w[base child],
        "child-path.dot" => %w[child base],
        "holder-path.dot" => %w[holder base],
      }
      expected = path_bodies
      requests.each do |name, entities|
        Dir.mktmpdir("eengine-oracle-") do |dir|
          eengine_dot(dir, "-graph", "path", "-mode", "arm_longform",
                      "-schema", small, "-entity", entities.join(","))
          live = File.read(File.join(dir, name))
          expect(OracleHelper.dot_body(live))
            .to eq(OracleHelper.dot_body(expected.fetch(name))), name
        end
      end
    end

    it "matches the live supertype graphs",
       oracle_operation: "eengine.dot.supertype" do
      expected = supertype_graphs
      %w[child base].each do |name|
        Dir.mktmpdir("eengine-oracle-") do |dir|
          eengine_dot(dir, "-graph", "supertype", "-mode", "arm_longform",
                      "-schema", small, "-entity", name)
          live = File.read(File.join(dir, "#{name}-supertype.dot"))
          expect(OracleHelper.supertype_graph(live))
            .to eq(expected.fetch("#{name}-supertype.json")), name
        end
      end
    end
  end
end
