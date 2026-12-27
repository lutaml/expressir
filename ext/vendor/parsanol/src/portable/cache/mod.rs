//! Dense packrat cache for memoization
//!
//! This module provides a cache-friendly implementation of packrat memoization.
//! Unlike a HashMap, the dense array cache provides:
//!
//! - Better cache locality (linear memory access)
//! - O(1) lookup with linear probing
//! - Lower memory overhead (no pointer chasing)
//! - Predictable performance
//!
//! # Implementation Details
//!
//! The cache uses open addressing with linear probing:
//!
//! 1. **Slots array**: Maps hash to entry index (-1 for empty)
//! 2. **Entries array**: Stores cache entries contiguously
//!
//! Lookups use FNV-1a hash for speed, with linear probing to resolve collisions.
//!
//! # Cache Entry Packing
//!
//! Each `CacheEntry` inlines the AST node data directly (24 bytes), eliminating
//! the need for a separate `cached_nodes: Vec<AstNode>`. The node data consists
//! of a type tag and up to two u32 data fields, covering all node types:
//! Nil, StringRef, InputRef, Array, Hash.

use crate::portable::ast::AstNode;

mod frame;

use frame::EditFrame;
pub use frame::FrameEdit;

/// Tag identifying the type of cached AST node
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
#[repr(u8)]
pub enum NodeTag {
    /// Nil/null value
    #[default]
    Nil = 0,
    /// Reference to interned string in arena (data_a = pool_index)
    StringRef = 1,
    /// Reference to original input (data_a = offset, data_b = length)
    InputRef = 2,
    /// Array of child nodes (data_a = pool_index, data_b = length)
    Array = 3,
    /// Hash map (data_a = pool_index, data_b = length)
    Hash = 4,
}

impl NodeTag {
    /// Create from u8, returning None for invalid values
    #[inline]
    pub fn from_u8(v: u8) -> Option<Self> {
        match v {
            0 => Some(NodeTag::Nil),
            1 => Some(NodeTag::StringRef),
            2 => Some(NodeTag::InputRef),
            3 => Some(NodeTag::Array),
            4 => Some(NodeTag::Hash),
            _ => None,
        }
    }
}

/// A cached parse result with inlined node data (24 bytes)
///
/// Instead of storing an index into a separate `cached_nodes: Vec<AstNode>`,
/// the node data is packed directly into the entry. This eliminates the
/// separate Vec (saving ~24 bytes per entry for the Vec element + allocation
/// overhead) and avoids cloning on cache hits.
///
/// Layout: pos(4) + end_pos(4) + data_a(4) + data_b(4) + atom_id(2) + node_tag(1) + success(1) + generation(4) = 24
/// Top bit of `CacheEntry::generation`: the entry's node data lives
/// in the owning parser's snapshot arena and survives across parses.
pub const SNAPSHOT_BIT: u32 = 1 << 31;

/// Bit 29 of `generation`: the entry is retained-persistent — the
/// retained family's identity "adopt" marked it (exempt from
/// arena-generation checks) while its node indices stay in the
/// session's persistent OUTPUT arena, not the snapshot arena.
pub const RETAINED_PERSISTENT_BIT: u32 = 1 << 29;

/// Bit 30 of `generation`: the entry was computed under consume_all
/// semantics (root incomplete-consumption threading). A consume_all
/// result must never replay for a non-consume_all lookup of the same
/// (pos, atom) — the acceptance differs by definition.
pub const CONSUME_ALL_BIT: u32 = 1 << 30;

///
/// Top bit of `generation` marks a snapshot entry: node data lives in
/// the owning parser's snapshot arena and survives across parses.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[repr(C)]
pub struct CacheEntry {
    /// Position in input
    pub pos: u32,
    /// End position (if success)
    pub end_pos: u32,
    /// Node data field A (pool_index or offset, depending on node_tag)
    pub node_data_a: u32,
    /// Node data field B (length, depending on node_tag)
    pub node_data_b: u32,
    /// Atom ID in grammar
    pub atom_id: u16,
    /// Type of cached node
    pub node_tag: NodeTag,
    /// Whether the parse succeeded
    pub success: bool,
    /// Arena generation at time of cache entry creation
    /// Used to invalidate entries when arena is rolled back. The top
    /// bit marks a snapshot entry: node indices refer to the owner's
    /// snapshot arena (stable across parses), not the live one.
    pub generation: u32,
}

impl Default for CacheEntry {
    fn default() -> Self {
        Self {
            pos: 0,
            end_pos: 0,
            node_data_a: 0,
            node_data_b: 0,
            atom_id: 0,
            node_tag: NodeTag::Nil,
            success: false,
            generation: 0,
        }
    }
}

impl CacheEntry {
    /// Create a new cache entry from an AstNode
    #[inline]
    pub fn from_node(
        pos: u32,
        atom_id: u16,
        end_pos: u32,
        node: &AstNode,
        generation: u32,
    ) -> Self {
        let (tag, data_a, data_b) = match node {
            AstNode::Nil => (NodeTag::Nil, 0, 0),
            AstNode::StringRef { pool_index } => (NodeTag::StringRef, *pool_index, 0),
            AstNode::InputRef { offset, length } => (NodeTag::InputRef, *offset, *length),
            AstNode::Array { pool_index, length } => (NodeTag::Array, *pool_index, *length),
            AstNode::Hash { pool_index, length } => (NodeTag::Hash, *pool_index, *length),
            // Bool, Int, Float shouldn't be cached (scalar types returned directly)
            _ => (NodeTag::Nil, 0, 0),
        };
        Self {
            pos,
            end_pos,
            node_data_a: data_a,
            node_data_b: data_b,
            atom_id,
            node_tag: tag,
            success: true,
            generation,
        }
    }

    /// Whether this entry's node data refers to the snapshot arena
    /// (valid across parses) rather than the live parse arena.
    #[inline]
    pub fn is_snapshot(&self) -> bool {
        self.generation & SNAPSHOT_BIT != 0
    }

    /// Whether this entry was computed under consume_all semantics.
    #[inline]
    pub fn is_consume_all(&self) -> bool {
        self.generation & CONSUME_ALL_BIT != 0
    }

    /// Tag the entry as computed under consume_all semantics.
    #[inline]
    pub fn set_consume_all(&mut self, consume_all: bool) {
        if consume_all {
            self.generation |= CONSUME_ALL_BIT;
        }
    }

    /// Mark the entry as snapshot-backed and point its node data at
    /// the snapshot arena.
    #[inline]
    pub fn make_snapshot(&mut self, data_a: u32, data_b: u32) {
        self.node_data_a = data_a;
        self.node_data_b = data_b;
        self.generation |= SNAPSHOT_BIT;
    }

    /// Mark the entry as retained-persistent: exempt from
    /// arena-generation checks like a snapshot entry, but its node
    /// indices stay in the session's persistent OUTPUT arena (the
    /// retained family's identity "adopt" — the arena is
    /// session-owned, so pool-backed nodes need no copy).
    #[inline]
    pub fn make_retained_persistent(&mut self, data_a: u32, data_b: u32) {
        self.node_data_a = data_a;
        self.node_data_b = data_b;
        self.generation |= RETAINED_PERSISTENT_BIT;
    }

    /// Whether this entry is exempt from arena-generation checks
    /// because its node data lives in a stable session arena — the
    /// snapshot arena (SNAPSHOT_BIT) or the retained session's
    /// persistent output arena (RETAINED_PERSISTENT_BIT).
    #[inline]
    pub fn is_arena_persistent(&self) -> bool {
        self.generation & (SNAPSHOT_BIT | RETAINED_PERSISTENT_BIT) != 0
    }

    /// Whether this entry's node indices refer to the retained
    /// session's OUTPUT arena (pool compaction must mark and remap
    /// these; true snapshot entries live elsewhere and are skipped).
    #[inline]
    pub fn is_retained_persistent(&self) -> bool {
        self.generation & RETAINED_PERSISTENT_BIT != 0
    }

    /// Create a failed cache entry
    #[inline]
    pub fn failure(pos: u32, atom_id: u16) -> Self {
        Self {
            pos,
            end_pos: pos,
            node_data_a: 0,
            node_data_b: 0,
            atom_id,
            node_tag: NodeTag::Nil,
            success: false,
            generation: 0, // Failures don't reference arena data
        }
    }

    /// Reconstruct an AstNode from the inlined data
    #[inline]
    pub fn to_node(&self) -> AstNode {
        match self.node_tag {
            NodeTag::Nil => AstNode::Nil,
            NodeTag::StringRef => AstNode::StringRef {
                pool_index: self.node_data_a,
            },
            NodeTag::InputRef => AstNode::InputRef {
                offset: self.node_data_a,
                length: self.node_data_b,
            },
            NodeTag::Array => AstNode::Array {
                pool_index: self.node_data_a,
                length: self.node_data_b,
            },
            NodeTag::Hash => AstNode::Hash {
                pool_index: self.node_data_a,
                length: self.node_data_b,
            },
        }
    }
}

pub(crate) fn frame_diag() -> bool {
    static ON: std::sync::OnceLock<bool> = std::sync::OnceLock::new();
    *ON.get_or_init(|| std::env::var("PARG_FRAME_DIAG").is_ok())
}

/// A frame compaction in progress, advanced in bounded entry slices
/// across fast-path steps. The frame's edits are complete when it
/// starts; `entries` is rewritten in place (write <= read) and
/// truncated at the end. No cache-wide operation may run while one is
/// pending (`begin_edit`, `insert`, the retention and the explicit
/// compactors finish it first).
#[derive(Clone)]
struct FrameCompaction {
    frame: EditFrame,
    dense: Vec<i32>,
    idx_frame: Vec<(u32, u32)>,
    idx_cur: Vec<(u32, u32)>,
    idx_s: usize,
    first_fresh: usize,
    lo_cur: u32,
    lo_frame: u32,
    monotone: bool,
    entries_len: usize,
    read: usize,
    write: usize,
    s: usize,
    dead_below_tail: usize,
    spent_ns: u64,
}

impl FrameCompaction {
    fn new(mut frame: EditFrame, mut dense: Vec<i32>, entries_len: usize) -> Self {
        frame.fill_dense_to_cur(&mut dense);
        let first_fresh = frame.first_fresh();
        let (lo_cur, lo_frame) = frame.lowest_kill_starts();
        let monotone = frame.before_monotone();
        let mut idx_frame = Vec::new();
        let mut idx_cur = Vec::new();
        if monotone {
            frame.merge_kill_intervals(0, &mut idx_frame, &mut idx_cur);
        }
        Self {
            frame,
            dense,
            idx_frame,
            idx_cur,
            idx_s: 0,
            first_fresh,
            lo_cur,
            lo_frame,
            monotone,
            entries_len,
            read: 0,
            write: 0,
            s: 0,
            dead_below_tail: 0,
            spent_ns: 0,
        }
    }
}

/// Dense packrat cache with linear probing
#[derive(Clone)]
pub struct DenseCache {
    /// Hash table: maps (hash % capacity) -> entry index
    /// -1 means empty slot
    slots: Vec<i32>,

    /// Cache entries (stored contiguously for cache efficiency)
    entries: Vec<CacheEntry>,

    /// Number of slots in the hash table
    capacity: usize,

    /// Load factor threshold (0.0 to 1.0)
    load_factor: f64,

    /// Maximum entries to store (caps memory usage)
    max_entries: usize,

    /// Statistics
    hits: u64,
    misses: u64,

    /// Number of entries dropped due to max_entries cap
    drops: u64,

    /// Entries the last retain pass dropped (diagnostic for the
    /// retention-band diet: the scan's cost is justified by this).
    pub last_retain_drops: usize,

    /// First index of the CURRENT parse's inserts. Pre-parse survivors
    /// (below the tail) satisfy the post-parse keep predicate
    /// geometrically — they passed `below || shiftable` before the
    /// parse, the shift moved `shiftable` entries to `pos >= floor`,
    /// and no failures survive a parse end — so the post-parse
    /// retention only has to examine this window: the fresh failures
    /// and fresh straddlers. `seal_retained` marks the boundary before
    /// a parse; `retain_adopt_marked` consumes the window and re-seals.
    tail_base: usize,

    /// Diagnostic: when armed, `get_ca` prints every miss (the deep
    /// probe's cold-derivation trace). Never set in production paths.
    pub(crate) trace_misses: bool,

