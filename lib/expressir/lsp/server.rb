# frozen_string_literal: true

require "json"

module Expressir
  module Lsp
    # JSON-RPC 2.0 transport over stdio (or any IO pair) implementing the
    # LSP 3.17 surface: lifecycle, text sync, push and pull diagnostics,
    # symbols, navigation, hover, formatting, completion, semantic
    # tokens, highlights, folding, rename, code actions, code lenses,
    # inlay hints, document links, signature help, selection ranges,
    # call hierarchy and workspace file/configuration events.
    class Server
      SUPPORTED_CHARACTERS = "utf-16"

      # The server's advertised LSP capabilities (the initialize
      # result). Deterministic and callable without a transport so the
      # public conformance matrix can list the capability surface.
      def self.capabilities
        {
          "positionEncoding" => SUPPORTED_CHARACTERS,
          "textDocumentSync" => {
            "openClose" => true,
            "change" => 2,
            "save" => { "includeText" => false },
          },
          "documentSymbolProvider" => true,
          "definitionProvider" => true,
          "declarationProvider" => true,
          "typeDefinitionProvider" => true,
          "implementationProvider" => true,
          "referencesProvider" => true,
          "hoverProvider" => true,
          "documentFormattingProvider" => true,
          "documentRangeFormattingProvider" => true,
          "documentOnTypeFormattingProvider" => {
            "firstTriggerCharacter" => Formatting::TRIGGER_CHARACTERS.first,
            "moreTriggerCharacter" => Formatting::TRIGGER_CHARACTERS.drop(1),
          },
          "completionProvider" => {
            "triggerCharacters" => [".", "\\"],
            "resolveProvider" => false,
          },
          "signatureHelpProvider" => {
            "triggerCharacters" => ["(", ",", ";"],
            "retriggerCharacters" => [")"],
          },
          "semanticTokensProvider" => {
            "legend" => {
              "tokenTypes" => SemanticTokens::TOKEN_TYPES,
              "tokenModifiers" => SemanticTokens::TOKEN_MODIFIERS,
            },
            "full" => true,
          },
          "documentHighlightProvider" => true,
          "foldingRangeProvider" => true,
          "workspaceSymbolProvider" => true,
          "renameProvider" => { "prepareProvider" => true },
          "codeActionProvider" => {
            "codeActionKinds" => ["quickfix"],
            "resolveProvider" => true,
          },
          "codeLensProvider" => { "resolveProvider" => true },
          "inlayHintProvider" => { "resolveProvider" => false },
          "documentLinkProvider" => { "resolveProvider" => false },
          "selectionRangeProvider" => true,
          "callHierarchyProvider" => true,
          "diagnosticProvider" => {
            "identifier" => "expressir",
            "interFileDependencies" => true,
            "workspaceDiagnostics" => true,
          },
          "workspace" => {
            "fileOperations" => {
              "willRename" => {
                "filters" => [
                  { "scheme" => "file",
                    "pattern" => { "glob" => "**/*.exp" } },
                ],
              },
            },
          },
        }
      end

      def initialize(input: $stdin, output: $stdout)
        @input = input
        @output = output
        @workspace = Workspace.new
        @shutdown = false
        @exit = false
        @client_capabilities = {}
        @pending_requests = {}
        @request_counter = 0
      end

      def run
        while (message = read_message)
          dispatch(message)
          break if @exit
        end
        @shutdown ? 0 : 1
      end

      private

      def dispatch(message)
        method = message["method"]
        return handle_response(message) if method.nil? && message.key?("id")
        return respond_error(message, -32601, "unknown method #{method}") if method.nil?

        case method
        when "initialize" then initialize_workspace(message)
        when "initialized" then initialized(message["params"])
        when "$/cancelRequest" then nil
        when "shutdown"
          @shutdown = true
          respond(message, nil)
        when "exit" then @exit = true
        when "textDocument/didOpen" then did_open(message["params"])
        when "textDocument/didChange" then did_change(message["params"])
        when "textDocument/didSave" then did_save(message["params"])
        when "textDocument/didClose" then did_close(message["params"])
        when "textDocument/documentSymbol"
          respond(message, @workspace.symbols(uri_of(message)))
        when "textDocument/definition"
          respond(message, @workspace.definition(uri_of(message), position_of(message)))
        when "textDocument/declaration"
          respond(message, @workspace.declaration(uri_of(message), position_of(message)))
        when "textDocument/typeDefinition"
          respond(message, @workspace.type_definition(uri_of(message), position_of(message)))
        when "textDocument/implementation"
          respond(message, @workspace.implementation(uri_of(message), position_of(message)))
        when "textDocument/references"
          respond(message, @workspace.references(
                             uri_of(message), position_of(message),
                             include_declaration: include_declaration?(message)
                           ))
        when "textDocument/hover"
          respond(message, @workspace.hover(uri_of(message), position_of(message)))
        when "textDocument/formatting"
          respond(message, @workspace.formatting(
                             uri_of(message),
                             message.dig("params", "options") || {},
                           ))
        when "textDocument/rangeFormatting"
          respond(message, @workspace.range_formatting(
                             uri_of(message),
                             message.dig("params", "range"),
                             message.dig("params", "options") || {},
                           ))
        when "textDocument/onTypeFormatting"
          options = message.dig("params", "options") || {}
          respond(message, @workspace.on_type_formatting(
                             uri_of(message), position_of(message),
                             message.dig("params", "ch").to_s, options
                           ))
        when "textDocument/completion"
          respond(message, @workspace.completions(uri_of(message),
                                                  position_of(message)))
        when "textDocument/signatureHelp"
          respond(message, @workspace.signature_help(uri_of(message),
                                                     position_of(message)))
        when "textDocument/semanticTokens/full"
          respond(message, @workspace.semantic_tokens(uri_of(message)))
        when "textDocument/documentHighlight"
          respond(message, @workspace.document_highlights(
                             uri_of(message), position_of(message)
                           ))
        when "textDocument/foldingRange"
          respond(message, @workspace.folding_ranges(uri_of(message)))
        when "textDocument/codeAction"
          respond(message, @workspace.code_actions(
                             uri_of(message), message.dig("params", "range"),
                             message.dig("params", "context") || {}
                           ))
        when "codeAction/resolve"
          respond(message, @workspace.resolve_code_action(message["params"]))
        when "textDocument/codeLens"
          respond(message, @workspace.code_lenses(uri_of(message)))
        when "codeLens/resolve"
          respond(message, @workspace.resolve_code_lens(message["params"]))
        when "textDocument/inlayHint"
          respond(message, @workspace.inlay_hints(uri_of(message),
                                                  message.dig("params", "range")))
        when "textDocument/documentLink"
          respond(message, @workspace.document_links(uri_of(message)))
        when "textDocument/selectionRange"
          respond(message, @workspace.selection_ranges(
                             uri_of(message), message.dig("params", "positions")
                           ))
        when "textDocument/prepareCallHierarchy",
             "textDocument/callHierarchy/prepare"
          respond(message, @workspace.prepare_call_hierarchy(
                             uri_of(message), position_of(message)
                           ))
        when "callHierarchy/incomingCalls",
             "textDocument/callHierarchy/incomingCalls"
          respond(message, @workspace.incoming_calls(message.dig("params", "item")))
        when "callHierarchy/outgoingCalls",
             "textDocument/callHierarchy/outgoingCalls"
          respond(message, @workspace.outgoing_calls(message.dig("params", "item")))
        when "textDocument/diagnostic"
          respond(message, @workspace.diagnostic_report(
                             uri_of(message),
                             message.dig("params", "previousResultId"),
                           ))
        when "workspace/diagnostic"
          respond(message, @workspace.workspace_diagnostic_report(
                             message.dig("params", "previousResultIds"),
                           ))
        when "workspace/symbol"
          respond(message, @workspace.workspace_symbols(
                             message.dig("params", "query").to_s,
                           ))
        when "textDocument/prepareRename"
          respond(message, @workspace.prepare_rename(uri_of(message), position_of(message)))
        when "textDocument/rename"
          respond(message, @workspace.rename(
                             uri_of(message), position_of(message),
                             message.dig("params", "newName").to_s
                           ))
        when "workspace/willRenameFiles"
          respond(message, @workspace.will_rename_files(
                             message.dig("params", "files"),
                           ))
        when "workspace/didRenameFiles"
          @workspace.did_rename_files(message.dig("params", "files"))
        when "workspace/didChangeWatchedFiles"
          did_change_watched_files(message["params"])
        when "workspace/didChangeConfiguration"
          settings = message.dig("params", "settings")
          apply_configuration(settings) if settings.is_a?(Hash)
        when "workspace/configuration"
          respond(message, configuration_items(message))
        else
          respond_error(message, -32601, "unknown method #{method}") if message["id"]
        end
      rescue StandardError => e
        respond_error(message, -32603, e.message) if message["id"]
      end

      def initialize_workspace(message)
        @client_capabilities = message.dig("params", "capabilities") || {}
        options = message.dig("params", "initializationOptions")
        @workspace.configure(options) if options.is_a?(Hash) && !options.empty?
        respond(message, initialize_result)
      end

      def initialize_result
        {
          "capabilities" => capabilities,
          "serverInfo" => {
            "name" => "expressir-lsp",
            "version" => Expressir::VERSION,
          },
        }
      end

      def capabilities
        self.class.capabilities
      end

      # `initialized`: the client is ready. When it advertises
      # workspace/configuration support, ask for the `expressir` section;
      # when it supports dynamic registration, register the .exp file
      # watcher for workspace/didChangeWatchedFiles.
      def initialized(_params)
        if workspace_configuration_supported?
          send_server_request("workspace/configuration",
                              "items" => [{ "section" => "expressir" }]) do |result|
            settings = Array(result).first
            apply_configuration(settings) if settings.is_a?(Hash)
          end
        end
        return unless watched_files_registration_supported?

        send_server_request(
          "client/registerCapability",
          "registrations" => [{
            "id" => "expressir-watched-files",
            "method" => "workspace/didChangeWatchedFiles",
            "registerOptions" => {
              "watchers" => [{ "globPattern" => "**/*.exp" }],
            },
          }],
        )
      end

      def workspace_configuration_supported?
        @client_capabilities.dig("workspace", "configuration") == true
      end

      def watched_files_registration_supported?
        @client_capabilities.dig("workspace", "didChangeWatchedFiles",
                                 "dynamicRegistration") == true
      end

      def send_server_request(method, params, &handler)
        id = "expressir-#{@request_counter += 1}"
        @pending_requests[id] = handler if handler
        write("jsonrpc" => "2.0", "id" => id, "method" => method,
              "params" => params)
      end

      def handle_response(message)
        handler = @pending_requests.delete(message["id"])
        handler&.call(message["result"])
      end

      def apply_configuration(settings)
        @workspace.configure(settings)
        @workspace.documents.each_key { |uri| publish_diagnostics(uri) }
      end

      def configuration_items(message)
        items = Array(message.dig("params", "items"))
        items.map do |item|
          section = item["section"].to_s
          section.empty? || section == "expressir" ? @workspace.settings : nil
        end
      end

      def did_open(params)
        document = params.fetch("textDocument")
        @workspace.open(uri: document.fetch("uri"),
                        text: document.fetch("text", ""))
        publish_diagnostics(document.fetch("uri"))
      end

      def did_change(params)
        uri = params.dig("textDocument", "uri")
        changes = Array(params["contentChanges"])
        document = @workspace.document(uri)
        text = if document
                 document.apply_content_changes(changes)
               else
                 full_change_text(changes)
               end
        @workspace.change(uri: uri, text: text)
        publish_diagnostics(uri)
      end

      # A ranged change for an unopened document has no base text to
      # splice into; the last full-text change is the only usable payload.
      def full_change_text(changes)
        change = changes.reverse.find { |item| !item.key?("range") }
        change ? change.fetch("text", "").to_s : ""
      end

      def did_save(params)
        publish_diagnostics(params.dig("textDocument", "uri"))
      end

      def did_close(params)
        uri = params.dig("textDocument", "uri")
        @workspace.close(uri)
        notify("textDocument/publishDiagnostics",
               "uri" => uri, "diagnostics" => [])
      end

      # `workspace/didChangeWatchedFiles`: an open document whose file
      # changed on disk is reloaded from disk and re-diagnosed; a deleted
      # file closes its document and clears its diagnostics.
      def did_change_watched_files(params)
        Array(params && params["changes"]).each do |change|
          uri = change["uri"]
          next unless uri

          if change["type"].to_i == 3
            close_watched_file(uri)
          else
            reload_watched_file(uri)
          end
        end
      end

      def reload_watched_file(uri)
        document = @workspace.document(uri)
        return unless document && File.file?(document.path)

        text = File.read(document.path, encoding: "UTF-8")
        return if text == document.text

        @workspace.change(uri: uri, text: text)
        publish_diagnostics(uri)
      end

      def close_watched_file(uri)
        return unless @workspace.document(uri)

        @workspace.close(uri)
        notify("textDocument/publishDiagnostics",
               "uri" => uri, "diagnostics" => [])
      end

      def publish_diagnostics(uri)
        return unless uri

        notify("textDocument/publishDiagnostics",
               "uri" => uri,
               "diagnostics" => @workspace.diagnostics(uri))
      end

      def uri_of(message)
        message.dig("params", "textDocument", "uri")
      end

      def position_of(message)
        message.dig("params", "position") || { "line" => 0, "character" => 0 }
      end

      def include_declaration?(message)
        message.dig("params", "context", "includeDeclaration") != false
      end

      def respond(message, result)
        write("jsonrpc" => "2.0", "id" => message["id"], "result" => result)
      end

      def respond_error(message, code, text)
        write("jsonrpc" => "2.0", "id" => message["id"],
              "error" => { "code" => code, "message" => text.to_s })
      end

      def notify(method, params)
        write("jsonrpc" => "2.0", "method" => method, "params" => params)
      end

      def read_message
        headers = read_headers
        return nil unless headers

        length = headers["content-length"].to_i
        body = @input.read(length)
        return nil if body.nil? || body.empty?

        JSON.parse(body)
      end

      def read_headers
        headers = {}
        loop do
          line = @input.gets
          return nil unless line

          line = line.sub(/\r?\n\z/, "")
          break if line.empty?

          name, value = line.split(":", 2)
          headers[name.downcase] = value.to_s.strip
        end
        headers
      end

      def write(payload)
        json = JSON.generate(payload)
        @output.write("Content-Length: #{json.bytesize}\r\n\r\n#{json}")
        @output.flush
      end
    end
  end
end
