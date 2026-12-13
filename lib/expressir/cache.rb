# frozen_string_literal: true

require "fileutils"

module Expressir
  # The parse-cache facade (expressir#845): read, write and invalidate
  # cached EXPRESS models through one contract, so consumers no longer
  # rescue expressir's internal cache errors to drive invalidation.
  #
  # A miss is +nil+, never an exception: a missing, corrupted or
  # stale (written by another expressir version) cache all read as
  # +nil+ from {load} and {fetch}, and {status} tells which. Only
  # operational failures — an unreadable directory, a full disk —
  # raise {Error}, because those are not cache states.
  #
  #   repository = Expressir::Cache.fetch(cache_path) do
  #     Expressir::Express::Parser.from_file(schema_path)
  #   end
  #
  # The file is the EXPRC1 envelope (a SHA-256 digest over deflated
  # Marshal data) that Expressir::Express::Cache reads and writes;
  # Marshal is only safe for trusted, locally generated files, so a
  # cache path must never point at an untrusted file.
  class Cache
    # An operational failure of the cache itself (not a cache state):
    # an I/O error, or a content object the envelope cannot encode.
    class Error < Expressir::Error; end

    # The cache states {status} reports.
    STATUSES = %i[ok missing corrupt stale].freeze

    class << self
      # The cached model, or +nil+ on a miss.
      #
      # @param file [String] the cache path
      # @param root_path [String] prepended to the cached model's file
      #   paths (a portable cache stores them relative to its root)
      # @return [Model::ModelElement, nil] the cached model
      # @raise [Error] on an I/O failure
      def load(file, root_path: nil)
        cache = Expressir::Express::Cache.from_file(file, root_path: root_path)
        cache.content
      rescue Errno::ENOENT,
             Expressir::Express::Error::CacheCorruptedError,
             Expressir::Express::Error::CacheVersionMismatchError
        nil
      rescue SystemCallError => e
        raise Error, "cannot read the cache #{file}: #{e.message}"
      end

      # The cached model, or the block's model stored in its place.
      # The block runs only on a miss.
      #
      # @param file [String] the cache path
      # @param root_path [String] as for {load}
      # @yieldreturn [Model::ModelElement] the model to cache
      # @return [Model::ModelElement]
      # @raise [Error] on an I/O failure
      def fetch(file, root_path: nil)
        cached = load(file, root_path: root_path)
        return cached if cached

        content = yield
        store(file, content, root_path: root_path)
        content
      end

      # Which state the cache is in.
      #
      # @param file [String] the cache path
      # @return [Symbol] one of STATUSES
      # @raise [Error] on an I/O failure
      def status(file)
        Expressir::Express::Cache.from_file(file)
        :ok
      rescue Errno::ENOENT
        :missing
      rescue Expressir::Express::Error::CacheCorruptedError
        :corrupt
      rescue Expressir::Express::Error::CacheVersionMismatchError
        :stale
      rescue SystemCallError => e
        raise Error, "cannot read the cache #{file}: #{e.message}"
      end

      # Write the model into the cache, atomically: the envelope is
      # encoded into a sibling temporary file and renamed over the
      # cache, so a reader sees the previous cache or the new one, and
      # a crashed write leaves no partial file behind.
      #
      # @param file [String] the cache path
      # @param content [Model::ModelElement] the model to cache
      # @param root_path [String] stripped from the model's file paths
      #   (a portable cache stores them relative to its root)
      # @return [nil]
      # @raise [Error] on an I/O or encoding failure
      def store(file, content, root_path: nil)
        dir = File.dirname(File.expand_path(file))
        FileUtils.mkdir_p(dir)
        tmp = File.join(dir, ".#{File.basename(file)}.#{Process.pid}.tmp")
        begin
          Expressir::Express::Cache.to_file(tmp, content, root_path: root_path)
          File.rename(tmp, file)
        rescue StandardError => e
          FileUtils.rm_f(tmp)
          raise Error, "cannot write the cache #{file}: #{e.message}"
        end
        nil
      end

      # Remove the cache file.
      #
      # @param file [String] the cache path
      # @return [Boolean] whether a file was removed
      # @raise [Error] on an I/O failure
      def invalidate(file)
        File.delete(file)
        true
      rescue Errno::ENOENT
        false
      rescue SystemCallError => e
        raise Error, "cannot remove the cache #{file}: #{e.message}"
      end
    end
  end
end
