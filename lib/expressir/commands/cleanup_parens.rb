# frozen_string_literal: true

module Expressir
  module Commands
    # `expressir cleanup-parens` (eengine `--cleanup_parens` parity):
    # minimize redundant parentheses in the entity where rules and
    # write the schema back out (`<name>-paren-clean.exp`).
    class CleanupParens < Base
      def run(path)
        repository = Expressir::Express::Parser.from_file(path,
                                                          skip_references: true)
        repository.schemas.each { |schema| Expressir::Express::CleanupParens.call(schema) }

        formatter = Expressir::Express::PrettyFormatter.new
        output = +"-- -*- Mode: EXPRESS; Base: 10 -*-\n\n"
        output << "(* Paren-cleaned by Expressir #{Expressir::VERSION} *)\n\n"
        output << formatter.format(repository)

        destination = options[:output] || path.sub(/\.exp\z/i, "-paren-clean.exp")
        File.write(destination, output)
        say "paren-clean schema written to #{destination}"
      end
    end
  end
end
