# frozen_string_literal: true

require "rubygems/package"

# Builds the lib-only x64-mingw32 platform stub (the parsanol-ruby
# release protocol). The newest x64-mingw32 Ruby is 3.0, outside the
# cross-gem ABI set and this gem's Ruby >= 3.2 floor, so a native gem
# cannot exist for that platform; the stub carries the pure-Ruby parser
# fallback so the platform matrix on RubyGems is complete for resolvers.
spec = Gem::Specification.load("expressir.gemspec")
spec.platform = Gem::Platform.new("x64-mingw32")
spec.extensions = []
spec.files = spec.files.reject { |path| path.start_with?("ext/") }
Gem::Package.build(spec)