    /// The lazy edit frame: while set, every key in the table is a
    /// FRAME coordinate (the document's, at the frame's opening) and
    /// lookups translate; the straddlers of the frame's edits stay in
    /// the table masked. `begin_edit` opens it, `compact_frame`
    /// re-keys the table to current coordinates and closes it.
    frame: Option<EditFrame>,

    /// A frame compaction being advanced in slices (see
    /// [`Self::advance_frame_compaction`]).
    compaction: Option<FrameCompaction>,

    /// The dense translation buffer reused across frame compactions
    /// (moved into the compaction state while a sliced one runs).
    dense_buf: Vec<i32>,

    /// Diagnostic: the last frame compaction's wall cost.
    last_frame_compact_ns: u64,

    /// The translated copy a framed hit returns (a reference into the
    /// table would carry frame coordinates).
    frame_hit: CacheEntry,
}

impl Default for DenseCache {
    fn default() -> Self {
        Self::new(4096)
    }
}

impl DenseCache {
    /// The bounded memo window for large inputs (`for_input` clamps its
    /// sizing to this). Entries are appended in parse order, so a cap hit
    /// recycles the oldest half and keeps the newest half — the slice the
    /// backtracking parse is still revisiting. Window-sized tables stay
    /// cache-resident, which is what makes probes cheap on linear-scan
    /// corpora (see `for_input`).
    pub const WORKING_WINDOW_ENTRIES: usize = 1 << 16;

    /// Create a new cache with estimated capacity
    #[inline]
    pub fn new(estimated_entries: usize) -> Self {
        // Round up to power of 2 for fast modulo
        let capacity = estimated_entries.next_power_of_two().max(16);
        // Cap entries at capacity * load_factor to prevent unbounded growth
        let max_entries = ((capacity as f64 * 0.75) as usize).max(estimated_entries);

        Self {
            slots: vec![-1i32; capacity],
            entries: Vec::with_capacity(estimated_entries),
            capacity,
            load_factor: 0.75,
            max_entries,
            hits: 0,
            misses: 0,
            drops: 0,
            last_retain_drops: 0,
            tail_base: 0,
            trace_misses: false,
            frame: None,
            compaction: None,
            dense_buf: Vec::new(),
            last_frame_compact_ns: 0,
            frame_hit: CacheEntry::default(),
        }
    }

    /// Create a cache sized for a given input length
    ///
    /// # Cache Sizing Strategy
    ///
    /// The cache needs to hold entries for all (position, atom_id) pairs that
    /// might be tried during parsing. With packrat memoization, the worst case
    /// is `input_len * atom_count` entries.
    ///
    /// For small grammars (< 100 atoms), we use a simple heuristic.
    /// For large grammars (like EXPRESS with 2273 atoms), we need a larger cache
    /// to avoid collisions that destroy performance.
    ///
    /// # Memory bound
    ///
    /// With `E = clamp(input_len * atom_count, 4096, 2_000_000)` entries,
    /// then floored to the memo window (`WORKING_WINDOW_ENTRIES`) for
    /// large inputs:
    ///
    /// | component | bound |
    /// |---|---|
    /// | slot table | `4 B * next_pow2(E)`, doubled once when the 0.75 load factor is crossed: <= 16 MiB unwindowsized, 0.25 MiB at the window |
    /// | entries | `24 B * E`: <= 48 MB (45.8 MiB) unwindowsized, ~1.6 MiB at the window |
    ///
    /// So the cache itself is bounded at **~62 MiB per parser** for inputs
    /// that fit under the window, and at **~2 MiB per parser** once the
    /// window is in force, independent of input size. That is the only
    /// hard-bounded allocation in a plain parse: the arena is not included
    /// here and is **uncapped by default**
    /// (`ParserConfig::max_memory == 0`), so total parse memory stays
    /// input-proportional in the worst case. Call
    /// `PortableParser::set_max_memory` to make the governor enforce a ceiling.
    ///
    /// Incremental sessions retain snapshot-marked entries past the cap. Their
    /// arena is bounded by the 32 MiB snapshot budget, and the entry cap grows
    /// with the retained set (see `insert`), so the slot table does not double
    /// per insert.
    ///
    /// Large inputs additionally work inside a bounded **memo window**
    /// (see [`Self::WORKING_WINDOW_ENTRIES`]): the slot table and the entry
    /// buffer stay at window size, and the recycle keeps the newest half of
    /// the window on every cap hit instead of only the snapshot set.
    #[inline]
    pub fn for_input(input_len: usize, atom_count: usize) -> Self {
        // For large grammars, we need significantly more cache capacity
        // because each position may try many atoms due to alternatives
        // The full packrat surface is input_len x atom_count entries;
        // under-sizing it makes the recycle-oldest cap evict entries the
        // backtracking parse is about to re-request, which resurfaces
        // exponential re-exploration through eviction (rs#174: a 4-cell
        // AsciiDoc table over a 1.7k-atom grammar got a ~3k-entry cache
        // and burned minutes at 16GB where the full surface is ~43k
        // entries / ~2MB). Size for the full surface, clamped: small
        // inputs are cheap to cover completely, large inputs get a
        // multi-million-entry ceiling (~100-200MB worst case).
        let estimated = (input_len.saturating_mul(atom_count)).clamp(4096, 8_000_000);

        let min_capacity = if atom_count > 100 { 10000 } else { 1000 };
        let sized = estimated.clamp(min_capacity, 2_000_000);

        // The memo window (TODO.perf/12 round 2): inputs far above the
        // window parse linearly forward — document tables, long repetition
        // bodies — and their backtracking re-visits are local (within the
        // alternative span under trial), so a bounded newest-first window
        // serves the same hits as the full table at a fraction of the
        // footprint. The old 2M-entry ceiling priced every probe against
        // an 8 MiB slot table and a 48 MiB entry buffer (cold on every
        // access) and cycled the whole non-snapshot set through
        // retain + rebuild on every cap hit; the window keeps the tables
        // L2-resident and drops only the oldest half per recycle. The
        // window is never applied below the small-input floors: when the
        // full surface fits, `sized.min(exact)` still sizes to it and
        // nothing recycles.
        let sized = sized.min(Self::WORKING_WINDOW_ENTRIES.max(min_capacity));

        // rs#486: the surface's exact ceiling. Memo keys are (position,
        // atom) pairs — at most (len+1) x atom_count of them — and each
        // pair can hold one entry per consume_all variant (the key folds
        // the flag into the atom id), so twice that is a hard upper bound
        // on insertions. Sizing to that bound makes the recycle-oldest
        // cap unreachable: eviction can never fire, whatever the floors
        // would have under-covered. Never ABOVE the floored estimate, so
        // mid-size and large inputs keep their documented memory bound.
        let exact = (input_len + 1)
            .saturating_mul(atom_count)
            .saturating_mul(2)
            .max(16);

        Self::new(sized.min(exact))
    }

    /// Rehash the surviving entries into a right-sized table.
    ///
    /// The retained tier's per-keystroke cost includes the capacity-wide
    /// slot loops (remap + hole repair over `self.capacity`, sized for
    /// the FULL input at session start) — at 911 KiB that is millions of
    /// slots scanned per keystroke while only a few thousand entries
    /// survive. Shrinking the table to the survivor count turns the
    /// maintenance loops O(window) for the rest of the session.
    /// TODO.perf/9 round 2 (rs#464).
    pub fn shrink_to_entries(&mut self) {
        self.finish_frame_compaction();
        let survivors = self.entries.len();
        // A 4x margin, not 2x: the per-edit rebuild probes every entry
        // to its home, and at a 50% load those chains are twice as long
        // as at 25% — on doc0 the prune's rebuild measured 25 us at 2x
        // against 17 us at 4x, for 4 bytes per slot of table.
        let new_capacity = (survivors * 4).clamp(16, self.capacity).next_power_of_two();
        if new_capacity >= self.capacity {
            return; // nothing to shrink
        }
        self.slots = vec![-1i32; new_capacity];
        self.capacity = new_capacity;
        self.max_entries = ((new_capacity as f64 * 0.75) as usize).max(survivors);
        for (idx, entry) in self.entries.iter().enumerate() {
            let slot = Self::entry_home(entry, self.capacity);
            let mut probe = slot;
            while self.slots[probe] >= 0 {
                probe = (probe + 1) & (self.capacity - 1);
            }
            self.slots[probe] = idx as i32;
        }
    }

    /// Get a cached entry
    #[inline]
    pub fn get(&mut self, pos: u32, atom_id: u16, generation: u32) -> Option<&CacheEntry> {
        self.get_ca(pos, atom_id, generation, false)
    }

    /// Get a cached entry for a consume_all-mode lookup: entries are
    /// keyed by (pos, atom, consume_all), so a consume_all result never
    /// replays for a plain lookup and vice versa.
    #[inline]
    pub fn get_ca(
        &mut self,
        pos: u32,
        atom_id: u16,
        generation: u32,
        consume_all: bool,
    ) -> Option<&CacheEntry> {
        debug_assert!(
            self.compaction.is_none(),
            "a memo lookup during an unfinished frame compaction"
        );
        if self.frame.is_some() {
            return self.get_framed(pos, atom_id, generation, consume_all);
        }
        let key_atom = atom_id ^ if consume_all { 0x8000u16 } else { 0 };
        let mut slot = self.hash(pos, key_atom);

        loop {
            let idx = self.slots[slot];

            if idx < 0 {
                // Empty slot = not found
                if self.trace_misses {
                    eprintln!(
                        "MISS-EMPTY pos {} atom {} ca {} entries {}",
                        pos,
                        atom_id,
                        consume_all,
                        self.entries.len()
                    );
                }
                self.misses += 1;
                return None;
            }

            let entry = &self.entries[idx as usize];
            if entry.pos == pos && entry.atom_id == atom_id && entry.is_consume_all() == consume_all
            {
                // Check generation to ensure arena hasn't rolled back.
                // Arena-persistent entries are exempt: their node data
                // lives in a stable session arena (the snapshot arena,
                // or the retained session's persistent output arena),
                // so live-arena rollbacks cannot have invalidated
                // them.
                if entry.generation != generation && !entry.is_arena_persistent() {
                    // Stale entry - arena was rolled back since this was cached
                    if self.trace_misses {
                        eprintln!(
                            "MISS-STALE pos {} atom {} ca {} entry_gen {} query_gen {}",
                            pos, atom_id, consume_all, entry.generation, generation
                        );
                    }
                    self.misses += 1;
                    return None;
                }
                // Found!
                self.hits += 1;
                return Some(entry);
            }

            // Linear probing
            slot = (slot + 1) & (self.capacity - 1);
        }
    }

    /// The framed lookup: the key translates to the frame's
    /// coordinates, a hit on one of the frame's straddlers is a miss,
    /// and a live hit returns its current-coordinate copy (the table
    /// itself keeps the frame's).
    fn get_framed(
        &mut self,
        pos: u32,
        atom_id: u16,
        generation: u32,
        consume_all: bool,
    ) -> Option<&CacheEntry> {
        let frame = self.frame.as_ref()?;
        let key_pos = frame.to_frame(pos);
        let key_atom = atom_id ^ if consume_all { 0x8000u16 } else { 0 };
        let mut slot = Self::hash_static(key_pos, key_atom, self.capacity);
        loop {
            let idx = self.slots[slot];
            if idx < 0 {
                if self.trace_misses {
                    eprintln!(
                        "MISS-EMPTY pos {} (frame {}) atom {} ca {} entries {}",
                        pos,
                        key_pos,
                        atom_id,
                        consume_all,
                        self.entries.len()
                    );
                }
                self.misses += 1;
                return None;
            }
            let entry = self.entries[idx as usize];
            if entry.pos == key_pos
                && entry.atom_id == atom_id
                && entry.is_consume_all() == consume_all
            {
                if entry.generation != generation && !entry.is_arena_persistent() {
                    if self.trace_misses {
                        eprintln!(
                            "MISS-STALE pos {} (frame {}) atom {} ca {} entry_gen {} query_gen {}",
                            pos, key_pos, atom_id, consume_all, entry.generation, generation
                        );
                    }
                    self.misses += 1;
                    return None;
                }
                // A dead entry is invisible, as if dropped: the chain
                // may hold a live duplicate of its key behind it.
                let hit = frame.cur_entry(entry);
                if !frame.killed(
                    idx as usize,
                    entry.pos,
                    entry.end_pos,
                    hit.pos,
                    hit.end_pos,
                    entry.atom_id,
                ) {
                    self.hits += 1;
                    self.frame_hit = hit;
                    return Some(&self.frame_hit);
                }
            }
            slot = (slot + 1) & (self.capacity - 1);
        }
    }

