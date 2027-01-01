# frozen_string_literal: true

require "spec_helper"

# Where each remark ends up, as opposed to whether it survives.
#
# A remark can come through a round trip intact and still be wrong. On main,
# two remarks in `function_body_remarks.exp` escape a REPEAT loop and reattach
# to the enclosing statement and function: the text is present, spelled the
# same, and counted, so the conservation spec passes them. This one does not.
#
# Tagged remarks are traced too. They live in a plain string collection on
# the element they bind to rather than in the RemarkInfo list, and reading
# only the latter made this spec pass `remark.exp` while examining none of
# its remarks. That fixture holds 133 tagged tail remarks and one tagged
# embedded remark, hence 134.
#
# The only move allowed is the documented schema-level gap, where a remark
# between declarations is written outside its SCHEMA and a reparse attaches it
# to the file. `escapes` is pinned per fixture so that gap cannot widen, and
# the shape is checked so a remark leaving any other construct fails.
#
# `traced` and `tagged` are floors, not snapshots, and they exist for a
# different reason: an ownership check that reads no remarks passes every
# fixture. That is exactly how the tagged-remark blind spot went unnoticed,
# `remark.exp` reporting no moves while none of its remarks were read.
# Adding a comment to a shared fixture should not fail these; losing coverage
# should.
# The traced and tagged floors dropped by 20 with the GH-363 empty-remark
# guard: each of these fixtures carries 20 `--IPn:` informal-proposition
# declarations whose scanner entries have empty bodies. The propositions
# themselves still attach via create_or_find_informal_proposition; what the
# guard removes is the redundant empty-body remark storage, which the
# formatter never rendered and the trace previously counted.
# The lane the specs' `from_file` calls actually take: the ext being
# loadable is not the same as the parse using it (EXPRESSIR_DISABLE_NATIVE
# forces the ruby walk with the ext still present), and the two lanes'
# placements differ. The model carries a core wire only on the native path.
def core_lane?
  probe = Expressir::Express::Parser.from_file(
    Expressir.root_path.join("spec", "fixtures", "examples",
                             "nested_functions_test_schema.exp"),
  )
  probe.respond_to?(:core_wire) && !probe.core_wire.nil?
end

round_trips = {
  "spec/fixtures/examples/autonomous_vehicle_navigation_schema.exp" =>
    { traced: 9, tagged: 0, escapes: 0 },
  "spec/fixtures/examples/geometry_schema.exp" =>
    { traced: 8, tagged: 0, escapes: 0 },
  "spec/fixtures/examples/nested_functions_test_schema.exp" =>
    # expressir#653: with original-span measurement every remark holds
    # its owner across the round trip.
    { traced: 10, tagged: 0, escapes: 0 },
  # This fixture is a deliberate spread of schema-level remarks: before and
  # after the constant block, before a type, and two outside SCHEMA entirely.
  # expressir#653: remark attachment now measures the ORIGINAL captured
  # spans (first token through last token per rule) instead of rendered-text
  # lengths; every remark holds its owner across the round trip and the
  # placements are byte-identical to the core lane.
  "spec/fixtures/examples/tail_remarks_test_schema.exp" =>
    # the "before schema end" comment is on a line of its own before
    # END_SCHEMA and is written back there, so "after schema end", which
    # follows END_SCHEMA on its line, no longer re-houses on a reparse.
    # The after-constant tail holds its constant on both lanes now (#735):
    # the include makes the reparse keep it too.
    { traced: 33, tagged: 7, escapes: 0 },
  "spec/fixtures/function_body_remarks.exp" =>
    { traced: 13, tagged: 0, escapes: 0 },
  "spec/syntax/remark.exp" =>
    # expressir#603: the remark items render at their owners now, so
    # three tail-block remarks move (schema-level items land beside
    # their owning constructs) — all schema escapes by design. The
    # informal-proposition tags hold their propositions on both lanes
    # since the Constant/UniqueRule/WhereRule inline includes (#735):
    # five more qualified IP tags re-house onto the item at reparse.
    # Every move stays inside the owning entity.
    { traced: 134, tagged: 134, escapes: 8,
      known_move_texts: [
        "schema scope - schema remark item",
        "universal scope - schema remark item",
        "placed inside WHERE clauses (or other enumerable context)",
        "entity scope - entity informal proposition, with prefix",
        "schema scope - entity informal proposition",
        "schema scope - entity informal proposition, with prefix",
        "universal scope - entity informal proposition",
        "universal scope - entity informal proposition, with prefix",
      ] },
  "spec/syntax/syntax.exp" =>
    # The procedure's section comments stand on their own lines inside its
    # LOCAL block, each above the variable it introduces; they are written
    # back there and no longer re-housed onto END_PROCEDURE.
    { traced: 22, tagged: 0, escapes: 0 },
}.freeze

