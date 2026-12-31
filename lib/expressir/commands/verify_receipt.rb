# frozen_string_literal: true

require "thor"

module Expressir
  module Commands
    # `expressir verify-receipt RECEIPT [FILES...]` (expressir#1041):
    # verify a validation receipt offline — recompute its canonical
    # digest, check each file's content digest, re-run the checker and
    # compare findings and summary, verify the optional Ed25519
    # signature. Exits 1 on any mismatch.
    class VerifyReceipt < Base
      def run(receipt_path, *paths)
        format = (options[:format] || "text").to_s
        unless %w[text json].include?(format)
          raise Thor::Error,
                "unsupported format '#{format}' (text or json)"
        end

        result = verify(receipt_path, paths.flatten)
        emit(result, receipt_path, format)
        return if result["verified"]

        raise Thor::Error,
              "receipt verification failed: #{result['errors'].join('; ')}"
      rescue Expressir::ReceiptError => e
        raise Thor::Error, e.message
      end

      private

      def verify(receipt_path, paths)
        Expressir::ValidationReceipt.verify_file(
          receipt_path,
          files: paths,
          key: options[:key] || options[:public_key],
          verify_signature: options[:verify_signature] == true,
        )
      end

      def emit(result, receipt_path, format)
        if format == "json"
          $stdout.write(Expressir::Receipt.generate(result))
        else
          result_lines(result, receipt_path).each { |line| say line }
        end
      end

      def result_lines(result, receipt_path)
        checks = result["checks"]
        lines = ["receipt: #{receipt_path}",
                 "receipt_digest: #{checks['receipt_digest']}"]
        Array(checks["files"]).each do |file|
          lines << "file #{file['path']}: #{file['status']}"
        end
        lines << "findings: #{checks['findings']}"
        lines << "summary: #{checks['summary']}"
        lines << "signature: #{checks['signature']}"
        lines << (result["verified"] ? "VERIFIED" : "NOT VERIFIED")
        result["errors"].each { |error| lines << "error: #{error}" }
        lines
      end
    end
  end
end