    /// Insert an entry into the cache
    ///
    /// When the cache reaches `max_entries`, the oldest half of the window
    /// is recycled and insertion continues. Silently freezing at the cap
    /// would disable memoization for the rest of a large parse (the
    /// dominant cost in parsanol-ruby#52); a reset keeps memory bounded
    /// while entries near the current position — the ones backtracking
    /// re-visits — stay warm. Recycling half instead of everything
    /// non-snapshot keeps the recent window intact across the boundary:
    /// a retry at a position just before the cap still replays, and the
    /// rebuild cost is amortized over half a window of inserts.
    ///
    /// Snapshot-marked entries survive the recycle wherever they sit:
    /// they are the cross-parse retention of the incremental tiers
    /// (TODO.perf/4/9). Wiping them turned every edit parse after the
    /// first into a cold full parse (0 hits across a 100-keystroke
    /// session). When nothing but snapshots remains, grow the slot table
    /// instead of recycling in a loop.
    #[inline]
    pub fn insert(&mut self, mut entry: CacheEntry) {
        if self.compaction.is_some() {
            self.finish_frame_compaction();
        }
        if self.frame.is_some() {
            if self.entries.len() >= self.max_entries {
                // The recycle below reorders the entries vec; the
                // frame's kill bounds are entry indices. Re-key first.
                self.compact_frame();
            } else {
                entry = self.frame.as_ref().expect("frame").frame_entry(entry);
            }
        }
        if self.entries.len() >= self.max_entries {
            let before = self.entries.len();
            // Keep snapshots (cross-parse retention) plus the newest half
            // of the window (entries are in insertion order). The running
            // index decides by position, so snapshots in the old half are
            // retained too.
            let half = before / 2;
            let mut index = 0usize;
            let tail_before = self.tail_base;
            let mut dropped_before_tail = 0usize;
            self.entries.retain(|e| {
                let keep = e.is_arena_persistent() || index >= half;
                if !keep && index < tail_before {
                    dropped_before_tail += 1;
                }
                index += 1;
                keep
            });
            // Entries before the parse-tail shifted down; entries from
            // the tail on all survive (they are the newest half), so
            // the tail window just re-bases.
            self.tail_base = tail_before - dropped_before_tail;
            let dropped = before - self.entries.len();
            if dropped > 0 {
                self.drops += dropped as u64;
                self.rebuild_slots();
            } else {
                // Nothing recyclable: the cache is a retained snapshot set.
                // Raise the entry cap; the load-factor check below resizes
                // the slot table when the entries actually need it. Calling
                // resize() here doubled the slot table on *every* insert past
                // the cap, so a long incremental session grew memory without
                // bound while the entry count rose linearly.
                self.max_entries = self
                    .entries
                    .len()
                    .saturating_mul(2)
                    .max(self.max_entries + 1);
            }
        }

        // Check if we need to resize
        if self.entries.len() as f64 / self.capacity as f64 > self.load_factor {
            self.resize();
        }

        // The home MUST be the lookup key derivation (atom XOR the
        // consume_all bit — entry_home, the same function get_ca and
        // the rebuilds use). The raw-atom hash put every consume_all
        // entry in a chain no ca lookup ever probes: the ca memo lane
        // silently never hit (and the retention's per-entry slot probe
        // — which walks the lookup chain — exposed it).
        let mut slot = Self::entry_home(&entry, self.capacity);

        // Find empty slot (linear probing)
        while self.slots[slot] >= 0 {
            slot = (slot + 1) & (self.capacity - 1);
        }

        // Insert
        let idx = self.entries.len() as i32;
        self.entries.push(entry);
        self.slots[slot] = idx;
    }

    /// Rebuild the slot table from `entries`. The home hash MUST be
    /// the lookup key derivation — atom XOR the consume_all bit — or
    /// a consume_all entry lands in a chain no ca lookup ever probes
    /// (unreachable after every rebuild; the plain-key entry with the
    /// same (pos, atom) fails the comparison, so the ca lookup just
    /// misses forever — caught by the retention's per-entry slot
    /// probe, which walks the lookup chain).
    fn rebuild_slots(&mut self) {
        self.slots.fill(-1);
        for (idx, entry) in self.entries.iter().enumerate() {
            let slot = Self::entry_home(entry, self.capacity);
            let mut probe = slot;
            while self.slots[probe] >= 0 {
                probe = (probe + 1) & (self.capacity - 1);
            }
            self.slots[probe] = idx as i32;
        }
    }

    /// The home slot of an entry's LOOKUP key (atom XOR the
    /// consume_all bit — the derivation every probe uses).
    #[inline]
    fn entry_home(entry: &CacheEntry, capacity: usize) -> usize {
        let key_atom = entry.atom_id ^ if entry.is_consume_all() { 0x8000u16 } else { 0 };
        Self::hash_static(entry.pos, key_atom, capacity)
    }

    /// Clear the cache
    #[inline]
    pub fn clear(&mut self) {
        self.slots.fill(-1);
        self.entries.clear();
        self.tail_base = 0;
        self.hits = 0;
        self.misses = 0;
        self.frame = None;
        self.compaction = None;
        self.dense_buf = Vec::new();
    }

    /// Mark the parse-tail boundary: everything inserted after this
    /// point belongs to the parse in flight and is the only set the
    /// post-parse retention has to examine.
    #[inline]
    pub fn seal_retained(&mut self) {
        self.tail_base = self.entries.len().min(self.tail_base);
    }

    /// Slot index holding the entry keyed (pos, atom, consume_all),
    /// found by probing from its home. None means the key is absent.
    fn slot_of(&self, pos: u32, atom_id: u16, consume_all: bool) -> Option<usize> {
        let key_atom = atom_id ^ if consume_all { 0x8000u16 } else { 0 };
        let pos = match &self.frame {
            Some(frame) => frame.to_frame(pos),
            None => pos,
        };
        let mut slot = Self::hash_static(pos, key_atom, self.capacity);
        loop {
            let idx = self.slots[slot];
            if idx < 0 {
                return None;
            }
            let entry = &self.entries[idx as usize];
            if entry.pos == pos && entry.atom_id == atom_id && entry.is_consume_all() == consume_all
            {
                // A dead entry is invisible: the live duplicate may sit
                // behind it on the chain.
                if let Some(frame) = &self.frame {
                    let hit = frame.cur_entry(*entry);
                    if frame.killed(
                        idx as usize,
                        entry.pos,
                        entry.end_pos,
                        hit.pos,
                        hit.end_pos,
                        entry.atom_id,
                    ) {
                        slot = (slot + 1) & (self.capacity - 1);
                        continue;
                    }
                }
                return Some(slot);
            }
            slot = (slot + 1) & (self.capacity - 1);
        }
    }

    /// Remove the entry keyed (pos, atom, consume_all) wherever it
    /// sits (tail or not): swap-remove from the entries vec, fix the
    /// swapped entry's slot, repair the vacated slot. O(cluster). The
    /// tail boundary shifts down when the removed index precedes it.
    pub fn remove_entry_key(&mut self, pos: u32, atom_id: u16, consume_all: bool) -> bool {
        self.finish_frame_compaction();
        let Some(slot) = self.slot_of(pos, atom_id, consume_all) else {
            return false;
        };
        let idx = self.slots[slot] as usize;
        let last = self.entries.len() - 1;
        if idx != last {
            // Probe for the moved entry's slot BY INDEX (its slot is
            // unique) BEFORE mutating entries: a key-based probe can
            // hit the WRONG slot when duplicate (pos, atom,
            // consume_all) keys are slotted — the parse may store both
            // a failure and a success for one key — and repointing the
            // wrong slot strands the real one on a dead index.
            let moved_slot = self.slot_of_index_repaired(last);
            let moved = self.entries[last];
            self.entries[idx] = moved;
            self.slots[moved_slot] = idx as i32;
        }
        self.entries.pop();
        self.slots[slot] = -1;
        self.repair_hole_until_natural(slot, &[slot]);
        if idx < self.tail_base {
            self.tail_base -= 1;
        }
        true
    }

    pub(crate) fn rollback_mark(&self) -> (usize, u64, usize) {
        (self.entries.len(), self.drops, self.capacity)
    }

    pub(crate) fn rollback_tail(&mut self, mark: (usize, u64, usize)) -> bool {
        let (mark_len, mark_drops, mark_cap) = mark;
        if self.frame.is_some()
            || self.compaction.is_some()
            || self.drops != mark_drops
            || self.capacity != mark_cap
            || self.entries.len() < mark_len
        {
            return false;
        }
        while self.entries.len() > mark_len {
            let last = self.entries.len() - 1;
            let slot = self.slot_of_index_repaired(last);
            self.entries.pop();
            self.slots[slot] = -1;
            self.repair_hole_until_natural(slot, &[slot]);
        }
        if self.tail_base > mark_len {
            self.tail_base = mark_len;
        }
        true
    }

    /// Get cache statistics
    #[inline]
    pub fn stats(&self) -> (u64, u64, f64) {
        let total = self.hits + self.misses;
        let hit_rate = if total > 0 {
            self.hits as f64 / total as f64
        } else {
            0.0
        };
        (self.hits, self.misses, hit_rate)
    }

    /// Get the number of entries
    #[inline]
    pub fn len(&self) -> usize {
        self.entries.len()
    }

    /// Check if the cache is empty
    #[inline]
    pub fn is_empty(&self) -> bool {
        self.entries.is_empty()
    }

    /// Memo hit/miss counters (the splice-phase instrument reads the
    /// delta around a probe parse).
    #[inline]
    pub(crate) fn hit_miss(&self) -> (u64, u64) {
        (self.hits, self.misses)
    }

    /// Count entries whose pos lies in [lo, hi) and dump up to `limit`
    /// of them (the deep-probe warmth diagnostic).
    pub(crate) fn dump_range(&self, lo: usize, hi: usize, limit: usize) -> usize {
        let mut n = 0usize;
        for e in &self.entries {
            let p = e.pos as usize;
            if p >= lo && p < hi {
                if n < limit {
                    eprintln!(
                        "RANGE pos {} atom {} ca {} end {}",
                        p,
                        e.atom_id,
                        e.is_consume_all(),
                        e.end_pos
                    );
                }
                n += 1;
            }
        }
        n
    }

    /// (capacity, max_entries) — the deep-probe warmth diagnostic.
    pub(crate) fn geometry(&self) -> (usize, usize) {
        (self.capacity, self.max_entries)
    }

    /// (entries, max_entries, recycles-so-far) — the incremental
    /// session's public memo diagnostics.
    #[inline]
    pub fn memo_stats(&self) -> (usize, usize, u64) {
        (self.entries.len(), self.max_entries, self.drops)
    }

    /// Histogram of entry positions in 2 KiB buckets (the deep-probe
    /// warmth diagnostic: where do the survivors actually sit?).
    pub(crate) fn dump_histogram(&self) {
        let mut buckets = [0usize; 64];
        let mut min = usize::MAX;
        let mut max = 0usize;
        for e in &self.entries {
            let p = e.pos as usize;
            let b = (p / 2048).min(63);
            buckets[b] += 1;
            min = min.min(p);
            max = max.max(p);
        }
        eprintln!(
            "HISTO entries {} pos_range {}-{}",
            self.entries.len(),
            min,
            max
        );
        for (i, c) in buckets.iter().enumerate() {
            if *c > 0 {
                eprintln!("HISTO {}KiB-{}KiB {}", i * 2, (i + 1) * 2, c);
            }
        }
    }

    /// Get memory usage
    #[inline]
    pub fn memory_usage(&self) -> usize {
        self.slots.len() * std::mem::size_of::<i32>()
            + self.entries.capacity() * std::mem::size_of::<CacheEntry>()
            + self.frame.as_ref().map_or(0, EditFrame::memory_usage)
            + self.dense_buf.capacity() * std::mem::size_of::<i32>()
            + self.compaction.as_ref().map_or(0, |c| {
                c.frame.memory_usage()
                    + c.dense.capacity() * std::mem::size_of::<i32>()
                    + (c.idx_frame.capacity() + c.idx_cur.capacity()) * 8
            })
    }

