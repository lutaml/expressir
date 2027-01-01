# frozen_string_literal: true

require "json"
require "yaml"

module Expressir
  # Vertical profile definitions (#1069): lightweight manifests under
  # `profiles/` naming the target standards, required checks, expected
  # artifacts and honest boundaries of an industry vertical (DPP/ESPR,
  # AP242, IFC/IDS). A profile composes the generic engine — parser,
  # checker, Part 21 validator, P28 binding, interop exporters and the
  # validation receipt — and adds no new semantics of its own.
  module Profiles
    autoload :Manifest, "#{__dir__}/profiles/manifest"
    autoload :Report, "#{__dir__}/profiles/report"
    autoload :Runner, "#{__dir__}/profiles/runner"

    MANIFEST_DIR = "profiles"

    module_function

    def manifest_dir
      Expressir.root_path.join(MANIFEST_DIR)
    end

    def manifest_paths
      Dir[manifest_dir.join("*.yaml").to_s]
    end

    def names
      manifest_paths.map { |path| File.basename(path, ".yaml") }
    end

    def load(name)
      Manifest.load_file(manifest_path(name))
    end

    def manifest_path(name)
      path = manifest_dir.join("#{name}.yaml")
      return path if path.file?

      raise Expressir::InvalidOptionError.new(
        "profile",
        name,
        valid_options: names,
      )
    end

    def all
      manifest_paths.map { |path| Manifest.load_file(path) }
    end
  end
end
