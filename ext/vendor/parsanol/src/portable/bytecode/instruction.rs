//! Instruction set for the bytecode VM
//!
//! This module defines the instruction set for the PEG bytecode VM.
//! The design is inspired by LPeg's instruction set, adapted for Rust
//! and parsanol's grammar representation.
//!
//! # Instruction Categories
//!
//! ## Matching Instructions
//! - `Any`: Match any n characters
//! - `Char`: Match a single byte
//! - `CharSet`: Match a character from a set
//! - `String`: Match a literal string
//! - `Regex`: Match a regex pattern
//!
//! ## Test Instructions (test + conditional jump)
//! - `TestChar`: Test character, jump on failure
//! - `TestSet`: Test set, jump on failure
//! - `TestAny`: Test any, jump on failure
//!
//! ## Control Flow
//! - `Jump`: Unconditional jump
//! - `Call`: Call a rule (push return address)
//! - `Return`: Return from rule
//! - `End`: Successful completion
//!
//! ## Backtracking
//! - `Choice`: Push backtrack point
//! - `Commit`: Pop and continue
//! - `PartialCommit`: Update position and loop
//! - `BackCommit`: Backtrack and jump
//! - `Fail`: Backtrack
//! - `FailTwice`: Backtrack and pop again
//!
//! ## Captures
//! - `OpenCapture`: Start capture
//! - `CloseCapture`: End capture
//! - `FullCapture`: Single-instruction capture
//!
//! ## Predicates
//! - `PredChoice`: Choice for lookahead
//!
//! ## Advanced
//! - `Behind`: Move position backward
//! - `NoOp`: No operation

use crate::portable::grammar::LookSpec;
use std::fmt;

/// Opcode enum representing all VM instructions
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
#[repr(u8)]
pub enum Opcode {
    // ============================================================================
    // Matching Instructions
    // ============================================================================
    /// Match any n characters
    ///
    /// Fails if there are fewer than n characters remaining.
    /// `Any { n }` matches exactly n characters.
    Any = 0,

    /// Match a single byte
    ///
    /// Fails if the current byte doesn't match.
    /// `Char { byte }` matches the specified byte.
    Char = 1,

    /// Match a character from a set
    ///
    /// Fails if the current byte is not in the set.
    /// `CharSet { set_idx }` uses the set at index set_idx.
    CharSet = 2,

    /// Match a literal string
    ///
    /// Fails if the string doesn't match at the current position.
    /// `String { str_idx }` uses the string at index str_idx.
    String = 3,

    /// Match a regex pattern
    ///
    /// Fails if the regex doesn't match at the current position.
    /// `Regex { regex_idx }` uses the regex at index regex_idx.
    Regex = 4,

    // ============================================================================
    // Test Instructions (test + conditional jump)
    // ============================================================================
    /// Test character and jump on failure
    ///
    /// If the current character matches, consume it and continue.
    /// Otherwise, jump to the offset.
    TestChar = 5,

    /// Test set and jump on failure
    ///
    /// If the current character is in the set, consume it and continue.
    /// Otherwise, jump to the offset.
    TestSet = 6,

    /// Test any and jump on failure
    ///
    /// If there are at least n characters, consume n and continue.
    /// Otherwise, jump to the offset.
    TestAny = 7,

    // ============================================================================
    // Control Flow
    // ============================================================================
    /// Unconditional jump
    ///
    /// Jump to the instruction at the given offset.
    Jump = 8,

    /// Call a rule
    ///
    /// Push a return frame and jump to the rule's entry point.
    Call = 9,

    /// Return from a rule
    ///
    /// Pop a return frame and jump to the return address.
    Return = 10,

    /// Successful completion
    ///
    /// The parse has succeeded. Return the current result.
    End = 11,

    // ============================================================================
    // Backtracking
    // ============================================================================
    /// Push a backtrack point
    ///
    /// Creates a choice point with an alternative address.
    /// If subsequent parsing fails, the VM will jump to the alternative.
    Choice = 12,

    /// Commit to a choice
    ///
    /// Pop the backtrack point and continue.
    /// The alternative is no longer needed.
    Commit = 13,

    /// Partial commit for loops
    ///
    /// Keep the backtrack point but update the position.
    /// Used for greedy repetition.
    PartialCommit = 14,

    /// Backtrack and jump
    ///
    /// Used for predicate success in negative lookahead.
    BackCommit = 15,

    /// Backtrack
    ///
    /// Fail and try the next alternative.
    Fail = 16,

    /// Backtrack and pop again
    ///
    /// Fail, pop backtrack point, and fail again.
    FailTwice = 17,

    // ============================================================================
    // Captures
    // ============================================================================
    /// Start a capture
    ///
    /// Marks the beginning of a capture region.
    OpenCapture = 18,

    /// End a capture
    ///
    /// Marks the end of a capture region and creates the capture.
    CloseCapture = 19,

    /// Full capture in one instruction
    ///
    /// Optimization for fixed-length captures.
    FullCapture = 20,

    // ============================================================================
    // Predicates
    // ============================================================================
    /// Choice for lookahead predicates
    ///
    /// Special choice that tracks predicate state.
    PredChoice = 21,

