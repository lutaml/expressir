//! Arena allocator for AST nodes
//!
//! This arena allocator provides O(1) allocation for parse trees.
//! All nodes are allocated in a single contiguous memory region,
//! providing excellent cache locality and O(1) deallocation (just reset).

use super::ast::AstNode;
use std::collections::HashMap;
use std::mem;

/// Checkpoint for arena rollback
#[derive(Debug, Clone, Copy)]
pub struct ArenaCheckpoint {
    array_pool_len: usize,
    hash_pool_len: usize,
    generation: u32,
}

/// String pool entry
#[derive(Debug, Clone, Copy)]
struct StringPoolEntry {
    /// Offset into the string_data buffer
    offset: u32,
    /// Length of the string in bytes
    length: u32,
    /// Original input offset (used when returning InputRef for batch encoding)
    input_offset: u32,
}

/// Hash pool entry - key-value pair
#[derive(Debug, Clone)]
struct HashPoolEntry {
    /// Key string pool index
    key_pool_index: u32,
    /// Value node
    value: AstNode,
}

/// Array pool entry - stores AstNode directly
#[derive(Debug, Clone)]
struct ArrayPoolEntry {
    /// The AST node
    value: AstNode,
}

/// The old→new pool-index maps `AstArena::compact` returns: the
/// caller rewrites the handle holders it owns beyond the arena (the
/// flattened cache entries). Slot i holds the entry's new index, or
/// `u32::MAX` for a dropped (dead) slot.
pub struct PoolRemap {
    /// Array pool: old index → new index.
    pub array: Vec<u32>,
    /// Hash pool: old index → new index.
    pub hash: Vec<u32>,
}

/// A container's leaf span as its record answers it
/// ([`AstArena::container_span`]).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[non_exhaustive]
pub enum ContainerSpan {
    /// (first leaf offset, last leaf end) in the current coordinates.
    Span(u32, u32),
    /// The container holds no `InputRef`.
    Leafless,
    /// No record answers for this container: the caller descends.
    Unknown,
}

/// One container's record in a container-tracked arena: the leaf slots
/// bounding its subtree and the container holding it, so a span probe is
/// a read instead of a descent and an in-place patch can walk upward.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
struct ContainerRecord {
    /// The container's start slot in its pool.
    start: u32,
    /// Its item count.
    len: u32,
    /// The container holding this one's handle (`INDEX_HASH` flags the
    /// hash pool), or `NO_SLOT`.
    parent: u32,
    /// The subtree's leftmost and rightmost leaf slot, or `NO_LEAF`.
    first: u32,
    last: u32,
    /// The arena epoch at the container's store: a slot a rollback or a
    /// reset made reusable starts a new one.
    epoch: u32,
    /// The structure clock this record's extremes were last confirmed at.
    stamp: u32,
    /// A second container claimed this one as a child.
    forked: bool,
}

const NO_SLOT: u32 = u32::MAX - 1;
const NO_LEAF: u32 = u32::MAX;

fn container_node(hash: bool, start: u32, len: u32) -> AstNode {
    if hash {
        AstNode::Hash {
            pool_index: start,
            length: len,
        }
    } else {
        AstNode::Array {
            pool_index: start,
            length: len,
        }
    }
}

/// The arena allocator
#[derive(Debug)]
pub struct AstArena {
    /// String data storage
    string_data: Vec<u8>,
    /// String pool (offset, length) pairs
    string_pool: Vec<StringPoolEntry>,
    /// Hash map for O(1) string lookup (hash -> pool index)
    /// Only used when string_pool.len() >= 64
    string_hash: HashMap<u64, usize>,
    /// Array pool - stores AST nodes
    array_pool: Vec<ArrayPoolEntry>,
    /// Hash pool - key-value pairs
    hash_pool: Vec<HashPoolEntry>,
    /// Every `InputRef` stored in either pool as (offset, slot), the
    /// hash pool flagged in the slot's top bit: the incremental
    /// session's span shift walks THIS (8 bytes per leaf) instead of
    /// both pools whole (16-24 bytes per node, containers included) —
    /// doc0's shift measured 13 us over ~13k pool entries of which
    /// ~40% are leaves. Rebuilt at compaction (dead leaves drop out).
    input_ref_index: Vec<(u32, u32)>,
    /// For every array-pool slot that holds a leaf, its position in
    /// `input_ref_index` — so a slot overwritten in place (the splice's
    /// spine patch) can move its entry in O(1). Hash-pool leaves need no
    /// entry: only array slots are overwritten.
    leaf_pos: HashMap<u32, u32>,
    /// Whether `leaf_pos` matches `input_ref_index` (the map is built
    /// lazily: the plain parse only pushes the index, and the splice's
    /// in-place patch — its only reader — rebuilds the map on first
    /// use; the per-leaf insert it replaced measured ~6% of a corpus
    /// parse, #836).
    leaf_pos_exact: bool,
    /// Whether the map is maintained incrementally (the incremental
    /// session's mode, primed after its initial parse). Off for plain
    /// parses: the per-leaf insert measured ~6% of a corpus parse.
    leaf_pos_tracked: bool,
    /// Container tracking (the L3 tier's arena record). Off for plain
    /// parses: every store then pays one branch and nothing else. Per
    /// pool slot, the record's index + 1 (0: no container starts there).
    array_rec: Vec<u32>,
    hash_rec: Vec<u32>,
    /// Each pool's records, sorted by start slot (a rollback truncates
    /// them by binary search).
    array_records: Vec<ContainerRecord>,
    hash_records: Vec<ContainerRecord>,
    containers_tracked: bool,
    container_epoch: u32,
    /// Bumped when an in-place write could not be walked up every chain
    /// holding its subtree: records confirmed before it are re-derived
    /// on their next read.
    structure_clock: u32,
    /// Original input string (for InputRef offset lookup)
    input: Option<String>,
    /// Generation counter for cache invalidation on rollback
    /// Incremented each time rollback is called
    generation: u32,
    /// Process-unique identity (rs#174): dynamic-outcome caches tag
    /// entries with the storing arena's id. Temp arenas are dropped
    /// per dynamic invocation and addresses can be reused by later
    /// allocations — an id never is, so a stale entry can never replay
    /// AstNode indices into a different arena.
    id: usize,
}

static ARENA_ID: std::sync::atomic::AtomicUsize = std::sync::atomic::AtomicUsize::new(1);

impl AstArena {
    /// Process-unique identity for this arena (stable across clones
    /// and rollbacks; never reused by a later arena).
    #[inline]
    pub fn id(&self) -> usize {
        self.id
    }
}

impl Default for AstArena {
    fn default() -> Self {
        Self::new()
    }
}

impl AstArena {
    /// Create a new arena with default capacity
    #[inline]
    pub fn new() -> Self {
        Self::with_capacity(256)
    }

    /// Create a new arena with specified initial capacity
    #[inline]
    pub fn with_capacity(capacity: usize) -> Self {
        Self {
            string_data: Vec::with_capacity(4096),
            string_pool: Vec::with_capacity(capacity),
            string_hash: HashMap::new(),
            array_pool: Vec::with_capacity(capacity * 2),
            input_ref_index: Vec::new(),
            leaf_pos: HashMap::new(),
            leaf_pos_exact: true,
            leaf_pos_tracked: false,
            array_rec: Vec::new(),
            hash_rec: Vec::new(),
            array_records: Vec::new(),
            hash_records: Vec::new(),
            containers_tracked: false,
            container_epoch: 0,
            structure_clock: 0,
            hash_pool: Vec::with_capacity(capacity),
            input: None,
            generation: 0,
            id: ARENA_ID.fetch_add(1, std::sync::atomic::Ordering::Relaxed),
        }
    }

    /// Create a new arena sized for a given input length
    ///
    /// This pre-allocates memory based on expected AST size to reduce
    /// reallocations during parsing.
    ///
    /// # Arguments
    /// * `input_len` - Length of the input string to be parsed
    ///
    /// # Returns
    /// A new arena with appropriately sized buffers
    #[inline]
    pub fn for_input(input_len: usize) -> Self {
        // Estimate AST node count: roughly proportional to input size.
        // A per-char corpus (json) materializes near one span + shape
        // node per byte; the old /50 estimate with a 20_000 clamp
        // regrew the pools several times per parse (the profiled
        // memmove/malloc churn), so size at a quarter of the input and
        // let growth handle outliers.
        let estimated_nodes = (input_len / 4).clamp(64, 4_000_000);

        // String pool: typically smaller than node count (only for keys/literals)
        let string_capacity = (estimated_nodes / 4).max(32);

        // The array pool's true demand is ~1.4 entries/byte on the
        // per-char corpora (the pool probe: doc3.json 151,823 B →
        // 216,954 entries); the /4-based seed doubled twice per parse,
        // each growth a large-block realloc copy. Seed at 2x the input
        // so the json-class corpora never grow (Phase 2, rs#574).
        let array_capacity = input_len.saturating_mul(2).max(estimated_nodes * 2);

        // String data: estimate ~8 bytes per string on average
        let string_data_capacity = string_capacity * 8;

        Self {
            string_data: Vec::with_capacity(string_data_capacity),
            string_pool: Vec::with_capacity(string_capacity),
            string_hash: HashMap::with_capacity(string_capacity),
            array_pool: Vec::with_capacity(array_capacity),
            input_ref_index: Vec::new(),
            leaf_pos: HashMap::new(),
            leaf_pos_exact: true,
            leaf_pos_tracked: false,
            array_rec: Vec::new(),
            hash_rec: Vec::new(),
            array_records: Vec::new(),
            hash_records: Vec::new(),
            containers_tracked: false,
            container_epoch: 0,
            structure_clock: 0,
            hash_pool: Vec::with_capacity(estimated_nodes),
            input: None,
            id: ARENA_ID.fetch_add(1, std::sync::atomic::Ordering::Relaxed),
            generation: 0,
        }
    }

    /// Set the original input string (for InputRef offset lookup)
    #[inline]
    pub fn set_input(&mut self, input: String) {
        self.input = Some(input);
    }

    /// Get the original input string
    #[inline]
    pub fn get_input(&self) -> &str {
        self.input.as_deref().unwrap_or("")
    }

    /// Get the current capacity
    #[inline]
    pub fn capacity(&self) -> usize {
        self.array_pool.capacity()
    }

    /// The pool occupancy snapshot (array, hash, string-pool, string-data)
    /// — the tree-build sizing probes.
    #[inline]
    pub fn pool_stats(&self) -> (usize, usize, usize, usize) {
        (
            self.array_pool.len(),
            self.hash_pool.len(),
            self.string_pool.len(),
            self.string_data.len(),
        )
    }

    /// Get the current number of allocated arrays
    #[inline]
    pub fn len(&self) -> usize {
        self.array_pool.len()
    }

    /// Check if the arena is empty (no parse data in array/hash pools)
    ///
    /// Note: This does NOT check string_pool, as strings are preserved
    /// across resets for interning efficiency.
    #[inline]
    pub fn is_empty(&self) -> bool {
        self.array_pool.is_empty() && self.hash_pool.is_empty()
    }

