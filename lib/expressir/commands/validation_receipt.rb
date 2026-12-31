# frozen_string_literal: true

require "thor"

module Expressir
  module Commands
    # `expressir receipt FILES...` (expressir#1041): run the semantic
    # checker and emit a deterministic, clause-cited validation receipt
    # as canonical JSON. Exits 0 once the receipt is emitted (even when
    # it records errors); use `verify-receipt` to gate on it.
    class ValidationReceipt < Base
      def run(*paths)
        format = (options[:format] || "json").to_s
        unless format == "json"
          raise Thor::Error,
                "unsupported receipt format '#{format}' (only json)"
        end

        receipt = Expressir::ValidationReceipt.generate(
          paths.flatten,
          dialect: options[:dialect],
          timestamp: !options[:no_timestamp],
          sign_key: options[:sign],
        )
        emit(receipt)
      rescue Expressir::ReceiptError => e
        raise Thor::Error, e.message
      end

      private

      def emit(receipt)
        if options[:output]
          File.write(options[:output], receipt)
          say "receipt written to #{options[:output]}"
        else
          $stdout.write(receipt)
        end
      end
    end
  end
end
