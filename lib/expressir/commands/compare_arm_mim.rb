# frozen_string_literal: true

module Expressir
  module Commands
    # `expressir compare-arm-mim` (eengine module-compare parity): the
    # arm.exp and mim.exp pairs compare independently and land in one
    # module.xml-shaped `<changes>` document — `<arm.changes>` /
    # `<mim.changes>` with additions/modifications/deletions sections
    # holding the eengine fragment vocabulary (`<modified.object>` and
    # `<description>`).
    class CompareArmMim < Base
      include Compare::ReportBuilding

      PREFIXES = %w[arm mim].freeze
      SECTIONS = %w[additions modifications deletions].freeze

      def run(base_arm_path, revised_arm_path, base_mim_path, revised_mim_path)
        arm = report_pair(base_arm_path, revised_arm_path)
        mim = report_pair(base_mim_path, revised_mim_path)
        xml = serialize(arm, mim)
        if options[:output]
          File.write(options[:output], xml)
          say "changes document written to #{options[:output]}"
        else
          $stdout.write(xml)
        end
      end

      # Emitted through Moxml directly — same reason as
      # Compare#serialize (lutaml-model's leptris serializer
      # mis-parses dotted element names).
      def serialize(arm, mim)
        ctx = Moxml::Context.new
        doc = ctx.create_document
        root = doc.create_element("changes")
        doc.add_child(root)
        PREFIXES.each do |prefix|
          report = prefix == "arm" ? arm : mim
          SECTIONS.each do |section|
            changes = report.public_send(section)
            node = doc.create_element("#{prefix}.#{section}")
            Array(changes&.modified_objects).each do |obj|
              node.add_child(object_node(doc, obj))
            end
            root.add_child(node)
          end
        end
        doc.to_xml
      end
    end
  end
end
