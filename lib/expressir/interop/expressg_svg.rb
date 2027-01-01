# frozen_string_literal: true

require "json"

module Expressir
  module Interop
    # Thin adapter over the EXPRESS-G DIM 0.2 emitter and the
    # etassia-backed renderer (expressir#1057).
    #
    # expressir keeps no EXPRESS-G layout or SVG drawing code: the
    # document is emitted in DIM 0.2 by Expressir::Interop::Expressg and
    # laid out and drawn by etassia (Expressir::Interop::Expressg::
    # Renderer). Positions, shapes, line styles and endpoint glyphs come
    # from etassia's elkr layout and SVG renderer.
    class ExpressgSvg
      # The DIM 0.2 document handed to the renderer (Hash or JSON String).
      attr_reader :document

      def self.render(document)
        new(document).render
      end

      # Builds the DIM 0.2 entity-level document of an EXPRESS schema
      # and binds the renderer to it.
      def self.from_schema(schema, **)
        new(Expressir::Interop::Expressg.entity_level(schema, **))
      end

      # +document+: a DIM 0.2 document (Hash or JSON String), or an
      # EXPRESS schema, which is emitted as its DIM 0.2 entity-level
      # document first.
      def initialize(document)
        @document = normalize_document(document)
      end

      # The etassia-rendered SVG document as a String.
      def render
        Expressir::Interop::Expressg::Renderer.render(@document)
      end

      alias export render

      private

      def normalize_document(document)
        case document
        when Hash then document
        when String then parse_document(document)
        else Expressir::Interop::Expressg.entity_level(document)
        end
      end

      def parse_document(source)
        JSON.parse(source)
      rescue JSON::ParserError => e
        raise Expressir::Interop::Expressg::Renderer::InvalidDocumentError,
              "DIM document is not valid JSON: #{e.message}"
      end
    end
  end
end