    /// Get the capacity (number of slots)
    #[inline]
    pub fn capacity(&self) -> usize {
        self.capacity
    }

    /// Get an iterator over all entries
    #[inline]
    pub fn entries(&self) -> impl Iterator<Item = &CacheEntry> {
        self.entries.iter()
    }

    /// Get a mutable iterator over all entries
    #[inline]
    pub fn entries_mut(&mut self) -> impl Iterator<Item = &mut CacheEntry> {
        self.entries.iter_mut()
    }

    /// Rewrite Array/Hash pool indices on the RETAINED-PERSISTENT
    /// entries after a pool compaction of the session's output arena.
    /// True snapshot entries point at the snapshot arena and are
    /// untouched.
    pub fn remap_live_entries(&mut self, remap: &crate::portable::arena::PoolRemap) {
        for e in &mut self.entries {
            if !e.is_retained_persistent() {
                continue;
            }
            match e.node_tag {
                NodeTag::Array => e.node_data_a = remap.array[e.node_data_a as usize],
                NodeTag::Hash => e.node_data_a = remap.hash[e.node_data_a as usize],
                _ => {}
            }
        }
    }

    /// Materialize the container roots the RETAINED-PERSISTENT
    /// entries hold — the output-arena compaction mark-walk's roots
    /// (true snapshot entries live in the snapshot arena and never
    /// root the output arena).
    pub fn live_container_roots(&self) -> Vec<AstNode> {
        let mut roots = Vec::new();
        for e in &self.entries {
            if !e.is_retained_persistent() || !e.success {
                continue;
            }
            match e.node_tag {
                NodeTag::Array => roots.push(AstNode::Array {
                    pool_index: e.node_data_a,
                    length: e.node_data_b,
                }),
                NodeTag::Hash => roots.push(AstNode::Hash {
                    pool_index: e.node_data_a,
                    length: e.node_data_b,
                }),
                _ => {}
            }
        }
        roots
    }

    /// Retain only entries that match a predicate, rebuilding the hash table
    pub fn retain<F>(&mut self, mut predicate: F)
    where
        F: FnMut(&CacheEntry) -> bool,
    {
        self.finish_frame_compaction();
        // First, filter entries
        self.entries.retain(|e| predicate(e));

        // Rebuild hash table
        self.slots.fill(-1);
        for (idx, entry) in self.entries.iter().enumerate() {
            let slot = Self::entry_home(entry, self.capacity);
            let mut probe = slot;
            while self.slots[probe] >= 0 {
                probe = (probe + 1) & (self.capacity - 1);
            }
            self.slots[probe] = idx as i32;
        }
    }

    /// The pre-parse shift prune in ONE pass (was three: a keep
    /// retain + a full slot rebuild, a key-shift walk, then a second
    /// full rebuild). For every entry: drop it when it neither ends
    /// before the edit nor starts at/after it; otherwise keep it,
    /// shifting its key (and InputRef span data) when it starts at or
    /// after the old edit end. Keys move, so the slot table is rebuilt
    /// once at the end, and the parse tail is sealed.
    pub fn shift_and_prune(
        &mut self,
        cutoff: usize,
        edit_end_old: usize,
        delta: i64,
        root_atom: u16,
        input_len_changed: bool,
    ) {
        self.finish_frame_compaction();
        let mut write = 0usize;
        for read in 0..self.entries.len() {
            let mut entry = self.entries[read];
            let entry_end = entry.end_pos as usize;
            let is_root_at_start = entry.pos == 0 && entry.atom_id == root_atom;
            let below = entry_end < cutoff && !(input_len_changed && is_root_at_start);
            let shiftable = entry.pos as i64 >= edit_end_old as i64;
            if !(below || shiftable) {
                continue;
            }
            if shiftable {
                entry.pos = (entry.pos as i64 + delta) as u32;
                entry.end_pos = (entry.end_pos as i64 + delta) as u32;
                if entry.node_tag == NodeTag::InputRef {
                    entry.node_data_a = (entry.node_data_a as i64 + delta) as u32;
                }
            }
            self.entries[write] = entry;
            write += 1;
        }
        self.entries.truncate(write);
        self.rebuild_slots();
        self.tail_base = self.entries.len();
    }

    /// The no-shift prune: drop entries ending at or after the edit
    /// offset. Keys do not move, so the rebuild runs only when the
    /// pass actually dropped something. Seals the parse tail.
    pub fn prune_before(&mut self, cutoff: usize, root_atom: u16, input_len_changed: bool) {
        self.finish_frame_compaction();
        let before = self.entries.len();
        self.entries.retain(|entry| {
            let below = (entry.end_pos as usize) < cutoff;
            let is_root_at_start = entry.pos == 0 && entry.atom_id == root_atom;
            below && !(input_len_changed && is_root_at_start)
        });
        if self.entries.len() != before {
            self.rebuild_slots();
        }
        self.tail_base = self.entries.len();
    }

    /// Seal the parse tail without a prune pass (rs#988): the caller
    /// knows every cached entry is already below the cutoff, so the
    /// only work is the tail-boundary reset.
    #[inline]
    pub fn seal_tail(&mut self) {
        self.finish_frame_compaction();
        self.tail_base = self.entries.len();
    }

    /// Register an edit on the lazy frame instead of re-keying the
    /// table (the eager forms are `shift_and_prune` and
    /// `prune_before`). The old input's span `[cutoff, edit_end_old)`
    /// is replaced by one `delta` bytes longer; `kill_to_end` is the
    /// no-shift prune's rule (every entry ending at or after the
    /// cutoff dies, the suffix included). The frame is re-keyed first
    /// when the edit touches bytes an edit of this frame inserted (a
    /// region would otherwise be split) and after the edit when it is
    /// at its budget — the eager pass runs per so many edits, not per
    /// keystroke. Seals the parse tail.
    pub fn begin_edit(&mut self, edit: FrameEdit, root_atom: u16) {
        // A sliced compaction must close before the edit registers (its
        // frame coordinates are the table's new base).
        self.finish_frame_compaction();
        let FrameEdit {
            cutoff,
            end_old,
            delta,
            input_len,
            input_len_changed,
            kill_to_end,
        } = edit;
        if let Some(frame) = &self.frame {
            if frame.touches(cutoff, end_old) || frame.at_budget(self.entries.len()) {
                if frame_diag() {
                    eprintln!(
                        "FRAME compact before edit cutoff {cutoff} end_old {end_old} delta {delta}: edits {} touches {} budget {} entries {}",
                        frame.edits(),
                        frame.touches(cutoff, end_old),
                        frame.at_budget(self.entries.len()),
                        self.entries.len()
                    );
                }
                self.compact_frame();
            }
        }
        // The frame's coordinate space is the document BEFORE the edit:
        // the overflow arenas start past its end.
        let frame_len = (input_len as i64 - delta).max(0) as usize;
        let mut before = self.entries.len();
        if !self
            .frame
            .get_or_insert_with(|| EditFrame::new(frame_len, before))
            .register(edit, before, root_atom)
        {
            // The edit sits on an inserted byte: re-key, register afresh.
            // The seal follows the re-keyed table: this parse's inserts
            // start at ITS end, and the retention examines from there.
            self.compact_frame();
            before = self.entries.len();
            self.frame
                .get_or_insert_with(|| EditFrame::new(frame_len, before))
                .register(edit, before, root_atom);
        }
        self.tail_base = before;
        if frame_diag() {
            eprintln!(
                "FRAME edit cutoff {cutoff} end_old {end_old} delta {delta} ilc {input_len_changed} kill_to_end {kill_to_end}: edits {} kills {} entries {before} len {input_len}",
                self.frame.as_ref().map_or(0, EditFrame::edits),
                self.frame.as_ref().map_or(0, |f| f.kills_len()),
            );
        }
    }

    /// The eager re-key: drop the frame's dead, translate every
    /// survivor to current coordinates, rebuild the slots, close the
    /// frame. The cost of the per-keystroke prune, paid per frame.
    /// Finishes a sliced compaction in progress first.
    pub fn compact_frame(&mut self) {
        self.finish_frame_compaction();
        let Some(frame) = self.frame.take() else {
            return;
        };
        let dense = std::mem::take(&mut self.dense_buf);
        self.slots.fill(-1);
        let entries_len = self.entries.len();
        self.compaction = Some(FrameCompaction::new(frame, dense, entries_len));
        self.finish_frame_compaction();
    }

    /// Advance a frame compaction in bounded ENTRY slices: the fast
    /// path defers the memo's edits, so a frame can reach its edit
    /// budget with fast-path steps still ahead of the next consulting
    /// step. The first call starts the compaction when the frame is at
    /// budget (a no-op before that); each call processes at most
    /// `budget` entries and returns whether the compaction is complete.
    ///
    /// A compaction in progress is strict internal state: no lookup or
    /// retention may run while one is pending -- `begin_edit`, `insert`
    /// and the explicit compactors finish it in full (the drain of the
    /// deferred edit log calls `begin_edit` before any memo consult).
    pub(crate) fn advance_frame_compaction(&mut self, budget: usize) -> bool {
        if self.compaction.is_none() {
            if !self.frame_at_budget() {
                return false;
            }
            let frame = self.frame.take().expect("the frame at budget");
            let dense = std::mem::take(&mut self.dense_buf);
            let entries_len = self.entries.len();
            self.slots.fill(-1);
            self.compaction = Some(FrameCompaction::new(frame, dense, entries_len));
        }
        let mut st = self.compaction.take().expect("compaction in progress");
        let t = std::time::Instant::now();
        let end = st.read.saturating_add(budget).min(st.entries_len);
        let dense = &st.dense;
        let to_cur = |q: u32| (q as i64 + dense[q as usize] as i64).max(0) as u32;
        while st.read < end {
            let read = st.read;
            let entry = self.entries[read];
            let mut cur = entry;
            cur.pos = to_cur(entry.pos);
            cur.end_pos = to_cur(entry.end_pos);
            if cur.node_tag == NodeTag::InputRef {
                cur.node_data_a = to_cur(entry.node_data_a);
            }
            let dead = if read >= st.first_fresh {
                false
            } else if st.frame.root_killed(read, entry.pos, entry.atom_id) {
                true
            } else if st.monotone {
                let kills = st.frame.kills_len();
                while st.s < kills && st.frame.kill_before(st.s) <= read {
                    st.s += 1;
                }
                if st.s != st.idx_s {
                    let from = st.s;
                    st.frame
                        .merge_kill_intervals(from, &mut st.idx_frame, &mut st.idx_cur);
                    st.idx_s = from;
                }
                !(cur.end_pos < st.lo_cur && entry.pos < st.lo_frame)
                    && (EditFrame::point_in_merged(&st.idx_frame, entry.pos)
                        || EditFrame::span_meets_merged(&st.idx_cur, cur.pos, cur.end_pos))
            } else {
                st.frame
                    .killed_scan_entry(read, entry.pos, cur.pos, cur.end_pos, entry.atom_id)
            };
            if dead {
                if read < self.tail_base {
                    st.dead_below_tail += 1;
                }
            } else {
                self.entries[st.write] = cur;
                let mut slot = Self::entry_home(&cur, self.capacity);
                while self.slots[slot] >= 0 {
                    slot = (slot + 1) & (self.capacity - 1);
                }
                self.slots[slot] = st.write as i32;
                st.write += 1;
            }
            st.read += 1;
        }
        st.spent_ns += t.elapsed().as_nanos() as u64;
        let done = st.read >= st.entries_len;
        if done {
            self.entries.truncate(st.write);
            // The seal follows the parse's own inserts down with the
            // dead dropped beneath them (a mid-parse compaction at the
            // entry cap), or the tail retention would skip the first of
            // them.
            self.tail_base = self
                .tail_base
                .saturating_sub(st.dead_below_tail)
                .min(st.write);
            self.last_frame_compact_ns = st.spent_ns;
            self.dense_buf = st.dense;
        } else {
            self.compaction = Some(st);
        }
        done
    }