    // ============================================================================
    // Advanced
    // ============================================================================
    /// Move position backward
    ///
    /// Used for lookbehind. Moves the position back n characters.
    Behind = 22,

    /// No operation
    ///
    /// Placeholder, removed during optimization.
    NoOp = 23,

    /// Throw an error with a label
    ///
    /// Used for labeled error handling.
    Throw = 24,

    /// Throw with recovery
    ///
    /// Throw an error and attempt recovery.
    ThrowRec = 25,

    /// Span instruction for Set*
    ///
    /// Optimized instruction for matching zero or more characters from a set.
    Span = 26,

    /// Custom atom instruction
    ///
    /// Calls a registered custom atom at runtime.
    Custom = 27,

    // ============================================================================
    // Scope Management
    // ============================================================================
    /// Push a new capture scope
    ///
    /// Creates an isolated capture scope.
    PushScope = 28,

    /// Pop a capture scope
    ///
    /// Discards all captures made since matching PushScope.
    PopScope = 29,

    // ============================================================================
    // Dynamic Atoms
    // ============================================================================
    /// Invoke a dynamic callback
    ///
    /// Calls a registered dynamic callback to determine which atom to parse.
    InvokeDynamic = 30,

    /// Push nil (tree-walker value model)
    ToNil = 31,

    /// Build a sequence envelope
    BuildSeq = 32,

    /// Open a repetition register
    RepOpen = 33,

    /// Count a repetition iteration
    RepCount = 34,

    /// Build a repetition envelope
    BuildRep = 35,

    /// Build a Named hash
    BuildHash = 36,

    /// Mark a capture start
    CapMark = 37,

    /// Record a capture
    RecordCapture = 38,

    /// End a scope
    ScopeEnd = 39,

    /// Push nil (non-consuming)
    PushNil = 40,

    /// Dispatch on lead byte
    ByteDispatch = 41,

    /// Scan a maximal run of characters from a codepoint-range class
    ///
    /// The bulk-run instruction for repetition bodies that are a
    /// single codepoint class or a choice of them (multi-byte ranges
    /// included — exact per-char decode + range check, per-char span
    /// values so the tree is byte-identical to the choice loop it
    /// replaces).
    ScanClass = 42,

    /// Scan a maximal run of the quoted-string idiom
    ///
    /// `*(!delim terminal)` bodies: per-iteration values are the
    /// body sequence's tagged `[Nil, terminal-span]` array, exactly
    /// like the choice loop it replaces.
    ScanUntil = 43,

    /// Run a provable rule's DFA table (rs#574 slice B)
    DfaRun = 44,

    /// Consume one whole-string span (the string-scan shape, option A)
    StringSpan = 45,

    /// Run a rule graph's LR(1) table (rs#574 Phase 2, option B)
    LrRun = 46,

    /// PARG word-boundary predicate (`\b` / `\B`, parsanol-ruby#642)
    WordBoundary = 47,

    /// Lookbehind behind-window test (the VM parity of the walker's
    /// `Atom::Lookbehind`, parsanol-ruby#642)
    Lookbehind = 48,

    /// Lazy repetition frame init (parsanol-ruby#641)
    LazyRepInit = 49,
    /// Lazy repetition minimal-first choice head
    LazyRepChoice = 50,
    /// Count one lazy repetition body value into the frame
    LazyRepCount = 51,
    /// Build the lazy repetition envelope (frame stays alive)
    LazyRepExit = 52,
    /// Open a lazy sequence epoch (cleanup marker)
    LazyEpochBegin = 53,
    /// Close a lazy sequence epoch (drop frames up to the marker)
    LazyEpochEnd = 54,
}

/// Capture kind for capture instructions
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, serde::Serialize, serde::Deserialize)]
#[repr(u8)]
pub enum CaptureKind {
    /// Simple capture - capture the matched text
    Simple = 0,

    /// Position capture - capture the current position
    Position = 1,

    /// Constant capture - capture a constant value
    Constant = 2,

    /// Named capture - capture with a name
    Named = 3,

    /// Group capture - group multiple captures
    Group = 4,

    /// Range capture - capture start and end positions
    Range = 5,

    /// Action capture - call a runtime function
    Action = 6,
}

/// A single VM instruction
///
/// Instructions are designed to be compact (typically 8-16 bytes) and
/// efficiently dispatchable. The VM uses a tagged union representation
/// for different instruction variants.
#[derive(Debug, Clone, PartialEq, serde::Serialize, serde::Deserialize)]
pub enum Instruction {
    // ============================================================================
    // Matching Instructions
    // ============================================================================
    /// Match any n characters
    Any {
        /// Number of characters to match
        n: u32,
    },

    /// Match a single byte
    Char {
        /// The byte to match
        byte: u8,
    },

    /// Match a character from a set
    CharSet {
        /// Index into the program's character set table
        set_idx: u32,
    },

    /// Match a literal string
    String {
        /// Index into the program's string table
        str_idx: u32,
        /// Length of the string (for quick check)
        len: u32,
    },

    /// Match a regex pattern
    Regex {
        /// Index into the program's regex table
        regex_idx: u32,
    },

    // ============================================================================
    // Test Instructions
    // ============================================================================
    /// Test character and jump on failure
    TestChar {
        /// The byte to test
        byte: u8,
        /// Jump offset if test fails
        offset: i32,
    },

