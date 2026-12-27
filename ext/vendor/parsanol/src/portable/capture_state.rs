//! Capture state management for named captures
//!
//! This module provides a high-performance capture state implementation
//! that supports named captures with generational scope management.
//!
//! # Architecture
//!
//! The capture state uses a **generational scope model**:
//! - Each scope push records the current capture count
//! - Each scope pop removes only captures added in that scope
//! - This provides O(1) push_scope and O(c_scope) pop_scope
//!
//! # Performance Characteristics
//!
//! | Operation | Complexity |
//! |-----------|------------|
//! | `store` | O(1) amortized |
//! | `get` | O(1) |
//! | `push_scope` | O(1) |
//! | `pop_scope` | O(c_scope) |
//!
//! # Zero-Copy Design
//!
//! `CaptureValue` stores only offset and length, not the actual text.
//! Text is retrieved by slicing the input string at access time.

use ahash::AHashMap;
use std::cell::RefCell;

use super::ast::ParseError;
use super::transform::Value;

/// Maximum allowed scope depth to prevent stack overflow
pub const MAX_SCOPE_DEPTH: usize = 1000;

/// A parsed subtree stored alongside a capture (parsanol capture
/// semantics: `x.capture(:name)` exposes the FLATTENED SUBTREE to
/// dynamic blocks, not the raw input text). The value is a
/// self-contained portable tree — no arena references — so it crosses
/// fragment-parser boundaries intact. `fingerprint` hashes the value
/// structure so the dispatch cache can key on it soundly.
#[derive(Debug, Clone)]
pub struct NodeCapture {
    /// The parsed subtree as a self-contained portable value.
    pub value: Value,
    /// Content fingerprint of `value` (dispatch-cache signature input).
    pub fingerprint: u64,
}

/// Structural fingerprint of a captured value: content-hashed.
pub fn value_fingerprint(value: &Value) -> u64 {
    let mut h: u64 = 0x9e37_79b9_7f4a_7c15;
    fingerprint_into(value, &mut h);
    h
}

fn fingerprint_into(value: &Value, h: &mut u64) {
    fn mix(h: &mut u64, byte: u64) {
        *h ^= byte;
        *h = h.wrapping_mul(0x1000_0000_01B3);
    }
    match value {
        Value::Nil => mix(h, 0),
        Value::Bool(b) => mix(h, u64::from(*b) + 1),
        Value::Int(i) => {
            mix(h, 3);
            mix(h, *i as u64);
        }
        Value::Float(f) => {
            mix(h, 4);
            mix(h, f.to_bits());
        }
        Value::String(s) => {
            mix(h, 5);
            mix(h, s.len() as u64);
            for b in s.as_bytes() {
                mix(h, u64::from(*b));
            }
        }
        Value::Array(items) => {
            mix(h, 6);
            mix(h, items.len() as u64);
            for item in items {
                fingerprint_into(item, h);
            }
        }
        Value::Hash(map) => {
            mix(h, 7);
            mix(h, map.len() as u64);
            let mut pairs: Vec<(&String, &Value)> = map.iter().collect();
            pairs.sort_by(|a, b| a.0.cmp(b.0));
            for (k, v) in pairs {
                mix(h, 8);
                mix(h, k.len() as u64);
                for b in k.as_bytes() {
                    mix(h, u64::from(*b));
                }
                fingerprint_into(v, h);
            }
        }
    }
}

/// A zero-copy capture value
///
/// Stores only the offset and length of captured text.
/// The actual text is retrieved by slicing the input string.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum CaptureValue {
    /// A span into the input string — the common case, produced by
    /// capture atoms.
    Span {
        /// Byte offset into the input string
        offset: usize,
        /// Length in bytes
        length: usize,
    },
    /// Literal text written by a dynamic block across the bridge
    /// (parsanol-ruby#80): continuation state a block composes, not
    /// tied to any input span.
    Text(Box<str>),
    /// An atom-valued capture held on the host side
    /// (parsanol-ruby#160): the open_block/continuation
    /// chain-read-before-write pattern stores parser expressions in
    /// captures. The engine never evaluates them — later dispatches
    /// do — so the value is an opaque handle into the host registry,
    /// distinct per handle for content signatures.
    Opaque {
        /// Host-registry slot holding the live value
        handle: u64,
    },
    /// A PARG state stack/queue slot (#994): the values pushed by
    /// `StatePush`, in push order (index 0 is the oldest/queue front,
    /// the last entry is the stack top).
    Stack(Vec<String>),
    /// A PARG state counter slot (#994): the integer maintained by
    /// `StateInc`/`StateDec` and tested by `StateCount`.
    Counter(i64),
    /// A PARG state map slot (#644): string keys to string values.
    Map(std::collections::BTreeMap<String, String>),
}