    /// Reset the arena for reuse
    ///
    /// This clears all pools but retains allocated memory.
    /// Strings are preserved for interning efficiency.
    /// O(1) operation.
    #[inline]
    pub fn reset(&mut self) {
        self.reset_with_options(false)
    }

    /// Reset the arena with configurable string clearing
    ///
    /// # Arguments
    /// * `clear_strings` - If true, clears the string pool and string data.
    ///   If false, strings are preserved for interning efficiency.
    ///
    /// # When to use
    /// - `clear_strings = false` (default): Best for repeated parsing of similar inputs
    ///   where strings are likely to be reused (e.g., parsing multiple JSON files with
    ///   similar keys)
    /// - `clear_strings = true`: Best for long-running processes that parse many
    ///   different inputs, to prevent unbounded memory growth in the string pool
    ///
    /// # Example
    /// ```ignore
    /// let mut arena = AstArena::new();
    ///
    /// // Parse first input
    /// let result1 = parser.parse(input1, &mut arena);
    /// arena.reset(); // Keep strings for reuse
    ///
    /// // Parse second input (can reuse strings from first)
    /// let result2 = parser.parse(input2, &mut arena);
    /// arena.reset_with_options(true); // Clear strings to free memory
    /// ```
    #[inline]
    pub fn reset_with_options(&mut self, clear_strings: bool) {
        // Always clear the pools that grow per-parse
        self.array_pool.clear();
        self.hash_pool.clear();

        // Optionally clear string pools
        if clear_strings {
            self.string_data.clear();
            self.string_pool.clear();
            self.string_hash.clear();
        }
        self.drop_container_records();
    }

    /// Clear only the string pools
    ///
    /// Use this when you want to free string memory while keeping
    /// the array and hash pool state (uncommon).
    #[inline]
    pub fn clear_strings(&mut self) {
        self.string_data.clear();
        self.string_pool.clear();
        self.string_hash.clear();
    }

    /// Save a checkpoint of the arena state
    ///
    /// Returns the current pool lengths. Use with `rollback` to restore
    /// the arena to this state, discarding all entries added after.
    #[inline]
    pub fn checkpoint(&self) -> ArenaCheckpoint {
        ArenaCheckpoint {
            array_pool_len: self.array_pool.len(),
            hash_pool_len: self.hash_pool.len(),
            generation: self.generation,
        }
    }

    /// Rollback the arena to a previous checkpoint
    ///
    /// Discards all array and hash entries added after the checkpoint.
    /// String pools are NOT rolled back (they're shared and cheap to keep).
    /// Increments generation to invalidate stale cache entries.
    #[inline]
    pub fn rollback(&mut self, cp: ArenaCheckpoint) {
        self.array_pool.truncate(cp.array_pool_len);
        self.hash_pool.truncate(cp.hash_pool_len);
        // A container stored after the checkpoint is gone with its slot
        // range; every survivor was stored before the children it names.
        // The epoch separates the reuse of a truncated slot from the
        // container that held it.
        if self.containers_tracked {
            self.array_records.truncate(
                self.array_records
                    .partition_point(|r| r.start < cp.array_pool_len as u32),
            );
            self.hash_records.truncate(
                self.hash_records
                    .partition_point(|r| r.start < cp.hash_pool_len as u32),
            );
            self.array_rec.truncate(cp.array_pool_len);
            self.hash_rec.truncate(cp.hash_pool_len);
            self.container_epoch = self.container_epoch.wrapping_add(1);
        }
        // Increment generation to invalidate cache entries referencing old arena data
        self.generation = cp.generation.wrapping_add(1);
    }

    /// Get the current generation counter
    #[inline]
    pub fn generation(&self) -> u32 {
        self.generation
    }

    /// Intern a string and return a reference to it
    ///
    /// If the same string has been interned before, returns a reference
    /// to the existing copy instead of allocating a new one.
    ///
    /// Returns StringRef with the pool index for O(1) string lookup.
    #[inline]
    pub fn intern_string(&mut self, s: &str) -> AstNode {
        AstNode::StringRef {
            pool_index: self.intern_string_index(s),
        }
    }

    /// Intern a string and return its pool index (deduped).
    #[inline]
    pub fn intern_string_index(&mut self, s: &str) -> u32 {
        // Check for existing string first
        if let Some((index, _)) = self.find_interned_string_with_offset(s) {
            return index as u32;
        }

        // Allocate new string in pool
        let pool_offset = self.string_data.len() as u32;
        let length = s.len() as u32;

        self.string_data.extend_from_slice(s.as_bytes());
        self.string_pool.push(StringPoolEntry {
            offset: pool_offset,
            length,
            input_offset: 0,
        });

        let pool_index = (self.string_pool.len() - 1) as u32;

        // Add to hash map for O(1) lookup
        let hash = self.hash_string(s);
        self.string_hash.insert(hash, pool_index as usize);

        pool_index
    }

    /// Store a tagged array whose tag is ALREADY interned — the shape
    /// tags (`:sequence`/`:repetition`/`:maybe`) are per-program
    /// constants, so the VM caches their pool indexes and skips the
    /// per-node intern probe.
    #[inline]
    pub fn store_tagged_array_indexed(
        &mut self,
        tag_pool_index: u32,
        items: &[AstNode],
    ) -> (u32, u32) {
        // Chunked pool growth (Phase 2, rs#574): a tree-dwarfing-input
        // corpus makes the pool double from the small pre-sized seed
        // many times, and each macOS realloc of a large block pays the
        // vm_copy page trap the profile shows. Reserving in >=8192-
        // entry steps cuts the growth count without changing any
        // observable behavior.
        let needed = items.len() + 1;
        if self.array_pool.len() + needed > self.array_pool.capacity() {
            self.array_pool.reserve(needed.max(8192));
        }
        let start = self.array_pool.len() as u32;
        self.array_pool.push(ArrayPoolEntry {
            value: AstNode::StringRef {
                pool_index: tag_pool_index,
            },
        });
        for item in items {
            self.index_leaf(item, self.array_pool.len() as u32);
            self.array_pool.push(ArrayPoolEntry {
                value: item.clone(),
            });
        }
        if self.containers_tracked {
            self.track_container(items.iter(), start + 1, start, items.len() as u32 + 1);
        }
        (start, items.len() as u32 + 1)
    }

    /// Intern a string and return an InputRef with the given input offset.
    ///
    /// An existing pool entry is reused only when both content and
    /// stored input offset match: InputRef semantics are "a slice of
    /// the original input at this offset", so deduping an equal string
    /// interned at a different position would hand back a node whose
    /// input slice reads different bytes than the interned content.
    #[inline]
    pub fn intern_string_with_offset(&mut self, s: &str, input_offset: u32) -> AstNode {
        // Check for existing string first
        if let Some((index, stored_offset)) = self.find_interned_string_with_offset(s) {
            if stored_offset == input_offset {
                return AstNode::InputRef {
                    offset: stored_offset,
                    length: self.string_pool[index].length,
                };
            }
        }

        // Allocate new string in pool
        let pool_offset = self.string_data.len() as u32;
        let length = s.len() as u32;

        self.string_data.extend_from_slice(s.as_bytes());
        self.string_pool.push(StringPoolEntry {
            offset: pool_offset,
            length,
            input_offset,
        });

        let pool_index = (self.string_pool.len() - 1) as u32;

        // Add to hash map for O(1) lookup
        let hash = self.hash_string(s);
        self.string_hash.insert(hash, pool_index as usize);

        // Return InputRef with the provided input_offset
        AstNode::InputRef {
            offset: input_offset,
            length,
        }
    }

    /// Compute a hash for a string (using ahash-like algorithm)
    #[inline]
    fn hash_string(&self, s: &str) -> u64 {
        use std::hash::{Hash, Hasher};
        let mut hasher = ahash::AHasher::default();
        s.hash(&mut hasher);
        hasher.finish()
    }

    /// Create a reference to a substring of the original input
    ///
    /// This is zero-copy - we just store the offset and length.
    #[inline]
    pub fn input_ref(&self, offset: usize, length: usize) -> AstNode {
        AstNode::InputRef {
            offset: offset as u32,
            length: length as u32,
        }
    }

    /// Get a string from the pool by index
    #[inline]
    pub fn get_string(&self, pool_index: usize) -> &str {
        let entry = &self.string_pool[pool_index];
        let data = &self.string_data[entry.offset as usize..(entry.offset + entry.length) as usize];
        // SAFETY: All strings added to the pool via `add_string()` are valid UTF-8
        // because the function accepts a `&str` which is guaranteed to be valid UTF-8.
        // The bytes are stored unchanged and retrieved as the same slice.
        unsafe { std::str::from_utf8_unchecked(data) }
    }

    /// Get string data from pool entry
    #[inline]
    pub fn get_string_parts(&self, pool_index: usize) -> (&str, u32, u32, u32) {
        let entry = &self.string_pool[pool_index];
        let data = &self.string_data[entry.offset as usize..(entry.offset + entry.length) as usize];
        // SAFETY: All strings added to the pool via `add_string()` are valid UTF-8
        // because the function accepts a `&str` which is guaranteed to be valid UTF-8.
        // The bytes are stored unchanged and retrieved as the same slice.
        let s = unsafe { std::str::from_utf8_unchecked(data) };
        (s, entry.offset, entry.length, entry.input_offset)
    }

    /// Store an array in the pool
    ///
    /// Arrays are flattened for cache efficiency.
    /// Returns the starting index and length.
    #[inline]
    /// The splice's lazy span shift (rs#528's graft diet): every
    /// InputRef at or after `stale_start` moves by `delta` — the
    /// bulk equivalent of the deep `copy_shift_tree` walk. The
    /// splice then re-references the suffix items' handles instead
    /// of deep-restoring every node (the leaves are inline values
    /// in these flat pools, so the pass is sequential and cheap).
    /// Dead pool nodes (superseded trees) shift harmlessly: nothing
    /// references them.
    pub fn shift_input_refs(&mut self, stale_start: u32, delta: i64) {
        let shifted = |offset: u32| ((offset as i64) + delta).max(0) as u32;
        for ie in &mut self.input_ref_index {
            if ie.0 < stale_start {
                continue;
            }
            ie.0 = shifted(ie.0);
            let slot = ie.1;
            let node = if slot & Self::INDEX_HASH != 0 {
                &mut self.hash_pool[(slot & !Self::INDEX_HASH) as usize].value
            } else {
                &mut self.array_pool[slot as usize].value
            };
            if let AstNode::InputRef { offset, .. } = node {
                *offset = shifted(*offset);
            }
        }
    }

    /// Rebuild the leaf index from the pools (compaction rewrote every
    /// slot; the dead leaves drop out here).
    fn rebuild_input_ref_index(&mut self) {
        self.input_ref_index.clear();
        self.leaf_pos.clear();
        self.leaf_pos_exact = true;
        for (i, entry) in self.array_pool.iter().enumerate() {
            if let AstNode::InputRef { offset, .. } = &entry.value {
                self.leaf_pos
                    .insert(i as u32, self.input_ref_index.len() as u32);
                self.input_ref_index.push((*offset, i as u32));
            }
        }
        for (i, entry) in self.hash_pool.iter().enumerate() {
            if let AstNode::InputRef { offset, .. } = &entry.value {
                self.input_ref_index
                    .push((*offset, i as u32 | Self::INDEX_HASH));
            }
        }
    }