    /// Test set and jump on failure
    TestSet {
        /// Index into the character set table
        set_idx: u32,
        /// Jump offset if test fails
        offset: i32,
    },

    /// Test any and jump on failure
    TestAny {
        /// Number of characters to test
        n: u32,
        /// Jump offset if test fails
        offset: i32,
    },

    // ============================================================================
    // Control Flow
    // ============================================================================
    /// Unconditional jump
    Jump {
        /// Jump offset (relative to next instruction)
        offset: i32,
    },

    /// Call a rule
    Call {
        /// Jump offset to rule entry
        offset: i32,
    },

    /// Return from a rule
    Return,

    /// Successful completion
    End,

    // ============================================================================
    // Backtracking
    // ============================================================================
    /// Push a backtrack point
    Choice {
        /// Jump offset to alternative
        offset: i32,
    },

    /// Commit to a choice
    Commit {
        /// Jump offset after commit (usually 0)
        offset: i32,
    },

    /// Partial commit for loops
    PartialCommit {
        /// Jump offset to loop start
        offset: i32,
    },

    /// Backtrack and jump
    BackCommit {
        /// Jump offset after backtrack
        offset: i32,
    },

    /// Backtrack
    Fail,

    /// Backtrack and pop again
    FailTwice,

    // ============================================================================
    // Captures
    // ============================================================================
    /// Start a capture
    OpenCapture {
        /// Kind of capture
        kind: CaptureKind,
        /// Index into the key table (for named captures)
        key_idx: u32,
    },

    /// End a capture
    CloseCapture {
        /// Kind of capture
        kind: CaptureKind,
        /// Index into the key table (for named captures)
        key_idx: u32,
    },

    /// Full capture in one instruction
    FullCapture {
        /// Kind of capture
        kind: CaptureKind,
        /// Index into the key table
        key_idx: u32,
    },

    // ============================================================================
    // Predicates
    // ============================================================================
    /// Choice for lookahead predicates
    PredChoice {
        /// Jump offset to alternative
        offset: i32,
    },

    // ============================================================================
    // Advanced
    // ============================================================================
    /// Move position backward
    Behind {
        /// Number of characters to move back
        n: u32,
    },

    /// No operation
    NoOp,

    /// Throw an error with a label
    Throw {
        /// Index into the label table
        label_idx: u32,
    },

    /// Throw with recovery
    ThrowRec {
        /// Index into the label table
        label_idx: u32,
        /// Jump offset to recovery rule
        recovery_offset: i32,
    },

    /// Span instruction for Set*
    Span {
        /// Index into the character set table
        set_idx: u32,
    },

    /// Run a provable rule's DFA table (rs#574 slice B): walk bytes
    /// through the dense table, succeed at the last accept state (the
    /// greedy longest match is exact for the provable family — the
    /// loop-exit disjointness makes first == longest), fail when no
    /// accept state was reached.
    DfaRun {
        /// Index into the DFA table. The routed repetition-loop
        /// tables carry their iteration-accept states and routed min
        /// in the program's parallel registry, so this variant stays
        /// at its published shape.
        table_idx: u32,
    },

    /// Scan a maximal codepoint-class run (exact ranges; per-char
    /// span values keep the tree identical to the per-char choice
    /// loop it replaces)
    ScanClass {
        /// Index into the char-range table
        ranges_idx: u32,
    },

    /// Scan a maximal `*(!delim terminal)` run (per-iteration values =
    /// the tagged `[Nil, span]` sequence, matching the choice loop)
    ScanUntil {
        /// Index into the neg-scan spec table
        spec_idx: u32,
        /// The repetition's max (u32::MAX = unbounded)
        max: u32,
    },

    /// Custom atom invocation
    ///
    /// Invokes a custom atom registered via `register_custom_atom()`.
    /// The custom atom's `parse()` method is called at runtime.
    Custom {
        /// The custom atom ID (registered via `register_custom_atom()`)
        id: u64,
    },

    // ============================================================================
    // Scope Management
    // ============================================================================
    /// Push a new capture scope
    ///
    /// Creates an isolated capture scope. Captures made after this instruction
    /// will be discarded when PopScope is executed.
    PushScope,

    /// Pop a capture scope
    ///
    /// Discards all captures made since the matching PushScope.
    PopScope,

    // ============================================================================
    // Dynamic Atoms
    // ============================================================================
    /// Invoke a dynamic callback
    ///
    /// Calls the registered dynamic callback to determine which atom to parse.
    /// The callback receives the current parsing context (input, position, captures).
    ///
    /// If the callback returns Some(atom), parsing continues with that atom.
    /// If the callback returns None, the parse fails (backtracks).
    InvokeDynamic {
        /// The dynamic callback ID (registered via `register_dynamic_callback()`)
        callback_id: u64,
    },

    // ============================================================================
    // Tree-walker value model
    // ============================================================================
    // These instructions reproduce the packrat tree-walker's raw AST shape
    // (tagged sequence/repetition envelopes, deferred captures, Named hashes)
    // so the VM's output is byte-identical to the reference implementation.
    // ============================================================================
    /// Push a literal nil (Ignore, Cut, lookahead results)
    ToNil,