impl CaptureValue {
    /// Create a span capture value
    #[inline]
    pub fn new(offset: usize, length: usize) -> Self {
        Self::Span { offset, length }
    }

    /// Create a literal-text capture value
    #[inline]
    pub fn text(s: impl Into<Box<str>>) -> Self {
        Self::Text(s.into())
    }

    /// Create an atom-valued capture (parsanol-ruby#160): the handle
    /// references the host registry holding the live expression.
    #[inline]
    pub fn opaque(handle: u64) -> Self {
        Self::Opaque { handle }
    }

    /// The captured text: a borrow of the input for spans, the stored
    /// literal otherwise.
    #[inline]
    pub fn get_text<'a>(&self, input: &'a str) -> std::borrow::Cow<'a, str> {
        match self {
            Self::Span { offset, length } => input[*offset..*offset + *length].into(),
            Self::Text(t) => std::borrow::Cow::Owned(t.to_string()),
            Self::Opaque { handle } => {
                // Stable, handle-distinct marker: content signatures
                // must tell two different chained expressions apart.
                std::borrow::Cow::Owned(format!("\u{0}atom#{handle}"))
            }
            Self::Stack(_) => std::borrow::Cow::Borrowed(""),
            Self::Counter(n) => std::borrow::Cow::Owned(n.to_string()),
            Self::Map(_) => std::borrow::Cow::Borrowed(""),
        }
    }

    /// The scalar text of a state slot: `Some` only for the text-valued
    /// forms (`Span`/`Text`). Stack and counter slots are not text, so
    /// `state`/`switch` treat them as having no text value.
    #[inline]
    pub fn state_text<'a>(&self, input: &'a str) -> Option<std::borrow::Cow<'a, str>> {
        match self {
            Self::Span { offset, length } => Some(input[*offset..*offset + *length].into()),
            Self::Text(t) => Some(std::borrow::Cow::Owned(t.to_string())),
            Self::Opaque { .. } | Self::Stack(_) | Self::Counter(_) | Self::Map(_) => None,
        }
    }

    /// The stack entries, when this value is a stack/queue slot.
    #[inline]
    pub fn as_stack(&self) -> Option<&[String]> {
        match self {
            Self::Stack(items) => Some(items),
            _ => None,
        }
    }

    /// The integer value, when this value is a counter slot.
    #[inline]
    pub fn as_counter(&self) -> Option<i64> {
        match self {
            Self::Counter(n) => Some(*n),
            _ => None,
        }
    }

    /// The map entries, when this value is a map slot.
    #[inline]
    pub fn as_map(&self) -> Option<&std::collections::BTreeMap<String, String>> {
        match self {
            Self::Map(map) => Some(map),
            _ => None,
        }
    }

    /// The span, when this value is input-backed.
    #[inline]
    pub fn span(&self) -> Option<(usize, usize)> {
        match self {
            Self::Span { offset, length } => Some((*offset, *length)),
            Self::Text(_)
            | Self::Opaque { .. }
            | Self::Stack(_)
            | Self::Counter(_)
            | Self::Map(_) => None,
        }
    }

    /// Get the end position (offset + length); zero for text values.
    #[inline]
    pub fn end(&self) -> usize {
        match self {
            Self::Span { offset, length } => offset + length,
            Self::Text(_)
            | Self::Opaque { .. }
            | Self::Stack(_)
            | Self::Counter(_)
            | Self::Map(_) => 0,
        }
    }

    /// Check if this capture is empty
    #[inline]
    pub fn is_empty(&self) -> bool {
        match self {
            Self::Span { length, .. } => *length == 0,
            Self::Text(t) => t.is_empty(),
            Self::Opaque { .. } => false,
            Self::Stack(items) => items.is_empty(),
            Self::Counter(_) => false,
            Self::Map(map) => map.is_empty(),
        }
    }
}

/// Snapshot of capture state for backtracking
///
/// Used to restore capture state when a parse alternative fails.
#[derive(Debug, Clone)]
pub struct CaptureSnapshot {
    /// Number of captures when snapshot was taken
    capture_count: usize,
    /// Scope stack depth when snapshot was taken
    scope_depth: usize,
}

/// Entry in the capture order list
///
/// Tracks whether a capture is new or shadowing an existing one.
#[derive(Debug, Clone)]
enum CaptureEntry {
    /// New capture added in current scope
    New(String),
    /// Shadow of existing capture, with the old value (and old node,
    /// when the shadowed capture carried one)
    Shadow(String, CaptureValue, Option<NodeCapture>),
}

