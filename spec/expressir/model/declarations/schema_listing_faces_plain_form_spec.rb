# frozen_string_literal: true

require "spec_helper"

# The listing faces print the plain schema: the EXPRESS source with its
# untagged comments, and no remark tag of the annotation part after
# END_SCHEMA. The sample carries every kind of remark tag a schema
# document holds: the schema description and its __ items, a type
# description with enumeration-item tags, ARRAY element keys, entity and
# attribute descriptions, an attribute element key, a WHERE rule
# description, an informal proposition, the __note and __example blocks,
# and keys whose target the schema does not declare. The round-trip face
# keeps all of them.
LISTING_FACES = %i[formatted_hyperlinked formatted_hyperlinked_adoc].freeze

RSpec.describe Expressir::Model::Declarations::Schema do
  describe "the listing faces of a schema with remark tags" do
    let(:fixtures) do
      File.expand_path("../../../fixtures/listing_plain_form", __dir__)
    end
    let(:schema_a) { File.join(fixtures, "toy_listing_a.exp") }
    let(:schema_b) { File.join(fixtures, "toy_listing_b.exp") }

    {
      "the schema parsed alone" => %w[toy_listing_a.exp],
      "both schemas parsed together" => %w[toy_listing_a.exp toy_listing_b.exp],
    }.each do |label, files|
      context "with #{label}" do
        let(:schema) do
          paths = files.map { |file| File.join(fixtures, file) }
          Expressir::Express::Parser.from_files(paths)
            .schemas.find { |s| s.id == "toy_listing_a" }
        end

        it "holds the remark tags on the round-trip face" do
          expect(schema.formatted.scan('(*"').length).to eq(23)
        end

        LISTING_FACES.each do |face|
          describe "##{face}" do
            let(:listing) { schema.public_send(face).to_s }

            it "prints no remark tag of any kind" do
              expect(listing).not_to include('(*"')
            end

            it "prints no informal proposition" do
              expect(listing).not_to include("IP1")
            end

            it "keeps the plain remark inside the FUNCTION body" do
              expect(listing).to include("(* toy plain remark *)")
            end

            it "keeps the declarations up to END_SCHEMA" do
              expect(listing).to include("TYPE toy_kind = ENUMERATION OF")
              expect(listing).to include("WR1:")
              expect(listing.rstrip).to end_with("END_SCHEMA;")
            end
          end
        end
      end
    end
  end
end