    /// (leaves indexed, pool entries) — the shift-walk instrument.
    pub fn input_ref_index_len(&self) -> usize {
        self.input_ref_index.len()
    }

    /// Diagnostic pool sizes (array entries, hash entries) — the
    /// shift pass walks both in full.
    pub fn pool_lens(&self) -> (usize, usize) {
        (self.array_pool.len(), self.hash_pool.len())
    }

    /// Reclaim dead pool entries: keep only the trees reachable from
    /// `roots`, compact both pools in place (order-preserving), and
    /// rewrite every Array/Hash handle — in the kept nodes AND in
    /// `roots` — to the new layout. String interning is untouched.
    ///
    /// Trees held by the CALLER from before this call are NOT
    /// remapped: outstanding handles are invalidated at a compaction
    /// boundary. The incremental session re-derives everything it
    /// keeps (the splice navigates `last_root` and the retained cache
    /// entries, both rewritten here), so this is sound for the
    /// retained family; consumers must not hold arena subtrees across
    /// retained parses.
    ///
    /// Returns the old→new index maps for the caller's other
    /// handle holders (the flattened cache entries), or None when the
    /// walk found an inconsistent handle — the arena is left
    /// untouched and the caller keeps the un-compacted layout.
    pub fn compact(&mut self, roots: &mut [AstNode]) -> Option<PoolRemap> {
        const UNMAPPED: u32 = u32::MAX;
        let n_a = self.array_pool.len();
        let n_h = self.hash_pool.len();
        if n_a == 0 && n_h == 0 {
            return Some(PoolRemap {
                array: Vec::new(),
                hash: Vec::new(),
            });
        }
        let mut vis_a = vec![false; n_a];
        let mut vis_h = vec![false; n_h];

        // Mark: seed from the roots, then walk container ranges.
        // Ranges are contiguous runs allocated by store_array /
        // store_hash, so a marked run start means the whole run is
        // already visited.
        let mut ranges: Vec<(bool, u32, u32)> = Vec::new();
        let push_container = |node: &AstNode, ranges: &mut Vec<(bool, u32, u32)>| match node {
            AstNode::Array { pool_index, length } => ranges.push((false, *pool_index, *length)),
            AstNode::Hash { pool_index, length } => ranges.push((true, *pool_index, *length)),
            _ => {}
        };
        for r in roots.iter() {
            push_container(r, &mut ranges);
        }
        while let Some((is_hash, start, len)) = ranges.pop() {
            if is_hash {
                let s = start as usize;
                if s >= n_h {
                    return None;
                }
                if vis_h[s] {
                    continue;
                }
                let end = (s + len as usize).min(n_h);
                for (vis, entry) in vis_h[s..end].iter_mut().zip(self.hash_pool[s..end].iter()) {
                    *vis = true;
                    push_container(&entry.value, &mut ranges);
                }
            } else {
                let s = start as usize;
                if s >= n_a {
                    return None;
                }
                if vis_a[s] {
                    continue;
                }
                let end = (s + len as usize).min(n_a);
                for (vis, entry) in vis_a[s..end].iter_mut().zip(self.array_pool[s..end].iter()) {
                    *vis = true;
                    push_container(&entry.value, &mut ranges);
                }
            }
        }

        // Compact: order-preserving positional remap (every marked
        // slot maps to its own new position, so any handle — run
        // start or interior — resolves).
        let mut map_a: Vec<u32> = vec![UNMAPPED; n_a];
        let mut map_h: Vec<u32> = vec![UNMAPPED; n_h];
        let mut new_a: Vec<ArrayPoolEntry> =
            Vec::with_capacity(vis_a.iter().filter(|&&b| b).count());
        for i in 0..n_a {
            if vis_a[i] {
                map_a[i] = new_a.len() as u32;
                new_a.push(ArrayPoolEntry {
                    value: self.array_pool[i].value.clone(),
                });
            }
        }
        let mut new_h: Vec<HashPoolEntry> =
            Vec::with_capacity(vis_h.iter().filter(|&&b| b).count());
        for i in 0..n_h {
            if vis_h[i] {
                map_h[i] = new_h.len() as u32;
                new_h.push(HashPoolEntry {
                    key_pool_index: self.hash_pool[i].key_pool_index,
                    value: self.hash_pool[i].value.clone(),
                });
            }
        }

        // Rewrite handles in the kept nodes; every child of a marked
        // range was marked transitively, so UNMAPPED here means an
        // inconsistent handle — abort without mutating.
        let rewrite = |node: &mut AstNode| -> bool {
            match node {
                AstNode::Array { pool_index, .. } => {
                    let m = map_a[*pool_index as usize];
                    if m == UNMAPPED {
                        return false;
                    }
                    *pool_index = m;
                }
                AstNode::Hash { pool_index, .. } => {
                    let m = map_h[*pool_index as usize];
                    if m == UNMAPPED {
                        return false;
                    }
                    *pool_index = m;
                }
                _ => {}
            }
            true
        };
        for entry in &mut new_a {
            if !rewrite(&mut entry.value) {
                return None;
            }
        }
        for entry in &mut new_h {
            if !rewrite(&mut entry.value) {
                return None;
            }
        }
        for r in roots.iter_mut() {
            if !rewrite(r) {
                return None;
            }
        }

        self.array_pool = new_a;
        self.hash_pool = new_h;
        if self.containers_tracked {
            let (slots, records) =
                self.remapped_records(false, &map_a, &map_h, self.array_pool.len());
            self.array_rec = slots;
            self.array_records = records;
            let (slots, records) =
                self.remapped_records(true, &map_a, &map_h, self.hash_pool.len());
            self.hash_rec = slots;
            self.hash_records = records;
        }
        self.rebuild_input_ref_index();
        Some(PoolRemap {
            array: map_a,
            hash: map_h,
        })
    }

    /// One pool's records on the compacted layout: a kept container keeps
    /// its record and its epoch, a dropped parent link ends, and a dropped
    /// extreme retires the record's trust.
    fn remapped_records(
        &self,
        hash: bool,
        map_a: &[u32],
        map_h: &[u32],
        new_len: usize,
    ) -> (Vec<u32>, Vec<ContainerRecord>) {
        let moved = |slot: u32| -> u32 {
            if slot >= NO_SLOT {
                return slot;
            }
            let flag = slot & Self::INDEX_HASH;
            let map = if flag != 0 { map_h } else { map_a };
            match map.get((slot & !Self::INDEX_HASH) as usize) {
                Some(&mapped) if mapped != u32::MAX => mapped | flag,
                _ if slot == NO_LEAF => NO_LEAF,
                _ => NO_SLOT,
            }
        };
        let map = if hash { map_h } else { map_a };
        let mut slots = vec![0u32; new_len];
        let mut records = Vec::with_capacity(self.records(hash).len());
        for rec in self.records(hash) {
            let mapped = map[rec.start as usize];
            if mapped == u32::MAX {
                continue;
            }
            let mut rec = *rec;
            rec.start = mapped;
            rec.parent = moved(rec.parent);
            rec.first = moved(rec.first);
            rec.last = moved(rec.last);
            if rec.first == NO_SLOT || rec.last == NO_SLOT {
                rec.first = NO_LEAF;
                rec.last = NO_LEAF;
                rec.stamp = self.structure_clock.wrapping_sub(1);
            }
            slots[mapped as usize] = records.len() as u32 + 1;
            records.push(rec);
        }
        (slots, records)
    }

    /// The hash-pool flag in an index slot.
    /// The slot flag marking a hash-pool leaf (a leaf table row's slot
    /// carries it, so the fast path's patch writes the right pool).
    pub const INDEX_HASH: u32 = 1 << 31;

    /// Record a pushed pool node in the leaf index when it is a leaf.
    #[inline]
    fn index_leaf(&mut self, node: &AstNode, slot: u32) {
        if let AstNode::InputRef { offset, .. } = node {
            if slot & Self::INDEX_HASH == 0 {
                if self.leaf_pos_tracked {
                    self.leaf_pos
                        .insert(slot, self.input_ref_index.len() as u32);
                } else {
                    self.leaf_pos_exact = false;
                }
            }
            self.input_ref_index.push((*offset, slot));
        }
    }

    /// Materialize `leaf_pos` from the index (the splice's patch asks
    /// once per session; the plain parse never pays for it).
    fn ensure_leaf_pos(&mut self) {
        if self.leaf_pos_exact {
            return;
        }
        self.leaf_pos.clear();
        for (pos, &(_, slot)) in self.input_ref_index.iter().enumerate() {
            if slot & Self::INDEX_HASH == 0 {
                self.leaf_pos.insert(slot, pos as u32);
            }
        }
        self.leaf_pos_exact = true;
    }

    /// Prime the leaf-position map (the incremental session calls this
    /// once after its initial parse, outside the per-edit budget).
    pub fn prime_leaf_pos(&mut self) {
        self.leaf_pos_tracked = true;
        self.ensure_leaf_pos();
    }

    /// Overwrite one array slot in place — the splice's spine patch.
    /// The previous tree's spine is exclusively owned after an edit
    /// inside it (every memo entry whose node is a spine container spans
    /// the edit and is killed), so the slot is the whole patch and every
    /// container above keeps its handle. The leaf index follows the slot
    /// exactly: a leaf that changes hands keeps its entry at the new
    /// offset, a leaf that becomes a container leaves the index, a
    /// container that becomes a leaf enters it.
    pub fn set_array_slot(&mut self, slot: usize, node: AstNode) {
        self.ensure_leaf_pos();
        let was_leaf = matches!(self.array_pool[slot].value, AstNode::InputRef { .. });
        let new_offset = match &node {
            AstNode::InputRef { offset, .. } => Some(*offset),
            _ => None,
        };
        let link = self
            .containers_tracked
            .then(|| self.slot_relink(slot as u32));
        self.array_pool[slot].value = node;
        if let Some(link) = link.flatten() {
            self.relink_slot(link, slot as u32);
        }
        if !was_leaf && new_offset.is_none() {
            return;
        }
        match (self.leaf_pos.get(&(slot as u32)).copied(), new_offset) {
            (Some(pos), Some(offset)) => self.input_ref_index[pos as usize].0 = offset,
            (Some(pos), None) => {
                self.leaf_pos.remove(&(slot as u32));
                self.remove_leaf_index_entry(pos);
            }
            (None, Some(offset)) => {
                self.leaf_pos
                    .insert(slot as u32, self.input_ref_index.len() as u32);
                self.input_ref_index.push((offset, slot as u32));
            }
            (None, None) => {}
        }
    }

    /// Rewrite ONE leaf's length in place -- the token-width fast
    /// path's whole patch. The leaf's start is unchanged (the edit lay
    /// strictly inside it), so the leaf index, which carries offsets,
    /// stays exact without an update; every container above keeps its
    /// handle. False when the slot holds no leaf (the caller treats it
    /// as a refusal).
    pub fn set_leaf_length(&mut self, slot: u32, length: u32) -> bool {
        let node = if slot & Self::INDEX_HASH != 0 {
            &mut self.hash_pool[(slot & !Self::INDEX_HASH) as usize].value
        } else {
            &mut self.array_pool[slot as usize].value
        };
        match node {
            AstNode::InputRef { length: at, .. } => {
                *at = length;
                true
            }
            _ => false,
        }
    }