/// Capture state with generational scope management
///
/// This struct manages named captures with support for:
/// - Nested scopes (for lookahead isolation, etc.)
/// - Shadowing (inner scope captures can shadow outer ones)
/// - Backtracking (via snapshots)
/// - Zero-copy text storage
///
/// # Thread Safety
///
/// This type is NOT thread-safe. It should be owned by a single parser
/// instance. Use `Clone` to create snapshots for backtracking.
///
/// # Example
///
/// ```
/// use parsanol::portable::capture_state::{CaptureState, CaptureValue};
///
/// let mut state = CaptureState::new();
///
/// // Store a capture
/// state.store("name", CaptureValue::new(0, 5));
/// assert_eq!(state.get("name").unwrap().span().map(|s| s.1), Some(5));
///
/// // Push a scope (isolates inner captures)
/// state.push_scope();
/// state.store("inner", CaptureValue::new(5, 3));
///
/// // Pop scope discards inner captures
/// state.pop_scope();
/// assert!(state.get("inner").is_none());
/// assert!(state.get("name").is_some()); // outer still visible
/// ```
#[derive(Debug, Clone)]
pub struct CaptureState {
    /// Named captures (name -> value)
    captures: AHashMap<String, CaptureValue>,
    /// Parsed subtrees for captures stored via `store_with_node`
    /// (the `Atom::Capture` path). Keyed by the same names.
    nodes: AHashMap<String, NodeCapture>,
    /// Ordered list of capture entries (for efficient scope pop with shadowing)
    capture_order: Vec<CaptureEntry>,
    /// Scope stack - each entry is the capture count at scope entry
    scope_stack: Vec<usize>,
    /// Current scope depth (for overflow protection)
    depth: usize,
    /// Observable-state version (rs#174): bumped whenever a capture
    /// store/shadow/restore changes what dynamic blocks would observe.
    /// Memo keys for dynamic-dependent atoms carry this so a cached
    /// outcome can never replay across a capture-state change.
    version: u64,
    /// Incremental CONTENT hash (rs#270): XOR of every visible capture's
    /// fingerprint, maintained O(1) per store/restore so the dynamic-memo
    /// key is O(1) to read instead of a full walk of the visible set per
    /// dynamic-atom attempt — that walk made cold parses quadratic on
    /// capture-heavy documents.
    ///
    /// A capture's fingerprint covers the name, the value's
    /// input-independent identity (span offset+length, literal bytes, or
    /// opaque handle), and the subtree fingerprint when present.
    /// XOR-combining strong 64-bit fingerprints has the same collision
    /// class the u64 signature already had; restores XOR the old
    /// fingerprint back out, so backtracking converges to the same hash
    /// exactly as it converges to the same content (the rs#174
    /// soundness argument, now over fingerprints instead of names).
    content_hash: u64,
    /// The per-capture fingerprints backing `content_hash`.
    capture_fps: AHashMap<String, u64>,
    /// Recovery journal (TODO.sota/1): when enabled, every `store`
    /// observation is appended here and NEVER rolled back — the
    /// generational undo log empties the visible store on the failing
    /// branch, so recovery's best-effort partial reads the journal
    /// instead. Off by default: zero cost on success paths.
    journaling: bool,
    journal: Vec<(String, CaptureValue)>,
}

impl Default for CaptureState {
    fn default() -> Self {
        Self::new()
    }
}

impl CaptureState {
    /// Create a new capture state. Everything is lazy: a grammar whose
    /// parse never stores a capture (Named-only shapes like the
    /// asciichem formula entry) allocates nothing here (rs#486).
    #[inline]
    pub fn new() -> Self {
        Self {
            captures: AHashMap::new(),
            nodes: AHashMap::new(),
            capture_order: Vec::new(),
            scope_stack: Vec::new(),
            depth: 0,
            version: 0,
            content_hash: 0,
            capture_fps: AHashMap::new(),
            journaling: false,
            journal: Vec::new(),
        }
    }

    /// Create a new capture state with specified initial capacity
    #[inline]
    pub fn with_capacity(capacity: usize) -> Self {
        Self {
            captures: AHashMap::with_capacity(capacity),
            nodes: AHashMap::with_capacity(capacity),
            capture_order: Vec::with_capacity(capacity),
            scope_stack: Vec::with_capacity(16),
            depth: 0,
            version: 0,
            content_hash: 0,
            capture_fps: AHashMap::with_capacity(capacity),
            journaling: false,
            journal: Vec::new(),
        }
    }

    /// Enable/disable the recovery journal; disabling clears it.
    #[inline]
    pub fn set_journaling(&mut self, on: bool) {
        self.journaling = on;
        if !on {
            self.journal.clear();
        }
    }

    /// The recovery journal: every capture observed while journaling,
    /// in capture order, including writes later rolled back.
    #[inline]
    pub fn journal(&self) -> &[(String, CaptureValue)] {
        &self.journal
    }

