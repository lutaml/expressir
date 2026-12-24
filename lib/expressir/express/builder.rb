# frozen_string_literal: true

module Expressir
  module Express
    # Builder registry for AST node type handlers.
    # Each builder is a callable object that transforms AST data into Model objects.
    # This is the ONLY way to build models from AST - no Transformer fallback.
    module Builder
      class << self
        # Thread-local key under which the current BuilderContext is stored
        # for the duration of a build_with_remarks call. Recursive build
        # calls read source/include_source from here instead of from
        # class-level mutable state.
        CONTEXT_KEY = :expressir_builder_context
        REGISTRY_SLOT = :__expressir_builder_registry__
        REGISTRY_SNAPSHOT_SLOT = :__expressir_builder_registry_snapshot__

        # Returns the BuilderContext for the current thread, or nil if no
        # build is in progress.
        def current_context
          Thread.current[CONTEXT_KEY]
        end

        # Convenience accessors — read from the current context.
        def source
          current_context&.source
        end

        def include_source
          current_context&.include_source
        end

        # Per-Ractor handler registry, seeded on workers from the shareable
        # snapshot published by the main Ractor.
        def registry
          Expressir::Context.local_seeded(
            REGISTRY_SLOT, REGISTRY_SNAPSHOT_SLOT, {}
          )
        end

        # Publish the shareable handlers as global read-only content.
        def publish_registry_snapshot!
          return unless Expressir::Context.main?

          snapshot = {}
          registry.each do |key, value|
            next unless Expressir::Context.published?(value)

            snapshot[key] = value
          end
          Expressir::Context.publish_global(REGISTRY_SNAPSHOT_SLOT, snapshot)
        end

        # Register a builder for a node type.
        # @param node_type [Symbol] The AST node type
        # @param builder [#call] Optional callable that takes (ast_data)
        # @yield Block that takes (ast_data) if builder not provided
        def register(node_type, builder = nil, &block)
          handler = builder || block
          unless handler.nil?
            begin
              handler = Expressir::Context.shareable_value(handler)
            rescue StandardError
              nil
            end
          end
          registry[node_type] = handler
          publish_registry_snapshot!
          handler
        end

        # Build a Model object from AST data.
        # @param ast [Hash] The AST with node type as key
        # @return [Model::ModelElement] The built model object
        def build(ast)
          return nil unless ast

          # Optimized: Hash is 90%+ of cases, check it first
          case ast
          when Hash
            node_type = ast.keys.first
            node_data = ast[node_type]

            handler_key = AstKeyConverter.snake_case(node_type)
            snake_data = AstKeyConverter.convert(node_data)

            builder = registry[handler_key]
            if builder
              result = builder.call(snake_data)

              # Fast path: single-key hash or non-nil result
              if !result.nil? || ast.keys.length <= 1
                attach_source_info(result, node_data)
                return result
              end

              # Slow path: first-key builder returned nil in a multi-key
              # hash. Try remaining keys for actual content. This handles
              # grammar patterns like `element >> (op_comma >> element).repeat`
              # which produce {:op_comma => ..., :element => {...}} where
              # the first key is an operator separator.
              # Previously gated by a hand-maintained OPERATOR_TOKENS set;
              # now tries all remaining keys unconditionally (TODO.bugs/21).
              ast.each_key do |key|
                next if key == node_type

                h_key = AstKeyConverter.snake_case(key)
                h_builder = registry[h_key]
                next unless h_builder

                n_data = ast[key]
                s_data = AstKeyConverter.convert(n_data)
                result = h_builder.call(s_data)

                unless result.nil?
                  attach_source_info(result, n_data)
                  return result
                end
              end
            else
              raise Error::UnknownNodeTypeError, node_type
            end
            nil
          when Array
            ast.map do |item|
              build(item)
            end
          when Parsanol::Slice
            ast.to_s
          else
            ast
          end
        end

        # Build with remark attachment.
        #
        # Sets up a BuilderContext as a thread-local for the duration of the
        # build so recursive build calls can read source/include_source via
        # `Builder.source` / `Builder.include_source`. The previous context
        # (if any) is restored on exit so nested builds are reentrant.
        def build_with_remarks(ast, source: nil, include_source: nil, annotations: false)
          # Trigger BuilderRegistry autoload so all AST node type handlers
          # are registered before build() runs. The reference to
          # BuilderRegistry resolves the autoload defined in express.rb.
          BuilderRegistry

          previous = Thread.current[CONTEXT_KEY]
          Thread.current[CONTEXT_KEY] = BuilderContext.new(
            source: source,
            include_source: include_source,
          )
          # One parse = one numbering space, so the same source yields the
          # same groups regardless of process history (issue #655).
          Thread.current[DECLARATION_GROUP_KEY] = 0

          result = build(ast)

          # Only attach remarks if include_source is explicitly true
          # (nil means use default behavior - attach remarks)
          if source && result && include_source != false
            attacher = RemarkAttacher.new(source, annotations: annotations)
            attacher.attach(result)
          end

          result
        ensure
          Thread.current[CONTEXT_KEY] = previous
        end

        # Check if a builder is registered for a node type.
        def registered?(node_type)
          registry.key?(node_type)
        end

        # Get all registered node types.
        def registered_types
          registry.keys
        end

        # Build optional (returns nil if ast is nil)
        def build_optional(ast)
          return nil unless ast

          build(ast)
        end

        # Normalize a value to an Array for iteration.
        # Handles: nil → [], Parsanol::Slice → [], Array → Array, other → [other]
        def ensure_array(value)
          return [] if value.nil?
          return [] if value.is_a?(Parsanol::Slice)

          value.is_a?(Array) ? value : [value]
        end

        DECLARATION_GROUP_KEY = :expressir_declaration_group_counter

        # Issue #655: siblings of one multi-name source declaration share a
        # group number (per-thread, unique within a parse) so the formatters
        # can render the combined declaration the source wrote.
        def next_declaration_group
          Thread.current[DECLARATION_GROUP_KEY] = Thread.current[DECLARATION_GROUP_KEY].to_i + 1
        end

        # Build children (array of AST nodes)
        # Optimized to avoid intermediate array allocations
        def build_children(ast_array)
          return [] if ast_array.nil?

          # Handle Parsanol::Slice (empty Slices from optional rules)
          # Convert to empty Array
          if ast_array.is_a?(Parsanol::Slice)
            return []
          end

          # Handle single element (common case)
          unless ast_array.is_a?(Array)
            return [build(ast_array)].compact
          end

          # Build result in single pass, avoiding flatten/compact/map chain
          result = []
          ast_array.each do |item|
            next if item.nil?

            # Empty Slices from optional rules should be treated as empty arrays
            if item.is_a?(Parsanol::Slice)
              next
            end

            case item
            when Array
              item.each { |sub| append_built(result, build(sub)) unless sub.nil? }
            else
              append_built(result, build(item))
            end
          end
          result
        end

        # Builders for list productions (ExplicitAttrBuilder and friends)
        # return Arrays of nodes. Splice those items into the parent list
        # rather than nesting them — nested Arrays break every consumer
        # that expects ModelElements (`x.kind`, tree walks, formatters).
        def append_built(result, built)
          case built
          when nil
            nil
          when Array
            built.each { |b| append_built(result, b) }
          else
            result << built
          end
        end

        # Fast build methods - call registered builder directly without hash wrapping
        # These are optimized for hot paths in expression building
        # NOTE: These assume data is already snake_case (no key conversion needed)

        # Call a registered builder directly with data (avoids hash wrapper allocation)
        # @param node_type [Symbol] The node type key
        # @param data The data to pass to the builder (already snake_case)
        def build_node(node_type, data)
          builder = registry[node_type]
          raise Error::UnknownNodeTypeError, node_type unless builder

          builder.call(data)
        end

        # Keys containing uppercase need snake-casing; testing the key
        # directly avoids allocating `to_s` strings per key per pass.
        # Key conversion lives in AstKeyConverter (MECE: converting AST
        # keys is not building models).
        def extract_source_info(data)
          return nil unless data

          src = source
          return nil unless src

          slice = find_slice(data)
          return nil unless slice

          # The node's FULL captured span runs from the first token to the
          # last token's end across the rule subtree. find_slice alone
          # returns the leading keyword for container rules (schemaDecl's
          # first slice is the `SCHEMA` token), which made containers' spans
          # end far too early and pushed END-scope tail remarks past their
          # scope (#653).
          last = last_slice(data, slice, 0)
          # Slice offsets are BYTE offsets; String#[] indexes characters,
          # so any multibyte character earlier in the document shifts the
          # window and .strip then shaves the shifted tail off the span
          # (late-file constructs lost their END tokens). Extract the
          # window by bytes and keep the RAW byte span: the rs reference
          # stamps source_length = stop - start, and every byte consumer
          # (position index, remark attacher) reads offset + length as
          # bytes.
          text = src.byteslice(slice.offset...(last.offset + last.length))
            &.force_encoding(src.encoding)
          {
            text: text,
            offset: slice.offset,
            length: last.offset + last.length - slice.offset,
          }
        end

        def last_slice(data, best, depth)
          return best if depth > 12

          case data
          when Parsanol::Slice
            (data.offset + data.length) > (best.offset + best.length) ? data : best
          when Hash
            data.each do |key, value|
              next if key == :spaces

              best = last_slice(value, best, depth + 1)
            end
            best
          when Array
            data.each do |item|
              best = last_slice(item, best, depth + 1)
            end
            best
          else
            best
          end
        end

        def attach_source_info(result, data)
          return unless source && result.is_a?(Expressir::Model::ModelElement)

          source_info = extract_source_info(data)
          return unless source_info

          result.source_offset = source_info[:offset]
          # The original span length rides on every node (independent of
          # include_source) so remark attachment measures positions against
          # what the parser captured, never against rendered text (#653).
          result.source_length = source_info[:length]
          result.source = source_info[:text] if include_source
        end

        def find_slice(data, depth = 0)
          return nil if depth > 10

          case data
          when Parsanol::Slice
            data
          when Hash
            # Skip 'spaces' key which contains whitespace/comments before content
            # Look for 'str' key first as it usually contains the actual content
            if data.key?(:str) && data[:str].is_a?(Parsanol::Slice)
              return data[:str]
            end

            # Then look in other keys, skipping 'spaces'
            data.each do |key, value|
              next if key == :spaces

              return value if value.is_a?(Parsanol::Slice)

              result = find_slice(value, depth + 1)
              return result if result
            end
            nil
          when Array
            data.each do |item|
              result = find_slice(item, depth + 1)
              return result if result
            end
            nil
          end
        end
      end
    end
  end
end