    /// Pop n values and push a `[:sequence, v1..vn]` envelope
    BuildSeq {
        /// Number of child values
        n: u32,
    },

    /// Open a repetition register (counts iterations, anchors BuildRep)
    RepOpen,

    /// Count one completed repetition iteration into the top register
    RepCount,

    /// Pop the top register and that many values; push the tagged
    /// repetition envelope. A Maybe tag with exactly one value flattens
    /// to that value, matching the tree-walker.
    BuildRep {
        /// Which envelope tag to apply
        maybe: bool,
    },

    /// Pop one value and push `{name: value}`
    BuildHash {
        /// Index into the program's string table (the rule name)
        name_idx: u32,
    },

    /// Mark the start of a capture region (records the position)
    CapMark,

    /// Record a capture (name, start, length) from the CapMark frame;
    /// the body's value passes through unchanged
    RecordCapture {
        /// Index into the program's string table (the capture name)
        name_idx: u32,
    },

    /// End a scope: discard captures recorded since the CapMark frame
    ScopeEnd,

    /// Push nil without consuming a value (lookahead and cut results)
    PushNil,

    /// Dispatch on the lead byte to an alternative branch.
    /// The table maps each byte to a relative offset (-1: no branch can
    /// start with it, fail). Emitted only for alternatives whose
    /// branches have provably disjoint, non-nullable first sets.
    ByteDispatch {
        /// Index into the program's dispatch table pool
        table_idx: u32,
    },

    /// Consume one whole-string span (rs#574 option A): the
    /// quote-delimited rule body `quote *( interior ) quote` in ONE
    /// instruction — the escape-aware kernel scans to the closing
    /// quote and pushes a single span value covering it, quotes
    /// included. The per-char iteration spans leave the wire (the
    /// trees move; the corpus re-bakes).
    ///
    /// Declared LAST: the enum carries implicit discriminants, and a
    /// mid-enum insertion shifts every later variant's numeric value
    /// (the `as isize` surface) — the release-plz 2.0.0 lesson.
    StringSpan {
        /// Index into the string-span spec table
        spec_idx: u32,
    },

    /// Parse a whole rule graph through its LR(1) table (rs#574
    /// Phase 2, option B): ONE instruction consumes the rule's input
    /// and pushes ONE value (the rule's tree). Declared LAST: the
    /// enum carries implicit discriminants — the release-plz lesson.
    LrRun {
        /// Index into the program's LR-table registry
        table_idx: u32,
    },

    /// PARG word-boundary predicate (`\b` / `\B`, parsanol-ruby#642):
    /// zero-width; succeeds with nil when the documented boundary
    /// holds (or is absent, for `positive: false`). Declared LAST: the
    /// enum carries implicit discriminants — the release-plz lesson.
    WordBoundary {
        /// True for `\b` (boundary must hold), false for `\B`
        positive: bool,
    },

    /// Behind-window test (the VM parity of `Atom::Lookbehind`):
    /// zero-width; succeeds with nil when the look spec matches (or
    /// does not, for `positive: false`) the text ending at the
    /// position. Declared LAST: the enum carries implicit
    /// discriminants — the release-plz lesson.
    Lookbehind {
        /// The behind-window test
        look: LookSpec,
        /// Positive (assert) or negative (refute) lookbehind
        positive: bool,
    },

    /// Lazy repetition frame init (parsanol-ruby#641): pushes a frame
    /// holding the iteration values and bounds.
    LazyRepInit {
        /// Maximum iterations (None = unlimited)
        max: Option<usize>,
        /// Minimum iterations (zero-width guard)
        min: usize,
    },

    /// Lazy repetition loop head: pushes a Choice frame to the body
    /// block unless the frame is maxed or blocked by a zero-width
    /// iteration; falls through to the exit build.
    LazyRepChoice {
        /// Jump offset to the body block
        offset: i32,
    },

    /// Pop the body's value into the top lazy frame; zero-width
    /// iterations block further expansion.
    LazyRepCount,

    /// Build the tagged repetition envelope from the top lazy frame
    /// (the frame stays alive for backtracking expansion).
    LazyRepExit {
        /// Maybe-tag result shape
        maybe: bool,
        /// Check full consumption at exit (last sequence element)
        check_full: bool,
    },

    /// Open a lazy sequence epoch (cleanup marker on the backtrack
    /// stack).
    LazyEpochBegin,

    /// Close the lazy sequence epoch: drop frames up to the marker and
    /// truncate the lazy-frame stack.
    LazyEpochEnd,
}