    /// The offset of the leaf a slot holds (None when it holds none):
    /// the fast path's table-versus-arena coherence check.
    pub fn leaf_offset(&self, slot: u32) -> Option<u32> {
        let node = if slot & Self::INDEX_HASH != 0 {
            &self.hash_pool[(slot & !Self::INDEX_HASH) as usize].value
        } else {
            &self.array_pool.get(slot as usize)?.value
        };
        match node {
            AstNode::InputRef { offset, .. } => Some(*offset),
            _ => None,
        }
    }

    /// Drop one leaf-index entry, keeping the moved tail entry's
    /// position current for array slots.
    fn remove_leaf_index_entry(&mut self, pos: u32) {
        let last = self.input_ref_index.len() - 1;
        if pos as usize != last {
            let moved = self.input_ref_index[last];
            self.input_ref_index[pos as usize] = moved;
            if moved.1 & Self::INDEX_HASH == 0 {
                self.leaf_pos.insert(moved.1, pos);
            }
        }
        self.input_ref_index.pop();
    }

    /// Store an untagged array; returns (start, length) in the pool.
    pub fn store_array(&mut self, items: &[AstNode]) -> (u32, u32) {
        let start = self.array_pool.len() as u32;
        for item in items {
            self.index_leaf(item, self.array_pool.len() as u32);
            self.array_pool.push(ArrayPoolEntry {
                value: item.clone(),
            });
        }
        if self.containers_tracked {
            self.track_container(items.iter(), start, start, items.len() as u32);
        }
        (start, items.len() as u32)
    }

    /// Store a tagged array in the pool (for :sequence/:repetition tags)
    ///
    /// The tag is prepended as a StringRef to the items.
    /// Returns the starting index and length.
    #[inline]
    pub fn store_tagged_array(&mut self, tag: &str, items: &[AstNode]) -> (u32, u32) {
        let tag_index = self.intern_string_index(tag);
        self.store_tagged_array_indexed(tag_index, items)
    }

    /// Get array items from pool
    #[inline]
    pub fn get_array(&self, start: usize, len: usize) -> Vec<AstNode> {
        let mut result = Vec::with_capacity(len);
        for i in 0..len {
            result.push(self.array_pool[start + i].value.clone());
        }
        result
    }

    /// Borrow the `index`-th element of an array node's pool run without
    /// copying (`get_array` without the per-call temporary Vec). For
    /// consumers that walk the pool element-wise and build their own
    /// owned containers (the parslet-shaped value trees), this skips one
    /// heap allocation and one AstNode clone per node visited.
    #[inline]
    pub fn array_item(&self, start: usize, index: usize) -> &AstNode {
        &self.array_pool[start + index].value
    }

    /// Borrow an array node's items in order (`get_array` as an
    /// iterator: no temporary Vec, no per-node clone) — the
    /// per-keystroke tree walks of the incremental session.
    #[inline]
    pub fn array_iter(
        &self,
        start: usize,
        len: usize,
    ) -> impl DoubleEndedIterator<Item = &AstNode> {
        self.array_pool[start..start + len].iter().map(|e| &e.value)
    }

    /// Borrow a hash node's values in order (`get_hash_items` without
    /// the per-key String and the temporary Vec).
    #[inline]
    pub fn hash_values(
        &self,
        pool_index: usize,
        len: usize,
    ) -> impl DoubleEndedIterator<Item = &AstNode> {
        self.hash_pool[pool_index..pool_index + len]
            .iter()
            .map(|e| &e.value)
    }

    /// Borrow the `index`-th hash pair as `(key text, value)` without
    /// copying (`get_hash_items` without the per-call temporary Vec and
    /// the per-key String). The key text lives in the interned string
    /// pool; callers that need an owned key pay one `to_string`.
    #[inline]
    pub fn hash_item(&self, pool_index: usize, index: usize) -> (&str, &AstNode) {
        let entry = &self.hash_pool[pool_index + index];
        (self.get_string(entry.key_pool_index as usize), &entry.value)
    }

    /// Copy a node (and everything it references) from another arena
    /// into this one, returning an equivalent node that points into
    /// this arena's pools. Fragment parses run against a temporary
    /// arena; without adoption their pool references dangle against
    /// the parent arena (GH-76).
    pub fn adopt_node(&mut self, from: &AstArena, node: &AstNode) -> AstNode {
        match node {
            AstNode::StringRef { pool_index } => {
                self.intern_string(from.get_string(*pool_index as usize))
            }
            AstNode::Array { pool_index, length } => {
                let items: Vec<AstNode> = from
                    .get_array(*pool_index as usize, *length as usize)
                    .into_iter()
                    .map(|n| self.adopt_node(from, &n))
                    .collect();
                let (p, l) = self.store_array(&items);
                AstNode::Array {
                    pool_index: p,
                    length: l,
                }
            }
            AstNode::Hash { pool_index, length } => {
                let adopted: Vec<(String, AstNode)> = from
                    .get_hash_items(*pool_index as usize, *length as usize)
                    .into_iter()
                    .map(|(k, v)| (k, self.adopt_node(from, &v)))
                    .collect();
                let refs: Vec<(&str, AstNode)> = adopted
                    .iter()
                    .map(|(k, v)| (k.as_str(), v.clone()))
                    .collect();
                let (p, l) = self.store_hash(&refs);
                AstNode::Hash {
                    pool_index: p,
                    length: l,
                }
            }
            other => other.clone(),
        }
    }

    /// Store a hash in the pool
    ///
    /// Returns the pool index and length.
    #[inline]
    pub fn store_hash(&mut self, pairs: &[(&str, AstNode)]) -> (u32, u32) {
        let start = self.hash_pool.len() as u32;

        for (key, value) in pairs {
            // Find or intern the key string
            let key_pool_index = if let Some(idx) = self.find_interned_string(key) {
                idx as u32
            } else {
                // Add new string to pool
                let offset = self.string_data.len() as u32;
                let length = key.len() as u32;
                self.string_data.extend_from_slice(key.as_bytes());
                self.string_pool.push(StringPoolEntry {
                    offset,
                    length,
                    input_offset: 0,
                });
                (self.string_pool.len() - 1) as u32
            };

            self.index_leaf(value, self.hash_pool.len() as u32 | Self::INDEX_HASH);
            self.hash_pool.push(HashPoolEntry {
                key_pool_index,
                value: value.clone(),
            });
        }
        if self.containers_tracked {
            let flagged = start | Self::INDEX_HASH;
            self.track_container(
                pairs.iter().map(|(_, value)| value),
                flagged,
                flagged,
                pairs.len() as u32,
            );
        }

        (start, pairs.len() as u32)
    }

    /// Store a single-pair hash whose key is ALREADY interned — the
    /// VM caches the per-instruction name's pool index (the intern
    /// probe otherwise runs on every capture node).
    #[inline]
    pub fn store_hash_indexed_key(&mut self, key_pool_index: u32, value: AstNode) -> (u32, u32) {
        let start = self.hash_pool.len() as u32;
        self.index_leaf(&value, start | Self::INDEX_HASH);
        let tracked = self.containers_tracked.then(|| value.clone());
        self.hash_pool.push(HashPoolEntry {
            key_pool_index,
            value,
        });
        if let Some(value) = tracked {
            let flagged = start | Self::INDEX_HASH;
            self.track_container(std::iter::once(&value), flagged, flagged, 1);
        }
        (start, 1)
    }

    /// Get hash items from pool
    #[inline]
    pub fn get_hash_items(&self, pool_index: usize, len: usize) -> Vec<(String, AstNode)> {
        let mut result = Vec::with_capacity(len);
        for i in 0..len {
            let entry = &self.hash_pool[pool_index + i];
            let key = self.get_string(entry.key_pool_index as usize).to_string();
            result.push((key, entry.value.clone()));
        }
        result
    }

    /// Hash items with interned key pool indexes instead of copied
    /// strings. Keys are interned, so equal content implies equal
    /// index: callers compare keys by `u32` equality and only hit
    /// `get_string` when the text itself is needed. The transform's
    /// sequence merge runs this per node, so skipping the per-key
    /// String allocation is the normalize hot path.
    #[inline]
    pub fn get_hash_pairs_indexed(&self, pool_index: usize, len: usize) -> Vec<(u32, AstNode)> {
        let mut result = Vec::with_capacity(len);
        for i in 0..len {
            let entry = &self.hash_pool[pool_index + i];
            result.push((entry.key_pool_index, entry.value.clone()));
        }
        result
    }

    /// Store a hash whose keys are already interned pool indexes.
    #[inline]
    pub fn store_hash_indexed(&mut self, pairs: &[(u32, AstNode)]) -> (u32, u32) {
        let start = self.hash_pool.len() as u32;
        for (key_pool_index, value) in pairs {
            self.index_leaf(value, self.hash_pool.len() as u32 | Self::INDEX_HASH);
            self.hash_pool.push(HashPoolEntry {
                key_pool_index: *key_pool_index,
                value: value.clone(),
            });
        }
        if self.containers_tracked {
            let flagged = start | Self::INDEX_HASH;
            self.track_container(
                pairs.iter().map(|(_, value)| value),
                flagged,
                flagged,
                pairs.len() as u32,
            );
        }
        (start, pairs.len() as u32)
    }

    /// Look up (or intern) a key and return its pool index — the
    /// indexed-key counterpart of `find_interned_string` for callers
    /// that join interned and literal keys.
    #[inline]
    pub fn intern_key(&mut self, key: &str) -> u32 {
        if let Some(idx) = self.find_interned_string(key) {
            return idx as u32;
        }
        let offset = self.string_data.len() as u32;
        let length = key.len() as u32;
        self.string_data.extend_from_slice(key.as_bytes());
        self.string_pool.push(StringPoolEntry {
            offset,
            length,
            input_offset: 0,
        });
        let idx = (self.string_pool.len() - 1) as u32;
        self.string_hash.insert(self.hash_string(key), idx as usize);
        idx
    }

    /// Find an interned string in the pool
    ///
    /// Uses hash-based O(1) lookup for all pool sizes since we maintain
    /// the hash map continuously.
    #[inline]
    fn find_interned_string(&self, s: &str) -> Option<usize> {
        // Use hash lookup for O(1) access
        let hash = self.hash_string(s);
        if let Some(&index) = self.string_hash.get(&hash) {
            // Verify it's actually the same string (handle hash collisions)
            let entry = &self.string_pool[index];
            let data =
                &self.string_data[entry.offset as usize..(entry.offset + entry.length) as usize];
            if data == s.as_bytes() {
                return Some(index);
            }
        }
        None
    }

    /// Find interned string and return (pool_index, input_offset)
    fn find_interned_string_with_offset(&self, s: &str) -> Option<(usize, u32)> {
        // Use hash lookup for O(1) access
        let hash = self.hash_string(s);
        if let Some(&index) = self.string_hash.get(&hash) {
            // Verify it's actually the same string (handle hash collisions)
            let entry = &self.string_pool[index];
            let data =
                &self.string_data[entry.offset as usize..(entry.offset + entry.length) as usize];
            if data == s.as_bytes() {
                return Some((index, entry.input_offset));
            }
        }
        None
    }