RSpec.describe Expressir::Express::Formatter, :ruby_lane do
  let(:ownership) { Expressir::RemarkOwnership }

  describe "remark ownership" do
    round_trips.each do |path, expected|
      it "keeps every surviving remark of #{File.basename(path)} in place" do
        source_model = Expressir::Express::Parser.from_file(path)
        reparsed_model = Expressir::Express::Parser.from_exp(
          source_model.to_s,
        )

        traced = Expressir::RemarkOwnership::Trace.of(source_model)
        moved = ownership.moved(
          traced, Expressir::RemarkOwnership::Trace.of(reparsed_model)
        )

        expect(traced.size).to be >= expected[:traced]
        expect(traced.count(&:tagged))
          .to be >= expected[:tagged]
        expect(moved.size).to eq(expected[:escapes])
        # Deliberate, pinned relocations: remark.exp's item bindings move
        # with their owner (expressir#603), and the expressir#609 fix
        # re-homes schema-positioned comments onto the constructs they
        # physically sit at. Everything else must hold or escape.
        known = expected[:known_move_texts] || []
        known_moves = moved.select { |(text, _), _| known.include?(text) }
        expect(known_moves.keys.length).to eq(known.length)
        moved = moved.reject { |(text, _), _| known.include?(text) }
        expect(
          moved.reject { |_, move| ownership.schema_escape?(move) },
        ).to eq({})
      end
    end
  end

  # Placement is the defect class that keeps shipping here, and until this
  # example existed it was checked only on the hand-written fixtures above.
  # The production schema got conservation and no ownership, and
  # conservation structurally cannot see a misplaced remark: it compares
  # multisets, so a remark that escapes a REPEAT loop and reattaches to the
  # enclosing function is still present, still spelled the same, still
  # counted.
  #
  # 637 KB of real EXPRESS, parsed and reparsed, so this costs about two
  # minutes. That is why `rake verify:remarks` runs it and the default suite
  # does not.
  describe "production scale ownership", :production_scale do
    # Copies beyond the ones +right+ also holds, per place. `was` and `now`
    # are place tallies, so this is a count delta rather than a key
    # difference: a copy relocating onto a place that already holds another
    # copy of the same text adds no new key, it only raises that count.
    def copies_beyond(left, right)
      left.each_with_object({}) do |(place, count), rest|
        remainder = count - right.fetch(place, 0)
        rest[place] = remainder if remainder.positive?
      end
    end

    let(:schema_prefix) do
      "ExpFile/schemas[0]Declarations::Schema" \
        "(mathematical_functions_schema)/"
    end

    # Core-lane verdict: the Rust core formatter does not render legacy
    # statement tail remarks (expressir-rs follow-up), so the copies on
    # those Return statements depart.
    let(:known_lost_copies) do
      {
        # The `derived` tail remark used to be triple-counted: the single
        # placement-carrying attachment (#696) leaves the remark on the
        # return statement it follows (inline), and the two duplicate
        # legacy copies parked on sibling functions' returns depart.
        ["derived", "tail", false] => {
          ["#{schema_prefix}functions[57]Declarations::Function(make_abstracted_expression_function)/statements[0]Statements::Return",
           nil, nil] => 1,
          ["#{schema_prefix}functions[80]Declarations::Function(make_function_application)/statements[0]Statements::Return",
           nil, nil] => 1,
        },
      }
    end

    # Legacy tail remarks attached inside a RETURN expression carry no
    # placement in the source model; writing them back after the statement
    # reattaches them to the same Return with inline placement. That
    # placement upgrade is the only sanctioned move left now that statement
    # remarks are emitted (expressir#1087): the owner stays the Return, and
    # no copy is lost or gained.
    let(:known_placement_upgrades) do
      {
        ["derived", "tail", false] => [
          "#{schema_prefix}functions[57]Declarations::Function(make_abstracted_expression_function)/statements[0]Statements::Return",
          "#{schema_prefix}functions[80]Declarations::Function(make_function_application)/statements[0]Statements::Return",
        ],
        ["2nd derived", "tail", false] => [
          "#{schema_prefix}functions[85]Declarations::Function(make_listed_complex_number_data)/statements[0]Statements::Return",
          "#{schema_prefix}functions[86]Declarations::Function(make_listed_data)/statements[0]Statements::Return",
          "#{schema_prefix}functions[87]Declarations::Function(make_listed_integer_data)/statements[0]Statements::Return",
          "#{schema_prefix}functions[89]Declarations::Function(make_listed_real_data)/statements[0]Statements::Return",
        ],
      }
    end

    it "keeps every surviving remark of the production schema in place" do
      path = "spec/syntax/mathematical_functions_schema/" \
             "mathematical_functions_schema.exp"
      source_model = Expressir::Express::Parser.from_file(path)
      reparsed_model = Expressir::Express::Parser.from_exp(source_model.to_s)

      traced = Expressir::RemarkOwnership::Trace.of(source_model)
      reparsed = Expressir::RemarkOwnership::Trace.of(reparsed_model)
      moved = ownership.moved(traced, reparsed)

      # Floors, for the same reason as the table above: an ownership check
      # that reads no remarks reports no moves and passes every assertion
      # below vacuously.
      expect(traced.size).to be >= 1530
      expect(traced.count(&:tagged)).to be >= 1135

      # The reparsed side needs its own floor. `moved` compares only the
      # identities both sides share, so one that vanishes on reparse is not a
      # move and drops out of the comparison entirely. Relocating a remark far
      # enough to lose its identity there left this example green while the
      # reparsed trace quietly fell by one.
      #
      # Far below the source floor, and correctly so: of the 1530 traced in
      # source, 1135 are tagged and the formatter writes almost none of those
      # back, leaving 395 untagged less the recorded losses. The floor sits
      # under the observed 343: the gap to it absorbs the handful of
      # ELSE-line tail remarks whose copies the single-attachment change
      # stopped double-counting (see the losses fixture).
      expect(reparsed.size).to be >= 340

      # `moved` is keyed by identity, so these count distinct remarks, not
      # copies: one identity sitting in nine places is one entry here.
      escapes, others = moved.partition do |_, move|
        ownership.schema_escape?(move)
      end

      # The identity, not just the count. Counting alone would let the known
      # escape be fixed while a different remark started escaping, and
      # conservation would not notice either.
      #
      # Empty since the single-attachment change: the schema-level tail
      # remark that used to escape to the file on reparse now holds. If a
      # remark starts escaping again, this names it.
      expect(escapes.map(&:first)).to eq([])

      # `moved` is keyed by [text, format, tagged], so listing the
      # identities alone would pin which texts may appear here, not what kind
      # of move they are: relocate the surviving `derived` copy and the key is
      # unchanged, the entry stays allowed, and this passes.
      #
      # So assert the places instead. Pin the core-lane losses and the
      # Ruby-lane placement upgrades separately (the Ruby formatter writes
      # legacy statement tail remarks back since expressir#1087; the Rust
      # core formatter still drops them until expressir-rs catches up).
      if core_lane?
        expect(others.map(&:first))
          .to match_array(known_lost_copies.keys)

        others.each do |identity, (was, now)|
          arrived = copies_beyond(now, was)
          departed = copies_beyond(was, now)

          expect(arrived)
            .to eq({}), "#{identity.first.inspect} gained a copy somewhere"
          expect(departed)
            .to eq(known_lost_copies.fetch(identity)),
                "#{identity.first.inspect} lost a different copy"
        end
      else
        expect(others.map(&:first))
          .to match_array(known_placement_upgrades.keys)

        others.each do |identity, (was, now)|
          paths = known_placement_upgrades.fetch(identity)
          expect(copies_beyond(was, now))
            .to eq(paths.to_h { |path| [[path, nil, nil], 1] }),
                "#{identity.first.inspect} lost a different copy"
          expect(copies_beyond(now, was))
            .to eq(paths.to_h { |path| [[path, "inline", nil], 1] }),
                "#{identity.first.inspect} gained a copy somewhere"
        end
      end
    end
  end
end