    /// Store a named capture
    ///
    /// If a capture with the same name exists, it is shadowed (not overwritten).
    /// The original value will be restored when the current scope is popped.
    ///
    /// # Returns
    ///
    /// `true` if this was a new capture, `false` if it shadowed an existing one.
    #[inline]
    pub fn store(&mut self, name: &str, value: CaptureValue) -> bool {
        if self.journaling {
            self.journal.push((name.to_string(), value.clone()));
        }
        if let Some(old_value) = self.captures.get(name).cloned() {
            // Shadowing an existing capture
            let old_node = self.nodes.remove(name);
            self.fp_swap(name, &value, 0);
            self.captures.insert(name.to_string(), value);
            self.capture_order
                .push(CaptureEntry::Shadow(name.to_string(), old_value, old_node));
            self.version = self.version.wrapping_add(1);
            false
        } else {
            // New capture
            self.nodes.remove(name);
            self.fp_swap(name, &value, 0);
            self.captures.insert(name.to_string(), value);
            self.capture_order.push(CaptureEntry::New(name.to_string()));
            self.version = self.version.wrapping_add(1);
            true
        }
    }

    /// A copy of the VISIBLE capture state for read-only consumers
    /// (dynamic-block contexts, rs#174): the undo log and scope stack
    /// are not part of what readers observe, and they are the parts
    /// that grow — cloning them per dynamic invocation made capture
    /// churn quadratic in memory and time. Mutating methods on the
    /// copy restart a fresh log from the current visible state, which
    /// is exactly what an independent owner needs.
    pub fn clone_visible(&self) -> CaptureState {
        CaptureState {
            captures: self.captures.clone(),
            nodes: self.nodes.clone(),
            capture_order: Vec::new(),
            scope_stack: Vec::new(),
            journaling: false,
            journal: Vec::new(),
            depth: 0,
            version: self.version,
            content_hash: self.content_hash,
            capture_fps: self.capture_fps.clone(),
        }
    }

    /// Observable-state version for memo keys (rs#174).
    #[inline]
    pub fn version(&self) -> u64 {
        self.version
    }

    /// The content fingerprint of one visible capture: the name plus
    /// the value's input-independent identity (span offset+length for
    /// input-backed values, the bytes for literals, the handle for
    /// opaque atom values) plus the subtree fingerprint when present.
    fn capture_fp(name: &str, value: &CaptureValue, node_fp: u64) -> u64 {
        let mut h: u64 = 0xcbf2_9ce4_8422_2325;
        for b in name.as_bytes() {
            h ^= *b as u64;
            h = h.wrapping_mul(0x1000_0000_01B3);
        }
        match value {
            CaptureValue::Span { offset, length } => {
                h ^= *offset as u64;
                h = h.wrapping_mul(0x1000_0000_01B3);
                h ^= *length as u64;
                h = h.wrapping_mul(0x1000_0000_01B3);
            }
            CaptureValue::Text(t) => {
                for b in t.as_bytes() {
                    h ^= *b as u64;
                    h = h.wrapping_mul(0x1000_0000_01B3);
                }
            }
            CaptureValue::Opaque { handle } => {
                h ^= *handle;
                h = h.wrapping_mul(0x1000_0000_01B3);
            }
            CaptureValue::Stack(items) => {
                h ^= items.len() as u64;
                h = h.wrapping_mul(0x1000_0000_01B3);
                for item in items {
                    for b in item.as_bytes() {
                        h ^= *b as u64;
                        h = h.wrapping_mul(0x1000_0000_01B3);
                    }
                    h ^= 0xff;
                    h = h.wrapping_mul(0x1000_0000_01B3);
                }
            }
            CaptureValue::Counter(n) => {
                h ^= *n as u64;
                h = h.wrapping_mul(0x1000_0000_01B3);
            }
            CaptureValue::Map(map) => {
                h ^= map.len() as u64;
                h = h.wrapping_mul(0x1000_0000_01B3);
                for (key, value) in map {
                    for b in key.as_bytes() {
                        h ^= *b as u64;
                        h = h.wrapping_mul(0x1000_0000_01B3);
                    }
                    h ^= 0xfe;
                    h = h.wrapping_mul(0x1000_0000_01B3);
                    for b in value.as_bytes() {
                        h ^= *b as u64;
                        h = h.wrapping_mul(0x1000_0000_01B3);
                    }
                    h ^= 0xff;
                    h = h.wrapping_mul(0x1000_0000_01B3);
                }
            }
        }
        h ^= node_fp;
        h.wrapping_mul(0x1000_0000_01B3)
    }

    /// Swap one capture's fingerprint into/out of the content hash.
    fn fp_swap(&mut self, name: &str, value: &CaptureValue, node_fp: u64) {
        let fp = Self::capture_fp(name, value, node_fp);
        let old = self.capture_fps.insert(name.to_string(), fp);
        if let Some(previous) = old {
            self.content_hash ^= previous;
        }
        self.content_hash ^= fp;
    }

    /// Drop one capture's fingerprint from the content hash.
    fn fp_remove(&mut self, name: &str) {
        if let Some(previous) = self.capture_fps.remove(name) {
            self.content_hash ^= previous;
        }
    }