impl Instruction {
    /// Get the opcode for this instruction
    #[inline]
    pub fn opcode(&self) -> Opcode {
        match self {
            Instruction::Any { .. } => Opcode::Any,
            Instruction::Char { .. } => Opcode::Char,
            Instruction::CharSet { .. } => Opcode::CharSet,
            Instruction::String { .. } => Opcode::String,
            Instruction::Regex { .. } => Opcode::Regex,
            Instruction::TestChar { .. } => Opcode::TestChar,
            Instruction::TestSet { .. } => Opcode::TestSet,
            Instruction::TestAny { .. } => Opcode::TestAny,
            Instruction::Jump { .. } => Opcode::Jump,
            Instruction::Call { .. } => Opcode::Call,
            Instruction::Return => Opcode::Return,
            Instruction::End => Opcode::End,
            Instruction::Choice { .. } => Opcode::Choice,
            Instruction::Commit { .. } => Opcode::Commit,
            Instruction::PartialCommit { .. } => Opcode::PartialCommit,
            Instruction::BackCommit { .. } => Opcode::BackCommit,
            Instruction::Fail => Opcode::Fail,
            Instruction::FailTwice => Opcode::FailTwice,
            Instruction::OpenCapture { .. } => Opcode::OpenCapture,
            Instruction::CloseCapture { .. } => Opcode::CloseCapture,
            Instruction::FullCapture { .. } => Opcode::FullCapture,
            Instruction::PredChoice { .. } => Opcode::PredChoice,
            Instruction::Behind { .. } => Opcode::Behind,
            Instruction::NoOp => Opcode::NoOp,
            Instruction::Throw { .. } => Opcode::Throw,
            Instruction::ThrowRec { .. } => Opcode::ThrowRec,
            Instruction::Span { .. } => Opcode::Span,
            Instruction::DfaRun { .. } => Opcode::DfaRun,
            Instruction::ScanClass { .. } => Opcode::ScanClass,
            Instruction::ScanUntil { .. } => Opcode::ScanUntil,
            Instruction::StringSpan { .. } => Opcode::StringSpan,
            Instruction::LrRun { .. } => Opcode::LrRun,
            Instruction::WordBoundary { .. } => Opcode::WordBoundary,
            Instruction::Lookbehind { .. } => Opcode::Lookbehind,
            Instruction::Custom { .. } => Opcode::Custom,
            Instruction::PushScope => Opcode::PushScope,
            Instruction::PopScope => Opcode::PopScope,
            Instruction::InvokeDynamic { .. } => Opcode::InvokeDynamic,
            Instruction::ToNil => Opcode::ToNil,
            Instruction::BuildSeq { .. } => Opcode::BuildSeq,
            Instruction::RepOpen => Opcode::RepOpen,
            Instruction::RepCount => Opcode::RepCount,
            Instruction::BuildRep { .. } => Opcode::BuildRep,
            Instruction::BuildHash { .. } => Opcode::BuildHash,
            Instruction::CapMark => Opcode::CapMark,
            Instruction::RecordCapture { .. } => Opcode::RecordCapture,
            Instruction::ScopeEnd => Opcode::ScopeEnd,
            Instruction::PushNil => Opcode::PushNil,
            Instruction::ByteDispatch { .. } => Opcode::ByteDispatch,
            Instruction::LazyRepInit { .. } => Opcode::LazyRepInit,
            Instruction::LazyRepChoice { .. } => Opcode::LazyRepChoice,
            Instruction::LazyRepCount => Opcode::LazyRepCount,
            Instruction::LazyRepExit { .. } => Opcode::LazyRepExit,
            Instruction::LazyEpochBegin => Opcode::LazyEpochBegin,
            Instruction::LazyEpochEnd => Opcode::LazyEpochEnd,
        }
    }

    /// Check if this instruction can fail (requires backtracking support)
    #[inline]
    pub fn can_fail(&self) -> bool {
        matches!(
            self,
            Instruction::Any { .. }
                | Instruction::Char { .. }
                | Instruction::CharSet { .. }
                | Instruction::String { .. }
                | Instruction::Regex { .. }
                | Instruction::TestChar { .. }
                | Instruction::TestSet { .. }
                | Instruction::TestAny { .. }
                | Instruction::Fail
                | Instruction::FailTwice
                | Instruction::StringSpan { .. }
                | Instruction::LrRun { .. }
                | Instruction::WordBoundary { .. }
                | Instruction::Lookbehind { .. }
                | Instruction::Throw { .. }
                | Instruction::ThrowRec { .. }
        )
    }

    /// Check if this instruction is a jump (modifies IP)
    #[inline]
    pub fn is_jump(&self) -> bool {
        matches!(
            self,
            Instruction::Jump { .. }
                | Instruction::Call { .. }
                | Instruction::TestChar { .. }
                | Instruction::TestSet { .. }
                | Instruction::TestAny { .. }
        )
    }

    /// Get the jump offset if this instruction has one
    #[inline]
    pub fn jump_offset(&self) -> Option<i32> {
        match self {
            Instruction::Jump { offset }
            | Instruction::Call { offset }
            | Instruction::TestChar { offset, .. }
            | Instruction::TestSet { offset, .. }
            | Instruction::TestAny { offset, .. }
            | Instruction::Choice { offset }
            | Instruction::Commit { offset }
            | Instruction::PartialCommit { offset }
            | Instruction::BackCommit { offset }
            | Instruction::PredChoice { offset }
            | Instruction::LazyRepChoice { offset }
            | Instruction::ThrowRec {
                recovery_offset: offset,
                ..
            } => Some(*offset),
            _ => None,
        }
    }

    /// Create an Any instruction
    #[inline]
    pub fn any(n: u32) -> Self {
        Instruction::Any { n }
    }

    /// Create a Char instruction
    #[inline]
    pub fn char(byte: u8) -> Self {
        Instruction::Char { byte }
    }