    /// Get memory usage estimate
    #[inline]
    pub fn memory_usage(&self) -> usize {
        self.string_data.capacity()
            + self.string_pool.capacity() * mem::size_of::<StringPoolEntry>()
            + self.array_pool.capacity() * mem::size_of::<ArrayPoolEntry>()
            + self.hash_pool.capacity() * mem::size_of::<HashPoolEntry>()
            + (self.array_rec.capacity() + self.hash_rec.capacity()) * mem::size_of::<u32>()
            + (self.array_records.capacity() + self.hash_records.capacity())
                * mem::size_of::<ContainerRecord>()
    }

    /// Allocate an array and return the complete AstNode
    ///
    /// Convenience method that stores the array and creates the AstNode.
    #[inline]
    pub fn alloc_array(&mut self, items: Vec<AstNode>) -> AstNode {
        let (pool_index, length) = self.store_array(&items);
        AstNode::Array { pool_index, length }
    }

    /// Allocate a hash and return the complete AstNode
    ///
    /// Convenience method that stores the hash and creates the AstNode.
    #[inline]
    pub fn alloc_hash(&mut self, pairs: Vec<(String, AstNode)>) -> AstNode {
        // Convert Vec<(String, AstNode)> to &[(&str, AstNode)]
        let refs: Vec<(&str, AstNode)> =
            pairs.iter().map(|(k, v)| (k.as_str(), v.clone())).collect();
        let (pool_index, length) = self.store_hash(&refs);
        AstNode::Hash { pool_index, length }
    }
}

/// What an in-place slot write has to know about the tree as it stood
/// before it: the list owning the slot, the node leaving it, and that
/// node's extreme leaf slots.
struct SlotRelink {
    owner: Option<usize>,
    old: AstNode,
    from: (u32, u32),
}

impl AstArena {
    /// Whether the arena keeps container records
    /// ([`Self::track_containers`]).
    #[inline]
    pub fn containers_tracked(&self) -> bool {
        self.containers_tracked
    }

    /// Keep a record per container from now on: the leaf slots bounding
    /// its subtree and the container holding it. The trees under `roots`
    /// are registered by one walk and every later store registers its own
    /// container; a plain parse never calls this and pays one branch per
    /// store.
    pub fn track_containers(&mut self, roots: &[AstNode]) {
        self.containers_tracked = true;
        self.drop_container_records();
        self.array_rec.resize(self.array_pool.len(), 0);
        self.hash_rec.resize(self.hash_pool.len(), 0);
        for root in roots {
            self.register_node(root, NO_SLOT);
        }
        for hash in [false, true] {
            self.records_mut(hash).sort_unstable_by_key(|r| r.start);
            let starts: Vec<u32> = self.records(hash).iter().map(|r| r.start).collect();
            let slots = self.rec_slots_mut(hash);
            slots.fill(0);
            for (i, start) in starts.into_iter().enumerate() {
                slots[start as usize] = i as u32 + 1;
            }
        }
    }

    /// The container's leaf span from its record: the first and the last
    /// leaf slot of its subtree, read at their current offsets — a span
    /// shift or a leaf length written in place needs no maintenance. A
    /// record no upward walk confirmed since the last forked write is
    /// re-derived here (one descent) and trusted again. A handle naming
    /// an unregistered container, or one another container's slot now
    /// answers for, gets [`ContainerSpan::Unknown`].
    pub fn container_span(&mut self, node: &AstNode) -> ContainerSpan {
        let (hash, start, len) = match node {
            AstNode::Array { pool_index, length } => (false, *pool_index, *length),
            AstNode::Hash { pool_index, length } => (true, *pool_index, *length),
            _ => return ContainerSpan::Unknown,
        };
        let Some(i) = self.record_index_at(hash, start) else {
            return ContainerSpan::Unknown;
        };
        if self.records(hash)[i].len != len {
            return ContainerSpan::Unknown;
        }
        let (first, last) = self.trusted_extremes(hash, i);
        if first == NO_LEAF {
            return ContainerSpan::Leafless;
        }
        match (self.leaf_span_at(first), self.leaf_span_at(last)) {
            (Some(head), Some(tail)) => ContainerSpan::Span(head.0, tail.0 + tail.1),
            _ => ContainerSpan::Unknown,
        }
    }

    fn drop_container_records(&mut self) {
        self.array_rec.clear();
        self.hash_rec.clear();
        self.array_records.clear();
        self.hash_records.clear();
        self.container_epoch = self.container_epoch.wrapping_add(1);
    }

    #[inline]
    fn rec_slots(&self, hash: bool) -> &Vec<u32> {
        if hash {
            &self.hash_rec
        } else {
            &self.array_rec
        }
    }

    #[inline]
    fn rec_slots_mut(&mut self, hash: bool) -> &mut Vec<u32> {
        if hash {
            &mut self.hash_rec
        } else {
            &mut self.array_rec
        }
    }

    #[inline]
    fn records(&self, hash: bool) -> &Vec<ContainerRecord> {
        if hash {
            &self.hash_records
        } else {
            &self.array_records
        }
    }

    #[inline]
    fn records_mut(&mut self, hash: bool) -> &mut Vec<ContainerRecord> {
        if hash {
            &mut self.hash_records
        } else {
            &mut self.array_records
        }
    }

    #[inline]
    fn record_index_at(&self, hash: bool, start: u32) -> Option<usize> {
        let idx = *self.rec_slots(hash).get(start as usize)?;
        (idx != 0).then(|| idx as usize - 1)
    }

    #[inline]
    fn node_at(&self, hash: bool, slot: u32) -> &AstNode {
        let node = if hash {
            self.hash_pool.get(slot as usize).map(|e| &e.value)
        } else {
            self.array_pool.get(slot as usize).map(|e| &e.value)
        };
        node.unwrap_or(&AstNode::Nil)
    }

    /// (offset, length) of the leaf a slot holds; none when it holds
    /// something else or no slot at all.
    fn leaf_span_at(&self, slot: u32) -> Option<(u32, u32)> {
        match self.node_at(slot & Self::INDEX_HASH != 0, slot & !Self::INDEX_HASH) {
            AstNode::InputRef { offset, length } => Some((*offset, *length)),
            _ => None,
        }
    }

    /// Register one tree's containers bottom-up, `parent` holding its root.
    fn register_node(&mut self, node: &AstNode, parent: u32) -> (u32, u32) {
        match *node {
            AstNode::Array { pool_index, length } => {
                self.register_container(false, pool_index, length, parent)
            }
            AstNode::Hash { pool_index, length } => {
                self.register_container(true, pool_index, length, parent)
            }
            _ => (NO_LEAF, NO_LEAF),
        }
    }

    fn register_container(&mut self, hash: bool, start: u32, len: u32, parent: u32) -> (u32, u32) {
        if let Some(i) = self.record_index_at(hash, start) {
            return self.adopt_parent(hash, i, parent);
        }
        let self_slot = start | if hash { Self::INDEX_HASH } else { 0 };
        let items: Vec<AstNode> = self.nodes_over(hash, start, len);
        let (first, last) = self.extremes_over(items.iter(), self_slot, self_slot, true);
        let record = ContainerRecord {
            start,
            len,
            parent,
            first,
            last,
            epoch: self.container_epoch,
            stamp: self.structure_clock,
            forked: false,
        };
        self.records_mut(hash).push(record);
        let n = self.records(hash).len();
        self.rec_slots_mut(hash)[start as usize] = n as u32;
        (first, last)
    }

    /// The `len` items a container's pool range holds, clamped to the pool.
    fn nodes_over(&self, hash: bool, start: u32, len: u32) -> Vec<AstNode> {
        let pool_len = self.rec_slots(hash).len();
        let end = ((start + len) as usize).min(pool_len);
        let items: Vec<AstNode> = (start as usize..end)
            .map(|i| self.node_at(hash, i as u32).clone())
            .collect();
        items
    }

    /// `parent` now holds this registered container: the link moves to it
    /// and a second distinct parent marks the container forked.
    fn adopt_parent(&mut self, hash: bool, i: usize, parent: u32) -> (u32, u32) {
        let (first, last) = self.trusted_extremes(hash, i);
        let rec = &mut self.records_mut(hash)[i];
        if rec.parent != NO_SLOT && rec.parent != parent {
            rec.forked = true;
        }
        rec.parent = parent;
        (first, last)
    }

    /// The record's extreme leaf slots, re-derived by one descent when no
    /// walk confirmed them since the last forked write.
    fn trusted_extremes(&mut self, hash: bool, i: usize) -> (u32, u32) {
        if self.records(hash)[i].stamp != self.structure_clock {
            let node = self.record_node(hash, i);
            let (first, last) = self.descend_extremes(&node);
            let clock = self.structure_clock;
            let rec = &mut self.records_mut(hash)[i];
            rec.first = first;
            rec.last = last;
            rec.stamp = clock;
        }
        let rec = &self.records(hash)[i];
        (rec.first, rec.last)
    }

    fn record_node(&self, hash: bool, i: usize) -> AstNode {
        let rec = &self.records(hash)[i];
        container_node(hash, rec.start, rec.len)
    }

