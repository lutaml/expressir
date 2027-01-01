# frozen_string_literal: true

require "spec_helper"
require "tmpdir"

# Corpus differential for the MIM reference-path validator (#88): load
# every module's mapping.yaml from a STEPmod checkout, parse each
# reference path, and validate it against that module's ARM/MIM
# interface closure. Unlike the unit specs (synthetic schemas), this
# exercises the full corpus notation against real schemas and reports
# exactly which module/attribute/step fails.
#
# Opt-in: REFPATH_CORPUS=1 with the checkout at STEPMOD_ROOT (default
# ~/src/mn/iso-10303). Module count bounded by REFPATH_CORPUS_LIMIT.
#
# Classified upstream divergences: mapping entries whose reference
# paths reach a type outside the module's own ARM/MIM interface
# closure. Each entry pins the exact module and finding message so any
# other (unexplained) finding still fails the differential; the
# differential also fails when a classified entry stops firing so the
# ledger cannot go stale. New entries only via a finding with an
# upstream trace.
#
# annotated_3d_model_equivalence_inspection_result: Equivalence_notable_instance
#   .comparing_elements and .compared_elements map
#   MAPPING_OF(External_representation_item). The entity is declared by
#   External_representation_item_arm (ISO/TS 10303-1779, module
#   external_representation_item; MIM counterpart
#   externally_defined_representation_item in
#   External_representation_item_mim). It enters the select family only
#   through the extender module annotated_3d_model_equivalence_shape
#   (ISO/TS 10303-1840), whose arm.exp does
#   USE FROM External_representation_item_arm. The base module's own
#   closure imports neither module, so closure-scoped validation
#   cannot resolve the name; extending the closure with the shape
#   module validates the whole mapping with zero issues
#   (ref_path_module_regression_spec.rb).
CLASSIFIED_DIVERGENCES = [
  {
    module: "annotated_3d_model_equivalence_inspection_result",
    message: "unknown type 'External_representation_item'",
    count: 2,
    reason: "External_representation_item is declared by " \
            "External_representation_item_arm (ISO/TS 10303-1779) and joins " \
            "the extensible select family through the extender module " \
            "annotated_3d_model_equivalence_shape (ISO/TS 10303-1840), which " \
            "imports it; neither module is in the base module's own closure",
  }.freeze,
].freeze

RSpec.describe Expressir::Mapping::RefPath, :production_scale do
  let(:stepmod) do
    ENV.fetch("STEPMOD_ROOT", nil) || File.expand_path("~/src/mn/iso-10303", __dir__)
  end

  let(:limit) { Integer(ENV.fetch("REFPATH_CORPUS_LIMIT", "20"), 10) }

  before do
    skip "STEPmod checkout not present at #{stepmod} (set STEPMOD_ROOT)" unless File.directory?(stepmod)
    skip "set REFPATH_CORPUS=1 to run" unless ENV["REFPATH_CORPUS"]
  end

  it "validates every reference path in the module corpus" do
    modules = Dir.children(File.join(stepmod, "schemas/modules")).sort
      .select { |m| File.exist?(File.join(stepmod, "schemas/modules/#{m}/mapping.yaml")) }
      .first(limit)

    failures = []
    parse_errors = []
    classified_hits = Hash.new(0)
    path_count = 0

    modules.each do |name|
      dir = File.join(stepmod, "schemas/modules/#{name}")
      repo = build_repo(dir)
      next unless repo

      document = Expressir::Mapping.load_file(File.join(dir, "mapping.yaml"))
      Expressir::Mapping.refpaths(document).each do |location, content|
        path_count += 1
        parsed = described_class.parse(content)
        parsed.parse_errors.each do |error|
          parse_errors << "#{name} #{location}: #{error}"
        end
        described_class.validate(parsed, repo).each do |issue|
          classified = CLASSIFIED_DIVERGENCES.find do |entry|
            entry[:module] == name && entry[:message] == issue.message
          end
          if classified
            classified_hits[classified] += 1
            next
          end

          failures << "#{name} #{location} [step #{issue.step}]: #{issue.message}"
        end
      end
    end

    expect(path_count).to be > 0
    expect(parse_errors).to be_empty,
                            "parse errors in #{parse_errors.size} paths; " \
                            "first: #{parse_errors.first}"
    stale = CLASSIFIED_DIVERGENCES.reject do |entry|
      classified_hits[entry] == entry[:count]
    end
    expect(stale).to be_empty,
                     "classified divergence ledger is stale (expected " \
                     "#{CLASSIFIED_DIVERGENCES.map { |e| [e[:module], e[:count]] }.inspect}, " \
                     "observed #{classified_hits.map { |e, n| [e[:module], n] }.inspect}): " \
                     "#{stale.map { |e| e[:reason] }.join(' | ')}"
    expect(failures).to be_empty,
                        "#{failures.size} refpath issues; first: " \
                        "#{failures.first(5).join(' | ')}"
  end

  def build_repo(dir)
    files = [File.join(dir, "arm.exp"), File.join(dir, "mim.exp")]
      .compact.select { |f| File.exist?(f) }
      .flat_map { |root| Expressir::Commands::ParityInputs.closure_paths(root) }
      .uniq.select { |f| File.exist?(f) }
    return nil if files.empty?

    Expressir::Express::Parser.from_files(files)
  rescue StandardError
    # modules with unresolvable closures (missing third-party deps)
    # are out of scope for this differential
    nil
  end
end