    /// The visible-content hash for dynamic-memo keys (rs#270): O(1)
    /// to read, maintained incrementally by every store/restore.
    #[inline]
    pub fn content_hash(&self) -> u64 {
        self.content_hash
    }

    /// Store a named capture together with its parsed subtree
    /// (`Atom::Capture` semantics: dynamic blocks read the tree).
    #[inline]
    pub fn store_with_node(
        &mut self,
        name: &str,
        value: CaptureValue,
        node_value: Value,
        fingerprint: u64,
    ) -> bool {
        if self.journaling {
            self.journal.push((name.to_string(), value.clone()));
        }
        let old_node = self.nodes.insert(
            name.to_string(),
            NodeCapture {
                value: node_value,
                fingerprint,
            },
        );
        self.fp_swap(name, &value, fingerprint);
        self.version = self.version.wrapping_add(1);
        if let Some(old_value) = self.captures.get(name).cloned() {
            self.captures.insert(name.to_string(), value);
            self.capture_order
                .push(CaptureEntry::Shadow(name.to_string(), old_value, old_node));
            false
        } else {
            self.captures.insert(name.to_string(), value);
            self.capture_order.push(CaptureEntry::New(name.to_string()));
            true
        }
    }

    /// Get the parsed subtree stored for a capture, if any
    #[inline]
    pub fn get_node(&self, name: &str) -> Option<NodeCapture> {
        self.nodes.get(name).cloned()
    }

    /// Iterate over capture names that carry parsed subtrees with their
    /// fingerprints (dispatch-cache signature inputs).
    pub fn node_fingerprints(&self) -> impl Iterator<Item = (&String, u64)> {
        self.nodes.iter().map(|(name, nc)| (name, nc.fingerprint))
    }

    /// Snapshot of every capture subtree as (name, value) pairs
    pub fn node_values(&self) -> Vec<(String, Value)> {
        self.nodes
            .iter()
            .map(|(name, nc)| (name.clone(), nc.value.clone()))
            .collect()
    }

    /// Get a capture by name
    #[inline]
    pub fn get(&self, name: &str) -> Option<CaptureValue> {
        self.captures.get(name).cloned()
    }

    /// Check if a capture exists
    #[inline]
    pub fn contains(&self, name: &str) -> bool {
        self.captures.contains_key(name)
    }

    /// Get the number of captures
    #[inline]
    pub fn len(&self) -> usize {
        self.captures.len()
    }

    /// Check if there are no captures
    #[inline]
    pub fn is_empty(&self) -> bool {
        self.captures.is_empty()
    }

    /// Get the current scope depth
    #[inline]
    pub fn depth(&self) -> usize {
        self.depth
    }

    /// Push a new scope
    ///
    /// Captures made after this call will be discarded when `pop_scope` is called.
    ///
    /// # Panics
    ///
    /// Panics if scope depth exceeds `MAX_SCOPE_DEPTH`.
    #[inline]
    pub fn push_scope(&mut self) {
        if self.try_push_scope().is_err() {
            panic!(
                "Scope depth {} exceeds maximum {}",
                self.depth, MAX_SCOPE_DEPTH
            );
        }
    }

    /// Enter a runtime scope without panicking on input-driven depth limits.
    #[inline]
    pub(crate) fn try_push_scope(&mut self) -> Result<(), ParseError> {
        if self.depth >= MAX_SCOPE_DEPTH {
            return Err(ParseError::RecursionLimitExceeded {
                depth: self.depth,
                max_depth: MAX_SCOPE_DEPTH,
            });
        }
        self.scope_stack.push(self.capture_order.len());
        self.depth += 1;
        Ok(())
    }

    /// Close a scope, keeping every capture made in it: they become
    /// part of the enclosing scope. Shadow journal entries stay in
    /// place, so an outer rollback still restores pre-shadow values.
    /// This is the success path of the backtracking discipline: a
    /// failed alternative pops, a successful one commits.
    #[inline]
    pub fn commit_scope(&mut self) {
        if self.scope_stack.pop().is_some() {
            self.depth = self.depth.saturating_sub(1);
        }
    }

