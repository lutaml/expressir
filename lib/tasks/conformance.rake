# frozen_string_literal: true

desc "Property-based conformance harness over the full corpus " \
     "(parse → format → parse idempotence)"
task :conformance do
  ENV["EXPRESSIR_CONFORMANCE"] = "1"
  sh "bundle exec rspec spec/expressir/express/formatter_roundtrip_conformance_spec.rb"
end

namespace :conformance do
  desc "Regenerate the public conformance matrix (conformance-matrix.json + " \
       "docs/_pages/conformance.adoc)"
  task :matrix do
    require "expressir"

    root = Dir.pwd
    matrix = Expressir::Conformance::Matrix.build(root: root)
    json_path = File.join(root, Expressir::Conformance::Matrix::JSON_PATH)
    adoc_path = File.join(root, Expressir::Conformance::Matrix::ADOC_PATH)
    File.write(json_path, Expressir::Conformance::Matrix.render_json(matrix))
    File.write(adoc_path, Expressir::Conformance::Matrix.render_adoc(matrix))
    puts "wrote #{json_path} and #{adoc_path}"
  end

  namespace :matrix do
    desc "Fail when the committed conformance matrix artifacts are stale"
    task :check do
      require "expressir"

      root = Dir.pwd
      matrix = Expressir::Conformance::Matrix.build(root: root)
      expected = {
        Expressir::Conformance::Matrix::JSON_PATH =>
          Expressir::Conformance::Matrix.render_json(matrix),
        Expressir::Conformance::Matrix::ADOC_PATH =>
          Expressir::Conformance::Matrix.render_adoc(matrix),
      }
      stale = expected.reject do |relative, text|
        path = File.join(root, relative)
        File.file?(path) && File.read(path) == text
      end
      if stale.any?
        abort "conformance matrix is stale: #{stale.keys.join(', ')} — " \
              "run `bundle exec rake conformance:matrix`"
      end

      puts "conformance:matrix:check OK (#{expected.size} artifacts)"
    end
  end

  desc "Measure parse, diagnostic and idempotence rates over the corpus " \
       "and write a JSON trend artifact"
  task :trend do
    require "expressir"

    stepmod = ENV["STEPMOD_DIR"] ||
      File.expand_path("~/src/mn/iso-10303-stepmod")
    corpus = File.join(stepmod, "data/resources")
    files = Dir[File.join(corpus, "**/*.exp")]
      .select { |file| File.size(file) < 250_000 }
    output = ENV["CONFORMANCE_TREND_OUT"] || "conformance-trend.json"
    report = Expressir::Conformance::Trend.run(files, output: output)
    puts "wrote #{output} " \
         "(parse #{report['parse_rate']}, idempotence " \
         "#{report['idempotence_rate']}, diagnostics #{report['diagnostic_rate']})"
  end
end
