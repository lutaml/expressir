# frozen_string_literal: true

module Expressir
  # Differential verification against the legacy reference EXPRESS
  # tools (eengine and EEP) — issue #1096.
  module Oracle
    autoload :Fetch, "#{__dir__}/oracle/fetch"
    autoload :Pins, "#{__dir__}/oracle/pins"
    autoload :Report, "#{__dir__}/oracle/report"
  end
end
