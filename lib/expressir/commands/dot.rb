# frozen_string_literal: true

require "thor"

module Expressir
  module Commands
    # `expressir dot` (eengine `--dot` parity): write a GraphViz dot
    # graph for the EXPRESS schema at PATH.
    #
    # Graphs:
    #   interface — schema dependency graph (InterfaceDot): USE/REFERENCE
    #               edges with --iface, --depth, --prune.
    #   path      — entity/SELECT path through --entity declarations
    #               (PathDot).
    #   supertype — the supertype tree of --entity (SupertypeDot).
    #   schema    — the per-schema declaration inventory (SchemaDot).
    #   data      — the population graph of --population (DataDot);
    #               `population` is accepted as an alias for `data`.
    #
    # interface/path/supertype/schema parse the interface closure of PATH
    # (same-dir by default, or --manifest / --stepmod). Output goes to
    # stdout unless --output is given.
    class Dot < Base
      GRAPHS = %w[interface path supertype schema data].freeze
      GRAPH_ALIASES = { "population" => "data" }.freeze
      COLORS = %w[red blue green yellow cyan magenta orange].freeze
      IFACES = %w[use ref both].freeze

      def run(path)
        @path = path
        ensure_file!(path)
        dialect_option
        graph = resolve_graph
        validate_options!
        text = graph == "data" ? data_graph : schema_graph(graph)
        write_output(text)
      rescue Expressir::Error, Expressir::Express::Error::ExpressError => e
        raise Thor::Error, "expressir: #{e.message}"
      end

      private

      def resolve_graph
        raw = options[:graph]
        value = raw.nil? || raw.to_s.empty? ? "interface" : raw.to_s.downcase
        value = GRAPH_ALIASES.fetch(value, value)
        unless GRAPHS.include?(value)
          raise Thor::Error,
                "graph must be one of: #{GRAPHS.join(', ')} (got '#{raw}')"
        end
        value
      end

      def validate_options!
        depth_option if options[:depth]
        if options[:iface] && !options[:iface].to_s.empty? &&
            !IFACES.include?(options[:iface].to_s.downcase)
          raise Thor::Error, "iface must be one of: #{IFACES.join(', ')}"
        end

        %i[uf_color rf_color sub_color super_color attribute_color
           select_color].each do |key|
          color_option(key) if options[key]
        end
      end

      def schema_graph(graph)
        unless ParityInputs.schema_declared?(@path)
          raise Thor::Error, "expressir: no schema in #{@path}"
        end

        if options[:population] && !options[:population].to_s.empty?
          raise Thor::Error, "--population is only valid with --graph data"
        end

        @repository = ParityInputs.closure_repository(
          @path,
          manifest: options[:manifest],
          stepmod: options[:stepmod],
          dialect: options[:dialect],
        )
        schema = ParityInputs.select_root_schema(@repository, @path,
                                                 options[:schema])

        case graph
        when "interface" then interface_graph(schema)
        when "path" then path_graph(schema)
        when "supertype" then supertype_graph
        when "schema" then Expressir::Express::SchemaDot.new(schema).write
        end
      end

      def interface_graph(schema)
        kwargs = {}
        if options[:iface] && !options[:iface].to_s.empty?
          iface = options[:iface].to_s.downcase
          unless IFACES.include?(iface)
            raise Thor::Error, "iface must be one of: #{IFACES.join(', ')}"
          end

          kwargs[:iface] = iface.to_sym
        end
        kwargs[:uf_color] = color_option(:uf_color) if options[:uf_color]
        kwargs[:rf_color] = color_option(:rf_color) if options[:rf_color]
        depth = depth_option
        kwargs[:depth] = depth if depth
        prune = list_option(:prune)
        kwargs[:prune] = prune if prune
        Expressir::Express::InterfaceDot.new(schema, @repository, **kwargs).write
      end

      def path_graph(schema)
        names = entity_names
        if names.empty?
          raise Thor::Error, "--graph path requires --entity NAME[,NAME...]"
        end

        validate_declarations!(names)
        kwargs = {}
        {
          sub_color: :sub_color,
          super_color: :super_color,
          attribute_color: :attribute_color,
          select_color: :select_color,
        }.each do |key, option|
          kwargs[key] = color_option(option) if options[option]
        end
        Expressir::Express::PathDot.new(schema, names, @repository, **kwargs).write
      end

      def supertype_graph
        name = entity_names.first
        raise Thor::Error, "--graph supertype requires --entity NAME" unless name

        entity = entity_by_name(name)
        unless entity
          raise Thor::Error, "expressir: entity '#{name}' not found in #{@path}"
        end

        Expressir::Express::SupertypeDot.new(entity, @repository).write
      end

      def data_graph
        population_path = options[:population]
        if population_path.nil? || population_path.to_s.empty?
          raise Thor::Error, "--graph data requires --population FILE"
        end

        ensure_file!(population_path, label: "population file")
        unless ParityInputs.schema_declared?(@path)
          raise Thor::Error, "expressir: no schema in #{@path}"
        end

        # PATH stays the required schema input (eengine --dot always takes
        # -schema): parse it so an unreadable schema still fails, without
        # resolving its interface closure (the population graph draws the
        # population only).
        parse_schema_file(@path)
        population = parse_population(population_path)
        name = File.basename(population_path, File.extname(population_path))
        Expressir::Express::DataDot.new(population, name: name).write
      end

      def parse_schema_file(path)
        repository = Expressir::Express::Parser.from_file(
          path, skip_references: true, dialect: options[:dialect]
        )
        raise Thor::Error, "expressir: no schema in #{path}" if repository.schemas.empty?

        repository
      end

      def parse_population(path)
        Expressir::P21::Parser.parse_file(path)
      rescue StandardError => e
        raise Thor::Error,
              "expressir: failed to parse population #{path}: #{e.message}"
      end

      def entity_names
        options[:entity].to_s.split(",").map(&:strip).reject(&:empty?)
      end

      def validate_declarations!(names)
        index = declarations_by_name
        missing = names.reject { |name| index.key?(name.downcase) }
        return if missing.empty?

        raise Thor::Error,
              "expressir: declaration(s) not found in #{@path}: " \
              "#{missing.join(', ')}"
      end

      def declarations_by_name
        @declarations_by_name ||= begin
          index = {}
          @repository.schemas.compact.each do |schema|
            (Array(schema.entities) + Array(schema.types)).each do |decl|
              index[decl.id.to_s.downcase] ||= decl
            end
          end
          index
        end
      end

      def entity_by_name(name)
        @repository.schemas.compact.each do |schema|
          found = Array(schema.entities).find do |entity|
            entity.id.to_s.casecmp?(name.to_s)
          end
          return found if found
        end
        nil
      end

      def list_option(key)
        raw = options[key]
        return nil if raw.nil?

        values = raw.to_s.split(",").map(&:strip).reject(&:empty?)
        values.empty? ? nil : values
      end

      def depth_option
        raw = options[:depth]
        return nil if raw.nil? || raw.to_s.empty?

        depth = Integer(raw.to_s, 10)
        unless depth >= 1
          raise Thor::Error, "depth must be a positive integer (got '#{raw}')"
        end

        depth
      rescue ArgumentError
        raise Thor::Error, "depth must be a positive integer (got '#{raw}')"
      end

      def color_option(key)
        value = options[key].to_s.downcase
        unless COLORS.include?(value)
          raise Thor::Error,
                "#{key} must be one of: #{COLORS.join(', ')} (got '#{options[key]}')"
        end
        value.to_sym
      end
    end
  end
end
