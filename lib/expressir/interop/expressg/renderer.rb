# frozen_string_literal: true

require "json"
require "open3"
require "rbconfig"
require "tmpdir"

module Expressir
  module Interop
    module Expressg
      # Renders a DIM 0.2 document to SVG through etassia — the engine
      # owns the layout (elkr) and the SVG renderer; expressir keeps no
      # EXPRESS-G layout or SVG drawing code of its own (expressir#1057).
      #
      # expressir declares no etassia dependency. The renderer finds an
      # etassia engine in this order:
      #
      # 1. `EXPRESSIR_ETASSIA_BIN` — explicit etassia executable
      #    (`etassia render FILE -o OUT`).
      # 2. the `etassia` gem loaded in-process (`Etassia.render`, which
      #    routes DIM documents to the native engine).
      # 3. the `etassia-native` gem loaded in-process
      #    (`Etassia::Native.render_dim`).
      # 4. a lightweight Ruby bridge process requiring
      #    `etassia/native` (outside expressir's bundle, so a globally
      #    installed `etassia-native` is used).
      # 5. the `etassia` executable on PATH.
      #
      # `EXPRESSIR_ETASSIA_LIB` adds an etassia checkout's lib directory
      # to the load path before the gem is required; `ETASSIA_NATIVE_LIB`
      # (read by etassia-native itself) points at a native library built
      # from another etassia-rs commit.
      #
      # DIM 0.2 rendering needs an etassia carrying etassia/etassia#597
      # and etassia/etassia-rs#117; an engine that predates it raises
      # {UnsupportedError} naming the reason.
      class Renderer
        LIB_ENV = "EXPRESSIR_ETASSIA_LIB"
        BIN_ENV = "EXPRESSIR_ETASSIA_BIN"

        class Error < Expressg::Error; end
        # The document handed to the renderer is not a DIM 0.2 document.
        class InvalidDocumentError < Error; end
        # No etassia engine (gem, native wrapper or executable) exists.
        class UnavailableError < Error; end
        # An etassia engine exists but cannot render DIM 0.2 (it predates
        # DIM 0.2, or its native DIM engine is absent).
        class UnsupportedError < Error; end
        # The engine failed while rendering the document.
        class RenderError < Error; end

        # The Ruby bridge run in a child process when no etassia module
        # is loadable in-process. It speaks to the etassia-native gem
        # only (ffi + json), not the full notation registry.
        BRIDGE_SCRIPT = <<~RUBY
          require "json"
          begin
            require "etassia/native"
          rescue LoadError => e
            warn JSON.generate("kind" => "unavailable",
                               "message" => e.message)
            exit 4
          end
          begin
            $stdin.binmode
            $stdout.binmode
            source = $stdin.read.force_encoding(Encoding::UTF_8)
            print Etassia::Native.render_dim(source)
          rescue StandardError => e
            info = { "kind" => "error", "class" => e.class.name,
                     "message" => e.message }
            if e.class.name == "Etassia::Native::RenderError"
              info["error_class"] = e.error_class
            end
            warn JSON.generate(info)
            exit 1
          end
        RUBY

        # DIM 0.2 vocabulary an engine that predates DIM 0.2 rejects as
        # unknown fields (the released DIM 0.1 parser rejects `title` first).
        DIM_02_FIELDS = %w[
          title description shape stroke bars frame divider line ends labels
          link placement side offset children ports sections
        ].freeze

        UNSUPPORTED_PATTERN = Regexp.union(
          "DIM version", "not supported", "speaks", "DIM renderer",
          "etassia-native", "no DIM", "unknown variant"
        ).freeze

        def self.render(document)
          new.render(document)
        end

        def initialize(env: nil)
          @env = env
        end

        # The rendered SVG document as a String.
        def render(document)
          json, parsed = normalize_document(document)
          validate_version!(parsed)

          explicit = explicit_executable
          return render_via_cli(json, explicit) if explicit

          return render_via_api(json) unless api_module.nil?
          return render_via_native(json) unless native_module.nil?

          result = render_via_bridge(json)
          return result[:svg] if result && result[:svg]

          cli = cli_executable
          return render_via_cli(json, cli) if cli

          raise UnavailableError, unavailable_message
        end

        private

        # ---- document validation ----

        def normalize_document(document)
          case document
          when Hash
            [JSON.generate(document), document]
          when String
            [document, parse_json(document)]
          else
            raise InvalidDocumentError,
                  "DIM document must be a Hash or a JSON String, got #{document.class}"
          end
        end

        def parse_json(document)
          JSON.parse(document)
        rescue JSON::ParserError => e
          raise InvalidDocumentError, "DIM document is not valid JSON: #{e.message}"
        end

        def validate_version!(document)
          unless document.is_a?(Hash)
            raise InvalidDocumentError,
                  "DIM document must be a JSON object, got #{document.class}"
          end

          version = document["dim"]
          return if version == Dim::DIM_VERSION

          raise InvalidDocumentError,
                "the EXPRESS-G renderer renders DIM #{Dim::DIM_VERSION} " \
                "documents only; got DIM #{version.inspect} (emit the " \
                "document with Expressir::Interop::Expressg)"
        end

        # ---- backend discovery ----

        def env_value(name)
          source = @env || ENV
          value = source[name]
          value.nil? || value.empty? ? nil : value
        end

        def explicit_executable
          path = env_value(BIN_ENV)
          return nil if path.nil?
          unless File.file?(path) && File.executable?(path)
            raise UnavailableError,
                  "etassia executable not found at #{path} (#{BIN_ENV})"
          end

          path
        end

        def api_module
          return @api_module if defined?(@api_module)

          @api_module = load_module("etassia", "Etassia")
        end

        def native_module
          return @native_module if defined?(@native_module)

          @native_module = load_module("etassia/native", "Etassia::Native")
        end

        def load_module(feature, constant_name)
          prepend_checkout_lib
          require feature
          constant_name.split("::").inject(Object) do |namespace, name|
            namespace.const_get(name, false)
          end
        rescue LoadError, NameError
          nil
        end

        # Adds EXPRESSIR_ETASSIA_LIB (a checkout's lib directory, or a
        # checkout root holding lib/) to the load path.
        def prepend_checkout_lib
          lib = env_value(LIB_ENV)
          return if lib.nil?

          dir = if File.file?(File.join(lib, "etassia.rb"))
                  lib
                else
                  File.join(lib, "lib")
                end
          $LOAD_PATH.unshift(dir) unless $LOAD_PATH.include?(dir)
        end

        def cli_executable
          return @cli_executable if defined?(@cli_executable)

          @cli_executable = find_on_path("etassia")
        end

        def find_on_path(name)
          path = (@env || ENV)["PATH"] || ENV.fetch("PATH", nil)
          return nil if path.nil?

          path.split(File::PATH_SEPARATOR).each do |dir|
            next if dir.empty?

            candidate = File.join(dir, name)
            return candidate if File.file?(candidate) && File.executable?(candidate)
          end
          nil
        end

        # ---- backends ----

        def render_via_api(json)
          ensure_svg(api_module.render(json), "etassia")
        rescue Error
          raise
        rescue StandardError => e
          raise classify_failure(e)
        end

        def render_via_native(json)
          ensure_svg(native_module.render_dim(json), "etassia-native")
        rescue Error
          raise
        rescue StandardError => e
          raise classify_failure(e)
        end

        # Runs the bridge script in a child process outside expressir's
        # bundle. Returns { svg: } on success, nil when the
        # etassia-native gem is not loadable there (so the caller can
        # fall back to a CLI executable), and raises a classified error
        # when the native engine answered with a failure.
        def render_via_bridge(json)
          args = []
          lib_dir = bridge_lib_dir
          args += ["-I", lib_dir] if lib_dir
          args += ["-e", BRIDGE_SCRIPT]
          stdout, stderr, status = capture_subprocess(
            ruby_executable, args, stdin_data: json
          )
          if status.success?
            return { svg: ensure_svg(utf8(stdout), "etassia-native") }
          end

          info = parse_bridge_error(stderr)
          return nil if info.nil? && status.exitstatus == 4
          if info && info["kind"] == "unavailable"
            return nil
          end

          raise bridge_failure(info, stderr, status)
        end

        def bridge_lib_dir
          lib = env_value(LIB_ENV)
          return nil if lib.nil?

          File.file?(File.join(lib, "etassia.rb")) ? lib : File.join(lib, "lib")
        end

        def parse_bridge_error(stderr)
          line = stderr.to_s.lines.reverse.find { |entry| entry.lstrip.start_with?("{") }
          return nil if line.nil?

          JSON.parse(line)
        rescue JSON::ParserError
          nil
        end

        def bridge_failure(info, stderr, status)
          if info.is_a?(Hash) && info["message"]
            message = info["message"].to_s
            if info["error_class"].to_s == "Unsupported" ||
                unsupported_message?(message)
              return unsupported_error(message)
            end

            return RenderError.new("etassia failed to render DIM 0.2: #{message}")
          end

          detail = stderr.to_s.strip
          RenderError.new(
            with_detail(
              "etassia-native bridge failed (exit #{status.exitstatus})",
              detail,
            ),
          )
        end

        def render_via_cli(json, executable)
          Dir.mktmpdir("expressir-expressg-") do |dir|
            input = File.join(dir, "diagram.dim")
            output = File.join(dir, "diagram.svg")
            File.binwrite(input, json)
            stdout, stderr, status = capture_subprocess(
              executable, ["render", input, "--output", output]
            )
            unless status.success?
              raise classify_cli_failure(stdout, stderr, status)
            end

            unless File.file?(output)
              detail = [stderr, stdout].map { |text| text.to_s.strip }
                .reject(&:empty?).join(" ")
              raise RenderError,
                    with_detail("etassia did not write an SVG", detail)
            end

            ensure_svg(File.binread(output), "etassia")
          end
        end

        def capture_subprocess(executable, args, stdin_data: nil)
          cmd = [executable, *args]
          run = lambda do
            options = stdin_data.nil? ? {} : { stdin_data: stdin_data }
            if @env
              Open3.capture3(@env, *cmd, **options)
            else
              Open3.capture3(*cmd, **options)
            end
          end
          if defined?(Bundler) && Bundler.respond_to?(:with_unbundled_env)
            Bundler.with_unbundled_env(&run)
          else
            run.call
          end
        end

        def ruby_executable
          RbConfig.ruby
        end

        def utf8(text)
          text.dup.force_encoding(Encoding::UTF_8)
        end

        def ensure_svg(svg, engine)
          unless svg.is_a?(String) && !svg.empty?
            raise RenderError, "#{engine} rendered no SVG output"
          end

          unless svg.lstrip.start_with?("<", "<?xml")
            raise RenderError, "#{engine} did not return an SVG document"
          end

          svg
        end

        # ---- error classification ----

        def classify_failure(error)
          name = error.class.name.to_s
          message = error.message.to_s
          if name == "Etassia::Native::RenderError" &&
              native_error_class(error).to_s == "Unsupported"
            return unsupported_error(message)
          end
          if %w[
            Etassia::Dim::UnsupportedError
            Etassia::Native::Unavailable
          ].include?(name)
            return unsupported_error(message)
          end
          return unsupported_error(message) if unsupported_message?(message)

          RenderError.new("etassia failed to render DIM 0.2: #{message}")
        end

        def native_error_class(error)
          error.error_class if error.instance_of?(::Etassia::Native::RenderError)
        end

        def classify_cli_failure(stdout, stderr, status)
          detail = [stderr, stdout].map { |text| text.to_s.strip }
            .reject(&:empty?).join(" ")
          return unsupported_error(detail) if unsupported_message?(detail)

          RenderError.new(
            with_detail(
              "etassia render failed (exit #{status.exitstatus})", detail
            ),
          )
        end

        def with_detail(base, detail)
          detail.empty? ? base : "#{base}: #{detail}"
        end

        def unsupported_message?(message)
          return true if message.match?(UNSUPPORTED_PATTERN)

          field = message[/unknown field [`'"]([^`'"]+)[`'"]/, 1]
          !field.nil? && DIM_02_FIELDS.include?(field)
        end

        def unsupported_error(detail)
          UnsupportedError.new(
            "etassia cannot render DIM 0.2: #{detail}. DIM 0.2 rendering " \
            "requires an etassia release carrying etassia/etassia#597 and " \
            "etassia/etassia-rs#117 (the etassia-native engine with DIM 0.2 " \
            "support)",
          )
        end

        def unavailable_message
          "etassia is not available: install the etassia gem (with " \
            "etassia-native), set #{BIN_ENV} to an etassia executable, or " \
            "set #{LIB_ENV} to an etassia checkout's lib directory"
        end
      end
    end
  end
end