    /// Finish any in-progress frame compaction in full (the whole
    /// remaining pass; what a consulting step or a memo-wide edit
    /// requires).
    pub(crate) fn finish_frame_compaction(&mut self) {
        if self.compaction.is_some() {
            self.advance_frame_compaction(usize::MAX);
        }
    }

    /// Whether the frame is at its edit/entry budget (its compaction is
    /// due on the next edit, or can be scheduled now).
    pub(crate) fn frame_at_budget(&self) -> bool {
        self.frame
            .as_ref()
            .is_some_and(|frame| frame.at_budget(self.entries.len()))
    }

    /// Whether a sliced frame compaction is in progress.
    pub(crate) fn frame_compaction_active(&self) -> bool {
        self.compaction.is_some()
    }

    /// The frame's edit count (0 when the table is in current
    /// coordinates).
    pub fn frame_edits(&self) -> usize {
        self.frame.as_ref().map_or(0, EditFrame::edits)
    }

    /// The last frame compaction's wall cost (ns), taken (reset to 0) —
    /// the timeline's amortized column.
    pub(crate) fn take_last_frame_compact_ns(&mut self) -> u64 {
        std::mem::take(&mut self.last_frame_compact_ns)
    }

    /// Retain only entries matching `keep`, converting the kept
    /// entries' node data into snapshots via `adopt` (which copies a
    /// live-arena node into the stable snapshot arena and returns the
    /// equivalent snapshot-arena node). InputRef/Nil values are
    /// already arena-free and pass through unchanged. This is the
    /// cross-parse retention primitive of incremental reparsing
    /// (TODO.perf/4): pool-backed nodes cannot survive a parse
    /// otherwise, because the next parse's arena is a different one.
    pub fn retain_snapshot_adopt<F, A>(&mut self, keep: F, adopt: A)
    where
        F: FnMut(&CacheEntry) -> bool,
        A: FnMut(&AstNode) -> AstNode,
    {
        self.retain_adopt_marked(keep, adopt, true, false);
    }

    /// The retained family's retention: same keep/adopt pass as
    /// [`Self::retain_snapshot_adopt`], but survivors are marked
    /// RETAINED_PERSISTENT — exempt from generation checks while
    /// their node indices STAY IN THE OUTPUT ARENA (the identity
    /// adopt; the session owns its arena, so pool-backed container
    /// entries need no copy).
    pub fn retain_output_adopt<F, A>(&mut self, keep: F, adopt: A)
    where
        F: FnMut(&CacheEntry) -> bool,
        A: FnMut(&AstNode) -> AstNode,
    {
        self.retain_adopt_marked(keep, adopt, false, false);
    }

    /// [`Self::retain_output_adopt`] that also marks EVERY survivor
    /// retained-persistent, not only the adopted pool-backed ones
    /// (rs#988): the session oracle's arena-free survivors (matched
    /// input spans, nil, retained definitive failures) are exempt from
    /// the arena generation check exactly like the snapshot family's,
    /// so the caller no longer walks the whole table after the keep
    /// pass.
    pub fn retain_output_adopt_persistent<F, A>(&mut self, keep: F, adopt: A)
    where
        F: FnMut(&CacheEntry) -> bool,
        A: FnMut(&AstNode) -> AstNode,
    {
        self.retain_adopt_marked(keep, adopt, false, true);
    }

    fn retain_adopt_marked<F, A>(
        &mut self,
        mut keep: F,
        mut adopt: A,
        snapshot: bool,
        mark_all_persistent: bool,
    ) where
        F: FnMut(&CacheEntry) -> bool,
        A: FnMut(&AstNode) -> AstNode,
    {
        self.finish_frame_compaction();
        // The retention only examines the parse tail. Every entry
        // BELOW the tail was vetted before the parse (`below ||
        // shiftable` in the shift prune, `end < cutoff` in the plain
        // prune) and its geometry is unchanged by the parse: it
        // satisfies the keep predicate by construction, carries no
        // failure (no failure survives a parse end), and was adopted
        // or marked arena-free at an earlier retention. Only the
        // parse's own inserts can fail the predicate (fresh failures,
        // fresh straddlers) or need adoption. This is what turns the
        // per-keystroke retention from O(session window) into
        // O(fresh inserts) — the rs#464 floor's last O(n) pass.
        // THE INTEGRITY GATE: the per-entry slot work below probes
        // chains that terminate at the first empty — sound ONLY on a
        // table where every entry is reachable from its home before
        // an empty. An upstream anomaly (a missed repair cascade
        // terminal) would otherwise panic the probe mid-pass. The
        // gate is now the probes THEMSELVES: every index probe is
        // bounded (slot_of_index_repaired) and on a stranded or
        // pathological chain falls back to the proven full rebuild,
        // after which the retry succeeds by construction. Same
        // totality (never crashes, never proceeds broken) without
        // the O(entries x cluster) whole-table pre-pass the old gate
        // paid on every keystroke — the rs#464 floor's hidden term,
        // 15-40 us at doc0's window against the anomaly it closes.
        // The repair cascade is cascade-complete as of the
        // until-natural fix, so the fallback fires ~never.
        let mut read = self.tail_base.min(self.entries.len());
        let tail = read;
        let old_len = self.entries.len();
        let mut write = tail;
        // The dropped entries' probe-chain slots, found while the table
        // is still intact (see the slot pass below).
        let mut dropped_slots: Vec<usize> = Vec::new();
        let mut dropped = 0usize;
        while read < old_len {
            let mut entry = self.entries[read];
            // Under a frame the predicate sees current coordinates.
            let view = match &self.frame {
                Some(frame) => frame.cur_entry(entry),
                None => entry,
            };
            if !keep(&view) {
                dropped_slots.push(self.slot_of_index_repaired(read));
                dropped += 1;
                read += 1;
                continue;
            }
            if !entry.is_arena_persistent() {
                let needs_adoption = matches!(
                    entry.to_node(),
                    AstNode::Array { .. } | AstNode::Hash { .. } | AstNode::StringRef { .. }
                );
                if needs_adoption {
                    let adopted = adopt(&entry.to_node());
                    let (a, b) = match adopted {
                        AstNode::StringRef { pool_index } => (pool_index, 0),
                        AstNode::Array { pool_index, length } => (pool_index, length),
                        AstNode::Hash { pool_index, length } => (pool_index, length),
                        _ => (entry.node_data_a, entry.node_data_b),
                    };
                    if snapshot {
                        entry.make_snapshot(a, b);
                    } else {
                        entry.make_retained_persistent(a, b);
                    }
                }
            }
            if mark_all_persistent && !snapshot {
                entry.generation |= RETAINED_PERSISTENT_BIT;
            }
            if dropped > 0 {
                // The compaction moves indices, so this entry's slot
                // must be repointed. The probe runs while its chain is
                // intact and is BY INDEX (keys are not unique: the
                // parse may slot the same (pos, atom, consume_all)
                // twice — insert does not dedupe — so a key probe
                // could match the WRONG duplicate's slot; the index is
                // unique). This entry's slot still holds `read`.
                let slot = self.slot_of_index_repaired(read);
                self.slots[slot] = write as i32;
            }
            self.entries[write] = entry;
            write += 1;
            read += 1;
        }
        self.entries.truncate(write);
        self.last_retain_drops = old_len - write;
        self.tail_base = write;
        // Nothing dropped: the indices never moved, every slot still
        // points where it pointed.
        if write == old_len {
            return;
        }
        // The dropped slots become holes. (The old implementation
        // walked the whole table twice here — a full remap loop and a
        // full hole scan, 2x O(capacity) per keystroke; the per-entry
        // probes above made both unnecessary.)
        for slot in &dropped_slots {
            self.slots[*slot] = -1;
        }
        // A dropped entry leaves a -1 hole that can cut a probe chain
        // (a key whose home precedes the hole but whose entry sits
        // beyond it would become unreachable). Shift the following
        // cluster forward into the hole; the cluster is bounded by the
        // load factor, so this is O(1) amortized per dropped entry.
        // Each repair parks its hole at a NEW position (where its last
        // moved entry came from) — a cascade terminal the recorded
        // list doesn't know. The workset therefore processes punches
        // AND cascade terminals ascending (holes migrate rightward, so
        // each slot is repaired at most once) — exactly the set of -1s
        // the old capacity-wide scan visited, without the scan.
        dropped_slots.sort_unstable();
        // Repair each hole until it parks at a NATURAL empty — the
        // cascade-complete form. The old terminal-tracking workset
        // (repair, re-add the terminal, re-process) missed one class:
        // an intermediate repair pulling a neighbor away from the run
        // position a later repair expected, stranding the entry
        // beyond a hole (the edit-sequence identity test's
        // 1757-chain/1762-entry). Here every run is compacted to its
        // natural end exactly once; re-visiting an already-merged
        // hole is harmless (nothing can move, the walk just walks to
        // the run end).
        for slot in &dropped_slots {
            if self.slots[*slot] < 0 {
                self.repair_hole_until_natural(*slot, &dropped_slots);
            }
        }
    }

    /// The probe-chain slot holding the entry at `idx`. The probe is
    /// by index (unique; keys are not — `insert` does not dedupe, so
    /// the same (pos, atom, consume_all) may occupy two slots), and
    /// the caller guarantees the entry is slotted: its slot lies on
    /// its home's chain before the first empty slot, so the walk
    /// terminates there.
    fn slot_of_index(&self, idx: usize) -> usize {
        let entry = &self.entries[idx];
        let key_atom = entry.atom_id ^ if entry.is_consume_all() { 0x8000u16 } else { 0 };
        let mut slot = Self::hash_static(entry.pos, key_atom, self.capacity);
        while self.slots[slot] >= 0 {
            if self.slots[slot] == idx as i32 {
                return slot;
            }
            slot = (slot + 1) & (self.capacity - 1);
        }
        unreachable!("retention slot pass: the entry must be slotted");
    }

    /// The bounded index probe with the rebuild fallback: returns the
    /// entry's slot, or — when the chain strand into a hole before
    /// the entry (the stranded class) or runs pathological — repairs
    /// by rebuilding the table (the invariant then holds by
    /// construction) and probing again. This is the integrity gate in
    /// its total form: the caller never panics and never proceeds
    /// broken, without any whole-table pre-pass.
    fn slot_of_index_repaired(&mut self, idx: usize) -> usize {
        if let Some(slot) = self.slot_of_index_bounded(idx) {
            return slot;
        }
        self.rebuild_slots();
        self.slot_of_index(idx)
    }

    /// `Some(slot)` when the entry is reachable from its home before
    /// an empty; `None` on the stranded class (a hole cuts the chain
    /// before the entry) or a pathological full-capacity walk.
    fn slot_of_index_bounded(&self, idx: usize) -> Option<usize> {
        let entry = &self.entries[idx];
        let key_atom = entry.atom_id ^ if entry.is_consume_all() { 0x8000u16 } else { 0 };
        let mut slot = Self::hash_static(entry.pos, key_atom, self.capacity);
        let bound = self.capacity;
        for _ in 0..bound {
            let v = self.slots[slot];
            if v == idx as i32 {
                return Some(slot);
            }
            if v < 0 {
                return None;
            }
            slot = (slot + 1) & (self.capacity - 1);
        }
        None
    }

