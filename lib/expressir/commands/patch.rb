# frozen_string_literal: true

module Expressir
  module Commands
    # `expressir patch` (eengine `--patch` parity): apply a patch
    # schema (DELETE / RENAME / replace-or-add declarations) to a
    # base EXPRESS file and write the patched schema pretty-printed
    # with the Expressir patch banner.
    class Patch < Base
      def run(base_path, patch_path)
        # Name matching only — the applier never dereferences. A
        # RENAME rewrites the declaration id only; references keep the
        # old name (eengine's shared declaration objects follow the
        # rename — the divergence is recorded in
        # docs/_guides/compat/oracle-verification.adoc).
        repository = Expressir::Express::Parser.from_file(base_path,
                                                          skip_references: true)
        patch_text = File.read(patch_path)
        schema = Expressir::Express::PatchSchema.apply(repository, patch_text)

        formatter = Expressir::Express::PrettyFormatter.new
        output = +"-- -*- Mode: Express; Base: 10 -*-\n\n"
        output << "(* Schema Patched by Expressir #{Expressir::VERSION}\n"
        output << "       patch: #{patch_path}\n"
        output << "*)\n\n"
        output << "(* File: #{base_path} *)\n"
        output << "(* Schema: #{schema.id} *)\n"
        output << formatter.format(repository)

        destination = options[:output] || base_path.sub(/\.exp\z/i, "-patched.exp")
        File.write(destination, output)
        say "patched schema written to #{destination}"
      end
    end
  end
end
