# frozen_string_literal: true

module Expressir
  module Commands
    class Compare
      # The schema.delta collection both compare commands share:
      # the schema-changes report (additions/modifications/deletions)
      # over one base/revised pair.
      module ReportBuilding
        KINDS = {
          constants: "CONSTANT",
          types: "TYPE",
          entities: "ENTITY",
          subtype_constraints: "SUBTYPE_CONSTRAINT",
          functions: "FUNCTION",
          rules: "RULE",
          procedures: "PROCEDURE",
        }.freeze

        def build_report(base_repo, revised_repo)
          sections = { additions: [], deletions: [], modifications: [] }
          base = index_schemas(base_repo)
          revised = index_schemas(revised_repo)

          (base.keys | revised.keys).each do |schema_id|
            base_schema = base[schema_id]
            revised_schema = revised[schema_id]
            if base_schema.nil?
              collect_whole_schema(revised_schema, :added, sections)
            elsif revised_schema.nil?
              collect_whole_schema(base_schema, :removed, sections)
            else
              collect_deltas(base_schema, revised_schema, sections)
            end
          end

          Expressir::Eengine::CompareReport.new(
            additions: Expressir::Eengine::ChangesSection
              .new(modified_objects: sections[:additions]),
            deletions: Expressir::Eengine::ChangesSection
              .new(modified_objects: sections[:deletions]),
            modifications: Expressir::Eengine::ChangesSection
              .new(modified_objects: sections[:modifications]),
          )
        end

        def report_pair(base_path, revised_path)
          base_repo = Expressir::Express::Parser.from_file(base_path)
          revised_repo = Expressir::Express::Parser.from_file(revised_path)
          build_report(base_repo, revised_repo)
        end

        def object_node(doc, obj)
          node = doc.create_element("modified.object")
          attrs = { "type" => obj.type, "name" => obj.name }
          attrs["interfaced.items"] = obj.interfaced_items if obj.interfaced_items
          attrs["classif"] = obj.classif if obj.classif
          node.set_attributes(attrs)
          if obj.description
            desc = doc.create_element("description")
            desc.content = obj.description
            node.add_child(desc)
          end
          node
        end

        private

        def index_schemas(repo)
          Array(repo.schemas).to_h { |schema| [schema.id&.safe_downcase, schema] }
        end

        def collect_whole_schema(schema, operation, sections)
          section = section_for(operation)
          Expressir::Express::SchemaCompare::COLLECTIONS.each do |collection|
            Array(schema.send(collection)).each do |decl|
              next unless decl.respond_to?(:id) && decl.id

              sections[section] << Expressir::Eengine::ModifiedObject.new(
                type: KINDS[collection], name: decl.id,
              )
            end
          end
        end

        def collect_deltas(base_schema, revised_schema, sections)
          Expressir::Express::SchemaCompare::COLLECTIONS.each do |collection|
            deltas = Expressir::Express::SchemaCompare
              .collection_deltas(base_schema, revised_schema, collection)
            Expressir::Express::ChangeClassification.apply(deltas, base_schema)
            deltas.each do |delta|
              # an attribute-level delta modifies its entity: it lands
              # in modifications whatever the op
              section = if delta.path.split(".").size > 2
                          :modifications
                        else
                          section_for(delta.op)
                        end
              sections[section] << object_for(delta, collection)
            end
          end
        end

        def object_for(delta, collection)
          kind = KINDS[collection]
          segments = delta.path.split(".")
          name = segments[1]
          object = if segments.size > 2
                     # attribute-level delta: the qualified path is the name
                     Expressir::Eengine::ModifiedObject.new(
                       type: kind, name: delta.path,
                       description: "attribute #{delta.op}"
                     )
                   else
                     Expressir::Eengine::ModifiedObject.new(type: kind, name: name)
                   end
          object.classif = delta.classification&.value
          object
        end

        def section_for(operation)
          case operation
          when :added then :additions
          when :removed then :deletions
          else :modifications
          end
        end
      end
    end
  end
end