    /// Create a CharSet instruction
    #[inline]
    pub fn charset(set_idx: u32) -> Self {
        Instruction::CharSet { set_idx }
    }

    /// Create a String instruction
    #[inline]
    pub fn string(str_idx: u32, len: u32) -> Self {
        Instruction::String { str_idx, len }
    }

    /// Create a Regex instruction
    #[inline]
    pub fn regex(regex_idx: u32) -> Self {
        Instruction::Regex { regex_idx }
    }

    /// Create a Jump instruction
    #[inline]
    pub fn jump(offset: i32) -> Self {
        Instruction::Jump { offset }
    }

    /// Create a Call instruction
    #[inline]
    pub fn call(offset: i32) -> Self {
        Instruction::Call { offset }
    }

    /// Create a Return instruction
    #[inline]
    pub fn ret() -> Self {
        Instruction::Return
    }

    /// Create an End instruction
    #[inline]
    pub fn end() -> Self {
        Instruction::End
    }

    /// Create a ToNil instruction
    #[inline]
    pub fn to_nil() -> Self {
        Instruction::ToNil
    }

    /// Create a BuildSeq instruction
    #[inline]
    pub fn build_seq(n: u32) -> Self {
        Instruction::BuildSeq { n }
    }

    /// Create a RepOpen instruction
    #[inline]
    pub fn rep_open() -> Self {
        Instruction::RepOpen
    }

    /// Create a RepCount instruction
    #[inline]
    pub fn rep_count() -> Self {
        Instruction::RepCount
    }

    /// Create a BuildRep instruction
    #[inline]
    pub fn build_rep(maybe: bool) -> Self {
        Instruction::BuildRep { maybe }
    }

    /// Create a BuildHash instruction
    #[inline]
    pub fn build_hash(name_idx: u32) -> Self {
        Instruction::BuildHash { name_idx }
    }

    /// Create a CapMark instruction
    #[inline]
    pub fn cap_mark() -> Self {
        Instruction::CapMark
    }

    /// Create a RecordCapture instruction
    #[inline]
    pub fn record_capture(name_idx: u32) -> Self {
        Instruction::RecordCapture { name_idx }
    }

    /// Create a ScopeEnd instruction
    #[inline]
    pub fn scope_end() -> Self {
        Instruction::ScopeEnd
    }

    /// Create a PushNil instruction
    #[inline]
    pub fn push_nil() -> Self {
        Instruction::PushNil
    }

    /// Create a ByteDispatch instruction
    #[inline]
    pub fn byte_dispatch(table_idx: u32) -> Self {
        Instruction::ByteDispatch { table_idx }
    }

    /// Create a Choice instruction
    #[inline]
    pub fn choice(offset: i32) -> Self {
        Instruction::Choice { offset }
    }

    /// Create a Commit instruction
    #[inline]
    pub fn commit(offset: i32) -> Self {
        Instruction::Commit { offset }
    }

    /// Create a PartialCommit instruction
    #[inline]
    pub fn partial_commit(offset: i32) -> Self {
        Instruction::PartialCommit { offset }
    }

    /// Create a BackCommit instruction
    #[inline]
    pub fn back_commit(offset: i32) -> Self {
        Instruction::BackCommit { offset }
    }

    /// Create a PredChoice instruction (for lookahead predicates)
    #[inline]
    pub fn pred_choice(offset: i32) -> Self {
        Instruction::PredChoice { offset }
    }

    /// Create a Fail instruction
    #[inline]
    pub fn fail() -> Self {
        Instruction::Fail
    }

    /// Create a FailTwice instruction
    #[inline]
    pub fn fail_twice() -> Self {
        Instruction::FailTwice
    }

    /// Create an OpenCapture instruction
    #[inline]
    pub fn open_capture(kind: CaptureKind, key_idx: u32) -> Self {
        Instruction::OpenCapture { kind, key_idx }
    }

    /// Create a CloseCapture instruction
    #[inline]
    pub fn close_capture(kind: CaptureKind, key_idx: u32) -> Self {
        Instruction::CloseCapture { kind, key_idx }
    }

    /// Create a FullCapture instruction
    #[inline]
    pub fn full_capture(kind: CaptureKind, key_idx: u32) -> Self {
        Instruction::FullCapture { kind, key_idx }
    }

    /// Create a Span instruction
    #[inline]
    pub fn span(set_idx: u32) -> Self {
        Instruction::Span { set_idx }
    }

    /// Create a DfaRun instruction
    #[inline]
    pub fn dfa_run(table_idx: u32) -> Self {
        Instruction::DfaRun { table_idx }
    }

    /// Create a ScanClass instruction
    #[inline]
    pub fn scan_class(ranges_idx: u32) -> Self {
        Instruction::ScanClass { ranges_idx }
    }

    /// Create a ScanUntil instruction
    #[inline]
    pub fn scan_until(spec_idx: u32, max: u32) -> Self {
        Instruction::ScanUntil { spec_idx, max }
    }

    /// Create a StringSpan instruction
    #[inline]
    pub fn string_span(spec_idx: u32) -> Self {
        Instruction::StringSpan { spec_idx }
    }

