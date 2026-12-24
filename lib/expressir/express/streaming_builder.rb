# frozen_string_literal: true

module Expressir
  module Express
    # Streaming builder that receives parse events from Parsanol native parser.
    #
    # This builder implements the Parsanol::BuilderCallbacks interface and
    # reconstructs the AST from streaming events, then uses the existing
    # Builder to convert to Model objects.
    #
    # The key insight is that when a value starts (HASH_START, ARRAY_START),
    # we must FIRST add it to the parent with the pending key, THEN push it
    # to the stack so nested values are added to the correct container.
    #
    class StreamingBuilder
      # Include Parsanol callbacks if available
      if defined?(Parsanol::BuilderCallbacks)
        include Parsanol::BuilderCallbacks
      end

      # @return [String, nil] Original source code for position tracking
      attr_accessor :source

      # @return [Boolean] Whether to include source in model elements
      attr_reader :include_source

      # Initialize the streaming builder
      #
      # @param source [String, nil] Original source code
      # @param include_source [Boolean] Whether to include source in model elements
      # @param annotations [Boolean] Recognize EXPRESSdoc annotations
      def initialize(source: nil, include_source: nil, annotations: false)
        @source = source
        @include_source = include_source
        @annotations = annotations
        @stack = [] # Stack of containers (Hash or Array)
        @pending_key = nil
        @final_ast = nil
      end

      # Called when parsing starts
      #
      # @param input [String] The input being parsed
      def on_start(input)
        @input = input
      end

      # Called when parsing succeeds
      def on_success
        # Parsing completed
      end

      # Called when parsing fails
      #
      # @param message [String] The error message
      def on_error(message)
        raise Error::SchemaParseFailure.new("(streaming)", message)
      end

      # Called when a string value is matched
      #
      # @param value [String] The matched string value
      # @param offset [Integer] Byte offset
      # @param length [Integer] Length
      def on_string(value, offset, _length)
        add_value_to_current_container(
          Parsanol::Slice.new(offset, value, @input || @source),
        )
      end

      # Called when an integer value is matched
      #
      # @param value [Integer] The matched integer value
      def on_int(value)
        add_value_to_current_container(value)
      end

      # Called when a float value is matched
      #
      # @param value [Float] The matched float value
      def on_float(value)
        add_value_to_current_container(value)
      end

      # Called when a boolean value is matched
      #
      # @param value [Boolean] The matched boolean value
      def on_bool(value)
        add_value_to_current_container(value)
      end

      # Called when a nil/null value is matched
      def on_nil
        add_value_to_current_container(nil)
      end

      # Called when starting to parse a hash/object
      #
      # @param size [Integer, nil] Expected number of entries
      def on_hash_start(_size = nil)
        new_hash = {}

        # First add this hash to the parent (if any) with the pending key
        if @stack.any?
          add_value_to_current_container(new_hash)
        end

        # Then push to stack so nested values go into this hash
        @stack.push(new_hash)
        # Clear pending key - we're starting a new hash context
        @pending_key = nil
      end

      # Called when a hash key is encountered
      #
      # @param key [String] The hash key name
      def on_hash_key(key)
        # Convert string key to symbol to match existing parser AST format
        @pending_key = key.to_sym
      end

      # Called when a hash value is about to be parsed
      #
      # @param key [String] The hash key name
      def on_hash_value(_key)
        @pending_key = nil
      end

      # Called when finishing parsing a hash/object
      #
      # @param size [Integer] Actual number of entries
      def on_hash_end(_size)
        return if @stack.empty?

        finished_hash = @stack.pop

        if @stack.empty?
          # This is the top-level hash, save it as final AST
          @final_ast = finished_hash
        end
        # If there's a parent, the hash was already added in on_hash_start
      end

      # Called when starting to parse an array
      #
      # @param size [Integer, nil] Expected number of elements
      def on_array_start(_size = nil)
        new_array = []

        # First add this array to the parent (if any) with the pending key
        if @stack.any?
          add_value_to_current_container(new_array)
        end

        # Then push to stack
        @stack.push(new_array)
        # Clear pending key - we're starting a new array context
        @pending_key = nil
      end

      # Called when an array element is about to be parsed
      #
      # @param index [Integer] The index of the element
      def on_array_element(index)
        # Element processed - no action needed
      end

      # Called when finishing parsing an array
      #
      # @param size [Integer] Actual number of elements
      def on_array_end(_size)
        return if @stack.empty?

        finished_array = @stack.pop

        if @stack.empty?
          # Top-level array, save as final AST
          @final_ast = finished_array
        end
        # If there's a parent, the array was already added in on_array_start
      end

      # Called when starting to parse a named rule
      #
      # @param name [String] The rule name
      def on_named_start(name)
        # Named captures are handled via hash wrapping - no action needed
      end

      # Called when finishing parsing a named rule
      #
      # @param name [String] The rule name
      def on_named_end(name)
        # Named captures are handled via hash wrapping - no action needed
      end

      # Called when parsing is complete. Returns the built model.
      #
      # @return [Model::ExpFile, nil] The final result
      def finish
        return nil unless @final_ast

        # The callback-built tree is the same capture-tree shape Native.parse
        # returns (slices carry their byte offsets), so the existing
        # Builder consumes it as-is.
        Builder.build_with_remarks(@final_ast, source: @source,
                                               include_source: @include_source,
                                               annotations: @annotations)
      end

      private

      # Add a value to the current container on top of the stack
      #
      # @param value The value to add
      def add_value_to_current_container(value)
        return if @stack.empty?

        container = @stack.last

        if container.is_a?(Hash)
          if @pending_key
            container[@pending_key] = value
          end
        elsif container.is_a?(Array)
          container << value
        else
          # This handles unexpected container types (debugging)
          if ENV["DEBUG_STREAMING"]
            puts "  Container value: #{container.inspect[0..200]}"
            puts "  Pending key: #{@pending_key.inspect}"
            puts "  Stack depth: #{@stack.length}"
            puts "  Stack: #{@stack.map(&:class).inspect}"
          end
          raise "Unexpected container type: #{container.class}"
        end
      end

      # Get the final AST (for debugging)
      def final_ast
        @final_ast
      end
    end
  end
end
