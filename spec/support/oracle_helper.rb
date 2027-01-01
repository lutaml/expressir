# frozen_string_literal: true

require "json"
require "open3"

# Shared helpers for the oracle differential specs (issue #1067):
# binary resolution, oracle invocation, output normalization and
# access to the committed golden fixtures. The differential specs are
# gated on the oracle binaries; the fixture-level expectations under
# spec/fixtures/oracle/ are checked without any binary present.
module OracleHelper
  FIXTURES = "spec/fixtures/oracle"
  DECL_KINDS = %w[
    CONSTANT TYPE ENTITY SUBTYPE_CONSTRAINT FUNCTION RULE PROCEDURE
  ].freeze
  DECL_KIND_PATTERN = DECL_KINDS.join("|")

  module_function

  def fixture(*parts)
    File.join(Expressir.root.to_s, FIXTURES, *parts)
  end

  def eengine_fixture(*parts)
    fixture("eengine", *parts)
  end

  def eep_fixture(*parts)
    fixture("eep", *parts)
  end

  def eengine_bin
    explicit = ENV.fetch("EENGINE_BIN", nil)
    return executable_or_nil(explicit) unless explicit.nil? || explicit.empty?

    [
      File.join(Expressir.root.to_s, "tmp", "oracle", "eengine"),
      File.join(Dir.home, "bin", "eengine"),
      on_path("eengine"),
    ].compact.find { |path| File.executable?(path) }
  end

  def eep_bin
    explicit = ENV.fetch("EEP_BIN", nil)
    return executable_or_nil(explicit) unless explicit.nil? || explicit.empty?

    [
      File.join(Expressir.root.to_s, "tmp", "oracle", "eep"),
      File.join(Dir.home, "bin", "eep"),
      on_path("eep"),
    ].compact.find { |path| File.executable?(path) }
  end

  def executable_or_nil(path)
    File.executable?(path) ? path : nil
  end

  def on_path(name)
    ENV.fetch("PATH", "").split(File::PATH_SEPARATOR)
      .map { |dir| File.join(dir, name) }
      .find { |candidate| File.executable?(candidate) }
  end

  def run(bin, *args, chdir: nil)
    options = {}
    options[:chdir] = chdir if chdir
    Open3.capture3(bin.to_s, *args.map(&:to_s), **options)
  end

  # The digraph body of a GraphViz file: eengine and expressir write the
  # same DOT body behind different comment headers, so the differential
  # compares non-comment, non-blank lines.
  def dot_body(text)
    text.lines.map(&:rstrip)
      .reject { |line| line.strip.empty? || line.lstrip.start_with?("//") }
      .join("\n")
  end

  # Canonical structure of a supertype graph: digraph name, node id →
  # label, clusters (duplicate `subgraph cluster_X` blocks merged, which
  # is how Graphviz reads them) and edges. eengine 5.1.0 emits one
  # subgraph block per entity while expressir groups entities per
  # schema; the canonical form is identical.
  def supertype_graph(text)
    {
      "digraph" => text[/\Adigraph\s+(\w+)\s*\{/, 1],
      "nodes" => text.scan(/^\s*(\w+)\s+\[label="([^"]+)"\]\s*;/).to_h.sort.to_h,
      "clusters" => supertype_clusters(text),
      "edges" => text.scan(/^\s*(\w+)\s*->\s*(\w+)\s*;/).map { |a, b| "#{a} -> #{b}" }.sort,
    }
  end

  def supertype_clusters(text)
    result = {}
    text.scan(/subgraph\s+(cluster_\w+)\s*\{(.*?)\n\s*\}/m) do |cluster, body|
      key = cluster.delete_prefix("cluster_")
      nodes = body.scan(/^\s*(\w+)\s+\[label="([^"]+)"\]\s*;/).map(&:last)
      (result[key] ||= []).concat(nodes)
    end
    result.transform_values(&:sort).sort.to_h
  end

  # The EXPRESS text after an oracle provenance header: from the
  # `SCHEMA` line onward, trailing whitespace stripped.
  def express_body(text)
    lines = text.lines.map(&:rstrip)
    index = lines.index { |line| line.match?(/\A\s*SCHEMA\s+/i) }
    raise "no SCHEMA line in oracle output" unless index

    lines[index..].join("\n")
  end

  # PrettyGate structural fingerprint of the first schema in an EXPRESS
  # text, in JSON-normalizable form (string keys and values).
  def fingerprint(text)
    repository = Expressir::Express::Parser.from_exp(text, skip_references: true)
    jsonable(Expressir::Express::PrettyGate.fingerprint(repository.schemas.first))
  end

  def jsonable(value)
    JSON.parse(JSON.generate(value))
  end

  # Parse eengine's `EXPRESS_<mode>_comparison_results.txt` into the
  # declaration-level notes it reports: added/removed declarations and
  # the modified declarations with their inner change lines.
  def eengine_compare(text)
    added = []
    removed = []
    modified = []
    current = nil
    text.each_line do |line|
      stripped = line.rstrip
      kind = DECL_KIND_PATTERN
      if (match = stripped.match(/\AAdd (#{kind}) '([^']+)'\z/i))
        added << [match[1].downcase, match[2].downcase]
      elsif (match = stripped.match(/\ARemove (#{kind}) '([^']+)'\z/i))
        removed << [match[1].downcase, match[2].downcase]
      elsif (match = stripped.match(/\AComparing (#{kind}) (\w+)\z/i))
        current = { "kind" => match[1].downcase, "name" => match[2].downcase, "changes" => [] }
      elsif stripped.start_with?("End Comparing ")
        modified << current if current
        current = nil
      elsif current && !stripped.strip.empty?
        current["changes"] << stripped.strip.downcase
      end
    end
    {
      "added" => added.sort,
      "removed" => removed.sort,
      "modified" => modified.map do |entry|
        entry.merge("changes" => entry["changes"].sort)
      end.sort_by { |entry| [entry["kind"], entry["name"]] },
    }
  end

  # Structural inventory of an expressir schema in JSON-normalizable
  # form (lowercased ids; builtin type names lowercased): the shape the
  # eengine pretty/patch and EEP pretty/XML differentials compare.
  BUILTINS = %w[integer real number string boolean logical binary].freeze

  def model_inventory(schema)
    {
      "schema" => schema.id.to_s.downcase,
      "types" => Array(schema.types).map { |type| model_type_entry(type) }
        .sort_by { |entry| entry["name"] },
      "entities" => Array(schema.entities).map { |entity| model_entity_entry(entity) }
        .sort_by { |entry| entry["name"] },
      "functions" => Array(schema.functions).map { |function| model_function_entry(function) }
        .sort_by { |entry| entry["name"] },
    }
  end

  def model_type_entry(type)
    underlying = type.underlying_type
    case underlying
    when Expressir::Model::DataTypes::Enumeration
      {
        "name" => type.id.downcase,
        "kind" => "enumeration",
        "detail" => Array(underlying.items).map { |item| item.id.to_s.downcase }.sort,
      }
    when Expressir::Model::DataTypes::Select
      {
        "name" => type.id.downcase,
        "kind" => "select",
        "detail" => Array(underlying.items).map { |item| reference_name(item) }.sort,
      }
    else
      {
        "name" => type.id.downcase,
        "kind" => "builtintype",
        "detail" => type_shape(underlying)["name"],
      }
    end
  end

  def model_entity_entry(entity)
    {
      "name" => entity.id.downcase,
      "supertypes" => Array(entity.subtype_of).map { |ref| reference_name(ref) }.sort,
      "attributes" => Array(entity.attributes)
        .select { |attribute| attribute.instance_of?(Expressir::Model::Declarations::Attribute) }
        .map { |attribute| model_attribute_entry(attribute) },
    }
  end

  def model_attribute_entry(attribute)
    {
      "name" => attribute.id.downcase,
      "optional" => attribute.optional == true,
      "type" => type_shape(attribute.type),
    }
  end

  def model_function_entry(function)
    {
      "name" => function.id.downcase,
      "parameters" => Array(function.parameters).map do |param|
        { "name" => param.id.downcase, "type" => type_shape(param.type)["name"] }
      end,
      "return" => type_shape(function.return_type)["name"],
    }
  end

  def type_shape(node)
    case node
    when Expressir::Model::DataTypes::Integer then { "kind" => "builtintype", "name" => "integer" }
    when Expressir::Model::DataTypes::Real then { "kind" => "builtintype", "name" => "real" }
    when Expressir::Model::DataTypes::Number then { "kind" => "builtintype", "name" => "number" }
    when Expressir::Model::DataTypes::String then { "kind" => "builtintype", "name" => "string" }
    when Expressir::Model::DataTypes::Boolean then { "kind" => "builtintype", "name" => "boolean" }
    when Expressir::Model::DataTypes::Logical then { "kind" => "builtintype", "name" => "logical" }
    when Expressir::Model::DataTypes::Binary then { "kind" => "builtintype", "name" => "binary" }
    when Expressir::Model::DataTypes::Set, Expressir::Model::DataTypes::List,
         Expressir::Model::DataTypes::Array, Expressir::Model::DataTypes::Bag
      {
        "kind" => "aggregate",
        "aggregate" => node.class.name.split("::").last.upcase,
        "lower" => bound_text(node.bound1),
        "upper" => bound_text(node.bound2),
        "base" => reference_name(node.base_type),
      }
    else
      name = reference_name(node)
      if BUILTINS.include?(name)
        { "kind" => "builtintype", "name" => name }
      else
        { "kind" => "typename", "name" => name }
      end
    end
  end

  def bound_text(bound)
    return "?" if bound.nil?
    return bound.value.to_s if bound.respond_to?(:value) && !bound.value.nil?

    reference_name(bound)
  end

  def reference_name(node)
    return "" if node.nil?
    return node.id.to_s.downcase if node.respond_to?(:id) && node.id

    case node
    when Expressir::Model::DataTypes::Integer then "integer"
    when Expressir::Model::DataTypes::Real then "real"
    when Expressir::Model::DataTypes::Number then "number"
    when Expressir::Model::DataTypes::String then "string"
    when Expressir::Model::DataTypes::Boolean then "boolean"
    when Expressir::Model::DataTypes::Logical then "logical"
    when Expressir::Model::DataTypes::Binary then "binary"
    else node.to_s.downcase
    end
  end

  # eengine's validate run-op (5.1.0 and 5.0.20-Beta1) calls load-file
  # without binding *parse-mode*, so --validate aborts in schedule-load
  # with this message before any population validation runs.
  def eengine_validate_defect?(text)
    text.include?("*PARSE-MODE* has invalid value NIL")
  end
end
