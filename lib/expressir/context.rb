# frozen_string_literal: true

module Expressir
  # The explicit operating context for Expressir, splitting Ractor-visible
  # state in two:
  #
  # * **Global read-only content** is derived from class definitions or
  #   registrations, computed once by the main Ractor, frozen and shared via
  #   {Context.publish_global}; every Ractor reads it.
  # * **Context** is per-Ractor runtime state (caches, parser instances,
  #   availability flags, seedable configuration) stored in the current
  #   Ractor's {Runtime} through {Context.local} and friends; it is never
  #   shared between Ractors.
  #
  # Workers never write class or module state. A worker seeds its own
  # Context from the latest published snapshot; registrations made in a
  # worker stay in that worker's Context.
  class Context
    # The per-Ractor storage for lazy caches and derived data.
    class Runtime
      def initialize
        @values = {}
      end

      def fetch(key)
        @values[key] || (@values[key] = yield)
      end

      def read(key)
        @values[key]
      end

      def write(key, value)
        @values[key] = value
      end

      def delete(key)
        @values.delete(key)
        nil
      end

      def clear!
        @values.clear
        nil
      end
    end

    RUNTIME_KEY = :__expressir_context_runtime__

    class << self
      # Whether this Ruby provides Ractor.
      def available?
        defined?(::Ractor) && ::Ractor.respond_to?(:current) &&
          ::Ractor.respond_to?(:main)
      end

      # Whether this is the main context: the only one allowed to publish
      # global content or to modify a class/module. Non-Ractor engines always
      # run in the main context.
      def main?
        return true unless available?

        if ::Ractor.respond_to?(:main?)
          ::Ractor.main?
        else
          ::Ractor.current.equal?(::Ractor.main)
        end
      end

      # The per-Ractor Runtime: one Runtime object per Ractor. Engines without
      # Ractor (or Rubies without Ractor-local storage) keep one per thread.
      def runtime
        if available? && ::Ractor.current.respond_to?(:[])
          ::Ractor.current[RUNTIME_KEY] ||= Runtime.new
        else
          Thread.current[RUNTIME_KEY] ||= Runtime.new
        end
      end

      # Drop the runtime of the current Ractor (testing reset).
      def reset_runtime!
        runtime.clear!
      end

      # Per-Ractor context for +slot+, initialized from the block or +initial+
      # when absent.
      def local(slot, initial = nil)
        runtime.fetch(slot) { block_given? ? yield : initial }
      end

      # Per-Ractor context for +slot+ without seeding.
      def local_read(slot)
        runtime.read(slot)
      end

      # Per-Ractor context for +slot+ seeded from the latest published global
      # snapshot when there is one (workers), otherwise from +initial+.
      def local_seeded(slot, snapshot_slot, initial = nil)
        local(slot) do
          snapshot = global_read(snapshot_slot)
          snapshot ? snapshot.dup : initial
        end
      end

      # Store context in +slot+ for the current Ractor only.
      def local_set(slot, value)
        runtime.write(slot, value)
      end

      # Delete a context entry for the current Ractor only.
      def local_delete(slot)
        runtime.delete(slot)
      end

      # Clear a mutable collection in +slot+ for the current Ractor.
      def local_clear(slot)
        runtime.read(slot)&.clear
        nil
      end

      # Publish a snapshot of +value+ as global read-only content: a copied,
      # deeply frozen, Ractor-shareable structure every Ractor may read. Only
      # the main context publishes; elsewhere the value is returned as is.
      def publish(value)
        return value unless available? && main?

        shareable_copy(value)
      end

      # Publish +value+ under +slot+ into the gem-wide global read-only
      # table. The table is replaced (never mutated) so workers always read a
      # shareable snapshot.
      def publish_global(slot, value)
        return value unless available? && main?

        snapshot = publish(value)
        current = @global_content
        merged = current ? current.merge(slot => snapshot) : { slot => snapshot }
        @global_content = ::Ractor.make_shareable(merged)
        snapshot
      end

      # The published snapshot for +slot+, or nil when nothing has been
      # published yet.
      def global_read(slot)
        @global_content&.[](slot)
      end

      # Whether +value+ is already shareable global content.
      def published?(value)
        !available? || ::Ractor.shareable?(value)
      end

      # Make a value shareable when possible; return it unchanged when the
      # runtime has no Ractor.
      def shareable_value(value)
        return value unless available?

        ::Ractor.shareable?(value) ? value : ::Ractor.make_shareable(value)
      end

      # Resolve every lazy autoload under +namespace+ (recursively up to
      # +depth+), so a worker Ractor never triggers an autoload.
      def warm_autoloads(namespace, seen = {}, depth = 6)
        return if depth.negative? || seen[namespace]

        seen[namespace] = true
        module_constants = ::Module.instance_method(:constants)
        module_autoload = ::Module.instance_method(:autoload?)
        names = module_constants.bind_call(namespace, false)
        names.each do |name|
          next unless module_autoload.bind_call(namespace, name)

          begin
            namespace.const_get(name)
          rescue StandardError, LoadError
            next
          end
        end
        return if depth.zero?

        names.each do |name|
          child = begin
            namespace.const_get(name)
          rescue StandardError, LoadError
            next
          end
          next unless child.is_a?(Module)

          warm_autoloads(child, seen, depth - 1)
        end
      end

      # Deep-freeze and mark shareable every non-module constant under
      # +namespace+ (recursively), turning load-time tables, regexes, paths
      # and callables into global read-only content workers can read.
      def make_constants_shareable!(namespace, seen = {})
        return unless available? && main?
        return if seen[namespace]

        seen[namespace] = true
        module_constants = ::Module.instance_method(:constants)
        names = module_constants.bind_call(namespace, false)
        names.each do |name|
          value = begin
            namespace.const_get(name, false)
          rescue StandardError, LoadError
            next
          end
          if value.is_a?(Module)
            make_constants_shareable!(value, seen)
            next
          end
          next if ::Ractor.shareable?(value)

          begin
            ::Ractor.make_shareable(value)
          rescue StandardError
            next
          end
        end
      end

      # Build a deeply frozen, Ractor-shareable copy of global content.
      def shareable_copy(value)
        return value unless available?

        copied = case value
                 when ::Hash
                   value.each_with_object({}) do |(key, item), hash|
                     hash[shareable_copy(key)] = shareable_copy(item)
                   end
                 when ::Array
                   value.map { |item| shareable_copy(item) }
                 when ::String
                   value.frozen? ? value : value.dup.freeze
                 when ::Time
                   value.dup.freeze
                 when ::Proc
                   ::Ractor.shareable?(value) ? value : ::Ractor.make_shareable(value)
                 else
                   unless ::Ractor.shareable?(value)
                     raise TypeError, "cannot share #{value.class}"
                   end

                   value
                 end
        ::Ractor.make_shareable(copied)
      end
    end
  end
end
