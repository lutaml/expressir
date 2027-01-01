# frozen_string_literal: true

module Expressir
  # A strict-enough Turtle 1.1 reader for spec assertions over the
  # exporter output. It covers the grammar the Interop exporters emit:
  # @prefix/PREFIX directives, prefixed names (validated against the
  # declared prefixes), `<...>` IRIs, the `a` keyword, string/numeric/
  # boolean literals, predicate-object lists (`;`), object lists (`,`),
  # blank node property lists (`[ ... ]`) and RDF collections (`( ... )`).
  # Malformed syntax raises Expressir::Turtle::ParseError.
  module Turtle
    class ParseError < StandardError; end

    Literal = Struct.new(:value, :datatype)
    BlankNode = Struct.new(:id)
    Collection = Struct.new(:items)

    # Parsed document: the prefix map and the flat [subject, predicate,
    # object] triples. Terms keep their compact spelling as written
    # (`ex:point`, `sh:NodeShape`); `a` is kept as the `a` predicate.
    class Document
      attr_reader :prefixes, :triples

      def initialize(prefixes:, triples:)
        @prefixes = prefixes
        @triples = triples
      end

      def subjects(predicate = nil, object = nil)
        triples.filter_map do |subject, pred, obj|
          subject if (predicate.nil? || pred == predicate) &&
            (object.nil? || normalize(obj) == normalize(object))
        end.uniq
      end

      def objects(subject, predicate)
        triples.filter_map do |subj, pred, obj|
          obj if normalize(subj) == normalize(subject) && pred == predicate
        end
      end

      def object(subject, predicate)
        objects(subject, predicate).first
      end

      def triples_for(subject)
        triples.select { |subj, _, _| normalize(subj) == normalize(subject) }
      end

      def include?(subject, predicate, object)
        triples.any? do |subj, pred, obj|
          normalize(subj) == normalize(subject) && pred == predicate &&
            normalize(obj) == normalize(object)
        end
      end

      private

      def normalize(term)
        term.is_a?(BlankNode) ? term.id : term
      end
    end

    module_function

    def parse(source)
      Parser.new(source).parse
    end

    # Recursive-descent Turtle reader over the source string.
    class Parser
      NAME_CHAR = /[A-Za-z0-9_.-]/

      def initialize(source)
        @source = source
        @pos = 0
        @prefixes = {}
        @triples = []
        @blank_counter = 0
      end

      def parse
        loop do
          skip_ignorable
          break if eof?

          if directive_ahead?
            parse_directive
          else
            parse_statement
          end
        end
        Document.new(prefixes: @prefixes, triples: @triples)
      end

      private

      def directive_ahead?
        rest = @source[@pos..]
        rest.match?(/\A@prefix\b/i) || rest.match?(/\APREFIX\b/)
      end

      def parse_directive
        keyword = @source[@pos..].match(/\A@?prefix\b/i)[0]
        sparql = !keyword.start_with?("@")
        advance(keyword.length)
        skip_ignorable
        name = read_prefix_label
        skip_ignorable
        unless current_char == "<"
          error("expected <IRI> after prefix label")
        end
        iri = read_iri
        @prefixes[name] = iri
        skip_ignorable
        expect(".") unless sparql
      end

      def read_prefix_label
        start = @pos
        advance(1) while !eof? && @source[@pos].match?(NAME_CHAR)
        label = @source[start...@pos]
        error("expected prefix label") if label.empty?
        unless current_char == ":"
          error("expected ':' after prefix label '#{label}'")
        end
        advance(1)
        label
      end

      def parse_statement
        subject = parse_subject
        parse_predicate_object_list(subject, terminator: nil)
        skip_ignorable
        expect(".")
      end

      def parse_subject
        skip_ignorable
        return parse_blank_node if current_char == "["

        parse_term
      end

      def parse_predicate_object_list(subject, terminator:)
        loop do
          skip_ignorable
          break if terminator && current_char == terminator

          error("unexpected end of input") if eof?

          predicate = parse_predicate
          parse_object_list(subject, predicate)
          skip_ignorable
          if current_char == ";"
            advance(1)
            skip_ignorable
            break if current_char == "." || (terminator && current_char == terminator)
          else
            break
          end
        end
      end

      def parse_object_list(subject, predicate)
        loop do
          skip_ignorable
          object = parse_object
          @triples << [subject, predicate, object]
          skip_ignorable
          break unless current_char == ","

          advance(1)
        end
      end

      def parse_predicate
        skip_ignorable
        return consume_keyword("a") if @source[@pos..].match?(/\Aa(?=[\s;,.\]]|\z)/)

        parse_term
      end

      def parse_object
        skip_ignorable
        case current_char
        when "[" then parse_blank_node
        when "(" then parse_collection
        when '"' then parse_string_literal
        else parse_bare_term
        end
      end

      def parse_bare_term
        rest = @source[@pos..]
        return parse_number if rest.match?(/\A[+-]?\d+(?:\.\d+)?/)

        if rest.match?(/\A(true|false)(?=[\s;,.)\]]|\z)/)
          word = consume_keyword(rest.start_with?("true") ? "true" : "false")
          return word == "true"
        end

        parse_term
      end

      def parse_term
        skip_ignorable
        if current_char == "<"
          read_iri
        elsif @source[@pos..].start_with?("_:")
          read_blank_label
        else
          token = read_token
          if token.include?(":") && !token.start_with?("_:")
            prefix = token.split(":", 2).first
            unless @prefixes.key?(prefix)
              error("undeclared prefix '#{prefix}' in '#{token}'")
            end
            token
          else
            error("invalid term '#{token}'")
          end
        end
      end

      def parse_blank_node
        expect("[")
        node = next_blank_node
        parse_predicate_object_list(node, terminator: "]")
        expect("]")
        node
      end

      def parse_collection
        expect("(")
        items = []
        loop do
          skip_ignorable
          break if current_char == ")"

          items << parse_object
        end
        expect(")")
        Collection.new(items)
      end

      def parse_string_literal
        expect('"')
        value = +""
        until current_char == '"'
          error("unterminated string literal") if eof?

          char = @source[@pos]
          if char == "\\"
            advance(1)
            value << read_escape
          else
            value << char
            advance(1)
          end
        end
        advance(1)
        datatype = nil
        if @source[@pos, 2] == "^^"
          advance(2)
          datatype = parse_term
        end
        Literal.new(value, datatype)
      end

      def read_escape
        char = current_char
        advance(1)
        case char
        when '"' then '"'
        when "\\" then "\\"
        when "n" then "\n"
        when "t" then "\t"
        when "r" then "\r"
        when "b" then "\b"
        when "f" then "\f"
        when "u" then read_hex(4)
        when "U" then read_hex(8)
        else error("unsupported escape \\#{char}")
        end
      end

      def read_hex(length)
        hex = @source[@pos, length]
        error("invalid unicode escape") unless hex&.match?(/\A[0-9A-Fa-f]{#{length}}\z/)

        advance(length)
        hex.to_i(16).chr(Encoding::UTF_8)
      end

      def parse_number
        rest = @source[@pos..]
        match = rest.match(/\A([+-]?\d+(?:\.\d+)?)/)
        advance(match[1].length)
        match[1].include?(".") ? match[1].to_f : match[1].to_i
      end

      def read_iri
        expect("<")
        start = @pos
        while current_char != ">"
          error("unterminated IRI") if eof?

          advance(1)
        end
        iri = @source[start...@pos]
        advance(1)
        error("empty IRI") if iri.empty?
        iri
      end

      def read_blank_label
        advance(2)
        label = read_token
        error("invalid blank node label") if label.empty?
        BlankNode.new("_:#{label}")
      end

      def read_token
        start = @pos
        advance(1) while !eof? && @source[@pos].match?(NAME_CHAR)
        prefix = @source[start...@pos]
        error("expected token at offset #{@pos}") if prefix.empty?
        return prefix unless current_char == ":"

        advance(1)
        local_start = @pos
        advance(1) while !eof? && @source[@pos].match?(NAME_CHAR)
        "#{prefix}:#{@source[local_start...@pos]}"
      end

      def consume_keyword(keyword)
        advance(keyword.length)
        keyword
      end

      def next_blank_node
        @blank_counter += 1
        BlankNode.new("_:b#{@blank_counter}")
      end

      def expect(char)
        skip_ignorable
        unless current_char == char
          error("expected '#{char}' at offset #{@pos}, got #{current_char.inspect}")
        end
        advance(1)
      end

      def skip_ignorable
        loop do
          advance(1) while !eof? && @source[@pos].match?(/\s/)
          if current_char == "#"
            advance(1) until eof? || @source[@pos] == "\n"
          else
            break
          end
        end
      end

      def current_char
        @source[@pos]
      end

      def eof?
        @pos >= @source.length
      end

      def advance(count)
        @pos += count
      end

      def error(message)
        raise ParseError, "#{message} (offset #{@pos})"
      end
    end
  end
end
