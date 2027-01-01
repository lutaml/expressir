# frozen_string_literal: true

module Expressir
  # Measurement tiers over the standards corpus (TODO.sota/07 part 2)
  # and the public conformance matrix artifact (issue #1068).
  module Conformance
    autoload :Matrix, "#{__dir__}/conformance/matrix"
    autoload :Trend, "#{__dir__}/conformance/trend"
  end
end