    /// The cascade-complete repair: repair the run following `hole`
    /// until the terminal hole parks at a NATURAL empty — a `-1` that
    /// is not itself a hole this pass punched. A plain
    /// [`Self::repair_hole`] stops at the first `-1`, which may be
    /// another punched slot of the same pass; the caller's workset
    /// then re-repairs it, but the entries BETWEEN the two holes can
    /// end up beyond the second hole's parked position when an
    /// intermediate repair pulls their neighbor away (the stranded
    /// class the edit-sequence identity test caught: a chain
    /// 1757→1758→1759→EMPTY→entry at 1762 with home 1757). Stopping
    /// only at naturals is provably complete: every entry in the run
    /// either cannot move (its home follows the hole) or was pulled
    /// into the hole, and the hole ends where the run ends.
    ///
    /// `punched` must be the sorted ascending list of every slot this
    /// pass set to `-1` BEFORE repairing (drops + relocations). Slots
    /// the repairs refill are skipped by the membership test.
    fn repair_hole_until_natural(&mut self, start: usize, punched: &[usize]) {
        let mut hole = start;
        loop {
            let mut probe = (hole + 1) & (self.capacity - 1);
            loop {
                if self.slots[probe] < 0 {
                    if punched.binary_search(&probe).is_ok() {
                        // Another hole of this pass: merge — continue
                        // repairing from it (the run between them is
                        // already compacted by the moves so far).
                        hole = probe;
                        break;
                    }
                    // A natural empty: the legitimate run end.
                    return;
                }
                let idx = self.slots[probe] as usize;
                let (pos, atom_id, consume_all) = {
                    let entry = &self.entries[idx];
                    (entry.pos, entry.atom_id, entry.is_consume_all())
                };
                let key_atom = atom_id ^ if consume_all { 0x8000u16 } else { 0 };
                let ideal = Self::hash_static(pos, key_atom, self.capacity);
                let can_move = if ideal <= hole {
                    probe > hole || probe < ideal
                } else {
                    probe > hole && probe < ideal
                };
                if can_move {
                    self.slots[hole] = self.slots[probe];
                    self.slots[probe] = -1;
                    hole = probe;
                }
                probe = (probe + 1) & (self.capacity - 1);
            }
        }
    }

    /// Drop every snapshot mark (used when the snapshot arena exceeds
    /// its memory budget: the next parse runs cold rather than
    /// growing without bound).
    pub fn drop_snapshots(&mut self) {
        for entry in self.entries.iter_mut() {
            entry.generation &= !SNAPSHOT_BIT;
        }
    }

    /// Compute hash for a position and atom_id
    #[inline]
    pub fn compute_hash(pos: u32, atom_id: u16) -> usize {
        let mut h: u64 = 0x811c9dc5;
        h ^= pos as u64;
        h = h.wrapping_mul(0x01000193);
        h ^= atom_id as u64;
        h = h.wrapping_mul(0x01000193);
        h as usize
    }

    /// Hash function (FNV-1a)
    #[inline]
    fn hash(&self, pos: u32, atom_id: u16) -> usize {
        // FNV-1a hash
        let mut h: u64 = 0x811c9dc5;
        h ^= pos as u64;
        h = h.wrapping_mul(0x01000193);
        h ^= atom_id as u64;
        h = h.wrapping_mul(0x01000193);

        // Use power-of-2 capacity for fast modulo
        (h as usize) & (self.capacity - 1)
    }

    /// Resize the hash table
    fn resize(&mut self) {
        let new_capacity = self.capacity * 2;
        let mut new_slots = vec![-1i32; new_capacity];

        // Rehash all entries
        for (idx, entry) in self.entries.iter().enumerate() {
            let slot = Self::entry_home(entry, new_capacity);

            // Find empty slot
            let mut probe_slot = slot;
            while new_slots[probe_slot] >= 0 {
                probe_slot = (probe_slot + 1) & (new_capacity - 1);
            }
            new_slots[probe_slot] = idx as i32;
        }

        self.slots = new_slots;
        self.capacity = new_capacity;
    }

    /// Static hash function for resizing
    #[inline]
    fn hash_static(pos: u32, atom_id: u16, capacity: usize) -> usize {
        let mut h: u64 = 0x811c9dc5;
        h ^= pos as u64;
        h = h.wrapping_mul(0x01000193);
        h ^= atom_id as u64;
        h = h.wrapping_mul(0x01000193);
        (h as usize) & (capacity - 1)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_basic_operations() {
        let mut cache = DenseCache::new(16);

        // Insert a successful entry with InputRef node
        let node = AstNode::InputRef {
            offset: 0,
            length: 5,
        };
        cache.insert(CacheEntry::from_node(0, 1, 5, &node, 0));

        // Get
        let entry = cache.get(0, 1, 0);
        assert!(entry.is_some());
        let entry = entry.unwrap();
        assert!(entry.success);
        assert_eq!(entry.end_pos, 5);
        assert_eq!(entry.node_tag, NodeTag::InputRef);
        assert_eq!(entry.node_data_a, 0);
        assert_eq!(entry.node_data_b, 5);
    }

    #[test]
    fn test_collision_handling() {
        let mut cache = DenseCache::new(4); // Small capacity to force collisions

        // Insert multiple entries
        for i in 0..10 {
            let node = AstNode::InputRef {
                offset: i * 100,
                length: 100,
            };
            cache.insert(CacheEntry::from_node(
                i * 100,
                (i % 5) as u16,
                (i + 1) * 100,
                &node,
                0,
            ));
        }

        // Verify all can be retrieved
        for i in 0..10 {
            let entry = cache.get(i * 100, (i % 5) as u16, 0);
            assert!(entry.is_some(), "Entry {} not found", i);
        }
    }

    #[test]
    fn test_retain_no_drop_keeps_every_slot_reachable() {
        // The no-drop retain's early-out skips the capacity-wide slot
        // remap + hole repair; the invariant that makes the skip sound
        // is that a drop-free pass (which may still adopt nodes in
        // place) leaves the table exactly as it found it. Collisions
        // force probe chains beyond the home slot.
        let mut cache = DenseCache::new(4);
        let arr = AstNode::Array {
            pool_index: 7,
            length: 3,
        };
        // 10 inserts under new(4)'s recycle cap (12), at 62% slot load —
        // probe chains are forced, recycles are not.
        for i in 0..10u32 {
            cache.insert(CacheEntry::from_node(
                i * 8,
                (i % 3) as u16,
                i * 8 + 4,
                &arr,
                0,
            ));
        }
        cache.retain_output_adopt(|_| true, |n| n.clone());
        for i in 0..10u32 {
            let entry = cache.get(i * 8, (i % 3) as u16, 0);
            assert!(
                entry.is_some(),
                "no-drop retain lost pos {} (atom {})",
                i * 8,
                i % 3
            );
            assert_eq!(entry.unwrap().end_pos, i * 8 + 4);
        }
    }

    #[test]
    fn test_retain_drop_repairs_probe_chains() {
        // Drops produce -1 holes; the lazily-materialized remap must
        // build its identity prefix correctly whether the first drop
        // is at the head of the pass or mid-pass, and the following
        // cluster repair must keep surviving cluster members
        // reachable.
        let mut cache = DenseCache::new(4);
        let node = AstNode::InputRef {
            offset: 0,
            length: 1,
        };
        for i in 0..10u32 {
            cache.insert(CacheEntry::from_node(i * 8, 2, i * 8 + 1, &node, 0));
        }
        // Drop every 7th entry (the head of the pass is a drop, so the
        // lazy remap's identity-prefix init is exercised; mid-pass
        // drops exercise the push path).
        cache.retain_output_adopt(|e| e.pos % (8 * 7) != 0, |n| n.clone());
        for i in 0..10u32 {
            let hit = cache.get(i * 8, 2, 0).is_some();
            assert_eq!(
                hit,
                i % 7 != 0,
                "pos {}: hit={} want kept={}",
                i * 8,
                hit,
                i % 7 != 0
            );
        }
    }

    #[test]
    fn test_retain_with_drops_keeps_slots_exact() {
        // The per-entry slot pass (the band adopt's diet): a sealed
        // prefix survives untouched while tail drops compact indices —
        // every slot must land on a live entry, every kept key (below
        // the seal and in the tail) must resolve through the probe
        // chains, and every dropped key must be gone. A stale or
        // dangling slot from the compaction breaks one of these.
        let mut cache = DenseCache::new(64);
        let node = AstNode::InputRef {
            offset: 0,
            length: 1,
        };
        // The sealed prefix: 14 entries.
        for i in 0..14u32 {
            cache.insert(CacheEntry::from_node(i * 8, 3, i * 8 + 1, &node, 0));
        }
        cache.seal_retained();
        // The fresh tail: 14 more, keys distinct from the prefix.
        for i in 0..14u32 {
            cache.insert(CacheEntry::from_node(
                1000 + i * 8,
                3,
                1008 + i * 8,
                &node,
                0,
            ));
        }
        // Drop every tail entry whose pos is a multiple of 24 (i % 3 == 1).
        cache.retain_output_adopt(|e| e.pos < 1000 || e.pos % 24 != 0, |n| n.clone());
        // No dangling slot: each occupied slot lands inside the live
        // entry set, and each live entry is reachable from its key.
        for slot in 0..cache.capacity {
            let idx = cache.slots[slot];
            if idx >= 0 {
                assert!((idx as usize) < cache.entries.len(), "dangling slot {slot}");
            }
        }
        for i in 0..14u32 {
            let hit = cache.get(i * 8, 3, 0).is_some();
            assert!(hit, "sealed prefix lost pos {}", i * 8);
        }
        for i in 0..14u32 {
            let hit = cache.get(1000 + i * 8, 3, 0).is_some();
            assert_eq!(
                hit,
                i % 3 != 1,
                "tail pos {}: hit={} want kept={}",
                1000 + i * 8,
                hit,
                i % 3 != 1
            );
        }
        assert_eq!(cache.entries.len(), 14 + 9);
        assert_eq!(cache.last_retain_drops, 5);
    }

    #[test]
    fn test_multi_hole_repair_never_strands_an_entry() {
        // The cascade-completeness pin: the old terminal-tracking
        // workset repaired each hole independently and could strand an
        // entry BEYOND a hole when an intermediate repair pulled its
        // run neighbor away (the edit-sequence identity test's
        // 1757-chain/1762-entry shape). The until-natural repair
        // merges every hole of the same run and parks only at a
        // natural empty, so no entry can end up past a hole on its
        // own chain. The exact probe of the failure: build a table,
        // punch three holes in one run, repair each ascending, and
        // assert the whole table stays reachable.
        let mut cache = DenseCache::new(64);
        let node = AstNode::InputRef {
            offset: 0,
            length: 1,
        };
        for i in 0..20u32 {
            cache.insert(CacheEntry::from_node(i * 8, 4, i * 8 + 1, &node, 0));
        }
        // Drop several entries of one probe neighborhood (the small
        // table's collisions put them in shared runs — the invariant
        // is what matters, not the exact slots).
        cache.retain_output_adopt(|e| e.pos % 32 != 0, |n| n.clone());
        // The whole-table reachability: the invariant every probe
        // walks. (compute_hash is the lookup key derivation without
        // the consume_all bit — these entries are plain.)
        for i in 0..cache.entries.len() {
            let mut s = DenseCache::compute_hash(cache.entries[i].pos, cache.entries[i].atom_id)
                & (cache.capacity - 1);
            let mut ok = false;
            while s < cache.capacity {
                let v = cache.slots[s];
                if v < 0 {
                    break;
                }
                if v == i as i32 {
                    ok = true;
                    break;
                }
                s += 1;
            }
            assert!(ok, "entry {i} unreachable through its chain");
        }
    }

    #[test]
    fn test_recycles_at_cap_instead_of_freezing() {
        // The cap bounds memory by recycling the cache, not by silently
        // dropping future inserts: after the cap is exceeded, a previously
        // missing key must still hit (parsanol-ruby#52 regression).
        let mut cache = DenseCache::new(8);
        let node = AstNode::InputRef {
            offset: 0,
            length: 1,
        };

        for i in 0..64u32 {
            cache.insert(CacheEntry::from_node(i, 1, i + 1, &node, 0));
        }

        // The first window is gone, but the most recent inserts must hit.
        assert!(cache.get(63, 1, 0).is_some(), "recent insert must hit");
        assert!(cache.get(63, 1, 0).is_some(), "repeat lookup must hit");
        // Memory stays bounded at the recycle cap: new(8) rounds capacity
        // to 16 and derives the cap from it, and the newest-half recycle
        // keeps every post-warm-up len within that cap (the newest half
        // plus the incoming insert can never exceed it).
        assert!(
            cache.len() <= 12,
            "len must stay within the recycle cap: {}",
            cache.len()
        );
    }

    #[test]
    fn test_cache_miss() {
        let mut cache = DenseCache::new(16);

        let entry = cache.get(0, 1, 0);
        assert!(entry.is_none());

        let (hits, misses, _) = cache.stats();
        assert_eq!(hits, 0);
        assert_eq!(misses, 1);
    }

    #[test]
    fn test_resize() {
        // Use a large enough estimated size so max_entries doesn't cap inserts
        let mut cache = DenseCache::new(128);

        // Insert enough entries to trigger resize
        for i in 0..100 {
            let node = AstNode::InputRef {
                offset: i,
                length: 1,
            };
            cache.insert(CacheEntry::from_node(i, 0, i + 1, &node, 0));
        }

        // All entries should still be accessible
        for i in 0..100 {
            let entry = cache.get(i, 0, 0);
            assert!(entry.is_some(), "Entry {} not found after resize", i);
        }
    }

    #[test]
    fn test_clear() {
        let mut cache = DenseCache::new(16);

        let node = AstNode::Nil;
        cache.insert(CacheEntry::from_node(0, 1, 5, &node, 0));

        assert!(!cache.is_empty());

        cache.clear();

        assert!(cache.is_empty());
        assert!(cache.get(0, 1, 0).is_none());
    }

    #[test]
    fn test_hit_rate() {
        let mut cache = DenseCache::new(16);

        let node = AstNode::Nil;
        cache.insert(CacheEntry::from_node(0, 1, 5, &node, 0));

        // Hit
        cache.get(0, 1, 0);
        // Miss
        cache.get(1, 1, 0);
        // Hit
        cache.get(0, 1, 0);

        let (hits, misses, hit_rate) = cache.stats();
        assert_eq!(hits, 2);
        assert_eq!(misses, 1);
        assert!((hit_rate - 0.666).abs() < 0.01);
    }

    #[test]
    fn test_cache_entry_size() {
        // CacheEntry with inlined node data:
        // pos(4) + end_pos(4) + data_a(4) + data_b(4) + atom_id(2) + tag(1) + success(1) + generation(4) = 24
        assert_eq!(std::mem::size_of::<CacheEntry>(), 24);
        assert_eq!(std::mem::align_of::<CacheEntry>(), 4);
    }

    #[test]
    fn test_node_reconstruction() {
        // Test Nil
        let entry = CacheEntry::from_node(0, 0, 0, &AstNode::Nil, 0);
        assert!(entry.success);
        assert_eq!(entry.node_tag, NodeTag::Nil);
        assert_eq!(entry.to_node(), AstNode::Nil);

        // Test StringRef
        let node = AstNode::StringRef { pool_index: 42 };
        let entry = CacheEntry::from_node(0, 0, 5, &node, 0);
        assert_eq!(entry.to_node(), node);

        // Test InputRef
        let node = AstNode::InputRef {
            offset: 100,
            length: 20,
        };
        let entry = CacheEntry::from_node(0, 0, 120, &node, 0);
        assert_eq!(entry.to_node(), node);

        // Test Array
        let node = AstNode::Array {
            pool_index: 500,
            length: 3,
        };
        let entry = CacheEntry::from_node(0, 0, 0, &node, 0);
        assert_eq!(entry.to_node(), node);

        // Test Hash
        let node = AstNode::Hash {
            pool_index: 1000,
            length: 5,
        };
        let entry = CacheEntry::from_node(0, 0, 0, &node, 0);
        assert_eq!(entry.to_node(), node);
    }

    #[test]
    fn test_failure_entry() {
        let entry = CacheEntry::failure(100, 42);
        assert!(!entry.success);
        assert_eq!(entry.pos, 100);
        assert_eq!(entry.atom_id, 42);
        assert_eq!(entry.node_tag, NodeTag::Nil);
    }

    #[test]
    fn test_cache_memory_bound() {
        let tiny = DenseCache::for_input(16, 2);
        assert!(
            tiny.memory_usage() < 200 * 1024,
            "tiny cache: {}",
            tiny.memory_usage()
        );

        // A giant input works inside the memo window now: the slot table
        // and the entry tier clamp at WORKING_WINDOW_ENTRIES regardless
        // of the nominal surface, so the whole cache stays ~2 MiB (see
        // `for_input`). The old contract reserved the full 2M-entry tier
        // (~62 MiB) — that reserve priced every probe against cold tables
        // and bought nothing on linear-scan inputs.
        let giant = DenseCache::for_input(usize::MAX / 2, 10_000);
        assert!(
            giant.memory_usage() > 1024 * 1024,
            "giant cache should still reserve the windowed tiers: {}",
            giant.memory_usage()
        );
        assert!(
            giant.memory_usage() <= 8 * 1024 * 1024,
            "cache exceeded its documented window bound: {}",
            giant.memory_usage()
        );
    }

    #[test]
    fn test_snapshot_entries_beyond_cap_do_not_double_slots_per_insert() {
        let mut cache = DenseCache::new(16);
        for pos in 0..40u32 {
            cache.insert(CacheEntry {
                pos,
                atom_id: 1,
                generation: SNAPSHOT_BIT,
                success: true,
                ..CacheEntry::default()
            });
        }

        assert_eq!(
            cache.len(),
            40,
            "snapshot entries must be retained past the cap"
        );
        assert!(
            cache.capacity() <= 128,
            "slot table grew past the load-factor schedule: {}",
            cache.capacity()
        );
        for pos in 0..40u32 {
            assert!(cache.get(pos, 1, 0).is_some(), "snapshot {pos} missing");
        }
    }

    /// The P2 invariant pin: a snapshot-marked entry survives a live
    /// arena rollback (its node data lives in the stable snapshot
    /// arena) while a plain entry of the same generation dies -- the
    /// exemption is the boundary, not a general pass.
    #[test]
    fn snapshot_entries_survive_live_arena_rollbacks_and_plain_entries_do_not() {
        let mut cache = DenseCache::new(8);
        let node = AstNode::InputRef {
            offset: 0,
            length: 1,
        };

        cache.insert(CacheEntry::from_node(10, 1, 11, &node, 5));
        let mut snap = CacheEntry::from_node(20, 1, 21, &node, 5);
        snap.make_snapshot(7, 9);
        cache.insert(snap);

        // The arena rolled back: generation moved 5 -> 6.
        assert!(
            cache.get(10, 1, 6).is_none(),
            "the plain entry must die with the rollback"
        );
        let hit = cache
            .get(20, 1, 6)
            .expect("the snapshot entry must survive the rollback");
        assert!(hit.is_snapshot(), "the survivor is the snapshot entry");
    }

    /// The integrity gate in its total form: a deliberately stranded
    /// table (a punched hole cuts a chain before its entry) must not
    /// panic the index probe — the old `slot_of_index` hit its
    /// unreachable mid-pass (the rs#763 crash class). The bounded
    /// probe detects the strand, repairs via the full rebuild, and
    /// the caller proceeds on a table where every entry is reachable.
    #[test]
    fn stranded_chain_repairs_via_bounded_probe_instead_of_panicking() {
        let mut cache = DenseCache::new(16);
        // Colliding keys guarantee shared chains: atom 1 at every
        // multiple of 160 collides heavily at capacity 16.
        for i in 0..8u32 {
            let node = AstNode::InputRef {
                offset: i,
                length: 1,
            };
            cache.insert(CacheEntry::from_node(i * 160, 1, i * 160 + 1, &node, 0));
        }
        // Find a colliding pair whose slots share one chain: punch the
        // earlier member's slot; the later member becomes stranded
        // beyond the hole (the anomaly the shift's slot surgery once
        // produced upstream).
        let mut punched = None;
        'outer: for a in 0..8usize {
            for b in (a + 1)..8usize {
                let (ea, eb) = (&cache.entries[a], &cache.entries[b]);
                let home_a = DenseCache::entry_home(ea, cache.capacity);
                let home_b = DenseCache::entry_home(eb, cache.capacity);
                if home_a == home_b {
                    punched = Some((a, b, home_a));
                    break 'outer;
                }
            }
        }
        let (a, b, home) = punched.expect("small table must contain a colliding pair");
        let slot_a = cache
            .slot_of_index_bounded(a)
            .expect("intact table: the first member is reachable");
        cache.slots[slot_a] = -1; // the anomaly
                                  // The bounded probe must see the strand, not walk past it.
        assert!(
            cache.slot_of_index_bounded(b).is_none(),
            "the punched chain must leave the later member stranded"
        );
        // The repaired probe rebuilds and succeeds instead of
        // panicking; the table is whole again afterwards.
        let slot_b = cache.slot_of_index_repaired(b);
        assert_eq!(
            DenseCache::entry_home(&cache.entries[b], cache.capacity),
            home,
            "sanity: the entry's home is unchanged by the repair"
        );
        let _ = slot_b;
        // And plain lookups hit again for every entry.
        for i in 0..8u32 {
            let hit = cache
                .get(i * 160, 1, 0)
                .unwrap_or_else(|| panic!("entry {i} must be reachable after the repair"));
            assert_eq!(hit.end_pos, i * 160 + 1);
        }
    }
}

