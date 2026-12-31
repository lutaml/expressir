# frozen_string_literal: true

require "spec_helper"
require "expressir"
require "expressir/eval"
require "tmpdir"

# Issue #1048 residual 3: interface resolution for USE / REFERENCE
# targets (ISO 10303-11 clause 11; 15.25 step 5 interface-chained
# names). A target schema present in the loaded repository resolves
# through the model's parent chain — same file, cross-file repositories
# and directly added repository schemas. An interface whose target
# schema is absent from the loaded model cannot resolve the interfaced
# declarations, so it contributes no chain names (11.1/11.2 define
# visibility from an existing foreign schema; 11.4 implicit interfaces
# still require the referenced declarations; 15.25 adds interface names
# only for declarations brought in by USE/REFERENCE).
RSpec.describe Expressir::Eval::TypeResolver do
  let(:source_exp) do
    <<~EXPRESS
      SCHEMA source_repo;
        TYPE posint = INTEGER;
        END_TYPE;

        CONSTANT
          answer : INTEGER := 42;
        END_CONSTANT;

        FUNCTION double(n : INTEGER) : INTEGER;
          RETURN (n * 2);
        END_FUNCTION;
      END_SCHEMA;
    EXPRESS
  end

  let(:target_exp) do
    <<~EXPRESS
      SCHEMA target_repo;
        REFERENCE FROM source_repo (posint AS hisposint, answer, double);

        FUNCTION from_repo : INTEGER;
          LOCAL
            n : hisposint := 5;
          END_LOCAL;
          RETURN (double(n) + answer);
        END_FUNCTION;

        FUNCTION imported_types : SET OF STRING;
          LOCAL
            n : hisposint := 5;
          END_LOCAL;
          RETURN (TYPEOF(n));
        END_FUNCTION;
      END_SCHEMA;
    EXPRESS
  end

  let(:expected_types) do
    contain_exactly("TARGET_REPO.HISPOSINT", "SOURCE_REPO.POSINT",
                    "INTEGER", "NUMBER")
  end

  def target_interpreter(repository)
    schema = repository.schemas.find { |candidate| candidate.id == "target_repo" }
    Expressir::Eval::Interpreter.new(schema: schema)
  end

  it "resolves a target schema in another file of a loaded repository (11.2, 15.25)" do
    Dir.mktmpdir do |dir|
      source_path = File.join(dir, "source.exp")
      target_path = File.join(dir, "target.exp")
      File.write(source_path, source_exp)
      File.write(target_path, target_exp)
      repository = Expressir::Express::Parser.from_files(
        [source_path, target_path],
      )
      interpreter = target_interpreter(repository)
      expect(interpreter.call("from_repo", [])).to eq(52)
      expect(interpreter.call("imported_types", []).elements)
        .to expected_types
    end
  end

  it "resolves a target schema across ExpFiles of Repository.new(files:) (11.2)" do
    repository = Expressir::Model::Repository.new(
      files: [
        Expressir::Express::Parser.from_exp(source_exp),
        Expressir::Express::Parser.from_exp(target_exp),
      ],
    )
    interpreter = target_interpreter(repository)
    expect(interpreter.call("from_repo", [])).to eq(52)
    expect(interpreter.call("imported_types", []).elements)
      .to expected_types
  end

  it "resolves a target schema built by Model::Repository.from_files (11.2)" do
    Dir.mktmpdir do |dir|
      source_path = File.join(dir, "source.exp")
      target_path = File.join(dir, "target.exp")
      File.write(source_path, source_exp)
      File.write(target_path, target_exp)
      repository = Expressir::Model::Repository.from_files(
        [source_path, target_path],
      )
      interpreter = target_interpreter(repository)
      expect(interpreter.call("from_repo", [])).to eq(52)
      expect(interpreter.call("imported_types", []).elements)
        .to expected_types
    end
  end

  it "resolves a target schema in a JSON LER package round trip (11.2)" do
    Dir.mktmpdir do |dir|
      repository = Expressir::Model::Repository.new(
        files: [
          Expressir::Express::Parser.from_exp(source_exp),
          Expressir::Express::Parser.from_exp(target_exp),
        ],
      )
      package_path = File.join(dir, "eval_resolution.ler")
      repository.export_to_package(
        package_path,
        name: "Eval Resolution",
        version: "1.0.0",
        express_mode: "include_all",
        resolution_mode: "resolved",
        serialization_format: "json",
      )
      loaded = Expressir::Model::Repository.from_package(package_path)
      interpreter = target_interpreter(loaded)
      expect(interpreter.call("from_repo", [])).to eq(52)
      expect(interpreter.call("imported_types", []).elements)
        .to expected_types

      # Windows: Ensure zip files are released before cleanup
      GC.start if Gem.win_platform?
    end
  end

  it "resolves a target schema held directly by Repository.new(schemas:) (11.2)" do
    source = Expressir::Express::Parser.from_exp(source_exp).schemas.first
    target = Expressir::Express::Parser.from_exp(target_exp).schemas.first
    repository = Expressir::Model::Repository.new(schemas: [source, target])
    interpreter = target_interpreter(repository)
    expect(interpreter.call("from_repo", [])).to eq(52)
    expect(interpreter.call("imported_types", []).elements)
      .to expected_types
  end

  it "resolves a target schema added through Repository#add_schema (11.2)" do
    repository = Expressir::Model::Repository.new
    repository.add_schema(
      Expressir::Express::Parser.from_exp(source_exp).schemas.first,
    )
    repository.add_schema(
      Expressir::Express::Parser.from_exp(target_exp).schemas.first,
    )
    interpreter = target_interpreter(repository)
    expect(interpreter.call("from_repo", [])).to eq(52)
    expect(interpreter.call("imported_types", []).elements)
      .to expected_types
  end

  describe "interface target absent from the loaded model (11.1, 11.2, 11.4)" do
    let(:schema) do
      Expressir::Express::Parser.from_exp(<<~EXPRESS).schemas.first
        SCHEMA absent_model;
          USE FROM absent_schema (point);
          REFERENCE FROM absent_schema (some_type, some_const, some_fn);

          ENTITY holder;
            p : point;
            n : some_type;
          END_ENTITY;

          FUNCTION holder_point_types(h : holder) : SET OF STRING;
            RETURN (TYPEOF(h.p));
          END_FUNCTION;

          FUNCTION holder_value_types(h : holder) : SET OF STRING;
            RETURN (TYPEOF(h.n));
          END_FUNCTION;

          FUNCTION local_unresolved_type_types : SET OF STRING;
            LOCAL
              lst : some_type := [1, 2];
            END_LOCAL;
            RETURN (TYPEOF(lst));
          END_FUNCTION;

          FUNCTION missing_constant : INTEGER;
            RETURN (some_const);
          END_FUNCTION;
        END_SCHEMA;
      EXPRESS
    end

    let(:population) do
      Expressir::P21::Parser.parse(<<~P21)
        ISO-10303-21;
        HEADER;
        FILE_DESCRIPTION((''),'2;1');
        FILE_NAME('','','','','','','');
        FILE_SCHEMA(('ABSENT_MODEL'));
        ENDSEC;
        DATA;
        #1=HOLDER(#2,5);
        #2=POINT(1.0,2.0);
        ENDSEC;
        END-ISO-10303-21;
      P21
    end

    let(:interpreter) do
      Expressir::Eval::Interpreter.new(schema: schema, population: population)
    end

    let(:holder) do
      Expressir::Eval::Values::Instance.new(
        id: "1", record: population.instances["#1"],
      )
    end

    it "contributes no interface chain names for an unresolvable use/ref target (15.25)" do
      expect(interpreter.call("holder_point_types", [holder]).elements)
        .to contain_exactly("POINT")
      expect(interpreter.call("holder_value_types", [holder]).elements)
        .to contain_exactly("INTEGER", "NUMBER")
      expect(interpreter.call("local_unresolved_type_types", []).elements)
        .to contain_exactly("LIST")
    end

    it "reports an unresolvable constant as an unbound identifier (11.2)" do
      expect { interpreter.call("missing_constant", []) }
        .to raise_error(Expressir::Eval::Error,
                        /unbound identifier 'some_const'/)
    end
  end
end