    /// Create an LrRun instruction
    #[inline]
    pub fn lr_run(table_idx: u32) -> Self {
        Instruction::LrRun { table_idx }
    }

    /// Create a WordBoundary instruction
    #[inline]
    pub fn word_boundary(positive: bool) -> Self {
        Instruction::WordBoundary { positive }
    }

    /// Create a Lookbehind instruction
    #[inline]
    pub fn lookbehind(look: LookSpec, positive: bool) -> Self {
        Instruction::Lookbehind { look, positive }
    }

    /// Create a LazyRepInit instruction
    #[inline]
    pub fn lazy_rep_init(max: Option<usize>, min: usize) -> Self {
        Instruction::LazyRepInit { max, min }
    }

    /// Create a LazyRepChoice instruction
    #[inline]
    pub fn lazy_rep_choice(offset: i32) -> Self {
        Instruction::LazyRepChoice { offset }
    }

    /// Create a LazyRepCount instruction
    #[inline]
    pub fn lazy_rep_count() -> Self {
        Instruction::LazyRepCount
    }

    /// Create a LazyRepExit instruction
    #[inline]
    pub fn lazy_rep_exit(maybe: bool, check_full: bool) -> Self {
        Instruction::LazyRepExit { maybe, check_full }
    }

    /// Create a LazyEpochBegin instruction
    #[inline]
    pub fn lazy_epoch_begin() -> Self {
        Instruction::LazyEpochBegin
    }

    /// Create a LazyEpochEnd instruction
    #[inline]
    pub fn lazy_epoch_end() -> Self {
        Instruction::LazyEpochEnd
    }

    /// Create a Custom instruction
    #[inline]
    pub fn custom(id: u64) -> Self {
        Instruction::Custom { id }
    }

    /// Create a Behind instruction
    #[inline]
    pub fn behind(n: u32) -> Self {
        Instruction::Behind { n }
    }

    /// Create a NoOp instruction
    #[inline]
    pub fn noop() -> Self {
        Instruction::NoOp
    }
}

impl fmt::Display for Instruction {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Instruction::Any { n } => write!(f, "Any {}", n),
            Instruction::DfaRun { table_idx } => {
                write!(f, "DfaRun {table_idx}")
            }
            Instruction::StringSpan { spec_idx } => {
                write!(f, "StringSpan [{spec_idx}]")
            }
            Instruction::LrRun { table_idx } => {
                write!(f, "LrRun [{table_idx}]")
            }
            Instruction::Char { byte } => {
                let c = *byte as char;
                if c.is_ascii_graphic() {
                    write!(f, "Char '{}'", c)
                } else {
                    write!(f, "Char 0x{:02x}", byte)
                }
            }
            Instruction::CharSet { set_idx } => write!(f, "CharSet [{}]", set_idx),
            Instruction::String { str_idx, len } => write!(f, "String [{}] (len={})", str_idx, len),
            Instruction::Regex { regex_idx } => write!(f, "Regex [{}]", regex_idx),
            Instruction::TestChar { byte, offset } => {
                let c = *byte as char;
                if c.is_ascii_graphic() {
                    write!(f, "TestChar '{}' -> +{}", c, offset)
                } else {
                    write!(f, "TestChar 0x{:02x} -> +{}", byte, offset)
                }
            }
            Instruction::TestSet { set_idx, offset } => {
                write!(f, "TestSet [{}] -> +{}", set_idx, offset)
            }
            Instruction::TestAny { n, offset } => write!(f, "TestAny {} -> +{}", n, offset),
            Instruction::Jump { offset } => write!(f, "Jump -> +{}", offset),
            Instruction::Call { offset } => write!(f, "Call -> +{}", offset),
            Instruction::Return => write!(f, "Return"),
            Instruction::End => write!(f, "End"),
            Instruction::Choice { offset } => write!(f, "Choice -> +{}", offset),
            Instruction::Commit { offset } => write!(f, "Commit +{}", offset),
            Instruction::PartialCommit { offset } => write!(f, "PartialCommit -> +{}", offset),
            Instruction::BackCommit { offset } => write!(f, "BackCommit -> +{}", offset),
            Instruction::Fail => write!(f, "Fail"),
            Instruction::FailTwice => write!(f, "FailTwice"),
            Instruction::OpenCapture { kind, key_idx } => {
                write!(f, "OpenCapture {:?} [{}]", kind, key_idx)
            }
            Instruction::CloseCapture { kind, key_idx } => {
                write!(f, "CloseCapture {:?} [{}]", kind, key_idx)
            }
            Instruction::FullCapture { kind, key_idx } => {
                write!(f, "FullCapture {:?} [{}]", kind, key_idx)
            }
            Instruction::PredChoice { offset } => write!(f, "PredChoice -> +{}", offset),
            Instruction::Behind { n } => write!(f, "Behind {}", n),
            Instruction::NoOp => write!(f, "NoOp"),
            Instruction::Throw { label_idx } => write!(f, "Throw [{}]", label_idx),
            Instruction::ThrowRec {
                label_idx,
                recovery_offset,
            } => write!(f, "ThrowRec [{}] -> +{}", label_idx, recovery_offset),
            Instruction::Span { set_idx } => write!(f, "Span [{}]", set_idx),
            Instruction::ScanClass { ranges_idx } => write!(f, "ScanClass [{}]", ranges_idx),
            Instruction::ScanUntil { spec_idx, max } => {
                write!(f, "ScanUntil [{}] max={}", spec_idx, max)
            }
            Instruction::Custom { id } => write!(f, "Custom #{}", id),
            Instruction::PushScope => write!(f, "PushScope"),
            Instruction::PopScope => write!(f, "PopScope"),
            Instruction::InvokeDynamic { callback_id } => {
                write!(f, "InvokeDynamic #{}", callback_id)
            }
            Instruction::ToNil => write!(f, "ToNil"),
            Instruction::BuildSeq { n } => write!(f, "BuildSeq {}", n),
            Instruction::RepOpen => write!(f, "RepOpen"),
            Instruction::RepCount => write!(f, "RepCount"),
            Instruction::BuildRep { maybe } => write!(
                f,
                "BuildRep {}",
                if *maybe { ":maybe" } else { ":repetition" }
            ),
            Instruction::BuildHash { name_idx } => write!(f, "BuildHash [{}]", name_idx),
            Instruction::CapMark => write!(f, "CapMark"),
            Instruction::RecordCapture { name_idx } => write!(f, "RecordCapture [{}]", name_idx),
            Instruction::ScopeEnd => write!(f, "ScopeEnd"),
            Instruction::PushNil => write!(f, "PushNil"),
            Instruction::ByteDispatch { table_idx } => write!(f, "ByteDispatch [{}]", table_idx),
            Instruction::WordBoundary { positive } => {
                write!(f, "WordBoundary {}", if *positive { "\\b" } else { "\\B" })
            }
            Instruction::Lookbehind { look, positive } => {
                write!(f, "Lookbehind {:?} +{}", look, positive)
            }