/// The lazy frame's differential: two tables seeded alike take the same
/// edit sequence — one through the eager prune, one through the frame
/// — with the same fresh inserts after every edit, and every lookup
/// must agree (hit or miss, and the whole returned entry). This pins
/// the frame's exactness against the prune it replaces, independently
/// of the splice machinery that drives it.
#[cfg(test)]
mod frame_differential {
    use super::*;

    fn diff_trace() -> bool {
        static ON: std::sync::OnceLock<bool> = std::sync::OnceLock::new();
        *ON.get_or_init(|| std::env::var("PARG_FRAME_DIFF_TRACE").is_ok())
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
    }

    fn leaf(pos: u32, end: u32, atom: u16) -> CacheEntry {
        CacheEntry {
            pos,
            end_pos: end,
            node_data_a: pos,
            node_data_b: end - pos,
            atom_id: atom,
            node_tag: NodeTag::InputRef,
            success: true,
            generation: 0,
        }
    }

    fn seeded(len: u32, atoms: u16, rng: &mut Lcg) -> DenseCache {
        let mut cache = DenseCache::for_input(len as usize, atoms as usize);
        // The root at 0 spanning the document, in both consume_all
        // flavors; leaves of every atom at a stride, with spans that
        // cross each other.
        for atom in 0..atoms {
            let mut p = 0;
            while p < len {
                let span = 1 + (rng.next() % 12) as u32;
                cache.insert(leaf(p, (p + span).min(len), atom));
                p += 1 + (rng.next() % 5) as u32;
            }
        }
        cache.insert(leaf(0, len, 0));
        let mut e = leaf(0, len, 0);
        e.set_consume_all(true);
        cache.insert(e);
        // A few failures (zero width).
        for _ in 0..8 {
            let p = (rng.next() % len as u64) as u32;
            cache.insert(CacheEntry::failure(p, (rng.next() % atoms as u64) as u16));
        }
        cache
    }

    fn agree(
        eager: &mut DenseCache,
        framed: &mut DenseCache,
        len: u32,
        atoms: u16,
        step: usize,
        edit: (u32, u32, i64),
    ) {
        for pos in 0..=len {
            for atom in 0..atoms {
                for ca in [false, true] {
                    let x = eager.get_ca(pos, atom, 0, ca).copied();
                    let y = framed.get_ca(pos, atom, 0, ca).copied();
                    if x != y {
                        let frame = framed.frame.clone();
                        if let Some(f) = &frame {
                            let key = f.to_frame(pos);
                            eprintln!("DIVERGE step {step} edit {edit:?} lookup ({pos}, {atom}, ca {ca}) eager {x:?} framed {y:?} key {key} hw {}", f.high_water());
                            for (i, e) in framed.entries().enumerate() {
                                if e.atom_id == atom && e.pos.abs_diff(key) <= 3 {
                                    eprintln!(
                                        "  cand idx {i} pos {} end {} killed {} -> cur {}..{}",
                                        e.pos,
                                        e.end_pos,
                                        f.killed(
                                            i,
                                            e.pos,
                                            e.end_pos,
                                            f.to_cur(e.pos),
                                            f.to_cur(e.end_pos),
                                            e.atom_id,
                                        ),
                                        f.to_cur(e.pos),
                                        f.to_cur(e.end_pos)
                                    );
                                }
                            }
                            eprintln!(
                                "  records {:?} kills {:?}",
                                f.records_debug(),
                                f.kills_debug()
                            );
                            let near: Vec<(usize, u32, u32, bool, u32, u32)> = framed
                                .entries()
                                .enumerate()
                                .filter(|(_, e)| {
                                    e.atom_id == atom && (key - 6..=key + 6).contains(&e.pos)
                                })
                                .map(|(i, e)| {
                                    (
                                        i,
                                        e.pos,
                                        e.end_pos,
                                        f.killed(
                                            i,
                                            e.pos,
                                            e.end_pos,
                                            f.to_cur(e.pos),
                                            f.to_cur(e.end_pos),
                                            e.atom_id,
                                        ),
                                        f.to_cur(e.pos),
                                        f.to_cur(e.end_pos),
                                    )
                                })
                                .collect();
                            eprintln!("  framed near: {near:?}");
                            let near: Vec<(usize, u32, u32)> = eager
                                .entries()
                                .enumerate()
                                .filter(|(_, e)| {
                                    e.atom_id == atom && (pos - 6..=pos + 6).contains(&e.pos)
                                })
                                .map(|(i, e)| (i, e.pos, e.end_pos))
                                .collect();
                            eprintln!("  eager near: {near:?}");
                        }
                        panic!("frame diverges from the eager prune");
                    }
                }
            }
        }
    }

