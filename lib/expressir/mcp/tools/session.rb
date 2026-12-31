# frozen_string_literal: true

require "json"

module Expressir
  module Mcp
    module Tools
      # `session`: an incremental edit session over one EXPRESS document.
      # `new` parses the source (through the native IncrementalSession
      # when the extension exposes it, the Ruby parser otherwise);
      # `apply_edit` replaces the session text — with the full updated
      # source (reduced to its minimal single-span byte edit) or an
      # explicit offset/old_length/text span edit — and re-parses; `wire`
      # returns the current model wire. A failed edit keeps the session
      # alive: the next valid edit recovers by full re-parse. The
      # stateless `edit` operation applies byte edits to a source without
      # storing a session.
      class Session < Tool
        OPERATIONS = %w[new apply_edit wire close list edit].freeze

        define(
          name: "session",
          description: "Incremental edit session over an EXPRESS document. " \
                       "operation selects: new (start a session from source " \
                       "or path; returns session_id, path and schema ids), " \
                       "apply_edit (replace the session text with `source`, or " \
                       "apply an explicit byte span edit with offset, " \
                       "old_length and text; re-parses incrementally), wire " \
                       "(return the current model wire), close, list, or edit " \
                       "(stateless: apply byte edits [{offset, length, text}] " \
                       "to source and return the edited source and wire). " \
                       "Sessions persist for the lifetime of the server process " \
                       "and survive failed edits through a full re-parse on the " \
                       "next edit.",
          schema: {
            "type" => "object",
            "properties" => {
              "operation" => {
                "type" => "string",
                "enum" => OPERATIONS,
                "description" => "Session operation",
              },
              "session_id" => { "type" => "string", "default" => "default",
                                "description" => "Session identifier (default: 'default')" },
              "source" => {
                "type" => "string",
                "description" => "new: initial EXPRESS text; apply_edit: full updated text; edit: EXPRESS text",
              },
              "path" => { "type" => "string",
                          "description" => "new: file to read when source is absent, or the document name for source" },
              "annotations" => { "type" => "boolean", "default" => false,
                                 "description" => "Recognize EXPRESSdoc annotations" },
              "offset" => { "type" => "integer",
                            "description" => "apply_edit: byte offset of the span edit" },
              "old_length" => { "type" => "integer", "default" => 0,
                                "description" => "apply_edit: bytes removed at offset" },
              "text" => { "type" => "string",
                          "description" => "apply_edit with offset: replacement text" },
              "edits" => {
                "type" => "array",
                "items" => {
                  "type" => "object",
                  "properties" => {
                    "offset" => { "type" => "integer" },
                    "length" => { "type" => "integer" },
                    "text" => { "type" => "string" },
                  },
                  "required" => %w[offset length text],
                },
                "description" => "edit: byte-offset replacements applied in order",
              },
            },
            "required" => ["operation"],
          },
        )

        def initialize
          super
          @sessions = {}
        end

        private

        def perform(args)
          case args["operation"]
          when "new" then new_session(args)
          when "apply_edit" then apply_edit(args)
          when "wire" then session_wire(args)
          when "close" then close_session(args)
          when "list" then { "operation" => "list", "sessions" => @sessions.keys.sort }
          when "edit" then stateless_edit(args)
          else
            raise ToolError,
                  "operation must be one of: #{OPERATIONS.join(', ')}"
          end
        end

        def new_session(args)
          id = session_id(args)
          source, path = Inputs.source_and_path(args)
          annotations = Inputs.bool(args, "annotations", false)
          entry = build_entry(source, path, annotations)
          @sessions[id] = entry
          {
            "operation" => "new",
            "session_id" => id,
            "path" => path,
            "source_length" => source.bytesize,
            "has_tree" => true,
            "schemas" => schema_ids(entry),
          }
        end

        def apply_edit(args)
          id = session_id(args)
          entry = fetch_session(id)
          new_text, span = edited_text(entry, args)
          if new_text == entry[:text]
            return {
              "operation" => "apply_edit",
              "session_id" => id,
              "source_length" => new_text.bytesize,
              "has_tree" => entry[:tree_valid],
            }
          end
          entry[:text] = new_text
          if entry[:native]
            apply_native_edit(entry, new_text, span)
          else
            apply_ruby_edit(entry)
          end
          {
            "operation" => "apply_edit",
            "session_id" => id,
            "source_length" => new_text.bytesize,
            "has_tree" => entry[:tree_valid],
          }
        end

        def session_wire(args)
          id = session_id(args)
          entry = fetch_session(id)
          {
            "operation" => "wire",
            "session_id" => id,
            "path" => entry[:path],
            "wire" => current_wire(entry),
          }
        end

        def close_session(args)
          id = session_id(args)
          fetch_session(id)
          @sessions.delete(id)
          { "operation" => "close", "session_id" => id, "closed" => true }
        end

        def stateless_edit(args)
          source, path = Inputs.source_and_path(args)
          annotations = Inputs.bool(args, "annotations", false)
          text = apply_byte_edits(source, args["edits"])
          model = begin
            ruby_model(text, path, annotations)
          rescue StandardError => e
            raise ToolError, "parse error: #{e.message}"
          end
          {
            "operation" => "edit",
            "path" => path,
            "source" => text,
            "source_length" => text.bytesize,
            "schemas" => Inputs.model_schemas(model).map(&:id),
            "wire" => model.to_hash,
          }
        end

        def apply_byte_edits(source, edits)
          unless edits.is_a?(Array) && !edits.empty?
            raise ToolError, "edit requires a non-empty edits array"
          end

          edits.reduce(source) do |text, edit|
            unless edit.is_a?(Hash) && edit["offset"].is_a?(Integer) &&
                edit["length"].is_a?(Integer) && edit["text"].is_a?(String)
              raise ToolError,
                    "each edit needs integer offset, integer length and string text"
            end
            splice(text, edit["offset"], edit["length"], edit["text"])
          end
        end

        def splice(text, offset, length, replacement)
          bytes = text.b
          if offset.negative? || length.negative? ||
              offset + length > bytes.bytesize
            raise ToolError, "edit offset/length out of range"
          end

          prefix = bytes.byteslice(0, offset) || "".b
          suffix = bytes.byteslice(offset + length,
                                   bytes.bytesize - offset - length) || "".b
          (prefix + replacement.b + suffix).force_encoding(text.encoding)
        end

        def edited_text(entry, args)
          if args["source"].is_a?(String)
            new_text = args["source"]
            [new_text, edit_span(entry[:text], new_text)]
          elsif args["offset"].is_a?(Integer)
            offset = args["offset"]
            old_length = args["old_length"] || 0
            replacement = args["text"]
            unless old_length.is_a?(Integer) && offset >= 0 && old_length >= 0
              raise ToolError, "offset and old_length must be non-negative integers"
            end
            unless replacement.is_a?(String)
              raise ToolError, "provide text with offset for a span edit"
            end

            [splice(entry[:text], offset, old_length, replacement),
             [offset, old_length, replacement.bytesize]]
          else
            raise ToolError,
                  "apply_edit requires source (full updated text) or offset + text"
          end
        end

        def build_entry(source, path, annotations)
          core = Expressir::Express::Core
          if core.incremental_session_available?
            native = begin
              ::Expressir::Core::IncrementalSession.new(source, path, annotations)
            rescue StandardError => e
              raise ToolError, "parse error: #{e.message}"
            end
            {
              text: source, path: path, annotations: annotations,
              native: native, tree_valid: true, model: nil
            }
          else
            model = begin
              ruby_model(source, path, annotations)
            rescue StandardError => e
              raise ToolError, "parse error: #{e.message}"
            end
            {
              text: source, path: path, annotations: annotations,
              native: nil, tree_valid: true, model: model
            }
          end
        end

        def ruby_model(source, path, annotations)
          model = Expressir::Express::Parser.from_exp(
            source, annotations: annotations, skip_references: true
          )
          model.path = path
          Inputs.model_schemas(model).each do |schema|
            schema.file ||= path
          end
          model.wire_parents
          Expressir::Express::ResolveReferencesModelVisitor.new.visit(model)
          model
        end

        def apply_native_edit(entry, new_text, span)
          if span.nil?
            begin
              entry[:native] = ::Expressir::Core::IncrementalSession.new(
                new_text, entry[:path], entry[:annotations]
              )
              entry[:tree_valid] = true
              return
            rescue StandardError => e
              entry[:native] = nil
              entry[:tree_valid] = false
              entry[:model] = nil
              raise ToolError, "parse error: #{e.message}"
            end
          end
          offset, old_length, new_length = span
          entry[:native].apply_edit(offset, old_length, new_length, new_text)
          entry[:tree_valid] = true
        rescue ToolError
          raise
        rescue StandardError => e
          entry[:tree_valid] = entry[:native] && entry[:native].has_tree?
          entry[:tree_valid] = false if entry[:tree_valid].nil?
          raise ToolError, "parse error: #{e.message}"
        end

        def apply_ruby_edit(entry)
          entry[:model] = ruby_model(
            entry[:text], entry[:path], entry[:annotations]
          )
          entry[:tree_valid] = true
        rescue StandardError => e
          entry[:model] = nil
          entry[:tree_valid] = false
          raise ToolError, "parse error: #{e.message}"
        end

        def current_wire(entry)
          unless entry[:tree_valid]
            raise ToolError,
                  "session has no parse tree (the last edit failed to parse); " \
                  "apply a valid edit first"
          end
          if entry[:native]
            JSON.parse(entry[:native].wire)
          else
            entry[:model] ||= ruby_model(
              entry[:text], entry[:path], entry[:annotations]
            )
            entry[:model].to_hash
          end
        rescue JSON::ParserError => e
          raise ToolError, "session wire failed: #{e.message}"
        end

        def schema_ids(entry)
          wire = current_wire(entry)
          Array(wire["schemas"]).filter_map do |schema|
            schema["id"] if schema.is_a?(Hash)
          end
        rescue ToolError
          []
        end

        def fetch_session(id)
          @sessions.fetch(id) do
            raise ToolError,
                  "unknown session_id #{id.inspect} (call operation new first)"
          end
        end

        def session_id(args)
          value = args["session_id"]
          return "default" if value.nil?
          unless value.is_a?(String) && !value.empty?
            raise ToolError, "session_id must be a non-empty string"
          end

          value
        end

        # The single-span byte edit turning old_text into new_text: the
        # common prefix and suffix stay, and the differing middle is the
        # [offset, old_length, new_length] triple the native session
        # applies. Both ends sit on UTF-8 character boundaries. Returns
        # nil for identical texts or when no anchor remains (a full
        # reparse).
        def edit_span(old_text, new_text)
          return nil if old_text == new_text

          old_bytes = old_text.b
          new_bytes = new_text.b
          limit = [old_bytes.bytesize, new_bytes.bytesize].min
          prefix = 0
          prefix += 1 while prefix < limit &&
              old_bytes.getbyte(prefix) == new_bytes.getbyte(prefix)
          prefix -= 1 while prefix.positive? &&
              !(old_bytes.byteslice(0, prefix).valid_encoding? &&
                new_bytes.byteslice(0, prefix).valid_encoding?)

          suffix_limit = limit - prefix
          suffix = 0
          suffix += 1 while suffix < suffix_limit &&
              old_bytes.getbyte(old_bytes.bytesize - 1 - suffix) ==
                  new_bytes.getbyte(new_bytes.bytesize - 1 - suffix)
          suffix -= 1 while suffix.positive? &&
              !(old_bytes.byteslice(old_bytes.bytesize - suffix, suffix).valid_encoding? &&
                new_bytes.byteslice(new_bytes.bytesize - suffix, suffix).valid_encoding?)

          return nil if prefix.zero? && suffix.zero?

          [
            prefix,
            old_bytes.bytesize - prefix - suffix,
            new_bytes.bytesize - prefix - suffix,
          ]
        end
      end
    end
  end
end