    /// Pop a scope, discarding captures made in that scope
    ///
    /// For shadowed captures, the original value is restored.
    ///
    /// # Returns
    ///
    /// The number of captures that were modified in this scope.
    ///
    /// # Panics
    ///
    /// Panics if there is no scope to pop.
    pub fn pop_scope(&mut self) -> usize {
        let start_len = self.scope_stack.pop().expect("No scope to pop");
        self.depth = self.depth.saturating_sub(1);

        let removed_count = self.capture_order.len() - start_len;

        // Remove/restore captures added in this scope
        for _ in 0..removed_count {
            if let Some(entry) = self.capture_order.pop() {
                self.version = self.version.wrapping_add(1);
                match entry {
                    CaptureEntry::New(name) => {
                        self.fp_remove(&name);
                        self.captures.remove(&name);
                        self.nodes.remove(&name);
                    }
                    CaptureEntry::Shadow(name, old_value, old_node) => {
                        // Restore the shadowed value (its fingerprint
                        // goes back into the content hash)
                        let node_fp = old_node.as_ref().map(|n| n.fingerprint).unwrap_or(0);
                        self.fp_swap(&name, &old_value, node_fp);
                        self.captures.insert(name.clone(), old_value);
                        match old_node {
                            Some(node) => {
                                self.nodes.insert(name, node);
                            }
                            None => {
                                self.nodes.remove(&name);
                            }
                        }
                    }
                }
            }
        }

        removed_count
    }

    /// Create a snapshot for backtracking
    ///
    /// The snapshot records the current state and can be restored
    /// via `restore_snapshot`.
    #[inline]
    pub fn snapshot(&self) -> CaptureSnapshot {
        CaptureSnapshot {
            capture_count: self.capture_order.len(),
            scope_depth: self.scope_stack.len(),
        }
    }

    /// Restore to a previous snapshot
    ///
    /// This discards all captures and scopes added after the snapshot was taken.
    /// Shadowed captures are restored to their original values.
    pub fn restore(&mut self, snapshot: &CaptureSnapshot) {
        // Pop scopes until we're at the right depth
        while self.scope_stack.len() > snapshot.scope_depth {
            self.pop_scope();
        }

        // Remove any captures added after the snapshot (at root level)
        while self.capture_order.len() > snapshot.capture_count {
            if let Some(entry) = self.capture_order.pop() {
                self.version = self.version.wrapping_add(1);
                match entry {
                    CaptureEntry::New(name) => {
                        self.fp_remove(&name);
                        self.captures.remove(&name);
                        self.nodes.remove(&name);
                    }
                    CaptureEntry::Shadow(name, old_value, old_node) => {
                        let node_fp = old_node.as_ref().map(|n| n.fingerprint).unwrap_or(0);
                        self.fp_swap(&name, &old_value, node_fp);
                        self.captures.insert(name.clone(), old_value);
                        match old_node {
                            Some(node) => {
                                self.nodes.insert(name, node);
                            }
                            None => {
                                self.nodes.remove(&name);
                            }
                        }
                    }
                }
            }
        }

        self.depth = self.scope_stack.len();
    }

    /// Clear all captures and scopes
    #[inline]
    pub fn clear(&mut self) {
        self.captures.clear();
        self.nodes.clear();
        self.capture_order.clear();
        self.scope_stack.clear();
        self.depth = 0;
        self.content_hash = 0;
        self.capture_fps.clear();
    }

    /// Distinct visible capture names (map keys; order unspecified).
    pub fn visible_names(&self) -> impl Iterator<Item = &String> {
        self.captures.keys()
    }

    /// Iterate over all capture names in undo-log order: one entry
    /// per store (New or Shadow), so re-stored names repeat. Callers
    /// that need the distinct visible set should use
    /// [Self::visible_names].
    pub fn names(&self) -> impl Iterator<Item = &String> {
        self.capture_order.iter().map(|entry| match entry {
            CaptureEntry::New(name) => name,
            CaptureEntry::Shadow(name, ..) => name,
        })
    }

    /// Iterate over all captures
    pub fn iter(&self) -> impl Iterator<Item = (&String, &CaptureValue)> {
        self.captures.iter()
    }

    /// Get all captures as a vector of (name, value) pairs in insertion order
    pub fn to_vec(&self) -> Vec<(String, CaptureValue)> {
        self.capture_order
            .iter()
            .filter_map(|entry| {
                let name = match entry {
                    CaptureEntry::New(name) => name,
                    CaptureEntry::Shadow(name, ..) => name,
                };
                self.captures
                    .get(name)
                    .map(|value| (name.clone(), value.clone()))
            })
            .collect()
    }

    /// Merge captures from another state
    ///
    /// This is useful for combining results from parallel parsing.
    /// Captures from `other` will overwrite existing captures with the same name.
    pub fn merge(&mut self, other: &CaptureState) {
        for (name, value) in other.iter() {
            let old_node = match other.nodes.get(name) {
                Some(nc) => self.nodes.insert(name.clone(), nc.clone()),
                None => self.nodes.remove(name),
            };
            if let Some(old_value) = self.captures.get(name).cloned() {
                // Shadowing existing capture
                self.captures.insert(name.clone(), value.clone());
                self.capture_order
                    .push(CaptureEntry::Shadow(name.clone(), old_value, old_node));
            } else {
                // New capture
                self.captures.insert(name.clone(), value.clone());
                self.capture_order.push(CaptureEntry::New(name.clone()));
            }
        }
    }
}