    /// `typing_runs` lands every edit at a moving caret instead of
    /// anywhere in the document: a backspace, a forward delete or a few
    /// typed bytes. Consecutive deletions then meet in frame
    /// coordinates (rs#917's layout slip), which the scattered edits
    /// rarely produce.
    fn run(seed: u64, rounds: usize, no_shift_as_prune_before: bool, typing_runs: bool) {
        let mut rng = Lcg(seed);
        let atoms = 6u16;
        let mut len = 300u32 + (rng.next() % 300) as u32;
        let mut eager = seeded(len, atoms, &mut rng);
        let mut framed = eager.clone();
        let mut caret = len / 2;
        for step in 0..rounds {
            let drawn = (
                (rng.next() % (len as u64 + 1)) as u32,
                (rng.next() % 4) as u32,
                (rng.next() % 6) as u32,
            );
            let (cutoff, del, ins) = if typing_runs {
                match drawn.1 % 3 {
                    // A backspace takes the byte before the caret.
                    0 => (caret.saturating_sub(1), drawn.2 % 2, 0),
                    // A forward delete takes bytes at it.
                    1 => (caret, 1 + drawn.2 % 2, 0),
                    // Typing puts bytes in at it.
                    _ => (caret, 0, 1 + drawn.2 % 3),
                }
            } else {
                drawn
            };
            let cutoff = cutoff.min(len);
            let del = del.min(len - cutoff);
            let delta = ins as i64 - del as i64;
            // A backspace moves the caret onto its cutoff.
            if typing_runs {
                caret = if cutoff < caret { cutoff } else { caret + ins };
            }
            let e_old = cutoff + del;
            let ilc = delta != 0;
            // The edit's parse inserts a few entries around the edit.
            // The edit's parse inserts a few entries around the edit,
            // never past the document's end (a parser's positions are
            // `pos <= len`).
            let after = (len as i64 + delta) as u32;
            let fresh: Vec<CacheEntry> = (0..6)
                .map(|_| {
                    let p = (cutoff + (rng.next() % 6) as u32).min(after);
                    let end = (p + 1 + (rng.next() % 7) as u32).min(after).max(p);
                    let atom = (rng.next() % atoms as u64) as u16;
                    leaf(p, end, atom)
                })
                .collect();
            if delta != 0 {
                eager.shift_and_prune(cutoff as usize, e_old as usize, delta, 0, ilc);
            } else if no_shift_as_prune_before {
                eager.prune_before(cutoff as usize, 0, ilc);
            } else {
                eager.shift_and_prune(cutoff as usize, e_old as usize, 0, 0, ilc);
            }
            for f in &fresh {
                eager.insert(*f);
            }
            framed.begin_edit(
                FrameEdit {
                    cutoff,
                    end_old: e_old,
                    delta,
                    input_len: (len as i64 + delta) as usize,
                    input_len_changed: ilc,
                    kill_to_end: delta == 0 && no_shift_as_prune_before,
                },
                0,
            );
            for f in &fresh {
                framed.insert(*f);
            }
            len = (len as i64 + delta) as u32;
            if diff_trace() {
                let frame = framed.frame.clone();
                eprintln!(
                    "TRACE step {step} edit ({cutoff}, {e_old}, {delta}) -> eager {:?} framed {:?}; frame edits {:?} kills {:?}",
                    eager.get_ca(190, 1, 0, false).map(|e| (e.pos, e.end_pos)),
                    framed.get_ca(190, 1, 0, false).map(|e| (e.pos, e.end_pos)),
                    frame.as_ref().map(|f| f.records_debug()),
                    frame.as_ref().map(|f| f.kills_debug())
                );
            }
            agree(
                &mut eager,
                &mut framed,
                len,
                atoms,
                step,
                (cutoff, e_old, delta),
            );
        }
    }

    #[test]
    fn the_frame_agrees_with_the_eager_shift_prune() {
        for seed in 1u64..=12 {
            run(seed.wrapping_mul(0x9e3779b9), 80, false, false);
        }
    }

    #[test]
    fn the_frame_agrees_with_the_no_shift_prune() {
        for seed in 1u64..=6 {
            run(seed.wrapping_mul(0x2545f491), 60, true, false);
        }
    }

    #[test]
    fn the_frame_agrees_with_the_eager_shift_prune_on_typing_runs() {
        for seed in 1u64..=10 {
            run(seed.wrapping_mul(0x85eb_ca6b), 120, false, true);
        }
    }

    #[test]
    fn an_entry_past_chained_deletions_reads_back_where_it_was_stored() {
        // rs#917: "bc" goes, then the byte before that dead interval.
        // Both collapse onto one current start; the plain area past them
        // was laid into the dead interval, so the next parse's entries
        // there were stored short and a hit named another position.
        // Atom 3 is never seeded: the entry looked up is the one stored.
        let mut len = 300u32;
        let atoms = 4u16;
        let mut eager = seeded(len, 3, &mut Lcg(9));
        let mut framed = eager.clone();
        let script = [(100u32, 2u32), (99, 1), (97, 1), (98, 0), (96, 2)];
        for (step, (cutoff, del)) in script.into_iter().enumerate() {
            let e_old = cutoff + del;
            let delta = -(del as i64);
            len = (len as i64 + delta) as u32;
            eager.shift_and_prune(cutoff as usize, e_old as usize, delta, 0, delta != 0);
            framed.begin_edit(
                FrameEdit {
                    cutoff,
                    end_old: e_old,
                    delta,
                    input_len: len as usize,
                    input_len_changed: delta != 0,
                    kill_to_end: false,
                },
                0,
            );
            // The edit's parse stores an entry well past the point.
            eager.insert(leaf(150, 154, 3));
            framed.insert(leaf(150, 154, 3));
            let hit = framed
                .get(150, 3, 0)
                .copied()
                .expect("found where it was stored");
            assert_eq!((hit.pos, hit.end_pos), (150, 154), "step {step}");
            agree(
                &mut eager,
                &mut framed,
                len,
                atoms,
                step,
                (cutoff, e_old, delta),
            );
        }
    }

    #[test]
    fn the_frame_compacts_to_the_eager_table() {
        let mut rng = Lcg(77);
        let atoms = 5u16;
        let mut len = 500u32;
        let mut eager = seeded(len, atoms, &mut rng);
        let mut framed = eager.clone();
        for step in 0..40 {
            let cutoff = (rng.next() % (len as u64 + 1)) as u32;
            let delta = (rng.next() % 5) as i64 - 1;
            let e_old = (cutoff as i64 - delta.min(0)) as u32;
            eager.shift_and_prune(cutoff as usize, e_old as usize, delta, 0, delta != 0);
            framed.begin_edit(
                FrameEdit {
                    cutoff,
                    end_old: e_old,
                    delta,
                    input_len: (len as i64 + delta) as usize,
                    input_len_changed: delta != 0,
                    kill_to_end: false,
                },
                0,
            );
            len = (len as i64 + delta) as u32;
            if step % 7 == 6 {
                framed.compact_frame();
                assert_eq!(framed.frame_edits(), 0);
                agree(
                    &mut eager,
                    &mut framed,
                    len,
                    atoms,
                    step,
                    (cutoff, e_old, delta),
                );
                assert_eq!(
                    eager.len(),
                    framed.len(),
                    "step {step}: compaction kept dead entries"
                );
            }
        }
    }

    /// A frame compaction sliced across steps (the fast path's
    /// scheduling) leaves the same table as the whole compaction, in
    /// both its entries and its slot-table lookups; the slice boundary
    /// is strict: the memo-wide entry points (`begin_edit`, `insert`,
    /// the retention) finish it first, and before the budget a slice is
    /// a no-op.
    #[test]
    fn the_sliced_compaction_equals_the_whole_compaction() {
        use super::frame::FRAME_EDITS;
        let atoms = 5u16;
        let mut rng = Lcg(0x515C);
        let mut cache = seeded(600, atoms, &mut rng);
        let mut len = 600u32;
        // Reach the frame's edit budget: non-touching replacements at
        // fixed spacing (the budget check runs before the registration
        // that fills the last slot, so the 32nd edit does not compact).
        for i in 0..FRAME_EDITS as u32 {
            let cutoff = 10 + i * 15;
            let end_old = cutoff + 2;
            let delta = 1i64;
            cache.begin_edit(
                FrameEdit {
                    cutoff,
                    end_old,
                    delta,
                    input_len: (len as i64 + delta) as usize,
                    input_len_changed: false,
                    kill_to_end: false,
                },
                0,
            );
            len = (len as i64 + delta) as u32;
        }
        assert_eq!(cache.frame_edits(), FRAME_EDITS);
        assert!(cache.frame.is_some());
        assert!(cache.compaction.is_none());

        // Before the budget, a slice does nothing.
        let mut early = seeded(200, atoms, &mut Lcg(9));
        early.begin_edit(
            FrameEdit {
                cutoff: 20,
                end_old: 21,
                delta: 1,
                input_len: 201,
                input_len_changed: true,
                kill_to_end: false,
            },
            0,
        );
        assert!(!early.advance_frame_compaction(64));
        assert!(early.compaction.is_none());
        assert_eq!(early.frame_edits(), 1);

        // The whole compaction is the reference.
        let mut whole = cache.clone();
        whole.compact_frame();
        assert_eq!(whole.frame_edits(), 0);
        assert!(whole.compaction.is_none());

        // The same table, advanced in uneven slices.
        let mut sliced = cache.clone();
        assert!(!sliced.advance_frame_compaction(17), "a partial slice");
        assert!(sliced.compaction.is_some(), "the first slice starts it");
        for budget in [1usize, 7, 33, 128] {
            if sliced.compaction.is_none() {
                break;
            }
            sliced.advance_frame_compaction(budget);
        }
        sliced.finish_frame_compaction();
        assert!(sliced.compaction.is_none());
        assert_eq!(sliced.frame_edits(), 0);
        assert_eq!(sliced.entries, whole.entries, "the rows and their keys");
        assert_eq!(sliced.len(), whole.len());
        assert_eq!(sliced.tail_base, whole.tail_base);
        agree(&mut whole, &mut sliced, len, atoms, 0, (0, 0, 0));

        // An insert interrupts a slice: it finishes the compaction first,
        // and the table matches a whole compaction followed by the insert.
        let mut interrupted = cache.clone();
        assert!(!interrupted.advance_frame_compaction(5), "partial slice");
        assert!(interrupted.compaction.is_some());
        interrupted.insert(leaf(3, 9, 1));
        assert!(interrupted.compaction.is_none());
        let mut expected = whole.clone();
        expected.insert(leaf(3, 9, 1));
        assert_eq!(interrupted.entries, expected.entries);

        // A begin_edit mid-slice closes the compaction then registers on
        // the fresh base, matching whole-compaction-then-edit.
        let mut interrupted = cache.clone();
        assert!(!interrupted.advance_frame_compaction(5));
        let edit = FrameEdit {
            cutoff: 40,
            end_old: 40,
            delta: 1,
            input_len: len as usize + 1,
            input_len_changed: true,
            kill_to_end: false,
        };
        interrupted.begin_edit(edit, 0);
        let mut expected = cache.clone();
        expected.compact_frame();
        expected.begin_edit(edit, 0);
        assert_eq!(interrupted.frame_edits(), expected.frame_edits());
        assert_eq!(interrupted.entries, expected.entries);
        agree(
            &mut expected,
            &mut interrupted,
            len + 1,
            atoms,
            1,
            (40, 40, 1),
        );
    }
}
