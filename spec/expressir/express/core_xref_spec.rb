# frozen_string_literal: true

require "spec_helper"

# The eengine-style cross-reference report through the ruby surface
# (eengine `--xref` parity): the report text rides the Rust core —
# the no-native lanes skip.
RSpec.describe Expressir::Express::Core do
  before do
    skip "native extension not available" unless Expressir::Express::Core::NATIVE_AVAILABLE &&
      Expressir::Core.respond_to?(:xref)
  end

  let(:schema) do
    <<~EXP
      SCHEMA xref_gate;
        ENTITY base;
          id : STRING;
        END_ENTITY;
        ENTITY product
          SUBTYPE OF (base);
          note : STRING;
        END_ENTITY;
        ENTITY holder;
          part : product;
        END_ENTITY;
      END_SCHEMA;
    EXP
  end

  let(:population) do
    <<~P21
      ISO-10303-21;
      HEADER;
      FILE_SCHEMA(('XREF_GATE'));
      ENDSEC;
      DATA;
      #1=BASE('b1');
      #2=PRODUCT('p1','note');
      #3=HOLDER(#2);
      ENDSEC;
      END-ISO-10303-21;
    P21
  end

  it "renders the eengine report through the native op" do
    report = described_class.xref(schema, population)

    aggregate_failures do
      expect(report).to start_with("/* Schemata: XREF_GATE */\n\n")
      expect(report).to include("--------------------------------------------------\n#2=PRODUCT\n    BASE.id: 'p1'\n    PRODUCT.note: 'note'\n")
      expect(report).to include("  refs: #3<HOLDER>\n")
      expect(report).to include("  refs: <<None>>\n")
    end
  end

  it "raises a runtime error on an unparseable population" do
    expect { described_class.xref(schema, "not a p21 file") }
      .to raise_error(RuntimeError, /xref:/)
  end
end