// ============================================================================
// Thread-Local Capture State (for dynamic callbacks)
// ============================================================================

thread_local! {
    /// Thread-local capture state for dynamic callbacks
    ///
    /// This allows dynamic callbacks to access the current capture state
    /// without needing to pass it through the call stack.
    static CURRENT_CAPTURES: RefCell<Option<CaptureState>> = const { RefCell::new(None) };
}

/// Set the current capture state (for dynamic callbacks)
///
/// Returns a guard that restores the previous state when dropped.
pub fn set_current_captures(state: CaptureState) -> CaptureGuard {
    let previous = CURRENT_CAPTURES.with(|c| c.replace(Some(state)));
    CaptureGuard { previous }
}

/// Get a reference to the current capture state
///
/// Returns `None` if no capture state is set.
pub fn current_captures() -> Option<CaptureState> {
    CURRENT_CAPTURES.with(|c| c.borrow().clone())
}

/// Get a specific capture from the current state
pub fn current_capture(name: &str) -> Option<CaptureValue> {
    CURRENT_CAPTURES.with(|c| c.borrow().as_ref().and_then(|state| state.get(name)))
}

/// Guard that restores previous capture state when dropped
pub struct CaptureGuard {
    previous: Option<CaptureState>,
}

impl Drop for CaptureGuard {
    fn drop(&mut self) {
        CURRENT_CAPTURES.with(|c| {
            *c.borrow_mut() = self.previous.take();
        });
    }
}