            Instruction::LazyRepInit { max, min } => {
                write!(f, "LazyRepInit min={} max={:?}", min, max)
            }
            Instruction::LazyRepChoice { offset } => write!(f, "LazyRepChoice -> +{}", offset),
            Instruction::LazyRepCount => write!(f, "LazyRepCount"),
            Instruction::LazyRepExit { maybe, check_full } => write!(
                f,
                "LazyRepExit {} check_full={}",
                if *maybe { ":maybe" } else { ":repetition" },
                check_full
            ),
            Instruction::LazyEpochBegin => write!(f, "LazyEpochBegin"),
            Instruction::LazyEpochEnd => write!(f, "LazyEpochEnd"),
        }
    }
}

impl fmt::Display for CaptureKind {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            CaptureKind::Simple => write!(f, "simple"),
            CaptureKind::Position => write!(f, "position"),
            CaptureKind::Constant => write!(f, "constant"),
            CaptureKind::Named => write!(f, "named"),
            CaptureKind::Group => write!(f, "group"),
            CaptureKind::Range => write!(f, "range"),
            CaptureKind::Action => write!(f, "action"),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_instruction_opcode() {
        assert_eq!(Instruction::any(1).opcode(), Opcode::Any);
        assert_eq!(Instruction::char(b'a').opcode(), Opcode::Char);
        assert_eq!(Instruction::jump(10).opcode(), Opcode::Jump);
        assert_eq!(Instruction::ret().opcode(), Opcode::Return);
        assert_eq!(Instruction::end().opcode(), Opcode::End);
        assert_eq!(Instruction::fail().opcode(), Opcode::Fail);
    }

    #[test]
    fn test_instruction_can_fail() {
        assert!(Instruction::any(1).can_fail());
        assert!(Instruction::char(b'a').can_fail());
        assert!(Instruction::fail().can_fail());
        assert!(!Instruction::end().can_fail());
        assert!(!Instruction::jump(10).can_fail());
    }

    #[test]
    fn test_instruction_is_jump() {
        assert!(Instruction::jump(10).is_jump());
        assert!(Instruction::call(5).is_jump());
        assert!(!Instruction::end().is_jump());
        assert!(!Instruction::fail().is_jump());
    }

    #[test]
    fn test_jump_offset() {
        assert_eq!(Instruction::jump(10).jump_offset(), Some(10));
        assert_eq!(Instruction::call(5).jump_offset(), Some(5));
        assert_eq!(Instruction::choice(20).jump_offset(), Some(20));
        assert_eq!(Instruction::end().jump_offset(), None);
        assert_eq!(Instruction::fail().jump_offset(), None);
    }

    #[test]
    fn test_instruction_display() {
        assert_eq!(Instruction::any(3).to_string(), "Any 3");
        assert_eq!(Instruction::char(b'a').to_string(), "Char 'a'");
        assert_eq!(Instruction::jump(10).to_string(), "Jump -> +10");
        assert_eq!(Instruction::ret().to_string(), "Return");
        assert_eq!(Instruction::end().to_string(), "End");
        assert_eq!(Instruction::fail().to_string(), "Fail");
    }

    #[test]
    fn test_capture_kind_display() {
        assert_eq!(CaptureKind::Simple.to_string(), "simple");
        assert_eq!(CaptureKind::Named.to_string(), "named");
        assert_eq!(CaptureKind::Position.to_string(), "position");
    }
}