    /// The items' extreme leaf slots: item i sits at slot `base + i` (the
    /// hash pool's flag rides in `base`). A container item becomes the
    /// child of `self_slot`.
    fn extremes_over<'b>(
        &mut self,
        items: impl Iterator<Item = &'b AstNode>,
        base: u32,
        self_slot: u32,
        register: bool,
    ) -> (u32, u32) {
        let (mut first, mut last) = (NO_LEAF, NO_LEAF);
        for (i, item) in items.enumerate() {
            let slot = base + i as u32;
            let (f, l) = match item {
                AstNode::InputRef { .. } => (slot, slot),
                AstNode::Array { pool_index, length } => {
                    self.claim_container(false, *pool_index, *length, self_slot, register)
                }
                AstNode::Hash { pool_index, length } => {
                    self.claim_container(true, *pool_index, *length, self_slot, register)
                }
                _ => (NO_LEAF, NO_LEAF),
            };
            if f != NO_LEAF {
                if first == NO_LEAF {
                    first = f;
                }
                last = l;
            }
        }
        (first, last)
    }

    fn claim_container(
        &mut self,
        hash: bool,
        start: u32,
        len: u32,
        parent: u32,
        register: bool,
    ) -> (u32, u32) {
        if let Some(i) = self.record_index_at(hash, start) {
            if self.records(hash)[i].len != len {
                // A handle naming a slot another container holds (a tree
                // rolled back and its range reused): not this container.
                return self.descend_extremes(&container_node(hash, start, len));
            }
            return self.adopt_parent(hash, i, parent);
        }
        if register {
            return self.register_container(hash, start, len, parent);
        }
        // Stored before tracking began: measured, never registered.
        self.descend_extremes(&container_node(hash, start, len))
    }

    /// The node's extreme leaf slots: its own slot for a leaf, a
    /// registered container's record, one descent for anything else.
    fn measured_extremes(&mut self, node: &AstNode, slot: u32) -> (u32, u32) {
        match node {
            AstNode::InputRef { .. } => (slot, slot),
            AstNode::Array { pool_index, .. } => match self.record_index_at(false, *pool_index) {
                Some(i) => self.trusted_extremes(false, i),
                None => self.descend_extremes(node),
            },
            AstNode::Hash { pool_index, .. } => match self.record_index_at(true, *pool_index) {
                Some(i) => self.trusted_extremes(true, i),
                None => self.descend_extremes(node),
            },
            _ => (NO_LEAF, NO_LEAF),
        }
    }

    /// The subtree's extreme leaf slots by descent alone — the oracle the
    /// records are held against. `slot` is a leaf's own pool slot.
    fn leaf_slot_in(&self, node: &AstNode, slot: u32, last: bool) -> Option<u32> {
        let (hash, start, len) = match node {
            AstNode::InputRef { .. } => return Some(slot),
            AstNode::Array { pool_index, length } => (false, *pool_index, *length),
            AstNode::Hash { pool_index, length } => (true, *pool_index, *length),
            _ => return None,
        };
        let flag = if hash { Self::INDEX_HASH } else { 0 };
        (0..len as usize).find_map(|k| {
            let i = if last { len as usize - 1 - k } else { k };
            let child_slot = (start + i as u32) | flag;
            let child = self.node_at(hash, child_slot & !Self::INDEX_HASH);
            self.leaf_slot_in(child, child_slot, last)
        })
    }

    fn descend_extremes(&self, node: &AstNode) -> (u32, u32) {
        (
            self.leaf_slot_in(node, NO_LEAF, false).unwrap_or(NO_LEAF),
            self.leaf_slot_in(node, NO_LEAF, true).unwrap_or(NO_LEAF),
        )
    }

    /// Register the container just pushed over `len` slots from `self_slot`
    /// (the hash pool's flag included): the slot table grows to the pool,
    /// the children take their parent, the record takes the extremes.
    fn track_container<'b>(
        &mut self,
        items: impl Iterator<Item = &'b AstNode>,
        base: u32,
        self_slot: u32,
        len: u32,
    ) {
        let hash = self_slot & Self::INDEX_HASH != 0;
        let start = self_slot & !Self::INDEX_HASH;
        let pool_len = if hash {
            self.hash_pool.len()
        } else {
            self.array_pool.len()
        };
        self.rec_slots_mut(hash).resize(pool_len, 0);
        let (first, last) = self.extremes_over(items, base, self_slot, false);
        let record = ContainerRecord {
            start,
            len,
            parent: NO_SLOT,
            first,
            last,
            epoch: self.container_epoch,
            stamp: self.structure_clock,
            forked: false,
        };
        self.records_mut(hash).push(record);
        let n = self.records(hash).len();
        self.rec_slots_mut(hash)[start as usize] = n as u32;
    }

    /// The list whose range holds `slot`, its record trusted against the
    /// tree as it stands, and the node leaving the slot with its extremes.
    fn slot_relink(&mut self, slot: u32) -> Option<SlotRelink> {
        if slot as usize >= self.array_rec.len() {
            return None;
        }
        let owner = self.array_rec[..=slot as usize]
            .iter()
            .rev()
            .find(|&&x| x != 0)
            .map(|&x| x as usize - 1)
            .filter(|&i| {
                let rec = &self.array_records[i];
                rec.start <= slot && slot < rec.start + rec.len
            });
        if let Some(i) = owner {
            self.trusted_extremes(false, i);
        }
        let old = self.node_at(false, slot).clone();
        let from = self.measured_extremes(&old, slot);
        Some(SlotRelink { owner, old, from })
    }

    /// Complete an in-place slot write: the list's record and every
    /// ancestor's move the extreme the item bounded onto the new one,
    /// walking the parent links while an extreme changes. Past a forked
    /// container the other chain cannot be walked: the structure clock
    /// then retires every record's trust until re-derived.
    fn relink_slot(&mut self, link: SlotRelink, slot: u32) {
        let SlotRelink {
            owner,
            old,
            mut from,
        } = link;
        let new = self.node_at(false, slot).clone();
        let mut to = self.measured_extremes(&new, slot);
        // The container whose handle left the slot is nobody's child there;
        // the one arriving answers to the list.
        let owner_slot = owner.map(|i| self.records(false)[i].start);
        match (&old, &new) {
            (AstNode::Array { pool_index, .. }, _) => self.orphan(false, *pool_index),
            (AstNode::Hash { pool_index, .. }, _) => self.orphan(true, *pool_index),
            _ => {}
        }
        if let Some(owner_slot) = owner_slot {
            match &new {
                AstNode::Array { pool_index, .. } => {
                    if let Some(i) = self.record_index_at(false, *pool_index) {
                        self.adopt_parent(false, i, owner_slot);
                    }
                }
                AstNode::Hash { pool_index, .. } => {
                    if let Some(i) = self.record_index_at(true, *pool_index) {
                        self.adopt_parent(true, i, owner_slot | Self::INDEX_HASH);
                    }
                }
                _ => {}
            }
        }
        let Some(mut i) = owner else { return };
        let mut hash = false;
        let mut touched: Vec<(bool, usize)> = Vec::new();
        let mut forked = false;
        loop {
            let rec = self.records(hash)[i];
            let (mut first, mut last) = (rec.first, rec.last);
            // The child bounded this extreme: the new node's extreme takes
            // over. A leafless child that gained one, or one that lost its
            // last, leaves the neighbour question to a descent.
            let mut remeasure = false;
            if from.0 != NO_LEAF {
                if rec.first == from.0 {
                    if to.0 == NO_LEAF {
                        remeasure = true;
                    } else {
                        first = to.0;
                    }
                }
            } else if to.0 != NO_LEAF {
                remeasure = true;
            }
            if from.1 != NO_LEAF {
                if rec.last == from.1 {
                    if to.1 == NO_LEAF {
                        remeasure = true;
                    } else {
                        last = to.1;
                    }
                }
            } else if to.1 != NO_LEAF {
                remeasure = true;
            }
            if remeasure {
                let node = self.record_node(hash, i);
                (first, last) = self.descend_extremes(&node);
            }
            if first == rec.first && last == rec.last {
                break;
            }
            forked |= rec.forked;
            {
                let r = &mut self.records_mut(hash)[i];
                r.first = first;
                r.last = last;
            }
            touched.push((hash, i));
            if rec.parent == NO_SLOT {
                break;
            }
            let (ph, ps) = (
                rec.parent & Self::INDEX_HASH != 0,
                rec.parent & !Self::INDEX_HASH,
            );
            let Some(pi) = self.record_index_at(ph, ps) else {
                break;
            };
            from = (rec.first, rec.last);
            to = (first, last);
            hash = ph;
            i = pi;
        }
        if forked {
            self.structure_clock = self.structure_clock.wrapping_add(1);
        }
        for (h, i) in touched {
            self.records_mut(h)[i].stamp = self.structure_clock;
        }
    }

    fn orphan(&mut self, hash: bool, start: u32) {
        if let Some(i) = self.record_index_at(hash, start) {
            self.records_mut(hash)[i].parent = NO_SLOT;
        }
    }

    /// The array block directly holding the leaf at `slot`:
    /// `(block start, block len, position inside the block)`. None when
    /// the arena is not container-tracked, the slot is not in the array
    /// pool, or no recorded block covers it.
    pub(crate) fn array_block_of_leaf(&self, slot: u32) -> Option<(u32, u32, u32)> {
        if !self.containers_tracked || slot & Self::INDEX_HASH != 0 {
            return None;
        }
        let last = (slot as usize).min(self.array_rec.len().checked_sub(1)?);
        let pos = self.array_rec[..=last].iter().rposition(|&x| x != 0)?;
        let rec = *self.array_records.get((self.array_rec[pos] as usize) - 1)?;
        (rec.start <= slot && slot < rec.start + rec.len).then_some((
            rec.start,
            rec.len,
            slot - rec.start,
        ))
    }

    /// The array-pool slot holding the handle of the array block at
    /// `block_start`: the block's handle occurs exactly once in an
    /// unshared, container-tracked array block. None when the block's
    /// parent is a hash block, the root, shared (forked), or the handle
    /// is absent or ambiguous.
    pub(crate) fn array_block_parent_slot(&self, block_start: u32) -> Option<u32> {
        if !self.containers_tracked {
            return None;
        }
        let ei = *self.rec_slots(false).get(block_start as usize)?;
        if ei == 0 {
            return None;
        }
        let rec = *self.array_records.get(ei as usize - 1)?;
        if rec.start != block_start || rec.forked {
            return None;
        }
        let parent = rec.parent;
        if parent == NO_SLOT || parent & Self::INDEX_HASH != 0 {
            return None;
        }
        let pi = *self.rec_slots(false).get(parent as usize)?;
        if pi == 0 {
            return None;
        }
        let prec = *self.array_records.get(pi as usize - 1)?;
        if prec.start != parent || prec.forked {
            return None;
        }
        let want = AstNode::Array {
            pool_index: block_start,
            length: rec.len,
        };
        let start = prec.start as usize;
        let end = start.checked_add(prec.len as usize)?;
        if end > self.array_pool.len() {
            return None;
        }
        let mut found = None;
        for (i, entry) in self.array_pool[start..end].iter().enumerate() {
            if entry.value == want {
                if found.is_some() {
                    return None;
                }
                found = Some((start + i) as u32);
            }
        }
        found
    }

    /// The nodes of an array block (bounds-checked): its tag, when tagged,
    /// is the first entry.
    pub(crate) fn array_block_nodes(&self, start: u32, len: u32) -> Option<Vec<AstNode>> {
        let s = start as usize;
        let e = s.checked_add(len as usize)?;
        (e <= self.array_pool.len()).then(|| {
            self.array_pool[s..e]
                .iter()
                .map(|e| e.value.clone())
                .collect()
        })
    }

    /// The container's record for the specs: (parent slot, first and last
    /// leaf slot, epoch, forked).
    #[cfg(test)]
    pub(crate) fn container_record_of(&self, node: &AstNode) -> Option<(u32, u32, u32, u32, bool)> {
        let (hash, start) = match node {
            AstNode::Array { pool_index, .. } => (false, *pool_index),
            AstNode::Hash { pool_index, .. } => (true, *pool_index),
            _ => return None,
        };
        let rec = &self.records(hash)[self.record_index_at(hash, start)?];
        Some((rec.parent, rec.first, rec.last, rec.epoch, rec.forked))
    }

    #[cfg(test)]
    pub(crate) fn arena_epoch(&self) -> u32 {
        self.container_epoch
    }

    #[cfg(test)]
    pub(crate) fn structure_clock(&self) -> u32 {
        self.structure_clock
    }

    #[cfg(test)]
    pub(crate) fn record_table_bytes(&self) -> usize {
        (self.array_rec.capacity() + self.hash_rec.capacity()) * mem::size_of::<u32>()
            + (self.array_records.capacity() + self.hash_records.capacity())
                * mem::size_of::<ContainerRecord>()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_intern_string() {
        let mut arena = AstArena::new();

        let node1 = arena.intern_string("hello");
        let node2 = arena.intern_string("hello");
        let node3 = arena.intern_string("hi");

        // Same string should return same pool index
        match (&node1, &node2) {
            (AstNode::StringRef { pool_index: i1 }, AstNode::StringRef { pool_index: i2 }) => {
                assert_eq!(i1, i2, "same string should have same pool index");
            }
            _ => panic!("Expected StringRef nodes"),
        }

        // Different string should have different pool index
        match (&node1, &node3) {
            (
                AstNode::StringRef { pool_index: i1, .. },
                AstNode::StringRef { pool_index: i2, .. },
            ) => {
                assert_ne!(
                    i1, i2,
                    "different strings should have different pool indices"
                );
            }
            _ => panic!("Expected StringRef nodes"),
        }
    }

    /// The fast path's patch rewrites one leaf's length in either pool
    /// and leaves the leaf index exact (it carries offsets, and the
    /// start did not move).
    #[test]
    fn set_leaf_length_rewrites_a_leaf_in_either_pool() {
        let mut arena = AstArena::new();
        let leaf_a = arena.input_ref(10, 1);
        let leaf_b = arena.input_ref(20, 1);
        let (start, len) = arena.store_tagged_array(":t", &[leaf_a, leaf_b.clone(), AstNode::Nil]);
        let slot_a = start + 1;
        let (hash_start, _) = arena.store_hash(&[(":k", leaf_b)]);
        let slot_h = hash_start | AstArena::INDEX_HASH;
        assert!(arena.set_leaf_length(slot_a, 7));
        assert!(arena.set_leaf_length(slot_h, 5));
        assert_eq!(arena.leaf_offset(slot_a), Some(10));
        assert_eq!(arena.leaf_offset(slot_h), Some(20));
        let items = arena.get_array(start as usize, len as usize);
        assert!(matches!(
            items[1],
            AstNode::InputRef {
                offset: 10,
                length: 7
            }
        ));
        assert_eq!(
            arena.leaf_offset(start + 3),
            None,
            "the Nil slot holds no leaf"
        );
        // A later span shift moves the rewritten leaf by its offset.
        arena.shift_input_refs(10, 2);
        assert_eq!(arena.leaf_offset(slot_a), Some(12));
    }

    /// The splice's in-place spine patch overwrites one slot; the leaf
    /// index must follow it exactly or the next span shift moves the
    /// wrong leaf (a stale entry shifts nothing, a revived one twice).
    #[test]
    fn set_array_slot_keeps_the_leaf_index_exact() {
        let mut arena = AstArena::new();
        let leaf_a = arena.input_ref(10, 1);
        let leaf_b = arena.input_ref(20, 1);
        let (start, len) = arena.store_tagged_array(":t", &[leaf_a, leaf_b, AstNode::Nil]);
        let items = len as usize;
        let slot_a = start as usize + 1;
        let slot_b = start as usize + 2;
        assert_eq!(arena.input_ref_index_len(), 2);

        // A leaf that changes hands keeps its entry, at the new offset.
        arena.set_array_slot(slot_a, arena.input_ref(30, 1));
        // A leaf that becomes a container leaves the index.
        let container = AstNode::Array {
            pool_index: start,
            length: len,
        };
        arena.set_array_slot(slot_b, container.clone());
        assert_eq!(arena.input_ref_index_len(), 1);
        arena.shift_input_refs(5, 3);
        let items_now = arena.get_array(start as usize, items);
        assert!(
            matches!(items_now[1], AstNode::InputRef { offset: 33, .. }),
            "the changed leaf shifts: {:?}",
            items_now[1]
        );
        assert!(matches!(items_now[2], AstNode::Array { .. }));

        // A container that becomes a leaf enters the index.
        arena.set_array_slot(slot_b, arena.input_ref(40, 1));
        assert_eq!(arena.input_ref_index_len(), 2);
        arena.shift_input_refs(35, 1);
        let items_now = arena.get_array(start as usize, items);
        assert!(
            matches!(items_now[1], AstNode::InputRef { offset: 33, .. }),
            "below the edit: untouched"
        );
        assert!(
            matches!(items_now[2], AstNode::InputRef { offset: 41, .. }),
            "the new leaf shifts: {:?}",
            items_now[2]
        );
        assert_eq!(arena.input_ref_index_len(), 2);
    }

    #[test]
    fn test_input_ref() {
        let arena = AstArena::new();
        let node = arena.input_ref(10, 5);

        match node {
            AstNode::InputRef { offset, length } => {
                assert_eq!(offset, 10);
                assert_eq!(length, 5);
            }
            _ => panic!("Expected InputRef node"),
        }
    }

    #[test]
    fn test_array() {
        let mut arena = AstArena::new();

        let items = vec![
            arena.intern_string("a"),
            arena.intern_string("b"),
            arena.intern_string("c"),
        ];

        let (start, len) = arena.store_array(&items);

        assert_eq!(start, 0);
        assert_eq!(len, 3);

        let retrieved = arena.get_array(start as usize, len as usize);
        assert_eq!(retrieved.len(), 3);
    }

    #[test]
    fn test_reset() {
        let mut arena = AstArena::new();

        // Add something to array_pool (which is cleared by reset)
        let items = vec![arena.intern_string("a"), arena.intern_string("b")];
        arena.store_array(&items);

        assert!(!arena.is_empty());

        arena.reset();
        assert!(arena.is_empty());
    }

    #[test]
    fn test_reset_with_options_preserve_strings() {
        let mut arena = AstArena::new();

        // Intern some strings
        let node1 = arena.intern_string("hello");
        let node2 = arena.intern_string("world");

        // Add to array pool
        let items = vec![arena.intern_string("a"), arena.intern_string("b")];
        arena.store_array(&items);

        // Reset without clearing strings
        arena.reset_with_options(false);

        // Array/hash pools should be empty
        assert!(arena.is_empty());

        // Strings should still be interned
        let node1_again = arena.intern_string("hello");
        let node2_again = arena.intern_string("world");

        // Should return same StringRef (strings were preserved)
        match (node1, node1_again) {
            (AstNode::StringRef { pool_index: i1 }, AstNode::StringRef { pool_index: i2 }) => {
                assert_eq!(
                    i1, i2,
                    "String 'hello' should have same pool index after reset"
                );
            }
            _ => panic!("Expected StringRef nodes"),
        }
        match (node2, node2_again) {
            (AstNode::StringRef { pool_index: i1 }, AstNode::StringRef { pool_index: i2 }) => {
                assert_eq!(
                    i1, i2,
                    "String 'world' should have same pool index after reset"
                );
            }
            _ => panic!("Expected StringRef nodes"),
        }
    }

    #[test]
    fn test_reset_with_options_clear_strings() {
        let mut arena = AstArena::new();

        // Intern some strings
        let node1 = arena.intern_string("hello");
        let node2 = arena.intern_string("world");

        // Reset with clearing strings
        arena.reset_with_options(true);

        // Everything should be empty
        assert!(arena.is_empty());

        // Interning same strings should create NEW entries
        let node1_again = arena.intern_string("hello");
        let node2_again = arena.intern_string("world");

        // Should return new StringRef nodes (strings were cleared and re-added)
        // Verify the new nodes are StringRef
        match (&node1_again, &node2_again) {
            (AstNode::StringRef { .. }, AstNode::StringRef { .. }) => {}
            _ => panic!("Expected StringRef nodes from intern_string"),
        }
        // Old and new StringRef values differ since pool was cleared
        match (&node1, &node1_again) {
            (
                AstNode::StringRef { pool_index: i1, .. },
                AstNode::StringRef {
                    pool_index: i1_new, ..
                },
            ) => {
                // After clear and re-add, intern_string still returns StringRef (pool index 0)
                assert_eq!(*i1, 0, "original 'hello' should have pool index 0");
                assert_eq!(*i1_new, 0, "re-interned 'hello' should have pool index 0");
            }
            _ => panic!("Expected StringRef nodes"),
        }
        match (&node2, &node2_again) {
            (
                AstNode::StringRef { pool_index: i2, .. },
                AstNode::StringRef {
                    pool_index: i2_new, ..
                },
            ) => {
                assert_eq!(*i2, 1, "original 'world' should have pool index 1");
                assert_eq!(*i2_new, 1, "re-interned 'world' should have pool index 1");
            }
            _ => panic!("Expected StringRef nodes"),
        }
    }

    #[test]
    fn test_clear_strings() {
        let mut arena = AstArena::new();

        // Intern some strings
        arena.intern_string("hello");
        arena.intern_string("world");
        arena.memory_usage();

        // Clear only strings
        arena.clear_strings();

        // Memory usage should be lower (though capacity is retained)
        // The string_data, string_pool, and string_hash are cleared
        // Let's verify by interning again - should start fresh
        let node = arena.intern_string("test");
        match node {
            AstNode::StringRef { pool_index } => {
                assert_eq!(
                    pool_index, 0,
                    "First string after clear_strings should be at pool index 0"
                );
            }
            _ => panic!("Expected StringRef node"),
        }
    }

    #[test]
    fn test_memory_usage() {
        let arena = AstArena::new();
        let usage = arena.memory_usage();
        assert!(usage > 0);
    }

    /// The records' oracle: a container's leaf span by descent alone.
    fn span_by_descent(arena: &AstArena, node: &AstNode) -> Option<(u32, u32)> {
        fn leaf(arena: &AstArena, node: &AstNode, last: bool) -> Option<(u32, u32)> {
            match node {
                AstNode::InputRef { offset, length } => Some((*offset, *length)),
                AstNode::Array { pool_index, length } => {
                    let mut items = arena.array_iter(*pool_index as usize, *length as usize);
                    if last {
                        items.rev().find_map(|c| leaf(arena, c, last))
                    } else {
                        items.find_map(|c| leaf(arena, c, last))
                    }
                }
                AstNode::Hash { pool_index, length } => {
                    let mut items = arena.hash_values(*pool_index as usize, *length as usize);
                    if last {
                        items.rev().find_map(|c| leaf(arena, c, last))
                    } else {
                        items.find_map(|c| leaf(arena, c, last))
                    }
                }
                _ => None,
            }
        }
        let (first_off, _) = leaf(arena, node, false)?;
        let last = leaf(arena, node, true)?;
        Some((first_off, last.0 + last.1))
    }

    /// The tree's containers in pre-order, each with the slot of the
    /// container holding it.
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

    /// Every container of the tree answers from its record, and the
    /// answer is the descent's.
    fn assert_spans_exact(arena: &mut AstArena, root: &AstNode) -> usize {
        let mut nodes = Vec::new();
        containers_of(arena, root, None, &mut nodes);
        for (node, _) in &nodes {
            let span = arena.container_span(node);
            let descended = span_by_descent(arena, node);
            match span {
                ContainerSpan::Span(lo, hi) => {
                    assert_eq!(Some((lo, hi)), descended, "the record of {node:?}")
                }
                ContainerSpan::Leafless => {
                    assert_eq!(None, descended, "the record of {node:?}")
                }
                ContainerSpan::Unknown => panic!("no record answers for {node:?}"),
            }
        }
        nodes.len()
    }

    /// The law the record rests on: the spans are the descent's, and the
    /// parent link names the container holding it in the tree.
    fn assert_records_exact(arena: &mut AstArena, root: &AstNode) -> usize {
        let count = assert_spans_exact(arena, root);
        let mut nodes = Vec::new();
        containers_of(arena, root, None, &mut nodes);
        for (node, parent) in &nodes {
            let (rec_parent, ..) = arena.container_record_of(node).expect("a record");
            assert_eq!(
                rec_parent,
                parent.unwrap_or(NO_SLOT),
                "the parent link of {node:?} must be the tree's"
            );
        }
        count
    }

    /// The tree the record tests share, bottom-up:
    /// `{doc: [:sequence A H B]}` with `A = [:repetition 10..12 12..15 nil]`,
    /// `H = {k: 19..23}`, `B = [:repetition 24..25 C]`,
    /// `C = [:sequence 28..33]`.
    fn record_tree(arena: &mut AstArena) -> (AstNode, AstNode, AstNode) {
        let (a, al) = arena.store_tagged_array(
            ":repetition",
            &[arena.input_ref(10, 2), arena.input_ref(12, 3), AstNode::Nil],
        );
        let (h, hl) = arena.store_hash(&[("k", arena.input_ref(19, 4))]);
        let (c, cl) = arena.store_tagged_array(":sequence", &[arena.input_ref(28, 5)]);
        let (b, bl) = arena.store_tagged_array(
            ":repetition",
            &[
                arena.input_ref(24, 1),
                AstNode::Array {
                    pool_index: c,
                    length: cl,
                },
            ],
        );
        let (s, sl) = arena.store_tagged_array(
            ":sequence",
            &[
                AstNode::Array {
                    pool_index: a,
                    length: al,
                },
                AstNode::Hash {
                    pool_index: h,
                    length: hl,
                },
                AstNode::Array {
                    pool_index: b,
                    length: bl,
                },
            ],
        );
        let (r, rl) = arena.store_hash(&[(
            "doc",
            AstNode::Array {
                pool_index: s,
                length: sl,
            },
        )]);
        (
            AstNode::Hash {
                pool_index: r,
                length: rl,
            },
            AstNode::Array {
                pool_index: s,
                length: sl,
            },
            AstNode::Array {
                pool_index: b,
                length: bl,
            },
        )
    }

    fn array(arena: &AstArena, node: &AstNode, index: usize) -> AstNode {
        match node {
            AstNode::Array { pool_index, .. } => {
                arena.array_item(*pool_index as usize, index).clone()
            }
            _ => panic!("an array"),
        }
    }

    /// A plain parse allocates nothing for the records and answers
    /// `Unknown`: the store path pays its one branch and no more.
    #[test]
    fn plain_stores_allocate_no_records() {
        let mut arena = AstArena::new();
        let (root, ..) = record_tree(&mut arena);
        for _ in 0..64 {
            let _ = arena.store_tagged_array(":sequence", &[arena.input_ref(0, 1)]);
            let _ = arena.store_hash(&[("k", arena.input_ref(1, 1))]);
        }
        assert!(!arena.containers_tracked());
        assert_eq!(arena.record_table_bytes(), 0);
        assert_eq!(arena.container_span(&root), ContainerSpan::Unknown);
    }

    /// Span, parent and epoch across the store, a leaf length written in
    /// place, the span shift, the in-place slot patch, a rollback, a
    /// compaction and a reset.
    #[test]
    fn records_hold_across_every_arena_mutation() {
        let mut arena = AstArena::new();
        let (root, seq, list) = record_tree(&mut arena);
        let slot_c = match array(&arena, &list, 2) {
            AstNode::Array { pool_index, .. } => pool_index as usize + 1,
            _ => panic!("an array"),
        };
        arena.track_containers(std::slice::from_ref(&root));
        assert!(arena.containers_tracked());
        assert_eq!(assert_records_exact(&mut arena, &root), 6);
        let epoch = arena.arena_epoch();
        assert_eq!(arena.container_span(&root), ContainerSpan::Span(10, 33));
        assert_eq!(arena.container_span(&seq), ContainerSpan::Span(10, 33));
        assert_eq!(
            arena.container_span(&array(&arena, &seq, 3)),
            ContainerSpan::Span(24, 33)
        );
        assert_eq!(
            arena.container_record_of(&root),
            Some((NO_SLOT, 1, 5, epoch, false))
        );
        let seq_start = match seq {
            AstNode::Array { pool_index, .. } => pool_index,
            _ => unreachable!(),
        };
        for i in 1..4 {
            let (parent, ..) = arena.container_record_of(&array(&arena, &seq, i)).unwrap();
            assert_eq!(parent, seq_start, "each item answers to the sequence");
        }

        // One leaf length written in place: the records name slots.
        assert!(arena.set_leaf_length(slot_c as u32, 7));
        assert_eq!(
            arena.container_span(&array(&arena, &seq, 3)),
            ContainerSpan::Span(24, 35)
        );
        assert_eq!(arena.container_span(&root), ContainerSpan::Span(10, 35));

        // The span shift: a container wholly at or after the cutoff moves,
        // one straddling it grows at the end, one below stays.
        arena.shift_input_refs(20, 3);
        assert_eq!(
            arena.container_span(&array(&arena, &seq, 1)),
            ContainerSpan::Span(10, 15)
        );
        assert_eq!(
            arena.container_span(&array(&arena, &seq, 2)),
            ContainerSpan::Span(19, 23)
        );
        assert_eq!(
            arena.container_span(&array(&arena, &seq, 3)),
            ContainerSpan::Span(27, 38)
        );
        assert_eq!(assert_records_exact(&mut arena, &root), 6);

        // The in-place patch, first item: a container with earlier leaves
        // takes the slot and the ancestors' leftmost leaf moves with it.
        let (fresh, fresh_len) =
            arena.store_tagged_array(":sequence", &[arena.input_ref(5, 2), arena.input_ref(7, 1)]);
        let first = seq_start as usize + 1;
        arena.set_array_slot(
            first,
            AstNode::Array {
                pool_index: fresh,
                length: fresh_len,
            },
        );
        assert_eq!(arena.container_span(&seq), ContainerSpan::Span(5, 38));
        assert_eq!(arena.container_span(&root), ContainerSpan::Span(5, 38));
        assert_eq!(
            arena.structure_clock(),
            0,
            "an unshared write walks every chain"
        );
        assert_eq!(assert_records_exact(&mut arena, &root), 6);

        // The first item turns leafless: the leftmost leaf is the next
        // leaf-bearing sibling's.
        arena.set_array_slot(first, AstNode::Nil);
        assert_eq!(arena.container_span(&seq), ContainerSpan::Span(19, 38));
        assert_eq!(assert_records_exact(&mut arena, &root), 5);

        // A leaf where a container stood.
        arena.set_array_slot(first, arena.input_ref(40, 2));
        assert_eq!(arena.container_span(&seq), ContainerSpan::Span(40, 38));
        assert_eq!(arena.container_span(&root), ContainerSpan::Span(40, 38));
        assert_eq!(assert_records_exact(&mut arena, &root), 5);

        // Rollback: the container stored after the checkpoint leaves with
        // its slot range, and the slot's next container is a new node.
        let checkpoint = arena.checkpoint();
        let (dead, dead_len) = arena.store_tagged_array(":sequence", &[arena.input_ref(1, 1)]);
        let dead = AstNode::Array {
            pool_index: dead,
            length: dead_len,
        };
        arena.rollback(checkpoint);
        assert_eq!(arena.container_span(&dead), ContainerSpan::Unknown);
        assert_eq!(assert_records_exact(&mut arena, &root), 5);
        let (again, again_len) = arena.store_tagged_array(":sequence", &[arena.input_ref(1, 1)]);
        assert_eq!(
            arena
                .container_record_of(&AstNode::Array {
                    pool_index: again,
                    length: again_len
                })
                .map(|r| r.3),
            Some(epoch.wrapping_add(1)),
            "a reused slot is a new node: the rollback's epoch follows the priming's"
        );

        // Compaction: the records move with their containers, epochs kept.
        let _ = arena.store_tagged_array(":sequence", &[arena.input_ref(60, 1)]);
        let mut nodes = Vec::new();
        containers_of(&arena, &root, None, &mut nodes);
        let epochs: Vec<u32> = nodes
            .iter()
            .map(|(n, _)| arena.container_record_of(n).unwrap().3)
            .collect();
        let mut roots = [root.clone()];
        arena.compact(&mut roots).expect("a consistent tree");
        assert_eq!(assert_records_exact(&mut arena, &roots[0]), 5);
        let mut after = Vec::new();
        containers_of(&arena, &roots[0], None, &mut after);
        let after_epochs: Vec<u32> = after
            .iter()
            .map(|(n, _)| arena.container_record_of(n).unwrap().3)
            .collect();
        assert_eq!(epochs, after_epochs);

        // A reset empties the pools and the records with them; tracking
        // stays on for the next tree.
        arena.reset();
        assert_eq!(arena.container_span(&roots[0]), ContainerSpan::Unknown);
        let (root, ..) = record_tree(&mut arena);
        assert_eq!(assert_records_exact(&mut arena, &root), 6);
    }

    /// A container two live containers hold is forked: an in-place write
    /// under it cannot walk the other chain, so every record's trust is
    /// retired and re-derived on read — and stays the descent's answer.
    #[test]
    fn a_forked_write_retires_trust_and_the_reads_stay_exact() {
        let mut arena = AstArena::new();
        let (x, xl) = arena.store_tagged_array(
            ":repetition",
            &[arena.input_ref(0, 1), arena.input_ref(1, 1)],
        );
        let shared = AstNode::Array {
            pool_index: x,
            length: xl,
        };
        let (p1, p1l) = arena.store_tagged_array(":sequence", std::slice::from_ref(&shared));
        let (p2, p2l) = arena.store_tagged_array(":sequence", std::slice::from_ref(&shared));
        let (root, root_len) = arena.store_tagged_array(
            ":sequence",
            &[AstNode::Array {
                pool_index: p1,
                length: p1l,
            }],
        );
        let root = AstNode::Array {
            pool_index: root,
            length: root_len,
        };
        let other = AstNode::Array {
            pool_index: p2,
            length: p2l,
        };
        arena.track_containers(&[root.clone(), other.clone()]);
        assert!(arena.container_record_of(&shared).unwrap().4, "two parents");
        assert!(!arena.container_record_of(&root).unwrap().4);
        assert_eq!(arena.container_span(&root), ContainerSpan::Span(0, 2));
        assert_eq!(arena.structure_clock(), 0);

        // The shared list's first leaf becomes a container: the stored
        // parent chain is the other root's, so the walk cannot reach the
        // tree's sequence.
        let (inner, inner_len) = arena.store_tagged_array(":sequence", &[arena.input_ref(9, 1)]);
        arena.set_array_slot(
            x as usize + 1,
            AstNode::Array {
                pool_index: inner,
                length: inner_len,
            },
        );
        assert_eq!(arena.structure_clock(), 1, "the fork retires the trust");
        assert_eq!(arena.container_span(&root), ContainerSpan::Span(9, 2));
        assert_eq!(arena.container_span(&other), ContainerSpan::Span(9, 2));
        assert_eq!(assert_spans_exact(&mut arena, &root), 4);
        assert_eq!(assert_spans_exact(&mut arena, &other), 3);
    }
}
