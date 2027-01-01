# frozen_string_literal: true

require "digest"
require "fileutils"
require "open3"
require "shellwords"

module Expressir
  module Oracle
    # Fetch and verify the pinned oracle release assets into
    # tmp/oracle (used by `rake oracle:fetch` / `rake oracle:fetch_eep`).
    module Fetch
      module_function

      def asset_for(assets, platform)
        assets[platform]
      end

      def release_url(release_source, tag, asset)
        "#{release_source}/releases/download/#{tag}/#{asset}"
      end

      def digest(path)
        Digest::SHA256.file(path).hexdigest
      end

      def verified?(path, sha256)
        File.file?(path) && digest(path) == sha256
      end

      # Ensure `target` holds the asset whose SHA-256 is `sha256`.
      # Returns :downloaded when the asset was written and :present
      # when a verified target was already in place.
      def ensure_asset(url:, target:, sha256:)
        return :present if verified?(target, sha256)

        FileUtils.mkdir_p(File.dirname(target))
        part = "#{target}.part"
        output, status = Open3.capture2e("curl", "-fSL", "-o", part, url)
        unless status.success?
          FileUtils.rm_f(part)
          raise "download failed: #{url}\n#{output}"
        end

        actual = digest(part)
        unless actual == sha256
          FileUtils.rm_f(part)
          raise "sha256 mismatch for #{url}: expected #{sha256}, got #{actual}"
        end

        FileUtils.rm_f(target)
        FileUtils.mv(part, target)
        FileUtils.chmod(0o755, target)
        :downloaded
      end

      def wrapper_content(binary:, arch:)
        "#!/bin/sh\nexec #{arch} #{Shellwords.escape(binary)} \"$@\"\n"
      end

      def write_wrapper(target:, binary:, arch:)
        FileUtils.mkdir_p(File.dirname(target))
        File.write(target, wrapper_content(binary: binary, arch: arch))
        FileUtils.chmod(0o755, target)
      end
    end
  end
end
