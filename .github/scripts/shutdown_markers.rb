# frozen_string_literal: true

# The shutdown-crash marker script of expressir#957: the smallest
# sequence whose exit crashed Ruby 4.1 Windows in ~3% of runs after
# #956 (every crash printed M6 done first). Run by
# .github/workflows/diag-windows-41-shutdown.yml in a loop with WER
# LocalDumps enabled; `EXPRESSIR_DISABLE_NATIVE=1` is the control.
$stdout.sync = true
$stderr.sync = true
require "expressir"

puts "M1 require"
puts "M2 native=#{Expressir::Express::Core::NATIVE_AVAILABLE}"

if ENV["EXPRESSIR_DISABLE_NATIVE"] == "1"
  src = "SCHEMA smoke; ENTITY e; a : STRING; END_ENTITY; END_SCHEMA;"
  repo = Expressir::Express::Parser.from_exp(src)
  puts "M3 parsed=#{repo.schemas.first.id}"
  puts "M6 done"
  exit
end

repo = Expressir::Express::Parser.from_exp(
  "SCHEMA smoke; ENTITY e; a : STRING; END_ENTITY; END_SCHEMA;",
)
puts "M3 parsed=#{repo.schemas.first.id}"
puts "M4 core_set=#{Expressir::Express::Parser.core_set_available?}"
deep = Expressir::Express::Parser.from_file(
  File.expand_path("../../spec/fixtures/stack_depth_gate.exp", __dir__),
)
puts "M5 deep=#{deep.schemas.first.id}"
%w[expressir moxml lutaml parsanol leptris yeptris ffi].each do |gem_name|
  spec = Gem.loaded_specs[gem_name]
  puts "M5 #{gem_name}=#{spec&.version}"
end
puts "M6 done"