// ============================================================================
// Tests
// ============================================================================

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_capture_value() {
        let value = CaptureValue::new(7, 5); // "World" in "Hello, World!"
        assert_eq!(value.span(), Some((7, 5)));
        assert!(value.span().is_some());
        assert_eq!(value.end(), 12);
        assert!(!value.is_empty());

        let empty = CaptureValue::new(10, 0);
        assert!(empty.is_empty());

        let input = "Hello, World!";
        assert_eq!(value.get_text(input), "World");
    }

    #[test]
    fn test_capture_state_basic() {
        let mut state = CaptureState::new();

        assert!(state.is_empty());
        assert_eq!(state.len(), 0);
        assert_eq!(state.depth(), 0);

        // Store a capture
        assert!(state.store("name", CaptureValue::new(0, 5)));
        assert!(!state.is_empty());
        assert_eq!(state.len(), 1);

        // Overwrite capture
        assert!(!state.store("name", CaptureValue::new(5, 3)));
        assert_eq!(state.len(), 1);

        // Get capture
        let value = state.get("name").unwrap();
        assert_eq!(value.span(), Some((5, 3)));
        assert!(value.span().is_some());

        // Non-existent capture
        assert!(state.get("missing").is_none());
        assert!(!state.contains("missing"));
    }

    #[test]
    fn test_scope_push_pop() {
        let mut state = CaptureState::new();

        // Outer capture
        state.store("outer", CaptureValue::new(0, 5));
        assert_eq!(state.len(), 1);

        // Push scope
        state.push_scope();
        assert_eq!(state.depth(), 1);

        // Inner capture
        state.store("inner", CaptureValue::new(5, 3));
        assert_eq!(state.len(), 2);
        assert!(state.contains("inner"));
        assert!(state.contains("outer")); // Outer still visible

        // Pop scope
        let removed = state.pop_scope();
        assert_eq!(removed, 1);
        assert_eq!(state.depth(), 0);
        assert!(!state.contains("inner")); // Inner discarded
        assert!(state.contains("outer")); // Outer still there
    }

    #[test]
    fn test_nested_scopes() {
        let mut state = CaptureState::new();

        state.store("level0", CaptureValue::new(0, 1));
        assert_eq!(state.depth(), 0);

        state.push_scope();
        state.store("level1", CaptureValue::new(1, 1));
        assert_eq!(state.depth(), 1);

        state.push_scope();
        state.store("level2", CaptureValue::new(2, 1));
        assert_eq!(state.depth(), 2);

        // All captures visible
        assert!(state.contains("level0"));
        assert!(state.contains("level1"));
        assert!(state.contains("level2"));

        // Pop to level 1
        let removed = state.pop_scope();
        assert_eq!(removed, 1);
        assert_eq!(state.depth(), 1);
        assert!(!state.contains("level2"));
        assert!(state.contains("level1"));
        assert!(state.contains("level0"));

        // Pop to level 0
        let removed = state.pop_scope();
        assert_eq!(removed, 1);
        assert_eq!(state.depth(), 0);
        assert!(!state.contains("level1"));
        assert!(state.contains("level0"));
    }

    #[test]
    fn test_shadowing() {
        let mut state = CaptureState::new();

        // Outer "x"
        state.store("x", CaptureValue::new(0, 5));
        assert_eq!(state.get("x").unwrap().span().map(|s| s.0), Some(0));

        state.push_scope();

        // Shadow "x"
        state.store("x", CaptureValue::new(10, 3));
        assert_eq!(state.get("x").unwrap().span().map(|s| s.0), Some(10));

        state.pop_scope();

        // Original "x" restored
        assert_eq!(state.get("x").unwrap().span().map(|s| s.0), Some(0));
    }

    #[test]
    fn test_snapshot_restore() {
        let mut state = CaptureState::new();

        state.store("a", CaptureValue::new(0, 1));
        let snapshot = state.snapshot();

        state.store("b", CaptureValue::new(1, 1));
        state.push_scope();
        state.store("c", CaptureValue::new(2, 1));

        assert_eq!(state.len(), 3);
        assert_eq!(state.depth(), 1);

        // Restore to snapshot
        state.restore(&snapshot);

        assert_eq!(state.len(), 1);
        assert_eq!(state.depth(), 0);
        assert!(state.contains("a"));
        assert!(!state.contains("b"));
        assert!(!state.contains("c"));
    }

    #[test]
    fn test_snapshot_with_nested_scopes() {
        let mut state = CaptureState::new();

        state.store("root", CaptureValue::new(0, 1));
        state.push_scope();

        let snapshot = state.snapshot();

        state.store("inner", CaptureValue::new(1, 1));
        state.push_scope();
        state.store("deep", CaptureValue::new(2, 1));

        assert_eq!(state.depth(), 2);

        state.restore(&snapshot);

        assert_eq!(state.depth(), 1);
        assert!(state.contains("root"));
        assert!(!state.contains("inner"));
        assert!(!state.contains("deep"));
    }

    #[test]
    fn test_clear() {
        let mut state = CaptureState::new();

        state.store("a", CaptureValue::new(0, 1));
        state.push_scope();
        state.store("b", CaptureValue::new(1, 1));

        state.clear();

        assert!(state.is_empty());
        assert_eq!(state.depth(), 0);
    }

    #[test]
    fn test_iter() {
        let mut state = CaptureState::new();

        state.store("a", CaptureValue::new(0, 1));
        state.store("b", CaptureValue::new(1, 1));
        state.store("c", CaptureValue::new(2, 1));

        let names: Vec<_> = state.names().cloned().collect();
        assert_eq!(names, vec!["a", "b", "c"]);

        let pairs: Vec<_> = state.to_vec();
        assert_eq!(pairs.len(), 3);
        assert_eq!(pairs[0].0, "a");
        assert_eq!(pairs[1].0, "b");
        assert_eq!(pairs[2].0, "c");
    }

    #[test]
    fn test_merge() {
        let mut state1 = CaptureState::new();
        state1.store("a", CaptureValue::new(0, 1));
        state1.store("b", CaptureValue::new(1, 1));

        let mut state2 = CaptureState::new();
        state2.store("b", CaptureValue::new(10, 2)); // Overwrite
        state2.store("c", CaptureValue::new(2, 1));

        state1.merge(&state2);

        assert_eq!(state1.len(), 3);
        assert_eq!(state1.get("b").unwrap().span().map(|s| s.0), Some(10)); // Overwritten
        assert!(state1.contains("c"));
    }

    #[test]
    fn test_checked_scope_limit_is_atomic_and_reusable() {
        let mut state = CaptureState::new();
        for depth in 0..MAX_SCOPE_DEPTH {
            assert_eq!(state.depth(), depth);
            state.try_push_scope().unwrap();
        }
        state.store("retained", CaptureValue::new(0, 1));
        assert!(matches!(
            state.try_push_scope(),
            Err(ParseError::RecursionLimitExceeded {
                depth: MAX_SCOPE_DEPTH,
                max_depth: MAX_SCOPE_DEPTH
            })
        ));
        assert_eq!(state.depth(), MAX_SCOPE_DEPTH);
        assert!(state.contains("retained"));
        state.pop_scope();
        assert!(!state.contains("retained"));
        state.try_push_scope().unwrap();
        assert_eq!(state.depth(), MAX_SCOPE_DEPTH);
    }

    #[test]
    #[should_panic(expected = "exceeds maximum")]
    fn test_max_scope_depth() {
        let mut state = CaptureState::new();

        for _ in 0..MAX_SCOPE_DEPTH {
            state.push_scope();
        }

        // This should panic
        state.push_scope();
    }

    #[test]
    fn test_thread_local_captures() {
        let mut state = CaptureState::new();
        state.store("test", CaptureValue::new(0, 5));

        {
            let _guard = set_current_captures(state);

            // Can access via current_capture
            let value = current_capture("test");
            assert!(value.is_some());
            assert_eq!(value.unwrap().span().map(|s| s.1), Some(5));

            // Can clone the whole state
            let cloned = current_captures();
            assert!(cloned.is_some());
        }

        // After guard dropped, no captures
        assert!(current_capture("test").is_none());
    }
}
