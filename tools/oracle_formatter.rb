# frozen_string_literal: true

require "expressir"

# Collects the oracle differential example results and writes the
# deterministic parity report when ORACLE_REPORT_DIR is set. Load with:
#   rspec --require ./tools/oracle_formatter --format OracleFormatter
class OracleFormatter
  RSpec::Core::Formatters.register self, :example_passed, :example_failed,
                                   :example_pending, :close

  def initialize(_output)
    @examples = []
  end

  def example_passed(notification)
    record(notification.example, "passed")
  end

  def example_failed(notification)
    record(notification.example, "failed")
  end

  def example_pending(notification)
    record(notification.example, "pending")
  end

  def close(_notification)
    dir = ENV.fetch("ORACLE_REPORT_DIR", nil)
    return if dir.nil? || dir.empty?

    report = Expressir::Oracle::Report.build(examples: @examples)
    Expressir::Oracle::Report.write(report, dir: dir)
  end

  private

  def record(example, status)
    @examples << {
      "full_description" => example.full_description,
      "status" => status,
      "oracle_operation" => example.metadata[:oracle_operation],
      "pending_message" => example.execution_result.pending_message,
      "exception" => exception_payload(example),
    }
  end

  def exception_payload(example)
    error = example.exception
    return nil unless error

    { "class" => error.class.name, "message" => error.message }
  end
end
