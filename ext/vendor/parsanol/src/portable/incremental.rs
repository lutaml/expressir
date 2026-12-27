//! Incremental Parsing Support
//!
//! This module provides incremental parsing capabilities, allowing efficient
//! re-parsing when only small portions of the input change.
//!
//! # Overview
//!
//! Traditional packrat parsing requires re-parsing the entire input when any
//! change is made. Incremental parsing tracks:
//! 1. **Dirty regions** - portions of input that have changed
//! 2. **Cache invalidation** - which cached results are affected
//! 3. **Reuse** - which results can be safely reused
//!
//! # Architecture
//!
//! ```text
//! ┌─────────────────────────────────────────────────────────────────┐
//! │                    Incremental Parser                            │
//! ├─────────────────────────────────────────────────────────────────┤
//! │  Input V1: "hello world"                                        │
//! │  Cache: {pos:0, atom:1} -> {end:5, ast:...}                     │
//! │         {pos:6, atom:1} -> {end:11, ast:...}                    │
//! └─────────────────────────────────────────────────────────────────┘
//!                          │
//!                          ▼ Edit: Change "world" -> "rust"
//! ┌─────────────────────────────────────────────────────────────────┐
//! │                    Dirty Region Tracker                          │
//! ├─────────────────────────────────────────────────────────────────┤
//! │  Change: offset=6, old_len=5, new_len=4                         │
//! │  Dirty range: [6, 11)                                           │
//! │  Affected cache entries: positions >= 6                         │
//! └─────────────────────────────────────────────────────────────────┘
//!                          │
//!                          ▼ Re-parse
//! ┌─────────────────────────────────────────────────────────────────┐
//! │                    Incremental Result                            │
//! ├─────────────────────────────────────────────────────────────────┤
//! │  Reused cache entries: 1 (position 0-5)                         │
//! │  Re-parsed entries: 1 (position 6+)                             │
//! │  Time saved: ~50%                                               │
//! └─────────────────────────────────────────────────────────────────┘
//! ```
//!
//! # Usage
//!
//! ```rust,ignore
//! use parsanol::portable::{Grammar, AstArena, incremental::IncrementalParser};
//!
//! // Create incremental parser
//! let grammar = /* ... */;
//! let mut parser = IncrementalParser::new(&grammar);
//!
//! // Initial parse
//! let input = "hello world";
//! let result = parser.parse(input)?;
//!
//! // Edit and re-parse
//! let new_input = "hello rust";
//! let edit = Edit { offset: 6, old_length: 5, new_length: 4 };
//! let result = parser.parse_with_edit(new_input, edit)?;
//! ```

use super::{
    arena::{AstArena, ContainerSpan},
    ast::{AstNode, ParseError},
    cache::{DenseCache, FrameEdit, NodeTag},
    grammar::{is_state_atom, Atom, Grammar, RepetitionTag},
    parser::StackDispatch,
};

/// Represents a change to the input
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Edit {
    /// Byte offset where the change starts
    pub offset: usize,
    /// Length of the old text being replaced
    pub old_length: usize,
    /// Length of the new text
    pub new_length: usize,
}

impl Edit {
    /// Create a new edit
    #[inline]
    pub fn new(offset: usize, old_length: usize, new_length: usize) -> Self {
        Self {
            offset,
            old_length,
            new_length,
        }
    }

    /// Create an insertion edit
    #[inline]
    pub fn insert(offset: usize, length: usize) -> Self {
        Self {
            offset,
            old_length: 0,
            new_length: length,
        }
    }

    /// Create a deletion edit
    #[inline]
    pub fn delete(offset: usize, length: usize) -> Self {
        Self {
            offset,
            old_length: length,
            new_length: 0,
        }
    }

    /// Create a replacement edit
    #[inline]
    pub fn replace(offset: usize, old_length: usize, new_length: usize) -> Self {
        Self {
            offset,
            old_length,
            new_length,
        }
    }

    /// Calculate the delta (change in length)
    #[inline]
    pub fn delta(&self) -> isize {
        self.new_length as isize - self.old_length as isize
    }

    /// Get the range affected by this edit (in old coordinates)
    #[inline]
    #[allow(dead_code)]
    pub fn old_range(&self) -> std::ops::Range<usize> {
        self.offset..self.offset + self.old_length
    }

    /// Check if this edit affects a position (in old coordinates)
    #[inline]
    #[allow(dead_code)]
    pub fn affects_position(&self, pos: usize) -> bool {
        pos >= self.offset
    }

    /// Translate a position from old to new coordinates
    #[inline]
    pub fn translate_position(&self, pos: usize) -> usize {
        if pos <= self.offset {
            pos
        } else if pos <= self.offset + self.old_length {
            // Position inside deleted region -> map to start of edit
            self.offset + self.new_length
        } else {
            // Position after edit -> apply delta
            ((pos as isize) + self.delta()) as usize
        }
    }
}

/// Tracks dirty regions in the input
#[derive(Debug, Clone)]
pub struct DirtyRegionTracker {
    /// List of dirty regions (non-overlapping, sorted by start)
    regions: Vec<DirtyRegion>,
}

/// A dirty region in the input
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct DirtyRegion {
    /// Start byte offset (inclusive)
    pub start: usize,
    /// End byte offset (exclusive)
    pub end: usize,
}

impl DirtyRegion {
    /// Create a new dirty region
    #[inline]
    pub fn new(start: usize, end: usize) -> Self {
        Self { start, end }
    }

    /// Check if a position is within this region
    #[inline]
    pub fn contains(&self, pos: usize) -> bool {
        pos >= self.start && pos < self.end
    }

    /// Check if this region overlaps with another
    #[inline]
    pub fn overlaps(&self, other: &DirtyRegion) -> bool {
        self.start < other.end && other.start < self.end
    }

    /// Merge this region with another (they must overlap or be adjacent)
    #[inline]
    pub fn merge(&self, other: &DirtyRegion) -> DirtyRegion {
        DirtyRegion {
            start: self.start.min(other.start),
            end: self.end.max(other.end),
        }
    }
}

impl DirtyRegionTracker {
    /// Create a new dirty region tracker
    #[inline]
    pub fn new() -> Self {
        Self {
            regions: Vec::new(),
        }
    }

    /// Mark a region as dirty
    pub fn mark_dirty(&mut self, region: DirtyRegion) {
        // Find where to insert/merge
        let mut merged = region;
        let mut insert_at = None;
        let mut remove_count = 0;

        for (i, existing) in self.regions.iter().enumerate() {
            if existing.end < merged.start {
                // Existing region is before, continue
                continue;
            } else if existing.start > merged.end {
                // Existing region is after, insert here
                insert_at = Some(i);
                break;
            } else {
                // Overlapping or adjacent, merge
                merged = merged.merge(existing);
                if insert_at.is_none() {
                    insert_at = Some(i);
                }
                remove_count += 1;
            }
        }

        if remove_count > 0 {
            // Remove merged regions and insert the combined one
            let idx = insert_at.unwrap();
            self.regions.drain(idx..idx + remove_count);
            self.regions.insert(idx, merged);
        } else if let Some(idx) = insert_at {
            self.regions.insert(idx, merged);
        } else {
            self.regions.push(merged);
        }
    }

    /// Mark an edit as dirty
    #[inline]
    pub fn mark_edit(&mut self, edit: &Edit) {
        self.mark_dirty(DirtyRegion::new(edit.offset, edit.offset + edit.old_length));
    }

    /// Check if a position is dirty
    pub fn is_dirty(&self, pos: usize) -> bool {
        // Binary search for efficiency with many regions
        self.regions
            .binary_search_by(|r| {
                if r.end <= pos {
                    std::cmp::Ordering::Less
                } else if r.start > pos {
                    std::cmp::Ordering::Greater
                } else {
                    std::cmp::Ordering::Equal
                }
            })
            .is_ok()
    }

    /// Check if a range overlaps with any dirty region
    pub fn is_range_dirty(&self, start: usize, end: usize) -> bool {
        self.regions.iter().any(|r| r.start < end && start < r.end)
    }

    /// Get all dirty regions
    #[inline]
    pub fn regions(&self) -> &[DirtyRegion] {
        &self.regions
    }

    /// Clear all dirty regions
    #[inline]
    pub fn clear(&mut self) {
        self.regions.clear();
    }

    /// Check if there are any dirty regions
    #[inline]
    pub fn is_empty(&self) -> bool {
        self.regions.is_empty()
    }
}

impl Default for DirtyRegionTracker {
    fn default() -> Self {
        Self::new()
    }
}

/// Incremental parser that efficiently re-parses after edits
pub struct IncrementalParser<'a> {
    /// The compiled grammar
    grammar: std::borrow::Cow<'a, Grammar>,

    /// Packrat cache (preserved across parses)
    cache: DenseCache,

    /// Stable arena backing snapshot-marked cache entries: adopted
    /// node data that must survive across parses (TODO.perf/4).
    snapshot_arena: AstArena,

    /// Session-owned persistent output arena for the `*_retained`
    /// parse family (TODO.perf/9): node data from every retained
    /// parse stays valid, so retention keeps full container entries
    /// with no adoption copy and the previous parse TREE persists
    /// alongside the memo window.
    output_arena: AstArena,

    /// Dirty region tracker
    dirty_tracker: DirtyRegionTracker,

    /// The previous retained parse's root node (splice graft source)
    /// and its repetition-body item boundaries (pos, end) in input
    /// coordinates, collected during the last retention pass.
    last_root: Option<AstNode>,
    body_chain: Vec<(u32, u32)>,
    /// The root repetition's iteration bounds from the most recent
    /// parse, staged here because the parser is consumed (into_cache)
    /// before the chain assignment below.
    last_spine_trace: Vec<(u32, u32)>,
    spliced_parses: usize,

    /// Previous input length (for position translation)
    prev_input_len: usize,

    /// The pending single edit's suffix shift: (edit_end in OLD input
    /// coordinates, length delta). Set by the single-edit re-parse
    /// entrypoints; the retention pass keys the surviving suffix
    /// entries at delta-shifted positions (rs#542). Multi-edit calls
    /// leave it None and keep the cutoff-only window.
    pending_shift: Option<(u32, i64)>,
    /// The session's failed-attempt read extents (token-width fast
    /// path, stage 3, `read_marks::ReadMarks`): handed to the portable
    /// parser for each parse, taken back after; spliced at the edit
    /// with the memo keys, reset at a cold full parse.
    read_marks: Option<crate::portable::read_marks::ReadMarks>,
    /// The fast path's session state (token-width fast path, stage 4):
    /// the stage-1 certificate, computed once per session, and the
    /// stage-2 leaf table. The table is exact after a seed and a pure
    /// span shift; a spliced step that re-derived an item marks it
    /// stale and the item-scoped repair re-pairs it at the step's
    /// end. Default ON; `PARG_NO_TOKEN_FASTPATH` opts out (receipt
    /// 2026-12-08 section 9: the switch wins on both traces).
    cert: std::sync::Arc<crate::portable::token_cert::TokenCert>,
    /// The certified string-kernel atoms with their specs (computed
    /// once per session): a kernel leaf pairs with the atom whose scan
    /// reproduces its exact span.
    span_specs: Vec<(
        usize,
        std::sync::Arc<crate::portable::string_shape::StringSpanSpec>,
    )>,
    leaf_table: crate::portable::token_leaf::LeafTable,
    leaf_table_exact: bool,
    token_fastpath: bool,
    /// Steps the token-width fast path took (the S0 counter).
    spliced_fastpath: usize,
    /// The edits of the steps the fast path took, not yet registered
    /// with the memo's frame (the design's stage 6). A fast-path step
    /// parses nothing, so the frame's registration — the kills, the two
    /// axis rebuilds, a compaction at the frame's budget — waits for the
    /// next step that consults the memo, which registers them in order.
    /// The sequence is the one the immediate path would have made, so
    /// the frame it produces is identical; the step that parses pays the
    /// registration (the incumbent's own cost dwarfs it there).
    deferred_frame_edits: Vec<FrameEdit>,

    /// The edit end in NEW coordinates after the shift applied — the
    /// floor above which the parse's FRESH suffix entries stay
    /// retained post-parse (they are already in the new coordinates).
    /// usize::MAX when no shift applied.
    applied_suffix_floor: usize,

    /// The spine runs the last FULL parse recorded, keyed
    /// `(atom_id, run_start, depth, items)` — depth 1 is the top-level
    /// run (the path-splice chain), deeper runs are the nested lists
    /// the multi-level splice bridges at. Cleared whenever a splice
    /// moves coordinates (only a full parse re-derives them).
    spine_runs: Vec<SpineRun>,
    /// The spine bodies the parser watches (every unbounded run
    /// records its iteration bounds).
    spine_bodies: Vec<usize>,
    /// The FIRST discovered spine, computed once per session — the
    /// splice gate re-deriving it per keystroke was an O(atoms) BFS
    /// with three heap allocations on every edit (the nav phase's
    /// bulk; the same waste class the construction lever fixed).
    spine_first: Option<crate::portable::spine::Spine>,
    /// Whether the grammar carries Dynamic atoms (splice refusal),
    /// computed once per session like the analysis.
    has_dynamic: bool,
    /// Memoized `path_between` results for the deep probe's
    /// (splice body → recorded-run rep) pairs — each miss was a full
    /// grammar BFS, re-run per spine body per keystroke. Shared: the
    /// walk hands the plans an `Arc` bump, never a step-wise clone.
    deep_paths: std::collections::HashMap<
        (usize, usize),
        Option<std::sync::Arc<Vec<crate::portable::spine::SpineStep>>>,
    >,
    /// Body atom → the unbounded repetition atom for that body (the
    /// id spine runs are recorded under).
    body_reps: std::collections::HashMap<usize, usize>,
    /// Retained parses rebuilt via the deep (nested-run) surgery.
    spliced_deep: usize,
    /// Deep items rebuilt by the token-width surgery (one leaf
    /// re-lexed, the member never re-derived).
    spliced_token: usize,
    /// Token-width hits that took the run form (several leaves of one
    /// character class's repetition).
    spliced_run: usize,
    /// The grammar's string-shape memo, shared with every per-edit
    /// parser (the detection is a property of the grammar).
    string_shapes: crate::portable::parser::StringShapeMemo,
    /// The last deep surgery's nesting levels (diagnostic).
    deep_levels: usize,
    /// The token-width surgery's switch (the A/B lever).
    token_splice: bool,
    /// The lazy edit frame's switch: the per-edit prune registers on
    /// the memo's frame instead of re-keying the table (the
    /// `PARG_NO_LAZY_FRAME` A/B lever).
    lazy_frame: bool,
    /// The nesting walk's depth: how many nesting levels the deep
    /// candidate search descends (1 = the first nested list only; the
    /// `PARG_NO_NESTING_WALK` A/B lever).
    nesting_walk: usize,
    /// The path-splice's persisted item bounds (the spine list's
    /// items, current-input coordinates). Seeded by one drain after a
    /// full parse; every later keystroke derives its bounds by shift
    /// (below unchanged, above += delta) plus ONE bridge probe for the
    /// edited item — no per-keystroke drain, no memo dependency (the
    /// body atom carries none).
    path_chain: Vec<(u32, u32)>,
    /// The leaf runs per spine run (the token-width splice's data
    /// channel, #796): 1:1 with spine_runs by run index, each run's
    /// item carrying the terminal matches inside it as (atom, start,
    /// end) RELATIVE to the item's start — item shifts never touch the
    /// records. Seeded by one drain after a full parse; a re-derived
    /// item (the deep probe) refreshes its own run from the probe's
    /// trace. EXACT OR EMPTY (#917): a step drops the frame of every
    /// item its edit meets (`edit_recorded_items`). A stale record does
    /// not only miss — the arena shift can land another leaf on a
    /// stale record's shifted coordinates, and the tree check then
    /// confirms the wrong leaf.
    leaf_stash: Vec<crate::portable::parser::LeafRecord>,

    /// The applied single edit (cutoff = edit start, edit end in OLD
    /// coordinates, delta), stashed by the shift retention for the
    /// splice's chain derivation. None when no shift applied.
    last_edit: Option<(usize, u32, i64)>,
    /// The O(atoms) analysis computed once per session (rs#528's
    /// splice diet): every edit's parser construction reuses it.
    analysis: std::sync::Arc<crate::portable::parser_analysis::ParserAnalysis>,

    /// Dead-node reclamation bookkeeping: the live entry count at the
    /// last pool compaction, and whether it has been seeded (the
    /// first parse seeds it; compaction runs when the pool doubles
    /// over the live set — the shift pass is O(pool), so the pool
    /// must not grow with the session).
    pool_live_estimate: usize,
    pool_seeded: bool,
    /// The pool's growth per edit (entries, an EMA) — the rate the
    /// compaction budget is tuned against.
    pool_growth_per_edit: f64,
    /// The pool length after the previous retained parse.
    pool_last_len: usize,
    /// The last compaction's wall cost (ns) — C in the budget rule.
    last_compact_cost_ns: u64,
    /// The leaf-table repair's span probes: answered from the arena's
    /// container records, answered by descent, and (audited) contradicted
    /// by one.
    span_probes: [usize; 3],
    /// Whether the repair's probes read the container records. Opt-in
    /// (`PARG_CONTAINER_SPAN`): on the doc0-3 traces the descent those
    /// probes replaced is cache-hot and the record read is not — the
    /// record costs more than it saves there.
    container_span_probe: bool,
}

/// The containers on a walk path: each entry is the step's index into
/// the shared path and the previous tree's node it navigated — the
/// patch reads the step from the path, so no step is ever cloned.
type PathContainers = Vec<(usize, AstNode)>;

/// One spine body's plan against the current item of the nesting walk.
struct LevelPlan {
    body: usize,
    steps: std::sync::Arc<Vec<crate::portable::spine::SpineStep>>,
    containers: PathContainers,
    list: AstNode,
    count: usize,
}

/// The selected nested-run candidate at one nesting level: where the
/// edit lands and what the level's list looks like.
struct DeepCandidate {
    item_start: usize,
    item_end_old: usize,
    span: usize,
    below: Vec<(usize, usize)>,
    above_shifted: Vec<(usize, usize)>,
    /// The list node inside the level's enclosing item.
    prev_deep_list: AstNode,
    /// The straddling item's index in that list.
    item_idx: usize,
    steps: std::sync::Arc<Vec<crate::portable::spine::SpineStep>>,
    /// The containers from the enclosing item down to the list, with
    /// the previous tree's nodes — the patch navigates them backward.
    containers: PathContainers,
}

/// One nesting level of the surgery, outermost first: the list whose
/// straddling item the next level (or the bridge) replaces, and the
/// run that level's items are recorded under.
struct DeepLevel {
    run_idx: usize,
    item_idx: usize,
    /// The straddling item's end after the edit: old end + delta for an
    /// enclosing level, the derived end for the deepest.
    item_end_new: usize,
    list: AstNode,
    steps: std::sync::Arc<Vec<crate::portable::spine::SpineStep>>,
    containers: PathContainers,
}

/// The nested-run surgery the arm executes after `into_cache` (the
/// deep bridge probe ran in the derivation; the patch reassembles the
/// containers from the deepest list up through every nesting level to
/// the level-0 item).
struct DeepPatch {
    /// The deepest item's new tree (the bridge probe's value).
    bridge_node: AstNode,
    /// The nesting levels, outermost first; the last is the deepest.
    levels: Vec<DeepLevel>,
    /// The deepest run's refreshed bounds (new coordinates).
    new_run_items: Vec<(u32, u32)>,
    /// The spine_runs entry the deepest run occupies.
    run_idx: usize,
    /// The re-derived item's fresh leaf run: (item index within the
    /// run, the leaves relative to the item start) — the surgery
    /// writes it into the session's leaf channel.
    fresh_leaves: Option<(usize, Vec<crate::portable::parser::LeafRecordItem>)>,
    /// The token-width form: when set, the deepest item's tree is the
    /// item with ONE leaf substituted, and `bridge_node` (the probe's
    /// value) was never derived.
    token: Option<TokenPatch>,
}

/// A successful path-splice: the level-0 item index, the item tree
/// for slot k (a bridge parse — or the deep surgery's patched item),
/// and the re-parsed sibling tails innermost-first.
struct SpliceOutcome {
    k: usize,
    bridge: AstNode,
    tails: Vec<Vec<AstNode>>,
    deep: Option<DeepPatch>,
    /// The tails whose roots this step re-derived (fresh pool
    /// allocations) with their spans — a memo-hit tail changed
    /// nothing. The bridge's fresh region is found by the walk (the
    /// drop spans derive from the fresh leaves' extents), so the item
    /// span itself is not needed.
    fresh_tails: Vec<(u32, u32, AstNode)>,
    /// This step's fresh records, absolute input coordinates in
    /// recording order (bridge and deep paths alike). Empty refuses
    /// the repair.
    records: Vec<(usize, u32, u32)>,
}

/// What the item-scoped leaf-table repair needs at the step's end:
/// the re-derived nodes (the bridge — for the deep surgery, the
/// patched item — and the fresh tail atoms, the only nodes the repair
/// walks), the fresh tails' spans, this step's fresh records, and the
/// pool watermark the step started with.
struct SpliceRepair {
    /// The nodes this step re-derived (the bridge — for the deep
    /// surgery, the patched container whose rebuilt members carry
    /// fresh slots — and the fresh tails): the only nodes the repair
    /// walks.
    nodes: Vec<AstNode>,
    records: Vec<(usize, u32, u32)>,
    pool_before: (usize, usize),
}

/// One recorded spine run: `(body atom, run start, watched depth,
/// item bounds)`.
pub(crate) type SpineRun = (usize, u32, usize, Vec<(u32, u32)>);

/// The token-width surgery's target inside a deep item: the
/// straddling leaf's producing atom (a pure byte matcher) and its OLD
/// span in input coordinates.
struct TokenLeaf {
    atom: usize,
    /// The leaf's start in the NEW input (where the re-lex runs).
    offset: usize,
    /// Its start in the already-shifted item tree (where the
    /// substitution finds it).
    tree_offset: usize,
    length: usize,
}

/// The token- and run-width surgery: the item tree the detection
/// confirmed against, the replaced leaves' OLD span (zero-wide when the
/// edit inserts between two leaves of a run; in the already-shifted
/// tree's coordinates), and the re-lexed leaves that take their place.
/// Applied when the session arena is back (after the parser is
/// consumed); it cannot miss — the detection read the span off this
/// very tree.
struct TokenPatch {
    item: AstNode,
    /// The replaced leaves' exact spans in the shifted tree (empty for
    /// an insertion between two leaves of a run). Exact, not a range: a
    /// deletion's shift can land a replaced leaf on the offset of an
    /// untouched leaf below the edit.
    old_spans: Vec<(u32, u32)>,
    new_leaves: Vec<AstNode>,
}

/// The tree's `InputRef` leaves in order, as (offset, length).
fn leaves_of(arena: &AstArena, node: &AstNode, out: &mut Vec<(u32, u32)>) {
    match node {
        AstNode::InputRef { offset, length } => out.push((*offset, *length)),
        AstNode::Array { pool_index, length } => {
            for child in arena.array_iter(*pool_index as usize, *length as usize) {
                leaves_of(arena, child, out);
            }
        }
        AstNode::Hash { pool_index, length } => {
            for v in arena.hash_values(*pool_index as usize, *length as usize) {
                leaves_of(arena, v, out);
            }
        }
        _ => {}
    }
}

/// Every LIVE leaf of the tree with the pool slot holding it, as
/// `(slot, offset, length)`: the leaf table's seed (the pool index also
/// holds superseded trees' dead leaves — only the tree names the live
/// ones). A hash-pool leaf's slot carries `AstArena::INDEX_HASH`.
fn leaf_slots_of(arena: &AstArena, node: &AstNode, out: &mut Vec<(u32, u32, u32)>) {
    match node {
        AstNode::InputRef { .. } => {}
        AstNode::Array { pool_index, length } => {
            let start = *pool_index as usize;
            for (i, child) in arena.array_iter(start, *length as usize).enumerate() {
                if let AstNode::InputRef { offset, length } = child {
                    out.push(((start + i) as u32, (*offset), (*length)));
                } else {
                    leaf_slots_of(arena, child, out);
                }
            }
        }
        AstNode::Hash { pool_index, length } => {
            let start = *pool_index as usize;
            for (i, child) in arena.hash_values(start, *length as usize).enumerate() {
                if let AstNode::InputRef { offset, length } = child {
                    out.push((
                        ((start + i) as u32) | AstArena::INDEX_HASH,
                        (*offset),
                        (*length),
                    ));
                } else {
                    leaf_slots_of(arena, child, out);
                }
            }
        }
        _ => {}
    }
}

/// The node's live leaf count (diagnostics only).
fn count_leaves(arena: &AstArena, node: &AstNode, out: &mut usize) {
    match node {
        AstNode::InputRef { .. } => *out += 1,
        AstNode::Array { pool_index, length } => {
            for child in arena.array_iter(*pool_index as usize, *length as usize) {
                count_leaves(arena, child, out);
            }
        }
        AstNode::Hash { pool_index, length } => {
            for v in arena.hash_values(*pool_index as usize, *length as usize) {
                count_leaves(arena, v, out);
            }
        }
        _ => {}
    }
}

/// Whether a container was allocated at or after the step's pool
/// watermark: a child's slot sits at or above its container's pool
/// index, so the container decides its subtree's freshness.
fn fresh_rooted(node: &AstNode, wm: (usize, usize)) -> bool {
    match node {
        AstNode::Array { pool_index, .. } => (*pool_index as usize) >= wm.0,
        AstNode::Hash { pool_index, .. } => (*pool_index as usize) >= wm.1,
        _ => true,
    }
}

/// A node's leaf span, by leftmost/rightmost descent only — O(depth),
/// not O(subtree). None when the subtree holds no leaves.
fn region_span(arena: &AstArena, node: &AstNode) -> Option<(u32, u32)> {
    let (first_off, _) = edge_leaf(arena, node, false)?;
    let last = edge_leaf(arena, node, true)?;
    Some((first_off, last.0 + last.1))
}

/// The node's first (or last) leaf, as (offset, length).
fn edge_leaf(arena: &AstArena, node: &AstNode, last: bool) -> Option<(u32, u32)> {
    match node {
        AstNode::InputRef { offset, length } => Some((*offset, *length)),
        AstNode::Array { pool_index, length } => {
            let mut iter = arena.array_iter(*pool_index as usize, *length as usize);
            if last {
                iter.rev().find_map(|c| edge_leaf(arena, c, last))
            } else {
                iter.find_map(|c| edge_leaf(arena, c, last))
            }
        }
        AstNode::Hash { pool_index, length } => {
            let mut iter = arena.hash_values(*pool_index as usize, *length as usize);
            if last {
                iter.rev().find_map(|c| edge_leaf(arena, c, last))
            } else {
                iter.find_map(|c| edge_leaf(arena, c, last))
            }
        }
        _ => None,
    }
}

/// The item's last leaf end in the coordinates BEFORE the edit (#917):
/// the arena shift moved every leaf at or above the cutoff, so a moved
/// leaf's end carries the delta; one below kept its coordinates. None
/// when the item holds no leaf.
fn last_leaf_end_old(arena: &AstArena, node: &AstNode, cutoff: u32, delta: i64) -> Option<usize> {
    let (offset, length) = edge_leaf(arena, node, true)?;
    let end = offset as usize + length as usize;
    Some(if offset >= cutoff {
        (end as i64 - delta).max(0) as usize
    } else {
        end
    })
}

/// The repair's span probes over the memo-hit containers: how many the
/// arena's container records answered, how many needed a descent, and how
/// many record answers a descent contradicted (always zero: a record is
/// trusted only where a walk confirmed it).
#[derive(Debug, Default)]
struct SpanProbes {
    enabled: bool,
    audit: bool,
    records: usize,
    descents: usize,
    mismatches: usize,
    /// The probes' own wall time (ns) — counted under `PARG_FASTPATH_DIAG`
    /// only: two clock reads per probe would otherwise price the probe.
    timed: bool,
    ns: u64,
    /// The walk's iteration census (diag only): the containers entered
    /// and the children visited.
    calls: usize,
    iters: usize,
}

/// Whether an old container's leaf span meets a drop span. The container
/// record answers in O(1); with no trusted record the descent answers.
/// Under `audit` the descent runs beside the record and the two must
/// agree.
fn meets_drop(
    arena: &mut AstArena,
    other: &AstNode,
    spans: &[(u32, u32)],
    probes: &mut SpanProbes,
) -> bool {
    let start = probes.timed.then(std::time::Instant::now);
    let answer = meets_drop_unclocked(arena, other, spans, probes);
    if let (Some(start), true) = (start, probes.timed) {
        probes.ns += start.elapsed().as_nanos() as u64;
    }
    answer
}

fn meets_drop_unclocked(
    arena: &mut AstArena,
    other: &AstNode,
    spans: &[(u32, u32)],
    probes: &mut SpanProbes,
) -> bool {
    let intersects = |lo: u32, hi: u32| spans.iter().any(|&(a, b)| lo < b && a < hi);
    if !probes.enabled {
        probes.descents += 1;
        return region_span(arena, other).is_some_and(|(lo, hi)| intersects(lo, hi));
    }
    let span = match arena.container_span(other) {
        ContainerSpan::Span(lo, hi) => {
            probes.records += 1;
            Some((lo, hi))
        }
        ContainerSpan::Leafless => {
            probes.records += 1;
            None
        }
        ContainerSpan::Unknown => {
            probes.descents += 1;
            return region_span(arena, other).is_some_and(|(lo, hi)| intersects(lo, hi));
        }
    };
    if probes.audit {
        let descended = region_span(arena, other);
        if descended != span {
            probes.mismatches += 1;
            eprintln!(
                "SPAN-RECORD MISMATCH {:?} record {span:?} descent {descended:?}",
                other
            );
        }
        debug_assert_eq!(
            descended, span,
            "the container record must answer what the descent does"
        );
    }
    span.is_some_and(|(lo, hi)| intersects(lo, hi))
}

/// The re-derived region's leaf walk, in two phases. A CONTAINER
/// descends when it was allocated at or after the step's pool
/// watermark (fresh — this step's derivation, the deep surgery's
/// rebuilt containers and copied leaf members included); an old
/// container's subtree is untouched tree (its rows survive). Phase 1
/// (`drops` None) collects the fresh leaves — their extents define
/// the drop spans. Phase 2 (`Some`) additionally collects the
/// restores: an old container under the walk descends ONLY when its
/// own span intersects a drop span (a memo-hit subtree inside the
/// re-derived stretch — its rows are dropped and restored here by
/// slot); an old container's direct leaves restore only in-drop.
fn region_walk(
    arena: &mut AstArena,
    node: &AstNode,
    wm: (usize, usize),
    drops: Option<&[(u32, u32)]>,
    fresh: &mut Vec<(u32, u32, u32)>,
    restore: &mut Vec<(u32, u32, u32)>,
    probes: &mut SpanProbes,
) {
    if probes.timed {
        probes.calls += 1;
        if let AstNode::Array { length, .. } | AstNode::Hash { length, .. } = node {
            probes.iters += *length as usize;
        }
    }
    let slot_fresh = |slot: u32| {
        if slot & AstArena::INDEX_HASH != 0 {
            ((slot & !AstArena::INDEX_HASH) as usize) >= wm.1
        } else {
            slot as usize >= wm.0
        }
    };
    // The spans are sorted by start and leaf-sized: the containing
    // one, if any, is among the last two starting at or before the
    // offset.
    let in_drop = |off: u32, spans: &[(u32, u32)]| {
        let idx = spans.partition_point(|&(lo, _)| lo <= off);
        spans[..idx]
            .iter()
            .rev()
            .take(2)
            .any(|&(lo, hi)| off >= lo && off < hi)
    };
    match node {
        AstNode::InputRef { .. } => {}
        AstNode::Array { pool_index, length } => {
            let start = *pool_index as usize;
            for i in 0..*length as usize {
                let slot = (start + i) as u32;
                let child = arena.array_item(start, i).clone();
                match &child {
                    AstNode::InputRef { offset, length } => {
                        if slot_fresh(slot) {
                            fresh.push((slot, *offset, *length));
                        } else if let Some(spans) = drops {
                            if in_drop(*offset, spans) {
                                restore.push((slot, *offset, *length));
                            }
                        }
                    }
                    other => {
                        if !fresh_rooted(other, wm) {
                            match drops {
                                // Phase 1: the untouched bulk skips.
                                None => continue,
                                // Phase 2: descend only into a
                                // memo-hit subtree the drop touches.
                                Some(spans) => {
                                    if !meets_drop(arena, other, spans, probes) {
                                        continue;
                                    }
                                }
                            }
                        }
                        region_walk(arena, other, wm, drops, fresh, restore, probes);
                    }
                }
            }
        }
        AstNode::Hash { pool_index, length } => {
            let start = *pool_index as usize;
            for i in 0..*length as usize {
                let slot = ((start + i) as u32) | AstArena::INDEX_HASH;
                let child = arena.hash_item(start, i).1.clone();
                match &child {
                    AstNode::InputRef { offset, length } => {
                        if slot_fresh(slot) {
                            fresh.push((slot, *offset, *length));
                        } else if let Some(spans) = drops {
                            if in_drop(*offset, spans) {
                                restore.push((slot, *offset, *length));
                            }
                        }
                    }
                    other => {
                        if !fresh_rooted(other, wm) {
                            match drops {
                                None => continue,
                                Some(spans) => {
                                    if !meets_drop(arena, other, spans, probes) {
                                        continue;
                                    }
                                }
                            }
                        }
                        region_walk(arena, other, wm, drops, fresh, restore, probes);
                    }
                }
            }
        }
        _ => {}
    }
}

/// The certified string-kernel atoms (stage 1's `Span` slots) with
/// their scan specs.
fn span_specs_of(
    grammar: &Grammar,
    cert: &crate::portable::token_cert::TokenCert,
) -> Vec<(
    usize,
    std::sync::Arc<crate::portable::string_shape::StringSpanSpec>,
)> {
    grammar
        .atoms
        .iter()
        .enumerate()
        .filter(|&(i, _)| cert.slot(i) == crate::portable::token_cert::SlotCert::Span)
        .filter_map(|(i, atom)| match atom {
            Atom::Named { atom: inner, .. } => Some((
                i,
                std::sync::Arc::new(crate::portable::string_shape::detect(grammar, *inner)?),
            )),
            _ => None,
        })
        .collect()
}

/// The tree's first `InputRef` offset, if it has one (empty
/// containers are skipped).
fn first_leaf_offset(arena: &AstArena, node: &AstNode) -> Option<u32> {
    match node {
        AstNode::InputRef { offset, .. } => Some(*offset),
        AstNode::Array { pool_index, length } => arena
            .array_iter(*pool_index as usize, *length as usize)
            .find_map(|child| first_leaf_offset(arena, child)),
        AstNode::Hash { pool_index, length } => arena
            .hash_values(*pool_index as usize, *length as usize)
            .find_map(|v| first_leaf_offset(arena, v)),
        _ => None,
    }
}

/// The tree's first `InputRef` node, if it has one (empty containers
/// are skipped) — the leaf a re-lexed capture carries.
fn first_leaf_node(arena: &AstArena, node: &AstNode) -> Option<AstNode> {
    match node {
        AstNode::InputRef { .. } => Some(node.clone()),
        AstNode::Array { pool_index, length } => arena
            .array_iter(*pool_index as usize, *length as usize)
            .find_map(|child| first_leaf_node(arena, child)),
        AstNode::Hash { pool_index, length } => arena
            .hash_values(*pool_index as usize, *length as usize)
            .find_map(|v| first_leaf_node(arena, v)),
        _ => None,
    }
}

/// The fresh leaf run of a re-derived item: for each of its tree's
/// leaves, every traced production of that span as (atom, start, end)
/// relative to `item_start` — the innermost matcher first (the trace
/// runs deepest-first), pass-through wrappers and dead attempts after.
/// A memo-served wrapper's leaves have no trace and are dropped; the
/// straddling leaf always has one, since its wrapper spans the edit
/// and is re-derived.
fn leaf_frame_of(
    arena: &AstArena,
    node: &AstNode,
    item_start: usize,
    trace: &[crate::portable::parser::LeafRecordItem],
) -> Vec<crate::portable::parser::LeafRecordItem> {
    let mut refs = Vec::new();
    leaves_of(arena, node, &mut refs);
    refs.into_iter()
        .flat_map(|(o, l)| {
            let (s, e) = (o as usize, o as usize + l as usize);
            trace
                .iter()
                .filter(move |&&(_, ts, te)| ts as usize == s && te as usize == e)
                .map(move |&(a, _, _)| {
                    (
                        a,
                        s.saturating_sub(item_start) as u32,
                        e.saturating_sub(item_start) as u32,
                    )
                })
                .collect::<Vec<_>>()
        })
        .collect()
}

/// The instrument's verbosity level, read once: `PARG_SPLICE_PHASES`
/// gates per-step diagnostics, and a per-keystroke `env::var` is a
/// locked scan of the environment — the instrument must not cost a
/// measurable share of the step it measures.
fn phases_level() -> u8 {
    static LEVEL: std::sync::OnceLock<u8> = std::sync::OnceLock::new();
    *LEVEL.get_or_init(|| match std::env::var("PARG_SPLICE_PHASES").as_deref() {
        Ok("1") => 1,
        Ok("2") => 2,
        Ok("3") => 3,
        _ => 0,
    })
}

/// `PARG_SPLICE_DIAG` (the splice-gate refusal trace), read once.
fn splice_diag() -> bool {
    static ON: std::sync::OnceLock<bool> = std::sync::OnceLock::new();
    *ON.get_or_init(|| std::env::var("PARG_SPLICE_DIAG").as_deref() == Ok("1"))
}

/// `PARG_FASTPATH_DIAG` (the fast path's refusal reason per step), read
/// once.
fn fastpath_diag() -> bool {
    static ON: std::sync::OnceLock<bool> = std::sync::OnceLock::new();
    *ON.get_or_init(|| std::env::var("PARG_FASTPATH_DIAG").is_ok())
}

/// `PARG_FASTPATH_DIAG=2`: the fast-path step's sub-phase line beside the
/// refusal trace. [`fastpath_diag`]'s five components each name several
/// calls; this splits them (the marks splice and the memo's edit
/// registration, the arena's shift and the table's, the lookup, the
/// predicate, the patch, the bookkeeping).
fn fastpath_sub() -> bool {
    static ON: std::sync::OnceLock<bool> = std::sync::OnceLock::new();
    *ON.get_or_init(|| {
        std::env::var("PARG_FASTPATH_DIAG")
            .ok()
            .and_then(|v| v.parse::<u8>().ok())
            .is_some_and(|level| level >= 2)
    })
}

/// The fast path's sub-phase timers (`PARG_FASTPATH_DIAG=2`), in
/// microseconds: what [`fastpath_diag`]'s `invalidate`, `shift` and
/// `try` are made of.
#[derive(Debug, Default)]
struct FpSub {
    /// `earliest_dirty_offset` (the cutoff).
    cutoff: u128,
    /// The read-marks splice (`ReadMarks::splice`).
    marks: u128,
    /// The memo's lazy edit registration (`DenseCache::begin_edit`).
    begin_edit: u128,
    /// The arena's `shift_input_refs`.
    ashift: u128,
    /// The leaf table's shift.
    tshift: u128,
    /// The table lookup and the lazy producer pairing.
    lookup: u128,
    /// The predicate (`refusal` + `plan`: the diag trace runs it twice).
    pred: u128,
    /// The next-boundary coherence (N).
    nex: u128,
    /// The patch: the pool write and the arena's input copy.
    patch: u128,
    /// The bookkeeping: the item-bound shift and the root clone.
    bounds: u128,
}

impl FpSub {
    #[inline]
    fn add(field: &mut u128, elapsed: std::time::Duration) {
        *field += elapsed.as_micros();
    }
}

thread_local! {
    static DIAG_WALK_STEPS: std::cell::Cell<usize> = const { std::cell::Cell::new(0) };
}

/// `PARG_DIAG_WALK=lo-hi`: the walk steps the trace prints (the first
/// three by default).
fn diag_walk_range() -> Option<(usize, usize)> {
    static RANGE: std::sync::OnceLock<Option<(usize, usize)>> = std::sync::OnceLock::new();
    *RANGE.get_or_init(|| {
        let spec = std::env::var("PARG_DIAG_WALK").ok()?;
        let (lo, hi) = spec.split_once('-')?;
        Some((lo.parse().ok()?, hi.parse().ok()?))
    })
}

/// The node's shape for the walk trace: the variant and, for tagged
/// arrays and hashes, the head item.
fn node_kind(arena: &AstArena, node: &AstNode) -> String {
    match node {
        AstNode::Array { pool_index, length } => {
            let head = match arena.array_item(*pool_index as usize, 0) {
                AstNode::StringRef { pool_index: s } => arena.get_string(*s as usize).to_string(),
                AstNode::InputRef { offset, .. } => format!("@{offset}"),
                other => format!("{other:?}").chars().take(16).collect(),
            };
            format!("Array(len={}, tag={head})", *length as usize - 1)
        }
        AstNode::Hash { pool_index, length } => {
            let (key, _) = arena.hash_item(*pool_index as usize, 0);
            format!("Hash(len={}, key={key})", *length as usize - 1)
        }
        other => format!("{other:?}").chars().take(24).collect(),
    }
}

/// The first step `walk_containers` would refuse at, with the node it
/// refused: the walk trace's "where did the descent die".
fn walk_fail_step(
    arena: &AstArena,
    root: &AstNode,
    steps: &[crate::portable::spine::SpineStep],
) -> String {
    use crate::portable::spine::SpineStep;
    let mut node = root.clone();
    for (si, step) in steps.iter().enumerate() {
        let ok = match step {
            SpineStep::Named { name } => match &node {
                AstNode::Hash { pool_index, .. } => {
                    arena.hash_item(*pool_index as usize, 0).0 == *name
                }
                _ => false,
            },
            SpineStep::Sequence { index, .. } => match &node {
                AstNode::Array { length, .. } => (*index + 1) < *length as usize,
                _ => false,
            },
            SpineStep::Alternative { .. } => true,
        };
        if !ok {
            return format!("{si} ({step:?}) at {}", node_kind(arena, &node));
        }
        match step {
            SpineStep::Named { .. } => {
                if let AstNode::Hash { pool_index, .. } = &node {
                    node = arena.hash_item(*pool_index as usize, 0).1.clone();
                }
            }
            SpineStep::Sequence { index, .. } => {
                if let AstNode::Array { pool_index, .. } = &node {
                    node = arena.array_item(*pool_index as usize, *index + 1).clone();
                }
            }
            SpineStep::Alternative { .. } => {}
        }
    }
    "none".to_string()
}

fn is_pure_matcher(grammar: &Grammar, atom: usize) -> bool {
    // Deep enough for a compiled ABNF rule (named -> sequence ->
    // repetition -> alternative -> escape sequence -> alternative ->
    // sequence -> counted repetition -> regex is nine levels).
    is_pure_matcher_depth(grammar, atom, 32)
}

/// A context-free byte matcher: a function of the bytes alone. A
/// literal, a regex, and any composition of those — alternatives,
/// sequences, repetitions, captures (the string-shape kernel's named
/// rule emits its whole-string leaf from inside one), and lookaheads
/// over them. Depth-capped against cycles.
fn is_pure_matcher_depth(grammar: &Grammar, atom: usize, depth: u8) -> bool {
    if depth == 0 {
        return false;
    }
    let pure = |a: &usize| is_pure_matcher_depth(grammar, *a, depth - 1);
    match grammar.get_atom(atom) {
        Some(Atom::Str { .. }) | Some(Atom::Re { .. }) => true,
        Some(Atom::Alternative { atoms }) | Some(Atom::Sequence { atoms }) => {
            atoms.iter().all(pure)
        }
        Some(Atom::Repetition { atom, .. })
        | Some(Atom::Named { atom, .. })
        | Some(Atom::Lookahead { atom, .. })
        | Some(Atom::Entity { atom }) => pure(atom),
        _ => false,
    }
}

/// The item's leaf run after a token-width edit: the straddling leaf
/// (relative span `ls..le`) ends at `le + delta`, every leaf from it on
/// shifts by `delta`, the leaves before it are untouched. None when a
/// record meets the straddling leaf without being it (a dead attempt
/// wider than the leaf): where that span lands on the new input is
/// unknown, so the run is dropped rather than kept stale — the probe
/// re-records the item.
fn shifted_frame(
    frame: &[crate::portable::parser::LeafRecordItem],
    ls: u32,
    le: u32,
    delta: i64,
) -> Option<Vec<crate::portable::parser::LeafRecordItem>> {
    let sh = |v: u32| ((v as i64 + delta).max(0)) as u32;
    frame
        .iter()
        .map(|&(a, s, e)| {
            if s == ls && e == le {
                Some((a, s, sh(e)))
            } else if s >= le {
                Some((a, sh(s), sh(e)))
            } else if e <= ls {
                Some((a, s, e))
            } else {
                None
            }
        })
        .collect()
}

/// The run-width candidate: the edit lands in a run of leaves from ONE
/// pure matcher (a character class's repetition) — between two of them
/// (an insertion) or over a whole number of them (a deletion or a
/// replacement). Returns the matcher, the replaced leaves' spans
/// relative to the item in OLD coordinates (empty for an insertion),
/// and the boundary every later leaf shifts from (the replaced span's
/// end, or the insertion point). None unless the run names one matcher
/// and the replaced leaves tile the edit exactly — the deep probe's
/// domain otherwise.
fn token_run(
    leaf_stash: &[crate::portable::parser::LeafRecord],
    grammar: &Grammar,
    arena: &AstArena,
    site: &LeafSite,
    edit: EditSpan,
) -> Option<TokenRun> {
    let (_, frames) = leaf_stash.get(site.run_idx)?;
    let leaves = frames.get(site.item_idx)?;
    // The pure matchers recorded per span (inner first, outermost last
    // within one derivation; a dead attempt may add more).
    let mut spans: Vec<(u32, u32, Vec<u16>)> = Vec::new();
    for &(atom, ls, le) in leaves {
        if le <= ls || !is_pure_matcher(grammar, atom as usize) {
            continue;
        }
        match spans.iter_mut().find(|x| x.0 == ls && x.1 == le) {
            Some(x) => {
                if !x.2.contains(&atom) {
                    x.2.push(atom);
                }
            }
            None => spans.push((ls, le, vec![atom])),
        }
    }
    spans.sort_by_key(|x| x.0);
    let s = (edit.start - site.start) as u32;
    let e = (edit.end_old - site.start) as u32;
    // The run's matcher: common to every span of the run, and the
    // outermost of the common ones (not a branch of another common).
    let outermost = |run: &[&(u32, u32, Vec<u16>)]| -> Option<u16> {
        let first = &run[0].2;
        let common: Vec<u16> = first
            .iter()
            .copied()
            .filter(|a| run.iter().all(|x| x.2.contains(a)))
            .collect();
        let mut outer: Vec<u16> = common
            .iter()
            .copied()
            .filter(|a| {
                !common.iter().any(|b| {
                    a != b
                        && matches!(grammar.get_atom(*b as usize), Some(Atom::Alternative { atoms }) if atoms.contains(&(*a as usize)))
                })
            })
            .collect();
        outer.sort_unstable();
        (outer.len() == 1).then(|| outer[0])
    };
    if edit.start == edit.end_old {
        let prev = spans.iter().find(|x| x.1 == s)?;
        let next = spans.iter().find(|x| x.0 == s)?;
        let atom = outermost(&[prev, next])?;
        return Some(TokenRun {
            atom: atom as usize,
            replaced: Vec::new(),
            boundary: s,
        });
    }
    let inside: Vec<&(u32, u32, Vec<u16>)> =
        spans.iter().filter(|x| x.0 >= s && x.1 <= e).collect();
    let mut cursor = s;
    for x in &inside {
        if x.0 != cursor {
            return None;
        }
        cursor = x.1;
    }
    if inside.is_empty() || cursor != e {
        return None;
    }
    let atom = outermost(&inside)?;
    let replaced: Vec<(u32, u32)> = inside.iter().map(|x| (x.0, x.1)).collect();
    // Each replaced leaf must be THE one leaf at its (shifted) span in
    // the tree: a deletion's shift can land it on an untouched leaf's
    // span, and then the substitution could not tell them apart.
    let mut refs = Vec::new();
    leaves_of(arena, site.item_tree, &mut refs);
    for &(ls, le) in &replaced {
        let at = ((site.start + ls as usize) as i64 + edit.delta).max(0) as u32;
        if refs
            .iter()
            .filter(|&&(o, l)| o == at && l == le - ls)
            .count()
            != 1
        {
            return None;
        }
    }
    Some(TokenRun {
        atom: atom as usize,
        replaced,
        boundary: e,
    })
}

/// A run-width candidate: the matcher, the replaced leaves' relative
/// OLD spans, and the relative boundary later leaves shift from.
struct TokenRun {
    atom: usize,
    replaced: Vec<(u32, u32)>,
    boundary: u32,
}

/// The item's leaf run after a run-width edit: the replaced leaves'
/// records give way to the new leaves' (the matcher, relative spans),
/// and every leaf from the boundary on shifts by delta. None when a
/// record meets the edit without being a replaced leaf (`shifted_frame`).
fn run_frame(
    frame: &[crate::portable::parser::LeafRecordItem],
    atom: u16,
    new_leaves: &[(u32, u32)],
    replaced: &[(u32, u32)],
    boundary: u32,
    delta: i64,
) -> Option<Vec<crate::portable::parser::LeafRecordItem>> {
    let sh = |v: u32| ((v as i64 + delta).max(0)) as u32;
    // The edit's old start: the first replaced span's, the insertion
    // point when nothing was replaced.
    let edit_start = replaced.first().map_or(boundary, |&(s, _)| s);
    let mut out = Vec::with_capacity(frame.len() + new_leaves.len());
    let mut placed = false;
    for &(a, ls, le) in frame {
        let is_replaced = replaced.contains(&(ls, le));
        if !placed && (is_replaced || ls >= boundary) {
            placed = true;
            out.extend(new_leaves.iter().map(|&(ns, ne)| (atom, ns, ne)));
        }
        if is_replaced {
            continue;
        }
        if ls >= boundary {
            out.push((a, sh(ls), sh(le)));
        } else if le <= edit_start {
            out.push((a, ls, le));
        } else {
            return None;
        }
    }
    if !placed {
        out.extend(new_leaves.iter().map(|&(ns, ne)| (atom, ns, ne)));
    }
    Some(out)
}

/// The applied edit's geometry as the plan sees it: the replaced
/// range in OLD coordinates and the length change.
#[derive(Clone, Copy)]
struct EditSpan {
    start: usize,
    end_old: usize,
    delta: i64,
}

/// Where a plan-time lookup reads: one item of one recorded run, with
/// its tree and its start (below the edit, so shift-invariant).
struct LeafSite<'a> {
    run_idx: usize,
    item_idx: usize,
    item_tree: &'a AstNode,
    start: usize,
}

/// The token-width candidate for an edit inside a deep item: the ONE
/// recorded leaf span that straddles the edit (starts before its end,
/// ends after its start, non-zero width), confirmed against the item
/// tree, with the pure byte matcher that produced it. The records carry
/// OLD coordinates relative to the item start (which sits below the
/// edit, so it is shift-invariant); the tree is already shifted above
/// the cutoff, which is why the straddle test reads the records and
/// the tree only confirms. None when the edit sits on a leaf boundary,
/// crosses several leaves, the recording is stale, or the leaf came
/// from a context-dependent atom — every None is the deep probe's
/// domain. A free function: it runs while the parser holds the arena.
fn token_leaf(
    leaf_stash: &[crate::portable::parser::LeafRecord],
    grammar: &Grammar,
    arena: &AstArena,
    site: &LeafSite,
    edit: EditSpan,
) -> Option<TokenLeaf> {
    let LeafSite {
        run_idx,
        item_idx,
        item_tree,
        start: item_start,
    } = *site;
    let EditSpan {
        start: edit_start,
        end_old: edit_end_old,
        delta,
    } = edit;
    let (_, frames) = leaf_stash.get(run_idx)?;
    let leaves = frames.get(item_idx)?;
    let mut spans: Vec<(u32, u32)> = Vec::new();
    for &(_, ls, le) in leaves {
        let (s, e) = (item_start + ls as usize, item_start + le as usize);
        if le > ls && s < edit_end_old && e > edit_start && !spans.contains(&(ls, le)) {
            spans.push((ls, le));
        }
    }
    let [(ls, le)] = spans.as_slice() else {
        return None;
    };
    // One matcher for the span: two distinct ones mean a dead attempt's
    // atom shares the live leaf's span, and the two could diverge on
    // the new input — the probe decides.
    let mut matchers = leaves
        .iter()
        .filter(|&&(_, a, b)| a == *ls && b == *le)
        .filter_map(|&(atom, _, _)| is_pure_matcher(grammar, atom as usize).then_some(atom))
        .collect::<std::collections::BTreeSet<u16>>();
    let atom = matchers.pop_first()? as usize;
    if !matchers.is_empty() {
        return None;
    }
    let (offset, length) = (item_start + *ls as usize, (le - ls) as usize);
    // The leaf's coordinates in the (already shifted) tree: an edit that
    // starts AT the leaf's start puts it at the cutoff, so the shift
    // moved it with everything above.
    let tree_offset = if offset >= edit_start {
        ((offset as i64 + delta).max(0)) as usize
    } else {
        offset
    };
    // Exactly one leaf holds the span: the arena shift can move an
    // above-leaf onto a deleted range's coordinates, and a stale record
    // names a span no leaf holds.
    let mut refs = Vec::new();
    leaves_of(arena, item_tree, &mut refs);
    if refs
        .iter()
        .filter(|&&(o, l)| o as usize == tree_offset && l as usize == length)
        .count()
        != 1
    {
        return None;
    }
    Some(TokenLeaf {
        atom,
        offset,
        tree_offset,
        length,
    })
}

/// Replace the leaf with span (offset, length) by `new_leaf`, rebuilding
/// only the containers on its path — every sibling is re-referenced by
/// handle. None when the leaf is absent or ambiguous; the item's run
/// after the edit shifts by `delta` from the straddling leaf on.
fn substitute_leaves(
    arena: &mut AstArena,
    node: &AstNode,
    old_spans: &[(u32, u32)],
    new_leaves: &[AstNode],
) -> Option<AstNode> {
    match node {
        AstNode::InputRef {
            offset: o,
            length: l,
        } => {
            // One bare leaf for one bare leaf, wherever it sits (inside
            // a capture, a wrapper): the leaf changes hands, the
            // containers stay.
            (old_spans.len() == 1
                && new_leaves.len() == 1
                && matches!(new_leaves[0], AstNode::InputRef { .. })
                && old_spans[0] == (*o, *l))
                .then(|| new_leaves[0].clone())
        }
        AstNode::Array { pool_index, length } => {
            let children = arena.get_array(*pool_index as usize, *length as usize);
            // Wrapper items (the fused scan's per-iteration `:sequence`)
            // are swapped whole; bare leaves change hands in place.
            let wrappers = new_leaves
                .iter()
                .any(|l| !matches!(l, AstNode::InputRef { .. }));
            // The new items' leaf extent in tree coordinates: the run's
            // untouched tail begins where they end (already shifted).
            let mut new_refs = Vec::new();
            for l in new_leaves {
                leaves_of(arena, l, &mut new_refs);
            }
            let new_first = new_refs.first().map(|r| r.0);
            let new_end = new_refs.last().map(|r| r.0 + r.1);
            if old_spans.is_empty() {
                // An insertion between two leaves of one run. Bare-leaf
                // run: both neighbours are direct children — the one
                // ending where the new items start, the one starting
                // where they end.
                if let (Some(first), Some(end)) = (new_first, new_end) {
                    let before = children.iter().any(|c| {
                        matches!(c, AstNode::InputRef { offset: o, length: l } if *o + *l == first)
                    });
                    let after = children
                        .iter()
                        .any(|c| matches!(c, AstNode::InputRef { offset: o, .. } if *o >= end));
                    if before && after {
                        let mut rebuilt: Vec<AstNode> =
                            Vec::with_capacity(children.len() + new_leaves.len());
                        let mut placed = false;
                        for child in &children {
                            let starts_at_or_after =
                                matches!(child, AstNode::InputRef { offset: o, .. } if *o >= end);
                            if starts_at_or_after && !placed {
                                rebuilt.extend(new_leaves.iter().cloned());
                                placed = true;
                            }
                            rebuilt.push(child.clone());
                        }
                        if !placed {
                            rebuilt.extend(new_leaves.iter().cloned());
                        }
                        let (p, l) = arena.store_array(&rebuilt);
                        return Some(AstNode::Array {
                            pool_index: p,
                            length: l,
                        });
                    }
                    // Wrapper-item run (the fused quoted-string scan's
                    // shape): the neighbours are single-leaf items.
                    let pair = wrappers.then(|| {
                        let singles = single_leaf_children(arena, &children);
                        let prev = singles
                            .iter()
                            .find(|(_, (o, l))| o + l == first)
                            .map(|(ci, _)| *ci);
                        let next = singles
                            .iter()
                            .find(|(_, (o, _))| *o == end)
                            .map(|(ci, _)| *ci);
                        (prev, next)
                    });
                    if let Some((Some(pci), Some(nci))) = pair {
                        if nci == pci + 1 {
                            let mut rebuilt: Vec<AstNode> =
                                Vec::with_capacity(children.len() + new_leaves.len());
                            rebuilt.extend(children[..=pci].iter().cloned());
                            rebuilt.extend(new_leaves.iter().cloned());
                            rebuilt.extend(children[nci..].iter().cloned());
                            let (p, l) = arena.store_array(&rebuilt);
                            return Some(AstNode::Array {
                                pool_index: p,
                                length: l,
                            });
                        }
                    }
                }
            } else {
                // Bare-leaf run: the replaced leaves are direct children,
                // the whole run, contiguous and in span order.
                let mut run: Vec<(usize, usize)> = Vec::new();
                for (ci, child) in children.iter().enumerate() {
                    if let AstNode::InputRef {
                        offset: o,
                        length: l,
                    } = child
                    {
                        if let Some(si) = old_spans.iter().position(|sp| sp == &(*o, *l)) {
                            run.push((ci, si));
                        }
                    }
                }
                if !run.is_empty() {
                    let contiguous = run.iter().enumerate().all(|(k, &(ci, si))| {
                        k == 0 || (ci == run[k - 1].0 + 1 && si == run[k - 1].1 + 1)
                    }) && run.len() == old_spans.len();
                    if !contiguous {
                        return None;
                    }
                    let first = run[0].0;
                    let last = run[run.len() - 1].0;
                    let mut rebuilt: Vec<AstNode> =
                        Vec::with_capacity(children.len() - run.len() + new_leaves.len());
                    rebuilt.extend(children[..first].iter().cloned());
                    rebuilt.extend(new_leaves.iter().cloned());
                    rebuilt.extend(children[last + 1..].iter().cloned());
                    let (p, l) = arena.store_array(&rebuilt);
                    return Some(AstNode::Array {
                        pool_index: p,
                        length: l,
                    });
                }
                // Wrapper-item run: the replaced leaves sit one per child.
                let replaced: Vec<usize> = if wrappers {
                    single_leaf_children(arena, &children)
                        .into_iter()
                        .filter(|(_, sp)| old_spans.contains(sp))
                        .map(|(ci, _)| ci)
                        .collect()
                } else {
                    Vec::new()
                };
                if !replaced.is_empty() {
                    let contiguous = replaced.windows(2).all(|w| w[1] == w[0] + 1);
                    // No other child may hold a leaf inside the replaced span.
                    let stragglers = children
                        .iter()
                        .enumerate()
                        .filter(|(ci, c)| {
                            !replaced.contains(ci) && {
                                let mut refs = Vec::new();
                                leaves_of(arena, c, &mut refs);
                                refs.iter().any(|sp| old_spans.contains(sp))
                            }
                        })
                        .count();
                    if contiguous && stragglers == 0 {
                        let first = replaced[0];
                        let last = replaced[replaced.len() - 1];
                        let mut rebuilt: Vec<AstNode> =
                            Vec::with_capacity(children.len() - replaced.len() + new_leaves.len());
                        rebuilt.extend(children[..first].iter().cloned());
                        rebuilt.extend(new_leaves.iter().cloned());
                        rebuilt.extend(children[last + 1..].iter().cloned());
                        let (p, l) = arena.store_array(&rebuilt);
                        return Some(AstNode::Array {
                            pool_index: p,
                            length: l,
                        });
                    }
                    return None;
                }
            }
            let mut rebuilt = Vec::with_capacity(children.len());
            // Exactly one child may change hands.
            let mut places = 0usize;
            for child in &children {
                match substitute_leaves(arena, child, old_spans, new_leaves) {
                    Some(n) => {
                        places += 1;
                        rebuilt.push(n);
                    }
                    None => rebuilt.push(child.clone()),
                }
            }
            (places == 1).then(|| {
                let (p, l) = arena.store_array(&rebuilt);
                AstNode::Array {
                    pool_index: p,
                    length: l,
                }
            })
        }
        AstNode::Hash { pool_index, length } => {
            let items = arena.get_hash_items(*pool_index as usize, *length as usize);
            let mut rebuilt: Vec<(&str, AstNode)> = Vec::with_capacity(items.len());
            let mut places = 0usize;
            for (k, v) in &items {
                match substitute_leaves(arena, v, old_spans, new_leaves) {
                    Some(n) => {
                        places += 1;
                        rebuilt.push((k.as_str(), n));
                    }
                    None => rebuilt.push((k.as_str(), v.clone())),
                }
            }
            (places == 1).then(|| {
                let (p, l) = arena.store_hash(&rebuilt);
                AstNode::Hash {
                    pool_index: p,
                    length: l,
                }
            })
        }
        _ => None,
    }
}

/// The children that wrap exactly one leaf, with that leaf's span.
fn single_leaf_children(arena: &AstArena, children: &[AstNode]) -> Vec<(usize, (u32, u32))> {
    children
        .iter()
        .enumerate()
        .filter_map(|(ci, c)| {
            let mut refs = Vec::new();
            leaves_of(arena, c, &mut refs);
            (refs.len() == 1).then(|| (ci, refs[0]))
        })
        .collect()
}

/// The run table after an edit, in one pass: each item's bounds move by
/// `shift`, and the leaf frame of every item the edit's OLD range
/// `[es, ee)` meets drops — `keep` excepted, the one item the step
/// re-records itself. A frame's spans are relative to its item's start,
/// and an edit inside the item moves them; a stale frame does not only
/// miss, since the arena shift can land another leaf on a stale record's
/// shifted coordinates (#917). Dropped, a frame only refuses: the probe's
/// trace re-records the item it derives. A free function: the splice
/// gate runs it while the step's parser holds the arena.
fn edit_recorded_items(
    runs: &mut [SpineRun],
    leaf_stash: &mut [crate::portable::parser::LeafRecord],
    es: usize,
    ee: usize,
    keep: Option<(usize, usize)>,
    shift: impl Fn(&mut (u32, u32)),
) {
    for (ri, (run, (_, frames))) in runs.iter_mut().zip(leaf_stash.iter_mut()).enumerate() {
        for (ii, (bound, frame)) in run.3.iter_mut().zip(frames.iter_mut()).enumerate() {
            if Some((ri, ii)) != keep && (bound.0 as usize) < ee && (bound.1 as usize) > es {
                *frame = Vec::new();
            }
            shift(bound);
        }
    }
}

/// A persistent output arena past this budget is reset wholesale
/// between retained parses (retention dropped, next parse runs cold)
/// instead of growing without bound across an edit session.
const OUTPUT_ARENA_BUDGET: usize = 64 * 1024 * 1024;

/// The deferred frame registrations a session holds before it registers
/// them on the fast-path step itself (the memo's frame keeps at most 32
/// edits before it re-keys, so a longer log buys nothing).
const DEFERRED_FRAME_EDITS_MAX: usize = 32;

/// Walk the previous tree through `steps`, collecting each container
/// node before descending — the surgery's backward map. Named checks
/// the hash key; Sequence takes slot `index + 1` (tagged arrays);
/// Alternative passes through (nothing to rebuild).
fn walk_containers(
    arena: &AstArena,
    root: &AstNode,
    steps: &[crate::portable::spine::SpineStep],
) -> Option<PathContainers> {
    use crate::portable::spine::SpineStep;
    let mut containers: PathContainers = Vec::new();
    let mut node = root.clone();
    for (si, step) in steps.iter().enumerate() {
        match step {
            SpineStep::Named { name } => {
                if let AstNode::Hash { pool_index, length } = &node {
                    if *length == 0 {
                        return None;
                    }
                    let (key, value) = arena.hash_item(*pool_index as usize, 0);
                    if key != name {
                        return None;
                    }
                    containers.push((si, node.clone()));
                    node = value.clone();
                } else {
                    return None;
                }
            }
            SpineStep::Sequence { index, .. } => {
                if let AstNode::Array { pool_index, length } = &node {
                    if *index + 1 >= *length as usize {
                        return None;
                    }
                    let child = arena.array_item(*pool_index as usize, *index + 1).clone();
                    containers.push((si, node.clone()));
                    node = child;
                } else {
                    return None;
                }
            }
            SpineStep::Alternative { .. } => {}
        }
    }
    Some(containers)
}

/// The unbounded repetition atom per spine body — the id the
/// parser's spine runs are recorded under. Grammars share one rep
/// atom across every nesting of the same list shape.
fn body_reps_of(grammar: &Grammar) -> std::collections::HashMap<usize, usize> {
    let mut map = std::collections::HashMap::new();
    for (i, a) in grammar.atoms.iter().enumerate() {
        if let Atom::Repetition {
            atom,
            min: _,
            max: None,
            tag: crate::portable::grammar::RepetitionTag::Repetition,
        } = a
        {
            map.entry(*atom).or_insert(i);
        }
    }
    map
}

impl<'a> IncrementalParser<'a> {
    /// Create a new incremental parser
    #[inline]
    pub fn new(grammar: &'a Grammar) -> Self {
        let analysis = std::sync::Arc::new(
            crate::portable::parser_analysis::ParserAnalysis::compute(grammar),
        );
        Self::new_with_analysis(grammar, analysis)
    }

    /// The session computes the O(atoms) analysis ONCE and reuses it
    /// for every edit's parser construction (the splice diet).
    pub fn new_with_analysis(
        grammar: &'a Grammar,
        analysis: std::sync::Arc<crate::portable::parser_analysis::ParserAnalysis>,
    ) -> Self {
        let spines = crate::portable::spine::discover_spines(grammar);
        let spine_bodies = spines.iter().map(|s| s.body).collect();
        let spine_first = spines.into_iter().next();
        // State-machine grammars are dynamic for incremental
        // purposes (#644): a cached/spliced derivation must never
        // bypass a state write or read.
        let has_dynamic = grammar
            .atoms
            .iter()
            .any(|a| matches!(a, Atom::Dynamic { .. }) || is_state_atom(a));
        let body_reps = body_reps_of(grammar);
        let cert = std::sync::Arc::new(crate::portable::token_cert::TokenCert::compute(grammar));
        let span_specs = span_specs_of(grammar, &cert);
        Self {
            grammar: std::borrow::Cow::Borrowed(grammar),
            cache: DenseCache::new(4096),
            snapshot_arena: AstArena::new(),
            output_arena: AstArena::new(),
            dirty_tracker: DirtyRegionTracker::new(),
            last_root: None,
            body_chain: Vec::new(),
            spliced_deep: 0,
            spliced_token: 0,
            spliced_run: 0,
            string_shapes: std::sync::Arc::new(std::sync::Mutex::new(
                std::collections::HashMap::new(),
            )),
            deep_levels: 0,
            token_splice: std::env::var("PARG_NO_TOKEN_SPLICE").is_err(),
            lazy_frame: std::env::var("PARG_NO_LAZY_FRAME").is_err(),
            nesting_walk: if std::env::var("PARG_NO_NESTING_WALK").is_ok() {
                1
            } else {
                8
            },
            spine_runs: Vec::new(),
            spine_bodies,
            spine_first,
            has_dynamic,
            deep_paths: std::collections::HashMap::new(),
            body_reps,
            last_spine_trace: Vec::new(),
            spliced_parses: 0,
            prev_input_len: 0,
            pending_shift: None,
            read_marks: None,
            cert,
            span_specs,
            leaf_table: crate::portable::token_leaf::LeafTable::default(),
            leaf_table_exact: false,
            token_fastpath: std::env::var("PARG_NO_TOKEN_FASTPATH").is_err(),
            spliced_fastpath: 0,
            deferred_frame_edits: Vec::new(),
            applied_suffix_floor: usize::MAX,
            path_chain: Vec::new(),
            leaf_stash: Vec::new(),
            last_edit: None,
            analysis,
            pool_live_estimate: 0,
            pool_seeded: false,
            pool_growth_per_edit: 0.0,
            pool_last_len: 0,
            last_compact_cost_ns: 0,
            span_probes: [0; 3],
            container_span_probe: std::env::var("PARG_CONTAINER_SPAN").is_ok(),
        }
    }

    /// Create a new incremental parser owning its grammar (FFI
    /// sessions hold the grammar and the parser together).
    #[inline]
    pub fn owned(grammar: Grammar) -> IncrementalParser<'static> {
        let analysis = std::sync::Arc::new(
            crate::portable::parser_analysis::ParserAnalysis::compute(&grammar),
        );
        Self::owned_with_analysis(grammar, analysis)
    }

    /// The owned variant with the precomputed session analysis.
    #[inline]
    pub fn owned_with_analysis(
        grammar: Grammar,
        analysis: std::sync::Arc<crate::portable::parser_analysis::ParserAnalysis>,
    ) -> IncrementalParser<'static> {
        let spines = crate::portable::spine::discover_spines(&grammar);
        let spine_bodies = spines.iter().map(|s| s.body).collect();
        let spine_first = spines.into_iter().next();
        // State-machine grammars are dynamic for incremental
        // purposes (#644): a cached/spliced derivation must never
        // bypass a state write or read.
        let has_dynamic = grammar
            .atoms
            .iter()
            .any(|a| matches!(a, Atom::Dynamic { .. }) || is_state_atom(a));
        let body_reps = body_reps_of(&grammar);
        let cert = std::sync::Arc::new(crate::portable::token_cert::TokenCert::compute(&grammar));
        let span_specs = span_specs_of(&grammar, &cert);
        IncrementalParser {
            grammar: std::borrow::Cow::Owned(grammar),
            cache: DenseCache::new(4096),
            snapshot_arena: AstArena::new(),
            output_arena: AstArena::new(),
            dirty_tracker: DirtyRegionTracker::new(),
            last_root: None,
            body_chain: Vec::new(),
            spliced_deep: 0,
            spliced_token: 0,
            spliced_run: 0,
            string_shapes: std::sync::Arc::new(std::sync::Mutex::new(
                std::collections::HashMap::new(),
            )),
            deep_levels: 0,
            token_splice: std::env::var("PARG_NO_TOKEN_SPLICE").is_err(),
            lazy_frame: std::env::var("PARG_NO_LAZY_FRAME").is_err(),
            nesting_walk: if std::env::var("PARG_NO_NESTING_WALK").is_ok() {
                1
            } else {
                8
            },
            spine_runs: Vec::new(),
            spine_bodies,
            spine_first,
            has_dynamic,
            deep_paths: std::collections::HashMap::new(),
            body_reps,
            last_spine_trace: Vec::new(),
            spliced_parses: 0,
            prev_input_len: 0,
            pending_shift: None,
            read_marks: None,
            cert,
            span_specs,
            leaf_table: crate::portable::token_leaf::LeafTable::default(),
            leaf_table_exact: false,
            token_fastpath: std::env::var("PARG_NO_TOKEN_FASTPATH").is_err(),
            spliced_fastpath: 0,
            deferred_frame_edits: Vec::new(),
            applied_suffix_floor: usize::MAX,
            path_chain: Vec::new(),
            leaf_stash: Vec::new(),
            last_edit: None,
            analysis,
            pool_live_estimate: 0,
            pool_seeded: false,
            last_compact_cost_ns: 0,
            pool_growth_per_edit: 0.0,
            pool_last_len: 0,
            span_probes: [0; 3],
            container_span_probe: std::env::var("PARG_CONTAINER_SPAN").is_ok(),
        }
    }

    /// Parse input for the first time
    pub fn parse(&mut self, input: &str, arena: &mut AstArena) -> Result<AstNode, ParseError> {
        // Clear previous state. The cache is sized for the document,
        // not the 4 KiB default: retention needs the EARLY memo window
        // to survive the whole parse, and the recycling cache discards
        // whatever exceeds capacity (a 4 KiB window holds only the
        // document's tail, so nothing before an edit would ever be
        // retained).
        self.cache = DenseCache::for_input(input.len(), self.grammar.atom_count());
        self.deferred_frame_edits.clear();
        self.snapshot_arena = AstArena::new();
        self.dirty_tracker.clear();
        self.prev_input_len = 0;
        self.read_marks = Some(crate::portable::read_marks::ReadMarks::new(input.len()));

        // Initial parse, then snapshot the whole successful cache so
        // the first incremental parse starts from valid cross-parse
        // entries.
        let (result, _, _) = self.parse_and_snapshot(input, arena);
        result
    }

    /// The single-edit suffix shift (rs#542): keep entries entirely
    /// ABOVE the edit region, keyed at delta-shifted positions — the
    /// suffix bytes are byte-identical between the old and new inputs,
    /// so a match lying wholly within the suffix is equally valid at
    /// shifted coordinates (tree-sitter's old-tree reuse, in memo-key
    /// space). Since the lazy-span-shift graft (#718) bulk-shifts
    /// every stored InputRef in the output arena, pool-backed
    /// container entries (Array/Hash — position-independent pool
    /// handles; the leaves moved with the shift) shift coherently too:
    /// keeping them keeps the probes ABOVE the edit memo-warm (the
    /// deep derivation probe and the bridge's interior). StringRef
    /// data is a string-pool index — position-independent like the
    /// containers; only InputRef data_a carries an offset and the
    /// re-key below shifts it. Consumes `pending_shift`.
    fn retain_suffix_shift(
        &mut self,
        cutoff: usize,
        root_atom: u16,
        input_len_changed: bool,
        input_len: usize,
        mut sub: Option<&mut FpSub>,
        defer: bool,
    ) {
        let Some((edit_end_old, delta)) = self.pending_shift.take() else {
            return;
        };
        self.applied_suffix_floor = (edit_end_old as i64 + delta).max(0) as usize;
        self.last_edit = Some((cutoff, edit_end_old, delta));
        // The marks splice with the memo keys: the replaced span resets
        // (its bytes are new), the byte-identical suffix shifts.
        let __t = sub.as_ref().map(|_| std::time::Instant::now());
        if let Some(marks) = &mut self.read_marks {
            marks.splice(cutoff, edit_end_old as usize, delta);
        }
        if let (Some(sub), Some(__t)) = (sub.as_deref_mut(), __t) {
            FpSub::add(&mut sub.marks, __t.elapsed());
        }
        if self.lazy_frame {
            // The lazy frame: the table keeps its keys, the edit
            // registers its span and its kills; the eager re-key runs
            // at the frame's budget.
            let edit = FrameEdit {
                cutoff: cutoff as u32,
                end_old: edit_end_old,
                delta,
                input_len,
                input_len_changed,
                kill_to_end: false,
            };
            if defer {
                // The step may take the fast path and parse nothing: the
                // registration waits for the step that does consult the
                // memo. The log stays bounded -- at the frame's own edit
                // budget it is registered here.
                if self.deferred_frame_edits.len() >= DEFERRED_FRAME_EDITS_MAX {
                    self.register_deferred_frame_edits();
                }
                self.deferred_frame_edits.push(edit);
                return;
            }
            let __t = sub.as_ref().map(|_| std::time::Instant::now());
            // An immediate registration must not jump the queue: the
            // fast path's unregistered edits precede it.
            self.register_deferred_frame_edits();
            self.cache.begin_edit(edit, root_atom);
            if let (Some(sub), Some(__t)) = (sub, __t) {
                FpSub::add(&mut sub.begin_edit, __t.elapsed());
            }
            return;
        }
        // One compaction pass (fate + key shift together), one slot
        // rebuild (keys moved), one tail seal. Was three full walks
        // with two slot rebuilds.
        self.cache.shift_and_prune(
            cutoff,
            edit_end_old as usize,
            delta,
            root_atom,
            input_len_changed,
        );
    }

    /// The edits the fast path took, registered with the memo's frame in
    /// the order they happened (a no-op when the log is empty). Called
    /// wherever a step is about to consult the memo — never on the
    /// fast-path step itself, which is the point.
    fn register_deferred_frame_edits(&mut self) {
        if self.deferred_frame_edits.is_empty() {
            return;
        }
        let root_atom = self.grammar.root as u16;
        for edit in self.deferred_frame_edits.drain(..) {
            self.cache.begin_edit(edit, root_atom);
        }
    }

    /// The fast path's share of the memo frame's maintenance, on the
    /// fast-path step itself:
    ///
    /// 1. A sliced frame compaction in progress advances by one bounded
    ///    slice (a quarter of the entries by default, >= 2k; the
    ///    `PARG_FRAME_SLICE_DIV` lever changes the divisor).
    /// 2. When the frame's queued edits (registered + still deferred)
    ///    reach the drain watermark, up to two deferred edits are
    ///    registered into the frame in exact edit order per fast-path
    ///    step, so the frame's budget is reached on a fast-path step and
    ///    never inside the next consulting step's drain. Below the
    ///    watermark the log stays deferred (the fast path's own win).
    /// 3. If the frame is at budget (the last registration filled it),
    ///    its compaction starts and takes the first slice here.
    ///
    /// The deferred log's order is preserved (one front pop per edit);
    /// any step that consults the memo still drains the remainder first
    /// (`register_deferred_frame_edits` -> `begin_edit`, which finishes
    /// an in-progress compaction before the first lookup).
    fn advance_frame_compaction_on_fastpath(&mut self) {
        fn slice_div() -> usize {
            static DIV: std::sync::OnceLock<usize> = std::sync::OnceLock::new();
            *DIV.get_or_init(|| {
                std::env::var("PARG_FRAME_SLICE_DIV")
                    .ok()
                    .and_then(|v| v.parse::<usize>().ok())
                    .filter(|&d| d >= 1)
                    .unwrap_or(4)
            })
        }
        const FRAME_DRAIN_RATE: usize = 2;
        const FRAME_DRAIN_WATERMARK: usize = 24;
        let slice = |n: usize| (n / slice_div()).max(2048);
        self.cache.advance_frame_compaction(slice(self.cache.len()));
        if self.cache.frame_compaction_active() {
            return;
        }
        let queued = self.cache.frame_edits() + self.deferred_frame_edits.len();
        if queued < FRAME_DRAIN_WATERMARK {
            return;
        }
        let root_atom = self.grammar.root as u16;
        let mut moved = 0usize;
        while moved < FRAME_DRAIN_RATE
            && !self.deferred_frame_edits.is_empty()
            && !self.cache.frame_at_budget()
        {
            let edit = self.deferred_frame_edits.remove(0);
            self.cache.begin_edit(edit, root_atom);
            moved += 1;
        }
        if self.cache.frame_at_budget() {
            let slice = (self.cache.len() / slice_div()).max(2048);
            self.cache.advance_frame_compaction(slice);
        }
    }

    /// The no-shift edit's invalidation: every entry ending at or after
    /// the edit dies (the suffix included), the root at 0 too when the
    /// input length changed. On the frame this is a kill without a
    /// coordinate change.
    fn prune_no_shift(
        &mut self,
        cutoff: usize,
        root_atom: u16,
        input_len_changed: bool,
        input_len: usize,
    ) {
        // A no-shift edit can follow fast-path steps whose edits are
        // still unregistered: the kill's frame coordinates are only
        // correct on top of them, in order.
        self.register_deferred_frame_edits();
        if self.lazy_frame {
            self.cache.begin_edit(
                FrameEdit {
                    cutoff: cutoff as u32,
                    end_old: cutoff as u32,
                    delta: 0,
                    input_len,
                    input_len_changed,
                    kill_to_end: true,
                },
                root_atom,
            );
        } else {
            self.cache
                .prune_before(cutoff, root_atom, input_len_changed);
        }
    }

    /// Parse against the retained cache, then convert the entries the
    /// dirty regions did not touch into snapshots. Returns the tree,
    /// the retained count at parse start, and the post-parse entry
    /// count for the efficiency stats.
    fn parse_and_snapshot(
        &mut self,
        input: &str,
        arena: &mut AstArena,
    ) -> (Result<AstNode, ParseError>, usize, usize) {
        let before = self.cache.len();
        let cutoff = earliest_dirty_offset(&self.dirty_tracker);
        let root_atom = self.grammar.root as u16;
        let input_len_changed = self.prev_input_len != input.len();
        self.prev_input_len = input.len();

        // Drop entries the edit invalidated BEFORE parsing: entries at
        // or after the edit offset describe the OLD input (shifted
        // positions), and replaying them mid-parse produces results
        // beyond the new input's end. STRICT inequality: an entry
        // ending exactly at the edit offset depended on the byte at
        // that offset as its match boundary (maximal runs stop there),
        // and the edit can make the run extend differently.
        //
        // The surviving window is position-stable, so it replays
        // correctly.
        if self.pending_shift.is_some() {
            self.retain_suffix_shift(
                cutoff,
                root_atom,
                input_len_changed,
                input.len(),
                None,
                false,
            );
        } else {
            self.applied_suffix_floor = usize::MAX;
            self.last_edit = None;
            self.prune_no_shift(cutoff, root_atom, input_len_changed, input.len());
        }

        let mut parser = super::parser::PortableParser::new_with_cache_snap_and_analysis(
            &self.grammar,
            input,
            arena,
            std::mem::take(&mut self.cache),
            Some(&self.snapshot_arena),
            &self.analysis,
        );
        parser.read_marks = self.read_marks.take();
        // The snapshot tier is a walker entry point with no VM route
        // (#1008): a deep grammar (the 408 KB EXPRESS schema) overflows
        // the caller's default stack — the Ruby main thread's 8 MiB on
        // macOS, a spawned thread's 2 MiB anywhere. Route the derivation
        // through the engine's parser stack worker, as the plain
        // PortableParser entry points do (#905); a grammar with a
        // dynamic callback stays on the caller's stack (host_callback_free
        // is false), which the policy already enforces.
        parser.set_stack_dispatch(StackDispatch::Worker);
        let result = parser.parse();
        self.read_marks = parser.read_marks.take();
        self.cache = parser.into_cache();
        let post_parse = self.cache.len();

        // Budget guard: a snapshot arena past the cap is dropped
        // wholesale; the next parse runs cold instead of growing
        // without bound across edit sessions.
        if self.snapshot_arena.memory_usage() > 32 * 1024 * 1024 {
            self.snapshot_arena = AstArena::new();
            self.cache.drop_snapshots();
        }

        // Retain only arena-free entries (terminal InputRefs, scalars,
        // failures): adopting pool-backed values into a snapshot arena
        // measured SLOWER than the full re-parse it was meant to avoid
        // (a deep copy of the whole tree per parse); terminals are the
        // expensive byte-matching work, and re-walking structure
        // against terminal hits is cheap. The snapshot MARK stays: it
        // exempts retained entries from the generation check.
        // The one old entry the tail retention cannot skip: the
        // root-at-start tree's match boundary is the old input length,
        // which an input-length change invalidates. O(1) removal with
        // immediate hole repair, in both key flavors.
        if input_len_changed {
            self.cache.remove_entry_key(0, root_atom, false);
            self.cache.remove_entry_key(0, root_atom, true);
        }
        self.cache.retain_snapshot_adopt(
            |entry| {
                let entry_end = entry.end_pos as usize;
                let is_root_at_start = entry.pos == 0 && entry.atom_id == root_atom;
                // Failures are never retained: their validity depends
                // on bytes after the failure position, which an edit
                // can change (an unknowable lookahead distance).
                let arena_free_success = entry.success
                    && matches!(
                        entry.to_node(),
                        crate::portable::ast::AstNode::InputRef { .. }
                            | crate::portable::ast::AstNode::Nil
                    );
                arena_free_success && entry_end < cutoff && !(input_len_changed && is_root_at_start)
            },
            // Never reached: survivors are arena-free by the
            // predicate, and only pool-backed values adopt.
            |node| node.clone(),
        );

        // TODO.perf/9 round 2 (rs#464): the slot table stays sized for
        // the session-start input while only a few thousand entries
        // survive retention — the capacity-wide maintenance loops are
        // the late band's remaining floor. Shrink to the survivors
        // (the insert path's load-factor check grows it back naturally
        // if the set recovers).
        self.cache.shrink_to_entries();
        if crate::portable::cache::frame_diag() {
            eprintln!(
                "FRAME snapshot tier: before {before} post {post_parse} kept {} frame {} result_ok {}",
                self.cache.len(),
                self.cache.frame_edits(),
                result.is_ok()
            );
        }

        self.dirty_tracker.clear();

        (result, before, post_parse)
    }

    /// Re-parse after an edit
    pub fn parse_with_edit(
        &mut self,
        input: &str,
        arena: &mut AstArena,
        edit: Edit,
    ) -> Result<IncrementalResult, ParseError> {
        self.dirty_tracker.mark_edit(&edit);
        self.pending_shift = Some((
            edit.offset as u32 + edit.old_length as u32,
            edit.delta() as i64,
        ));
        self.finish_parse(input, arena)
    }

    /// Re-parse after multiple edits
    pub fn parse_with_edits(
        &mut self,
        input: &str,
        arena: &mut AstArena,
        edits: &[Edit],
    ) -> Result<IncrementalResult, ParseError> {
        for edit in edits {
            self.dirty_tracker.mark_edit(edit);
        }
        self.finish_parse(input, arena)
    }

    /// Parse with the current dirty regions, then retain the cache
    /// window that is provably unaffected by them as snapshots.
    ///
    /// Retention rule: an entry survives only when its result ended
    /// at or before the earliest edit offset (its substring is
    /// byte-identical in the new input), and - when the input length
    /// changed - the root entry at position 0 is dropped, because the
    /// root must consume the whole (new) input. Surviving pool-backed
    /// node data is adopted into the snapshot arena; a fresh parse's
    /// arena is a different one, so unadopted pool references would
    /// dangle (the pre-snapshot implementation silently produced
    /// wrong trees across parses).
    fn finish_parse(
        &mut self,
        input: &str,
        arena: &mut AstArena,
    ) -> Result<IncrementalResult, ParseError> {
        let (result, _retained_before, post_parse) = self.parse_and_snapshot(input, arena);
        Ok(IncrementalResult {
            ast: result?,
            reused_cache_entries: self.cache.len(),
            invalidated_cache_entries: post_parse - self.cache.len(),
        })
    }

    // ========================================================================
    // Retained-tree parse family (TODO.perf/9)
    //
    // The `*_retained` parses own their output arena: node data from
    // every retained parse stays valid until the NEXT retained parse
    // or `clear`, so retention keeps FULL container entries (Array /
    // Hash / StringRef) with an identity "adoption" — no cross-arena
    // copy. This removes the adoption-cost ceiling that capped the
    // snapshot tier at terminal entries (TODO.perf/4/8) and persists
    // the previous parse tree alongside the memo window, which the
    // prefix-splice design builds on.
    // ========================================================================

    /// Parse input for the first time into the session-owned arena.
    ///
    /// The returned [`AstNode`] indexes [`Self::retained_arena`] and
    /// remains valid until the next `parse*_retained` call or
    /// [`Self::clear`]. Unlike [`Self::parse`], the tree is NOT
    /// rebuilt into a caller-provided arena — that is what lets the
    /// memo retain whole subtrees across edits.
    pub fn parse_retained(&mut self, input: &str) -> Result<AstNode, ParseError> {
        let (result, _, _) = self.retained_parse(input, false);
        // The splice's in-place patch reads the slot->position leaf map;
        // build it here, outside the per-edit budget. The container
        // records (the repair's O(1) span probes) start with the session.
        self.output_arena.prime_leaf_pos();
        if let Ok(root) = &result {
            self.track_containers(root);
        }
        result
    }

    /// Re-parse after an edit, into the session-owned arena.
    pub fn parse_with_edit_retained(
        &mut self,
        input: &str,
        edit: Edit,
    ) -> Result<IncrementalResult, ParseError> {
        self.dirty_tracker.mark_edit(&edit);
        self.pending_shift = Some((
            edit.offset as u32 + edit.old_length as u32,
            edit.delta() as i64,
        ));
        self.finish_retained(input)
    }

    /// Re-parse after multiple edits, into the session-owned arena.
    pub fn parse_with_edits_retained(
        &mut self,
        input: &str,
        edits: &[Edit],
    ) -> Result<IncrementalResult, ParseError> {
        for edit in edits {
            self.dirty_tracker.mark_edit(edit);
        }
        self.finish_retained(input)
    }

    /// The arena the retained parse family builds into. Nodes from the
    /// most recent `parse*_retained` call index this arena.
    #[inline]
    pub fn retained_arena(&self) -> &AstArena {
        &self.output_arena
    }

    /// The session's failed-attempt read extents (token-width fast
    /// path, stage 3): the contested-leaf query's data (stage 4) and
    /// the stage-3 differential spec's view. None before the first
    /// parse; the marks live on the engine between parses.
    #[allow(dead_code)] // the stage-4 gate reads it; tests do today
    pub(crate) fn read_marks(&self) -> Option<&crate::portable::read_marks::ReadMarks> {
        self.read_marks.as_ref()
    }

    /// The leaf-recording surface's shape (diagnostic): (items with
    /// runs, total leaves, whether every leaf sits inside its item's
    /// relative bounds). The token-width splice's data channel.
    pub fn leaf_run_stats(&self) -> (usize, usize, bool) {
        let mut items = 0;
        let mut leaves = 0;
        let mut contained = true;
        for (run, (_, frames)) in self.spine_runs.iter().zip(self.leaf_stash.iter()) {
            for (&(istart, iend), leaves_in_item) in run.3.iter().zip(frames.iter()) {
                if !leaves_in_item.is_empty() {
                    items += 1;
                }
                leaves += leaves_in_item.len();
                let ilen = iend.saturating_sub(istart);
                for &(_, ls, le) in leaves_in_item {
                    if ls > ilen || le > ilen || le < ls {
                        contained = false;
                    }
                }
            }
        }
        (items, leaves, contained)
    }

    /// The token-width surgery's counter: deep items rebuilt by one
    /// leaf re-lex instead of the member's derivation.
    #[inline]
    pub fn spliced_token(&self) -> usize {
        self.spliced_token
    }

    /// Token-width hits that took the run form (diagnostic).
    #[inline]
    pub fn spliced_run(&self) -> usize {
        self.spliced_run
    }

    /// The nesting levels of the last deep surgery (1 = the first
    /// nested list only; the nesting walk's depth).
    #[inline]
    pub fn deep_levels(&self) -> usize {
        self.deep_levels
    }

    /// Turn the token-width surgery off (the A/B lever; the
    /// `PARG_NO_TOKEN_SPLICE` env sets it at construction).
    #[inline]
    pub fn set_token_splice(&mut self, on: bool) {
        self.token_splice = on;
    }

    /// The token-width fast path's session state maintenance (stage 4;
    /// the step itself lands in stage 4b): on, the leaf table is kept
    /// exact. Off by default until the fast path's budget is proven.
    pub fn set_token_fastpath(&mut self, on: bool) {
        self.token_fastpath = on;
        self.leaf_table_exact = false;
    }

    /// The grammar-wide certificate (stage 1): whether every atom the
    /// fast path could re-lex is rigid and context-free.
    pub fn token_fastpath_ok(&self) -> bool {
        self.cert.fastpath_ok()
    }

    /// The leaf table, exact (stage 2's lookup): re-seeded from the
    /// tree first when a spliced step left it stale.
    #[allow(dead_code)] // the stage-4b step reads it; tests do today
    pub(crate) fn leaf_table(&mut self) -> &crate::portable::token_leaf::LeafTable {
        if !self.leaf_table_exact {
            if let Some(root) = self.last_root.clone() {
                self.reseed_leaf_table(&root);
            }
        }
        &self.leaf_table
    }

    /// Steps the token-width fast path took (the S0 counter).
    pub fn spliced_fastpath(&self) -> usize {
        self.spliced_fastpath
    }

    /// The leaf-table repair's span probes so far: (answered from the
    /// arena's container records, answered by descent, record answers the
    /// descent contradicted under the audit).
    #[inline]
    pub fn span_probe_stats(&self) -> (usize, usize, usize) {
        (
            self.span_probes[0],
            self.span_probes[1],
            self.span_probes[2],
        )
    }

    /// Whether the repair's span probes read the arena's container
    /// records (off by default; `PARG_CONTAINER_SPAN` is the same lever at
    /// construction). The records are kept either way.
    #[inline]
    pub fn container_span_probe(&self) -> bool {
        self.container_span_probe
    }

    /// Choose whether the repair's span probes read the arena's
    /// container records (off by default; `PARG_CONTAINER_SPAN` is the
    /// same lever at construction). The records are kept either way.
    #[inline]
    pub fn set_container_span_probe(&mut self, on: bool) {
        self.container_span_probe = on;
    }

    /// Start the arena's container records for the retained tree. The
    /// tree is the only authority: the memo's retained roots are NOT
    /// walked, because a handle whose range a rollback recycled names a
    /// container the tree no longer holds (measured on the doc3 trace:
    /// the phantom claimed a live slot and its leafless extremes with
    /// it). A container the memo replays later was stored under tracking
    /// and carries its record already.
    fn track_containers(&mut self, root: &AstNode) {
        self.output_arena
            .track_containers(std::slice::from_ref(root));
    }

    /// The token-width fast path's step (stage 4b). The predicate
    /// (S, L, C, U, R) is `token_fastpath::plan` over the exact table
    /// and the marks; N checks the table against the arena before a
    /// byte is written; the patch is the one leaf's length (its start
    /// did not move, so the leaf index stays exact and every container
    /// keeps its handle); the bookkeeping moves the item bounds above
    /// the edit, which a parse would have re-recorded. `None` is a
    /// refusal -- nothing was written -- and the incumbent decides.
    fn try_fastpath(
        &mut self,
        input: &str,
        es: usize,
        ee: usize,
        delta: i64,
        mut sub: Option<&mut FpSub>,
    ) -> Option<AstNode> {
        if !self.cert.fastpath_ok() {
            return None;
        }
        let __lookup_t = sub.as_ref().map(|_| std::time::Instant::now());
        let Some(index) = self.leaf_table.row_index_at(es as u32) else {
            return self.try_fastpath_boundary(input, es, ee, delta);
        };
        // A kernel leaf the stash names by a different decomposition (the
        // trace: content + closing quote from a regular derivation, while
        // the tree holds the scan's one span) has no producer: it pairs
        // here, for this one leaf, with the certified kernel atom whose
        // scan reproduces its exact span -- the re-lex is that same scan
        // (obligation O1 for Span). Lazy, so no step pays for every leaf.
        {
            let row = self.leaf_table.row_at_index(index);
            if row.producer == usize::MAX && !self.span_specs.is_empty() {
                let (ls, le) = (
                    row.offset as usize,
                    row.offset as usize + row.length as usize,
                );
                let bytes = self.output_arena.get_input().as_bytes();
                if ls <= bytes.len() && le <= bytes.len() {
                    if let Some(&(atom, _)) = self
                        .span_specs
                        .iter()
                        .find(|(_, spec)| spec.scan(bytes, ls) == Ok(le))
                    {
                        let cert = self.cert.slot(atom);
                        self.leaf_table.set_producer_at(index, atom, cert);
                    }
                }
            }
        }
        let edit = crate::portable::token_fastpath::FastEdit {
            start: es,
            old_length: ee - es,
            delta,
        };
        if let (Some(sub), Some(__t)) = (sub.as_deref_mut(), __lookup_t) {
            FpSub::add(&mut sub.lookup, __t.elapsed());
        }
        let __pred_t = sub.as_ref().map(|_| std::time::Instant::now());
        let plan_opt = crate::portable::token_fastpath::plan(
            &self.grammar,
            true,
            &self.leaf_table,
            self.read_marks.as_ref(),
            input,
            edit,
            &self.span_specs,
        );
        if let (Some(sub), Some(__t)) = (sub.as_deref_mut(), __pred_t) {
            FpSub::add(&mut sub.pred, __t.elapsed());
        }
        if plan_opt.is_none() {
            if let Some(root) = self.try_fastpath_boundary(input, es, ee, delta) {
                return Some(root);
            }
        }
        if fastpath_diag() {
            if let Some(reason) = crate::portable::token_fastpath::refusal(
                &self.grammar,
                true,
                &self.leaf_table,
                self.read_marks.as_ref(),
                input,
                edit,
                &self.span_specs,
            ) {
                let mut detail = String::new();
                if let Some(row) = self.leaf_table.effective_row_at(es as u32) {
                    let atom = self.grammar.atoms.get(row.producer).map(|a| match a {
                        crate::portable::grammar::Atom::Re { pattern } => format!("Re({pattern})"),
                        crate::portable::grammar::Atom::Str { pattern } => {
                            format!("Str({pattern:?})")
                        }
                        crate::portable::grammar::Atom::Named { name, .. } => {
                            format!("Named({name})")
                        }
                        other => format!("{other:?}").chars().take(40).collect(),
                    });
                    let text: String = input[row.offset as usize
                        ..(row.offset as usize + row.length as usize).min(input.len())]
                        .chars()
                        .map(|c| if c.is_whitespace() { '~' } else { c })
                        .take(16)
                        .collect();
                    if row.producer == usize::MAX {
                        // Which run/item holds the leaf, and what does
                        // that item's frame say?
                        let (ls, le) = (
                            row.offset as usize,
                            row.offset as usize + row.length as usize,
                        );
                        for (ri, (run, (_, frames))) in self
                            .spine_runs
                            .iter()
                            .zip(self.leaf_stash.iter())
                            .enumerate()
                        {
                            for (ii, &(istart, iend)) in run.3.iter().enumerate() {
                                if istart as usize <= ls && le <= iend as usize {
                                    let abs = |f: &Vec<crate::portable::parser::LeafRecordItem>| {
                                        f.iter()
                                            .map(|&(a, s, e)| {
                                                format!(
                                                    "{a}@{},{})",
                                                    istart as usize + s as usize,
                                                    istart as usize + e as usize
                                                )
                                            })
                                            .take(8)
                                            .collect::<Vec<_>>()
                                    };
                                    let frames: Vec<String> =
                                        frames.get(ii).map(abs).unwrap_or_default();
                                    detail.push_str(&format!(" run={ri} item={ii} [{istart},{iend}) n={} frames={frames:?}", frames.get(ii).map(|f| f.len()).unwrap_or(0)));
                                    let hits: Vec<String> = self
                                        .spine_runs
                                        .iter()
                                        .zip(self.leaf_stash.iter())
                                        .flat_map(|(r, (_, fr))| {
                                            r.3.iter().zip(fr.iter()).flat_map(
                                                move |(&(is, _), f)| {
                                                    f.iter().filter_map(move |&(a, s, e)| {
                                                        let (s, e) = (
                                                            is as usize + s as usize,
                                                            is as usize + e as usize,
                                                        );
                                                        ((s < le && e > ls)
                                                            || (e >= ls
                                                                && e - ls < 3
                                                                && ls - e < 3))
                                                            .then(|| format!("{a}@{s},{e}"))
                                                    })
                                                },
                                            )
                                        })
                                        .take(10)
                                        .collect();
                                    detail.push_str(&format!(" hits={hits:?}"));
                                }
                            }
                        }
                    }
                    detail.push_str(&format!(
                        " leaf=[{},{}) len={} text={text:?} producer={} atom={:?} cert={:?}",
                        row.offset,
                        row.offset as usize + row.length as usize,
                        row.length,
                        row.producer,
                        atom,
                        row.cert
                    ));
                    if reason == "U:contested" {
                        if let Some(marks) = self.read_marks.as_ref() {
                            let at = marks
                                .first_mark_inside(
                                    row.offset as usize,
                                    row.offset as usize + row.length as usize,
                                )
                                .map(|at| (at - row.offset as usize).to_string())
                                .unwrap_or_else(|| "?".into());
                            let total = marks
                                .first_mark_inside(0, marks.len())
                                .map(|_| "()")
                                .unwrap_or_default();
                            detail.push_str(&format!(" first_mark_at=+{at}{total}"));
                        }
                    }
                }
                eprintln!("FASTPATH-REFUSE es={es} delta={delta} {reason}{detail}");
            }
        }
        let plan = plan_opt?;
        let __nex_t = sub.as_ref().map(|_| std::time::Instant::now());
        // N: the edited row's slot and the next row's each hold a leaf
        // at the offset the table names (a stale slot after a
        // compaction, or a diverged table, refuses here).
        let row = self.leaf_table.row_at_index(index);
        let next = self.leaf_table.effective_row_after(index);
        let coherent = |row: crate::portable::token_leaf::LeafRow| {
            self.output_arena.leaf_offset(row.slot) == Some(row.offset)
        };
        let coherent_own = coherent(row);
        let coherent_next = next.map(coherent);
        if let (Some(sub), Some(__t)) = (sub.as_deref_mut(), __nex_t) {
            FpSub::add(&mut sub.nex, __t.elapsed());
        }
        if !coherent_own || coherent_next.is_some_and(|ok| !ok) {
            if fastpath_diag() {
                eprintln!(
                    "FASTPATH-REFUSE es={es} delta={delta} N:slot own={coherent_own:?} next={coherent_next:?}"
                );
            }
            return None;
        }
        // The patch.
        let __patch_t = sub.as_ref().map(|_| std::time::Instant::now());
        if !self.output_arena.set_leaf_length(plan.slot, plan.length) {
            return None;
        }
        self.output_arena.set_input(input.to_owned());
        if let (Some(sub), Some(__t)) = (sub.as_deref_mut(), __patch_t) {
            FpSub::add(&mut sub.patch, __t.elapsed());
        }
        let __bounds_t = sub.as_ref().map(|_| std::time::Instant::now());
        // The bookkeeping.
        self.leaf_table.set_length_at(index, plan.length);
        self.shift_item_bounds(es, ee, delta);
        self.spliced_fastpath += 1;
        self.dirty_tracker.clear();
        let root = self.last_root.clone();
        if let (Some(sub), Some(__t)) = (sub, __bounds_t) {
            FpSub::add(&mut sub.bounds, __t.elapsed());
        }
        root
    }

    /// The boundary-edit fast path: a deletion of one whole certified
    /// 1-byte leaf, or an insertion of one certified rigid leaf at a leaf
    /// boundary, inside a `:repetition` array. The tree change is the
    /// item-level splice: the repetition array is rebuilt without/with
    /// the item and the containing array's slot is rewritten in place
    /// (`set_array_slot` keeps every handle above). The leaf table
    /// follows: the deleted row is tombstoned (O(1)); the surviving
    /// items' rows are retargeted to their cloned slots; an inserted
    /// leaf's row is inserted after one materialization. All validation
    /// runs before the first write; `None` is a refusal and the
    /// incumbent decides.
    fn try_fastpath_boundary(
        &mut self,
        input: &str,
        es: usize,
        ee: usize,
        delta: i64,
    ) -> Option<AstNode> {
        if delta == 0 || !self.output_arena.containers_tracked() {
            return None;
        }
        if self.leaf_table.last_pending_shift() != Some((es as u32, delta)) {
            return None;
        }
        if !self.leaf_table.ensure_ordered() {
            return None;
        }
        let ol = ee.checked_sub(es)?;
        if ol > 0 && delta == -(ol as i64) {
            self.try_fastpath_boundary_remove(input, es, ol as u32, delta)
        } else if ol == 0 && delta > 0 {
            self.try_fastpath_boundary_insert(input, es, delta as usize)
        } else {
            None
        }
    }

    /// Boundary deletion: the edit's old span is the whole of one
    /// certified 1-byte leaf at the start of a `:repetition` array item.
    fn try_fastpath_boundary_remove(
        &mut self,
        input: &str,
        es: usize,
        ol: u32,
        delta: i64,
    ) -> Option<AstNode> {
        if ol != 1 {
            return None;
        }
        let (del_loc, del_row) = self
            .leaf_table
            .locate_starting_before_last_shift(es as u32)?;
        if del_row.length != ol {
            return None;
        }
        if del_row.producer == usize::MAX || !del_row.cert.is_rigid() {
            return None;
        }
        if del_row.slot & crate::portable::arena::AstArena::INDEX_HASH != 0 {
            return None;
        }
        let cur = match del_loc {
            crate::portable::token_leaf::RowSlot::Rows(i) => self.leaf_table.row_at_index(i),
            crate::portable::token_leaf::RowSlot::Fresh(fi) => {
                self.leaf_table.fresh_row_current(fi)
            }
        };
        let expect_off = ((es as i64) + delta).max(0) as u32;
        if cur.offset != expect_off {
            return None;
        }
        let (block_start, block_len, block_idx) =
            self.output_arena.array_block_of_leaf(del_row.slot)?;
        if block_idx == 0 || block_len < 2 || del_row.slot != block_start + block_idx {
            return None;
        }
        let old_nodes = self
            .output_arena
            .array_block_nodes(block_start, block_len)?;
        let tag_idx = match &old_nodes[0] {
            AstNode::StringRef { pool_index }
                if self.output_arena.get_string(*pool_index as usize) == ":repetition" =>
            {
                *pool_index
            }
            _ => return None,
        };
        let item_idx = (block_idx - 1) as usize;
        let item_count = old_nodes.len() - 1;
        if item_idx >= item_count {
            return None;
        }
        match &old_nodes[1 + item_idx] {
            AstNode::InputRef { offset, length } if *offset == expect_off && *length == ol => {}
            _ => return None,
        }
        let body = crate::portable::token_fastpath::boundary_removal_ok(
            &self.grammar,
            &self.cert,
            del_row.producer,
            item_count - 1,
        )?;
        if let Some(marks) = self.read_marks.as_ref() {
            if marks.edit_read(es, ol as usize, 0) && !marks.last_splice_explained_by(body) {
                return None;
            }
        }
        let parent_slot = self.output_arena.array_block_parent_slot(block_start)?;
        // Validate the surviving leaf rows and plan their retargets.
        let mut new_items: Vec<AstNode> = Vec::with_capacity(item_count - 1);
        let mut retarget: Vec<(crate::portable::token_leaf::RowSlot, u32, usize)> = Vec::new();
        for (j, node) in old_nodes[1..].iter().enumerate() {
            if j == item_idx {
                continue;
            }
            let new_index = new_items.len();
            if let AstNode::InputRef { offset, length } = node {
                let old_slot = block_start + 1 + j as u32;
                let (loc, row) = self.leaf_table.locate_exact_with_slot(*offset, old_slot)?;
                if row.length != *length {
                    return None;
                }
                retarget.push((loc, old_slot, new_index));
            }
            new_items.push(node.clone());
        }
        // Commit: rebuild the repetition array, retarget the rows, retire
        // the deleted row, rewrite the parent slot.
        let (nstart, nlen) = self
            .output_arena
            .store_tagged_array_indexed(tag_idx, &new_items);
        for (loc, old_slot, new_index) in retarget {
            let new_slot = nstart + 1 + new_index as u32;
            if !self.leaf_table.retarget_slot_loc(loc, old_slot, new_slot) {
                debug_assert!(false, "validated retarget vanished");
                return None;
            }
        }
        match del_loc {
            crate::portable::token_leaf::RowSlot::Rows(i) => self.leaf_table.tombstone_at(i),
            crate::portable::token_leaf::RowSlot::Fresh(fi) => {
                self.leaf_table.tombstone_fresh_at(fi)
            }
        }
        self.output_arena.set_array_slot(
            parent_slot as usize,
            AstNode::Array {
                pool_index: nstart,
                length: nlen,
            },
        );
        self.output_arena.set_input(input.to_owned());
        self.shift_item_bounds(es, es + ol as usize, delta);
        self.spliced_fastpath += 1;
        self.dirty_tracker.clear();
        self.last_root.clone()
    }

    /// Boundary insertion: the inserted bytes re-lex as one certified
    /// rigid leaf immediately before a leaf that starts a `:repetition`
    /// array item.
    fn try_fastpath_boundary_insert(
        &mut self,
        input: &str,
        es: usize,
        ins_len: usize,
    ) -> Option<AstNode> {
        let (_, sib_before) = self
            .leaf_table
            .locate_starting_before_last_shift(es as u32)?;
        if sib_before.length == 0
            || sib_before.producer == usize::MAX
            || !sib_before.cert.is_rigid()
        {
            return None;
        }
        if sib_before.slot & crate::portable::arena::AstArena::INDEX_HASH != 0 {
            return None;
        }
        if (es as i64) + (ins_len as i64) > u32::MAX as i64 {
            return None;
        }
        let expect_off = (es + ins_len) as u32;
        let (_, cur) = self.leaf_table.exact_at_current_any(expect_off)?;
        if cur.slot != sib_before.slot || cur.length != sib_before.length {
            return None;
        }
        let (block_start, block_len, block_idx) =
            self.output_arena.array_block_of_leaf(cur.slot)?;
        if block_idx == 0 || block_len < 2 || cur.slot != block_start + block_idx {
            return None;
        }
        let old_nodes = self
            .output_arena
            .array_block_nodes(block_start, block_len)?;
        let tag_idx = match &old_nodes[0] {
            AstNode::StringRef { pool_index }
                if self.output_arena.get_string(*pool_index as usize) == ":repetition" =>
            {
                *pool_index
            }
            _ => return None,
        };
        let item_idx = (block_idx - 1) as usize;
        let item_count = old_nodes.len() - 1;
        if item_idx >= item_count {
            return None;
        }
        match &old_nodes[1 + item_idx] {
            AstNode::InputRef { offset, length }
                if *offset == expect_off && *length == cur.length => {}
            _ => return None,
        }
        let (producer, body) = crate::portable::token_fastpath::boundary_insert_producer(
            &self.grammar,
            &self.cert,
            input,
            es,
            ins_len,
            item_count + 1,
            sib_before.producer,
            &self.span_specs,
        )?;
        let cert = self.cert.slot(producer);
        if !cert.is_rigid() {
            return None;
        }
        if let Some(marks) = self.read_marks.as_ref() {
            if marks.edit_read(es, 0, ins_len) && !marks.byte_explained_by(es + ins_len, body) {
                return None;
            }
        }
        if self.leaf_table.has_live_row_at_current(es as u32) {
            return None;
        }
        let parent_slot = self.output_arena.array_block_parent_slot(block_start)?;
        let mut new_items: Vec<AstNode> = Vec::with_capacity(item_count + 1);
        let mut retarget: Vec<(crate::portable::token_leaf::RowSlot, u32, usize)> = Vec::new();
        let mut new_leaf_index = None;
        for (j, node) in old_nodes[1..].iter().enumerate() {
            if j == item_idx {
                new_items.push(AstNode::InputRef {
                    offset: es as u32,
                    length: ins_len as u32,
                });
                new_leaf_index = Some(new_items.len() - 1);
            }
            let new_index = new_items.len();
            if let AstNode::InputRef { offset, length } = node {
                let old_slot = block_start + 1 + j as u32;
                let (loc, row) = self.leaf_table.locate_exact_with_slot(*offset, old_slot)?;
                if row.length != *length {
                    return None;
                }
                retarget.push((loc, old_slot, new_index));
            }
            new_items.push(node.clone());
        }
        let new_leaf_index = new_leaf_index?;
        let (nstart, nlen) = self
            .output_arena
            .store_tagged_array_indexed(tag_idx, &new_items);
        for (loc, old_slot, new_index) in retarget {
            let new_slot = nstart + 1 + new_index as u32;
            if !self.leaf_table.retarget_slot_loc(loc, old_slot, new_slot) {
                debug_assert!(false, "validated retarget vanished");
                return None;
            }
        }
        let new_slot = nstart + 1 + new_leaf_index as u32;
        self.leaf_table
            .push_fresh_row(crate::portable::token_leaf::LeafRow {
                offset: es as u32,
                length: ins_len as u32,
                slot: new_slot,
                cert,
                producer,
                run: None,
            });
        self.output_arena.set_array_slot(
            parent_slot as usize,
            AstNode::Array {
                pool_index: nstart,
                length: nlen,
            },
        );
        self.output_arena.set_input(input.to_owned());
        self.shift_item_bounds(es, es, ins_len as i64);
        self.spliced_fastpath += 1;
        self.dirty_tracker.clear();
        self.last_root.clone()
    }

    /// The fast path's bookkeeping: the items' bounds at or above an
    /// edit's old end move by its delta (no parse ran, nothing is
    /// re-recorded). An item containing the edit keeps its start and
    /// grows; items below stay.
    fn shift_item_bounds(&mut self, es: usize, ee: usize, delta: i64) {
        let shifted = |value: u32| ((value as i64) + delta).max(0) as u32;
        edit_recorded_items(
            &mut self.spine_runs,
            &mut self.leaf_stash,
            es,
            ee,
            None,
            |bound| {
                if bound.0 as usize >= ee {
                    bound.0 = shifted(bound.0);
                }
                if bound.1 as usize >= ee {
                    bound.1 = shifted(bound.1);
                }
            },
        );
        for pair in self.path_chain.iter_mut().chain(self.body_chain.iter_mut()) {
            if pair.0 as usize >= ee {
                pair.0 = shifted(pair.0);
            }
            if pair.1 as usize >= ee {
                pair.1 = shifted(pair.1);
            }
        }
    }

    /// Seed the leaf table from the tree's live leaves paired with the
    /// session's leaf records by exact span (the innermost certified
    /// record is the producer; a leaf without one is `Unsafe`).
    fn reseed_leaf_table(&mut self, root: &AstNode) {
        let __t = std::time::Instant::now();
        let mut leaves: Vec<(u32, u32, u32)> = Vec::new();
        leaf_slots_of(&self.output_arena, root, &mut leaves);
        let records = self.seed_records();
        let __t1 = std::time::Instant::now();
        let n_leaves = leaves.len();
        let n_records = records.len();
        let cert = self.cert.clone();
        self.leaf_table =
            crate::portable::token_leaf::LeafTable::seed(leaves, &records, |atom| cert.slot(atom));
        self.leaf_table_exact = true;
        if fastpath_diag() {
            eprintln!(
                "RESEED walk+records={}us seed={}us leaves={} records={}",
                __t1.duration_since(__t).as_micros(),
                __t1.elapsed().as_micros(),
                n_leaves,
                n_records
            );
        }
    }

    /// Every record of the session's runs, absolute input coordinates
    /// (the item-relative frames restored by their item's start), in
    /// run order.
    fn seed_records(&self) -> Vec<(usize, u32, u32)> {
        let mut records: Vec<(usize, u32, u32)> = Vec::new();
        for (run, (_, frames)) in self.spine_runs.iter().zip(self.leaf_stash.iter()) {
            for (&(istart, _), items) in run.3.iter().zip(frames.iter()) {
                for &(atom, ls, le) in items.iter() {
                    records.push((atom as usize, istart + ls, istart + le));
                }
            }
        }
        records
    }

    /// The item-scoped table maintenance: the regions this splice
    /// re-derived (the bridge item, the fresh sibling tails) drop
    /// their old rows and re-pair from the step's fresh records;
    /// memo-hit subtrees inside those regions are restored by slot;
    /// everything outside the regions keeps its row. False = refused
    /// (an anomaly in the walk or the diag cross-check): the caller
    /// re-seeds the whole tree, which is always exact.
    fn repair_leaf_table_region(&mut self, r: &SpliceRepair) -> bool {
        // Phase 1: the fresh leaves define the drop spans — one span
        // per leaf (its own span, +1 past the end so a leaf that
        // merged, split or shrank against the boundary loses its old
        // row too). No region-span drops: a rebuilt container's copied
        // members sit far from the edit and must not enlarge it.
        let mut probe_fresh: Vec<(u32, u32, u32)> = Vec::new();
        let mut scratch: Vec<(u32, u32, u32)> = Vec::new();
        let mut probes = SpanProbes {
            enabled: self.container_span_probe,
            audit: cfg!(debug_assertions) || fastpath_diag(),
            timed: fastpath_diag(),
            ..SpanProbes::default()
        };
        let __p1_t = fastpath_diag().then(std::time::Instant::now);
        for node in &r.nodes {
            region_walk(
                &mut self.output_arena,
                node,
                r.pool_before,
                None,
                &mut probe_fresh,
                &mut scratch,
                &mut probes,
            );
        }
        let __p1_us = __p1_t.map(|t| t.elapsed().as_micros()).unwrap_or(0);
        let p1_census = (probes.calls, probes.iters);
        if probe_fresh.is_empty() {
            // Nothing re-derived any leaf: the table stands.
            self.leaf_table_exact = true;
            return true;
        }
        probe_fresh.sort_unstable_by_key(|&(_, o, _)| o);
        let drops: Vec<(u32, u32)> = probe_fresh
            .iter()
            .map(|&(_, o, l)| (o, o + l + 1))
            .collect();
        // Phase 2: the fresh leaves and the restores under the known
        // drops (a memo-hit subtree intersecting a drop span is
        // enumerated here and restored by slot below).
        let __walks_t = fastpath_diag().then(std::time::Instant::now);
        let mut fresh: Vec<(u32, u32, u32)> = Vec::new();
        let mut restore: Vec<(u32, u32, u32)> = Vec::new();
        for node in &r.nodes {
            region_walk(
                &mut self.output_arena,
                node,
                r.pool_before,
                Some(&drops),
                &mut fresh,
                &mut restore,
                &mut probes,
            );
        }
        let __p2_us = __walks_t.map(|t| t.elapsed().as_micros()).unwrap_or(0);
        self.span_probes[0] += probes.records;
        self.span_probes[1] += probes.descents;
        self.span_probes[2] += probes.mismatches;
        // The roots overlap (the deepest member hangs inside the
        // rebuilt wrappers): the same leaf enumerates twice, and a
        // twice-restored slot would find its row already consumed.
        fresh.sort_unstable_by_key(|&(slot, _, _)| slot);
        fresh.dedup_by_key(|&mut (slot, _, _)| slot);
        restore.sort_unstable_by_key(|&(slot, _, _)| slot);
        restore.dedup_by_key(|&mut (slot, _, _)| slot);
        let __sort_us = __walks_t.map(|t| t.elapsed().as_micros()).unwrap_or(0) - __p2_us;
        let __table_t = fastpath_diag().then(std::time::Instant::now);
        let dropped = self.leaf_table.rows_in_spans(&drops);
        let __read_us = __table_t.map(|t| t.elapsed().as_micros()).unwrap_or(0);
        let fresh_n = fresh.len();
        let restore_n = restore.len();
        // The first rigid record per span, in recording order (the
        // seed's pairing rule, indexed once instead of scanned per
        // fresh leaf).
        let mut record_of_span: std::collections::HashMap<(u32, u32), usize> =
            std::collections::HashMap::with_capacity(r.records.len());
        for &(atom, ls, le) in &r.records {
            if self.cert.slot(atom).is_rigid() {
                record_of_span.entry((ls, le)).or_insert(atom);
            }
        }
        let mut by_slot: std::collections::HashMap<u32, crate::portable::token_leaf::LeafRow> =
            dropped.iter().map(|row| (row.slot, *row)).collect();
        let mut adds: Vec<crate::portable::token_leaf::LeafRow> =
            Vec::with_capacity(fresh.len() + restore.len());
        for (slot, offset, length) in restore {
            match by_slot.remove(&slot) {
                Some(row) if row.offset == offset && row.length == length => adds.push(row),
                other => {
                    if fastpath_diag() {
                        eprintln!(
                            "FP-RESTORE-MISS slot={slot} offset={offset} length={length} dropped-row={:?}",
                            other.map(|row| (row.offset, row.length))
                        );
                    }
                    return false;
                }
            }
        }
        for (slot, offset, length) in fresh {
            let producer = record_of_span.get(&(offset, offset + length)).copied();
            adds.push(crate::portable::token_leaf::LeafRow {
                offset,
                length,
                slot,
                cert: producer
                    .map(|a| self.cert.slot(a))
                    .unwrap_or(crate::portable::token_cert::SlotCert::Unsafe),
                producer: producer.unwrap_or(usize::MAX),
                run: None,
            });
        }
        self.leaf_table.replace_spans(&drops, adds);
        self.leaf_table_exact = true;
        if fastpath_diag() {
            eprintln!(
                "FP-REPAIR-TIME walks {}us drops+pair+insert {}us records={} descents={} mismatches={} probes={}us",
                __walks_t
                    .zip(__table_t)
                    .map(|(a, b)| b.duration_since(a).as_micros())
                    .unwrap_or(0),
                __table_t.map(|t| t.elapsed().as_micros()).unwrap_or(0),
                probes.records,
                probes.descents,
                probes.mismatches,
                probes.ns / 1000,
            );
            let p2_census = (probes.calls - p1_census.0, probes.iters - p1_census.1);
            let roots: Vec<String> = r
                .nodes
                .iter()
                .map(|node| {
                    let mut n = 0usize;
                    count_leaves(&self.output_arena, node, &mut n);
                    format!(
                        "{}/{}/{}",
                        node_kind(&self.output_arena, node),
                        if fresh_rooted(node, r.pool_before) {
                            "fresh"
                        } else {
                            "old"
                        },
                        n
                    )
                })
                .collect();
            eprintln!(
                "FP-WALK p1={__p1_us}us p2={__p2_us}us sorts={__sort_us}us table_read={__read_us}us | walk p1 containers={} children={} p2 containers={} children={} | roots={} drops={}",
                p1_census.0,
                p1_census.1,
                p2_census.0,
                p2_census.1,
                roots.join(" ; "),
                drops.len()
            );
        }
        if fastpath_diag() {
            // The cross-check: a full re-seed into a shadow table must
            // agree with the repaired table on every row (slot, span,
            // producer). Any disagreement refuses the repair.
            let mut leaves: Vec<(u32, u32, u32)> = Vec::new();
            if let Some(root) = self.last_root.as_ref() {
                leaf_slots_of(&self.output_arena, root, &mut leaves);
            }
            let cert = self.cert.clone();
            let shadow = crate::portable::token_leaf::LeafTable::seed(
                leaves,
                &self.seed_records(),
                |atom| cert.slot(atom),
            );
            let repaired = self.leaf_table.effective_rows();
            let seeded = shadow.effective_rows();
            let (mut i, mut j) = (0usize, 0usize);
            let (mut extra, mut missing, mut stale, mut drift) = (0usize, 0usize, 0usize, 0usize);
            while i < repaired.len() && j < seeded.len() {
                match repaired[i].offset.cmp(&seeded[j].offset) {
                    std::cmp::Ordering::Less => {
                        extra += 1;
                        if extra <= 4 {
                            eprintln!(
                                "  FP-REPAIR-EXTRA {:?}",
                                (repaired[i].offset, repaired[i].length, repaired[i].slot)
                            );
                        }
                        i += 1;
                    }
                    std::cmp::Ordering::Greater => {
                        missing += 1;
                        if missing <= 4 {
                            eprintln!(
                                "  FP-REPAIR-MISSING {:?}",
                                (
                                    seeded[j].offset,
                                    seeded[j].length,
                                    seeded[j].slot,
                                    seeded[j].producer
                                )
                            );
                        }
                        j += 1;
                    }
                    std::cmp::Ordering::Equal => {
                        if repaired[i].slot != seeded[j].slot
                            || repaired[i].length != seeded[j].length
                        {
                            stale += 1;
                            if stale <= 2 {
                                if let Some(root) = self.last_root.as_ref() {
                                    let chain = Self::leaf_chain(
                                        &self.output_arena,
                                        root,
                                        repaired[i].offset,
                                        r.pool_before,
                                    );
                                    eprintln!(
                                        "  FP-REPAIR-STALE at {} repaired {:?} seeded {:?} chain {:?}",
                                        repaired[i].offset,
                                        (repaired[i].slot, repaired[i].length),
                                        (seeded[j].slot, seeded[j].length),
                                        chain
                                    );
                                }
                            }
                        } else if repaired[i].producer != seeded[j].producer {
                            // Benign: the consult lazily upgrades an
                            // Unsafe row with the certified kernel's
                            // producer; the seed never does.
                            drift += 1;
                        }
                        i += 1;
                        j += 1;
                    }
                }
            }
            extra += repaired.len() - i;
            missing += seeded.len() - j;
            let ok = extra == 0 && missing == 0 && stale == 0;
            eprintln!(
                "FP-REPAIR drops={} dropped={} fresh={} restore={} extra={extra} missing={missing} stale={stale} drift={drift} {}",
                drops.len(),
                dropped.len(),
                fresh_n,
                restore_n,
                if ok { "ok" } else { "REFUSE" }
            );
            if !ok {
                return false;
            }
        }
        true
    }

    /// Diagnostics: the container chain from `root` down to the leaf
    /// holding `offset`, as (kind, pool index, fresh-at-watermark).
    fn leaf_chain(
        arena: &AstArena,
        root: &AstNode,
        offset: u32,
        wm: (usize, usize),
    ) -> Vec<(char, usize, bool)> {
        fn descend(
            arena: &AstArena,
            node: &AstNode,
            offset: u32,
            wm: (usize, usize),
            out: &mut Vec<(char, usize, bool)>,
        ) -> bool {
            match node {
                AstNode::InputRef { offset: o, length } => *o <= offset && offset < *o + *length,
                AstNode::Array { pool_index, length } => {
                    let fresh = (*pool_index as usize) >= wm.0;
                    out.push(('A', *pool_index as usize, fresh));
                    for child in arena.array_iter(*pool_index as usize, *length as usize) {
                        if descend(arena, child, offset, wm, out) {
                            return true;
                        }
                    }
                    out.pop();
                    false
                }
                AstNode::Hash { pool_index, length } => {
                    let fresh = (*pool_index as usize) >= wm.1;
                    out.push(('H', *pool_index as usize, fresh));
                    for child in arena.hash_values(*pool_index as usize, *length as usize) {
                        if descend(arena, child, offset, wm, out) {
                            return true;
                        }
                    }
                    out.pop();
                    false
                }
                _ => false,
            }
        }
        let mut out = Vec::new();
        descend(arena, root, offset, wm, &mut out);
        out
    }

    /// (entries, max_entries, recycles-so-far) of the session's memo.
    /// The initial retained parse must run without a recycle (it
    /// sizes the cache for the input); recycles during it mean the
    /// session's window lost whole document prefixes before the
    /// first edit.
    #[inline]
    pub fn retained_cache_stats(&self) -> (usize, usize, u64) {
        self.cache.memo_stats()
    }

    /// The shared engine of the retained family: cold-start reset when
    /// `fresh`, otherwise parse against the retained cache window.
    fn retained_parse(
        &mut self,
        input: &str,
        fresh: bool,
    ) -> (Result<AstNode, ParseError>, usize, usize) {
        // A session with no retained state is a first parse regardless
        // of the caller's flag (parse_retained, or a first edit parse
        // on a virgin session): it must size its cache for the input
        // (the fresh branch's for_input). Running it on the
        // constructor's default window (4096 slots / 3072 max entries)
        // made a fresh parse of a 13 KB document (~7.7k memo inserts)
        // recycle-oldest repeatedly at the cap, keeping only the
        // newest ~2.9k entries: the session started its life holding
        // just the document TAIL, every later edit's splice probe
        // re-derived its item cold (~490 misses per probe), and doc0's
        // incremental p50 carried the cost.
        let fresh = fresh || (self.cache.is_empty() && self.prev_input_len == 0);
        let mut __guard_us: u128 = 0;
        let mut __cutoff_us: u128 = 0;
        let mut __prune_us: u128 = 0;
        let mut __compact_us: u128 = 0;
        let mut __frame_compact_us: u128 = 0;
        let __inv_t0 = std::time::Instant::now();
        // Budget guard first: a persistent output arena past the cap
        // is reset wholesale (retention with it) instead of growing
        // without bound across an edit session. Resetting BEFORE the
        // parse keeps the about-to-be-built tree valid.
        if self.output_arena.memory_usage() > OUTPUT_ARENA_BUDGET {
            self.output_arena = AstArena::new();
            // Pool-backed entries reference the reset arena and dangle;
            // arena-free entries (terminals, failures) do not — keep
            // them, or long sessions go cold every parse past the cap
            // (the doc3 trace: 200 retained parses × 152 KB blew the
            // budget, cleared the window, reused 0 forever).
            self.cache
                .retain(|entry| matches!(entry.node_tag, NodeTag::Nil | NodeTag::InputRef));
            // Stale tree nodes reference the reset arena — the splice
            // must not graft from them.
            self.last_root = None;
            self.body_chain.clear();
            self.pool_seeded = false;
            self.pool_live_estimate = 0;
        }

        __guard_us = __inv_t0.elapsed().as_micros();
        let __p0 = std::time::Instant::now();
        // The fast path's sub-phase timers (`PARG_FASTPATH_DIAG=2`).
        let mut fp_sub = fastpath_sub().then(FpSub::default);
        let before = self.cache.len();
        let __cutoff_t = fp_sub.as_ref().map(|_| std::time::Instant::now());
        let cutoff = if fresh {
            // First (or cold) parse: no edit invalidated anything. A
            // fresh document history resets the read marks with it.
            self.cache = DenseCache::for_input(input.len(), self.grammar.atom_count());
            // The cache the deferred registrations were for is gone with
            // its frame: the new history starts clean.
            self.deferred_frame_edits.clear();
            self.dirty_tracker.clear();
            self.prev_input_len = 0;
            self.read_marks = Some(crate::portable::read_marks::ReadMarks::new(input.len()));
            usize::MAX
        } else {
            earliest_dirty_offset(&self.dirty_tracker)
        };
        if let (Some(sub), Some(__t)) = (fp_sub.as_mut(), __cutoff_t) {
            FpSub::add(&mut sub.cutoff, __t.elapsed());
        }
        let root_atom = self.grammar.root as u16;
        let old_len = self.prev_input_len;
        let input_len_changed = self.prev_input_len != input.len();
        self.prev_input_len = input.len();

        // Same pre-parse invalidation as the snapshot tier.
        let __prune_t = std::time::Instant::now();
        if fresh {
            // Nothing to invalidate: seal the parse tail only.
            self.cache.seal_retained();
        } else if self.pending_shift.is_some() {
            self.retain_suffix_shift(
                cutoff,
                root_atom,
                input_len_changed,
                input.len(),
                fp_sub.as_mut(),
                true,
            );
        } else {
            self.applied_suffix_floor = usize::MAX;
            self.last_edit = None;
            self.prune_no_shift(cutoff, root_atom, input_len_changed, input.len());
        }
        if phases_level() == 2 && !fresh {
            static STEP: std::sync::atomic::AtomicUsize = std::sync::atomic::AtomicUsize::new(0);
            let step = STEP.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
            if step < 3 {
                self.cache.dump_histogram();
                eprintln!(
                    "POST-SHIFT cutoff {cutoff} edit {:?} floor {} len {}",
                    self.last_edit,
                    self.applied_suffix_floor,
                    self.cache.len()
                );
            }
        }

        __prune_us = __prune_t.elapsed().as_micros();
        let __compact_ns = self.cache.take_last_frame_compact_ns();
        if __compact_ns > 0 {
            __frame_compact_us += __compact_ns as u128 / 1000;
        }
        let __compact_t = std::time::Instant::now();
        // Pool reclamation (the lazy-span-shift's bounded follow-up):
        // the splice stores fresh nodes per edit and nothing else
        // frees the superseded ones — the dead entries make the span
        // shift (and every later pool pass) walk session-accumulated
        // garbage. Runs BEFORE the span shift so the shift pass walks
        // the compacted pool. Roots: the retained cache entries' trees
        // + the previous parse tree (the splice's graft source); both
        // are rewritten to the new layout.
        //
        // The trigger is the analytic break-even (measured, not
        // assumed): the shift is bandwidth-bound at ~0.8 ns per pool
        // entry per edit, the compaction pays its walk once, and the
        // pool grows r entries per edit — the dead budget that
        // minimizes the per-edit total s*(live + D/2) + C*r/D is
        // D* = sqrt(2*C*r/s), with C the measured cost of the last
        // fire and r the pool's measured growth. Before the first fire
        // the count rule seeds it (dead >= live). The old rule floored
        // the budget at 4x live and so, in release, only ever fired at
        // its 16x backstop: on doc0 the pool grew 8.4k -> 30k over the
        // 200-step trace with no fire, and the shift paid for all of it
        // (9 -> 35 us per edit).
        // The table's exactness at the step's start: compaction marks it
        // stale (slots remapped) and only a full re-seed recovers that;
        // the item-scoped repair is allowed only when the table was
        // exact on entry.
        let table_exact_at_start = self.leaf_table_exact;
        {
            let (pa, ph) = self.output_arena.pool_lens();
            if !self.pool_seeded {
                if pa + ph > 0 {
                    self.pool_seeded = true;
                    self.pool_live_estimate = pa + ph;
                }
            } else if !fresh && pa + ph > 2 * self.pool_live_estimate {
                let dead = (pa + ph - self.pool_live_estimate) as u64;
                // The shift pays ~0.8 ns per pool entry per edit; the
                // compaction pays its walk once. The dead budget D that
                // minimizes s*(live + D/2) + C*r/D per edit is
                // D* = sqrt(2*C*r/s): C the last compaction's measured
                // cost, r the pool's growth per edit. Until C is known
                // the count rule seeds it: dead >= live.
                // Clamped to live: a slow build (debug measures the copy
                // 10-30x) would otherwise inflate D* past any bound, and
                // the 16x count backstop keeps the pool deterministic in
                // ANY build mode whatever the budget says.
                let budget = if self.last_compact_cost_ns > 0 && self.pool_growth_per_edit > 0.0 {
                    ((2.0 * self.last_compact_cost_ns as f64 * self.pool_growth_per_edit / 0.8)
                        .sqrt() as u64)
                        .min(self.pool_live_estimate as u64)
                } else {
                    self.pool_live_estimate as u64
                };
                if dead >= budget || pa + ph > 16 * self.pool_live_estimate {
                    // The arena compaction reads and remaps the memo's
                    // entries: a sliced frame compaction must not be
                    // half-written here.
                    self.cache.finish_frame_compaction();
                    let mut roots = self.cache.live_container_roots();
                    let have_root = self.last_root.is_some();
                    if have_root {
                        roots.push(self.last_root.clone().expect("root"));
                    }
                    let __t = std::time::Instant::now();
                    let compacted = self.output_arena.compact(&mut roots);
                    self.last_compact_cost_ns = __t.elapsed().as_nanos() as u64;
                    if let Some(remap) = compacted {
                        if have_root {
                            self.last_root = roots.pop();
                        }
                        // Every slot moved: the leaf table re-seeds from
                        // the tree before it is consulted again.
                        self.leaf_table_exact = false;
                        self.cache.remap_live_entries(&remap);
                        let (na, nh) = self.output_arena.pool_lens();
                        self.pool_live_estimate = na + nh;
                        self.pool_last_len = na + nh;
                        if splice_diag() {
                            let roots_n = roots.len() + usize::from(have_root);
                            eprintln!(
                                "COMPACT before=({pa}+{ph}) after=({na}+{nh}) roots={roots_n} cost={}ns",
                                self.last_compact_cost_ns
                            );
                        }
                    }
                }
            }
        }

        __compact_us = __compact_t.elapsed().as_micros();
        // The graft diet (rs#528): shift the arena's stored spans
        // IN PLACE before the plan/parse — then the splice re-references
        // the suffix items' handles instead of deep-restoring every
        // node (the leaves are inline values in flat pools; the pass
        // is sequential). Only a single-region edit has one delta;
        // multi-region edits keep the deep per-tree shift in the
        // graft (sound fallback).
        let single_region = self.dirty_tracker.regions().len() == 1;
        let mut __shift_us = 0u128;
        if single_region && !fresh {
            let delta = input.len() as i64 - old_len as i64;
            if delta != 0 {
                let __t = std::time::Instant::now();
                self.output_arena.shift_input_refs(cutoff as u32, delta);
                if let (Some(sub), Some(__a)) = (fp_sub.as_mut(), Some(__t)) {
                    FpSub::add(&mut sub.ashift, __a.elapsed());
                }
                let __t2 = fp_sub.as_ref().map(|_| std::time::Instant::now());
                if self.token_fastpath && self.leaf_table_exact {
                    self.leaf_table.shift(cutoff as u32, delta);
                }
                if let (Some(sub), Some(__b)) = (fp_sub.as_mut(), __t2) {
                    FpSub::add(&mut sub.tshift, __b.elapsed());
                }
                __shift_us = __t.elapsed().as_micros();
                if phases_level() == 3 {
                    let (pa, ph) = self.output_arena.pool_lens();
                    eprintln!(
                        "SHIFT {__shift_us}us pool_a {pa} pool_h {ph} live_est {} compact_cost {}",
                        self.pool_live_estimate, self.last_compact_cost_ns
                    );
                }
            }
        }
        // The token-width fast path (stage 4b): a single edit strictly
        // inside one certified leaf is ONE pool write. Everything the
        // step needs is already done -- the budget guard, the memo's
        // edit registration, the marks splice, the arena's span shift
        // -- and everything the incumbent builds next is skipped. A
        // refusal (or a stale table) falls through to the incumbent.
        if self.token_fastpath
            && fastpath_diag()
            && !(single_region && !fresh && self.leaf_table_exact && self.last_edit.is_some())
        {
            eprintln!(
                "FASTPATH-SKIP single_region={single_region} fresh={fresh} exact={} last_edit={}",
                self.leaf_table_exact,
                self.last_edit.is_some()
            );
        }
        if self.token_fastpath && single_region && !fresh && self.leaf_table_exact {
            if let Some((es, ee, delta)) = self.last_edit {
                let __t = std::time::Instant::now();
                if let Some(root) =
                    self.try_fastpath(input, es, ee as usize, delta, fp_sub.as_mut())
                {
                    if fastpath_diag() {
                        eprintln!(
                            "FASTPATH-STEP total={}us guard={}us compact={}us invalidate={}us try={}us shift={}us es={es} delta={delta}",
                            __inv_t0.elapsed().as_micros(),
                            __guard_us,
                            __compact_us,
                            __p0.elapsed().as_micros(),
                            __t.elapsed().as_micros(),
                            __shift_us
                        );
                    }
                    if let Some(sub) = fp_sub.as_ref() {
                        eprintln!(
                            "FASTPATH-SUB cutoff={} marks={} begin_edit={} | ashift={} tshift={} | lookup={} pred={} nex={} patch={} bounds={} | es={es} delta={delta}",
                            sub.cutoff,
                            sub.marks,
                            sub.begin_edit,
                            sub.ashift,
                            sub.tshift,
                            sub.lookup,
                            sub.pred,
                            sub.nex,
                            sub.patch,
                            sub.bounds
                        );
                    }
                    if phases_level() >= 1 {
                        eprintln!(
                            "FASTPATH {}us es={es} delta={delta}",
                            __t.elapsed().as_micros()
                        );
                    }
                    self.advance_frame_compaction_on_fastpath();
                    return (Ok(root), before, self.cache.len());
                }
            }
            // The incumbent runs: it re-derives leaves (a splice) or a
            // whole tree (a non-fresh full parse), allocates new slots
            // and may leave the old tree's slots dead. The table is
            // stale until the step's end re-seeds it -- a stale table
            // is never consulted.
            self.leaf_table_exact = false;
        }
        // The incumbent consults the memo from here on: the edits the
        // fast path took register now, in order, before the first lookup.
        self.register_deferred_frame_edits();
        let __invalidate_us = __p0.elapsed().as_micros();
        let __p1 = std::time::Instant::now();
        let mut __probe_us: u128 = 0;
        // The parse-remainder decomposition (the bridge-parse lever's
        // instrument): per-splice sub-phase accumulators — the v1
        // root-splice's suffix replay, the deep derivation probe, the
        // level-0/fallback bridge parse, and the sibling tails.
        let mut __v1_suffix_us = 0u128;
        let mut __deep_us = 0u128;
        let mut __token_us = 0u128;
        let mut __bridge_us = 0u128;
        let mut __tails_us = 0u128;
        let mut __retain_us = 0u128;
        let mut __shrink_us = 0u128;
        let mut __repair_us = 0u128;
        let mut __repair_kind = 0u32;
        let mut __new_us = 0u128;
        let mut __split_us = 0u128;
        let mut __walk_us = 0u128;
        let mut __wl_steps_ns = 0u128;
        let mut __wl_cont_ns = 0u128;
        let mut __wl_cand_ns = 0u128;
        let mut __cand_us = 0u128;
        let mut __runs_us = 0u128;
        let mut __runs_n = 0usize;
        let mut __runs_items = 0usize;
        let mut __bounds_us = 0u128;
        let mut __items_n = 0usize;
        let mut __pre_us = 0u128;
        // Splice eligibility (v1): a repetition-spine document — root
        // Repetition, optionally behind one Named — with no Dynamic
        // atoms, one dirty region, and a previous tree to graft from.
        let splice = if fresh {
            None
        } else {
            let single_edit = self.dirty_tracker.regions().len() == 1;
            let has_dynamic = self.has_dynamic;
            let rep = match self.grammar.get_atom(root_atom as usize) {
                Some(Atom::Repetition { atom, max, tag, .. }) => Some((*atom, *max, *tag, None)),
                Some(Atom::Named { atom, name, .. }) => match self.grammar.get_atom(*atom) {
                    Some(Atom::Repetition { atom, max, tag, .. }) => {
                        Some((*atom, *max, *tag, Some(name.clone())))
                    }
                    _ => None,
                },
                _ => None,
            };
            let prev_root = self.last_root.clone();
            match (single_edit, has_dynamic, rep, prev_root) {
                (true, false, Some((body, max, tag, name)), Some(root)) => {
                    Some((body, max, tag, name, root))
                }
                _ => None,
            }
        };

        // The generalized splice plan (rs#542 slice 2b): the spine
        // sits BELOW the root. The previous tree navigates the
        // structural path (portable::spine) down to the spine array;
        // everything here is clone-out before the parser takes the
        // arena. Any mismatch aborts to the full parse — sound.
        struct PathPlan {
            body: usize,
            items_prev: Vec<AstNode>,
            leading_siblings: Vec<Vec<AstNode>>,
        }
        let mut path_plan: Option<PathPlan> = None;
        let mut spine_kept: Option<crate::portable::spine::Spine> = None;
        let __nav = std::time::Instant::now();
        let splice_gate = !fresh
            && self.dirty_tracker.regions().len() == 1
            && !self.has_dynamic
            && splice.is_none();
        if splice_diag() && !splice_gate {
            eprintln!(
                "SPLICE-GATE refuse fresh={} regions={} dynamic={} splice={}",
                fresh,
                self.dirty_tracker.regions().len(),
                self.has_dynamic,
                splice.is_some()
            );
        }
        if splice_gate {
            // The session-cached spine (computed once at construction
            // from the same discover pass that feeds spine_bodies) —
            // the per-keystroke O(atoms) BFS was the nav phase's bulk.
            let spine = self.spine_first.clone();
            if spine.is_none() && splice_diag() {
                eprintln!("SPLICE-GATE no-spine");
            }
            if let Some(spine) = spine {
                if spine.path.is_empty() && splice_diag() {
                    eprintln!("SPLICE-GATE empty-path");
                }
                if !spine.path.is_empty() {
                    let mut current = self.last_root.clone();
                    let mut leading_siblings: Vec<Vec<AstNode>> = Vec::new();
                    let mut ok = current.is_some();
                    for step in &spine.path {
                        let node = current.take();
                        let node_ref = node.as_ref();
                        match (step, node_ref) {
                            (
                                crate::portable::spine::SpineStep::Named { name },
                                Some(AstNode::Hash { pool_index, length }),
                            ) => {
                                ok = *length > 0
                                    && self.output_arena.hash_item(*pool_index as usize, 0).0
                                        == name;
                                current = ok.then(|| {
                                    self.output_arena
                                        .hash_item(*pool_index as usize, 0)
                                        .1
                                        .clone()
                                });
                            }
                            (
                                crate::portable::spine::SpineStep::Sequence { index, .. },
                                Some(AstNode::Array { pool_index, length }),
                            ) => {
                                // The walker's sequences store tagged
                                // arrays: tree slot 0 is the tag, so
                                // the atom at index i sits at slot i+1.
                                ok = *index + 1 < *length as usize;
                                if ok {
                                    let arena = &self.output_arena;
                                    leading_siblings.push(
                                        arena
                                            .array_iter(*pool_index as usize, *length as usize)
                                            .skip(1)
                                            .take(*index)
                                            .cloned()
                                            .collect(),
                                    );
                                    current = Some(
                                        arena.array_item(*pool_index as usize, *index + 1).clone(),
                                    );
                                }
                            }
                            // The alternative passes its chosen
                            // branch's value through untagged — no
                            // wrapper to navigate; the branch is
                            // confirmed by the next step's key check.
                            // (The node was already taken: put it back.)
                            (crate::portable::spine::SpineStep::Alternative { .. }, _) => {
                                current = node_ref.cloned();
                            }
                            _ => {
                                ok = false;
                                current = None;
                            }
                        }
                        if !ok {
                            if splice_diag() {
                                eprintln!("SPLICE-GATE path-step-fail step={:?}", step);
                            }
                            break;
                        }
                    }
                    // Landed: the spine items array (tagged — the tag
                    // rides slot 0).
                    let items_prev: Vec<AstNode> = match current {
                        Some(AstNode::Array { pool_index, length }) => self
                            .output_arena
                            .get_array(pool_index as usize, length as usize)
                            .into_iter()
                            .skip(1)
                            .collect(),
                        _ => Vec::new(),
                    };
                    if ok && !items_prev.is_empty() {
                        path_plan = Some(PathPlan {
                            body: spine.body,
                            items_prev,
                            leading_siblings,
                        });
                        spine_kept = Some(spine);
                    }
                }
            }
        }
        let __nav_us = __nav.elapsed().as_micros();

        // The repetition-spine body (root Repetition, optionally behind
        // one Named) — none only when the grammar has no spine. The
        // splice path parses its suffix; every parse records the root
        // repetition's iteration bounds for the next plan.
        let spine_body = match self.grammar.get_atom(root_atom as usize) {
            Some(Atom::Repetition { atom, .. }) => Some(*atom),
            Some(Atom::Named { atom, .. }) => match self.grammar.get_atom(*atom) {
                Some(Atom::Repetition { atom, .. }) => Some(*atom),
                _ => None,
            },
            _ => None,
        };

        self.output_arena.set_input(input.to_owned());

        // Graft source: the previous root's items (same persistent arena
        // — resolving them is a Vec copy of small nodes).
        let graft: Option<(Vec<AstNode>, usize)> =
            splice.as_ref().and_then(|(_, _, _, _, root)| {
                // The root node is the Named wrapper's hash {name: [items]}
                // (or a bare tagged Array when the repetition is unnamed);
                // the graft source is the inner item array.
                let array = match root {
                    AstNode::Array { .. } => root.clone(),
                    AstNode::Hash { pool_index, length } => {
                        let items = self
                            .output_arena
                            .get_hash_items(*pool_index as usize, *length as usize);
                        items.first().map(|(_, v)| v.clone())?
                    }
                    _ => return None,
                };
                match array {
                    AstNode::Array { pool_index, length } => Some((
                        self.output_arena
                            .get_array(pool_index as usize, length as usize),
                        length as usize,
                    )),
                    _ => None,
                }
            });

        // The previous parse's body-item boundaries (pos, end), collected
        // during the last retention pass.
        let chain = std::mem::take(&mut self.body_chain);
        let splice_plan = splice.as_ref().and_then(|(_, max, _tag, _, _)| {
            // Chain-walk the consecutive item boundaries from 0 that end
            // before the edit: the reusable prefix is exactly k items.
            let mut p = 0usize;
            let mut k = 0usize;
            for (pos, end) in &chain {
                let (pos, end) = (*pos as usize, *end as usize);
                if end >= cutoff {
                    break;
                }
                if pos == p {
                    p = end;
                    k += 1;
                } else if pos > p {
                    break;
                }
            }
            (k > 0).then_some((p, k, *max))
        });

        let __t = std::time::Instant::now();
        // The step's pool watermark: nodes allocated from here on were
        // derived by this step (the item-scoped table repair's
        // fresh/old test); everything below is reused tree.
        let pool_at_step = self.output_arena.pool_lens();
        let mut parser = super::parser::PortableParser::new_with_cache_in_place_and_analysis(
            &self.grammar,
            input,
            &mut self.output_arena,
            std::mem::take(&mut self.cache),
            &self.analysis,
        );
        __pre_us = __p1.elapsed().as_micros();
        // The root repetition records its iteration bounds directly
        // (rs#258): repetition-body memo entries cannot serve the next
        // splice plan, because outcomes spanning a trivia drain are
        // never stored, so the cache's body-entry set silently thins
        // out as the document grows. One (start, end) pair per root
        // iteration is exact at O(count) cost. The watch keys on the
        // spine starting at byte 0 (the splice shape's own premise);
        // a root offset by an entry wrapper's leading trivia simply
        // keeps the full-parse fallback.
        parser.spine_watch = spine_body.map(|b| (b, 0));
        parser.spine_watch_bodies = self.spine_bodies.clone();
        parser.leaf_watch = true;
        parser.read_marks = self.read_marks.take();
        parser.share_string_span_rules(self.string_shapes.clone());
        __new_us = __t.elapsed().as_micros();

        // The splice: parse ONLY the suffix iterations of the body atom
        // from the last intact item boundary; rebuild the root by
        // grafting the k untouched prefix items (same-arena nodes, O(1)
        // each) in front of the new ones. Any mismatch — chain broken,
        // suffix not consuming to EOF, budget — falls back to the full
        // parse below with the same parser (its memo entries from the
        // suffix attempts only help).
        let mut spliced: Option<(&str, Vec<AstNode>)> = None;
        let mut root_name: Option<String> = None;
        let mut splice_k = 0usize;
        if let (
            Some((body, _, tag, name, _)),
            Some((splice_pos, k, max)),
            Some((prev_items, prev_len)),
        ) = (splice.as_ref(), splice_plan.as_ref(), graft.as_ref())
        {
            if *k <= *prev_len {
                root_name = name.clone();
                let tag_str = match tag {
                    RepetitionTag::Maybe => ":maybe",
                    RepetitionTag::Repetition => ":repetition",
                };
                let mut suffix: Vec<AstNode> = Vec::new();
                let mut suffix_bounds: Vec<(u32, u32)> = Vec::new();
                let mut s_pos = *splice_pos;
                loop {
                    if let Some(mx) = max {
                        if k + suffix.len() >= *mx {
                            break;
                        }
                    }
                    let __t = std::time::Instant::now();
                    let probed = parser.try_atom_impl(*body, s_pos, false);
                    __v1_suffix_us += __t.elapsed().as_micros();
                    match probed {
                        Ok(r) => {
                            let zero_width = r.end_pos == s_pos;
                            suffix_bounds.push((s_pos as u32, r.end_pos as u32));
                            suffix.push(r.value.clone());
                            s_pos = r.end_pos;
                            // Same no-progress rule as the repetition
                            // guard: count one empty match, stop.
                            if zero_width {
                                break;
                            }
                        }
                        Err(_) => break,
                    }
                }
                if s_pos == input.len() {
                    // prev_items[0] is the array's tag; items live at
                    // slots 1..=k. store_tagged_array re-prepends the tag.
                    let mut items: Vec<AstNode> =
                        prev_items.iter().take(k + 1).skip(1).cloned().collect();
                    items.extend(suffix);
                    splice_k = *k;
                    // The next plan's chain: the untouched prefix keeps
                    // its recorded bounds; the suffix items start fresh.
                    self.last_spine_trace = suffix_bounds;
                    spliced = Some((tag_str, items));
                }
            }
        }

        // The generalized splice (rs#542 slice 2b): the v1 root-splice
        // did not engage, but the spine sits below the root. Probe-drain
        // the outer list's bounds against the warm memo, split at the
        // edit, replay the suffix items, parse the path's sibling tails
        // fresh. Any mismatch yields None — the full-parse fallback,
        // never speculative.
        let mut path_data: Option<SpliceOutcome> = None;
        if spliced.is_none() {
            if let (Some(plan), Some(spine)) = (path_plan.as_ref(), spine_kept.as_ref()) {
                let body = plan.body;
                __items_n = plan.items_prev.len();
                // Bounds from the PERSISTED chain: seeded by one drain
                // after a full parse (the body atom carries no memo —
                // late-flattened atoms hold none — so bounds cannot
                // come from the cache). Each keystroke shifts the
                // chain (below unchanged, above += delta) and probes
                // ONCE at the bridge: the edited item's new span.
                let mut bounds: Vec<(usize, usize)> = Vec::new();
                let mut straddler_old: Option<(usize, usize)> = None;
                let mut deep: Option<DeepPatch> = None;
                let mut bridge: Option<AstNode> = None;
                let mut bridge_end: Option<usize> = None;

                if self.path_chain.is_empty() {
                    // Seed from the last FULL parse's spine records —
                    // exact bounds, no scan (a scan probing the body
                    // AT an interior anchor byte fails bodies that
                    // start before their anchor). The run pairs to the
                    // tree walk by item count: the path's node carries
                    // one item per iteration.
                    // The run must SPAN TO THE INPUT'S END: recorded
                    // runs include failed backtrack attempts, whose
                    // item chains stop mid-document; the splice's own
                    // premise is a list covering the input.
                    let input_len = input.len();
                    let spans_to_end = |items: &[(u32, u32)]| {
                        items
                            .last()
                            .is_some_and(|b| (b.1 as i64 - input_len as i64).abs() <= 64)
                    };
                    // Recorded runs include failed backtrack attempts
                    // whose chains stop mid-document; the successful
                    // interpretation consumes the most, so among the
                    // count-matching candidates the LONGEST chain wins.
                    let pick = self
                        .spine_runs
                        .iter()
                        .filter(|(b, _, _, items)| {
                            *b == body
                                && items.len() == plan.items_prev.len()
                                && items.len() > 1
                                && spans_to_end(items)
                        })
                        .max_by_key(|(_, _, depth, items)| {
                            (
                                usize::from(*depth == 1),
                                items.last().map(|b| b.1).unwrap_or(0),
                            )
                        });
                    // The seed lands in the CHAIN (last-full-parse
                    // coordinates); the split below shifts it — the
                    // bounds it would seed directly are PRE-EDIT.
                    if let Some((_, _, _, items)) = pick {
                        self.path_chain = items.clone();
                    }
                }
                if !self.path_chain.is_empty() {
                    if let Some((edit_start, edit_end_old, delta)) = self.last_edit {
                        // Below the edit: unchanged. Above: shifted. The
                        // straddling item gets ONE bridge probe. An edit
                        // landing before the first item (inside the
                        // container's leading siblings) falls back: the
                        // cloned leading siblings would be stale.
                        if let Some(&(first_p, _)) = self.path_chain.first() {
                            if cutoff < first_p as usize {
                                self.path_chain.clear();
                            }
                        }
                        if !self.path_chain.is_empty() {
                            let __t = std::time::Instant::now();
                            let mut below: Vec<(usize, usize)> = Vec::new();
                            let mut above: Vec<(usize, usize)> = Vec::new();
                            let mut straddler = None;
                            for &(p, e) in &self.path_chain {
                                let (p, e) = (p as usize, e as usize);
                                if e <= edit_start {
                                    below.push((p, e));
                                } else if (p as i64) >= edit_end_old as i64 {
                                    above.push((
                                        ((p as i64 + delta).max(0)) as usize,
                                        ((e as i64 + delta).max(0)) as usize,
                                    ));
                                } else if straddler.is_none() {
                                    // The item spanning the edit.
                                    straddler = Some((p, e));
                                }
                            }
                            __split_us += __t.elapsed().as_micros();
                            match straddler {
                                Some((p0, e0)) => {
                                    straddler_old = Some((p0, e0));
                                    // Multi-level splice (rs#542): when a
                                    // SMALLER spine run nested inside the
                                    // straddling item contains the edit,
                                    // bridge THERE — one small item parse —
                                    // and patch the containers up to the
                                    // level-0 item surgically (tree copies,
                                    // zero parsing). The enclosing member
                                    // never re-parses.
                                    let edit_data = self.last_edit;
                                    if let Some((edit_start_l, edit_end_old, delta)) = edit_data {
                                        let _ = edit_start_l;
                                        // The nesting walk (#796): the deep
                                        // candidate at the DEEPEST nesting.
                                        // Each level walks one spine body's
                                        // path from the current item to the
                                        // nested list inside it and takes that
                                        // list's straddling item as the next
                                        // item — while a plan applies and the
                                        // item shrinks. The recorded runs
                                        // include failed backtrack attempts: a
                                        // candidate must match the PREVIOUS
                                        // TREE (its item count equals the list
                                        // node's), and a candidate whose
                                        // straddling item's first leaf sits
                                        // where the run says outranks one that
                                        // does not; the probe's identity
                                        // decides at the deepest level.
                                        let prev_item = plan.items_prev[below.len()].clone();
                                        let body_pairs: Vec<(usize, usize)> = self
                                            .spine_bodies
                                            .iter()
                                            .filter_map(|b| self.body_reps.get(b).map(|r| (*b, *r)))
                                            .collect();
                                        let mut walk_item = prev_item.clone();
                                        let mut walk_body = body;
                                        let mut walk_span = e0 - p0;
                                        let mut levels: Vec<DeepLevel> = Vec::new();
                                        let mut deepest: Option<(usize, usize, DeepCandidate)> =
                                            None;
                                        let __dw = splice_diag()
                                            && DIAG_WALK_STEPS.with(|c| {
                                                let n = c.get();
                                                c.set(n + 1);
                                                match diag_walk_range() {
                                                    Some((lo, hi)) => n >= lo && n <= hi,
                                                    None => n < 3,
                                                }
                                            });
                                        for _level in 0..self.nesting_walk {
                                            let __wl = std::time::Instant::now();
                                            if __dw {
                                                eprintln!(
                                                    "DEEP-WALK level {} body {} item {} span {} edit {}..{}+{} plans_before {}",
                                                    _level,
                                                    walk_body,
                                                    node_kind(parser.arena(), &walk_item),
                                                    walk_span,
                                                    edit_start,
                                                    edit_end_old,
                                                    delta,
                                                    levels.len()
                                                );
                                            }
                                            let mut plans: Vec<LevelPlan> = Vec::new();
                                            for (b, rep_d) in &body_pairs {
                                                // Memoized: each miss was a full
                                                // grammar BFS per spine body per
                                                // keystroke.
                                                let __ws = std::time::Instant::now();
                                                let Some(steps) = self
                                                    .deep_paths
                                                    .entry((walk_body, *rep_d))
                                                    .or_insert_with(|| {
                                                        crate::portable::spine::path_between(
                                                            &self.grammar,
                                                            walk_body,
                                                            *rep_d,
                                                        )
                                                        .map(std::sync::Arc::new)
                                                    })
                                                    .clone()
                                                else {
                                                    __wl_steps_ns += __ws.elapsed().as_nanos();
                                                    if __dw {
                                                        eprintln!(
                                                            "DEEP-WALK   b {} rep {} path NONE",
                                                            b, rep_d
                                                        );
                                                    }
                                                    continue;
                                                };
                                                __wl_steps_ns += __ws.elapsed().as_nanos();
                                                if __dw {
                                                    eprintln!(
                                                        "DEEP-WALK   b {} rep {} path {} {:?}",
                                                        b,
                                                        rep_d,
                                                        steps.len(),
                                                        steps.iter().map(|s| match s {
                                                            crate::portable::spine::SpineStep::Named { name } => format!("N({name})"),
                                                            crate::portable::spine::SpineStep::Sequence { index, .. } => format!("S({index})"),
                                                            crate::portable::spine::SpineStep::Alternative { .. } => "A".to_string(),
                                                        }).collect::<Vec<_>>()
                                                    );
                                                }
                                                let __wc = std::time::Instant::now();
                                                let Some(containers) = walk_containers(
                                                    parser.arena(),
                                                    &walk_item,
                                                    &steps,
                                                ) else {
                                                    __wl_cont_ns += __wc.elapsed().as_nanos();
                                                    if __dw {
                                                        eprintln!(
                                                            "DEEP-WALK   containers NONE at step {} node {}",
                                                            walk_fail_step(parser.arena(), &walk_item, &steps),
                                                            node_kind(parser.arena(), &walk_item)
                                                        );
                                                    }
                                                    continue;
                                                };
                                                __wl_cont_ns += __wc.elapsed().as_nanos();
                                                let node = containers.last().and_then(
                                                    |(si, cnode)| match &steps[*si] {
                                                        crate::portable::spine::SpineStep::Sequence {
                                                            index,
                                                            ..
                                                        } => {
                                                            if let AstNode::Array { pool_index, length } =
                                                                cnode
                                                            {
                                                                (*index + 1 < *length as usize).then(|| {
                                                                    parser
                                                                        .arena()
                                                                        .array_item(
                                                                            *pool_index as usize,
                                                                            *index + 1,
                                                                        )
                                                                        .clone()
                                                                })
                                                            } else {
                                                                None
                                                            }
                                                        }
                                                        _ => None,
                                                    },
                                                );
                                                if let Some(AstNode::Array {
                                                    pool_index: _,
                                                    length,
                                                }) = &node
                                                {
                                                    let count =
                                                        (*length as usize).saturating_sub(1);
                                                    plans.push(LevelPlan {
                                                        body: *b,
                                                        steps: steps.clone(),
                                                        containers,
                                                        list: node.clone().expect("node"),
                                                        count,
                                                    });
                                                }
                                            }
                                            // (anchored, run, body, straddling item idx, candidate)
                                            let mut best: Option<(
                                                bool,
                                                usize,
                                                usize,
                                                usize,
                                                DeepCandidate,
                                            )> = None;
                                            let __wc2 = std::time::Instant::now();
                                            let mut __skip: Vec<String> = Vec::new();
                                            for LevelPlan {
                                                body: b,
                                                steps,
                                                containers,
                                                list: prev_deep_list,
                                                count: tree_count,
                                            } in &plans
                                            {
                                                for (ri, (rb, rs, _depth, items)) in
                                                    self.spine_runs.iter().enumerate()
                                                {
                                                    if *rb != *b || *tree_count != items.len() {
                                                        if __dw {
                                                            __skip.push(format!(
                                                                "ri{ri} body_match={} count {} vs {}",
                                                                *rb == *b,
                                                                tree_count,
                                                                items.len()
                                                            ));
                                                        }
                                                        continue;
                                                    }
                                                    let run_end = items
                                                        .last()
                                                        .map(|x| x.1 as usize)
                                                        .unwrap_or(0);
                                                    if (*rs as usize) > edit_start
                                                        || run_end <= edit_start
                                                    {
                                                        if __dw {
                                                            __skip.push(format!(
                                                                "ri{ri} range {}..{} vs edit {}",
                                                                rs, run_end, edit_start
                                                            ));
                                                        }
                                                        continue;
                                                    }
                                                    // A counting pass first: the
                                                    // straddling item and the two
                                                    // side counts. The owned
                                                    // bounds are built only for
                                                    // the candidate that wins.
                                                    let mut below_n = 0usize;
                                                    let mut above_n = 0usize;
                                                    let mut str_d: Option<(usize, usize)> = None;
                                                    for &(p, e) in items.iter() {
                                                        let (p, e) = (p as usize, e as usize);
                                                        if e <= edit_start {
                                                            below_n += 1;
                                                        } else if (p as i64) >= edit_end_old as i64
                                                        {
                                                            above_n += 1;
                                                        } else if str_d.is_none() {
                                                            str_d = Some((p, e));
                                                        }
                                                    }
                                                    let (Some((pd, ed)), true) = (
                                                        str_d,
                                                        below_n + above_n + 1 == items.len(),
                                                    ) else {
                                                        if __dw {
                                                            __skip.push(format!(
                                                                "ri{ri} straddle {:?} sides {}+{}+1 vs {}",
                                                                str_d,
                                                                below_n,
                                                                above_n,
                                                                items.len()
                                                            ));
                                                        }
                                                        continue;
                                                    };
                                                    let span = ed.saturating_sub(pd);
                                                    if span >= walk_span {
                                                        if __dw {
                                                            __skip.push(format!(
                                                                "ri{ri} span {span} >= {}",
                                                                walk_span
                                                            ));
                                                        }
                                                        continue;
                                                    }
                                                    let k = below_n;
                                                    // The tree's item k: the only
                                                    // authority on the previous
                                                    // tree's shape (the run's
                                                    // bounds are a hint that a
                                                    // step may have left stale).
                                                    let tree_item = match &prev_deep_list {
                                                        AstNode::Array { pool_index, length } => {
                                                            (k + 1 < *length as usize).then(|| {
                                                                parser.arena().array_item(
                                                                    *pool_index as usize,
                                                                    k + 1,
                                                                )
                                                            })
                                                        }
                                                        _ => None,
                                                    };
                                                    // It starts with a leaf at pd
                                                    // when the pairing is the live
                                                    // one.
                                                    let anchored = tree_item.is_some_and(|item| {
                                                        first_leaf_offset(parser.arena(), item)
                                                            == Some(pd as u32)
                                                    });
                                                    // It must REACH the edit by its
                                                    // own last leaf (#917): a run
                                                    // whose straddling item's end
                                                    // is stale names an item the
                                                    // edit sits past, and the
                                                    // probe's shift identity then
                                                    // passes whenever the
                                                    // staleness cancels the delta.
                                                    let reaches = tree_item.is_some_and(|item| {
                                                        last_leaf_end_old(
                                                            parser.arena(),
                                                            item,
                                                            edit_start as u32,
                                                            delta,
                                                        )
                                                        .is_some_and(|end| end > edit_start)
                                                    });
                                                    if !reaches {
                                                        if __dw {
                                                            __skip.push(format!(
                                                                "ri{ri} item {k} does not reach the edit"
                                                            ));
                                                        }
                                                        continue;
                                                    }
                                                    // Anchored outranks unanchored,
                                                    // then the smaller span.
                                                    let rank = |a: bool, sp: usize| {
                                                        (a, std::cmp::Reverse(sp))
                                                    };
                                                    let better = best.as_ref().is_none_or(
                                                        |(best_anchored, _, _, _, c)| {
                                                            rank(anchored, span)
                                                                > rank(*best_anchored, c.span)
                                                        },
                                                    );
                                                    if better {
                                                        let mut below_d: Vec<(usize, usize)> =
                                                            Vec::with_capacity(below_n);
                                                        let mut above_d: Vec<(usize, usize)> =
                                                            Vec::with_capacity(above_n);
                                                        for &(p, e) in items.iter() {
                                                            let (p, e) = (p as usize, e as usize);
                                                            if e <= edit_start {
                                                                below_d.push((p, e));
                                                            } else if (p as i64)
                                                                >= edit_end_old as i64
                                                            {
                                                                above_d.push((
                                                                    ((p as i64 + delta).max(0))
                                                                        as usize,
                                                                    ((e as i64 + delta).max(0))
                                                                        as usize,
                                                                ));
                                                            }
                                                        }
                                                        best = Some((
                                                            anchored,
                                                            ri,
                                                            *b,
                                                            k,
                                                            DeepCandidate {
                                                                item_start: pd,
                                                                item_end_old: ed,
                                                                span,
                                                                below: below_d,
                                                                above_shifted: above_d,
                                                                prev_deep_list: prev_deep_list
                                                                    .clone(),
                                                                item_idx: k,
                                                                steps: steps.clone(),
                                                                containers: containers.clone(),
                                                            },
                                                        ));
                                                    }
                                                }
                                            }
                                            if __dw {
                                                eprintln!(
                                                    "DEEP-WALK   plans {} skips {:?} best {:?} runs {:?}",
                                                    plans.len(),
                                                    __skip,
                                                    best.as_ref().map(|(a, ri, b, k, c)| (*a, *ri, *b, *k, c.item_start, c.item_end_old)),
                                                    self.spine_runs.iter().map(|(rb, rs, _, items)| (*rb, *rs, items.len())).collect::<Vec<_>>()
                                                );
                                            }
                                            if phases_level() == 2 {
                                                eprintln!(
                                                    "WALK level {_level} item_body {walk_body} plans {} (bodies {:?}) best {:?}",
                                                    plans.len(),
                                                    plans.iter().map(|p| (p.body, p.count)).collect::<Vec<_>>(),
                                                    best.as_ref().map(|(a, ri, b, k, c)| (*a, *ri, *b, *k, c.item_start, c.item_end_old))
                                                );
                                            }
                                            __wl_cand_ns += __wc2.elapsed().as_nanos();
                                            let Some((_anchored, ri, b, k, cand)) = best else {
                                                break;
                                            };
                                            levels.push(DeepLevel {
                                                run_idx: ri,
                                                item_idx: k,
                                                item_end_new: ((cand.item_end_old as i64 + delta)
                                                    .max(0))
                                                    as usize,
                                                list: cand.prev_deep_list.clone(),
                                                steps: cand.steps.clone(),
                                                containers: cand.containers.clone(),
                                            });
                                            walk_item = match &cand.prev_deep_list {
                                                AstNode::Array {
                                                    pool_index,
                                                    length: _,
                                                } => parser
                                                    .arena()
                                                    .array_item(*pool_index as usize, k + 1)
                                                    .clone(),
                                                _ => unreachable!("a deep candidate holds a list"),
                                            };
                                            walk_span = cand.span;
                                            walk_body = b;
                                            deepest = Some((ri, b, cand));
                                            __walk_us += __wl.elapsed().as_micros();
                                        }
                                        let __cd = std::time::Instant::now();
                                        if let Some((ri, body_d, cand)) = deepest {
                                            let DeepCandidate {
                                                item_start: pd,
                                                item_end_old: ed,
                                                span: _,
                                                below: below_d,
                                                above_shifted: above_d,
                                                prev_deep_list,
                                                item_idx: below_count_d,
                                                steps: _,
                                                containers: _,
                                            } = cand;
                                            // The token-width attempt (#796): an
                                            // edit inside ONE pure-matcher leaf
                                            // re-lexes that leaf alone — the
                                            // member never derives. The shift
                                            // identity at token width gates it
                                            // exactly like the probe's item
                                            // identity; anything else runs the
                                            // probe.
                                            let mut token_patch: Option<(
                                                TokenPatch,
                                                Vec<crate::portable::parser::LeafRecordItem>,
                                            )> = None;
                                            if self.token_splice {
                                                let prev_item_d: Option<AstNode> =
                                                    match &prev_deep_list {
                                                        AstNode::Array { pool_index, length } => {
                                                            let idx = below_d.len() + 1;
                                                            (idx < *length as usize).then(|| {
                                                                parser
                                                                    .arena()
                                                                    .array_item(
                                                                        *pool_index as usize,
                                                                        idx,
                                                                    )
                                                                    .clone()
                                                            })
                                                        }
                                                        _ => None,
                                                    };
                                                if let Some(item_tree) = prev_item_d.as_ref() {
                                                    if let Some(tl) = token_leaf(
                                                        &self.leaf_stash,
                                                        &self.grammar,
                                                        parser.arena(),
                                                        &LeafSite {
                                                            run_idx: ri,
                                                            item_idx: below_d.len(),
                                                            item_tree,
                                                            start: pd,
                                                        },
                                                        EditSpan {
                                                            start: edit_start,
                                                            end_old: edit_end_old as usize,
                                                            delta,
                                                        },
                                                    ) {
                                                        let __tt = std::time::Instant::now();
                                                        let trivia_cp = parser.trivia_checkpoint();
                                                        let relexed = parser.try_atom_impl(
                                                            tl.atom, tl.offset, false,
                                                        );
                                                        parser.restore_trivia_checkpoint(trivia_cp);
                                                        if let Ok(r) = &relexed {
                                                            if r.end_pos as i64
                                                                == (tl.offset + tl.length) as i64
                                                                    + delta
                                                                && first_leaf_offset(
                                                                    parser.arena(),
                                                                    &r.value,
                                                                ) == Some(tl.offset as u32)
                                                            {
                                                                token_patch = Some((
                                                                    TokenPatch {
                                                                        item: item_tree.clone(),
                                                                        old_spans: vec![(
                                                                            tl.tree_offset as u32,
                                                                            tl.length as u32,
                                                                        )],
                                                                        // The leaf inside a
                                                                        // capture (the string-
                                                                        // shape kernel's named
                                                                        // rule) is what the tree
                                                                        // holds where the old leaf
                                                                        // was.
                                                                        new_leaves: vec![
                                                                            first_leaf_node(
                                                                                parser.arena(),
                                                                                &r.value,
                                                                            )
                                                                            .expect("a leaf at the offset"),
                                                                        ],
                                                                    },
                                                                    // None (a record met
                                                                    // the leaf unaccounted):
                                                                    // the run drops.
                                                                    shifted_frame(
                                                                        &self.leaf_stash[ri].1
                                                                            [below_d.len()],
                                                                        (tl.offset - pd) as u32,
                                                                        (tl.offset + tl.length - pd)
                                                                            as u32,
                                                                        delta,
                                                                    )
                                                                    .unwrap_or_default(),
                                                                ));
                                                            }
                                                        }
                                                        __token_us += __tt.elapsed().as_micros();
                                                    }
                                                    // The run form (#796 slice 7): the edit
                                                    // inside a run of one matcher's leaves
                                                    // (a character class's repetition).
                                                    // Only the inserted bytes are new
                                                    // work: the matcher re-lexes over
                                                    // exactly them, and the run's
                                                    // untouched tail is already
                                                    // shifted in the tree.
                                                    if token_patch.is_none() {
                                                        let site = LeafSite {
                                                            run_idx: ri,
                                                            item_idx: below_d.len(),
                                                            item_tree,
                                                            start: pd,
                                                        };
                                                        let edit = EditSpan {
                                                            start: edit_start,
                                                            end_old: edit_end_old as usize,
                                                            delta,
                                                        };
                                                        if let Some(run) = token_run(
                                                            &self.leaf_stash,
                                                            &self.grammar,
                                                            parser.arena(),
                                                            &site,
                                                            edit,
                                                        ) {
                                                            let __tt = std::time::Instant::now();
                                                            let new_len = (edit_end_old as i64
                                                                + delta
                                                                - edit_start as i64)
                                                                .max(0)
                                                                as usize;
                                                            let mut p = edit_start;
                                                            // Each re-lexed run item with its
                                                            // span: a bare leaf (the bulk
                                                            // scans) or a wrapper item
                                                            // (the fused quoted-string
                                                            // scan) whose first leaf
                                                            // sits at `p`.
                                                            let mut items: Vec<(
                                                                usize,
                                                                usize,
                                                                AstNode,
                                                            )> = Vec::new();
                                                            let mut ok = true;
                                                            for _ in 0..32 {
                                                                if p >= edit_start + new_len {
                                                                    break;
                                                                }
                                                                let trivia_cp =
                                                                    parser.trivia_checkpoint();
                                                                let relexed = parser.try_atom_impl(
                                                                    run.atom, p, false,
                                                                );
                                                                parser.restore_trivia_checkpoint(
                                                                    trivia_cp,
                                                                );
                                                                match relexed {
                                                                    Ok(r)
                                                                        if r.end_pos > p
                                                                            && first_leaf_offset(
                                                                                parser.arena(),
                                                                                &r.value,
                                                                            )
                                                                                == Some(
                                                                                    p as u32,
                                                                                ) =>
                                                                    {
                                                                        items.push((
                                                                            p,
                                                                            r.end_pos,
                                                                            r.value.clone(),
                                                                        ));
                                                                        p = r.end_pos;
                                                                    }
                                                                    _ => {
                                                                        ok = false;
                                                                        break;
                                                                    }
                                                                }
                                                            }
                                                            if ok && p == edit_start + new_len {
                                                                // The run starts at the cutoff: its
                                                                // replaced leaves are shifted in the tree.
                                                                let old_spans: Vec<(u32, u32)> =
                                                                    run.replaced
                                                                        .iter()
                                                                        .map(|&(ls, le)| {
                                                                            (
                                                                                ((pd + ls as usize)
                                                                                    as i64
                                                                                    + delta)
                                                                                    .max(0)
                                                                                    as u32,
                                                                                le - ls,
                                                                            )
                                                                        })
                                                                        .collect();
                                                                let new_rel: Vec<(u32, u32)> =
                                                                    items
                                                                        .iter()
                                                                        .map(|(s, e, _)| {
                                                                            (
                                                                                (s - pd) as u32,
                                                                                (e - pd) as u32,
                                                                            )
                                                                        })
                                                                        .collect();
                                                                let leaves: Vec<AstNode> = items
                                                                    .iter()
                                                                    .map(|(_, _, v)| v.clone())
                                                                    .collect();
                                                                let frame = run_frame(
                                                                    &self.leaf_stash[ri].1
                                                                        [below_d.len()],
                                                                    run.atom as u16,
                                                                    &new_rel,
                                                                    &run.replaced,
                                                                    run.boundary,
                                                                    delta,
                                                                )
                                                                .unwrap_or_default();
                                                                token_patch = Some((
                                                                    TokenPatch {
                                                                        item: item_tree.clone(),
                                                                        old_spans,
                                                                        new_leaves: leaves,
                                                                    },
                                                                    frame,
                                                                ));
                                                            }
                                                            __token_us +=
                                                                __tt.elapsed().as_micros();
                                                        }
                                                    }
                                                }
                                            }
                                            // ONE small parse: the edited
                                            // item of the nested list. The
                                            // shift identity guards it like
                                            // the level-0 bridge.
                                            __cand_us += __cd.elapsed().as_micros();
                                            let __t = std::time::Instant::now();
                                            let __hm0 = parser.cache_hit_miss();
                                            // The probe's own trace
                                            // refreshes the item's leaf run
                                            // (the deep_patch writes it): the
                                            // body atom is not a watched
                                            // repetition, so the recording
                                            // surface captures nothing of
                                            // this derivation otherwise.
                                            let probe_leaf_mark = parser.leaf_trace.len();
                                            if phases_level() == 2 && self.spliced_deep < 3 {
                                                let warm = parser.dump_cache_range(pd, ed, 12);
                                                parser.dump_cache_histogram();
                                                eprintln!(
                                                    "DEEP-WARM pd {} ed {} entries_in_range {} cutoff {:?} last_edit {:?} floor {} atoms {} cap {} max_ent {}",
                                                    pd,
                                                    ed,
                                                    warm,
                                                    earliest_dirty_offset(
                                                        &self.dirty_tracker
                                                    ),
                                                    self.last_edit,
                                                    self.applied_suffix_floor,
                                                    self.grammar.atom_count(),
                                                    parser.cache_geometry().0,
                                                    parser.cache_geometry().1
                                                );
                                                parser.set_cache_trace(true);
                                            }
                                            // Skipped when the token attempt
                                            // took the item.
                                            let probed_d = if token_patch.is_some() {
                                                None
                                            } else {
                                                Some({
                                                    if phases_level() == 2 && self.spliced_deep < 3
                                                    {
                                                        parser.enable_profiling();
                                                        parser.set_prof(true);
                                                    }
                                                    let r = parser.try_atom_impl(body_d, pd, false);
                                                    if phases_level() == 2 && self.spliced_deep < 3
                                                    {
                                                        let miss_count =
                                                            parser.cache_hit_miss().1 - __hm0.1;
                                                        let summary = parser.profile_summary();
                                                        let total: u64 =
                                                            summary.iter().map(|(_, c)| c).sum();
                                                        let tops: String = summary
                                                            .iter()
                                                            .take(6)
                                                            .map(|(id, c)| {
                                                                format!("atom{id} x{c} ")
                                                            })
                                                            .collect();
                                                        eprintln!(
                                                        "DEEP-DISPATCH total {} (~{:.1}/miss) top: {}",
                                                        total,
                                                        total as f64 / miss_count.max(1) as f64,
                                                        tops
                                                    );
                                                    }
                                                    r
                                                })
                                            };
                                            parser.set_cache_trace(false);
                                            let probe_trace: Vec<
                                                crate::portable::parser::LeafRecordItem,
                                            > = parser.leaf_trace[probe_leaf_mark..].to_vec();
                                            parser.leaf_trace.truncate(probe_leaf_mark);
                                            let __derive = parser.prof_derive_ns();
                                            let __calls = parser.prof_calls();
                                            parser.set_prof(false);
                                            let __per_call = if __calls > 0 {
                                                __derive as f64 / __calls as f64
                                            } else {
                                                0.0
                                            };
                                            let __ns = __t.elapsed().as_nanos();
                                            let __hm1 = parser.cache_hit_miss();
                                            __deep_us += __ns / 1000;
                                            if phases_level() == 2 {
                                                eprintln!(
                                                    "DEEP-PROBE span {} ns {} hits {} misses {} derive_ns {} calls {} ns/call {:.0}",
                                                    ed.saturating_sub(pd),
                                                    __ns,
                                                    __hm1.0 - __hm0.0,
                                                    __hm1.1 - __hm0.1,
                                                    __derive,
                                                    __calls,
                                                    __per_call
                                                );
                                            }
                                            // The patched item: the token attempt's
                                            // substituted tree (its end by the leaf
                                            // identity) or the probe's value under
                                            // the item identity.
                                            let patched: Option<(
                                                AstNode,
                                                usize,
                                                Vec<crate::portable::parser::LeafRecordItem>,
                                                Option<TokenPatch>,
                                            )> = match (token_patch.take(), probed_d.as_ref()) {
                                                (Some((tp, frame)), _) => Some((
                                                    tp.item.clone(),
                                                    ((ed as i64 + delta).max(0)) as usize,
                                                    frame,
                                                    Some(tp),
                                                )),
                                                (None, Some(Ok(r)))
                                                    if r.end_pos as i64 == ed as i64 + delta
                                                        && r.end_pos > pd =>
                                                {
                                                    Some((
                                                        r.value.clone(),
                                                        r.end_pos,
                                                        leaf_frame_of(
                                                            parser.arena(),
                                                            &r.value,
                                                            pd,
                                                            &probe_trace,
                                                        ),
                                                        None,
                                                    ))
                                                }
                                                _ => None,
                                            };
                                            if let Some((
                                                item_value,
                                                item_end,
                                                fresh_frame,
                                                token,
                                            )) = patched
                                            {
                                                let mut new_run_items: Vec<(u32, u32)> = below_d
                                                    .iter()
                                                    .map(|&(p, e)| (p as u32, e as u32))
                                                    .collect();
                                                new_run_items.push((pd as u32, item_end as u32));
                                                new_run_items.extend(
                                                    above_d
                                                        .iter()
                                                        .map(|&(p, e)| (p as u32, e as u32)),
                                                );
                                                if let Some(last) = levels.last_mut() {
                                                    last.item_end_new = item_end;
                                                }
                                                deep = Some(DeepPatch {
                                                    bridge_node: item_value,
                                                    levels: std::mem::take(&mut levels),
                                                    new_run_items,
                                                    run_idx: ri,
                                                    fresh_leaves: Some((
                                                        below_count_d,
                                                        fresh_frame,
                                                    )),
                                                    token,
                                                });
                                                // Level-0 bounds without any
                                                // parse: the shift identity
                                                // gives the patched item's
                                                // new end.
                                                let new_e0 = ((e0 as i64 + delta).max(0)) as usize;
                                                let __t = std::time::Instant::now();
                                                bounds = below.clone();
                                                bounds.push((p0, new_e0));
                                                bounds.extend(above.clone());
                                                __bounds_us += __t.elapsed().as_micros();
                                                bridge_end = Some(new_e0);
                                            }
                                        }
                                    }
                                    if deep.is_none() {
                                        // The level-0 bridge: ONE parse of
                                        // the straddling item — the memo
                                        // inside it serves everything except
                                        // the edited bytes. The splice's
                                        // precondition: the bytes above the
                                        // edit are unchanged, so the item's
                                        // new end MUST be old_end + delta —
                                        // any other outcome means the item's
                                        // shape changed and a shifted-copy
                                        // rebuild would misalign.
                                        let __t = std::time::Instant::now();
                                        let __bh0 = parser.cache_hit_miss();
                                        let probed = parser.try_atom_impl(body, p0, false);
                                        let __bh1 = parser.cache_hit_miss();
                                        __bridge_us += __t.elapsed().as_micros();
                                        if splice_diag() {
                                            eprintln!(
                                                "BRIDGE p0 {} e0 {} edit {}..{}+{} ns {} hits {} misses {} end {:?} items_prev {} runs {}",
                                                p0,
                                                e0,
                                                edit_start,
                                                edit_end_old,
                                                delta,
                                                __t.elapsed().as_nanos(),
                                                __bh1.0 - __bh0.0,
                                                __bh1.1 - __bh0.1,
                                                probed.as_ref().ok().map(|r| r.end_pos),
                                                plan.items_prev.len(),
                                                self.spine_runs.len()
                                            );
                                        }
                                        let expect_end = (e0 as i64 + delta).max(0) as usize;
                                        if let Ok(r) = probed {
                                            if r.end_pos == expect_end {
                                                let __t = std::time::Instant::now();
                                                bounds = below.clone();
                                                bounds.push((p0, r.end_pos));
                                                bounds.extend(above.clone());
                                                __bounds_us += __t.elapsed().as_micros();
                                            }
                                        }
                                    }
                                }
                                None => {
                                    // No straddler: the edit sits in the
                                    // trailing tail region — the tails
                                    // parse fresh below, so the bounds
                                    // are the unbroken below-chain.
                                    let __t = std::time::Instant::now();
                                    bounds = below.clone();
                                    __bounds_us += __t.elapsed().as_micros();
                                }
                            }
                        }
                    }
                }
                // The probe and the previous tree must agree on the
                // item count (the tree carries one item per iteration).
                if !bounds.is_empty() && bounds.len() == plan.items_prev.len() {
                    // The below count = the straddler's index: items
                    // [..k] clone, item k = the bridge (or the deep
                    // surgery's patched item), items [k+1..] = shifted
                    // deep copies (zero parsing).
                    let k = bounds.iter().take_while(|(_, end)| *end < cutoff).count();
                    let splice_pos = if k > 0 { bounds[k - 1].1 } else { bounds[0].0 };
                    let _ = splice_pos;
                    if deep.is_none() && bridge.is_none() && k < plan.items_prev.len() {
                        // No deep surgery ran and no level-0 bridge
                        // yet (e.g. a no-straddler edit): parse the
                        // item after the cut point as the bridge.
                        let __t = std::time::Instant::now();
                        let bridged = parser.try_atom_impl(body, splice_pos, false);
                        __bridge_us += __t.elapsed().as_micros();
                        if let Ok(r) = bridged {
                            if r.end_pos > splice_pos {
                                bridge = Some(r.value.clone());
                                bridge_end = Some(r.end_pos);
                            }
                        }
                    }
                    // The path's sibling tails parse from the END OF
                    // THE REBUILT LIST (the last bound's new end) —
                    // the atoms after the repetition — not from the
                    // bridge end (a mid-list edit leaves siblings
                    // between the bridge and the list's tail).
                    let s_pos = bounds.last().map(|b| b.1).unwrap_or(splice_pos);
                    let mut tails: Vec<Vec<AstNode>> = Vec::new();
                    // The tails whose roots this step re-derived (fresh
                    // pool allocations): their old rows die and the
                    // item-scoped repair re-adds their leaves. A
                    // memo-hit tail (an old root) changed nothing.
                    let mut fresh_tails: Vec<(u32, u32, AstNode)> = Vec::new();
                    let node_fresh = |n: &AstNode| match n {
                        AstNode::Array { pool_index, .. } => {
                            (*pool_index as usize) >= pool_at_step.0
                        }
                        AstNode::Hash { pool_index, .. } => {
                            (*pool_index as usize) >= pool_at_step.1
                        }
                        _ => true,
                    };
                    let mut tail_cursor = s_pos;
                    let mut tails_ok = true;
                    for step in spine.path.iter().rev() {
                        if let crate::portable::spine::SpineStep::Sequence {
                            siblings_after, ..
                        } = step
                        {
                            let mut vals = Vec::new();
                            for &atom in siblings_after.iter() {
                                let __t = std::time::Instant::now();
                                let r = parser.try_atom_impl(atom, tail_cursor, false);
                                __tails_us += __t.elapsed().as_micros();
                                match r {
                                    Ok(r) => {
                                        if node_fresh(&r.value) {
                                            fresh_tails.push((
                                                tail_cursor as u32,
                                                r.end_pos as u32,
                                                r.value.clone(),
                                            ));
                                        }
                                        vals.push(r.value.clone());
                                        tail_cursor = r.end_pos;
                                    }
                                    Err(_) => {
                                        tails_ok = false;
                                        break;
                                    }
                                }
                            }
                            tails.push(vals);
                        }
                        if !tails_ok {
                            break;
                        }
                    }
                    let bridge_ok =
                        bridge.is_some() || deep.is_some() || k == plan.items_prev.len();
                    // The shift identity applies to the bridge's own
                    // span as well: bytes above the edit are unchanged,
                    // so the straddling item's new end must be
                    // old_end + delta. A different outcome means the
                    // item's shape changed — the splice must not run.
                    let shift_ok = match (bridge_end, straddler_old, self.last_edit) {
                        (Some(bend), Some((_, e_old)), Some((_, _, d))) => {
                            bend as i64 == e_old as i64 + d
                        }
                        _ => true,
                    };
                    if tails_ok && bridge_ok && shift_ok && tail_cursor == input.len() {
                        // The chain persists in the new coordinates:
                        // the next keystroke derives from it without a
                        // drain. The spine runs follow the same
                        // coordinates (the deep candidates read them
                        // next keystroke) — shift every bound above
                        // the edit on every splice, and drop the frames
                        // the edit staled (the deep surgery's own item
                        // is re-recorded by the patch).
                        self.path_chain =
                            bounds.iter().map(|&(p, e)| (p as u32, e as u32)).collect();
                        let (e_old, d) = self
                            .last_edit
                            .map(|(_, e, d)| (e as usize, d))
                            .unwrap_or((0, 0));
                        let keep = deep.as_ref().and_then(|dp| {
                            dp.fresh_leaves
                                .as_ref()
                                .map(|(item_idx, _)| (dp.run_idx, *item_idx))
                        });
                        let __t = std::time::Instant::now();
                        edit_recorded_items(
                            &mut self.spine_runs,
                            &mut self.leaf_stash,
                            cutoff,
                            e_old,
                            keep,
                            |bnd| {
                                if (bnd.0 as i64) >= e_old as i64 {
                                    bnd.0 = (bnd.0 as i64 + d) as u32;
                                    bnd.1 = (bnd.1 as i64 + d) as u32;
                                }
                            },
                        );
                        // The list this splice rebuilt: its items ARE
                        // the bounds (the straddler's end is the one
                        // the shift alone cannot give).
                        let is_this_list =
                            |items: &[(u32, u32)]| {
                                items.len() == bounds.len()
                                    && items.iter().zip(bounds.iter()).enumerate().all(
                                        |(i, (b, nb))| i == k || *b == (nb.0 as u32, nb.1 as u32),
                                    )
                            };
                        for (_, _, _, items) in &mut self.spine_runs {
                            if is_this_list(items) {
                                for (bnd, nb) in items.iter_mut().zip(bounds.iter()) {
                                    *bnd = (nb.0 as u32, nb.1 as u32);
                                }
                            }
                        }
                        // This step's fresh records (absolute, in
                        // recording order): empty on the deep path and
                        // when nothing re-recorded — both refuse the
                        // item-scoped repair.
                        let mut splice_records: Vec<(usize, u32, u32)> = Vec::new();
                        // This step's fresh records (absolute, in
                        // recording order): the bridge and the deep
                        // surgery both re-derive the item through the
                        // memo and record what missed. Empty (nothing
                        // re-recorded, or unpaired sides) refuses the
                        // item-scoped repair.
                        let new_runs = std::mem::take(&mut parser.spine_records);
                        let mut new_leaves = std::mem::take(&mut parser.leaf_records);
                        if new_runs.len() == new_leaves.len() && !new_runs.is_empty() {
                            splice_records = new_runs
                                .iter()
                                .zip(new_leaves.iter())
                                .flat_map(|(run, (_, frames))| {
                                    run.3.iter().zip(frames.iter()).flat_map(
                                        move |(&(istart, _), items)| {
                                            items.iter().map(move |&(atom, ls, le)| {
                                                (atom as usize, istart + ls, istart + le)
                                            })
                                        },
                                    )
                                })
                                .collect();
                        }
                        if deep.is_none() {
                            // The level-0 bridge re-derived the item
                            // through the memo: the lists on the edit's
                            // path missed and were RE-RECORDED by this
                            // step's parser (the per-edit parser's tables
                            // start empty; the deep probe's and the
                            // bridge's records both describe the new
                            // input), the untouched subtrees hit and keep
                            // their runs as shifted. Dropping the table
                            // here left the next keystroke's walk with no
                            // candidate, so every later step took the
                            // bridge too (doc3: 133 of 200 steps).
                            if new_runs.len() != new_leaves.len() {
                                // Unpaired: refuse the table rather than
                                // trust either side of it.
                                self.spine_runs.clear();
                                self.leaf_stash.clear();
                            } else if !new_runs.is_empty() {
                                for (run, (_, frames)) in new_runs.iter().zip(new_leaves.iter_mut())
                                {
                                    for (&(istart, _), leaves) in
                                        run.3.iter().zip(frames.iter_mut())
                                    {
                                        for (_, ls, le) in leaves.iter_mut() {
                                            *ls = ls.saturating_sub(istart);
                                            *le = le.saturating_sub(istart);
                                        }
                                    }
                                }
                                // A list's start is its first iteration's
                                // start: the same list keeps it across the
                                // edit (the runs above the edit are already
                                // shifted), so a re-recorded list is
                                // matched with its stale run by start.
                                let mut starts: Vec<u32> = new_runs.iter().map(|r| r.1).collect();
                                starts.sort_unstable();
                                let mut runs =
                                    Vec::with_capacity(self.spine_runs.len() + new_runs.len());
                                let mut leaves = Vec::with_capacity(runs.capacity());
                                for (run, leaf) in
                                    self.spine_runs.drain(..).zip(self.leaf_stash.drain(..))
                                {
                                    let stale = starts.binary_search(&run.1).is_ok()
                                        && !is_this_list(&run.3);
                                    if !stale {
                                        runs.push(run);
                                        leaves.push(leaf);
                                    }
                                }
                                runs.extend(new_runs);
                                leaves.extend(new_leaves);
                                self.spine_runs = runs;
                                self.leaf_stash = leaves;
                                self.leaf_table_exact = false;
                            }
                            // Nothing re-recorded: the bridge touched no
                            // list (the item holds none) — the table stands.
                        }
                        __runs_us += __t.elapsed().as_micros();
                        __runs_n = self.spine_runs.len();
                        __runs_items = self.spine_runs.iter().map(|r| r.3.len()).sum();
                        path_data = Some(SpliceOutcome {
                            k,
                            bridge: bridge.clone().unwrap_or(AstNode::Nil),
                            tails,
                            deep,
                            fresh_tails,
                            records: splice_records,
                        });
                    }
                }
            }
        }

        let was_spliced = spliced.is_some() || path_data.is_some();
        // The item-scoped leaf-table repair, when a splice re-derived
        // the item and the table was exact on entry (no compaction
        // remapped the slots under it).
        let mut splice_repair: Option<SpliceRepair> = None;
        let result = if let Some(SpliceOutcome {
            k,
            bridge,
            tails,
            deep,
            fresh_tails,
            records,
        }) = path_data
        {
            // Consume the parser first so the arena borrow ends (the
            // v1 splice's discipline), then rebuild walking the path
            // in reverse.
            __probe_us = __p1.elapsed().as_micros();
            let plan = path_plan.as_ref().expect("path data implies a plan");
            let spine = spine_kept.as_ref().expect("path data implies a spine");
            let phase_t = std::time::Instant::now();
            self.read_marks = parser.read_marks.take();
            self.cache = parser.into_cache();
            self.spliced_parses += 1;
            // The deep surgery runs with the session arena back: the
            // deep list's items come from the previous tree, the
            // bridge rides in from the derivation probe.
            let mut deep_records: Vec<(usize, u32, u32)> = Vec::new();
            let mut deepest_root: Option<AstNode> = None;
            let bridge = match deep.as_ref() {
                Some(dp) => {
                    self.spliced_deep += 1;
                    let pt0 = std::time::Instant::now();
                    let (patched, deepest) = self.deep_patch(dp);
                    // The patched member may hang inside a memo-hit
                    // old list (the in-place set_array_slot target):
                    // phase 1 skips old containers, so the member's
                    // fresh subtree is an explicit walk root.
                    deepest_root = Some(deepest);
                    // The probe's fresh frame is the deep path's
                    // records (the parser records nothing for a
                    // watched-list probe): absolute by the item's
                    // refreshed start.
                    if let Some((item_idx, frame)) = &dp.fresh_leaves {
                        if let Some(&(istart, _)) = dp.new_run_items.get(*item_idx) {
                            deep_records = frame
                                .iter()
                                .map(|&(atom, ls, le)| (atom as usize, istart + ls, istart + le))
                                .collect();
                        }
                    }
                    if phases_level() == 2 && self.spliced_deep < 4 {
                        eprintln!(
                            "DEEP-PATCH ns {} (items_prev {} run_items {})",
                            pt0.elapsed().as_nanos(),
                            plan.items_prev.len(),
                            dp.new_run_items.len()
                        );
                    }
                    patched
                }
                None => bridge,
            };
            let mut suffix: Vec<AstNode> = Vec::new();
            if k < plan.items_prev.len() {
                suffix.push(bridge);
                // The items above the bridge: shifted deep copies of
                // the previous trees — no parsing, O(nodes).
                // The pool is pre-shifted (the arena shift above):
                // re-reference the handles instead of deep-restoring.
                for item in &plan.items_prev[k + 1..] {
                    suffix.push(item.clone());
                }
            }
            let mut all: Vec<AstNode> = plan.items_prev.iter().take(k).cloned().collect();
            all.extend(suffix);
            let (pool, len) = self.output_arena.store_tagged_array(":repetition", &all);
            let mut inner = AstNode::Array {
                pool_index: pool,
                length: len,
            };
            // leading_siblings was collected in path order; the
            // reverse walk consumes them back-to-front.
            let seq_count = plan.leading_siblings.len();
            let mut rev_seq = 0usize;
            for step in spine.path.iter().rev() {
                match step {
                    crate::portable::spine::SpineStep::Sequence { .. } => {
                        let before = &plan.leading_siblings[seq_count - 1 - rev_seq];
                        let after = &tails[rev_seq];
                        rev_seq += 1;
                        let mut children: Vec<AstNode> = before.to_vec();
                        children.push(inner);
                        children.extend(after.iter().cloned());
                        // Tagged, like the walker's sequence values —
                        // the tag rides slot 0.
                        let (p, l) = self.output_arena.store_tagged_array(":sequence", &children);
                        inner = AstNode::Array {
                            pool_index: p,
                            length: l,
                        };
                    }
                    crate::portable::spine::SpineStep::Named { name } => {
                        let (hp, hl) = self.output_arena.store_hash(&[(name, inner)]);
                        inner = AstNode::Hash {
                            pool_index: hp,
                            length: hl,
                        };
                    }
                    crate::portable::spine::SpineStep::Alternative { .. } => {}
                }
            }
            if phases_level() == 2 {
                eprintln!(
                    "SPLICE-PHASES cache+setup {}us total {}us",
                    phase_t.elapsed().as_micros(),
                    phase_t.elapsed().as_micros()
                );
            }
            // The item-scoped repair's inputs, assembled after the
            // rebuild: the walk root is the FINAL wrapper chain (`inner`
            // — rebuilt every splice, so its direct leaf members carry
            // fresh slots), which contains the patched containers, the
            // bridge and the re-parsed tails. The drop spans derive
            // inside the repair from the fresh leaves' extents.
            if table_exact_at_start && !(records.is_empty() && deep_records.is_empty()) {
                let mut repair_records = records;
                repair_records.extend(deep_records);
                // The patched deep container is an OLD pool slot
                // (patched in place): phase 1 would skip it, so it is
                // an explicit walk root beside the rebuilt wrappers.
                // (`bridge` itself is consumed into `suffix` above; the
                // k-th member of `all` is that same node.)
                let mut nodes = vec![inner.clone()];
                match deepest_root.take() {
                    Some(deepest) => nodes.push(deepest),
                    None if k < all.len() => nodes.push(all[k].clone()),
                    None => {}
                }
                nodes.extend(fresh_tails.iter().map(|(_, _, n)| n.clone()));
                splice_repair = Some(SpliceRepair {
                    nodes,
                    records: repair_records,
                    pool_before: pool_at_step,
                });
            } else if fastpath_diag() {
                eprintln!(
                    "FP-NO-ASSEMBLE exact-at-start={} records={} deep-records={}",
                    table_exact_at_start,
                    records.len(),
                    deep_records.len()
                );
            }
            // The region shape of this splice (fast-path diagnostics):
            // what an item-scoped leaf-table repair would have to walk
            // (the fresh bridge + the tails) versus what survives by
            // slot identity (the prefix, the shifted suffix items).
            if fastpath_diag() {
                let region = |node: &AstNode| -> (usize, u32, u32) {
                    let mut ls: Vec<(u32, u32, u32)> = Vec::new();
                    leaf_slots_of(&self.output_arena, node, &mut ls);
                    let (mut lo, mut hi) = (u32::MAX, 0u32);
                    for &(_, o, l) in &ls {
                        lo = lo.min(o);
                        hi = hi.max(o + l);
                    }
                    (ls.len(), lo, hi)
                };
                let mut prefix_n = 0usize;
                for item in plan.items_prev.iter().take(k) {
                    prefix_n += region(item).0;
                }
                let (old_n, old_lo, old_hi) = if k < plan.items_prev.len() {
                    region(&plan.items_prev[k])
                } else {
                    (0, 0, 0)
                };
                let (bridge_n, bridge_lo, bridge_hi) = if k < all.len() {
                    region(&all[k])
                } else {
                    (0, 0, 0)
                };
                let mut suffix_n = 0usize;
                for item in all.iter().skip(k + 1) {
                    suffix_n += region(item).0;
                }
                let mut tail_sizes: Vec<usize> = Vec::new();
                let mut tail_n = 0usize;
                for atoms in tails.iter() {
                    for a in atoms {
                        let (n, _, _) = region(a);
                        tail_sizes.push(n);
                        tail_n += n;
                    }
                }
                let tail_head: Vec<String> =
                    tail_sizes.iter().take(8).map(|n| n.to_string()).collect();
                eprintln!(
                    "FP-REGION k={k}/{} prefix_n={prefix_n} old_k=({old_n},{old_lo}..{old_hi}) bridge=({bridge_n},{bridge_lo}..{bridge_hi}) suffix_n={suffix_n} tail_n={tail_n} tails={}",
                    plan.items_prev.len(),
                    tail_head.join(",")
                );
            }
            Ok(inner)
        } else {
            match spliced {
                Some((tag_str, items)) => {
                    // Consume the parser FIRST so the arena borrow ends,
                    // then rebuild the root from grafted + new items.
                    self.read_marks = parser.read_marks.take();
                    self.cache = parser.into_cache();
                    self.spliced_parses += 1;
                    // The suffix items were re-parsed and no bound
                    // moves here: every frame from the edit on is stale.
                    edit_recorded_items(
                        &mut self.spine_runs,
                        &mut self.leaf_stash,
                        cutoff,
                        usize::MAX,
                        None,
                        |_| {},
                    );
                    let (pool_idx, len) = self.output_arena.store_tagged_array(tag_str, &items);
                    let array = AstNode::Array {
                        pool_index: pool_idx,
                        length: len,
                    };
                    match root_name.as_deref() {
                        Some(name) => {
                            let (hp, hl) = self.output_arena.store_hash(&[(name, array)]);
                            Ok(AstNode::Hash {
                                pool_index: hp,
                                length: hl,
                            })
                        }
                        None => Ok(array),
                    }
                }
                None => {
                    let r = parser.parse();
                    self.last_spine_trace = std::mem::take(&mut parser.spine_trace);
                    // The fallback leaves a VALID chain: the drain here
                    // is all memo hits (the full parse just cached
                    // every body-atom entry — 540 on doc3), so the
                    // next keystroke splices instead of re-draining
                    // cold. A cold drain after the clear cost a full
                    // re-parse and doubled every fallback.
                    self.spine_runs = std::mem::take(&mut parser.spine_records);
                    self.leaf_stash = std::mem::take(&mut parser.leaf_records);
                    // Both drains pushed under one guard, so the runs
                    // pair by index; anything else leaves the channel
                    // empty (every lookup misses — the deep probe).
                    if self.leaf_stash.len() != self.spine_runs.len() {
                        self.leaf_stash.clear();
                    }
                    // Relative to the item start: the gate's shifts
                    // move item bounds above the edit, never these.
                    for (run, (_, frames)) in self.spine_runs.iter().zip(self.leaf_stash.iter_mut())
                    {
                        for (&(istart, _), leaves) in run.3.iter().zip(frames.iter_mut()) {
                            for (_, ls, le) in leaves.iter_mut() {
                                *ls = ls.saturating_sub(istart);
                                *le = le.saturating_sub(istart);
                            }
                        }
                    }
                    let spine_owned = spine_kept
                        .is_none()
                        .then(|| self.spine_first.clone())
                        .flatten();
                    if let Some(spine) = spine_kept.as_ref().or(spine_owned.as_ref()) {
                        let body = spine.body;
                        let want = path_plan.as_ref().map(|p| p.items_prev.len()).unwrap_or(0);
                        // Pair to the tree walk FIRST (the path's
                        // node carries one item per iteration — a
                        // count match is the identity), then any
                        // top-level run. The run must also span to
                        // the input's end: recorded runs include
                        // failed backtrack attempts, whose chains
                        // stop mid-document.
                        let input_len = input.len();
                        let spans_to_end = |items: &[(u32, u32)]| {
                            items
                                .last()
                                .is_some_and(|b| (b.1 as i64 - input_len as i64).abs() <= 64)
                        };
                        // The successful interpretation consumes the
                        // most: among count-matching candidates the
                        // LONGEST chain wins (failed backtrack
                        // attempts record first, shorter).
                        let pick = self
                            .spine_runs
                            .iter()
                            .filter(|(b, _, _, items)| {
                                *b == body && want > 1 && items.len() == want && spans_to_end(items)
                            })
                            .max_by_key(|(_, _, depth, items)| {
                                (
                                    usize::from(*depth == 1),
                                    items.last().map(|b| b.1).unwrap_or(0),
                                )
                            });
                        match pick {
                            Some((_, _, _, items)) => self.path_chain = items.clone(),
                            None => self.path_chain.clear(),
                        }
                    } else {
                        self.path_chain.clear();
                    }
                    if phases_level() == 2 {
                        // Inline the stats: the method reads the arena,
                        // which the parser still holds.
                        let (mut items, mut leaves, mut contained) = (0usize, 0usize, true);
                        for (run, (_, frames)) in self.spine_runs.iter().zip(self.leaf_stash.iter())
                        {
                            for (&(istart, iend), f) in run.3.iter().zip(frames.iter()) {
                                let ilen = iend.saturating_sub(istart);
                                items += usize::from(!f.is_empty());
                                leaves += f.len();
                                contained &= f
                                    .iter()
                                    .all(|&(_, ls, le)| ls <= ilen && le <= ilen && le >= ls);
                            }
                        }
                        eprintln!(
                            "LEAF-SEED bodies={} first={:?} stash={} runs={} items={items} leaves={leaves} contained={contained}",
                            self.spine_bodies.len(),
                            self.spine_first.as_ref().map(|sp| (sp.body, sp.path.len())),
                            self.leaf_stash.len(),
                            self.spine_runs.len(),
                        );
                    }
                    self.read_marks = parser.read_marks.take();
                    self.cache = parser.into_cache();
                    r
                }
            }
        };
        let post_parse = self.cache.len();
        // The pool's growth per edit (an EMA), the rate the compaction
        // budget is tuned against; a compaction resets the baseline.
        {
            let (a, h) = self.output_arena.pool_lens();
            let now_len = a + h;
            if !fresh && self.pool_last_len > 0 && now_len >= self.pool_last_len {
                let delta = (now_len - self.pool_last_len) as f64;
                self.pool_growth_per_edit = if self.pool_growth_per_edit == 0.0 {
                    delta
                } else {
                    0.8 * self.pool_growth_per_edit + 0.2 * delta
                };
            }
            self.pool_last_len = now_len;
        }

        // Retention keeps every success fully before the edit cutoff:
        // the arena is persistent, so pool-backed container entries
        // need no adoption (an identity "adopt" just marks them
        // retained-persistent, which exempts them from
        // arena-generation checks while the node indices stay here in
        // the output arena). Failures stay never-retained, exactly
        // like the snapshot tier.
        // The repetition-body item boundaries for the NEXT splice plan
        // come straight from the root repetition's trace (full parses)
        // or from the grafted prefix plus the suffix bounds (splices):
        // the memo cache cannot serve this, because outcomes spanning
        // a trivia drain are never stored, so its body-entry set
        // silently thins out as the document grows (rs#258).
        if was_spliced {
            let mut next_chain: Vec<(u32, u32)> = chain.iter().take(splice_k).cloned().collect();
            next_chain.append(&mut self.last_spine_trace);
            self.body_chain = next_chain;
        } else if spine_body.is_some() {
            self.body_chain = std::mem::take(&mut self.last_spine_trace);
        }
        let suffix_floor = self.applied_suffix_floor;
        let __rt = std::time::Instant::now();
        let __mid_us = __p1.elapsed().as_micros(); // probe print -> retain start: the patch/assembly/cache slice
                                                   // The one old entry the tail retention cannot skip: the
                                                   // root-at-start tree's match boundary is the old input length,
                                                   // which an input-length change invalidates. O(1) removal with
                                                   // immediate hole repair, in both key flavors.
        if input_len_changed {
            self.cache.remove_entry_key(0, root_atom, false);
            self.cache.remove_entry_key(0, root_atom, true);
        }
        self.cache.retain_output_adopt(
            |entry| {
                let entry_end = entry.end_pos as usize;
                let is_root_at_start = entry.pos == 0 && entry.atom_id == root_atom;
                let below =
                    entry.success && entry_end < cutoff && !(input_len_changed && is_root_at_start);
                // Fresh suffix entries the parse just inserted sit
                // above the edit in the NEW coordinates — they are as
                // valid as the below-window ones, and dropping them
                // re-collapsed the window every keystroke (the doc3
                // reused-0 tail of rs#542's slice-1 measurement).
                let above = entry.success && entry.pos as usize >= suffix_floor;
                below || above
            },
            |node| node.clone(),
        );
        // The capacity-wide maintenance (the adopt remap + hole repair,
        // plus the suffix shift's slot rebuilds) scales with the
        // SESSION-START table; shrink to the survivors so every later
        // keystroke's maintenance is O(window), not O(2M slots) — the
        // rs#464 late-band floor, now on the retained tier too.
        __retain_us = __rt.elapsed().as_micros();
        let __st = std::time::Instant::now();
        self.cache.shrink_to_entries();
        __shrink_us = __st.elapsed().as_micros();
        self.dirty_tracker.clear();

        if let Ok(ast) = &result {
            self.last_root = Some(ast.clone());
            // A budget reset replaced the arena cold: its container
            // records start again with this tree.
            if !self.output_arena.containers_tracked() {
                self.track_containers(ast);
            }
            // An incumbent step that produced a tree re-seeds the table
            // from it (leaves may have been added, removed or moved to
            // new slots). The fast-path step returns before this and
            // maintains its one row instead. The item-scoped repair
            // covers the plain splice: the regions it re-derived drop
            // and re-pair, everything else keeps its row. Anything else
            // (compaction remapped the slots, the deep surgery, nothing
            // re-recorded) still takes the whole-tree re-seed.
            if self.token_fastpath {
                let __rp = std::time::Instant::now();
                let repaired = match splice_repair.as_ref() {
                    Some(r) if table_exact_at_start => self.repair_leaf_table_region(r),
                    _ => false,
                };
                __repair_us = __rp.elapsed().as_micros();
                __repair_kind = if repaired { 1 } else { 2 };
                if !repaired {
                    self.reseed_leaf_table(ast);
                }
            }
        }
        // The L2 step-assembly instrument: the wire's own reach. The
        // patch/assembly/cache slice = the probe phase's end minus the
        // retention's start; the assembly slice = the total minus every
        // named phase (the floor the L2 diets attack).
        let __total_us = __p0.elapsed().as_micros();
        if phases_level() == 1 && !fresh {
            let __patch_assembly = __mid_us.saturating_sub(__probe_us);
            let __named =
                __invalidate_us + __probe_us + __patch_assembly + __retain_us + __shrink_us;
            let __assembly = __total_us.saturating_sub(__named);
            eprintln!(
                "STEP-TIMELINE total {}us invalidate {}us (guard {} cutoff {} prune {} compact {} shift {} fcompact {}) probe {}us (pre {} nav {} new {} split {} walk {} (steps {:.1} cont {:.1} cand {:.1}) cand {} deep {} token {} bridge {} tails {} v1 {} runs {} bounds {}) patch+assembly {}us retain {}us shrink {}us table-exit {}us({}) unnamed {}us | cache cap {} len {} frame {} | items {} runs n {} items {}",
                __total_us, __invalidate_us,
                __guard_us, __cutoff_us, __prune_us, __compact_us, __shift_us, __frame_compact_us,
                __probe_us, __pre_us, __nav_us, __new_us, __split_us, __walk_us, __wl_steps_ns as f64 / 1000.0, __wl_cont_ns as f64 / 1000.0, __wl_cand_ns as f64 / 1000.0, __cand_us, __deep_us, __token_us, __bridge_us, __tails_us, __v1_suffix_us, __runs_us, __bounds_us,
                __patch_assembly, __retain_us, __shrink_us, __repair_us, __repair_kind, __assembly,
                self.cache.geometry().0,
                self.cache.len(),
                self.cache.frame_edits(),
                __items_n,
                __runs_n,
                __runs_items
            );
        }
        (result, before, post_parse)
    }

    /// Retained variant of [`Self::finish_parse`].
    fn finish_retained(&mut self, input: &str) -> Result<IncrementalResult, ParseError> {
        let (result, _retained_before, post_parse) = self.retained_parse(input, false);
        Ok(IncrementalResult {
            ast: result?,
            reused_cache_entries: self.cache.len(),
            invalidated_cache_entries: post_parse - self.cache.len(),
        })
    }

    /// Execute the nested-run surgery: at the deepest level, splice the
    /// patched item into its list (below clones | the item | shifted
    /// above) and reassemble the containers up to that level's item;
    /// the enclosing level then takes that item as its patched item, and
    /// so on up to the level-0 item. Every level's run takes its
    /// straddling item's new end; the deepest run also takes its derived
    /// bounds and the item's fresh leaf run.
    fn deep_patch(&mut self, dp: &DeepPatch) -> (AstNode, AstNode) {
        self.deep_levels = dp.levels.len();
        if std::env::var("PARG_DEEP_DUMP").is_ok() {
            for (li, level) in dp.levels.iter().enumerate() {
                eprintln!(
                    "DEEP-LEVEL {li} list {:?} item_idx {} steps {} containers {:?} run {} of {}",
                    level.list,
                    level.item_idx,
                    level.steps.len(),
                    level
                        .containers
                        .iter()
                        .map(|(si, n)| (*si, n.clone()))
                        .collect::<Vec<_>>(),
                    level.run_idx,
                    self.spine_runs.len()
                );
            }
        }
        let patched_deepest = match &dp.token {
            // One leaf substituted in the confirmed item tree; cannot
            // miss — the detection counted the leaf on this very tree.
            Some(tp) => {
                self.spliced_token += 1;
                if tp.old_spans.len() != 1 {
                    self.spliced_run += 1;
                }
                substitute_leaves(
                    &mut self.output_arena,
                    &tp.item,
                    &tp.old_spans,
                    &tp.new_leaves,
                )
                .expect("the token spans were read off this very item tree")
            }
            None => dp.bridge_node.clone(),
        };
        let mut patched = patched_deepest.clone();
        for level in dp.levels.iter().rev() {
            patched = self.splice_into_level(level, patched);
        }
        // The edited deep run takes its freshly derived items (the
        // gate's wide shift already moved every OTHER run).
        if dp.run_idx < self.spine_runs.len() {
            self.spine_runs[dp.run_idx].3 = dp.new_run_items.clone();
        }
        if let Some((item_idx, frame)) = &dp.fresh_leaves {
            if let Some((_, frames)) = self.leaf_stash.get_mut(dp.run_idx) {
                if let Some(slot) = frames.get_mut(*item_idx) {
                    *slot = frame.clone();
                }
            }
        }
        (patched, patched_deepest)
    }

    /// One nesting level of the surgery: the list's item `item_idx`
    /// becomes `patched`, and the containers from the level's item down
    /// to the list are rebuilt around the new list.
    fn splice_into_level(&mut self, level: &DeepLevel, patched: AstNode) -> AstNode {
        // In place when the item changes hands inside the list: the
        // previous tree's spine is exclusively owned after an edit inside
        // it (every memo entry whose node is a spine container spans the
        // edit and is killed by it), so the ONE slot is overwritten and
        // every container above keeps its handle — its child handle did
        // not change. The upper levels then receive the same handle they
        // already hold, and their writes are no-ops: the whole patch is
        // one slot write, where the rebuilding path copied every list on
        // the spine. A list that must grow (an item appended past the
        // end) still rebuilds.
        if let AstNode::Array { pool_index, length } = &level.list {
            let items = *length as usize - 1;
            if level.item_idx < items {
                self.output_arena
                    .set_array_slot(*pool_index as usize + 1 + level.item_idx, patched);
                let mut top = level.list.clone();
                for (si, prev_node) in level.containers.iter().rev() {
                    match &level.steps[*si] {
                        crate::portable::spine::SpineStep::Named { .. } => {
                            top = prev_node.clone();
                        }
                        crate::portable::spine::SpineStep::Sequence { .. } => {
                            if matches!(prev_node, AstNode::Array { .. }) {
                                top = prev_node.clone();
                            }
                        }
                        crate::portable::spine::SpineStep::Alternative { .. } => {}
                    }
                }
                if let Some(item) = self
                    .spine_runs
                    .get_mut(level.run_idx)
                    .and_then(|run| run.3.get_mut(level.item_idx))
                {
                    item.1 = level.item_end_new as u32;
                }
                return top;
            }
        }
        // get_array slots include the tag at slot 0 — the items are
        // slots 1..; store_tagged_array adds its own tag back.
        let prev_items: Vec<AstNode> = match &level.list {
            AstNode::Array { pool_index, length } => self
                .output_arena
                .get_array(*pool_index as usize, *length as usize)
                .into_iter()
                .skip(1)
                .collect(),
            _ => Vec::new(),
        };
        let k = level.item_idx.min(prev_items.len());
        let mut deep_items: Vec<AstNode> = prev_items[..k].to_vec();
        deep_items.push(patched);
        // The pool is pre-shifted: re-reference the handles.
        for item in &prev_items[k + 1..] {
            deep_items.push(item.clone());
        }
        let (pl, ln) = self
            .output_arena
            .store_tagged_array(":repetition", &deep_items);
        let mut inner = AstNode::Array {
            pool_index: pl,
            length: ln,
        };
        for (si, prev_node) in level.containers.iter().rev() {
            match &level.steps[*si] {
                crate::portable::spine::SpineStep::Named { name } => {
                    let (hp, hl) = self.output_arena.store_hash(&[(name.as_str(), inner)]);
                    inner = AstNode::Hash {
                        pool_index: hp,
                        length: hl,
                    };
                }
                crate::portable::spine::SpineStep::Sequence { index, .. } => {
                    if let AstNode::Array { pool_index, length } = prev_node {
                        // Slots include the tag — the atoms are
                        // slots 1..; the grammar's atom `index` sits
                        // at atom-position `index` in the tag-less
                        // list.
                        let children: Vec<AstNode> = self
                            .output_arena
                            .get_array(*pool_index as usize, *length as usize)
                            .into_iter()
                            .skip(1)
                            .collect();
                        let mut rebuilt: Vec<AstNode> = Vec::with_capacity(children.len());
                        for (jc, ch) in children.iter().enumerate() {
                            // The pool is pre-shifted: re-reference.
                            rebuilt.push(if jc == *index {
                                inner.clone()
                            } else {
                                ch.clone()
                            });
                        }
                        let (pl2, ln2) =
                            self.output_arena.store_tagged_array(":sequence", &rebuilt);
                        inner = AstNode::Array {
                            pool_index: pl2,
                            length: ln2,
                        };
                    }
                }
                crate::portable::spine::SpineStep::Alternative { .. } => {}
            }
        }
        // This level's run: the straddling item's new end (the gate
        // shifts only items wholly above the edit).
        if let Some(item) = self
            .spine_runs
            .get_mut(level.run_idx)
            .and_then(|run| run.3.get_mut(level.item_idx))
        {
            item.1 = level.item_end_new as u32;
        }
        inner
    }

    /// Number of retained parses rebuilt via the splice path.
    #[inline]
    pub fn spliced_parses(&self) -> usize {
        self.spliced_parses
    }

    /// Number of retained parses rebuilt via the nested-run surgery.
    #[inline]
    pub fn spliced_deep(&self) -> usize {
        self.spliced_deep
    }

    /// Get cache statistics
    #[inline]
    pub fn cache_stats(&self) -> (u64, u64, f64) {
        self.cache.stats()
    }

    /// Get the number of dirty regions
    #[inline]
    pub fn dirty_region_count(&self) -> usize {
        self.dirty_tracker.regions().len()
    }

    /// Clear all cached state
    pub fn clear(&mut self) {
        self.cache.clear();
        self.deferred_frame_edits.clear();
        self.leaf_table_exact = false;
        self.snapshot_arena = AstArena::new();
        self.output_arena = AstArena::new();
        self.last_root = None;
        self.body_chain.clear();
        self.path_chain.clear();
        self.spliced_parses = 0;
        self.dirty_tracker.clear();
        self.prev_input_len = 0;
    }
}

/// Earliest dirty-region start, or `usize::MAX` when nothing is
/// dirty: the retention cutoff every retained entry must end before.
fn earliest_dirty_offset(tracker: &DirtyRegionTracker) -> usize {
    tracker
        .regions()
        .iter()
        .map(|r| r.start)
        .min()
        .unwrap_or(usize::MAX)
}

/// Result of an incremental parse
#[derive(Debug)]
pub struct IncrementalResult {
    /// The parsed AST
    pub ast: AstNode,

    /// Number of cache entries that were reused
    pub reused_cache_entries: usize,

    /// Number of cache entries that were invalidated
    pub invalidated_cache_entries: usize,
}

impl IncrementalResult {
    /// Get the efficiency ratio (0.0 = 0% reused, 1.0 = 100% reused)
    #[inline]
    pub fn efficiency(&self) -> f64 {
        let total = self.reused_cache_entries + self.invalidated_cache_entries;
        if total == 0 {
            0.0
        } else {
            self.reused_cache_entries as f64 / total as f64
        }
    }
}

#[cfg(test)]
mod splice_probe {
    use super::*;

    /// Does the walker's cache carry body-atom entries after a full
    /// parse of the json artifact? (The splice seed's cost depends on
    /// it: hits = ms, misses = a full re-parse.)
    #[test]
    fn probe_body_entries_after_full_parse() {
        let Ok(dir) = std::env::var("PARSANOL_PROBE_DIR") else {
            return;
        };
        let artifact_text =
            std::fs::read_to_string(format!("{dir}/json-artifact.json")).expect("artifact");
        let artifact = crate::parg::PargArtifact::from_json(&artifact_text).expect("loads");
        let grammar = artifact.grammar("main").expect("decodes");
        let input = std::fs::read_to_string(format!("{dir}/corpora/json/doc3.json")).expect("doc");
        let mut arena = AstArena::for_input(input.len());
        arena.set_input(input.clone());
        let mut parser = crate::portable::parser::PortableParser::new(&grammar, &input, &mut arena);
        let _ = parser.parse();
        let cache = parser.into_cache();
        let all: Vec<&crate::portable::cache::CacheEntry> = cache.entries().collect();
        let max_atom = all.iter().map(|e| e.atom_id).max().unwrap_or(0);
        println!(
            "PROBE: entries={} max_atom={max_atom} atoms={} successes={}",
            all.len(),
            grammar.atoms.len(),
            all.iter().filter(|e| e.success).count()
        );
        let spine = crate::portable::spine::discover_spine(&grammar).expect("spine");
        let count = all
            .iter()
            .filter(|e| e.success && e.atom_id as usize == spine.body)
            .count();
        println!("PROBE: body={} body_entries={count}", spine.body);
        for idx in 95..grammar.atoms.len().min(115) {
            println!(
                "PROBE: atom {idx} = {:?}",
                grammar
                    .get_atom(idx)
                    .map(|a| format!("{a:?}").chars().take(60).collect::<String>())
            );
        }
    }

    #[test]
    fn probe_placeholder() {}
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_edit_creation() {
        let insert = Edit::insert(5, 3);
        assert_eq!(insert.offset, 5);
        assert_eq!(insert.old_length, 0);
        assert_eq!(insert.new_length, 3);
        assert_eq!(insert.delta(), 3);

        let delete = Edit::delete(5, 3);
        assert_eq!(delete.old_length, 3);
        assert_eq!(delete.new_length, 0);
        assert_eq!(delete.delta(), -3);

        let replace = Edit::replace(5, 3, 4);
        assert_eq!(replace.old_length, 3);
        assert_eq!(replace.new_length, 4);
        assert_eq!(replace.delta(), 1);
    }

    #[test]
    fn test_edit_position_translation() {
        // Insert at position 5, length 3
        // Old: positions 0-9, New: positions 0-12 (inserted 3 chars at pos 5)
        let edit = Edit::insert(5, 3);

        assert_eq!(edit.translate_position(0), 0); // Before edit: unchanged
        assert_eq!(edit.translate_position(4), 4); // Before edit: unchanged
        assert_eq!(edit.translate_position(5), 5); // At edit start: unchanged
        assert_eq!(edit.translate_position(6), 9); // After edit: shifted by delta
        assert_eq!(edit.translate_position(10), 13); // After edit: shifted by delta

        // Delete at position 5, length 3
        // Old: positions 0-9, New: positions 0-6 (deleted 3 chars at pos 5-7)
        let edit = Edit::delete(5, 3);

        assert_eq!(edit.translate_position(0), 0); // Before edit: unchanged
        assert_eq!(edit.translate_position(4), 4); // Before edit: unchanged
        assert_eq!(edit.translate_position(5), 5); // At edit start: maps to new position 5
        assert_eq!(edit.translate_position(6), 5); // Inside deleted: maps to position 5
        assert_eq!(edit.translate_position(7), 5); // Inside deleted: maps to position 5
        assert_eq!(edit.translate_position(8), 5); // At end of deleted: maps to position 5
        assert_eq!(edit.translate_position(9), 6); // After edit: shifted by delta
        assert_eq!(edit.translate_position(10), 7); // After edit: shifted by delta
    }

    #[test]
    fn test_dirty_region_tracker() {
        let mut tracker = DirtyRegionTracker::new();

        // Mark first region
        tracker.mark_dirty(DirtyRegion::new(5, 10));
        assert!(tracker.is_dirty(5));
        assert!(tracker.is_dirty(7));
        assert!(!tracker.is_dirty(4));
        assert!(!tracker.is_dirty(10));

        // Mark overlapping region (should merge)
        tracker.mark_dirty(DirtyRegion::new(8, 15));
        assert_eq!(tracker.regions().len(), 1);
        assert_eq!(tracker.regions()[0].start, 5);
        assert_eq!(tracker.regions()[0].end, 15);

        // Mark non-overlapping region
        tracker.mark_dirty(DirtyRegion::new(20, 25));
        assert_eq!(tracker.regions().len(), 2);
    }

    #[test]
    fn test_dirty_region_merge() {
        let mut tracker = DirtyRegionTracker::new();

        // Two adjacent regions should merge
        tracker.mark_dirty(DirtyRegion::new(5, 10));
        tracker.mark_dirty(DirtyRegion::new(10, 15));

        assert_eq!(tracker.regions().len(), 1);
        assert_eq!(tracker.regions()[0].start, 5);
        assert_eq!(tracker.regions()[0].end, 15);
    }

    #[test]
    fn test_dirty_region_range_check() {
        let tracker = DirtyRegionTracker::new();
        let mut t = tracker;

        t.mark_dirty(DirtyRegion::new(10, 20));

        // Non-overlapping
        assert!(!t.is_range_dirty(0, 5));
        assert!(!t.is_range_dirty(25, 30));

        // Overlapping
        assert!(t.is_range_dirty(5, 15));
        assert!(t.is_range_dirty(15, 25));
        assert!(t.is_range_dirty(0, 30));
    }

    #[test]
    fn test_incremental_result_efficiency() {
        let result = IncrementalResult {
            ast: AstNode::Nil,
            reused_cache_entries: 80,
            invalidated_cache_entries: 20,
        };

        assert!((result.efficiency() - 0.8).abs() < 0.01);
    }

    #[test]
    fn test_edit_old_range() {
        // Insert at position 5, length 3 (old_length = 0)
        let insert = Edit::insert(5, 3);
        let range = insert.old_range();
        assert_eq!(range, 5..5); // Empty range for insert

        // Delete at position 5, length 3
        let delete = Edit::delete(5, 3);
        let range = delete.old_range();
        assert_eq!(range, 5..8);

        // Replace "hello" (5 chars) with "hi" (2 chars) at position 10
        let replace = Edit::replace(10, 5, 2);
        let range = replace.old_range();
        assert_eq!(range, 10..15);
    }

    // The P2 invariant specs (PLAN-2027 program 2, the specs-first
    // step): the incremental re-parse must equal the cold parse of the
    // edited source, end to end through the real cache -- a cache
    // entry spanning the edit's cutoff can never serve a stale prefix,
    // and the retained-suffix shift keeps the tree byte-identical.

    const DOC_GRAMMAR: &str = r#"{"atoms":[{"Re":{"pattern":"[a-c]"}},{"Named":{"name":"item","atom":0}},{"Repetition":{"atom":1,"min":1,"max":null,"tag":"Repetition"}},{"Named":{"name":"doc","atom":2}},{"Str":{"pattern":"z"}},{"Sequence":{"atoms":[3,4]}},{"Entity":{"atom":5}},{"Named":{"name":"root","atom":6}}],"root":7}"#;

    fn cold_tree(grammar_json: &str, input: &str) -> String {
        let g = crate::portable::Grammar::from_json(grammar_json).unwrap();
        let mut arena = crate::portable::AstArena::for_input(input.len());
        arena.set_input(input.to_string());
        let mut p = crate::portable::PortableParser::new(&g, input, &mut arena);
        let ast = p.parse().expect("cold parse succeeds");
        format!("{ast:?}")
    }

    #[test]
    fn the_edit_sequence_incremental_tree_equals_the_cold_tree() {
        let g = crate::portable::Grammar::from_json(DOC_GRAMMAR).unwrap();
        let mut ip = IncrementalParser::new(&g);
        let input = "abcz";
        let mut arena = crate::portable::AstArena::for_input(64);
        arena.set_input(input.to_string());
        let _ = ip.parse(input, &mut arena).expect("first parse");

        // Each edit's cutoff sits inside the retained run, so the
        // strict-cutoff rule governs what the cache may serve; the
        // incremental tree must equal the cold parse of the edited
        // source every time. The sequence covers a mid-run replace, an
        // insertion, a head delete (the suffix shift), and a replace
        // after the shift.
        let sequence: Vec<(&str, crate::portable::incremental::Edit)> = vec![
            ("accz", crate::portable::incremental::Edit::replace(1, 1, 1)),
            ("abccz", crate::portable::incremental::Edit::insert(1, 1)),
            ("bccz", crate::portable::incremental::Edit::delete(0, 1)),
            ("bacz", crate::portable::incremental::Edit::replace(1, 1, 1)),
        ];
        for (next, edit) in sequence {
            let mut fresh = crate::portable::AstArena::for_input(next.len() + 16);
            fresh.set_input(next.to_string());
            let result = ip
                .parse_with_edit(next, &mut fresh, edit)
                .expect("incremental re-parse");
            assert_eq!(
                format!("{:?}", result.ast),
                cold_tree(DOC_GRAMMAR, next),
                "the incremental tree diverged from the cold parse for {next}"
            );
        }
    }

    #[test]
    fn test_edit_affects_position() {
        // Edit at position 5, length 3
        let edit = Edit::replace(5, 3, 4);

        // Positions before edit are not affected
        assert!(!edit.affects_position(0));
        assert!(!edit.affects_position(4));

        // Positions at or after edit offset are affected
        assert!(edit.affects_position(5));
        assert!(edit.affects_position(6));
        assert!(edit.affects_position(8));
        assert!(edit.affects_position(100));

        // Delete edit
        let delete = Edit::delete(10, 5);
        assert!(!delete.affects_position(9));
        assert!(delete.affects_position(10));
        assert!(delete.affects_position(15));
        assert!(delete.affects_position(100));
    }
}

#[cfg(test)]
mod edit_sequence_tests {
    use super::*;
    use crate::portable::arena::AstArena;
    use crate::portable::grammar::{Atom, Grammar};
    use crate::portable::parser::PortableParser;

    /// Line-based "key=value" grammar: repetition of
    /// seq(key, "=", value, newline).
    fn kv_grammar() -> Grammar {
        let mut g = Grammar::new();
        let key = g.add_atom(Atom::Re {
            pattern: "[a-z][a-z0-9]*".to_string(),
        });
        let val = g.add_atom(Atom::Re {
            pattern: "[0-9]+".to_string(),
        });
        let eq = g.add_atom(Atom::Str {
            pattern: "=".to_string(),
        });
        let nl = g.add_atom(Atom::Str {
            pattern: "\n".to_string(),
        });
        let pair = g.add_atom(Atom::Sequence {
            atoms: vec![key, eq, val, nl],
        });
        let root = g.add_atom(Atom::Repetition {
            atom: pair,
            min: 0,
            max: None,
            tag: crate::portable::grammar::RepetitionTag::Repetition,
        });
        g.root = root;
        g
    }

    fn doc(lines: usize) -> String {
        (0..lines)
            .map(|i| format!("key{}={}\n", i, i * 7))
            .collect()
    }

    /// Stage 4a's invariant: with the fast-path state on, the leaf table
    /// names exactly the tree's live leaves -- after the seed, after a
    /// spliced step (re-seeded), and through the lazy consult.
    #[test]
    fn the_leaf_table_names_exactly_the_trees_live_leaves() {
        let grammar = kv_grammar();
        let mut input = doc(40);
        let mut inc = IncrementalParser::owned(grammar.clone());
        inc.set_token_fastpath(true);
        inc.parse_retained(&input).expect("initial parse");
        assert!(inc.token_fastpath_ok(), "the kv grammar is context-free");

        let mut seed: u64 = 0x94D049BB133111EB;
        let mut next = move || {
            seed = seed
                .wrapping_mul(6364136223846793005)
                .wrapping_add(1442695040888963407);
            (seed >> 33) as usize
        };
        let expected = |inc: &IncrementalParser| {
            let root = inc.last_root.clone().expect("a tree");
            let mut leaves = Vec::new();
            leaf_slots_of(inc.retained_arena(), &root, &mut leaves);
            leaves.sort_unstable_by_key(|&(slot, offset, _)| (offset, slot));
            leaves
        };
        for step in 0..20 {
            let line = next() % input.lines().count().max(1);
            let offset = input
                .lines()
                .take(line)
                .map(|l| l.len() + 1)
                .sum::<usize>()
                .min(input.len());
            let text = format!("key{}={}\n", step, step * 3);
            input.insert_str(offset, &text);
            inc.parse_with_edit_retained(&input, Edit::insert(offset, text.len()))
                .expect("step parse");

            let table_rows: Vec<(u32, u32, u32)> = inc
                .leaf_table()
                .effective_rows()
                .iter()
                .map(|row| (row.slot, row.offset, row.length))
                .collect();
            let want: Vec<(u32, u32, u32)> = expected(&inc);
            assert_eq!(table_rows.len(), want.len(), "row count at step {step}");
            let mut sorted_table = table_rows.clone();
            sorted_table.sort_unstable_by_key(|&(slot, offset, _)| (offset, slot));
            assert_eq!(
                sorted_table, want,
                "the table is the tree's leaves at step {step}"
            );

            // Every row answers for its own span.
            for &(slot, offset, length) in &table_rows {
                let row = inc
                    .leaf_table()
                    .effective_row_at(offset)
                    .expect("its own row");
                assert_eq!((row.slot, row.offset, row.length), (slot, offset, length));
                if length > 1 {
                    assert_eq!(
                        inc.leaf_table()
                            .effective_row_at(offset + length - 1)
                            .map(|r| r.slot),
                        Some(slot)
                    );
                }
            }
        }

        // The kv grammar's leaves: the literals ("=", "\n") are rigid
        // (Lit); the key/value regexes are general, so Unsafe.
        let rigid = inc
            .leaf_table()
            .effective_rows()
            .iter()
            .filter(|r| r.cert.is_rigid())
            .count();
        let unsafe_rows = inc.leaf_table().effective_rows().len() - rigid;
        assert!(
            rigid > 0,
            "the literal leaves pair with a certified producer"
        );
        assert!(unsafe_rows > 0, "the general-regex leaves refuse");
        assert!(!inc.leaf_table().all_certified());

        // The lazy consult: a table marked stale re-seeds to the same.
        let before: Vec<(u32, u32, u32)> = inc
            .leaf_table()
            .effective_rows()
            .iter()
            .map(|row| (row.slot, row.offset, row.length))
            .collect();
        inc.leaf_table_exact = false;
        let after: Vec<(u32, u32, u32)> = inc
            .leaf_table()
            .effective_rows()
            .iter()
            .map(|row| (row.slot, row.offset, row.length))
            .collect();
        assert_eq!(before, after);
        assert!(inc.leaf_table_exact);
    }

    /// A JSON-shaped list whose spine items carry a certified string
    /// kernel: `"s0","s1",` ... The kernel's leaf is the Named rule's
    /// one input reference (a Span).
    fn string_list_grammar() -> Grammar {
        let mut g = Grammar::new();
        let quote = g.add_atom(Atom::Str {
            pattern: "\"".to_string(),
        });
        let plain = g.add_atom(Atom::Re {
            pattern: "[^\"\\\\]".to_string(),
        });
        let esc = g.add_atom(Atom::Str {
            pattern: "\\".to_string(),
        });
        let n = g.add_atom(Atom::Str {
            pattern: "n".to_string(),
        });
        let escape_pair = g.add_atom(Atom::Sequence {
            atoms: vec![esc, n],
        });
        let interior = g.add_atom(Atom::Alternative {
            atoms: vec![plain, escape_pair],
        });
        let rep = g.add_atom(Atom::Repetition {
            atom: interior,
            min: 0,
            max: None,
            tag: crate::portable::grammar::RepetitionTag::Repetition,
        });
        let body = g.add_atom(Atom::Sequence {
            atoms: vec![quote, rep, quote],
        });
        let string = g.add_atom(Atom::Named {
            name: "string".to_string(),
            atom: body,
        });
        let comma = g.add_atom(Atom::Str {
            pattern: ",".to_string(),
        });
        let item = g.add_atom(Atom::Sequence {
            atoms: vec![string, comma],
        });
        let root = g.add_atom(Atom::Repetition {
            atom: item,
            min: 0,
            max: None,
            tag: crate::portable::grammar::RepetitionTag::Repetition,
        });
        g.root = root;
        g
    }

    fn retained_root(inc: &IncrementalParser) -> AstNode {
        inc.last_root.clone().expect("a retained tree")
    }

    /// A LOGICAL tree: leaves as their text, containers as their shape
    /// -- never a pool index (an in-place patch and a re-store land on
    /// different slots for the same tree).
    fn logical(node: &AstNode, arena: &AstArena, input: &str, out: &mut Vec<String>) {
        match node {
            AstNode::InputRef { offset, length } => {
                out.push(input[*offset as usize..(*offset + *length) as usize].to_string())
            }
            AstNode::Array { pool_index, length } => {
                out.push("[".to_string());
                for child in arena.array_iter(*pool_index as usize, *length as usize) {
                    logical(child, arena, input, out);
                }
                out.push("]".to_string());
            }
            AstNode::Hash { pool_index, length } => {
                out.push("{".to_string());
                for (key, value) in arena.get_hash_items(*pool_index as usize, *length as usize) {
                    out.push(key);
                    logical(&value, arena, input, out);
                }
                out.push("}".to_string());
            }
            other => out.push(format!("{other:?}")),
        }
    }

    /// A cold parse's logical tree (the reference side).
    fn cold_tree(grammar: &Grammar, input: &str) -> Option<Vec<String>> {
        let mut arena = AstArena::new();
        let mut parser = PortableParser::new(grammar, input, &mut arena);
        let root = parser.parse().ok()?;
        let mut out = Vec::new();
        logical(&root, &arena, input, &mut out);
        Some(out)
    }

    fn logical_tree(inc: &IncrementalParser, input: &str) -> Vec<String> {
        let mut out = Vec::new();
        logical(&retained_root(inc), inc.retained_arena(), input, &mut out);
        out
    }

    /// Stage 4b's gate: with the fast path on, an edit sequence inside
    /// the kernel strings takes the fast-path step every time, and the
    /// tree after every step equals the incumbent's (the switch off)
    /// and a cold full parse's -- identity 0. Edits that change a
    /// kernel's shape (a quote typed inside) fall back and still agree.
    #[test]
    fn the_fast_path_step_keeps_the_tree_identical_to_the_incumbent_and_a_cold_parse() {
        let grammar = string_list_grammar();
        let mut input: String = (0..40).map(|i| format!("\"s{}\",", i)).collect();
        let mut fast = IncrementalParser::owned(grammar.clone());
        fast.set_token_fastpath(true);
        assert!(
            fast.token_fastpath_ok(),
            "the list grammar carries no refusing feature"
        );
        fast.parse_retained(&input).expect("initial parse (fast)");
        let mut slow = IncrementalParser::owned(grammar.clone());
        slow.parse_retained(&input)
            .expect("initial parse (incumbent)");
        let mut reference = Vec::new();
        let mut cold = AstArena::new();
        let mut parser = PortableParser::new(&grammar, &input, &mut cold);
        logical(
            &parser.parse().expect("initial reference"),
            &cold,
            &input,
            &mut reference,
        );
        let flat = |inc: &IncrementalParser, input: &str| logical_tree(inc, input);
        assert_eq!(flat(&fast, &input), reference);
        assert_eq!(flat(&slow, &input), reference);

        // Typing inside the strings: one character inserted, one
        // replaced, one deleted per string, each strictly inside the
        // kernel.
        let mut fired = 0usize;
        for i in 0..40usize {
            // The string i starts at i * 5 + 1 ("sN", is 5 bytes for
            // N < 10 and 6 for N >= 10): locate it by search instead.
            let nth = input
                .match_indices("\"")
                .nth(2 * i)
                .expect("the opening quote")
                .0;
            let open = nth + 1;
            let close = input[open..].find('"').expect("the closing quote") + open;
            assert!(close - open >= 2);
            let edits = [
                (Edit::insert(open + 1, 1), "X"),
                (Edit::replace(open + 1, 1, 1), "Y"),
                (Edit::delete(open + 1, 1), ""),
            ];
            for (edit, inserted) in edits {
                let before = fast.spliced_fastpath();
                match edit.old_length {
                    0 => input.insert_str(edit.offset, inserted),
                    l if l == edit.new_length => {
                        input.replace_range(edit.offset..edit.offset + l, inserted)
                    }
                    l => input.replace_range(edit.offset..edit.offset + l, ""),
                }
                fast.parse_with_edit_retained(&input, edit)
                    .expect("fast step parses");
                slow.parse_with_edit_retained(&input, edit)
                    .expect("incumbent step parses");
                let reference = cold_tree(&grammar, &input).expect("reference parses");
                assert_eq!(
                    flat(&fast, &input),
                    reference,
                    "fast path diverged at string {i} ({edit:?})"
                );
                assert_eq!(
                    flat(&slow, &input),
                    reference,
                    "incumbent diverged at string {i}"
                );
                assert_eq!(
                    fast.spliced_fastpath(),
                    before + 1,
                    "the step inside string {i} ({edit:?}) did not take the fast path"
                );
                fired += 1;
            }
        }
        assert_eq!(fired, 120);

        // An edit that changes a kernel's SHAPE -- a quote typed inside
        // the string -- is refused by the end identity, falls back to
        // the incumbent, and the trees still agree (the tree changes:
        // one string becomes two).
        let open = input.find('"').expect("a quote") + 1;
        let edit = Edit::insert(open + 1, 1);
        let before = fast.spliced_fastpath();
        input.insert(open + 1, '"');
        let r_fast = fast.parse_with_edit_retained(&input, edit);
        let r_slow = slow.parse_with_edit_retained(&input, edit);
        let reference = cold_tree(&grammar, &input);
        match (&reference, &r_fast, &r_slow) {
            (Some(reference), Ok(_), Ok(_)) => {
                assert_eq!(flat(&fast, &input), *reference);
                assert_eq!(flat(&slow, &input), *reference);
            }
            (None, Err(_), Err(_)) => {}
            other => panic!("acceptance mismatch on the shape edit: {other:?}"),
        }
        assert_eq!(
            fast.spliced_fastpath(),
            before,
            "a shape change never takes the fast path"
        );

        // Back to a parseable document for the table check: undo the
        // quote. Then the fast path's table names the tree's leaves.
        input.replace_range(open + 1..open + 2, "");
        let undo = Edit::delete(open + 1, 1);
        fast.parse_with_edit_retained(&input, undo)
            .expect("undo parses");
        let mut leaves = Vec::new();
        leaf_slots_of(fast.retained_arena(), &retained_root(&fast), &mut leaves);
        let table_leaves: Vec<_> = fast
            .leaf_table()
            .effective_rows()
            .iter()
            .map(|row| (row.slot, row.offset, row.length))
            .collect();
        let mut sorted = leaves.clone();
        sorted.sort_by_key(|&(slot, offset, _)| (offset, slot));
        let mut table_sorted = table_leaves.clone();
        table_sorted.sort_by_key(|&(slot, offset, _)| (offset, slot));
        assert_eq!(
            table_sorted, sorted,
            "the fast-path steps kept the table exact"
        );
    }

    /// A JSON-shaped list: a substantial spine repetition whose item is
    /// `"abc" ws*`, the whitespace repetition a tagged `:repetition`
    /// array of one-codepoint class leaves (` ` and `\n`).
    fn boundary_grammar() -> Grammar {
        let mut g = Grammar::new();
        let space = g.add_atom(Atom::Re {
            pattern: "[ ]".to_string(),
        });
        let newline = g.add_atom(Atom::Re {
            pattern: "[\\x0a]".to_string(),
        });
        let ws_body = g.add_atom(Atom::Alternative {
            atoms: vec![space, newline],
        });
        let ws_rep = g.add_atom(Atom::Repetition {
            atom: ws_body,
            min: 0,
            max: None,
            tag: crate::portable::grammar::RepetitionTag::Repetition,
        });
        let lit = g.add_atom(Atom::Str {
            pattern: "abc".to_string(),
        });
        let item = g.add_atom(Atom::Sequence {
            atoms: vec![lit, ws_rep],
        });
        let root = g.add_atom(Atom::Repetition {
            atom: item,
            min: 0,
            max: None,
            tag: crate::portable::grammar::RepetitionTag::Repetition,
        });
        g.root = root;
        g
    }

    #[test]
    fn the_boundary_fast_path_splices_whole_leaf_deletions_and_insertions() {
        let grammar = boundary_grammar();
        let mut input = "abc \nabc".to_string();
        let mut fast = IncrementalParser::owned(grammar.clone());
        fast.set_token_fastpath(true);
        fast.parse_retained(&input).expect("initial parse (fast)");
        let mut slow = IncrementalParser::owned(grammar.clone());
        slow.parse_retained(&input).expect("initial parse (slow)");
        assert_eq!(logical_tree(&fast, &input), logical_tree(&slow, &input));

        let script: Vec<(Edit, &str)> = vec![
            (Edit::insert(4, 1), " "), // "abc  \nabc": space before the newline item
            (Edit::delete(3, 1), ""),  // "abc \nabc": remove the first item
            (Edit::delete(4, 1), ""),  // "abc abc": remove the last ws item
            (Edit::insert(3, 1), " "), // "abc  abc": insert before the space item
            (Edit::delete(3, 1), ""),  // "abc abc": remove the first space
        ];
        for (edit, text) in script {
            let pos = edit.offset;
            let old = edit.old_length;
            let mut next = input.clone();
            next.replace_range(pos..pos + old, text);
            let before = fast.spliced_fastpath();
            let rf = fast
                .parse_with_edit_retained(&next, edit)
                .expect("fast parse");
            let rs = slow
                .parse_with_edit_retained(&next, edit)
                .expect("slow parse");
            let _ = (rf, rs);
            let reference = cold_tree(&grammar, &next).expect("cold parse");
            assert_eq!(
                logical_tree(&fast, &next),
                reference,
                "fast tree at {edit:?}"
            );
            assert_eq!(
                logical_tree(&slow, &next),
                reference,
                "slow tree at {edit:?}"
            );
            assert_eq!(
                fast.spliced_fastpath(),
                before + 1,
                "the boundary edit {edit:?} took the fast path"
            );
            input = next;
        }
        // The spliced tables still name the tree's leaves (slots included).
        let mut leaves = Vec::new();
        leaf_slots_of(fast.retained_arena(), &retained_root(&fast), &mut leaves);
        let table_leaves: Vec<_> = fast
            .leaf_table()
            .effective_rows()
            .iter()
            .map(|row| (row.slot, row.offset, row.length))
            .collect();
        let mut sorted = leaves.clone();
        sorted.sort_by_key(|&(slot, offset, _)| (offset, slot));
        let mut table_sorted = table_leaves.clone();
        table_sorted.sort_by_key(|&(slot, offset, _)| (offset, slot));
        assert_eq!(
            table_sorted, sorted,
            "the boundary splices kept the table exact"
        );
    }

    #[test]
    fn a_boundary_deletion_can_empty_the_repetition_array() {
        let grammar = boundary_grammar();
        let input = "abc abc".to_string();
        let mut fast = IncrementalParser::owned(grammar.clone());
        fast.set_token_fastpath(true);
        fast.parse_retained(&input).expect("initial parse");
        let mut slow_inc = IncrementalParser::owned(grammar.clone());
        slow_inc.set_token_fastpath(false);
        slow_inc.parse_retained(&input).expect("initial parse");
        let edit = Edit::delete(3, 1);
        let next = "abcabc".to_string();
        let before = fast.spliced_fastpath();
        fast.parse_with_edit_retained(&next, edit)
            .expect("fast parse");
        slow_inc
            .parse_with_edit_retained(&next, edit)
            .expect("incumbent parse");
        assert_eq!(
            fast.spliced_fastpath(),
            before + 1,
            "the empty-array boundary deletion takes the fast path"
        );
        let reference = cold_tree(&grammar, &next).expect("cold parse");
        assert_eq!(logical_tree(&fast, &next), reference);
        assert_eq!(logical_tree(&slow_inc, &next), reference);
    }

    /// The recording sites' extents, pinned end to end (the
    /// differential spec above pins the session math on top of them).
    #[test]
    fn failed_terminal_attempts_record_their_read_extents() {
        use crate::portable::read_marks::ReadMarks;

        // A Str mismatch marks its whole pattern span.
        let mut g = Grammar::new();
        g.root = g.add_atom(Atom::Str {
            pattern: "abc".to_string(),
        });
        let mut arena = AstArena::new();
        let mut parser = PortableParser::new(&g, "abX", &mut arena);
        parser.read_marks = Some(ReadMarks::new(3));
        assert!(parser.parse().is_err());
        let marks = parser.read_marks.take().expect("marks");
        assert_eq!(marks.positions(), vec![0, 1, 2]);

        // A pattern overrunning the input marks to the input's end.
        let mut g = Grammar::new();
        g.root = g.add_atom(Atom::Str {
            pattern: "abcdef".to_string(),
        });
        let mut arena = AstArena::new();
        let mut parser = PortableParser::new(&g, "abc", &mut arena);
        parser.read_marks = Some(ReadMarks::new(3));
        assert!(parser.parse().is_err());
        let marks = parser.read_marks.take().expect("marks");
        assert_eq!(marks.positions(), vec![0, 1, 2]);

        // A class mismatch marks one codepoint (here one byte).
        let mut g = Grammar::new();
        g.root = g.add_atom(Atom::Re {
            pattern: "[0-9]".to_string(),
        });
        let mut arena = AstArena::new();
        let mut parser = PortableParser::new(&g, "x9", &mut arena);
        parser.read_marks = Some(ReadMarks::new(2));
        assert!(parser.parse().is_err());
        let marks = parser.read_marks.take().expect("marks");
        assert_eq!(marks.positions(), vec![0]);

        // A general anchored regex failing marks to the input's end:
        // the lazy-DFA scan may read anywhere in the rest.
        let mut g = Grammar::new();
        g.root = g.add_atom(Atom::Re {
            pattern: "[0-9][0-9]*".to_string(),
        });
        let mut arena = AstArena::new();
        let mut parser = PortableParser::new(&g, "xy12", &mut arena);
        parser.read_marks = Some(ReadMarks::new(4));
        assert!(parser.parse().is_err());
        let marks = parser.read_marks.take().expect("marks");
        assert_eq!(marks.positions(), vec![0, 1, 2, 3]);
    }

    /// The edit's effect on marked POSITIONS, computed by the test
    /// independently of `ReadMarks::splice` (the differential's
    /// reference side): the replaced span's marks die (the bytes are
    /// new), the byte-identical suffix shifts.
    fn shift_marked(marked: &mut std::collections::BTreeSet<usize>, edit: &Edit) {
        let end = edit.offset + edit.old_length;
        let delta = edit.delta();
        // The replaced span inherits its history (obligation O5): a
        // read anywhere in it keeps the whole new span marked.
        let read_before = (edit.offset..end).any(|p| marked.contains(&p));
        let mut next: std::collections::BTreeSet<usize> = marked
            .iter()
            .filter(|&&p| p < edit.offset || p >= end)
            .map(|&p| {
                if p >= end {
                    (p as i64 + delta as i64).max(0) as usize
                } else {
                    p
                }
            })
            .collect();
        if read_before {
            let new_len = (edit.old_length as i64 + delta as i64).max(0) as usize;
            next.extend(edit.offset..edit.offset + new_len);
        }
        *marked = next;
    }

    /// Stage 3's differential spec: over an edit sequence, the
    /// session's per-byte marks equal an independent recomputation —
    /// the raw record tuples of every failed attempt (the marks' own
    /// audit log) replayed through the test's set-transform above.
    /// The recording SITES' extents are pinned by read_marks.rs's
    /// unit tests; this spec pins the session math (splice, shift,
    /// cold reset, the parser hand-back on every parse path).
    #[test]
    fn read_marks_match_a_set_recomputation_across_an_edit_sequence() {
        let grammar = kv_grammar();
        let mut input = doc(60);

        let mut inc = IncrementalParser::owned(grammar.clone());
        inc.parse_retained(&input).expect("initial parse");

        let mut marked: std::collections::BTreeSet<usize> = std::collections::BTreeSet::new();
        let mut seed: u64 = 0x9E3779B97F4A7C15;
        let mut next = move || {
            seed = seed
                .wrapping_mul(6364136223846793005)
                .wrapping_add(1442695040888963407);
            (seed >> 33) as usize
        };

        for step in 0..25 {
            let line = next() % input.lines().count().max(1);
            let offset = input
                .lines()
                .take(line)
                .map(|l| l.len() + 1)
                .sum::<usize>()
                .min(input.len());
            let edit = match next() % 3 {
                0 => {
                    let text = format!("x{}={}\n", step, step);
                    input.insert_str(offset.min(input.len()), &text);
                    Edit::insert(offset.min(input.len()), text.len())
                }
                1 => {
                    let rest = &input[offset.min(input.len())..];
                    let len = rest.find('\n').map(|i| i + 1).unwrap_or(0);
                    if len == 0 {
                        continue;
                    }
                    input.replace_range(offset..offset + len, "");
                    Edit::delete(offset, len)
                }
                _ => {
                    let rest = &input[offset.min(input.len())..];
                    let len = rest.find('\n').unwrap_or(rest.len());
                    if len == 0 {
                        continue;
                    }
                    let mut replacement = format!("k{}={}", next() % 100, next() % 10000);
                    replacement.truncate(len);
                    input.replace_range(offset..offset + len, &replacement);
                    Edit::replace(offset, len, replacement.len())
                }
            };

            let n0 = inc.read_marks().map(|m| m.log_len()).unwrap_or(0);
            inc.parse_with_edit_retained(&input, edit)
                .expect("step parse");
            let marks = inc.read_marks().expect("session marks");
            let mut tuples = marks.log_since(n0).to_vec();
            // A cold full parse reset the session: its sentinel opens
            // the new history, which starts with this parse's records
            // alone.
            let reset = tuples.first() == Some(&(usize::MAX, usize::MAX));
            if reset {
                tuples.remove(0);
                marked.clear();
            } else {
                shift_marked(&mut marked, &edit);
            }
            let len = marks.len();
            for (s, e) in tuples {
                if s == usize::MAX {
                    continue;
                }
                for p in s..e.min(len) {
                    marked.insert(p);
                }
            }
            assert_eq!(
                marked,
                marks
                    .positions()
                    .into_iter()
                    .collect::<std::collections::BTreeSet<usize>>(),
                "marks diverge from the set recomputation at step {step}"
            );
        }
    }

    fn walk_strings(node: &AstNode, arena: &AstArena, input: &str, out: &mut Vec<String>) {
        match node {
            AstNode::InputRef { offset, length } => {
                out.push(input[*offset as usize..*offset as usize + *length as usize].to_string())
            }
            AstNode::Array { pool_index, length } => {
                for child in arena.get_array(*pool_index as usize, *length as usize) {
                    walk_strings(&child, arena, input, out);
                }
            }
            AstNode::StringRef { pool_index } => {
                out.push(arena.get_string(*pool_index as usize).to_string())
            }
            _ => out.push(format!("{node:?}")),
        }
    }

    /// Full parse flattened to a logical string list (arena indices
    /// differ between parses; the logical tree must not).
    fn full_parse(grammar: &Grammar, input: &str) -> Option<Vec<String>> {
        let mut arena = AstArena::new();
        let mut parser = PortableParser::new(grammar, input, &mut arena);
        match parser.parse() {
            Ok(tree) => {
                let mut out = Vec::new();
                walk_strings(&tree, &arena, input, &mut out);
                Some(out)
            }
            Err(_) => None,
        }
    }

    fn flatten(node: &AstNode, arena: &AstArena, input: &str) -> Vec<String> {
        let mut out = Vec::new();
        walk_strings(node, arena, input, &mut out);
        out
    }

    /// TODO.perf/4 gate: incremental re-parses after a deterministic
    /// edit sequence must produce the same trees as full re-parses,
    /// and edits late in the document must reuse the early cache
    /// window (the whole point of the retention rule).
    #[test]
    fn incremental_matches_full_reparse_on_edit_sequences() {
        let grammar = kv_grammar();
        let mut input = doc(1200);

        let mut inc = IncrementalParser::owned(grammar.clone());
        let mut arena = AstArena::new();
        let initial = inc.parse(&input, &mut arena).expect("initial parse");
        let reference = full_parse(&grammar, &input).expect("reference parse");
        assert_eq!(flatten(&initial, &arena, &input), reference);

        // Deterministic pseudo-random edit sequence (LCG), biased to
        // line boundaries so intermediate documents stay parseable.
        let mut seed: u64 = 0x2545F4914F6CDD1D;
        let mut next = move || {
            seed = seed
                .wrapping_mul(6364136223846793005)
                .wrapping_add(1442695040888963407);
            (seed >> 33) as usize
        };

        for step in 0..30 {
            let line = next() % input.lines().count().max(1);
            let offset = input
                .lines()
                .take(line)
                .map(|l| l.len() + 1)
                .sum::<usize>()
                .min(input.len());
            let edit = match next() % 3 {
                0 => {
                    // insert a line before `offset`
                    let text = format!("added{}={}\n", step, step);
                    input.insert_str(offset.min(input.len()), &text);
                    Edit::insert(offset, text.len())
                }
                1 => {
                    // delete one full line if possible
                    let rest = &input[offset.min(input.len())..];
                    let len = rest.find('\n').map(|i| i + 1).unwrap_or(0);
                    if len == 0 {
                        continue;
                    }
                    input.replace_range(offset..offset + len, "");
                    Edit::delete(offset, len)
                }
                _ => {
                    // replace a line's value digits
                    let rest = &input[offset.min(input.len())..];
                    let len = rest.find('\n').unwrap_or(rest.len());
                    if len == 0 {
                        continue;
                    }
                    let mut replacement = format!("key{}={}", next() % 1000, next() % 100000);
                    replacement.push('\n');
                    let range = offset..offset + len;
                    replacement.truncate(len);
                    input.replace_range(range.clone(), &replacement);
                    Edit::replace(offset, len, replacement.len())
                }
            };

            // Acceptance must agree: the incremental parse fails
            // exactly when a full re-parse would.
            let reference = full_parse(&grammar, &input);
            let mut arena = AstArena::new();
            let result = inc.parse_with_edit(&input, &mut arena, edit);
            match (reference, result) {
                (Some(flat), Ok(r)) => assert_eq!(
                    flatten(&r.ast, &arena, &input),
                    flat,
                    "tree mismatch at edit step {step} (line {line})"
                ),
                (None, Err(_)) => {}
                (f, r) => panic!(
                    "acceptance mismatch at step {step}: full_ok={} inc_ok={} err={r:?}",
                    f.is_some(),
                    r.is_ok()
                ),
            }
        }
    }

    /// The Ruby serializer emits named rules (Entity/Named atoms); a
    /// rule-referenced body exercises rule-boundary memo entries the
    /// flat grammar above does not.
    #[test]
    fn rule_based_grammar_edit_matches_full_parse() {
        let mut g = Grammar::new();
        let key = g.add_atom(Atom::Re {
            pattern: "[a-z][a-z0-9]*".to_string(),
        });
        let val = g.add_atom(Atom::Re {
            pattern: "[0-9]+".to_string(),
        });
        let eq = g.add_atom(Atom::Str {
            pattern: "=".to_string(),
        });
        let nl = g.add_atom(Atom::Str {
            pattern: "\n".to_string(),
        });
        let pair_body = g.add_atom(Atom::Sequence {
            atoms: vec![key, eq, val, nl],
        });
        let pair_rule = g.add_atom(Atom::Named {
            name: "pair".to_string(),
            atom: pair_body,
        });
        let root = g.add_atom(Atom::Repetition {
            atom: pair_rule,
            min: 0,
            max: None,
            tag: crate::portable::grammar::RepetitionTag::Repetition,
        });
        g.root = root;

        let doc: String = (1..200).map(|i| format!("key{}={}\n", i, i * 3)).collect();
        let mut inc = IncrementalParser::owned(g.clone());
        let mut arena = AstArena::new();
        inc.parse(&doc, &mut arena).expect("initial");

        let target = "key50=150\n";
        let offset = doc.find(target).expect("line");
        let edited = doc.replacen(target, "zed=9\n", 1);
        let mut arena = AstArena::new();
        let result = inc.parse_with_edit(
            &edited,
            &mut arena,
            Edit::replace(offset, target.len(), "zed=9\n".len()),
        );
        assert!(
            result.is_ok(),
            "rule-based incremental parse failed: {:?}",
            result.err()
        );
    }

    #[test]
    fn late_edits_reuse_the_early_cache_window() {
        let grammar = kv_grammar();
        let input = doc(3000);
        let mut inc = IncrementalParser::owned(grammar);
        let mut arena = AstArena::new();
        inc.parse(&input, &mut arena).expect("initial parse");

        // One edit near the end: everything before it is reusable.
        let last_line_start = input.rfind('\n').map(|i| i + 1).unwrap_or(0);
        let last_len = input.len() - last_line_start;
        let edited = format!("{}zed=1\n", &input[..last_line_start]);
        let mut arena = AstArena::new();
        let result = inc
            .parse_with_edit(
                &edited,
                &mut arena,
                Edit::replace(last_line_start, last_len, 7),
            )
            .expect("incremental parse");
        assert!(
            result.reused_cache_entries > 100,
            "expected substantial reuse, got {} reused / {} invalidated",
            result.reused_cache_entries,
            result.invalidated_cache_entries
        );
    }

    #[test]
    fn suffix_entries_survive_scattered_edits_on_non_spine_roots() {
        // rs#542's window collapse: a non-spine root makes the splice
        // ineligible, and the single-cutoff policy kept ZERO entries
        // once an edit landed earlier than the previous one. The
        // suffix shift keys the entries above the edit at shifted
        // positions, so the window survives scattered edits.
        let mut g = Grammar::new();
        let key = g.add_atom(Atom::Re {
            pattern: "[a-z][a-z0-9]*".to_string(),
        });
        let val = g.add_atom(Atom::Re {
            pattern: "[0-9]+".to_string(),
        });
        let eq = g.add_atom(Atom::Str {
            pattern: "=".to_string(),
        });
        let nl = g.add_atom(Atom::Str {
            pattern: "\n".to_string(),
        });
        let pair = g.add_atom(Atom::Sequence {
            atoms: vec![key, eq, val, nl],
        });
        let pairs = g.add_atom(Atom::Repetition {
            atom: pair,
            min: 0,
            max: None,
            tag: crate::portable::grammar::RepetitionTag::Repetition,
        });
        // A one-element Sequence root: NOT a Repetition/Named(Repetition),
        // so the splice is ineligible and reuse rides the memo window.
        let root = g.add_atom(Atom::Sequence { atoms: vec![pairs] });
        g.root = root;

        let input = doc(2000);
        let mut inc = IncrementalParser::owned(g.clone());
        inc.parse_retained(&input).expect("initial parse");

        // Two scattered edits: a later line first, then an EARLIER
        // one (the old policy's collapse case). Identity must hold on
        // both, and the second (earlier) edit must still retain.
        let mut text = input.clone();
        let mut total_reused = 0;
        for line_no in [1500, 300] {
            let start = text
                .lines()
                .take(line_no)
                .map(|l| l.len() + 1)
                .sum::<usize>();
            let old_line_len = text[start..].find('\n').map(|i| i + 1).unwrap_or(0);
            let replacement = format!("zed{}=1\n", line_no);
            let next = format!(
                "{}{}{}",
                &text[..start],
                replacement,
                &text[start + old_line_len..]
            );
            let result = inc
                .parse_with_edit_retained(
                    &next,
                    Edit::replace(start, old_line_len, replacement.len()),
                )
                .expect("incremental parse");
            total_reused += result.reused_cache_entries;
            // Identity: the retained tree equals a fresh parse's tree.
            let reference = full_parse(&g, &next).expect("reference parse");
            let mut retained_strings = Vec::new();
            walk_strings(
                &result.ast,
                inc.retained_arena(),
                &next,
                &mut retained_strings,
            );
            assert_eq!(
                retained_strings, reference,
                "line {line_no}: the retained tree diverged from the fresh parse"
            );
            text = next;
        }
        assert!(
            total_reused > 100,
            "scattered edits must retain the suffix window: {total_reused}"
        );
    }
}

#[cfg(test)]
mod deep_splice_tests {
    use super::*;
    use crate::portable::arena::AstArena;
    use crate::portable::grammar::{Atom, Grammar};
    use crate::portable::parser::PortableParser;

    /// Nested member-list grammar (package-lock shape): an outer
    /// object whose `packages` member holds a list of objects — the
    /// level-0 spine is the outer member list; the nested member list
    /// inside each package is the deep spine.
    fn nested_grammar() -> Grammar {
        let mut g = Grammar::new();
        let ws_re = g.add_atom(Atom::Re {
            pattern: "[ \\n]".to_string(),
        });
        let ws = g.add_atom(Atom::Repetition {
            atom: ws_re,
            min: 0,
            max: None,
            tag: crate::portable::grammar::RepetitionTag::Repetition,
        });
        let key = g.add_atom(Atom::Re {
            pattern: "\"[a-z0-9]+\"".to_string(),
        });
        let colon = g.add_atom(Atom::Str {
            pattern: ":".to_string(),
        });
        let comma = g.add_atom(Atom::Str {
            pattern: ",".to_string(),
        });
        let lbrace = g.add_atom(Atom::Str {
            pattern: "{".to_string(),
        });
        let rbrace = g.add_atom(Atom::Str {
            pattern: "}".to_string(),
        });
        let str_val = g.add_atom(Atom::Re {
            pattern: "\"[a-z0-9-]+\"".to_string(),
        });

        // inner member: ws key ":" ws str_val  (scalar objects only —
        // the deep list sits at ONE nesting below the outer list)
        let inner_member = g.add_atom(Atom::Sequence {
            atoms: vec![ws, key, colon, ws, str_val],
        });
        let inner_body = g.add_atom(Atom::Sequence {
            atoms: vec![ws, comma, inner_member],
        });
        let inner_list = g.add_atom(Atom::Repetition {
            atom: inner_body,
            min: 0,
            max: None,
            tag: crate::portable::grammar::RepetitionTag::Repetition,
        });
        let inner_first = g.add_atom(Atom::Sequence {
            atoms: vec![inner_member, inner_list],
        });
        let inner_obj = g.add_atom(Atom::Sequence {
            atoms: vec![ws, lbrace, inner_first, ws, rbrace],
        });

        // outer member: ws key ":" ws inner_obj
        let outer_member = g.add_atom(Atom::Sequence {
            atoms: vec![ws, key, colon, ws, inner_obj],
        });
        let outer_body = g.add_atom(Atom::Sequence {
            atoms: vec![ws, comma, outer_member],
        });
        let outer_list = g.add_atom(Atom::Repetition {
            atom: outer_body,
            min: 0,
            max: None,
            tag: crate::portable::grammar::RepetitionTag::Repetition,
        });
        let outer_first = g.add_atom(Atom::Sequence {
            atoms: vec![outer_member, outer_list],
        });
        let root = g.add_atom(Atom::Sequence {
            atoms: vec![ws, lbrace, outer_first, ws, rbrace],
        });
        g.root = root;
        g
    }

    fn doc() -> String {
        // one outer member per line group; each inner object holds
        // three inner members — the outer list = the level-0 spine,
        // each inner object's list = a deep run.
        let mut out = String::from("{\n");
        for p in 0..40 {
            out.push_str("\"pkg");
            out.push_str(&p.to_string());
            out.push_str("\": {\n");
            for m in 0..3 {
                out.push_str("\"dep");
                out.push_str(&m.to_string());
                out.push_str("\": \"v");
                out.push_str(&m.to_string());
                out.push('"');
                if m < 2 {
                    out.push(',');
                }
                out.push('\n');
            }
            out.push('}');
            if p < 39 {
                out.push(',');
            }
            out.push('\n');
        }
        out.push('}');
        out
    }

    fn full_strings(g: &Grammar, input: &str) -> Vec<String> {
        let mut arena = AstArena::new();
        let mut parser = PortableParser::new(g, input, &mut arena);
        let root = parser.parse().expect("parse");
        let mut out = Vec::new();
        walk_strings(&root, &arena, input, &mut out);
        out
    }

    /// The tree's skeleton: every container with its slot count and
    /// pool index, leaves as their text (the debugging dump).
    fn dump_tree(arena: &AstArena, input: &str, node: &AstNode, depth: usize) -> String {
        let pad = " ".repeat(depth);
        match node {
            AstNode::InputRef { offset, length } => format!(
                "{pad}@{offset}+{length} {:?}",
                &input[*offset as usize..*offset as usize + *length as usize]
            ),
            AstNode::StringRef { pool_index } => {
                format!("{pad}$ {:?}", arena.get_string(*pool_index as usize))
            }
            AstNode::Array { pool_index, length } => {
                let mut s = format!("{pad}Array pool {pool_index} len {length}\n");
                for child in arena.get_array(*pool_index as usize, *length as usize) {
                    s.push_str(&dump_tree(arena, input, &child, depth + 1));
                    s.push('\n');
                }
                s
            }
            AstNode::Hash { pool_index, length } => {
                let mut s = format!("{pad}Hash pool {pool_index} len {length}\n");
                for (k, v) in arena.get_hash_items(*pool_index as usize, *length as usize) {
                    s.push_str(&format!(
                        "{pad} {k}:\n{}",
                        dump_tree(arena, input, &v, depth + 1)
                    ));
                    s.push('\n');
                }
                s
            }
            other => format!("{pad}{other:?}"),
        }
    }

    fn walk_strings(node: &AstNode, arena: &AstArena, input: &str, out: &mut Vec<String>) {
        match node {
            AstNode::InputRef { offset, length } => {
                out.push(input[*offset as usize..*offset as usize + *length as usize].to_string())
            }
            AstNode::Array { pool_index, length } => {
                for child in arena.get_array(*pool_index as usize, *length as usize) {
                    walk_strings(&child, arena, input, out);
                }
            }
            AstNode::StringRef { pool_index } => {
                out.push(arena.get_string(*pool_index as usize).to_string())
            }
            _ => out.push(format!("{node:?}")),
        }
    }

    /// The multi-level splice's identity contract: an edit inside a
    /// nested member list must produce the same tree as a fresh parse
    /// — and must engage the deep surgery (the rs#542 regression
    /// where a nested-list edit re-parsed the whole enclosing member,
    /// and the earlier failure where a failed backtrack attempt's run
    /// bounds patched a wrong interpretation).
    #[test]
    fn deep_edit_matches_fresh_parse() {
        let g = nested_grammar();
        let text = doc();
        let mut inc = IncrementalParser::owned(g.clone());
        let _ = inc.parse_retained(&text).expect("initial parse");

        // Edit dep2's value in package 20: dep2 sits INSIDE the
        // nested member list (dep1 is the list's first member, held
        // outside the repetition), so only the deep surgery can
        // splice it without re-parsing the whole package member.
        let pkg20 = text.find("\"pkg20\"").expect("pkg20");
        let val_pos = text[pkg20..].find("\"v2\"").expect("v2") + pkg20;
        let edited = format!(
            "{}{}{}",
            &text[..val_pos],
            "\"v2-rc1\"",
            &text[val_pos + 4..]
        );
        let result = inc
            .parse_with_edit_retained(&edited, Edit::replace(val_pos, 4, 8))
            .expect("incremental parse");
        let expected = full_strings(&g, &edited);
        let mut got = Vec::new();
        walk_strings(&result.ast, inc.retained_arena(), &edited, &mut got);
        assert_eq!(got, expected, "the deep-spliced tree diverged");
        assert!(
            inc.spliced_deep() >= 1,
            "the deep surgery must engage on a nested-list edit"
        );
    }

    /// A recursive object grammar: the SAME member list at every
    /// nesting level (the nesting walk's premise — one body per level,
    /// the body-to-rep path memoized per pair).
    fn deep_grammar() -> Grammar {
        use crate::portable::parser_dsl::{self as d, GrammarBuilder, ParsletExt as _};
        let ws = || d::dynamic(d::re(r"[ \n]*"));
        let string = || d::dynamic(d::re(r#""[a-z0-9-]+""#));
        let member = d::seq([
            ws(),
            string(),
            ws(),
            d::dynamic(d::str(":")),
            ws(),
            d::dynamic(d::ref_("value")),
        ]);
        let object = d::seq([
            d::dynamic(d::str("{")),
            ws(),
            d::dynamic(d::ref_("member").repeat(0, None)),
            ws(),
            d::dynamic(d::str("}")),
        ]);
        let value = d::choice([string(), d::dynamic(d::ref_("object"))]);
        // The root is an object — the member list sits BELOW it, the
        // benchmark's shape (a bare-repetition root is the v1 splice's).
        GrammarBuilder::new()
            .rule("document", d::ref_("object"))
            .rule("member", member)
            .rule("object", object)
            .rule("value", value)
            .build()
    }

    /// One object of three members, each nesting three objects deep;
    /// the innermost values carry their coordinates: `"x1-abc"`.
    fn deep_doc() -> String {
        let mut out = String::from("{\n");
        for a in 0..3 {
            out.push_str(&format!("\"a{a}\": {{\n"));
            for b in 0..2 {
                out.push_str(&format!("  \"b{b}\": {{\n"));
                for c in 0..2 {
                    out.push_str(&format!("    \"c{c}\": {{\n"));
                    out.push_str(&format!("      \"d0\": \"x0-{a}{b}{c}\"\n"));
                    out.push_str(&format!("      \"d1\": \"x1-{a}{b}{c}\"\n"));
                    out.push_str("    }\n");
                }
                out.push_str("  }\n");
            }
            out.push_str("}\n");
        }
        out.push('}');
        out
    }

    /// The nesting walk descends to the deepest straddling item
    /// (#796): an edit four objects deep splices through three nested
    /// lists below the level-0 item, edits at every other depth through
    /// fewer, and every tree equals a fresh parse.
    #[test]
    fn the_nesting_walk_reaches_the_deepest_item() {
        let g = deep_grammar();
        let text = deep_doc();
        let mut inc = IncrementalParser::owned(g.clone());
        let _ = inc.parse_retained(&text).expect("initial parse");
        let mut input = text.clone();
        // (anchor, replacement, expected nesting levels)
        // The innermost values sit three lists below the level-0 item
        // (a0's member); a c-level key two; a b-level key one; an
        // a-level key is the level-0 item itself (the level-0 bridge).
        let script = [
            ("\"x1-000\"", "\"x1-deep\"", 3),
            ("\"x1-001\"", "\"x1-deeper\"", 3),
            ("\"x0-010\"", "\"x0-shallower\"", 3),
            ("\"c1\":", "\"c1-renamed\":", 2),
            ("\"b1\":", "\"b1-renamed\":", 1),
            ("\"a1\":", "\"a1-renamed\":", 0),
        ];
        let mut deep_hits = 0usize;
        for (step, &(anchor, replacement, levels)) in script.iter().enumerate() {
            let levels = levels as usize;
            let at = input.find(anchor).expect("anchor");
            let mut next = input[..at].to_string();
            next.push_str(replacement);
            next.push_str(&input[at + anchor.len()..]);
            let r = inc
                .parse_with_edit_retained(&next, Edit::replace(at, anchor.len(), replacement.len()))
                .expect("incremental parse");
            let expected = full_strings(&g, &next);
            let mut got = Vec::new();
            walk_strings(&r.ast, inc.retained_arena(), &next, &mut got);
            assert_eq!(got, expected, "step {step}: the spliced tree diverged");
            if levels > 0 {
                assert_eq!(inc.deep_levels(), levels, "step {step}: the walk's depth");
                deep_hits += 1;
            }
            input = next;
        }
        assert!(
            inc.spliced_deep() >= deep_hits,
            "the deep surgery must engage on the nested edits ({} deep, levels {})",
            inc.spliced_deep(),
            inc.deep_levels()
        );
    }

    /// A level-0 bridge step re-derives ONE item whole; the nested runs
    /// inside it are re-recorded by that very parse, and the runs outside
    /// it stand as shifted. The walk after a bridge step must therefore
    /// still reach the deepest item (the table used to be dropped whole,
    /// which condemned every later keystroke to the bridge).
    #[test]
    fn a_bridge_step_keeps_the_nested_runs_for_the_next_walk() {
        let g = deep_grammar();
        let text = deep_doc();
        let mut inc = IncrementalParser::owned(g.clone());
        let _ = inc.parse_retained(&text).expect("initial parse");
        let runs_after_parse = inc.spine_runs.len();

        // No walk: the level-0 bridge takes the edit.
        inc.nesting_walk = 0;
        let at = text.find("\"x1-000\"").expect("anchor");
        let mut next = text[..at].to_string();
        next.push_str("\"x1-deep\"");
        next.push_str(&text[at + 8..]);
        let r = inc
            .parse_with_edit_retained(&next, Edit::replace(at, 8, 9))
            .expect("bridge parse");
        let expected = full_strings(&g, &next);
        let mut got = Vec::new();
        walk_strings(&r.ast, inc.retained_arena(), &next, &mut got);
        assert_eq!(got, expected, "the bridged tree diverged");
        assert_eq!(inc.deep_levels(), 0, "the bridge step runs no walk");
        assert_eq!(
            inc.spine_runs.len(),
            runs_after_parse,
            "the run table stands"
        );
        assert_eq!(
            inc.leaf_stash.len(),
            inc.spine_runs.len(),
            "the leaf frames stay paired with the runs"
        );

        // The walk again: the nested runs must carry it to the deepest item.
        inc.nesting_walk = 8;
        let at = next.find("\"x1-001\"").expect("anchor");
        let mut next2 = next[..at].to_string();
        next2.push_str("\"x1-deeper\"");
        next2.push_str(&next[at + 8..]);
        let r = inc
            .parse_with_edit_retained(&next2, Edit::replace(at, 8, 11))
            .expect("deep parse");
        let expected = full_strings(&g, &next2);
        let mut got = Vec::new();
        walk_strings(&r.ast, inc.retained_arena(), &next2, &mut got);
        if got != expected {
            let mut scratch = AstArena::for_input(next2.len());
            scratch.set_input(next2.clone());
            let mut fresh = crate::portable::PortableParser::new(&g, &next2, &mut scratch);
            let want = fresh.parse().expect("fresh");
            eprintln!(
                "GOT:\n{}",
                dump_tree(inc.retained_arena(), &next2, &r.ast, 0)
            );
            eprintln!("WANT:\n{}", dump_tree(fresh.arena(), &next2, &want, 0));
        }
        assert_eq!(got, expected, "the deep tree diverged");
        assert_eq!(
            inc.deep_levels(),
            3,
            "the walk after a bridge step must reach the deepest item"
        );
    }

    /// The recursive object grammar with JSON-style strings: the
    /// content is a repetition of a character class — one leaf per
    /// character, the benchmark's shape (and no spine body by design).
    fn char_run_grammar() -> Grammar {
        use crate::portable::parser_dsl::{self as d, GrammarBuilder, ParsletExt as _};
        let ws = || d::dynamic(d::re(r"[ \n]*"));
        let string = d::seq([
            d::dynamic(d::str("\"")),
            d::dynamic(d::re(r#"[a-z0-9-]"#).repeat(0, None)),
            d::dynamic(d::str("\"")),
        ]);
        let member = d::seq([
            ws(),
            d::dynamic(d::ref_("string")),
            ws(),
            d::dynamic(d::str(":")),
            ws(),
            d::dynamic(d::ref_("value")),
        ]);
        let object = d::seq([
            d::dynamic(d::str("{")),
            ws(),
            d::dynamic(d::ref_("member").repeat(0, None)),
            ws(),
            d::dynamic(d::str("}")),
        ]);
        let value = d::choice([d::dynamic(d::ref_("string")), d::dynamic(d::ref_("object"))]);
        GrammarBuilder::new()
            .rule("document", d::ref_("object"))
            .rule("member", member)
            .rule("object", object)
            .rule("string", string)
            .rule("value", value)
            .build()
    }

    /// One object of three members, the second nesting three deep; the
    /// innermost values carry their coordinates: `"x1-abc"`.
    fn char_run_doc() -> String {
        let mut out = String::from("{\n");
        out.push_str("\"top\": \"t0\"\n");
        out.push_str("\"a0\": {\n");
        for b in 0..2 {
            out.push_str(&format!("  \"b{b}\": {{\n"));
            for c in 0..2 {
                out.push_str(&format!("    \"c{c}\": {{\n"));
                out.push_str(&format!("      \"d0\": \"x0-{b}{c}\"\n"));
                out.push_str(&format!("      \"d1\": \"x1-{b}{c}\"\n"));
                out.push_str("    }\n");
            }
            out.push_str("  }\n");
        }
        out.push_str("}\n");
        out.push_str("\"last\": \"l9\"\n");
        out.push('}');
        out
    }

    /// The run-width splice (#796 slice 7): an edit inside a run of
    /// one character class's leaves — an insertion between two of them,
    /// a deletion, a same-width replacement, a widening replacement —
    /// re-lexes only the inserted bytes; the run's untouched tail is
    /// already shifted. Every tree equals the probe-only session's and
    /// a fresh parse's; a boundary edit and an inserted quote (a new
    /// structural token) still take the probe.
    #[test]
    fn the_run_width_splice_equals_the_deep_splice() {
        let g = char_run_grammar();
        let text = char_run_doc();
        let mut token = IncrementalParser::owned(g.clone());
        token.set_token_fastpath(false);
        let mut probe = IncrementalParser::owned(g.clone());
        probe.set_token_splice(false);
        probe.set_token_fastpath(false);
        let mut input = text.clone();
        let _ = token.parse_retained(&input).expect("initial parse");
        let _ = probe.parse_retained(&input).expect("initial parse");
        fn value(s: &str, _b: usize, _c: usize, m: usize) -> usize {
            let key = format!("\"d{m}\"");
            let at = s.find(&key).expect("dep") + key.len();
            let rest = &s[at..];
            let colon = rest.find(':').expect("colon");
            let after = &rest[colon + 1..];
            at + colon + 1 + (after.len() - after.trim_start().len())
        }
        /// The whole literal at a value: its span, and the replacement.
        fn whole(s: &str, b: usize, c: usize, m: usize) -> (usize, usize, String) {
            let q = value(s, b, c, m);
            let close = s[q + 1..].find('"').expect("closing quote") + q + 1;
            (q, close + 1 - q, "\"new-content\"".to_string())
        }
        type Step = Box<dyn Fn(&str) -> (usize, usize, String)>;
        let script: Vec<(&str, Step)> = vec![
            (
                "type inside a value",
                Box::new(|s| (value(s, 0, 0, 1) + 3, 0, "q".into())),
            ),
            (
                "type again, next to it",
                Box::new(|s| (value(s, 0, 0, 1) + 4, 0, "r".into())),
            ),
            (
                "delete a char",
                Box::new(|s| (value(s, 0, 0, 1) + 3, 1, "".into())),
            ),
            (
                "same-width replace",
                Box::new(|s| (value(s, 0, 0, 1) + 2, 2, "zz".into())),
            ),
            (
                "widen: three chars for one",
                Box::new(|s| (value(s, 0, 0, 1) + 2, 1, "abc".into())),
            ),
            (
                "shrink: one for three",
                Box::new(|s| (value(s, 0, 0, 1) + 2, 3, "z".into())),
            ),
            ("replace the whole content", Box::new(|s| whole(s, 0, 0, 1))),
            (
                "another item, deeper",
                Box::new(|s| (value(s, 1, 1, 0) + 4, 0, "9".into())),
            ),
            (
                "boundary: before the opening quote",
                Box::new(|s| (value(s, 0, 1, 1), 0, " ".into())),
            ),
            (
                "span the quote and a char (the probe)",
                Box::new(|s| (value(s, 0, 1, 1), 2, "\"y".into())),
            ),
        ];
        for (step, (label, resolve)) in script.iter().enumerate() {
            let (offset, old_len, replacement) = resolve(&input);
            let mut next = input[..offset].to_string();
            next.push_str(&replacement);
            next.push_str(&input[offset + old_len..]);
            let edit = Edit::replace(offset, old_len, replacement.len());
            let mut reference = IncrementalParser::owned(g.clone());
            let r = reference
                .parse_retained(&next)
                .unwrap_or_else(|e| panic!("step {step} ({label}) at {offset}): full parse {e:?}"));
            let p = probe
                .parse_with_edit_retained(&next, edit)
                .unwrap_or_else(|e| panic!("step {step} ({label}): probe parse {e:?}"));
            let t = token
                .parse_with_edit_retained(&next, edit)
                .unwrap_or_else(|e| panic!("step {step} ({label}): token parse {e:?}"));
            assert!(
                same_tree(
                    token.retained_arena(),
                    &t.ast,
                    probe.retained_arena(),
                    &p.ast
                ),
                "step {step} ({label}): the run-width tree diverged from the probe's"
            );
            assert!(
                same_tree(
                    token.retained_arena(),
                    &t.ast,
                    reference.retained_arena(),
                    &r
                ),
                "step {step} ({label}): the run-width tree diverged from the full parse"
            );
            input = next;
        }
        // Insertions and same-width/widening replacements take the run
        // form (steps 0, 1, 3, 7; step 4 is a one-leaf widening the
        // single-leaf form takes). A deletion in a dense one-char run
        // declines: the shifted replaced leaves land on the below
        // leaves' exact offsets and the confirmation cannot tell them
        // apart — the probe decides (steps 2, 5). Step 6 spans the
        // quotes (two matchers); steps 8-9 are boundary/mixed edits.
        assert!(
            token.spliced_run() >= 4,
            "the run form must engage on in-run insertions (token {} run {})",
            token.spliced_token(),
            token.spliced_run()
        );
        assert_eq!(probe.spliced_token(), 0);
    }

    /// Tagged-array slot `index + 1` of a container node.
    fn child(arena: &AstArena, node: &AstNode, index: usize) -> AstNode {
        match node {
            AstNode::Array { pool_index, length } => arena
                .get_array(*pool_index as usize, *length as usize)
                .get(index + 1)
                .expect("child")
                .clone(),
            other => panic!("not an array: {other:?}"),
        }
    }

    /// The leaf channel after a deep surgery: the re-derived item's
    /// leaf run is refreshed from the probe's own trace — relative to
    /// the item start and matching the item tree leaf for leaf — and
    /// the straddling-leaf detection resolves an edit inside that
    /// item's value to the pure matcher that produced it. This is the
    /// token-width surgery's precondition (#796 slice 2).
    #[test]
    fn deep_surgery_refreshes_the_item_leaf_run() {
        let g = nested_grammar();
        let text = doc();
        let mut inc = IncrementalParser::owned(g.clone());
        let _ = inc.parse_retained(&text).expect("initial parse");
        let (items0, leaves0, contained0) = inc.leaf_run_stats();
        assert!(
            items0 > 0 && leaves0 > 0 && contained0,
            "the full parse must seed the leaf channel (items {items0}, leaves {leaves0}, contained {contained0})"
        );
        assert_eq!(
            inc.leaf_stash.len(),
            inc.spine_runs.len(),
            "the leaf runs pair 1:1 with the spine runs"
        );

        // A space before dep2's value lands on a leaf BOUNDARY (the
        // ws leaf ends there, the value starts there): no straddling
        // leaf, so the deep probe re-derives the item.
        let pkg20 = text.find("\"pkg20\"").expect("pkg20");
        let val_pos = text[pkg20..].find("\"v2\"").expect("v2") + pkg20;
        let mut edited = text[..val_pos].to_string();
        edited.push(' ');
        edited.push_str(&text[val_pos..]);
        let result = inc
            .parse_with_edit_retained(&edited, Edit::insert(val_pos, 1))
            .expect("incremental parse");
        assert!(inc.spliced_deep() >= 1, "the deep surgery must run");
        let expected = full_strings(&g, &edited);
        let mut got = Vec::new();
        walk_strings(&result.ast, inc.retained_arena(), &edited, &mut got);
        assert_eq!(got, expected, "the deep-spliced tree diverged");

        // The deep run holding the edit: body 9 (inner_body), the item
        // whose span contains the value in the NEW coordinates.
        let (ri, item_idx, pd) = inc
            .spine_runs
            .iter()
            .enumerate()
            .find_map(|(ri, (b, _, _, items))| {
                (*b == 9).then(|| {
                    items
                        .iter()
                        .enumerate()
                        .find(|(_, &(p, e))| {
                            (p as usize) <= val_pos + 1 && (e as usize) > val_pos + 1
                        })
                        .map(|(k, &(p, _))| (ri, k, p as usize))
                })?
            })
            .expect("the deep run containing the edit");
        // The item tree: root → outer_first → outer_list[19] (pkg0 is
        // the list's first member, held outside the repetition) →
        // outer_member → inner_obj → inner_first → inner_list[k].
        let arena = inc.retained_arena();
        let mut node = result.ast.clone();
        for index in [2usize, 1, 19, 2, 4, 2, 1, item_idx] {
            node = child(arena, &node, index);
        }
        let mut refs = Vec::new();
        leaves_of(arena, &node, &mut refs);
        let frame = &inc.leaf_stash[ri].1[item_idx];
        let tree_spans: std::collections::BTreeSet<(u32, u32)> = refs
            .iter()
            .map(|&(o, l)| (o - pd as u32, o + l - pd as u32))
            .collect();
        // Every record names a leaf of the tree (a memo-served
        // wrapper's leaves carry no record — the `ws` before the key
        // sits wholly below the edit), and every leaf is in range.
        assert!(
            frame.iter().all(|&(_, s, e)| tree_spans.contains(&(s, e))),
            "the re-derived item's leaf run must describe its tree: {frame:?} vs {tree_spans:?}"
        );
        assert_eq!(
            tree_spans.first(),
            Some(&(0, 1)),
            "the item starts at the comma"
        );
        // The value leaf (after the inserted space: 11..15) resolves
        // to exactly one pure matcher: str_val (atom 7).
        let value_matchers: std::collections::BTreeSet<u16> = frame
            .iter()
            .filter(|&&(_, s, e)| (s, e) == (11, 15))
            .map(|&(a, _, _)| a)
            .collect();
        assert_eq!(
            value_matchers,
            [7].into_iter().collect(),
            "the value leaf's records must name only str_val"
        );

        // An edit INSIDE the value leaf (after its 'v') resolves to the
        // str_val atom (7) at the leaf's span.
        let leaf = token_leaf(
            &inc.leaf_stash,
            &g,
            arena,
            &LeafSite {
                run_idx: ri,
                item_idx,
                item_tree: &node,
                start: pd,
            },
            EditSpan {
                start: val_pos + 3,
                end_old: val_pos + 3,
                delta: 0,
            },
        );
        assert_eq!(
            leaf.map(|l| (l.atom, l.offset, l.length)),
            Some((7, val_pos + 1, 4)),
            "the straddling-leaf detection must resolve an in-leaf edit"
        );
        // The boundary edit itself has no straddling leaf.
        assert!(
            token_leaf(
                &inc.leaf_stash,
                &g,
                arena,
                &LeafSite {
                    run_idx: ri,
                    item_idx,
                    item_tree: &node,
                    start: pd,
                },
                EditSpan {
                    start: val_pos,
                    end_old: val_pos,
                    delta: 0,
                },
            )
            .is_none(),
            "a boundary edit must fall back to the deep probe"
        );
    }

    /// Structural equality of two trees in different arenas.
    fn same_tree(a: &AstArena, x: &AstNode, b: &AstArena, y: &AstNode) -> bool {
        match (x, y) {
            (
                AstNode::InputRef {
                    offset: xo,
                    length: xl,
                },
                AstNode::InputRef {
                    offset: yo,
                    length: yl,
                },
            ) => xo == yo && xl == yl,
            (AstNode::StringRef { pool_index: xs }, AstNode::StringRef { pool_index: ys }) => {
                a.get_string(*xs as usize) == b.get_string(*ys as usize)
            }
            (
                AstNode::Array {
                    pool_index: xp,
                    length: xl,
                },
                AstNode::Array {
                    pool_index: yp,
                    length: yl,
                },
            ) => {
                xl == yl
                    && a.get_array(*xp as usize, *xl as usize)
                        .into_iter()
                        .zip(b.get_array(*yp as usize, *yl as usize))
                        .all(|(xc, yc)| same_tree(a, &xc, b, &yc))
            }
            (
                AstNode::Hash {
                    pool_index: xp,
                    length: xl,
                },
                AstNode::Hash {
                    pool_index: yp,
                    length: yl,
                },
            ) => {
                let xs = a.get_hash_items(*xp as usize, *xl as usize);
                let ys = b.get_hash_items(*yp as usize, *yl as usize);
                xs.len() == ys.len()
                    && xs
                        .into_iter()
                        .zip(ys)
                        .all(|((xk, xv), (yk, yv))| xk == yk && same_tree(a, &xv, b, &yv))
            }
            (AstNode::Nil, AstNode::Nil) => true,
            _ => false,
        }
    }

    /// The two-width identity (the token path's contract, #796 slice 4):
    /// across an edit script, the token-width surgery's tree equals the
    /// deep probe's tree equals a full parse's — the token path engages
    /// on in-leaf edits, boundary edits still take the probe, and the
    /// leaf channel's maintenance keeps the token path live across
    /// consecutive edits of one item.
    #[test]
    fn the_token_width_splice_equals_the_deep_splice() {
        let g = nested_grammar();
        let text = doc();
        // Each step resolves its edit against the CURRENT input: (offset,
        // old length, replacement) — the whole script stays parseable.
        // Anchors ride the key, never the value's text (edits change it).
        fn pkg(s: &str, n: usize) -> usize {
            s.find(&format!("\"pkg{n}\"")).expect("pkg")
        }
        /// The value's opening quote after `"dep{m}"`, past the colon
        /// and whatever whitespace stands there now.
        fn value(s: &str, n: usize, m: usize) -> usize {
            let key = format!("\"dep{m}\"");
            let at = s[pkg(s, n)..].find(&key).expect("dep") + pkg(s, n) + key.len();
            let rest = &s[at..];
            let colon = rest.find(':').expect("colon");
            let after = &rest[colon + 1..];
            at + colon + 1 + (after.len() - after.trim_start().len())
        }
        type Step = Box<dyn Fn(&str) -> (usize, usize, String)>;
        // Every target is dep1/dep2 — list members (dep0 sits outside
        // the inner list and takes the level-0 bridge, not the deep path).
        let script: Vec<(&str, Step)> = vec![
            (
                "replace a whole leaf",
                Box::new(|s| (value(s, 20, 2), 4, "\"v2-rc1\"".into())),
            ),
            (
                "type inside it",
                Box::new(|s| (value(s, 20, 2) + 5, 0, "x".into())),
            ),
            (
                "same-width replace inside it",
                Box::new(|s| (value(s, 20, 2) + 1, 1, "w".into())),
            ),
            (
                "delete inside it",
                Box::new(|s| (value(s, 20, 2) + 2, 3, "".into())),
            ),
            (
                "boundary: a space before the value",
                Box::new(|s| (value(s, 20, 2) - 1, 0, " ".into())),
            ),
            (
                "boundary: delete the space",
                Box::new(|s| (value(s, 20, 2) - 1, 1, "".into())),
            ),
            (
                "then type inside the value again",
                Box::new(|s| (value(s, 20, 2) + 2, 0, "9".into())),
            ),
            (
                "shrink a value to one char",
                Box::new(|s| (value(s, 30, 1), 4, "\"0\"".into())),
            ),
            (
                "type into the shrunken value",
                Box::new(|s| (value(s, 30, 1) + 1, 0, "7".into())),
            ),
            (
                "widen another value",
                Box::new(|s| (value(s, 5, 1), 4, "\"v1-longer\"".into())),
            ),
            (
                "span two leaves (the probe)",
                Box::new(|s| (value(s, 5, 1) - 1, 2, "\"".into())),
            ),
            (
                "the last package's last value",
                Box::new(|s| (value(s, 39, 2) + 3, 0, "z".into())),
            ),
        ];
        let mut token = IncrementalParser::owned(g.clone());
        token.set_token_fastpath(false);
        let mut probe = IncrementalParser::owned(g.clone());
        probe.set_token_splice(false);
        probe.set_token_fastpath(false);
        let mut input = text.clone();
        let _ = token.parse_retained(&input).expect("initial parse");
        let _ = probe.parse_retained(&input).expect("initial parse");
        for (step, (label, resolve)) in script.iter().enumerate() {
            let (offset, old_len, replacement) = resolve(&input);
            let mut next = input[..offset].to_string();
            next.push_str(&replacement);
            next.push_str(&input[offset + old_len..]);
            let edit = Edit::replace(offset, old_len, replacement.len());
            let mut reference = IncrementalParser::owned(g.clone());
            let r = reference
                .parse_retained(&next)
                .unwrap_or_else(|e| panic!("step {step} ({label}) at {offset}): full parse {e:?}"));
            let p = probe
                .parse_with_edit_retained(&next, edit)
                .unwrap_or_else(|e| {
                    panic!("step {step} ({label}) at {offset}): probe parse {e:?}")
                });
            let t = token
                .parse_with_edit_retained(&next, edit)
                .unwrap_or_else(|e| {
                    panic!("step {step} ({label}) at {offset}): token parse {e:?}")
                });
            assert!(
                same_tree(
                    token.retained_arena(),
                    &t.ast,
                    probe.retained_arena(),
                    &p.ast
                ),
                "step {step} ({label}): the token-width tree diverged from the deep probe's"
            );
            assert!(
                same_tree(
                    token.retained_arena(),
                    &t.ast,
                    reference.retained_arena(),
                    &r
                ),
                "step {step} ({label}): the token-width tree diverged from the full parse"
            );
            input = next;
        }
        // spliced_deep counts every deep surgery, token form included.
        let (deep, tok) = (token.spliced_deep(), token.spliced_token());
        assert_eq!(
            tok, 9,
            "nine in-leaf steps take the token path (deep {deep}, token {tok})"
        );
        assert_eq!(
            deep - tok,
            3,
            "three boundary/spanning steps take the probe (deep {deep}, token {tok})"
        );
        assert_eq!(
            probe.spliced_deep(),
            12,
            "the probe-only session takes the probe for every step"
        );
        assert_eq!(probe.spliced_token(), 0);
    }

    /// A frame after a token-width step is exact or empty (rs#917): the
    /// straddling leaf's records end at `le + delta`, the records from
    /// its end on shift, the ones before it stay. A record that meets the
    /// leaf without being it (a dead attempt wider than the leaf) has no
    /// known span on the new input — the run drops, and the probe
    /// re-records the item.
    #[test]
    fn a_token_width_step_leaves_the_frame_exact_or_empty() {
        type Item = crate::portable::parser::LeafRecordItem;
        let frame: [Item; 4] = [(1, 0, 3), (1, 5, 9), (2, 5, 9), (3, 9, 10)];
        assert_eq!(
            shifted_frame(&frame, 5, 9, -1),
            Some(vec![(1, 0, 3), (1, 5, 8), (2, 5, 8), (3, 8, 9)])
        );
        assert_eq!(
            shifted_frame(&[(1, 0, 3), (4, 4, 9), (1, 5, 9)], 5, 9, -1),
            None,
            "a dead attempt over the leaf's start drops the run"
        );

        // The run form: the replaced leaves 5..7 and 7..9 tile the edit,
        // one new leaf takes their place, the tail shifts.
        let run: [Item; 4] = [(1, 0, 3), (7, 5, 7), (7, 7, 9), (3, 9, 10)];
        assert_eq!(
            run_frame(&run, 7, &[(5, 8)], &[(5, 7), (7, 9)], 9, -1),
            Some(vec![(1, 0, 3), (7, 5, 8), (3, 8, 9)])
        );
        assert_eq!(
            run_frame(
                &[(1, 0, 3), (4, 4, 9), (7, 5, 7), (7, 7, 9)],
                7,
                &[(5, 8)],
                &[(5, 7), (7, 9)],
                9,
                -1
            ),
            None,
            "a record meeting the edited span unaccounted drops the run"
        );
        // The insertion form: nothing replaced, the boundary is the edit.
        assert_eq!(
            run_frame(&run, 7, &[(5, 6)], &[], 5, 1),
            Some(vec![
                (1, 0, 3),
                (7, 5, 6),
                (7, 6, 8),
                (7, 8, 10),
                (3, 10, 11)
            ])
        );
        assert_eq!(
            run_frame(&[(1, 0, 3), (4, 4, 9), (3, 9, 10)], 7, &[(5, 6)], &[], 5, 1),
            None,
            "a leaf across the insertion point has no exact span"
        );
    }
}

#[cfg(test)]
mod dynamic_session_tests {
    use super::*;
    use crate::portable::dynamic::{register_dynamic_callback, DynamicCallback, DynamicContext};

    struct PassthroughCallback;

    impl DynamicCallback for PassthroughCallback {
        fn resolve(&self, _ctx: &DynamicContext) -> Option<Atom> {
            Some(Atom::Str {
                pattern: "k=1\n".to_string(),
            })
        }
        fn description(&self) -> &str {
            "passthrough"
        }
    }

    /// Dynamic grammars are eligible for incremental sessions
    /// (parsanol-ruby#80 item 3): the walker's dynamic-dependent memo
    /// filter keeps retention sound, and a dynamic line's edit
    /// re-parses to the same tree as a full parse.
    #[test]
    fn dynamic_grammar_session_edit_matches_full_parse() {
        let cb_id = register_dynamic_callback(Box::new(PassthroughCallback));
        let mut g = Grammar::new();
        let dyn_line = g.add_atom(Atom::Dynamic { callback_id: cb_id });
        let rep = g.add_atom(Atom::Repetition {
            atom: dyn_line,
            min: 0,
            max: None,
            tag: crate::portable::grammar::RepetitionTag::Repetition,
        });
        g.root = rep;

        let doc = "k=1\nk=1\nk=1\n";
        let edited = "k=1\nk=1\n";

        let mut inc = IncrementalParser::owned(g.clone());
        let mut arena = AstArena::new();
        inc.parse(doc, &mut arena).expect("initial dynamic parse");

        let mut arena = AstArena::new();
        let result = inc
            .parse_with_edit(edited, &mut arena, Edit::delete(8, 4))
            .expect("dynamic incremental parse");

        // Tree parity with a full parse of the edited input.
        let mut arena2 = AstArena::new();
        let mut full = crate::portable::parser::PortableParser::new(&g, edited, &mut arena2);
        let full_tree = full.parse().expect("full parse");
        assert_eq!(
            format!("{:?}", result.ast),
            format!("{full_tree:?}"),
            "arena-free comparison: both trees are InputRef/Array shapes"
        );
    }
}

/// The arena's container record behind the leaf-table repair (#798,
/// tranches a and b): the session keeps a record per container of its
/// retained tree, the repair's phase-2 probes read it instead of
/// descending, and both the record and the tree are held against a cold
/// parse on every tier — the token-width fast path, the token surgery,
/// the deep surgery's in-place patch, the bridge, a pool compaction and a
/// cold arena restart.
#[cfg(test)]
mod container_record_tests {
    use super::*;

    /// A JSON-shaped list whose spine items carry a certified string
    /// kernel: `"s0","s1",` ... (the fast path's grammar).
    fn string_list_grammar() -> Grammar {
        let mut g = Grammar::new();
        let quote = g.add_atom(Atom::Str {
            pattern: "\"".to_string(),
        });
        let plain = g.add_atom(Atom::Re {
            pattern: "[^\"\\\\]".to_string(),
        });
        let esc = g.add_atom(Atom::Str {
            pattern: "\\".to_string(),
        });
        let n = g.add_atom(Atom::Str {
            pattern: "n".to_string(),
        });
        let escape_pair = g.add_atom(Atom::Sequence {
            atoms: vec![esc, n],
        });
        let interior = g.add_atom(Atom::Alternative {
            atoms: vec![plain, escape_pair],
        });
        let rep = g.add_atom(Atom::Repetition {
            atom: interior,
            min: 0,
            max: None,
            tag: crate::portable::grammar::RepetitionTag::Repetition,
        });
        let body = g.add_atom(Atom::Sequence {
            atoms: vec![quote, rep, quote],
        });
        let string = g.add_atom(Atom::Named {
            name: "string".to_string(),
            atom: body,
        });
        let comma = g.add_atom(Atom::Str {
            pattern: ",".to_string(),
        });
        let item = g.add_atom(Atom::Sequence {
            atoms: vec![string, comma],
        });
        let root = g.add_atom(Atom::Repetition {
            atom: item,
            min: 0,
            max: None,
            tag: crate::portable::grammar::RepetitionTag::Repetition,
        });
        g.root = root;
        g
    }

    /// A recursive object grammar: the SAME member list at every nesting
    /// level (the deep surgery's premise).
    fn nested_grammar() -> Grammar {
        use crate::portable::parser_dsl::{self as d, GrammarBuilder, ParsletExt as _};
        let ws = || d::dynamic(d::re(r"[ \n]*"));
        let string = || d::dynamic(d::re(r#""[a-z0-9-]+""#));
        let member = d::seq([
            ws(),
            string(),
            ws(),
            d::dynamic(d::str(":")),
            ws(),
            d::dynamic(d::ref_("value")),
        ]);
        let object = d::seq([
            d::dynamic(d::str("{")),
            ws(),
            d::dynamic(d::ref_("member").repeat(0, None)),
            ws(),
            d::dynamic(d::str("}")),
        ]);
        let value = d::choice([string(), d::dynamic(d::ref_("object"))]);
        GrammarBuilder::new()
            .rule("document", d::ref_("object"))
            .rule("member", member)
            .rule("object", object)
            .rule("value", value)
            .build()
    }

    /// `objects` top-level members, each nesting three objects deep; the
    /// leaf strings carry their coordinates.
    fn nested_doc(objects: usize) -> String {
        let mut out = String::from("{\n");
        for a in 0..objects {
            out.push_str(&format!("\"a{a}\": {{\n"));
            for b in 0..3 {
                out.push_str(&format!("  \"b{a}{b}\": {{\n"));
                for c in 0..3 {
                    out.push_str(&format!("    \"c{a}{b}{c}\": {{\n"));
                    out.push_str(&format!("      \"d0\": \"x0-{a}{b}{c}\"\n"));
                    out.push_str(&format!("      \"d1\": \"x1-{a}{b}{c}\"\n"));
                    out.push_str("    }\n");
                }
                out.push_str("  }\n");
            }
            out.push_str("}\n");
        }
        out.push('}');
        out
    }

    /// The tree's identity: its shape, its keys and tags, and every
    /// leaf's exact bytes — never a pool index.
    fn signature(arena: &AstArena, node: &AstNode, input: &str, out: &mut Vec<String>) {
        match node {
            AstNode::InputRef { offset, length } => out.push(
                input
                    .get(*offset as usize..(*offset + *length) as usize)
                    .map(str::to_string)
                    .unwrap_or_else(|| format!("<{offset}+{length}>")),
            ),
            AstNode::Array { pool_index, length } => {
                out.push("[".to_string());
                for child in arena.array_iter(*pool_index as usize, *length as usize) {
                    signature(arena, child, input, out);
                }
                out.push("]".to_string());
            }
            AstNode::Hash { pool_index, length } => {
                out.push("{".to_string());
                for (key, value) in arena.get_hash_items(*pool_index as usize, *length as usize) {
                    out.push(key);
                    signature(arena, &value, input, out);
                }
                out.push("}".to_string());
            }
            AstNode::StringRef { pool_index } => {
                out.push(arena.get_string(*pool_index as usize).to_string())
            }
            other => out.push(format!("{other:?}")),
        }
    }

    /// A cold full parse of `input` — the reference side of the identity.
    fn cold_signature(grammar: &Grammar, input: &str) -> Result<Vec<String>, ParseError> {
        let mut arena = AstArena::new();
        let root =
            crate::portable::parser::PortableParser::new(grammar, input, &mut arena).parse()?;
        let mut out = Vec::new();
        signature(&arena, &root, input, &mut out);
        Ok(out)
    }

    /// The tree's containers in pre-order, each with the slot of the one
    /// holding it.
    fn containers_of(
        arena: &AstArena,
        node: &AstNode,
        parent: Option<u32>,
        out: &mut Vec<(AstNode, Option<u32>)>,
    ) {
        let slot = match node {
            AstNode::Array { pool_index, .. } => Some(*pool_index),
            AstNode::Hash { pool_index, .. } => Some(*pool_index | AstArena::INDEX_HASH),
            _ => None,
        };
        if let Some(slot) = slot {
            out.push((node.clone(), parent));
            match node {
                AstNode::Array { pool_index, length } => {
                    for child in arena.array_iter(*pool_index as usize, *length as usize) {
                        containers_of(arena, child, Some(slot), out);
                    }
                }
                AstNode::Hash { pool_index, length } => {
                    for child in arena.hash_values(*pool_index as usize, *length as usize) {
                        containers_of(arena, child, Some(slot), out);
                    }
                }
                _ => {}
            }
        }
    }

    /// Every container of the session's tree answers from its record with
    /// the descent's span, and its parent link is the tree's own — unless
    /// another live tree holds the container too, which the record says.
    fn assert_records(inc: &mut IncrementalParser<'_>) -> usize {
        let root = inc.last_root.clone().expect("a retained tree");
        let mut nodes = Vec::new();
        containers_of(&inc.output_arena, &root, None, &mut nodes);
        assert!(
            !nodes.is_empty(),
            "the tree holds containers for the records to bound"
        );
        for (node, parent) in &nodes {
            let record = inc.output_arena.container_span(node);
            let descended = region_span(&inc.output_arena, node);
            match record {
                ContainerSpan::Span(lo, hi) => {
                    assert_eq!(Some((lo, hi)), descended, "the record of {node:?}")
                }
                ContainerSpan::Leafless => {
                    assert_eq!(None, descended, "the record of {node:?}")
                }
                ContainerSpan::Unknown => panic!("no record answers for {node:?}"),
            }
            let (rec_parent, .., forked) = inc
                .output_arena
                .container_record_of(node)
                .expect("a record per container");
            if let Some(parent) = parent {
                assert!(
                    rec_parent == *parent || forked,
                    "the parent link of {node:?} is {rec_parent}, the tree's is {parent}"
                );
            }
        }
        nodes.len()
    }

    /// The leaf table after a step against a whole-tree seed of the
    /// same tree, row for row on (offset, length, slot). Returns the row
    /// count, the live leaves the table lacks a row for, and the dead
    /// rows it kept. Rows on one offset -- a zero-width leaf beside
    /// another -- take no canonical order, so the rows compare sorted.
    fn table_against_seed(inc: &mut IncrementalParser<'_>) -> (usize, usize, usize) {
        use crate::portable::token_leaf::{LeafRow, LeafTable};
        let mut leaves = Vec::new();
        leaf_slots_of(
            &inc.output_arena,
            inc.last_root.as_ref().expect("a retained tree"),
            &mut leaves,
        );
        let cert = inc.cert.clone();
        let seed = LeafTable::seed(leaves, &inc.seed_records(), |atom| cert.slot(atom));
        let sorted = |rows: &[LeafRow]| {
            let mut rows: Vec<_> = rows
                .iter()
                .map(|row| (row.offset, row.length, row.slot))
                .collect();
            rows.sort_unstable();
            rows
        };
        let had = sorted(&inc.leaf_table.effective_rows());
        let want = sorted(&seed.effective_rows());
        let absent = |of: &[(u32, u32, u32)], from: &[(u32, u32, u32)]| {
            of.iter()
                .filter(|key| from.binary_search(key).is_err())
                .count()
        };
        (had.len(), absent(&want, &had), absent(&had, &want))
    }

    struct Lcg(u64);

    impl Lcg {
        fn next(&mut self) -> u64 {
            self.0 = self
                .0
                .wrapping_mul(6364136223846793005)
                .wrapping_add(1442695040888963407);
            self.0 >> 33
        }

        fn below(&mut self, n: usize) -> usize {
            (self.next() % n as u64) as usize
        }

        fn boundary(&mut self, text: &str) -> usize {
            let mut at = self.below(text.len() + 1);
            while !text.is_char_boundary(at) {
                at = self.below(text.len() + 1);
            }
            at
        }
    }

    /// A random edit at a character boundary: one character inserted, one
    /// to three deleted, or one replaced.
    fn random_edit(text: &str, rng: &mut Lcg) -> (Edit, String) {
        let at = rng.boundary(text);
        let kind = rng.below(3);
        let mut letter = || ['x', 'q', '9', '-', '0'][rng.below(5)].to_string();
        let room = text.len() - at;
        if kind == 0 || room == 0 {
            let inserted = letter();
            (Edit::insert(at, inserted.len()), inserted)
        } else if kind == 1 {
            let len = 1 + rng.below(2).min(room - 1);
            (Edit::delete(at, len), String::new())
        } else {
            let inserted = letter();
            (Edit::replace(at, 1, inserted.len()), inserted)
        }
    }

    fn edited(text: &str, edit: &Edit, inserted: &str) -> String {
        let mut out = String::from(&text[..edit.offset]);
        out.push_str(inserted);
        out.push_str(&text[edit.offset + edit.old_length..]);
        out
    }

    /// What one randomized stream covered.
    #[derive(Debug, Default)]
    struct Tiers {
        steps: usize,
        refused: usize,
        /// The table rows the seed check saw, summed over the steps.
        rows: usize,
        /// The dead rows the table kept (a row the tree lacks).
        kept: usize,
        fastpath: usize,
        token: usize,
        deep: usize,
        spliced: usize,
        compacted: usize,
        /// The repair's probes: record reads, descents, contradictions.
        probes: [usize; 3],
    }

    /// `edits` random edits through one session. After every step the
    /// tree is a cold parse of the same text and every record is the
    /// descent's. A text the grammar rejects never reaches the session.
    /// Returns the per-step identities (the A/B arm compares them).
    fn run_stream(
        grammar: &Grammar,
        text: &str,
        edits: usize,
        seed: u64,
        records: bool,
    ) -> (Vec<String>, Tiers) {
        let mut inc = IncrementalParser::owned(grammar.clone());
        inc.set_token_fastpath(true);
        inc.set_container_span_probe(records);
        let mut text = text.to_string();
        inc.parse_retained(&text).expect("the initial parse");
        assert_records(&mut inc);
        let mut rng = Lcg(0x9E37_79B9_7F4A_7C15 ^ seed.wrapping_mul(0xA24B_AED4_963E_E407));
        let mut identities = Vec::new();
        let mut tiers = Tiers::default();
        while tiers.steps < edits {
            let (edit, inserted) = random_edit(&text, &mut rng);
            let next = edited(&text, &edit, &inserted);
            // The stream stays on documents the grammar accepts.
            if cold_signature(grammar, &next).is_err() {
                tiers.refused += 1;
                continue;
            }
            inc.parse_with_edit_retained(&next, edit)
                .expect("the incremental parse of an accepted text");
            let mut identity = Vec::new();
            signature(
                &inc.output_arena,
                inc.last_root.as_ref().expect("a retained tree"),
                &next,
                &mut identity,
            );
            let cold = cold_signature(grammar, &next).ok();
            if cold.as_ref() != Some(&identity) {
                let diff = identity
                    .iter()
                    .zip(cold.iter().flatten())
                    .position(|(a, b)| a != b)
                    .unwrap_or_else(|| identity.len().min(cold.as_ref().map_or(0, Vec::len)));
                panic!(
                    "step {}: edit {edit:?} (inserted {inserted:?}) diverges at {diff}: incremental {:?}, cold {:?}",
                    tiers.steps,
                    identity.get(diff),
                    cold.iter().flatten().nth(diff),
                );
            }
            assert_records(&mut inc);
            let (rows, missing, kept) = table_against_seed(&mut inc);
            assert_eq!(
                missing, 0,
                "step {}: a live leaf without its row",
                tiers.steps
            );
            tiers.rows += rows;
            tiers.kept += kept;
            identities.push(identity.join("\u{1}"));
            text = next;
            tiers.steps += 1;
        }
        tiers.fastpath = inc.spliced_fastpath();
        tiers.token = inc.spliced_token();
        tiers.deep = inc.spliced_deep();
        tiers.spliced = inc.spliced_parses();
        tiers.compacted = usize::from(inc.last_compact_cost_ns > 0);
        let (records, descents, mismatches) = inc.span_probe_stats();
        tiers.probes = [records, descents, mismatches];
        (identities, tiers)
    }

    /// The repair's probes read the records on a splice-heavy stream,
    /// every record answers what the descent does, and the lever changes
    /// no tree: the descent arm yields the same one, probe for probe.
    #[test]
    fn the_repair_probes_read_the_records_and_the_records_read_as_the_descent() {
        let grammar = nested_grammar();
        let text = nested_doc(5);
        assert!(
            !IncrementalParser::owned(grammar.clone()).container_span_probe(),
            "the record probe is opt-in"
        );
        let (with_records, tiers) = run_stream(&grammar, &text, 120, 0, true);
        let (by_descent, lever) = run_stream(&grammar, &text, 120, 0, false);
        eprintln!("records on: {tiers:?} | records off: {lever:?}");
        assert_eq!(with_records, by_descent, "the probe lever changes no tree");
        assert_eq!(with_records.len(), 120);
        assert!(tiers.spliced > 0, "the stream splices: {tiers:?}");
        assert!(
            tiers.token + tiers.deep > 0,
            "the stream rebuilds items: {tiers:?}"
        );
        let [records, descents, mismatches] = tiers.probes;
        let [off_records, off_descents, off_mismatches] = lever.probes;
        assert!(records > 0, "the repair read the records: {tiers:?}");
        assert_eq!((mismatches, off_mismatches), (0, 0));
        assert_eq!(off_records, 0, "the lever off reads no record");
        assert_eq!(
            off_descents, records + descents,
            "the lever swaps the probe, not the walk: on ({records}, {descents}) off {off_descents}"
        );
    }

    /// Seeded random edit streams over both grammars — insertions,
    /// deletions and replacements through the token-width fast path, the
    /// token surgery, the deep surgery's in-place patch and a pool
    /// compaction: the tree is the cold parse's after every step, and
    /// every record is the descent's. Seeds 21 and 30 are rs#917's: a
    /// stale run end naming the straddling item, and the lazy frame's
    /// layout for deletions that meet.
    #[test]
    fn random_edit_streams_keep_identity_and_the_records_exact() {
        let list: String = (0..60).map(|i| format!("\"s{i}\",")).collect();
        let cases: [(&str, Grammar, String); 2] = [
            ("string list", string_list_grammar(), list),
            ("nested objects", nested_grammar(), nested_doc(5)),
        ];
        for (name, grammar, text) in cases {
            let mut total = Tiers::default();
            for seed in [0u64, 5, 9, 21, 30] {
                let (identities, tiers) = run_stream(&grammar, &text, 120, seed, true);
                assert_eq!(identities.len(), 120, "{name}, seed {seed}");
                total.steps += tiers.steps;
                total.refused += tiers.refused;
                total.rows += tiers.rows;
                total.kept += tiers.kept;
                total.fastpath += tiers.fastpath;
                total.token += tiers.token;
                total.deep += tiers.deep;
                total.spliced += tiers.spliced;
                total.compacted += tiers.compacted;
                total.probes[0] += tiers.probes[0];
                total.probes[1] += tiers.probes[1];
                total.probes[2] += tiers.probes[2];
            }
            eprintln!("{name}: {total:?}");
            assert_eq!(
                total.probes[2], 0,
                "{name}: a record answer is the descent's"
            );
            assert!(
                total.rows > total.steps,
                "{name}: the seed check read every step's table"
            );
            if name == "nested objects" {
                assert!(total.probes[0] > 0, "{name}: the repair read the records");
                assert!(
                    total.token + total.deep > 0,
                    "{name}: the stream rebuilds an item in place"
                );
                assert!(total.compacted > 0, "{name}: a pool compaction ran");
                // The repair's known dead-row leak: a row the walk's
                // drop spans miss stays in the table (the diag
                // cross-check refuses and re-seeds; nothing does outside
                // a diag run). Pinned so a fix shows as a 0.
                assert_eq!(
                    total.kept, 166,
                    "{name}: dead rows the table kept over the stream"
                );
            } else {
                assert_eq!(total.kept, 0, "{name}: no dead row survives");
                assert!(
                    total.fastpath > 0,
                    "{name}: typing inside a kernel takes the fast path"
                );
            }
        }
    }

    /// The string list's kernel: typing inside the strings takes the
    /// token-width fast path — one leaf length written in place, no
    /// record touched — and the records stay the descent's.
    #[test]
    fn fast_path_steps_leave_the_records_exact() {
        let grammar = string_list_grammar();
        let text: String = (0..60).map(|i| format!("\"s{i}\",")).collect();
        let (_, tiers) = run_stream(&grammar, &text, 120, 0, true);
        eprintln!("string list fast path: {tiers:?}");
        assert!(tiers.fastpath > 0, "{tiers:?}");
        assert_eq!(tiers.probes[2], 0);
    }

    /// The budget guard's cold arena restart: the next edit is a full
    /// parse, the records start again with its tree, and later steps
    /// walk them.
    #[test]
    fn a_cold_arena_restart_restarts_the_records() {
        let grammar = nested_grammar();
        let mut text = nested_doc(4);
        let mut inc = IncrementalParser::owned(grammar.clone());
        inc.set_token_fastpath(true);
        inc.parse_retained(&text).expect("the initial parse");
        let mut rng = Lcg(0xD1B5_4A32_D192_ED03);
        let mut edits = 0;
        while edits < 6 {
            let (edit, inserted) = random_edit(&text, &mut rng);
            let next = edited(&text, &edit, &inserted);
            if cold_signature(&grammar, &next).is_err() {
                continue;
            }
            inc.parse_with_edit_retained(&next, edit)
                .expect("the incremental parse");
            text = next;
            edits += 1;
        }
        assert_records(&mut inc);
        // What `retained_parse` does past the arena budget.
        inc.output_arena = AstArena::new();
        inc.cache
            .retain(|entry| matches!(entry.node_tag, NodeTag::Nil | NodeTag::InputRef));
        inc.last_root = None;
        inc.body_chain.clear();
        inc.pool_seeded = false;
        inc.pool_live_estimate = 0;
        assert!(!inc.output_arena.containers_tracked());
        let mut restarted = 0;
        while restarted < 4 {
            let (edit, inserted) = random_edit(&text, &mut rng);
            let next = edited(&text, &edit, &inserted);
            if cold_signature(&grammar, &next).is_err() {
                continue;
            }
            inc.parse_with_edit_retained(&next, edit)
                .expect("the incremental parse after the restart");
            let mut identity = Vec::new();
            signature(
                &inc.output_arena,
                inc.last_root.as_ref().expect("a retained tree"),
                &next,
                &mut identity,
            );
            assert_eq!(Some(identity), cold_signature(&grammar, &next).ok());
            assert!(
                inc.output_arena.containers_tracked(),
                "the records restart with the first tree after the restart"
            );
            assert!(assert_records(&mut inc) > 0);
            text = next;
            restarted += 1;
        }
    }

    /// The token-width deep surgery's regression gate (rs#917). The tenth
    /// edit deletes one byte after a member's closing brace. The ninth
    /// had edited inside that enclosing member, which moved every leaf
    /// span from there on — and the surgery read the member's
    /// UNMAINTAINED frame: the by-one-stale record named the closing
    /// brace as the edited leaf, the arena shift had landed that leaf on
    /// the stale record's shifted coordinates, and the run form removed
    /// it (the retained tree one leaf short of the cold parse's). The
    /// frame now drops with the edit that staled it: the tenth step
    /// derives the member instead of re-lexing, and every tree is the
    /// cold parse's.
    #[test]
    fn token_surgery_diverges_on_a_deletion_after_a_member_close() {
        let grammar = nested_grammar();
        let mut text = nested_doc(5);
        let mut inc = IncrementalParser::owned(grammar.clone());
        inc.set_token_fastpath(true);
        inc.parse_retained(&text).expect("the initial parse");
        let edits: [(usize, usize, usize, &str); 10] = [
            (177, 1, 1, "9"),
            (250, 2, 0, ""),
            (2838, 1, 0, ""),
            (2005, 0, 1, "0"),
            (1824, 1, 1, "9"),
            (1339, 1, 1, "0"),
            (1190, 1, 1, "x"),
            (2192, 1, 1, "-"),
            (2374, 1, 0, ""),
            (2445, 1, 0, ""),
        ];
        for (step, &(offset, old_length, new_length, inserted)) in edits.iter().enumerate() {
            let edit = Edit::new(offset, old_length, new_length);
            let next = edited(&text, &edit, inserted);
            inc.parse_with_edit_retained(&next, edit)
                .expect("the incremental parse");
            let mut identity = Vec::new();
            signature(
                &inc.output_arena,
                inc.last_root.as_ref().expect("a retained tree"),
                &next,
                &mut identity,
            );
            assert_eq!(
                cold_signature(&grammar, &next).ok(),
                Some(identity),
                "edit {step}: {edit:?}"
            );
            text = next;
        }
        // The staled frame is not consulted: the tenth step (its site's
        // frame dropped by the ninth) derives the member; the nine steps
        // before it re-lex one leaf each.
        assert_eq!(inc.spliced_token(), 9, "nine token re-lexes");
        assert_eq!(inc.spliced_deep(), 10, "ten deep surgeries");
    }

    /// The nesting walk's regression gate (rs#917). The twelfth edit
    /// deletes one byte inside a member: the run the step refreshed then
    /// carries the member's new end, and a second run recorded for the
    /// same list keeps the old one. The thirteenth deletes the byte right
    /// AFTER that member — the enclosing object's closing whitespace.
    /// The stale run alone claims a straddler there, and the probe's
    /// shift identity passes on it (`stale_end + delta == probe_end`):
    /// the surgery re-derived a member the edit never touched, and the
    /// whitespace leaf kept its old length. A candidate's item now has to
    /// reach the edit by its own last leaf: the walk stops a level short,
    /// the enclosing member is derived, and every tree is the cold
    /// parse's.
    #[test]
    fn a_stale_run_end_cannot_name_the_straddling_item() {
        let grammar = nested_grammar();
        let mut text = nested_doc(2);
        let mut inc = IncrementalParser::owned(grammar.clone());
        inc.set_token_fastpath(true);
        inc.parse_retained(&text).expect("the initial parse");
        let edits: [(usize, usize, usize, &str); 13] = [
            (114, 0, 1, "0"),
            (13, 2, 0, ""),
            (92, 1, 0, ""),
            (82, 1, 0, ""),
            (100, 0, 1, "-"),
            (55, 1, 0, ""),
            (164, 0, 1, "q"),
            (52, 0, 1, "-"),
            (175, 0, 1, "-"),
            (16, 1, 0, ""),
            (25, 1, 0, ""),
            (67, 1, 0, ""),
            (71, 1, 0, ""),
        ];
        for (step, &(offset, old_length, new_length, inserted)) in edits.iter().enumerate() {
            let edit = Edit::new(offset, old_length, new_length);
            let next = edited(&text, &edit, inserted);
            let (token, deep) = (inc.spliced_token(), inc.spliced_deep());
            inc.parse_with_edit_retained(&next, edit)
                .expect("the incremental parse");
            let mut identity = Vec::new();
            signature(
                &inc.output_arena,
                inc.last_root.as_ref().expect("a retained tree"),
                &next,
                &mut identity,
            );
            assert_eq!(
                cold_signature(&grammar, &next).ok(),
                Some(identity),
                "edit {step}: {edit:?}"
            );
            if step + 1 == edits.len() {
                // The stale run is not consulted: none of its item's
                // leaves re-lexed, and the member around it derived.
                assert_eq!(
                    inc.spliced_token(),
                    token,
                    "no leaf of the stale run's item re-lexed"
                );
                assert_eq!(
                    inc.spliced_deep(),
                    deep + 1,
                    "the enclosing member is derived"
                );
                assert_eq!(inc.deep_levels(), 2, "a level short of the stale run");
            }
            text = next;
        }
    }

    #[test]
    fn deferred_frame_edits_flush_before_no_shift_and_clear() {
        let grammar = string_list_grammar();
        let base: String = (0..60).map(|i| format!("\"s{i}\",")).collect();
        let mut text = base.clone();
        let mut inc = IncrementalParser::owned(grammar.clone());
        inc.set_token_fastpath(true);
        inc.parse_retained(&text).expect("initial parse");

        // Drive fast-path edits so deferred_frame_edits is non-empty:
        // one-byte type-ins strictly inside certified string leaves.
        let base_pos = text.find("s1\"").expect("string leaf") + 2;
        for (offset, ch) in ["9", "8", "7"].into_iter().enumerate() {
            let edit = Edit::new(base_pos + offset, 0, 1);
            let next = edited(&text, &edit, ch);
            inc.parse_with_edit_retained(&next, edit)
                .expect("fast-path edit");
            text = next;
        }
        assert!(inc.spliced_fastpath() > 0, "expected fast-path steps");
        assert!(
            !inc.deferred_frame_edits.is_empty(),
            "expected pending deferred frame edits"
        );

        // Two disjoint edits bypass single-region suffix shift and
        // enter prune_no_shift.
        let a_needle = "\"s1987\",";
        let b_needle = "\"s45\",";
        let p_a = text.find(a_needle).expect("first edited leaf");
        let p_b = text.rfind(b_needle).expect("second leaf");
        assert!(p_b > p_a + a_needle.len());
        let mut next = text.clone();
        next.replace_range(p_b..p_b + b_needle.len(), "\"s45-4321\",");
        next.replace_range(p_a..p_a + a_needle.len(), "\"xy\",");
        let edits = [
            Edit::new(p_a, a_needle.len(), 5),
            Edit::new(p_b, b_needle.len(), 11),
        ];
        inc.parse_with_edits_retained(&next, &edits)
            .expect("multi-region parse after deferred fast-path edits");
        assert!(inc.deferred_frame_edits.is_empty());
        let mut identity = Vec::new();
        signature(
            &inc.output_arena,
            inc.last_root.as_ref().expect("retained root"),
            &next,
            &mut identity,
        );
        assert_eq!(cold_signature(&grammar, &next).ok(), Some(identity));

        // Drive another fast-path edit, then clear() must drop any
        // deferred edits.
        let edit = Edit::new(p_a + 2, 0, 1);
        let next2 = edited(&next, &edit, "5");
        inc.parse_with_edit_retained(&next2, edit)
            .expect("post-no-shift edit");
        assert!(
            !inc.deferred_frame_edits.is_empty(),
            "expected deferred edit before clear"
        );
        inc.clear();
        assert!(inc.deferred_frame_edits.is_empty());
        inc.parse_retained(&base).expect("re-parse after clear");
        let mut cleared_id = Vec::new();
        signature(
            &inc.output_arena,
            inc.last_root.as_ref().expect("root after clear"),
            &base,
            &mut cleared_id,
        );
        assert_eq!(cold_signature(&grammar, &base).ok(), Some(cleared_id));
    }
}
