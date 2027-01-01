# frozen_string_literal: true

module Expressir
  module Mcp
    # The eengine-style cross-reference report over an EXPRESS schema and
    # a Part 21 population. The native core renders it when the extension
    # binds `xref`; the Ruby port below walks the parsed model and
    # population so the tool works on the no-native lane too.
    #
    # `ruby_structure` exposes the same walk as structured data; the
    # CLI's human and JSON report formats render from it.
    module Xref
      RULE = "/* ================================================== */"
      SEP = "--------------------------------------------------"

      module_function

      def report(schema_source, population_source)
        core = Expressir::Express::Core
        if core.bind?(:xref)
          return [core.xref(schema_source, population_source), "native"]
        end

        model = Expressir::Express::Parser.from_exp(schema_source)
        population = Expressir::P21::Parser.parse(population_source)
        [ruby_report(model, population), "ruby"]
      end

      # Structured cross-reference data: schemata, sections and per
      # instance the rendered entity, declaration parts with their
      # attributes, and the instances referencing it (in the report's
      # reverse instance order).
      def structure(schema_source, population_source)
        model = Expressir::Express::Parser.from_exp(schema_source)
        population = Expressir::P21::Parser.parse(population_source)
        ruby_structure(model, population)
      end

      def ruby_report(model, population)
        render_ruby_report(ruby_structure(model, population))
      end

      def ruby_structure(model, population)
        schemata = Inputs.model_schemas(model).map { |schema| schema.id.to_s.upcase }
        entity_table = build_entity_table(model)
        instances = population.instances
        display = instances.to_h do |id, record|
          [id, instance_display(record)]
        end
        order = {}
        instances.each_key.with_index { |id, index| order[id] = index }
        used_in = build_used_in(instances)
        memo = {}
        sections = if population.sections.empty?
                     [[nil, instances.keys]]
                   else
                     population.sections.map { |section| [section.name, section.instance_ids] }
                   end
        {
          "schemata" => schemata,
          "sections" => sections.map do |name, ids|
            entries = ids.filter_map do |id|
              record = instances[id]
              next unless record

              instance_structure(id, record, display, entity_table, memo,
                                 used_in, order)
            end
            { "name" => name, "instances" => entries }
          end,
        }
      end

      # Human-readable text report: a header with the schema list and
      # instance count, then one block per instance with owner-qualified
      # attributes and the referencing instances (`refs: none` when
      # unreferenced).
      def human_report(model, population)
        render_human(ruby_structure(model, population))
      end

      def render_human(structure)
        total = structure["sections"].sum { |section| section["instances"].size }
        out = "Schemata: #{structure['schemata'].join(', ')}\n"
        out << "Instances: #{total}\n"
        structure["sections"].each do |section|
          out << "\n"
          out << "Section: '#{section['name']}'\n" if section["name"]
          section["instances"].each do |instance|
            out << "\n" unless out.end_with?("\n\n")
            write_human_instance(out, instance)
          end
        end
        out
      end

      def render_ruby_report(structure)
        out = "/* Schemata: #{structure['schemata'].join(',')} */\n\n"
        structure["sections"].each do |section|
          out << RULE << "\n"
          out << "-- Name: '#{section['name']}'\n" if section["name"]
          out << "\n"
          section["instances"].each do |instance|
            out << SEP << "\n"
            write_instance(out, instance)
            out << refs_line(instance) << "\n"
          end
        end
        out
      end

      def instance_structure(id, record, display, entity_table, memo, used_in,
                             order)
        complex = record.is_a?(Expressir::P21::ComplexRecord)
        parts = if complex
                  record.records.map do |part|
                    keyword = part.keyword.to_s.upcase
                    part_structure(keyword,
                                   file_attribs(keyword.downcase, entity_table, memo),
                                   Array(part.params), display)
                  end
                else
                  keyword = record.keyword.to_s.upcase
                  [part_structure(keyword,
                                  file_attribs(keyword.downcase, entity_table, memo),
                                  Array(record.params), display)]
                end
        {
          "id" => id,
          "entity" => display[id],
          "complex" => complex,
          "parts" => parts,
          "refs" => refs_structure(id, used_in, order, display),
        }
      end

      def part_structure(keyword, chain, params, display)
        {
          "entity" => keyword,
          "attributes" => chain.zip(params).map do |(owner, attribute), value|
            {
              "owner" => owner.to_s,
              "name" => attribute.to_s,
              "value" => write_value(value, display),
            }
          end,
        }
      end

      def refs_structure(id, used_in, order, display)
        refs = used_in.fetch(id, []).dup
        refs.sort_by! { |ref_id| order.fetch(ref_id, order.size) }
        refs.reverse!
        refs.uniq!
        refs.map do |ref_id|
          { "id" => ref_id, "entity" => display[ref_id] }
        end
      end

      def write_human_instance(out, instance)
        label = if instance["complex"]
                  "(#{instance['entity']})"
                else
                  instance["entity"]
                end
        out << "#{instance['id']}=#{label}\n"
        instance["parts"].each do |part|
          out << "  -- #{part['entity']}\n" if instance["complex"]
          part["attributes"].each do |attribute|
            out << "  #{attribute['owner']}." \
                   "#{attribute['name'].to_s.downcase}: #{attribute['value']}\n"
          end
        end
        out << "  refs: #{human_refs(instance['refs'])}\n"
      end

      def human_refs(refs)
        return "none" if refs.empty?

        refs.map do |ref|
          ref["entity"] ? "#{ref['id']}<#{ref['entity']}>" : ref["id"]
        end.join(", ")
      end

      def write_instance(out, instance)
        if instance["complex"]
          out << "#{instance['id']}=(#{instance['entity']})\n"
          instance["parts"].each do |part|
            out << "    -- #{capitalize(part['entity'])}\n"
            part["attributes"].each do |attribute|
              out << "    #{attribute['name']}: #{attribute['value']}\n"
            end
          end
        else
          part = instance["parts"].first
          out << "#{instance['id']}=#{part['entity']}\n"
          part["attributes"].each do |attribute|
            out << "    #{attribute['owner']}." \
                   "#{attribute['name'].to_s.downcase}: " \
                   "#{attribute['value']}\n"
          end
        end
      end

      def refs_line(instance)
        refs = instance["refs"]
        return "  refs: <<None>>" if refs.empty?

        rendered = refs.map do |ref|
          ref["entity"] ? "#{ref['id']}<#{ref['entity']}>" : ref["id"]
        end
        "  refs: #{rendered.join(',')}"
      end

      def build_entity_table(model)
        table = {}
        Inputs.model_schemas(model).each do |schema|
          Array(schema.entities).each do |entity|
            next unless entity.id

            supers = Array(entity.subtype_of).filter_map do |ref|
              ref.respond_to?(:id) ? ref.id : ref
            end
            explicit = Array(entity.attributes).filter_map do |attribute|
              attribute.id if attribute.kind.to_s.upcase == "EXPLICIT"
            end
            table[entity.id.downcase] = {
              name: entity.id.upcase,
              supers: supers,
              explicit: explicit,
            }
          end
        end
        table
      end

      def file_attribs(lower, entities, memo)
        info = entities[lower]
        return [] unless info
        return memo[lower] if memo.key?(lower)

        memo[lower] = []
        chain = []
        info[:supers].each do |sup|
          chain.concat(file_attribs(sup.to_s.downcase, entities, memo))
        end
        info[:explicit].each { |attribute| chain << [info[:name], attribute] }
        memo[lower] = chain
      end

      def instance_display(record)
        if record.is_a?(Expressir::P21::ComplexRecord)
          record.records.map { |part| part.keyword.to_s.upcase }.sort.join("+")
        else
          record.keyword.to_s.upcase
        end
      end

      def build_used_in(instances)
        used_in = Hash.new { |hash, key| hash[key] = [] }
        instances.each do |id, record|
          records = if record.is_a?(Expressir::P21::ComplexRecord)
                      record.records
                    else
                      [record]
                    end
          found = []
          records.each do |part|
            Array(part.params).each { |param| collect_refs(param, found) }
          end
          # One instance referencing the same target several times is one
          # used-in entry; uniq is a hash pass (was an Array#include? scan
          # per reference, quadratic on reference-heavy populations).
          found.uniq.each { |target| used_in[target] << id }
        end
        used_in
      end

      def collect_refs(value, out)
        case value
        when String
          out << value if value.match?(/\A#\d+\z/)
        when Array
          value.each { |item| collect_refs(item, out) }
        when Expressir::P21::TypedValue
          collect_refs(value.value, out)
        end
      end

      def write_value(value, display)
        case value
        when :unset then "$"
        when :derived then "*"
        when Expressir::P21::Enumeration then ".#{value.name.to_s.upcase}."
        when Expressir::P21::Binary then value.hex.to_s
        when Expressir::P21::TypedValue
          "#{value.keyword.to_s.upcase}(#{write_params(value.value, display)})"
        when String
          if value.match?(/\A#\d+\z/)
            display.key?(value) ? "#{value}<#{display[value]}>" : value
          else
            "'#{value.gsub("'", "''")}'"
          end
        when Array then "(#{value.map { |item| write_value(item, display) }.join(',')})"
        else value.to_s
        end
      end

      def write_params(params, display)
        Array(params).map { |param| write_value(param, display) }.join(",")
      end

      def capitalize(name)
        lowered = name.to_s.downcase
        return lowered if lowered.empty?

        lowered[0].upcase + lowered[1..]
      end
    end
  end
end
