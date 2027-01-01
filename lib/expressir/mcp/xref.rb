# frozen_string_literal: true

module Expressir
  module Mcp
    # The eengine-style cross-reference report over an EXPRESS schema and
    # a Part 21 population. The native core renders it when the extension
    # binds `xref`; the Ruby port below walks the parsed model and
    # population so the tool works on the no-native lane too.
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

      def ruby_report(model, population)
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
        out = "/* Schemata: #{schemata.join(',')} */\n\n"
        sections = if population.sections.empty?
                     [[nil, instances.keys]]
                   else
                     population.sections.map { |section| [section.name, section.instance_ids] }
                   end
        sections.each do |name, ids|
          out << RULE << "\n"
          out << "-- Name: '#{name}'\n" if name
          out << "\n"
          ids.each do |id|
            record = instances[id]
            next unless record

            out << SEP << "\n"
            write_instance(out, id, record, display, entity_table, memo)
            out << refs_line(id, used_in, order, display) << "\n"
          end
        end
        out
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

      def write_instance(out, id, record, display, entity_table, memo)
        if record.is_a?(Expressir::P21::ComplexRecord)
          out << "#{id}=(#{display[id]})\n"
          record.records.each do |part|
            keyword = part.keyword.to_s.upcase
            out << "    -- #{capitalize(keyword)}\n"
            chain = file_attribs(keyword.downcase, entity_table, memo)
            chain.map { |_, attribute| attribute }.zip(Array(part.params)).each do |attribute, value|
              out << "    #{attribute}: #{write_value(value, display)}\n"
            end
          end
        else
          keyword = record.keyword.to_s.upcase
          out << "#{id}=#{keyword}\n"
          chain = file_attribs(keyword.downcase, entity_table, memo)
          chain.zip(Array(record.params)).each do |(owner, attribute), value|
            out << "    #{owner}.#{attribute.to_s.downcase}: " \
                   "#{write_value(value, display)}\n"
          end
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

      def refs_line(id, used_in, order, display)
        refs = used_in.fetch(id, []).dup
        refs.sort_by! { |ref_id| order.fetch(ref_id, order.size) }
        refs.reverse!
        refs.uniq!
        return "  refs: <<None>>" if refs.empty?

        rendered = refs.map do |ref_id|
          display.key?(ref_id) ? "#{ref_id}<#{display[ref_id]}>" : ref_id
        end
        "  refs: #{rendered.join(',')}"
      end

      def capitalize(name)
        lowered = name.to_s.downcase
        return lowered if lowered.empty?

        lowered[0].upcase + lowered[1..]
      end
    end
  end
end
