# frozen_string_literal: true

require "thor"

module Expressir
  module Commands
    # `expressir p28` (TODO.p28/05): the ISO 10303-28 binding faces —
    # XSD derivation (clause 7 default, clauses 8/10 configured),
    # population -> uos XML (clause 9), and uos XML -> Part 21.
    class P28 < Thor
      desc "xsd SCHEMA",
           "Derive the ISO 10303-28 XML Schema (clause 7; clauses 8/10 configured)"
      method_option :output, type: :string, aliases: "-o",
                             desc: "Output path (defaults to stdout)"
      method_option :configuration, type: :string,
                                    desc: "Clause 10 configuration XML file"
      method_option :embed_base, type: :boolean, default: false,
                                 desc: "Inline the Base XML Schema components"
      def xsd(schema_path)
        schema = first_schema(schema_path)
        config = load_configuration(options[:configuration]) ||
          Expressir::P28::Configuration.empty
        xml = Expressir::P28::Xsd.format(
          schema, configuration: config,
                  inline_base: options[:embed_base]
        )
        write_output(xml)
      end

      desc "emit SCHEMA POPULATION",
           "Write the clause 9 uos XML for a Part 21 population"
      method_option :output, type: :string, aliases: "-o",
                             desc: "Output path (defaults to stdout)"
      method_option :configuration, type: :string,
                                    desc: "Clause 10 configuration XML file"
      method_option :configuration_ref, type: :string,
                                        desc: "uos configuration attribute (9.2.6.1)"
      method_option :id, type: :string, default: "uos01",
                         desc: "uos id attribute"
      method_option :schema_ref, type: :string,
                                 desc: "express id referenced by the uos (9.2.6.2)"
      method_option :prefix, type: :string,
                             desc: "Target-namespace prefix (default: schema word initials)"
      method_option :target_namespace, type: :string,
                                       desc: "Target namespace URI"
      def emit(schema_path, population_path)
        schema = first_schema(schema_path)
        population = Expressir::P21::Parser.parse_file(population_path)
        config = load_configuration(options[:configuration])
        xml = Expressir::P28::Uos.emit(
          population, schema,
          id: options[:id],
          schema_ref: options[:schema_ref],
          target_namespace: options[:target_namespace],
          prefix: options[:prefix] ||
            Expressir::P28::Uos.default_prefix(schema),
          configuration: config,
          configuration_ref: options[:configuration_ref]
        )
        write_output(xml)
      end

      desc "parse SCHEMA XML",
           "Read a clause 9 uos XML document into Part 21 text"
      method_option :output, type: :string, aliases: "-o",
                             desc: "Output path (defaults to stdout)"
      method_option :configuration, type: :string,
                                    desc: "Clause 10 configuration XML file"
      method_option :stpz, type: :boolean, default: false,
                           desc: "Write a .stpz ZIP archive (ISO-10303.p21 root)"
      def parse(schema_path, xml_path)
        schema = first_schema(schema_path)
        config = load_configuration(options[:configuration])
        population = Expressir::P28::Uos.parse(
          File.read(xml_path), schema, configuration: config
        )
        with_header = with_header(population, schema)
        if options[:stpz]
          raise Thor::Error, "--stpz requires --output" unless options[:output]

          File.binwrite(
            options[:output],
            Expressir::P21::Writer.emit_archive(with_header),
          )
          say "written to #{options[:output]}"
        else
          write_output(Expressir::P21::Writer.emit(with_header))
        end
      end

      def self.exit_on_failure?
        true
      end

      private

      def first_schema(path)
        repo = Expressir::Express::Parser.from_file(path)
        schema = repo.schemas.first
        raise Thor::Error, "no schema in #{path}" unless schema

        schema
      end

      def load_configuration(path)
        return nil unless path

        Expressir::P28::Configuration.parse(File.read(path))
      end

      # The uos faces carry instances only; a Part 21 file needs a
      # header for the P21 parser (FILE_NAME and FILE_SCHEMA).
      def with_header(population, schema)
        return population unless population.header.empty?

        header = {
          "FILE_NAME" => [
            "expressir.p21", "1970-01-01T00:00:00", [""], [""], "", "", ""
          ],
          "FILE_SCHEMA" => [[schema.id.to_s.upcase]],
        }
        Expressir::P21::Population.new(
          header: header, instances: population.instances,
          sections: population.sections, anchors: population.anchors,
          references: population.references
        )
      end

      def write_output(content)
        if options[:output]
          File.write(options[:output], content)
          say "written to #{options[:output]}"
        else
          $stdout.write(content)
        end
      end

      def say(message)
        $stdout.puts(message)
      end
    end
  end
end
