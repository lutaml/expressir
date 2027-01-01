# frozen_string_literal: true

require "spec_helper"

# Focused regression for the classified upstream divergence in
# annotated_3d_model_equivalence_inspection_result (expressir#1095):
# its mapping.yaml maps
# Equivalence_notable_instance.comparing_elements and .compared_elements
# to MAPPING_OF(External_representation_item).
#
# External_representation_item is declared by
# External_representation_item_arm (ISO/TS 10303-1779, module
# external_representation_item; MIM counterpart
# externally_defined_representation_item in
# External_representation_item_mim) and enters the select family only
# through the extender module annotated_3d_model_equivalence_shape
# (ISO/TS 10303-1840), whose arm.exp does
# USE FROM External_representation_item_arm. The base module's own
# ARM/MIM closure imports neither module, so closure-scoped validation
# reports the two classified unknown-type findings; extending the
# closure with the shape module resolves the reference and validates
# every path in the mapping cleanly.
RSpec.describe Expressir::Mapping::RefPath, :production_scale do
  let(:stepmod) do
    ENV.fetch("STEPMOD_ROOT", nil) || File.expand_path("~/src/mn/iso-10303", __dir__)
  end

  let(:module_dir) do
    File.join(stepmod, "schemas/modules/annotated_3d_model_equivalence_inspection_result")
  end

  before do
    skip "STEPmod checkout not present at #{stepmod} (set STEPMOD_ROOT)" unless File.directory?(module_dir)
  end

  def closure_repo(module_names)
    files = module_names.flat_map do |name|
      dir = File.join(stepmod, "schemas/modules", name)
      [File.join(dir, "arm.exp"), File.join(dir, "mim.exp")]
        .select { |f| File.exist?(f) }
    end.flat_map do |root|
      Expressir::Commands::ParityInputs.closure_paths(root)
    end.uniq.select { |f| File.exist?(f) }
    Expressir::Express::Parser.from_files(files)
  end

  def module_issues(repo)
    document = Expressir::Mapping.load_file(File.join(module_dir, "mapping.yaml"))
    Expressir::Mapping.refpaths(document).flat_map do |location, content|
      parsed = described_class.parse(content)
      described_class.validate(parsed, repo)
        .map { |issue| [location, issue.message] }
    end
  end

  it "reports only the two classified External_representation_item findings against the module's own closure" do
    issues = module_issues(closure_repo(["annotated_3d_model_equivalence_inspection_result"]))

    expect(issues.size).to eq(2)
    expect(issues.map(&:last).uniq)
      .to eq(["unknown type 'External_representation_item'"])
    expect(issues.map(&:first).join("\n")).to include("comparing_elements")
    expect(issues.map(&:first).join("\n")).to include("compared_elements")
    expect(issues.map(&:first).join("\n")).to include("Equivalence_notable_instance")
  end

  it "validates cleanly once the extender module closure is included" do
    repo = closure_repo([
                          "annotated_3d_model_equivalence_inspection_result",
                          "annotated_3d_model_equivalence_shape",
                        ])

    expect(module_issues(repo)).to be_empty
  end
end
