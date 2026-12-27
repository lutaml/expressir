//! The PARG compiler (rs#298 slice 4a): document → portable atom
//! stream, mirroring the Ruby compiler's `build_atom` for the
//! structural core. The parity contract is the CONFORMANCE CORPUS
//! itself — every artifact is a Ruby-compiled envelope, so the test
//! compiles the `.parg` source and diffs the atom stream and root.
//!
//! Slice-4b scope (skipped by the parity test, listed there): trivia
//! injection (the skip declaration), left-recursion tier rewriting,
//! use-import merging, and table expressions.

use super::parser::{Document, Node, StateDeclarations};
use crate::portable::grammar::{Atom, Grammar, LookSpec, RepetitionTag, StateConditionArm};
use std::collections::{BTreeMap, BTreeSet};

/// The Ruby compiler's builtin class table (ABNF core rules), mirrored
/// verbatim — a builtin reference compiles to its class pattern unless
/// the grammar defines its own rule of the same name. `pub(crate)`: the
/// normative text export (#902) resolves the same builtins by name.
pub(crate) fn builtin_ranges(name: &str) -> Option<Vec<(u32, u32)>> {
    let ranges = match name {
        "DIGIT" => vec![(0x30, 0x39)],
        "ALPHA" => vec![(0x41, 0x5A), (0x61, 0x7A)],
        "ALNUM" => vec![(0x30, 0x39), (0x41, 0x5A), (0x61, 0x7A)],
        "WORD" => vec![(0x30, 0x39), (0x41, 0x5A), (0x5F, 0x5F), (0x61, 0x7A)],
        "HEXDIG" => vec![(0x30, 0x39), (0x41, 0x46), (0x61, 0x66)],
        "ANY" => vec![(0x00, 0x10FFFF)],
        "BIT" => vec![(0x30, 0x31)],
        "CHAR" => vec![(0x01, 0x7F)],
        "CR" => vec![(0x0D, 0x0D)],
        "CTL" => vec![(0x00, 0x1F), (0x7F, 0x7F)],
        "DQUOTE" => vec![(0x22, 0x22)],
        "HTAB" => vec![(0x09, 0x09)],
        "LF" => vec![(0x0A, 0x0A)],
        "OCTET" => vec![(0x00, 0xFF)],
        "SP" => vec![(0x20, 0x20)],
        "VCHAR" => vec![(0x21, 0x7E)],
        "WSP" => vec![(0x20, 0x20), (0x09, 0x09)],
        _ => return None,
    };
    Some(ranges)
}

/// The PARG shorthand Unicode class patterns (parsanol-ruby#642) —
/// the same strings the Ruby compiler emits, and the same set the
/// engine's word-boundary predicate tests.
fn shorthand_pattern(letter: &str) -> Option<&'static str> {
    Some(match letter {
        "w" => crate::portable::char_class::PARG_WORD_CLASS,
        "W" => crate::portable::char_class::PARG_NON_WORD_CLASS,
        "d" => crate::portable::char_class::PARG_DIGIT_CLASS,
        "D" => crate::portable::char_class::PARG_NON_DIGIT_CLASS,
        "s" => crate::portable::char_class::PARG_SPACE_CLASS,
        "S" => crate::portable::char_class::PARG_NON_SPACE_CLASS,
        _ => return None,
    })
}

/// Named character classes (`%c{name}`): documented Unicode sets.
fn named_class_pattern(name: &str) -> Option<&'static str> {
    Some(match name {
        "word" => crate::portable::char_class::PARG_WORD_CLASS,
        "digit" => crate::portable::char_class::PARG_DIGIT_CLASS,
        "space" => crate::portable::char_class::PARG_SPACE_CLASS,
        "alpha" => r"[\p{Alphabetic}]",
        "alnum" => r"[\p{Alphabetic}\p{Nd}]",
        "letter" => r"[\p{L}]",
        "upper" => r"[\p{Lu}]",
        "lower" => r"[\p{Ll}]",
        "title" => r"[\p{Lt}]",
        "mark" => r"[\p{M}]",
        "number" => r"[\p{N}]",
        "punct" => r"[\p{P}]",
        "symbol" => r"[\p{S}]",
        "separator" => r"[\p{Z}]",
        "control" => r"[\p{Cc}]",
        "blank" => r"[\p{Zs}\t]",
        "xdigit" => r"[0-9A-Fa-f]",
        "ascii" => r"[\x00-\x7f]",
        "any" => r"[\x00-\u{10ffff}]",
        _ => return None,
    })
}

/// Apply the `%i` fold flag to a compiled class pattern.
fn fold_pattern(pattern: String, fold: Option<bool>) -> String {
    if fold == Some(true) {
        format!("(?i:{pattern})")
    } else {
        pattern
    }
}

/// The end-anchored regex source for a behind-guard body: literals
/// (optionally folded), classes, categories, named/shorthand classes,
/// builtin class references, and alternations/sequences of those.
fn lookbehind_source(node: &Node) -> Result<String, CompileError> {
    match node.kind.as_str() {
        "lit" => {
            let body = regexp_escape(&node.text.clone().unwrap_or_default());
            Ok(if node.fold == Some(true) {
                format!("(?i:{body})")
            } else {
                body
            })
        }
        "class" => Ok(fold_pattern(
            class_pattern(node.ranges.as_deref().unwrap_or_default()),
            node.fold,
        )),
        "category" => Ok(fold_pattern(
            format!("[\\p{{{}}}]", node.code.clone().unwrap_or_default()),
            node.fold,
        )),
        "named_class" => {
            let name = node.code.clone().unwrap_or_default();
            named_class_pattern(&name)
                .map(|pattern| fold_pattern(pattern.to_string(), node.fold))
                .ok_or_else(|| CompileError {
                    message: format!("unknown named character class %c{{{name}}}"),
                })
        }
        "shorthand" => {
            let letter = node.code.clone().unwrap_or_default();
            shorthand_pattern(&letter)
                .map(|pattern| fold_pattern(pattern.to_string(), node.fold))
                .ok_or_else(|| CompileError {
                    message: format!("unknown shorthand character class \\{letter}"),
                })
        }
        "ref" => {
            let name = node.name.clone().unwrap_or_default();
            match builtin_ranges(&name) {
                Some(ranges) => Ok(class_pattern(&ranges)),
                None => Err(CompileError {
                    message: format!(
                        "lookbehind body must be a literal or character class (got rule {name:?})"
                    ),
                }),
            }
        }
        "alt" => {
            let branches = node
                .branches
                .as_deref()
                .unwrap_or_default()
                .iter()
                .map(lookbehind_source)
                .collect::<Result<Vec<_>, _>>()?;
            Ok(format!("(?:{})", branches.join("|")))
        }
        "seq" => {
            let items = node
                .items
                .as_deref()
                .unwrap_or_default()
                .iter()
                .map(lookbehind_source)
                .collect::<Result<Vec<_>, _>>()?;
            Ok(items.join(""))
        }
        _ => Err(CompileError {
            message: "lookbehind body must be a literal or character class".to_string(),
        }),
    }
}

/// The Ruby `class_pattern`: singletons escape as one codepoint, short
/// ranges spell each codepoint, long ranges use the `-` operator.
fn class_pattern(ranges: &[(u32, u32)]) -> String {
    let mut body = String::new();
    for &(lo, hi) in ranges {
        if lo == hi {
            body.push_str(&escape_codepoint(lo));
        } else if hi - lo + 1 > 2 {
            body.push_str(&endpoint(lo));
            body.push('-');
            body.push_str(&endpoint(hi));
        } else {
            for code in lo..=hi {
                body.push_str(&escape_codepoint(code));
            }
        }
    }
    format!("[{body}]")
}

fn endpoint(code: u32) -> String {
    if code > 0xFFFF {
        format!("\\u{{{code:x}}}")
    } else if code < 0x7F {
        format!("\\x{code:02x}")
    } else {
        format!("\\u{code:04x}")
    }
}

fn escape_codepoint(code: u32) -> String {
    if code < 0x20 || code == 0x7F {
        format!("\\x{code:02x}")
    } else if code > 0xFFFF {
        format!("\\u{{{code:x}}}")
    } else if code > 0x7E {
        format!("\\u{code:04x}")
    } else if matches!(code as u8 as char, '\\' | ']' | '[' | '^' | '-') {
        format!("\\{}", code as u8 as char)
    } else {
        (code as u8 as char).to_string()
    }
}

/// A class matches only whitespace when every codepoint it admits
/// strips to empty — the same verdict `INode::Str` gets (ruby#352).
fn whitespace_class(pattern: &str) -> bool {
    // Compiled classes are the dialect `class_pattern` emits: bracket
    // bodies of literal chars, `\t\n\v\f\r`, `\xHH`, `\uHHHH` and
    // `\u{...}`, plus ranges between them. Anything else disqualifies.
    let Some(body) = pattern
        .strip_prefix('[')
        .and_then(|rest| rest.strip_suffix(']'))
    else {
        return false;
    };
    if body.is_empty() || body.starts_with('^') {
        return false;
    }
    match class_ranges(body) {
        Some(ranges) => ranges.iter().all(|&(lo, hi)| whitespace_range(lo, hi)),
        None => false,
    }
}

const WHITESPACE_CODEPOINTS: [u32; 7] = [0x00, 0x09, 0x0A, 0x0B, 0x0C, 0x0D, 0x20];

fn whitespace_range(lo: u32, hi: u32) -> bool {
    if lo > hi {
        return false;
    }
    let union = WHITESPACE_CODEPOINTS
        .iter()
        .filter(|&&code| code >= lo && code <= hi)
        .count();
    union == (hi - lo + 1) as usize
}

fn class_ranges(body: &str) -> Option<Vec<(u32, u32)>> {
    let chars: Vec<char> = body.chars().collect();
    let mut slots: Vec<(u32, u32)> = Vec::new();
    let mut pending_range = false;
    let mut index = 0usize;
    while index < chars.len() {
        if chars[index] == '-' && !pending_range && !slots.is_empty() {
            pending_range = true;
            index += 1;
            continue;
        }
        let (code, next) = class_token(&chars, index)?;
        if pending_range {
            let previous = slots.pop()?;
            slots.push((previous.0.min(code), previous.1.max(code)));
            pending_range = false;
        } else {
            slots.push((code, code));
        }
        index = next;
    }
    if pending_range {
        return None;
    }
    Some(slots)
}

fn class_token(chars: &[char], index: usize) -> Option<(u32, usize)> {
    let ch = *chars.get(index)?;
    if ch != '\\' {
        return Some((ch as u32, index + 1));
    }
    let escaped = *chars.get(index + 1)?;
    match escaped {
        'x' => hex_token(chars, index + 2, 2),
        'u' => {
            if chars.get(index + 2) == Some(&'{') {
                let close = chars[index + 3..].iter().position(|&c| c == '}')? + index + 3;
                let hex: String = chars[index + 3..close].iter().collect();
                let code = u32::from_str_radix(&hex, 16).ok()?;
                Some((code, close + 1))
            } else {
                hex_token(chars, index + 2, 4)
            }
        }
        't' => Some((0x09, index + 2)),
        'n' => Some((0x0A, index + 2)),
        'v' => Some((0x0B, index + 2)),
        'f' => Some((0x0C, index + 2)),
        'r' => Some((0x0D, index + 2)),
        other => Some((other as u32, index + 2)),
    }
}

fn hex_token(chars: &[char], start: usize, length: usize) -> Option<(u32, usize)> {
    if start + length > chars.len() {
        return None;
    }
    let hex: String = chars[start..start + length].iter().collect();
    if !hex.chars().all(|c| c.is_ascii_hexdigit()) {
        return None;
    }
    Some((u32::from_str_radix(&hex, 16).ok()?, start + length))
}

/// Ruby's `Regexp.escape` for the `(?i:…)` fold form.
fn regexp_escape(text: &str) -> String {
    let mut out = String::new();
    for ch in text.chars() {
        if matches!(
            ch,
            '.' | '*'
                | '?'
                | '+'
                | '^'
                | '$'
                | '|'
                | '('
                | ')'
                | '['
                | ']'
                | '{'
                | '}'
                | '\\'
                | '-'
                | '#'
        ) {
            out.push('\\');
        }
        out.push(ch);
    }
    out
}

/// The intermediate atom tree: built from the document, rewritten by
/// the trivia-injection pass, then flattened to indices. The split
/// mirrors the Ruby compiler (build_atom → inject_skip_trivia → the
/// serializer walk), whose index assignment is the parity wire.
#[derive(Clone)]
enum INode {
    Str(String),
    Re(String),
    Seq(Vec<INode>),
    Alt(Vec<INode>),
    Rep {
        child: Box<INode>,
        min: u32,
        max: Option<u32>,
        /// `opt` spelling: the wire tag is `Maybe`, plain repetitions
        /// carry `Repetition`.
        maybe: bool,
        /// Lazy (minimal) repetition (parsanol-ruby#641): compiles to the
        /// wire `LazyRepetition` variant.
        lazy: bool,
    },
    Lookahead {
        child: Box<INode>,
        positive: bool,
    },
    Lookbehind {
        look: LookSpec,
        positive: bool,
    },
    /// PARG word-boundary predicate (`\b` / `\B`, parsanol-ruby#642):
    /// zero-width, yields nil on success.
    WordBoundary {
        positive: bool,
    },
    Named {
        name: String,
        child: Box<INode>,
    },
    /// A rule reference. The flatten emits the pre-order Entity slot
    /// and resolves the target's subtree after it (forward target).
    Entity {
        rule: String,
    },
    /// The injected skip wrapper. Identity-marked: sequences never
    /// inject before it and the injection pass never descends into
    /// it. Flattens to `Trivia`, or `TriviaCapture` when the skip
    /// declaration carries a capture suffix.
    SkipWrap(Box<INode>),
    /// A scoped state block (`state { expr }`) — flattens to Scope.
    Scope(Box<INode>),
    /// State writes/reads (#644); map keys ride `key`, inline
    /// expressions ride `child`.
    StateSet {
        slot: String,
        key: Option<String>,
        value: Option<String>,
        child: Option<Box<INode>>,
    },
    StatePush {
        slot: String,
        value: Option<String>,
        child: Option<Box<INode>>,
    },
    StatePop {
        slot: String,
    },
    StatePeek {
        slot: String,
    },
    StateShift {
        slot: String,
    },
    StateInc {
        slot: String,
    },
    StateDec {
        slot: String,
    },
    StateCount {
        slot: String,
        value: i64,
    },
    StateCopy {
        src: String,
        dst: String,
    },
    StateEq {
        slot: String,
        key: Option<String>,
        value: String,
    },
    StateMatch {
        slot: String,
        key: Option<String>,
    },
    /// State switch (#644): literal-only scalar switches flatten to the
    /// historical StateSwitch; condition arms / map keys flatten to
    /// StateSwitchCond.
    StateSwitch {
        slot: String,
        key: Option<String>,
        arms: Vec<INodeStateArm>,
        default: Option<String>,
        cond: bool,
    },
}

/// One ordered state switch arm in the intermediate tree (#644).
#[derive(Clone)]
struct INodeStateArm {
    op: String,
    operand: INodeOperand,
    rule: String,
}

/// The condition operand of a state switch arm.
#[derive(Clone)]
enum INodeOperand {
    Text(String),
    Int(i64),
    Slot(String),
}

impl INode {
    /// The VM's atom-level nullability (vm.rb `nullable?`): the
    /// skip-declaration guard uses it verbatim.
    fn nullable(&self) -> bool {
        match self {
            INode::Str(text) => text.is_empty(),
            INode::Re(_) | INode::Lookbehind { .. } => false,
            INode::WordBoundary { .. } => true,
            INode::Seq(items) => items.iter().all(INode::nullable),
            INode::Alt(branches) => branches.iter().any(INode::nullable),
            INode::Rep { min, .. } => *min == 0,
            INode::Lookahead { .. } => true,
            INode::Named { child, .. } => child.nullable(),
            INode::Entity { .. } | INode::SkipWrap(_) => false,
            INode::Scope(child) => child.nullable(),
            INode::StateSet { value, child, .. } | INode::StatePush { value, child, .. } => {
                if value.is_some() {
                    true
                } else {
                    child.is_none()
                }
            }
            INode::StateInc { .. } | INode::StateDec { .. } => true,
            INode::StatePop { .. }
            | INode::StatePeek { .. }
            | INode::StateShift { .. }
            | INode::StateCount { .. }
            | INode::StateCopy { .. }
            | INode::StateEq { .. }
            | INode::StateMatch { .. }
            | INode::StateSwitch { .. } => false,
        }
    }
}

/// The left-recursion rewrite's reserved tier prefix (the Ruby
/// compiler's LEFT_RECURSION_PREFIX).
const LEFT_RECURSION_PREFIX: &str = "__left_";

/// A compilation failure: the Ruby compiler's CompileError tone.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CompileError {
    /// The human message.
    pub message: String,
}

impl std::fmt::Display for CompileError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "{}", self.message)
    }
}

impl std::error::Error for CompileError {}

/// The embedded table manifest: table name → rows (objects keyed by
/// column). The artifact carries it so no engine touches the
/// filesystem.
pub type Tables = BTreeMap<String, Vec<BTreeMap<String, String>>>;

/// The prepared compiler: expanded rules, lint findings, and the
/// memoized rule trees behind the envelope assembly.
pub struct Compiler<'a> {
    document: &'a Document,
    tables: &'a Tables,
    /// Owned rule copy: the left-recursion rewrite appends tier rules
    /// (the Ruby compiler mutates its document in place).
    rules: Vec<(String, Node)>,
    atomic_rules: Vec<String>,
    /// Rule name → injected tree (the Ruby atom_for cache).
    trees: BTreeMap<String, INode>,
    building: Vec<String>,
    /// Rule name → emitted body atom index (the Ruby serializer's
    /// object memo: a COMPLETED body is shared; a body still being
    /// serialized is duplicated, exactly like the Ruby).
    rule_indices: BTreeMap<String, usize>,
    /// Emitted body atom index → owning rule name (rs#1010): one entry
    /// per rule reference target, including recursive duplicates. Feeds
    /// the parser's `rule_path` tracking.
    rule_name_targets: BTreeMap<usize, String>,
    /// (owner rule, node's structural path inside that body) → emitted
    /// atom. The Ruby serializer memoizes every atom object, so a
    /// completed subtree is shared while a subtree still on the
    /// serialization stack is emitted again; a body's structure is
    /// fixed, so the path stands in for the object identity the Ruby
    /// uses (rs#334: this is what lets a mutually recursive grammar
    /// terminate byte-identically).
    atom_ids: BTreeMap<(String, Vec<u32>), usize>,
    /// Re-entrant wire copies of the same compiler rule/path identity.
    atom_aliases: Vec<(usize, usize)>,
    /// Only empty-stack nullable queries are context-independent. Bounded by
    /// the rule count; recursive cycle-guard behavior remains unchanged.
    nullable_roots: std::sync::Mutex<BTreeMap<String, bool>>,
    nullable_contexts: std::sync::Mutex<BTreeMap<(String, Vec<String>), bool>>,
    nullable_recursive: std::sync::OnceLock<std::collections::BTreeSet<String>>,
    skip_wrap: Option<INode>,
    /// The memoized wrapper's emitted index: the Ruby wire serializes
    /// the (single, shared) skip wrapper object once — every
    /// injection site points at the same Trivia index.
    skip_wrap_index: Option<usize>,
    order_warnings: Vec<String>,
    modern: bool,
    /// `glue` declared names (parsanol-ruby#364): references to them
    /// never wrap, and their own bodies compile unwrapped.
    glue_rules: Vec<String>,
    /// The rules a text capture transitively spans (ruby#400) —
    /// memoized on first use, after the document is final.
    capture_reachable: Option<std::collections::BTreeSet<String>>,
    skip_exempt: Vec<String>,
    skip_markers: Vec<(String, String)>,
    /// Declared state slots/defaults (#644).
    state_decls: StateDeclarations,
    /// Whether any built rule node carried a state atom (the envelope's
    /// `dynamic` flag; mirrors the Ruby compiler's @dynamic).
    saw_state: bool,
    atoms: Vec<Atom>,
}

impl<'a> Compiler<'a> {
    fn new_mode(
        document: &'a Document,
        tables: &'a Tables,
        atomic_rules: &[String],
        mode: Option<&str>,
        glue_rules: &[String],
        diagnostics: bool,
    ) -> Result<Self, CompileError> {
        Self::new_mode_state(
            document,
            tables,
            atomic_rules,
            mode,
            glue_rules,
            &StateDeclarations::default(),
            diagnostics,
        )
    }

    #[allow(clippy::too_many_arguments)]
    fn new_mode_state(
        document: &'a Document,
        tables: &'a Tables,
        atomic_rules: &[String],
        mode: Option<&str>,
        glue_rules: &[String],
        state_decls: &StateDeclarations,
        diagnostics: bool,
    ) -> Result<Self, CompileError> {
        // Edition 2 is the only edition: the modern wrap is
        // unconditional, and a legacy mode spelling is rejected.
        match mode {
            None | Some("v2") => {}
            Some(other) => {
                return Err(CompileError {
                    message: format!(
                        "edition {other:?} is not supported -- edition 1 was removed; \
                         write edition \"v2\" (named trees + spans)"
                    ),
                });
            }
        }
        let mut compiler = Compiler {
            document,
            tables,
            rules: document.rules.clone(),
            atomic_rules: atomic_rules.to_vec(),
            trees: BTreeMap::new(),
            building: Vec::new(),
            rule_indices: BTreeMap::new(),
            rule_name_targets: BTreeMap::new(),
            atom_ids: BTreeMap::new(),
            atom_aliases: Vec::new(),
            nullable_roots: std::sync::Mutex::new(BTreeMap::new()),
            nullable_contexts: std::sync::Mutex::new(BTreeMap::new()),
            nullable_recursive: std::sync::OnceLock::new(),
            skip_wrap: None,
            skip_wrap_index: None,
            order_warnings: Vec::new(),
            modern: true,
            glue_rules: glue_rules.to_vec(),
            capture_reachable: None,
            skip_exempt: Vec::new(),
            skip_markers: Vec::new(),
            state_decls: state_decls.clone(),
            saw_state: false,
            atoms: Vec::new(),
        };
        compiler.expand_left_recursion()?;
        compiler.validate_state_program()?;
        compiler.skip_exempt = compiler.collect_skip_exempt();
        compiler.skip_markers = compiler.collect_skip_markers();
        // The Ruby compile warms every rule (build errors surface even
        // for entry-unreachable rules), then rejects on lint errors.
        let names: Vec<String> = compiler.rules.iter().map(|(n, _)| n.clone()).collect();
        for name in &names {
            compiler.rule_tree(name)?;
        }
        if diagnostics {
            let errors = compiler.alternatives_errors();
            if !errors.is_empty() {
                return Err(CompileError {
                    message: errors.join("\n"),
                });
            }
            compiler.order_warnings = compiler.alternatives_order_warnings();
        }
        Ok(compiler)
    }

    /// Compile-time validation of the state machine program against
    /// the declared slots (#644): undeclared slots, wrong-type
    /// operations, copy kind mismatches, unreachable switch arms and
    /// condition operand kind mismatches.
    fn validate_state_program(&self) -> Result<(), CompileError> {
        let rule_names: BTreeSet<String> = self.rules.iter().map(|(n, _)| n.clone()).collect();
        let mut validator = StateValidator {
            kinds: &self.state_decls.kinds,
            states: &self.state_decls.states,
            rules: &rule_names,
            errors: Vec::new(),
        };
        for (rule, node) in &self.rules {
            validator.walk(rule, node);
        }
        if validator.errors.is_empty() {
            Ok(())
        } else {
            Err(CompileError {
                message: validator.errors.join("\n"),
            })
        }
    }

    /// The envelope-carried order-dependence findings, in lint order.
    pub fn order_warnings(&self) -> &[String] {
        &self.order_warnings
    }

    /// Whether the compiled document is a dynamic artifact (state
    /// atoms or declared state defaults; the envelope's `dynamic` flag).
    pub fn is_dynamic(&self) -> bool {
        self.saw_state || !self.state_decls.defaults.is_empty()
    }

    /// Whether the grammar declared any state slots/defaults.
    pub fn state_decls(&self) -> &StateDeclarations {
        &self.state_decls
    }

    /// One entry's portable grammar: the tree, flattened fresh (the
    /// Ruby portable_json). When the grammar declares state-slot
    /// defaults, the root is wrapped in a StateSeed atom that installs
    /// them before the entry root runs (mirroring the Ruby compiler's
    /// entry_root_atom).
    pub fn compile_entry_grammar(&mut self, rule: &str) -> Result<Grammar, CompileError> {
        let tree = self.rule_tree(rule)?;
        if self.state_decls.defaults.is_empty() {
            return self.flatten(&tree, rule);
        }
        self.atoms.clear();
        self.rule_indices.clear();
        self.atom_ids.clear();
        self.atom_aliases.clear();
        self.skip_wrap_index = None;
        let mut path = Vec::new();
        let child = self.walk(&tree, rule, &mut path)?;
        let root = self.push(Atom::StateSeed {
            defaults: self.state_decls.defaults.clone(),
            atom: child,
        });
        Ok(Grammar {
            atoms: std::mem::take(&mut self.atoms),
            root,
            no_cache: Vec::new(),
        })
    }

    /// A resync pattern as its own mini-grammar: raw match, no trivia
    /// injection (the pattern delimits junk, it is not syntax).
    pub fn compile_resync_grammar(&mut self, pattern: &Node) -> Result<Grammar, CompileError> {
        let tree = self.build(pattern)?;
        // A resync pattern is not a rule; the owner is only the entity
        // memo's namespace, and resync patterns carry no references.
        self.flatten(&tree, "@resync")
    }

    /// The rule's atom tree: built once, wrapped with trivia injection
    /// and the entry boundary (the Ruby atom_for).
    fn rule_tree(&mut self, name: &str) -> Result<INode, CompileError> {
        if let Some(tree) = self.trees.get(name) {
            return Ok(tree.clone());
        }
        let Some((_, node)) = self.rules.iter().find(|(n, _)| n == name) else {
            return Err(CompileError {
                message: format!("unknown rule {name:?}"),
            });
        };
        let node = node.clone();
        if self.building.iter().any(|n| n == name) {
            return Err(CompileError {
                message: format!("left recursion detected: {name:?}"),
            });
        }
        self.building.push(name.to_string());
        let tree = self.build(&node)?;
        self.building.pop();

        let atomic = self.atomic_rules.iter().any(|n| n == name);
        let skip_active = self.document.skip_declaration.is_some();
        let exempt = self.skip_exempt.iter().any(|n| n == name);
        let tree = if skip_active && !exempt && !atomic {
            let tree = self.inject(tree)?;
            if self.document.entries.iter().any(|(_, rule)| rule == name) {
                let skip = self.skip_maybe()?;
                INode::Seq(vec![skip.clone(), tree, skip])
            } else {
                tree
            }
        } else {
            tree
        };
        // Modern mode (ruby#304) wraps LAST — the guide's spec table:
        // trivia atoms are in place first, so the pass sees the final
        // tree. Mirrors the Ruby compiler's atom_for order. The
        // unwrapped tree inserts BEFORE the wrap: the wrap's capture
        // probes resolve rule references, and a mutual-reference
        // grammar must hit the cache, not rebuild.
        self.trees.insert(name.to_string(), tree.clone());
        // A glue rule's own body compiles unwrapped (parsanol-ruby#364):
        // the declaration means the tree never sees this subtree named,
        // inside or out. A capture-reachable rule's body compiles
        // unwrapped too (ruby#400): the capture spans it, so its value
        // must equal the edition-1 shape.
        let tree = if self.modern && !self.glue_rule(name) && !self.captured_reachable(name) {
            self.wrap_uncaptured(tree)?
        } else {
            tree
        };
        self.trees.insert(name.to_string(), tree.clone());
        Ok(tree)
    }

    /// The `glue` declaration's verdict (parsanol-ruby#364):
    /// references to declared glue rules never wrap — the trivia
    /// exemption's "glue never becomes a capture", author-declared
    /// for rules that eat more than whitespace.
    fn glue_rule(&self, name: &str) -> bool {
        self.glue_rules.iter().any(|declared| declared == name)
    }

    /// The rules a text capture transitively spans (ruby#400): a
    /// capture on a reference captures the referenced rule's whole
    /// match, so every rule under a capture atom — the direct
    /// reference and everything its body transitively references —
    /// compiles unwrapped. Edition 2's Named leaves then attach only
    /// to non-captured structure, and a capture's value equals its
    /// edition-1 value (`{num: "123"}`, never a leaf array).
    fn captured_reachable(&mut self, name: &str) -> bool {
        if self.capture_reachable.is_none() {
            let mut seeds = Vec::new();
            for (_, node) in &self.rules {
                Self::collect_refs_under_captures(node, &mut seeds, false);
            }
            let mut reachable = std::collections::BTreeSet::new();
            while let Some(rule) = seeds.pop() {
                if !reachable.insert(rule.clone()) {
                    continue;
                }
                if let Some((_, node)) = self.rules.iter().find(|(n, _)| n == &rule) {
                    Self::collect_all_refs(node, &mut seeds);
                }
            }
            self.capture_reachable = Some(reachable);
        }
        self.capture_reachable
            .as_ref()
            .expect("computed above")
            .contains(name)
    }

    fn collect_refs_under_captures(node: &Node, out: &mut Vec<String>, in_capture: bool) {
        match node.kind.as_str() {
            "ref" => {
                // Only refs inside a captured span are reachable
                // (ruby#400): a bare sibling of a capture keeps its
                // Named leaf.
                if in_capture {
                    if let Some(name) = &node.name {
                        out.push(name.clone());
                    }
                }
            }
            "cap" => {
                // The capture switches the context: everything under it
                // is inside the captured span.
                if let Some(child) = &node.child {
                    Self::collect_refs_under_captures(child, out, true);
                }
            }
            "pred" => {
                if let Some(child) = &node.child {
                    Self::collect_refs_under_captures(child, out, in_capture);
                }
            }
            "seq" => {
                if let Some(items) = &node.items {
                    for child in items {
                        Self::collect_refs_under_captures(child, out, in_capture);
                    }
                }
            }
            "alt" => {
                if let Some(branches) = &node.branches {
                    for child in branches {
                        Self::collect_refs_under_captures(child, out, in_capture);
                    }
                }
            }
            "rep" | "opt" | "lazy_rep" | "lazy_opt" => {
                if let Some(child) = &node.child {
                    Self::collect_refs_under_captures(child, out, in_capture);
                }
            }
            _ => {}
        }
    }

    fn collect_all_refs(node: &Node, out: &mut Vec<String>) {
        match node.kind.as_str() {
            "ref" => {
                if let Some(name) = &node.name {
                    out.push(name.clone());
                }
            }
            "cap" | "pred" => {
                if let Some(child) = &node.child {
                    Self::collect_all_refs(child, out);
                }
            }
            "seq" => {
                if let Some(items) = &node.items {
                    for child in items {
                        Self::collect_all_refs(child, out);
                    }
                }
            }
            "alt" => {
                if let Some(branches) = &node.branches {
                    for child in branches {
                        Self::collect_all_refs(child, out);
                    }
                }
            }
            "rep" | "opt" | "lazy_rep" | "lazy_opt" => {
                if let Some(child) = &node.child {
                    Self::collect_all_refs(child, out);
                }
            }
            _ => {}
        }
    }

    /// Modern mode (ruby#304, the #315 spec): every rule reference
    /// whose flattening surfaces no capture is wrapped in
    /// Named(rule_name). Composites recurse; authored captures and
    /// trivia subtrees are untouched.
    fn wrap_uncaptured(&mut self, node: INode) -> Result<INode, CompileError> {
        Ok(match node {
            INode::Named { .. } => node,
            INode::Entity { rule } => {
                // A rule that can only match whitespace is glue, not a
                // semantic capture (ruby#352): wrapping it named every
                // gap in the tree and broke consumers that fold
                // captures into parameters. Conservative: the rule's
                // body is literals or whitespace-only character classes
                // (through seq/alt/rep composition) and every member
                // strips to empty.
                let mut seen = std::collections::BTreeMap::new();
                seen.insert(rule.clone(), true);
                if self.glue_rule(&rule)
                    || self.captured_reachable(&rule)
                    || self.trivia_only(&rule, &mut seen)?
                {
                    INode::Entity { rule }
                } else {
                    let produces = self.produces_capture(&INode::Entity { rule: rule.clone() })?;
                    if produces {
                        INode::Entity { rule }
                    } else {
                        INode::Named {
                            name: rule.clone(),
                            child: Box::new(INode::Entity { rule }),
                        }
                    }
                }
            }
            INode::Seq(items) => {
                let out = items
                    .into_iter()
                    .map(|child| self.wrap_uncaptured(child))
                    .collect::<Result<Vec<_>, _>>()?;
                INode::Seq(out)
            }
            INode::Alt(branches) => {
                let out = branches
                    .into_iter()
                    .map(|branch| self.wrap_uncaptured(branch))
                    .collect::<Result<Vec<_>, _>>()?;
                INode::Alt(out)
            }
            INode::Rep {
                child,
                min,
                max,
                maybe,
                lazy,
            } => INode::Rep {
                child: Box::new(self.wrap_uncaptured(*child)?),
                min,
                max,
                maybe,
                lazy,
            },
            other => other,
        })
    }

    /// Whether the named rule's body is provably whitespace-only:
    /// literals trim to empty, character classes are whitespace-only;
    /// seq/alt compose the verdict (all branches), rep descends;
    /// references resolve through the rule trees with a cycle set;
    /// anything else disqualifies.
    fn trivia_only(
        &mut self,
        name: &str,
        seen: &mut std::collections::BTreeMap<String, bool>,
    ) -> Result<bool, CompileError> {
        let tree = self.rule_tree(name)?;
        self.trivia_walk(&tree, seen)
    }

    fn trivia_walk(
        &mut self,
        node: &INode,
        seen: &mut std::collections::BTreeMap<String, bool>,
    ) -> Result<bool, CompileError> {
        Ok(match node {
            INode::Str(text) => text.trim().is_empty(),
            INode::Re(pattern) => whitespace_class(pattern),
            INode::Seq(items) | INode::Alt(items) => {
                for item in items {
                    if !self.trivia_walk(item, seen)? {
                        return Ok(false);
                    }
                }
                true
            }
            INode::Rep { child, .. } => self.trivia_walk(child, seen)?,
            INode::Entity { rule } => {
                if seen.contains_key(rule) {
                    return Ok(false);
                }
                seen.insert(rule.clone(), true);
                self.trivia_only(rule, seen)?
            }
            _ => false,
        })
    }

    /// Whether the tree surfaces any Named capture: a wrapped entity
    /// (its rule's tree root is Named) counts; entity references
    /// resolve through their rule trees with a visited set.
    fn produces_capture(&mut self, node: &INode) -> Result<bool, CompileError> {
        let mut visited = Vec::new();
        self.produces_capture_walk(node, &mut visited)
    }

    fn produces_capture_walk(
        &mut self,
        node: &INode,
        visited: &mut Vec<String>,
    ) -> Result<bool, CompileError> {
        Ok(match node {
            INode::Named { .. } => true,
            INode::Entity { rule } => {
                if visited.contains(rule) {
                    return Ok(false);
                }
                visited.push(rule.clone());
                let tree = self.rule_tree(rule)?;
                self.produces_capture_walk(&tree, visited)?
            }
            INode::Seq(items) => {
                let mut any = false;
                for child in items {
                    if self.produces_capture_walk(child, visited)? {
                        any = true;
                        break;
                    }
                }
                any
            }
            INode::Alt(branches) => {
                let mut any = false;
                for child in branches {
                    if self.produces_capture_walk(child, visited)? {
                        any = true;
                        break;
                    }
                }
                any
            }
            INode::Rep { child, .. } => self.produces_capture_walk(child, visited)?,
            _ => false,
        })
    }

    /// The skip declaration's references, closed transitively: those
    /// rules build without injection so the skip atom never contains
    /// itself.
    fn collect_skip_exempt(&self) -> Vec<String> {
        let Some(declaration) = self.document.skip_declaration.as_deref() else {
            return Vec::new();
        };
        let mut names = Vec::new();
        collect_node_refs(declaration, &mut names);
        let mut closed: Vec<String> = Vec::new();
        while let Some(name) = names.iter().find(|n| !closed.contains(n)).cloned() {
            closed.push(name.clone());
            if let Some((_, node)) = self.rules.iter().find(|(n, _)| *n == name) {
                collect_node_refs(node, &mut names);
            }
        }
        closed
    }

    /// parsanol-ruby#152: the skip declaration's transitively
    /// referenced rules whose leading literal is a non-whitespace
    /// marker — the comment shapes. Deduped by rule, ordered by first
    /// reference.
    fn collect_skip_markers(&self) -> Vec<(String, String)> {
        let Some(declaration) = self.document.skip_declaration.as_deref() else {
            return Vec::new();
        };
        let mut markers: Vec<(String, String)> = Vec::new();
        let mut seen: Vec<String> = Vec::new();
        let mut stack = vec![declaration];
        while let Some(node) = stack.pop() {
            match node.kind.as_str() {
                "ref" => {
                    let name = node.name.clone().unwrap_or_default();
                    if seen.contains(&name) {
                        continue;
                    }
                    seen.push(name.clone());
                    if let Some((_, rule)) = self.rules.iter().find(|(n, _)| *n == name) {
                        if let Some(literal) = leading_literal(rule) {
                            if !literal.trim().is_empty()
                                && !markers.iter().any(|(marker, _)| *marker == literal)
                            {
                                markers.push((literal, name.clone()));
                            }
                        }
                        stack.push(rule);
                    }
                }
                "seq" | "alt" => stack.extend(
                    node.items
                        .iter()
                        .chain(node.branches.iter())
                        .flatten()
                        .rev(),
                ),
                "rep" | "opt" | "lazy_rep" | "lazy_opt" | "cap" | "pred" => {
                    if let Some(child) = node.child.as_deref() {
                        stack.push(child);
                    }
                }
                _ => {}
            }
        }
        markers
    }

    /// The skip wrapper: an optional match of the skip rule's tree,
    /// memoized (the Ruby skip_maybe_atom). Nullability is the VM's
    /// check — a skip that can match empty loops forever.
    fn skip_maybe(&mut self) -> Result<INode, CompileError> {
        if let Some(wrap) = self.skip_wrap.as_ref() {
            return Ok(wrap.clone());
        }
        let declaration =
            self.document
                .skip_declaration
                .as_deref()
                .ok_or_else(|| CompileError {
                    message: "no skip declaration".to_string(),
                })?;
        let mut inner = self.build(declaration)?;
        while let INode::Entity { rule } = &inner {
            let rule = rule.clone();
            inner = self.rule_tree(&rule)?;
        }
        if inner.nullable() {
            return Err(CompileError {
                message: "skip rule must be non-nullable: a skip that can match \
                          empty loops forever at injection points"
                    .to_string(),
            });
        }
        let wrap = INode::SkipWrap(Box::new(INode::Rep {
            child: Box::new(inner),
            min: 0,
            max: Some(1),
            maybe: false,
            lazy: false,
        }));
        self.skip_wrap = Some(wrap.clone());
        Ok(wrap)
    }

    /// parsanol-ruby#134: an optional skip match before every terminal
    /// of every sequence, except before lookaheads (their contract is
    /// the raw next character, parsanol-ruby#192) and before other
    /// skip wrappers. Repetition bodies rewrite only when the body is
    /// a sequence containing rule references — char-scan spans stay
    /// verbatim; every other shape passes through untouched. A bare
    /// terminal as a whole rule body takes a leading skip.
    fn inject(&mut self, node: INode) -> Result<INode, CompileError> {
        Ok(match node {
            INode::SkipWrap(_)
            | INode::Lookahead { .. }
            | INode::Lookbehind { .. }
            | INode::WordBoundary { .. }
            | INode::Entity { .. } => node,
            INode::Seq(items) => {
                // parsanol-ruby#134: an optional skip before every
                // terminal of every sequence — token-internal spans are
                // protected by ATOMICITY (an atomic rule body never
                // reaches inject: the rule-level gate above), so an
                // entity guard here would wrongly leave plain token
                // sequences uninterleaved (ruby#425: ruby's wire
                // reference interleaves `"a" "b" "c"`).
                let kids = items
                    .into_iter()
                    .map(|child| self.inject(child))
                    .collect::<Result<Vec<_>, _>>()?;
                let mut out = Vec::new();
                for child in kids {
                    if !matches!(
                        child,
                        INode::SkipWrap(_)
                            | INode::Lookahead { .. }
                            | INode::Lookbehind { .. }
                            | INode::WordBoundary { .. }
                    ) {
                        out.push(self.skip_maybe()?);
                    }
                    out.push(child);
                }
                if out.len() == 1 {
                    out.pop().unwrap()
                } else {
                    INode::Seq(out)
                }
            }
            INode::Alt(branches) => {
                let out = branches
                    .into_iter()
                    .map(|branch| self.inject(branch))
                    .collect::<Result<Vec<_>, _>>()?;
                INode::Alt(out)
            }
            INode::Rep {
                child,
                min,
                max,
                maybe,
                lazy,
            } => {
                if let INode::Seq(items) = child.as_ref() {
                    if items.iter().any(|c| matches!(c, INode::Entity { .. })) {
                        let mut kids = Vec::new();
                        for item in items {
                            if matches!(item, INode::Entity { .. }) {
                                kids.push(self.skip_maybe()?);
                            }
                            kids.push(item.clone());
                        }
                        let rebuilt = if kids.len() == 1 {
                            kids.pop().unwrap()
                        } else {
                            INode::Seq(kids)
                        };
                        return Ok(INode::Rep {
                            child: Box::new(rebuilt),
                            min,
                            max,
                            maybe,
                            lazy,
                        });
                    }
                }
                INode::Rep {
                    child,
                    min,
                    max,
                    maybe,
                    lazy,
                }
            }
            INode::Named { name, child } => {
                // Ruby descends unconditionally (ruby#425): composites
                // interleave around their own children.
                INode::Named {
                    name,
                    child: Box::new(self.inject(*child)?),
                }
            }
            terminal @ (INode::Str(_) | INode::Re(_)) => {
                let skip = self.skip_maybe()?;
                INode::Seq(vec![skip, terminal])
            }
            // State atoms and state scopes pass through untouched (the
            // Ruby atom-level injection pass treats them as opaque).
            other => other,
        })
    }

    /// The Ruby build_atom: document node → intermediate tree.
    fn build(&mut self, node: &Node) -> Result<INode, CompileError> {
        match node.kind.as_str() {
            "lit" => {
                let text = node.text.clone().unwrap_or_default();
                if text.is_empty() {
                    return Err(CompileError {
                        message: "empty string literal".to_string(),
                    });
                }
                if node.fold == Some(true) {
                    Ok(INode::Re(format!("(?i:{})", regexp_escape(&text))))
                } else {
                    Ok(INode::Str(text))
                }
            }
            "class" => Ok(INode::Re(fold_pattern(
                class_pattern(node.ranges.as_deref().unwrap_or_default()),
                node.fold,
            ))),
            "category" => Ok(INode::Re(fold_pattern(
                format!("[\\p{{{}}}]", node.code.clone().unwrap_or_default()),
                node.fold,
            ))),
            "named_class" => {
                let name = node.code.clone().unwrap_or_default();
                match named_class_pattern(&name) {
                    Some(pattern) => Ok(INode::Re(fold_pattern(pattern.to_string(), node.fold))),
                    None => Err(CompileError {
                        message: format!("unknown named character class %c{{{name}}}"),
                    }),
                }
            }
            "shorthand" => {
                let letter = node.code.clone().unwrap_or_default();
                match shorthand_pattern(&letter) {
                    Some(pattern) => Ok(INode::Re(fold_pattern(pattern.to_string(), node.fold))),
                    None => Err(CompileError {
                        message: format!("unknown shorthand character class \\{letter}"),
                    }),
                }
            }
            "boundary" => Ok(INode::WordBoundary {
                positive: node.positive.unwrap_or(false),
            }),
            "seq" => {
                let items = node
                    .items
                    .as_deref()
                    .unwrap_or_default()
                    .iter()
                    .map(|child| self.build(child))
                    .collect::<Result<Vec<_>, _>>()?;
                Ok(if items.len() == 1 {
                    items.into_iter().next().unwrap()
                } else {
                    INode::Seq(items)
                })
            }
            "alt" => {
                let branches = node
                    .branches
                    .as_deref()
                    .unwrap_or_default()
                    .iter()
                    .map(|child| self.build(child))
                    .collect::<Result<Vec<_>, _>>()?;
                Ok(if branches.len() == 1 {
                    branches.into_iter().next().unwrap()
                } else {
                    INode::Alt(branches)
                })
            }
            "rep" | "lazy_rep" => {
                let child = self.build(node.child.as_deref().ok_or_else(|| CompileError {
                    message: "rep without a child".to_string(),
                })?)?;
                Ok(INode::Rep {
                    child: Box::new(child),
                    min: node.min.unwrap_or(0),
                    max: node.max,
                    maybe: false,
                    lazy: node.kind == "lazy_rep",
                })
            }
            "opt" | "lazy_opt" => {
                let child = self.build(node.child.as_deref().ok_or_else(|| CompileError {
                    message: "opt without a child".to_string(),
                })?)?;
                Ok(INode::Rep {
                    child: Box::new(child),
                    min: 0,
                    max: Some(1),
                    maybe: true,
                    lazy: node.kind == "lazy_opt",
                })
            }
            "pred" => {
                let behind = node.behind == Some(true);
                let child = node.child.as_deref().ok_or_else(|| CompileError {
                    message: "pred without a child".to_string(),
                })?;
                let positive = node.positive.unwrap_or(false);
                if !behind {
                    let inner = self.build(child)?;
                    Ok(INode::Lookahead {
                        child: Box::new(inner),
                        positive,
                    })
                } else {
                    let look = if child.kind == "lit" && child.fold != Some(true) {
                        let text = child.text.clone().unwrap_or_default();
                        LookSpec::Literal {
                            count: text.len() as u64,
                            pattern: text,
                        }
                    } else {
                        LookSpec::Regex {
                            source: lookbehind_source(child)?,
                        }
                    };
                    Ok(INode::Lookbehind { look, positive })
                }
            }
            "cap" => {
                let child = node.child.as_deref().ok_or_else(|| CompileError {
                    message: "cap without a child".to_string(),
                })?;
                // `"" as name` is the zero-width presence marker.
                if child.kind == "lit" && child.text.as_deref().map(str::is_empty) == Some(true) {
                    return Ok(INode::Named {
                        name: node.name.clone().unwrap_or_default(),
                        child: Box::new(INode::Str(String::new())),
                    });
                }
                let inner = self.build(child)?;
                Ok(INode::Named {
                    name: node.name.clone().unwrap_or_default(),
                    child: Box::new(inner),
                })
            }
            "ref" => {
                let name = node.name.clone().unwrap_or_default();
                let is_rule = self.rules.iter().any(|(n, _)| *n == name);
                if !is_rule {
                    if let Some(ranges) = builtin_ranges(&name) {
                        return Ok(INode::Re(class_pattern(&ranges)));
                    }
                    return Err(CompileError {
                        message: format!("unknown rule {name:?}"),
                    });
                }
                Ok(INode::Entity { rule: name })
            }
            "table" => {
                let table = node.table.clone().unwrap_or_default();
                let column = node.column.clone().unwrap_or_default();
                let rows = self.tables.get(&table).ok_or_else(|| CompileError {
                    message: format!("table {table:?} not found"),
                })?;
                let mut values: Vec<String> = rows
                    .iter()
                    .filter_map(|row| row.get(&column))
                    .filter(|value| !value.is_empty())
                    .cloned()
                    .collect();
                values.sort();
                values.dedup();
                values.sort_by_key(|value| std::cmp::Reverse(value.len()));
                if values.is_empty() {
                    return Err(CompileError {
                        message: format!("table {table:?} has no column {column:?}"),
                    });
                }
                Ok(INode::Alt(values.into_iter().map(INode::Str).collect()))
            }
            "state_scope" => {
                let child = node.child.as_deref().ok_or_else(|| CompileError {
                    message: "state_scope without a child".to_string(),
                })?;
                Ok(INode::Scope(Box::new(self.build(child)?)))
            }
            "set" => {
                self.saw_state = true;
                let slot = node.name.clone().unwrap_or_default();
                let child = match node.child.as_deref() {
                    Some(inner) => Some(Box::new(self.build(inner)?)),
                    None => None,
                };
                Ok(INode::StateSet {
                    slot,
                    key: node.key.clone(),
                    value: node.text.clone(),
                    child,
                })
            }
            "state_push" => {
                self.saw_state = true;
                let slot = node.name.clone().unwrap_or_default();
                let child = match node.child.as_deref() {
                    Some(inner) => Some(Box::new(self.build(inner)?)),
                    None => None,
                };
                Ok(INode::StatePush {
                    slot,
                    value: node.text.clone(),
                    child,
                })
            }
            "state_pop" | "state_peek" | "state_shift" | "state_inc" | "state_dec" => {
                self.saw_state = true;
                let slot = node.name.clone().unwrap_or_default();
                Ok(match node.kind.as_str() {
                    "state_pop" => INode::StatePop { slot },
                    "state_peek" => INode::StatePeek { slot },
                    "state_shift" => INode::StateShift { slot },
                    "state_inc" => INode::StateInc { slot },
                    _ => INode::StateDec { slot },
                })
            }
            "state_count" => {
                self.saw_state = true;
                let slot = node.name.clone().unwrap_or_default();
                let value = node.int.ok_or_else(|| CompileError {
                    message: "state_count without a value".to_string(),
                })?;
                Ok(INode::StateCount { slot, value })
            }
            "state_copy" => {
                self.saw_state = true;
                let src = node.name.clone().unwrap_or_default();
                let dst = node.dst.clone().ok_or_else(|| CompileError {
                    message: "state_copy without a destination".to_string(),
                })?;
                Ok(INode::StateCopy { src, dst })
            }
            "state_eq" => {
                self.saw_state = true;
                let slot = node.name.clone().unwrap_or_default();
                let value = node.text.clone().ok_or_else(|| CompileError {
                    message: "state_eq without a value".to_string(),
                })?;
                Ok(INode::StateEq {
                    slot,
                    key: node.key.clone(),
                    value,
                })
            }
            "state_match" => {
                self.saw_state = true;
                Ok(INode::StateMatch {
                    slot: node.name.clone().unwrap_or_default(),
                    key: node.key.clone(),
                })
            }
            "switch" => {
                self.saw_state = true;
                let slot = node.name.clone().unwrap_or_default();
                let key = node.key.clone();
                let mut cond = key.is_some();
                let mut arms = Vec::new();
                let mut default = None;
                for arm in node.arms.as_deref().unwrap_or_default() {
                    match arm.kind.as_str() {
                        "default" => default = Some(arm.rule.clone()),
                        "literal" => arms.push(INodeStateArm {
                            op: "eq".to_string(),
                            operand: INodeOperand::Text(arm.value.clone().unwrap_or_default()),
                            rule: arm.rule.clone(),
                        }),
                        "cond" => {
                            cond = true;
                            let op = arm.op.clone().unwrap_or_else(|| "eq".to_string());
                            let operand = match arm.operand.as_deref() {
                                Some("text") => {
                                    INodeOperand::Text(arm.text.clone().unwrap_or_default())
                                }
                                Some("int") => INodeOperand::Int(arm.int.unwrap_or(0)),
                                Some("slot") => {
                                    INodeOperand::Slot(arm.slot.clone().unwrap_or_default())
                                }
                                _ => {
                                    return Err(CompileError {
                                        message: "malformed switch condition arm".to_string(),
                                    })
                                }
                            };
                            arms.push(INodeStateArm {
                                op,
                                operand,
                                rule: arm.rule.clone(),
                            });
                        }
                        other => {
                            return Err(CompileError {
                                message: format!("unknown switch arm kind {other:?}"),
                            })
                        }
                    }
                }
                Ok(INode::StateSwitch {
                    slot,
                    key,
                    arms,
                    default,
                    cond,
                })
            }
            other => Err(CompileError {
                message: format!("unknown node kind {other}"),
            }),
        }
    }

    // ---- left-recursion tier rewriting (the ANTLR 4 model) ----

    fn expand_left_recursion(&mut self) -> Result<(), CompileError> {
        if self
            .rules
            .iter()
            .any(|(name, _)| name.starts_with(LEFT_RECURSION_PREFIX))
        {
            return Err(CompileError {
                message: format!(
                    "rule names beginning with {LEFT_RECURSION_PREFIX:?} are reserved \
                     for the compiler's left-recursion expansion"
                ),
            });
        }
        let names: Vec<String> = self.rules.iter().map(|(name, _)| name.clone()).collect();
        for name in names {
            let Some((_, body)) = self.rules.iter().find(|(n, _)| *n == name) else {
                continue;
            };
            let body = body.clone();
            if !self.left_recursive_body(&name, &body) {
                continue;
            }
            self.expand_left_recursive_rule(&name, &body)?;
        }
        Ok(())
    }

    fn left_recursive_body(&self, name: &str, body: &Node) -> bool {
        let branches: Vec<&Node> = match body.kind.as_str() {
            "alt" => body
                .branches
                .as_deref()
                .unwrap_or_default()
                .iter()
                .collect(),
            _ => vec![body],
        };
        branches
            .iter()
            .any(|branch| self.leftmost_refs(branch, true).contains(&name.to_string()))
    }

    fn expand_left_recursive_rule(&mut self, name: &str, body: &Node) -> Result<(), CompileError> {
        let branches: Vec<Node> = match body.kind.as_str() {
            "alt" => body.branches.as_deref().unwrap_or_default().to_vec(),
            _ => vec![body.clone()],
        };
        let mut left = Vec::new();
        let mut primary = Vec::new();
        for branch in branches {
            if self
                .leftmost_refs(&branch, true)
                .contains(&name.to_string())
            {
                left.push(branch);
            } else {
                primary.push(branch);
            }
        }
        if primary.is_empty() {
            return Err(CompileError {
                message: format!(
                    "rule {name:?} is left-recursive and has no non-recursive alternative to anchor the rewrite"
                ),
            });
        }

        let mut prev = format!("{LEFT_RECURSION_PREFIX}{name}_primary");
        let primary_body = if primary.len() == 1 {
            primary.into_iter().next().unwrap()
        } else {
            Node {
                kind: "alt".to_string(),
                branches: Some(primary),
                ..Node::default()
            }
        };
        self.set_rule(&prev, primary_body);
        for (index, branch) in left.into_iter().enumerate() {
            let tier = format!("{LEFT_RECURSION_PREFIX}{name}_{}", index + 1);
            let suffix = self.left_recursive_suffix(name, &branch)?;
            let suffix = substitute_refs(&suffix, name, &prev);
            self.set_rule(
                &tier,
                Node {
                    kind: "seq".to_string(),
                    items: Some(vec![
                        Node {
                            kind: "ref".to_string(),
                            name: Some(prev.clone()),
                            ..Node::default()
                        },
                        Node {
                            kind: "rep".to_string(),
                            child: Some(Box::new(suffix)),
                            min: Some(0),
                            max: None,
                            ..Node::default()
                        },
                    ]),
                    ..Node::default()
                },
            );
            prev = tier;
        }
        self.set_rule(
            name,
            Node {
                kind: "ref".to_string(),
                name: Some(prev),
                ..Node::default()
            },
        );
        Ok(())
    }

    fn set_rule(&mut self, name: &str, node: Node) {
        self.nullable_roots.get_mut().unwrap().clear();
        self.nullable_contexts.get_mut().unwrap().clear();
        self.nullable_recursive.take();
        if let Some(slot) = self.rules.iter_mut().find(|(n, _)| n == name) {
            slot.1 = node;
        } else {
            self.rules.push((name.to_string(), node));
        }
    }

    /// A left-recursive alternative must BEGIN with a bare reference to
    /// the rule itself; everything after it is the per-iteration
    /// suffix, which must consume input.
    fn left_recursive_suffix(&self, name: &str, branch: &Node) -> Result<Node, CompileError> {
        if branch.kind == "ref" {
            return Err(CompileError {
                message: format!(
                    "left-recursive alternative in rule {name:?} consists only of the recursive reference and would loop forever"
                ),
            });
        }
        let head_ok = branch.kind == "seq"
            && branch
                .items
                .as_deref()
                .and_then(|items| items.first())
                .is_some_and(|head| head.kind == "ref" && head.name.as_deref() == Some(name));
        if !head_ok {
            return Err(CompileError {
                message: format!(
                    "left-recursive alternative in rule {name:?} must begin with a bare reference to {name:?} (write `{name} <rest>`; captures and predicates around the leading reference are not supported)"
                ),
            });
        }
        let rest: Vec<Node> = branch
            .items
            .as_deref()
            .unwrap_or_default()
            .iter()
            .skip(1)
            .cloned()
            .collect();
        let rest_node = if rest.len() == 1 {
            rest.into_iter().next().unwrap()
        } else {
            Node {
                kind: "seq".to_string(),
                items: Some(rest),
                ..Node::default()
            }
        };
        if self.node_nullable(&rest_node) {
            return Err(CompileError {
                message: format!(
                    "left-recursive alternative in rule {name:?} can match empty after the leading reference and would loop forever at the fold"
                ),
            });
        }
        Ok(rest_node)
    }

    /// The compiler's node-level nullable? (first_set contains EPS),
    /// the leftmost walk's stopping condition.
    fn node_nullable(&self, node: &Node) -> bool {
        self.node_first_epsp(node, &mut Vec::new())
    }

    // Only nullable-dependency cycles make a result depend on the caller
    // stack. Repetition/optional and negative predicates do not inspect their
    // children in this analysis, so their syntax edges are deliberately absent.
    fn nullable_recursive_rules(&self) -> &std::collections::BTreeSet<String> {
        fn refs(node: &Node, names: &mut std::collections::BTreeSet<String>) {
            match node.kind.as_str() {
                "ref" => {
                    if let Some(name) = &node.name {
                        names.insert(name.clone());
                    }
                }
                "seq" => {
                    for child in node.items.as_deref().unwrap_or_default() {
                        refs(child, names);
                    }
                }
                "alt" => {
                    for child in node.branches.as_deref().unwrap_or_default() {
                        refs(child, names);
                    }
                }
                "cap" | "state_scope" => {
                    if let Some(child) = node.child.as_deref() {
                        refs(child, names);
                    }
                }
                "pred" if node.behind != Some(true) && node.positive.unwrap_or(false) => {
                    if let Some(child) = node.child.as_deref() {
                        refs(child, names);
                    }
                }
                _ => {}
            }
        }
        self.nullable_recursive.get_or_init(|| {
            let graph: BTreeMap<_, _> = self
                .rules
                .iter()
                .map(|(name, node)| {
                    let mut names = std::collections::BTreeSet::new();
                    refs(node, &mut names);
                    (name.clone(), names)
                })
                .collect();
            graph
                .keys()
                .filter(|root| {
                    let mut todo: Vec<_> = graph[*root].iter().cloned().collect();
                    let mut seen = std::collections::BTreeSet::new();
                    while let Some(next) = todo.pop() {
                        if &next == *root {
                            return true;
                        }
                        if seen.insert(next.clone()) {
                            if let Some(children) = graph.get(&next) {
                                todo.extend(children.iter().cloned());
                            }
                        }
                    }
                    false
                })
                .cloned()
                .collect()
        })
    }

    fn node_first_epsp(&self, node: &Node, stack: &mut Vec<String>) -> bool {
        match node.kind.as_str() {
            "lit" => node.text.as_deref().unwrap_or_default().is_empty(),
            "class" | "category" | "table" => false,
            "seq" => node
                .items
                .as_deref()
                .unwrap_or_default()
                .iter()
                .all(|child| self.node_first_epsp(child, stack)),
            "alt" => node
                .branches
                .as_deref()
                .unwrap_or_default()
                .iter()
                .any(|child| self.node_first_epsp(child, stack)),
            "rep" | "lazy_rep" => node.min.unwrap_or(0) == 0,
            "opt" | "lazy_opt" => true,
            // A positive pred can start with its body's first set; a
            // negative one constrains nothing (ANY). Behind-guards are
            // ANY either way.
            "pred" => {
                if node.behind == Some(true) {
                    false
                } else {
                    node.positive.unwrap_or(false)
                        && node
                            .child
                            .as_deref()
                            .is_some_and(|child| self.node_first_epsp(child, stack))
                }
            }
            "cap" => node
                .child
                .as_deref()
                .is_some_and(|child| self.node_first_epsp(child, stack)),
            "state_scope" => node
                .child
                .as_deref()
                .is_some_and(|child| self.node_first_epsp(child, stack)),
            "ref" => {
                let name = node.name.clone().unwrap_or_default();
                if stack.contains(&name) {
                    return true; // ANY + EPS at the cycle guard
                }
                let cacheable =
                    stack.is_empty() || !self.nullable_recursive_rules().contains(&name);
                if cacheable {
                    let cached = self.nullable_roots.lock().unwrap().get(&name).copied();
                    if let Some(nullable) = cached {
                        return nullable;
                    }
                }
                // Recursive results depend on the active caller chain. Reuse
                // only an identical context; never conflate cycle-guard results.
                let context = (!cacheable).then(|| (name.clone(), stack.clone()));
                if let Some(key) = context.as_ref() {
                    let cached = self.nullable_contexts.lock().unwrap().get(key).copied();
                    if let Some(nullable) = cached {
                        return nullable;
                    }
                }
                stack.push(name);
                let epsp = self
                    .rules
                    .iter()
                    .find(|(n, _)| *n == stack[stack.len() - 1])
                    .is_some_and(|(_, rule)| self.node_first_epsp(rule, stack));
                let name = stack.pop().unwrap();
                if cacheable {
                    self.nullable_roots.lock().unwrap().insert(name, epsp);
                } else if let Some(key) = context {
                    self.nullable_contexts.lock().unwrap().insert(key, epsp);
                }
                epsp
            }
            _ => false,
        }
    }

    /// Leftmost rule references, pre-order through nullable heads.
    /// `foldable` stops at predicates (they cannot anchor a fold).
    fn leftmost_refs(&self, node: &Node, foldable: bool) -> Vec<String> {
        let mut refs = Vec::new();
        self.leftmost_walk(node, foldable, &mut refs);
        refs.dedup();
        refs
    }

    fn leftmost_walk(&self, node: &Node, foldable: bool, refs: &mut Vec<String>) {
        match node.kind.as_str() {
            "ref" => {
                let name = node.name.clone().unwrap_or_default();
                if !refs.contains(&name) {
                    refs.push(name);
                }
            }
            "seq" => {
                for item in node.items.as_deref().unwrap_or_default() {
                    self.leftmost_walk(item, foldable, refs);
                    if !self.node_nullable(item) {
                        break;
                    }
                }
            }
            "alt" => {
                for branch in node.branches.as_deref().unwrap_or_default() {
                    self.leftmost_walk(branch, foldable, refs);
                }
            }
            "rep" | "opt" | "lazy_rep" | "lazy_opt" => {
                if let Some(child) = node.child.as_deref() {
                    self.leftmost_walk(child, foldable, refs);
                }
            }
            "pred" => {
                if !foldable {
                    if let Some(child) = node.child.as_deref() {
                        self.leftmost_walk(child, foldable, refs);
                    }
                }
            }
            "cap" | "state_scope" => {
                if let Some(child) = node.child.as_deref() {
                    self.leftmost_walk(child, foldable, refs);
                }
            }
            "set" | "state_push" => {
                if let Some(child) = node.child.as_deref() {
                    self.leftmost_walk(child, foldable, refs);
                }
            }
            _ => {}
        }
    }

    // ---- flatten ----

    /// The pre-order walk to the wire: the Entity emits at its own
    /// slot with a forward target index; the skip wrapper duplicates
    /// at every injection site (the Ruby wire duplicates it too).
    fn flatten(&mut self, tree: &INode, owner: &str) -> Result<Grammar, CompileError> {
        self.atoms.clear();
        self.rule_indices.clear();
        self.rule_name_targets.clear();
        self.atom_ids.clear();
        self.atom_aliases.clear();
        self.skip_wrap_index = None;
        let mut path = Vec::new();
        let root = self.walk(tree, owner, &mut path)?;
        if !owner.starts_with('@') {
            self.rule_name_targets
                .entry(root)
                .or_insert_with(|| owner.to_string());
        }
        Ok(Grammar {
            atoms: std::mem::take(&mut self.atoms),
            root,
            no_cache: Vec::new(),
        })
    }

    /// The rule-name table for the grammar just flattened (rs#1010):
    /// `table[atom_id] = rule name` for rule body root atoms, sized for
    /// `atom_count`. Deterministic; empty entries mean "not a rule".
    pub(crate) fn rule_name_table(&self, atom_count: usize) -> Vec<Option<String>> {
        let mut table = vec![None; atom_count];
        for (index, name) in &self.rule_name_targets {
            if *index < atom_count {
                table[*index] = Some(name.clone());
            }
        }
        table
    }

    /// Memo identities of this entry's exact source objects. Equal syntax in
    /// different rules or body positions is deliberately not an alias.
    pub(crate) fn legacy_rule_identity(&self, atom_count: usize) -> Vec<usize> {
        fn root(parent: &[usize], mut id: usize) -> usize {
            while parent[id] != id {
                id = parent[id];
            }
            id
        }
        let mut parent: Vec<_> = (0..atom_count).collect();
        for &(left, right) in &self.atom_aliases {
            let left = root(&parent, left);
            let right = root(&parent, right);
            parent[left.max(right)] = left.min(right);
        }
        (0..atom_count).map(|id| root(&parent, id)).collect()
    }

    fn push(&mut self, atom: Atom) -> usize {
        self.atoms.push(atom);
        self.atoms.len() - 1
    }

    /// Resolve a rule reference to its body atom. A body still being
    /// walked has no index yet, so re-entry emits a duplicate — the
    /// Ruby serializer's behavior for mutually recursive grammars
    /// (its object memo is filled only on completion). That is what
    /// bounds the recursion: the duplicate's already-emitted atoms
    /// hit their memo entries (rs#334).
    fn walk_rule(&mut self, rule: &str) -> Result<usize, CompileError> {
        if let Some(&index) = self.rule_indices.get(rule) {
            self.rule_name_targets
                .entry(index)
                .or_insert_with(|| rule.to_string());
            return Ok(index);
        }
        let tree = self.rule_tree(rule)?;
        let mut path = Vec::new();
        let index = self.walk(&tree, rule, &mut path)?;
        self.rule_indices.insert(rule.to_string(), index);
        self.rule_name_targets
            .entry(index)
            .or_insert_with(|| rule.to_string());
        Ok(index)
    }

    fn walk(
        &mut self,
        node: &INode,
        owner: &str,
        path: &mut Vec<u32>,
    ) -> Result<usize, CompileError> {
        let key = (owner.to_string(), path.clone());
        if let Some(&index) = self.atom_ids.get(&key) {
            return Ok(index);
        }
        let index = self.walk_new(node, owner, path, &key)?;
        if let Some(previous) = self.atom_ids.insert(key, index) {
            if previous != index {
                self.atom_aliases.push((previous, index));
            }
        }
        Ok(index)
    }

    /// Emit the node's atom. Children are keyed by their structural
    /// path inside the body, so a memo hit on one child cannot shift
    /// the identity of its later siblings (the Ruby keys on object
    /// identity, which is positional in the same way).
    fn walk_new(
        &mut self,
        node: &INode,
        owner: &str,
        path: &mut Vec<u32>,
        key: &(String, Vec<u32>),
    ) -> Result<usize, CompileError> {
        match node {
            INode::Str(text) => Ok(self.push(Atom::Str {
                pattern: text.clone(),
            })),
            INode::Re(pattern) => Ok(self.push(Atom::Re {
                pattern: pattern.clone(),
            })),
            INode::Seq(items) => self.walk_sequence(items, owner, path),
            INode::Alt(branches) => self.walk_alternative(branches, owner, path),
            INode::Rep {
                child,
                min,
                max,
                maybe,
                lazy,
            } => self.walk_repetition(child, *min, *max, *maybe, *lazy, owner, path),
            INode::Lookahead { child, positive } => {
                self.walk_lookahead(child, *positive, owner, path)
            }
            INode::Lookbehind { look, positive } => Ok(self.push(Atom::Lookbehind {
                look: look.clone(),
                positive: *positive,
            })),
            INode::WordBoundary { positive } => Ok(self.push(Atom::WordBoundary {
                positive: *positive,
            })),
            INode::Named { name, child } => self.walk_named(name, child, owner, path),
            INode::Entity { rule } => self.walk_entity(rule, key),
            INode::SkipWrap(inner) => self.walk_skip_wrap(inner, owner, path),
            INode::Scope(child) => self.walk_scope(child, owner, path),
            INode::StateSet {
                slot,
                key: map_key,
                value,
                child,
            } => self.walk_state_set(slot, map_key, value, child, owner, path),
            INode::StatePush { slot, value, child } => {
                self.walk_state_push(slot, value, child, owner, path)
            }
            INode::StatePop { slot } => Ok(self.push(Atom::StatePop { slot: slot.clone() })),
            INode::StatePeek { slot } => Ok(self.push(Atom::StatePeek { slot: slot.clone() })),
            INode::StateShift { slot } => Ok(self.push(Atom::StateShift { slot: slot.clone() })),
            INode::StateInc { slot } => Ok(self.push(Atom::StateInc { slot: slot.clone() })),
            INode::StateDec { slot } => Ok(self.push(Atom::StateDec { slot: slot.clone() })),
            INode::StateCount { slot, value } => Ok(self.push(Atom::StateCount {
                slot: slot.clone(),
                value: *value,
            })),
            INode::StateCopy { src, dst } => Ok(self.push(Atom::StateCopy {
                src: src.clone(),
                dst: dst.clone(),
            })),
            INode::StateEq {
                slot,
                key: map_key,
                value,
            } => self.walk_state_eq(slot, map_key, value),
            INode::StateMatch { slot, key: map_key } => self.walk_state_match(slot, map_key),
            INode::StateSwitch {
                slot,
                key: map_key,
                arms,
                default,
                cond,
            } => self.walk_state_switch(slot, map_key, arms, default, *cond, key),
        }
    }

    fn walk_sequence(
        &mut self,
        items: &[INode],
        owner: &str,
        path: &mut Vec<u32>,
    ) -> Result<usize, CompileError> {
        let mut indices = Vec::with_capacity(items.len());
        for (position, child) in items.iter().enumerate() {
            path.push(position as u32);
            indices.push(self.walk(child, owner, path)?);
            path.pop();
        }
        Ok(self.push(Atom::Sequence { atoms: indices }))
    }

    fn walk_alternative(
        &mut self,
        branches: &[INode],
        owner: &str,
        path: &mut Vec<u32>,
    ) -> Result<usize, CompileError> {
        let mut indices = Vec::with_capacity(branches.len());
        for (position, child) in branches.iter().enumerate() {
            path.push(position as u32);
            indices.push(self.walk(child, owner, path)?);
            path.pop();
        }
        Ok(self.push(Atom::Alternative { atoms: indices }))
    }

    #[allow(clippy::too_many_arguments)]
    fn walk_repetition(
        &mut self,
        child: &INode,
        min: u32,
        max: Option<u32>,
        maybe: bool,
        lazy: bool,
        owner: &str,
        path: &mut Vec<u32>,
    ) -> Result<usize, CompileError> {
        path.push(0);
        let child = self.walk(child, owner, path)?;
        path.pop();
        let tag = if maybe {
            RepetitionTag::Maybe
        } else {
            RepetitionTag::Repetition
        };
        if lazy {
            Ok(self.push(Atom::LazyRepetition {
                atom: child,
                min: min as usize,
                max: max.map(|value| value as usize),
                tag,
            }))
        } else {
            Ok(self.push(Atom::Repetition {
                atom: child,
                min: min as usize,
                max: max.map(|value| value as usize),
                tag,
            }))
        }
    }

    fn walk_lookahead(
        &mut self,
        child: &INode,
        positive: bool,
        owner: &str,
        path: &mut Vec<u32>,
    ) -> Result<usize, CompileError> {
        path.push(0);
        let child = self.walk(child, owner, path)?;
        path.pop();
        Ok(self.push(Atom::Lookahead {
            atom: child,
            positive,
        }))
    }

    fn walk_named(
        &mut self,
        name: &str,
        child: &INode,
        owner: &str,
        path: &mut Vec<u32>,
    ) -> Result<usize, CompileError> {
        path.push(0);
        let child = self.walk(child, owner, path)?;
        path.pop();
        Ok(self.push(Atom::Named {
            name: name.to_string(),
            atom: child,
        }))
    }

    fn walk_entity(&mut self, rule: &str, key: &(String, Vec<u32>)) -> Result<usize, CompileError> {
        // The Ruby serializer reserves the Entity atom BEFORE resolving
        // the rule, so a cycle closes on the reserved slot instead of
        // recursing forever.
        let slot = self.push(Atom::Entity { atom: usize::MAX });
        self.atom_ids.insert(key.clone(), slot);
        let target = self.walk_rule(rule)?;
        self.atoms[slot] = Atom::Entity { atom: target };
        Ok(slot)
    }

    fn walk_skip_wrap(
        &mut self,
        inner: &INode,
        owner: &str,
        path: &mut Vec<u32>,
    ) -> Result<usize, CompileError> {
        if let Some(index) = self.skip_wrap_index {
            return Ok(index);
        }
        path.push(0);
        let inner = self.walk(inner, owner, path)?;
        path.pop();
        let index = if self.document.skip_capture.is_some() {
            self.push(Atom::TriviaCapture {
                atom: inner,
                rules: self.skip_markers.clone(),
                whitespace: None,
            })
        } else {
            self.push(Atom::Trivia { atom: inner })
        };
        self.skip_wrap_index = Some(index);
        Ok(index)
    }

    fn walk_scope(
        &mut self,
        child: &INode,
        owner: &str,
        path: &mut Vec<u32>,
    ) -> Result<usize, CompileError> {
        path.push(0);
        let inner = self.walk(child, owner, path)?;
        path.pop();
        Ok(self.push(Atom::Scope { atom: inner }))
    }

    fn walk_child_expr(
        &mut self,
        child: &Option<Box<INode>>,
        owner: &str,
        path: &mut Vec<u32>,
    ) -> Result<Option<usize>, CompileError> {
        match child {
            Some(expr) => {
                path.push(0);
                let id = self.walk(expr, owner, path)?;
                path.pop();
                Ok(Some(id))
            }
            None => Ok(None),
        }
    }

    fn walk_state_set(
        &mut self,
        slot: &str,
        map_key: &Option<String>,
        value: &Option<String>,
        child: &Option<Box<INode>>,
        owner: &str,
        path: &mut Vec<u32>,
    ) -> Result<usize, CompileError> {
        let expr = self.walk_child_expr(child, owner, path)?;
        if let Some(map_key) = map_key {
            Ok(self.push(Atom::StateMapSet {
                slot: slot.to_string(),
                key: map_key.clone(),
                value: value.clone(),
                expr,
            }))
        } else {
            Ok(self.push(Atom::StateSet {
                slot: slot.to_string(),
                value: value.clone(),
                expr,
            }))
        }
    }

    fn walk_state_push(
        &mut self,
        slot: &str,
        value: &Option<String>,
        child: &Option<Box<INode>>,
        owner: &str,
        path: &mut Vec<u32>,
    ) -> Result<usize, CompileError> {
        let expr = self.walk_child_expr(child, owner, path)?;
        Ok(self.push(Atom::StatePush {
            slot: slot.to_string(),
            value: value.clone(),
            expr,
        }))
    }

    fn walk_state_eq(
        &mut self,
        slot: &str,
        map_key: &Option<String>,
        value: &str,
    ) -> Result<usize, CompileError> {
        if let Some(map_key) = map_key {
            Ok(self.push(Atom::StateMapEq {
                slot: slot.to_string(),
                key: map_key.clone(),
                value: value.to_string(),
            }))
        } else {
            Ok(self.push(Atom::StateEq {
                slot: slot.to_string(),
                value: value.to_string(),
            }))
        }
    }

    fn walk_state_match(
        &mut self,
        slot: &str,
        map_key: &Option<String>,
    ) -> Result<usize, CompileError> {
        if let Some(map_key) = map_key {
            Ok(self.push(Atom::StateMapMatch {
                slot: slot.to_string(),
                key: map_key.clone(),
            }))
        } else {
            Ok(self.push(Atom::StateMatch {
                slot: slot.to_string(),
            }))
        }
    }

    #[allow(clippy::too_many_arguments)]
    fn walk_state_switch(
        &mut self,
        slot: &str,
        map_key: &Option<String>,
        arms: &[INodeStateArm],
        default: &Option<String>,
        cond: bool,
        key: &(String, Vec<u32>),
    ) -> Result<usize, CompileError> {
        let is_cond = cond || map_key.is_some();
        let reserved = if is_cond {
            self.push(Atom::StateSwitchCond {
                slot: slot.to_string(),
                key: map_key.clone(),
                arms: Vec::new(),
                default: default.clone(),
                default_target: None,
            })
        } else {
            self.push(Atom::StateSwitch {
                slot: slot.to_string(),
                arms: BTreeMap::new(),
                default: default.clone(),
                arm_targets: BTreeMap::new(),
                default_target: None,
            })
        };
        self.atom_ids.insert(key.clone(), reserved);
        if is_cond {
            let mut out_arms = Vec::with_capacity(arms.len());
            for arm in arms {
                let target = self.walk_rule(&arm.rule)?;
                let (text, int, slot_operand) = match &arm.operand {
                    INodeOperand::Text(text) => (Some(text.clone()), None, None),
                    INodeOperand::Int(value) => (None, Some(*value), None),
                    INodeOperand::Slot(name) => (None, None, Some(name.clone())),
                };
                out_arms.push(StateConditionArm {
                    op: arm.op.clone(),
                    text,
                    int,
                    slot: slot_operand,
                    rule: arm.rule.clone(),
                    target: Some(target),
                });
            }
            let default_target = match default {
                Some(rule) => Some(self.walk_rule(rule)?),
                None => None,
            };
            self.atoms[reserved] = Atom::StateSwitchCond {
                slot: slot.to_string(),
                key: map_key.clone(),
                arms: out_arms,
                default: default.clone(),
                default_target,
            };
        } else {
            let mut arm_map = BTreeMap::new();
            let mut ordered_rules: Vec<String> = Vec::new();
            for arm in arms {
                let literal = match &arm.operand {
                    INodeOperand::Text(text) => text.clone(),
                    _ => String::new(),
                };
                arm_map.insert(literal, arm.rule.clone());
                if !ordered_rules.contains(&arm.rule) {
                    ordered_rules.push(arm.rule.clone());
                }
            }
            let mut arm_targets = BTreeMap::new();
            for rule in &ordered_rules {
                let target = self.walk_rule(rule)?;
                arm_targets.insert(rule.clone(), target);
            }
            let default_target = match default {
                Some(rule) => Some(self.walk_rule(rule)?),
                None => None,
            };
            self.atoms[reserved] = Atom::StateSwitch {
                slot: slot.to_string(),
                arms: arm_map,
                default: default.clone(),
                arm_targets,
                default_target,
            };
        }
        Ok(reserved)
    }
}

/// A node first set: UTF-8 first bytes / class codepoints, plus the
/// ANY and EPS markers (the Ruby compute_first convention).
#[derive(Default, Clone)]
struct FirstSet {
    bytes: BTreeSet<u32>,
    any: bool,
    eps: bool,
}

impl FirstSet {
    fn intersects(&self, other: &FirstSet) -> bool {
        self.bytes.iter().any(|byte| other.bytes.contains(byte)) || (self.any && other.any)
    }
}

impl<'a> Compiler<'a> {
    /// The compiler's node-level first set (compute_first), the
    /// order-lint's analysis substrate.
    fn first_set(&self, node: &Node, stack: &mut Vec<String>) -> FirstSet {
        match node.kind.as_str() {
            "lit" => {
                let text = node.text.as_deref().unwrap_or_default();
                let mut set = FirstSet::default();
                if text.is_empty() {
                    set.eps = true;
                    return set;
                }
                let Some(first) = text.chars().next() else {
                    set.eps = true;
                    return set;
                };
                let push_char = |out: &mut BTreeSet<u32>, ch: char| {
                    let mut buffer = [0u8; 4];
                    for byte in ch.encode_utf8(&mut buffer).bytes() {
                        out.insert(byte as u32);
                    }
                };
                push_char(&mut set.bytes, first);
                if node.fold == Some(true) {
                    for upper in first.to_uppercase() {
                        push_char(&mut set.bytes, upper);
                    }
                    for lower in first.to_lowercase() {
                        push_char(&mut set.bytes, lower);
                    }
                }
                set
            }
            "class" => {
                let ranges = node.ranges.as_deref().unwrap_or_default();
                let total: u64 = ranges
                    .iter()
                    .map(|(lo, hi)| (*hi as u64).saturating_sub(*lo as u64) + 1)
                    .sum();
                let mut set = FirstSet::default();
                if total > 256 {
                    set.any = true;
                    return set;
                }
                for (lo, hi) in ranges {
                    for point in *lo..=*hi {
                        set.bytes.insert(point);
                    }
                }
                set
            }
            // Categories and unknown kinds are ANY.
            "category" => FirstSet {
                bytes: BTreeSet::new(),
                any: true,
                eps: false,
            },
            "seq" => {
                let mut set = FirstSet::default();
                let items = node.items.as_deref().unwrap_or_default();
                let mut all_eps = true;
                for item in items {
                    let item_first = self.first_set(item, stack);
                    set.bytes.extend(item_first.bytes.iter().copied());
                    if item_first.any {
                        set.any = true;
                    }
                    if item_first.any || !item_first.eps {
                        all_eps = false;
                        break;
                    }
                }
                set.eps = all_eps && items.iter().all(|item| self.first_set(item, stack).eps);
                set
            }
            "alt" => {
                let mut set = FirstSet::default();
                for branch in node.branches.as_deref().unwrap_or_default() {
                    let branch_first = self.first_set(branch, stack);
                    set.bytes.extend(branch_first.bytes.iter().copied());
                    set.any |= branch_first.any;
                    set.eps |= branch_first.eps;
                }
                set
            }
            "rep" | "lazy_rep" => {
                let mut set = node
                    .child
                    .as_deref()
                    .map(|child| self.first_set(child, stack))
                    .unwrap_or_default();
                if node.min.unwrap_or(0) == 0 {
                    set.eps = true;
                }
                set
            }
            "opt" | "lazy_opt" => {
                let mut set = node
                    .child
                    .as_deref()
                    .map(|child| self.first_set(child, stack))
                    .unwrap_or_default();
                set.eps = true;
                set
            }
            "pred" => {
                // Behind-guards constrain nothing ahead; a negative
                // lookahead cannot claim a first byte either.
                if node.behind == Some(true) || node.positive != Some(true) {
                    return FirstSet {
                        bytes: BTreeSet::new(),
                        any: true,
                        eps: false,
                    };
                }
                node.child
                    .as_deref()
                    .map(|child| self.first_set(child, stack))
                    .unwrap_or_default()
            }
            "cap" => node
                .child
                .as_deref()
                .map(|child| self.first_set(child, stack))
                .unwrap_or_default(),
            "state_scope" => node
                .child
                .as_deref()
                .map(|child| self.first_set(child, stack))
                .unwrap_or_default(),
            "ref" => {
                let name = node.name.clone().unwrap_or_default();
                if stack.contains(&name) {
                    return FirstSet {
                        bytes: BTreeSet::new(),
                        any: true,
                        eps: true,
                    };
                }
                stack.push(name.clone());
                let set = if let Some((_, rule)) = self.rules.iter().find(|(n, _)| *n == name) {
                    self.first_set(rule, stack)
                } else if let Some(ranges) = builtin_ranges(&name) {
                    let class = Node {
                        kind: "class".to_string(),
                        ranges: Some(ranges),
                        ..Node::default()
                    };
                    self.first_set(&class, stack)
                } else {
                    FirstSet {
                        bytes: BTreeSet::new(),
                        any: true,
                        eps: false,
                    }
                };
                stack.pop();
                set
            }
            "table" => {
                let table = node.table.clone().unwrap_or_default();
                let column = node.column.clone().unwrap_or_default();
                let mut set = FirstSet::default();
                if let Some(rows) = self.tables.get(&table) {
                    for value in rows.iter().filter_map(|row| row.get(&column)) {
                        if let Some(first) = value.chars().next() {
                            let mut buffer = [0u8; 4];
                            for byte in first.encode_utf8(&mut buffer).bytes() {
                                set.bytes.insert(byte as u32);
                            }
                        }
                    }
                }
                set
            }
            _ => FirstSet {
                bytes: BTreeSet::new(),
                any: true,
                eps: false,
            },
        }
    }

    fn node_eps(&self, node: &Node) -> bool {
        self.first_set(node, &mut Vec::new()).eps
    }

    /// The Alternatives lint's errors: identical branches, literal
    /// shadowing, and the nullable branch that shadows non-nullable
    /// later branches (all compile rejections).
    fn alternatives_errors(&self) -> Vec<String> {
        let mut errors = Vec::new();
        for (name, node) in &self.rules {
            if node.kind != "alt" {
                continue;
            }
            let branches = node.branches.as_deref().unwrap_or_default();
            for (index, branch) in branches.iter().enumerate() {
                if self.node_eps(branch) && index < branches.len() - 1 {
                    let later = &branches[index + 1..];
                    if !later.iter().all(|candidate| self.node_eps(candidate)) {
                        errors.push(format!(
                            "rule {name}: branch {} can match empty input and shadows all later branches",
                            index + 1
                        ));
                    }
                }
                for (offset, later_branch) in branches[index + 1..].iter().enumerate() {
                    let later_number = index + offset + 2;
                    if let Some(error) =
                        self.compare_branches(name, branch, index + 1, later_branch, later_number)
                    {
                        errors.push(error);
                    }
                }
            }
        }
        errors
    }

    /// The Alternatives lint's envelope warnings (#639): order-dependent
    /// branch pairs are grouped one finding per (rule, reason), and pairs
    /// that a word-boundary guard proves disjoint are suppressed. Mirrors
    /// the Ruby Lints::Alternatives grouping byte-for-byte.
    fn alternatives_order_warnings(&self) -> Vec<String> {
        let mut warnings = Vec::new();
        for (name, node) in &self.rules {
            if node.kind != "alt" {
                continue;
            }
            let branches = node.branches.as_deref().unwrap_or_default();
            let mut unknown_pairs: Vec<(usize, usize)> = Vec::new();
            let mut shared_pairs: Vec<(usize, usize)> = Vec::new();
            for (index, branch) in branches.iter().enumerate() {
                for (offset, later_branch) in branches[index + 1..].iter().enumerate() {
                    let earlier_number = index + 1;
                    let later_number = index + offset + 2;
                    if self
                        .compare_branches(name, branch, earlier_number, later_branch, later_number)
                        .is_some()
                    {
                        // The pair is claimed by an error (identical,
                        // shadowed, or case-shadowed).
                        continue;
                    }
                    if self.guarded_pair_safe(branch, later_branch) {
                        continue;
                    }
                    let mut stack = Vec::new();
                    let first_earlier = self.first_set(branch, &mut stack);
                    let first_later = self.first_set(later_branch, &mut stack);
                    let reason = if first_earlier.any || first_later.any {
                        ORDER_UNKNOWN_REASON
                    } else if !first_earlier.intersects(&first_later) {
                        continue;
                    } else {
                        ORDER_SHARED_REASON
                    };
                    if reason == ORDER_UNKNOWN_REASON {
                        unknown_pairs.push((earlier_number, later_number));
                    } else {
                        shared_pairs.push((earlier_number, later_number));
                    }
                }
            }
            for (reason, pairs) in [
                (ORDER_UNKNOWN_REASON, &unknown_pairs),
                (ORDER_SHARED_REASON, &shared_pairs),
            ] {
                if pairs.is_empty() {
                    continue;
                }
                warnings.push(order_diagnostic(name, pairs, reason, branches.len()));
            }
        }
        warnings
    }

    fn compare_branches(
        &self,
        name: &str,
        earlier: &Node,
        earlier_number: usize,
        later: &Node,
        later_number: usize,
    ) -> Option<String> {
        if let (Some(earlier_lit), Some(later_lit)) =
            (literal_string(earlier), literal_string(later))
        {
            if earlier_lit == later_lit {
                return Some(format!(
                    "rule {name}: branches {earlier_number} and {later_number} are identical"
                ));
            }
            if later_lit.starts_with(&earlier_lit) {
                return Some(format!(
                    "rule {name}: branch {earlier_number} ({earlier_lit:?}) shadows branch {later_number} ({later_lit:?}) - reorder longest-first or the shorter always wins"
                ));
            }
            // A case-insensitive earlier literal matches every casing
            // the later literal could: the later branch is dead (the
            // same class as the prefix shadow above).
            if earlier.fold == Some(true) && later_lit.eq_ignore_ascii_case(&earlier_lit) {
                return Some(format!(
                    "rule {name}: branch {later_number} ({later_lit:?}) can never match - branch {earlier_number} is case-insensitive and already matches {earlier_lit:?} in every casing"
                ));
            }
        }
        None
    }

    // ---- word-boundary guarded literal tokens (#639) ------------------
    //
    // A branch of the shape `... token !guard` where `token` is a fixed
    // sequence of one-character sets and `!guard` rejects a character
    // class is a "guarded word" (EXPRESS's keyword rules). Ordering
    // between two such branches is irrelevant when their first token
    // character sets are disjoint, when both are guarded and diverge
    // anywhere, or when the shorter word is a prefix of the longer and
    // its guard rejects the longer word's next character set. Leading
    // nullable items (the shared whitespace skip) are peeled first.
    fn guarded_pair_safe(&self, earlier: &Node, later: &Node) -> bool {
        let Some(w1) = self.guarded_word(earlier) else {
            return false;
        };
        let Some(w2) = self.guarded_word(later) else {
            return false;
        };
        let p1 = &w1.positions;
        let p2 = &w2.positions;
        if p1[0].is_disjoint(&p2[0]) {
            return true;
        }
        if w1.guard.is_some() && w2.guard.is_some() {
            let shared = p1.len().min(p2.len());
            for i in 0..shared {
                if p1[i].is_disjoint(&p2[i]) {
                    return true;
                }
            }
        }
        if p1.len() == p2.len() {
            false
        } else if p1.len() < p2.len() {
            p1[..] == p2[..p1.len()]
                && w1
                    .guard
                    .as_ref()
                    .is_some_and(|guard| p2[p1.len()].is_subset(guard))
        } else {
            p2[..] == p1[..p2.len()]
                && w2
                    .guard
                    .as_ref()
                    .is_some_and(|guard| p1[p2.len()].is_subset(guard))
        }
    }

    fn guarded_word(&self, node: &Node) -> Option<GuardedWord> {
        let mut seen: Vec<String> = Vec::new();
        let node = self.unwrap_analysis_node(node, &mut seen)?;
        let units = if node.kind == "seq" {
            let items = node.items.as_deref().unwrap_or_default();
            if items.is_empty() {
                return None;
            }
            let mut index = 0usize;
            while index < items.len().saturating_sub(1) && self.node_eps(&items[index]) {
                index += 1;
            }
            let mut acc: Vec<TokenUnit> = Vec::new();
            for item in &items[index..] {
                let parsed = self.token_units(item, &mut seen)?;
                acc.extend(parsed);
            }
            acc
        } else {
            self.token_units(node, &mut seen)?
        };
        if units.is_empty() {
            return None;
        }
        let unit_count = units.len();
        let mut positions: Vec<BTreeSet<u32>> = Vec::new();
        let mut guard: Option<BTreeSet<u32>> = None;
        for (position, unit) in units.into_iter().enumerate() {
            match unit {
                TokenUnit::Chars(set) => {
                    if guard.is_some() {
                        return None;
                    }
                    positions.push(set);
                }
                TokenUnit::Guard(set) => {
                    if position != unit_count - 1 || guard.is_some() {
                        return None;
                    }
                    guard = Some(set);
                }
            }
        }
        if positions.is_empty() {
            return None;
        }
        Some(GuardedWord { positions, guard })
    }

    fn token_units(&self, node: &Node, seen: &mut Vec<String>) -> Option<Vec<TokenUnit>> {
        let node = self.unwrap_analysis_node(node, seen)?;
        match node.kind.as_str() {
            "lit" => {
                let text = node.text.as_deref().unwrap_or_default();
                let fold = node.fold == Some(true);
                Some(
                    text.chars()
                        .map(|ch| TokenUnit::Chars(literal_char_set(ch, fold)))
                        .collect(),
                )
            }
            "class" => {
                let set = self.range_set(node.ranges.as_deref().unwrap_or_default())?;
                Some(vec![TokenUnit::Chars(set)])
            }
            "alt" => {
                let mut union = BTreeSet::new();
                for branch in node.branches.as_deref().unwrap_or_default() {
                    let units = self.token_units(branch, seen)?;
                    if units.len() != 1 {
                        return None;
                    }
                    match &units[0] {
                        TokenUnit::Chars(set) => {
                            union.extend(set.iter().copied());
                        }
                        TokenUnit::Guard(_) => return None,
                    }
                }
                Some(vec![TokenUnit::Chars(union)])
            }
            "seq" => {
                let mut acc: Vec<TokenUnit> = Vec::new();
                for item in node.items.as_deref().unwrap_or_default() {
                    let units = self.token_units(item, seen)?;
                    acc.extend(units);
                }
                Some(acc)
            }
            "pred" => {
                if node.positive != Some(false) || node.behind == Some(true) {
                    return None;
                }
                let child = node.child.as_deref()?;
                let guard = self.char_class_set(child, seen)?;
                Some(vec![TokenUnit::Guard(guard)])
            }
            _ => None,
        }
    }

    fn unwrap_analysis_node<'n>(
        &'n self,
        mut node: &'n Node,
        seen: &mut Vec<String>,
    ) -> Option<&'n Node> {
        while node.kind == "cap" || node.kind == "ref" {
            if node.kind == "cap" {
                node = node.child.as_deref()?;
            } else {
                let name = node.name.clone()?;
                if seen.iter().any(|existing| existing == &name) {
                    return None;
                }
                seen.push(name.clone());
                node = self
                    .rules
                    .iter()
                    .find(|(rule_name, _)| rule_name == &name)
                    .map(|(_, body)| body)?;
            }
        }
        Some(node)
    }

    fn char_class_set(&self, node: &Node, seen: &mut Vec<String>) -> Option<BTreeSet<u32>> {
        let node = self.unwrap_analysis_node(node, seen)?;
        match node.kind.as_str() {
            "class" => self.range_set(node.ranges.as_deref().unwrap_or_default()),
            "lit" => {
                let text = node.text.as_deref().unwrap_or_default();
                if text.chars().count() != 1 {
                    return None;
                }
                let ch = text.chars().next()?;
                Some(literal_char_set(ch, node.fold == Some(true)))
            }
            "alt" => {
                let mut set = BTreeSet::new();
                for branch in node.branches.as_deref().unwrap_or_default() {
                    let branch_set = self.char_class_set(branch, seen)?;
                    set.extend(branch_set);
                }
                Some(set)
            }
            _ => None,
        }
    }

    fn range_set(&self, ranges: &[(u32, u32)]) -> Option<BTreeSet<u32>> {
        let total: u64 = ranges
            .iter()
            .map(|(lo, hi)| (*hi as u64).saturating_sub(*lo as u64) + 1)
            .sum();
        if total > ORDER_MAX_TOKEN_CLASS as u64 {
            return None;
        }
        let mut set = BTreeSet::new();
        for (lo, hi) in ranges {
            for point in *lo..=*hi {
                set.insert(point);
            }
        }
        Some(set)
    }
}

const ORDER_UNKNOWN_REASON: &str = "first set not statically known";
const ORDER_SHARED_REASON: &str = "shared first bytes; ordered choice is decisive";
const ORDER_REPRESENTATIVE_PAIRS: usize = 3;
const ORDER_MAX_TOKEN_CLASS: u32 = 256;

/// A single position or guard unit of a guarded word token.
enum TokenUnit {
    Chars(BTreeSet<u32>),
    Guard(BTreeSet<u32>),
}

struct GuardedWord {
    positions: Vec<BTreeSet<u32>>,
    guard: Option<BTreeSet<u32>>,
}

fn literal_char_set(ch: char, fold: bool) -> BTreeSet<u32> {
    let mut set = BTreeSet::new();
    set.insert(ch as u32);
    if fold {
        for upper in ch.to_uppercase() {
            set.insert(upper as u32);
        }
        for lower in ch.to_lowercase() {
            set.insert(lower as u32);
        }
    }
    set
}

fn order_diagnostic(
    name: &str,
    pairs: &[(usize, usize)],
    reason: &str,
    branch_count: usize,
) -> String {
    if pairs.len() == 1 {
        let (earlier, later) = pairs[0];
        format!("rule {name}: branches {earlier} and {later} are order-dependent ({reason})")
    } else {
        let reps = pairs
            .iter()
            .take(ORDER_REPRESENTATIVE_PAIRS)
            .map(|(a, b)| format!("branches {a} and {b}"))
            .collect::<Vec<_>>()
            .join(", ");
        format!(
            "rule {name}: {} branch pairs are order-dependent ({reason}) among {branch_count} branches; e.g. {reps}",
            pairs.len()
        )
    }
}

/// The literal spelling of a node, when one exists (lit, or an
/// all-literal sequence): the shadowing check's operand.
fn literal_string(node: &Node) -> Option<String> {
    match node.kind.as_str() {
        "lit" => node.text.clone(),
        "seq" => {
            let items = node.items.as_deref().unwrap_or_default();
            if items.iter().all(|child| child.kind == "lit") {
                Some(
                    items
                        .iter()
                        .filter_map(|child| child.text.clone())
                        .collect(),
                )
            } else {
                None
            }
        }
        _ => None,
    }
}

/// Compile-time state-program validator (#644): mirrors the Ruby
/// StateSchema diagnostics (undeclared slots, wrong-kind operations,
/// copy kind mismatch, unreachable switch arms, condition operand
/// kinds). Rule names are included; line/column locations are a Ruby
/// compiler surface (the Rust frontend's nodes carry no offsets).
struct StateValidator<'a> {
    kinds: &'a BTreeMap<String, String>,
    states: &'a BTreeMap<String, String>,
    rules: &'a BTreeSet<String>,
    errors: Vec<String>,
}

impl<'a> StateValidator<'a> {
    fn report(&mut self, rule: &str, message: String) {
        self.errors.push(format!("rule {rule}: {message}"));
    }

    fn kind_of(&self, slot: &str) -> Option<String> {
        self.kinds.get(slot).cloned()
    }

    fn check_slot(
        &mut self,
        rule: &str,
        slot: &str,
        expected: Option<&str>,
        op: &str,
    ) -> Option<String> {
        let Some(kind) = self.kind_of(slot) else {
            self.report(
                rule,
                format!(
                    "{op}: undeclared state slot {slot:?} \
                     (declare it in the grammar header as `state {slot}: <type>`)"
                ),
            );
            return None;
        };
        if let Some(expected) = expected {
            if kind != expected {
                let declared = self
                    .states
                    .get(slot)
                    .cloned()
                    .unwrap_or_else(|| kind.clone());
                self.report(
                    rule,
                    format!(
                        "{op}: slot {slot:?} is declared {declared}, \
                         but this operation requires a {expected} slot"
                    ),
                );
            }
        }
        Some(kind)
    }

    fn check_slot_access(
        &mut self,
        rule: &str,
        node: &Node,
        slot: &str,
        key: Option<&str>,
        expected: &str,
        op: &str,
    ) {
        if let Some(key) = key {
            self.check_slot(rule, slot, Some("map"), &format!("{op}({slot}.{key})"));
        } else {
            self.check_slot(rule, slot, Some(expected), op);
        }
        let _ = node;
    }

    fn walk(&mut self, rule: &str, node: &Node) {
        match node.kind.as_str() {
            "seq" | "alt" => {
                for child in node.items.iter().chain(node.branches.iter()).flatten() {
                    self.walk(rule, child);
                }
            }
            "rep" | "opt" | "pred" | "cap" => {
                if let Some(child) = node.child.as_deref() {
                    self.walk(rule, child);
                }
            }
            "state_scope" => {
                if let Some(child) = node.child.as_deref() {
                    self.walk(rule, child);
                }
            }
            "set" => {
                let slot = node.name.clone().unwrap_or_default();
                self.check_slot_access(rule, node, &slot, node.key.as_deref(), "string", "set");
                if let Some(child) = node.child.as_deref() {
                    self.walk(rule, child);
                }
            }
            "state_push" => {
                let slot = node.name.clone().unwrap_or_default();
                self.check_slot(rule, &slot, Some("stack"), "push");
                if let Some(child) = node.child.as_deref() {
                    self.walk(rule, child);
                }
            }
            "state_pop" | "state_peek" | "state_shift" => {
                let slot = node.name.clone().unwrap_or_default();
                let op = node.kind.strip_prefix("state_").unwrap_or("state");
                self.check_slot(rule, &slot, Some("stack"), op);
            }
            "state_inc" | "state_dec" | "state_count" => {
                let slot = node.name.clone().unwrap_or_default();
                let op = node.kind.strip_prefix("state_").unwrap_or("state");
                self.check_slot(rule, &slot, Some("counter"), op);
            }
            "state_copy" => {
                let src = node.name.clone().unwrap_or_default();
                let dst = node.dst.clone().unwrap_or_default();
                let src_kind = self.check_slot(rule, &src, None, "copy");
                let dst_kind = self.check_slot(rule, &dst, None, "copy");
                if let (Some(sk), Some(dk)) = (src_kind, dst_kind) {
                    if sk != dk {
                        self.report(
                            rule,
                            format!("copy {src} -> {dst}: slot kind mismatch ({sk} -> {dk})"),
                        );
                    }
                }
            }
            "state_eq" => {
                let slot = node.name.clone().unwrap_or_default();
                self.check_slot_access(rule, node, &slot, node.key.as_deref(), "string", "eq");
            }
            "state_match" => {
                let slot = node.name.clone().unwrap_or_default();
                self.check_slot_access(rule, node, &slot, node.key.as_deref(), "string", "state");
            }
            "switch" => self.check_switch(rule, node),
            _ => {}
        }
    }

    fn check_switch(&mut self, rule: &str, node: &Node) {
        let slot = node.name.clone().unwrap_or_default();
        let key = node.key.clone();
        let base_kind = match self.kind_of(&slot) {
            None => {
                self.report(
                    rule,
                    format!(
                        "switch({slot}): undeclared state slot {slot:?} \
                         (declare it in the grammar header as `state {slot}: <type>`)"
                    ),
                );
                None
            }
            Some(kind) => {
                if let Some(k) = &key {
                    if kind != "map" {
                        let declared = self
                            .states
                            .get(&slot)
                            .cloned()
                            .unwrap_or_else(|| kind.clone());
                        self.report(
                            rule,
                            format!(
                                "switch({slot}.{k}): slot {slot:?} is declared {declared}, \
                                 but a keyed switch requires a map slot"
                            ),
                        );
                        None
                    } else {
                        Some("string".to_string())
                    }
                } else if kind != "string" && kind != "counter" {
                    let suffix = if kind == "map" {
                        " without a key (`slot.key`)"
                    } else {
                        ""
                    };
                    self.report(
                        rule,
                        format!("switch({slot}): cannot switch on a {kind} slot{suffix}"),
                    );
                    None
                } else {
                    Some(kind)
                }
            }
        };

        let mut seen_default = false;
        let mut literals: BTreeSet<String> = BTreeSet::new();
        let mut conditions: BTreeSet<(String, String, String)> = BTreeSet::new();
        for arm in node.arms.as_deref().unwrap_or_default() {
            if !self.rules.contains(&arm.rule) && builtin_ranges(&arm.rule).is_none() {
                self.report(
                    rule,
                    format!("switch arm references unknown rule {:?}", arm.rule),
                );
            }
            if arm.kind == "default" {
                if seen_default {
                    self.report(rule, "duplicate `_` default switch arm".to_string());
                }
                seen_default = true;
                continue;
            }
            if seen_default {
                self.report(
                    rule,
                    format!(
                        "unreachable switch arm -> {}: arms after the `_` default are dead",
                        arm.rule
                    ),
                );
                continue;
            }
            match arm.kind.as_str() {
                "literal" => {
                    let literal = arm.value.clone().unwrap_or_default();
                    match base_kind.as_deref() {
                        Some("counter") => self.report(
                            rule,
                            format!(
                                "literal switch arm {literal:?} on a counter slot — \
                                 use an integer condition (e.g. `== 0`)"
                            ),
                        ),
                        Some("string") => {
                            if literals.contains(&literal) {
                                self.report(
                                    rule,
                                    format!(
                                        "unreachable switch arm {literal:?}: a duplicate arm \
                                         already matches (the later arm is dead)"
                                    ),
                                );
                            } else {
                                literals.insert(literal);
                            }
                        }
                        _ => {}
                    }
                }
                "cond" => {
                    if let Some(base) = base_kind.as_deref() {
                        self.check_condition_arm(rule, base, arm, &mut conditions);
                    }
                }
                other => self.report(rule, format!("malformed switch arm matcher {other:?}")),
            }
        }
    }

    fn check_condition_arm(
        &mut self,
        rule: &str,
        base_kind: &str,
        arm: &super::parser::SwitchArmNode,
        conditions: &mut BTreeSet<(String, String, String)>,
    ) {
        let op = arm.op.clone().unwrap_or_default();
        let operand_kind = arm.operand.clone().unwrap_or_default();
        if !matches!(op.as_str(), "eq" | "ne" | "lt" | "le" | "gt" | "ge") {
            self.report(rule, format!("unknown switch condition operator {op:?}"));
            return;
        }
        let signature = match operand_kind.as_str() {
            "text" => {
                if base_kind != "string" {
                    let value = arm.text.clone().unwrap_or_default();
                    self.report(
                        rule,
                        format!("text condition {op} {value:?} on a {base_kind} slot"),
                    );
                    return;
                }
                if op != "eq" && op != "ne" {
                    self.report(
                        rule,
                        format!(
                            "comparison {op} is not supported on text slots — \
                             use `==` or `!=`"
                        ),
                    );
                    return;
                }
                (
                    op.clone(),
                    operand_kind.clone(),
                    arm.text.clone().unwrap_or_default(),
                )
            }
            "int" => {
                if base_kind != "counter" {
                    let value = arm.int.unwrap_or(0);
                    self.report(
                        rule,
                        format!("integer condition {op} {value} on a {base_kind} slot"),
                    );
                    return;
                }
                (
                    op.clone(),
                    operand_kind.clone(),
                    arm.int.unwrap_or(0).to_string(),
                )
            }
            "slot" => {
                let other = arm.slot.clone().unwrap_or_default();
                let Some(other_kind) = self.kind_of(&other) else {
                    self.report(
                        rule,
                        format!(
                            "switch condition compares against undeclared state slot \
                             {other:?} (declare it in the grammar header)"
                        ),
                    );
                    return;
                };
                if other_kind != base_kind {
                    self.report(
                        rule,
                        format!(
                            "switch condition compares a {base_kind} slot against \
                             {other:?} ({other_kind})"
                        ),
                    );
                    return;
                }
                if base_kind == "string" && op != "eq" && op != "ne" {
                    self.report(
                        rule,
                        format!(
                            "comparison {op} is not supported on text slots — \
                             use `==` or `!=`"
                        ),
                    );
                    return;
                }
                (op.clone(), operand_kind.clone(), other)
            }
            other => {
                self.report(
                    rule,
                    format!("malformed switch condition operand {other:?}"),
                );
                return;
            }
        };
        if !conditions.insert(signature) {
            self.report(
                rule,
                "unreachable switch arm: an identical condition appeared earlier".to_string(),
            );
        }
    }
}

/// Rule references inside a node, in order (the skip-exemption
/// seed).
fn collect_node_refs(node: &Node, names: &mut Vec<String>) {
    match node.kind.as_str() {
        "ref" => {
            let name = node.name.clone().unwrap_or_default();
            if !names.contains(&name) {
                names.push(name);
            }
        }
        "seq" | "alt" => {
            for child in node.items.iter().chain(node.branches.iter()).flatten() {
                collect_node_refs(child, names);
            }
        }
        "rep" | "opt" | "lazy_rep" | "lazy_opt" | "cap" | "pred" => {
            if let Some(child) = node.child.as_deref() {
                collect_node_refs(child, names);
            }
        }
        "state_scope" | "set" | "state_push" => {
            if let Some(child) = node.child.as_deref() {
                collect_node_refs(child, names);
            }
        }
        "switch" => {
            for arm in node.arms.as_deref().unwrap_or_default() {
                if !names.contains(&arm.rule) {
                    names.push(arm.rule.clone());
                }
            }
        }
        _ => {}
    }
}

/// The first literal in a rule body's pre-order walk (refs are not
/// followed — the caller resolves them one level at a time).
fn leading_literal(node: &Node) -> Option<String> {
    match node.kind.as_str() {
        "lit" => node.text.clone(),
        "seq" | "alt" => node
            .items
            .iter()
            .chain(node.branches.iter())
            .flatten()
            .find_map(leading_literal),
        "rep" | "opt" | "lazy_rep" | "lazy_opt" | "cap" | "pred" => {
            node.child.as_deref().and_then(leading_literal)
        }
        _ => None,
    }
}

fn substitute_refs(node: &Node, from: &str, to: &str) -> Node {
    if node.kind == "ref" {
        if node.name.as_deref() == Some(from) {
            return Node {
                kind: "ref".to_string(),
                name: Some(to.to_string()),
                ..Node::default()
            };
        }
        return node.clone();
    }
    match node.kind.as_str() {
        "seq" => Node {
            kind: "seq".to_string(),
            items: Some(
                node.items
                    .as_deref()
                    .unwrap_or_default()
                    .iter()
                    .map(|child| substitute_refs(child, from, to))
                    .collect(),
            ),
            ..Node::default()
        },
        "alt" => Node {
            kind: "alt".to_string(),
            branches: Some(
                node.branches
                    .as_deref()
                    .unwrap_or_default()
                    .iter()
                    .map(|child| substitute_refs(child, from, to))
                    .collect(),
            ),
            ..Node::default()
        },
        "rep" | "lazy_rep" => Node {
            kind: node.kind.clone(),
            child: Some(Box::new(substitute_refs(
                node.child.as_deref().expect("rep child"),
                from,
                to,
            ))),
            min: node.min,
            max: node.max,
            ..Node::default()
        },
        "opt" | "lazy_opt" => Node {
            kind: node.kind.clone(),
            child: Some(Box::new(substitute_refs(
                node.child.as_deref().expect("opt child"),
                from,
                to,
            ))),
            ..Node::default()
        },
        "pred" => Node {
            kind: "pred".to_string(),
            positive: node.positive,
            behind: node.behind,
            child: Some(Box::new(substitute_refs(
                node.child.as_deref().expect("pred child"),
                from,
                to,
            ))),
            ..Node::default()
        },
        "cap" => Node {
            kind: "cap".to_string(),
            name: node.name.clone(),
            child: Some(Box::new(substitute_refs(
                node.child.as_deref().expect("cap child"),
                from,
                to,
            ))),
            ..Node::default()
        },
        "state_scope" | "set" | "state_push" => {
            let mut out = node.clone();
            out.child = node
                .child
                .as_deref()
                .map(|child| Box::new(substitute_refs(child, from, to)));
            out
        }
        "switch" => {
            let mut out = node.clone();
            if let Some(arms) = out.arms.as_mut() {
                for arm in arms.iter_mut() {
                    if arm.rule == from {
                        arm.rule = to.to_string();
                    }
                }
            }
            out
        }
        _ => node.clone(),
    }
}

/// Compile a document into the portable grammar for `entry` — the
/// atoms stream and root the Ruby compiler's entry envelope carries
/// (`{atoms, root}`; bindings ride the envelope separately).
pub fn compile_entry_mode(
    document: &Document,
    entry: &str,
    tables: &Tables,
    atomic_rules: &[String],
    mode: Option<&str>,
) -> Result<Grammar, CompileError> {
    compile_entry_mode_glue(document, entry, tables, atomic_rules, mode, &[])
}

/// The glue-carrying entry compile (parsanol-ruby#364): the declared
/// glue names ride a parameter, never a public struct field — adding
/// to an exhaustively-constructible pub struct is a semver major, and
/// the declaration is compile-time-only.
pub fn compile_entry_mode_glue(
    document: &Document,
    entry: &str,
    tables: &Tables,
    atomic_rules: &[String],
    mode: Option<&str>,
    glue_rules: &[String],
) -> Result<Grammar, CompileError> {
    let rule = document
        .entries
        .iter()
        .find(|(name, _)| name == entry)
        .map(|(_, rule)| rule.clone())
        .ok_or_else(|| CompileError {
            message: format!("unknown entry {entry:?}"),
        })?;

    let mut compiler = Compiler::new_mode(document, tables, atomic_rules, mode, glue_rules, true)?;
    compiler.compile_entry_grammar(&rule)
}

/// The state-declarations-carrying entry compile (#644): validation
/// against declared slots and the StateSeed root wrapper when defaults
/// are declared.
pub fn compile_entry_mode_glue_state(
    document: &Document,
    entry: &str,
    tables: &Tables,
    atomic_rules: &[String],
    mode: Option<&str>,
    glue_rules: &[String],
    state_decls: &StateDeclarations,
) -> Result<Grammar, CompileError> {
    let rule = document
        .entries
        .iter()
        .find(|(name, _)| name == entry)
        .map(|(_, rule)| rule.clone())
        .ok_or_else(|| CompileError {
            message: format!("unknown entry {entry:?}"),
        })?;
    let mut compiler = Compiler::new_mode_state(
        document,
        tables,
        atomic_rules,
        mode,
        glue_rules,
        state_decls,
        true,
    )?;
    compiler.compile_entry_grammar(&rule)
}

/// The classic shape (no capture wrapping): none of the structural
/// fixtures declare one.
pub fn compile_entry_with(
    document: &Document,
    entry: &str,
    tables: &Tables,
    atomic_rules: &[String],
) -> Result<Grammar, CompileError> {
    compile_entry_mode(document, entry, tables, atomic_rules, None)
}

/// Compile without `atomic` rules — the pre-4b shape (none of the
/// structural fixtures declare one).
pub fn compile_entry(
    document: &Document,
    entry: &str,
    tables: &Tables,
) -> Result<Grammar, CompileError> {
    compile_entry_with(document, entry, tables, &[])
}

/// The prepared compiler behind the envelope assembly: expanded,
/// warmed, lints run.
pub fn compiler_for<'a>(
    document: &'a Document,
    tables: &'a Tables,
    atomic_rules: &[String],
) -> Result<Compiler<'a>, CompileError> {
    compiler_for_mode(document, tables, atomic_rules, None)
}

/// The prepared compiler with the header's capture mode (ruby#304's
/// `mode`); `"v1"` is the legacy dialect; the default (none or
/// "v2") is fully named trees.
pub fn compiler_for_mode<'a>(
    document: &'a Document,
    tables: &'a Tables,
    atomic_rules: &[String],
    mode: Option<&str>,
) -> Result<Compiler<'a>, CompileError> {
    compiler_for_mode_glue(document, tables, atomic_rules, mode, &[])
}

/// The glue-carrying prepared compiler (parsanol-ruby#364).
pub fn compiler_for_mode_glue<'a>(
    document: &'a Document,
    tables: &'a Tables,
    atomic_rules: &[String],
    mode: Option<&str>,
    glue_rules: &[String],
) -> Result<Compiler<'a>, CompileError> {
    Compiler::new_mode(document, tables, atomic_rules, mode, glue_rules, true)
}

/// The state-declarations-carrying prepared compiler (#644).
#[allow(clippy::too_many_arguments)]
pub fn compiler_for_mode_glue_state<'a>(
    document: &'a Document,
    tables: &'a Tables,
    atomic_rules: &[String],
    mode: Option<&str>,
    glue_rules: &[String],
    state_decls: &StateDeclarations,
) -> Result<Compiler<'a>, CompileError> {
    Compiler::new_mode_state(
        document,
        tables,
        atomic_rules,
        mode,
        glue_rules,
        state_decls,
        true,
    )
}

pub(crate) fn compiler_for_legacy_identity_state<'a>(
    document: &'a Document,
    tables: &'a Tables,
    atomic_rules: &[String],
    mode: Option<&str>,
    glue_rules: &[String],
    state_decls: &StateDeclarations,
) -> Result<Compiler<'a>, CompileError> {
    Compiler::new_mode_state(
        document,
        tables,
        atomic_rules,
        mode,
        glue_rules,
        state_decls,
        false,
    )
}

#[cfg(test)]
mod whitespace_class_tests {
    use super::whitespace_class;

    #[test]
    fn exempts_only_whitespace_classes() {
        assert!(whitespace_class("[ ]"));
        assert!(whitespace_class("[\\x09]"));
        assert!(whitespace_class("[ ]"));
        assert!(whitespace_class("[\\x09-\\x0d]"));
        assert!(whitespace_class("[ \\t]"));
        assert!(!whitespace_class("[\\x30-\\x39]"));
        assert!(!whitespace_class("[^ ]"));
        assert!(!whitespace_class("(?i:abc)"));
        assert!(!whitespace_class("[a-z]"));
    }
}

#[cfg(test)]
mod nullable_root_cache_tests {
    use super::*;

    #[test]
    fn nullable_root_cache_is_invalidated_when_a_rule_changes() {
        let source = r#"grammar NullableCache version "0.1.0" {
            token = "a"
            entry main: token
        }"#;
        let (parsed, mode, glue) =
            crate::parg::frontend::parser::parse_grammar_mode_glue(source).unwrap();
        let tables = Tables::default();
        let mut compiler = compiler_for_mode_glue(
            &parsed.document,
            &tables,
            &parsed.atomic_rules,
            mode.as_deref(),
            &glue,
        )
        .unwrap();
        let reference = Node {
            kind: "ref".into(),
            name: Some("token".into()),
            ..Node::default()
        };
        assert!(!compiler.node_nullable(&reference));
        assert_eq!(
            compiler.nullable_roots.lock().unwrap().get("token"),
            Some(&false)
        );
        compiler.set_rule(
            "token",
            Node {
                kind: "lit".into(),
                text: Some(String::new()),
                ..Node::default()
            },
        );
        assert!(compiler.node_nullable(&reference));
    }
    #[test]
    fn recursive_nullable_result_retains_its_caller_stack() {
        let source = r#"grammar NullableContext version "0.1.0" {
            a = "a"
            b = "b"
            entry main: a
        }"#;
        let (parsed, mode, glue) =
            crate::parg::frontend::parser::parse_grammar_mode_glue(source).unwrap();
        let tables = Tables::default();
        let mut compiler = compiler_for_mode_glue(
            &parsed.document,
            &tables,
            &parsed.atomic_rules,
            mode.as_deref(),
            &glue,
        )
        .unwrap();
        let a = Node {
            kind: "ref".into(),
            name: Some("a".into()),
            ..Node::default()
        };
        let b = Node {
            kind: "ref".into(),
            name: Some("b".into()),
            ..Node::default()
        };
        compiler.set_rule("a", b);
        compiler.set_rule(
            "b",
            Node {
                kind: "seq".into(),
                items: Some(vec![
                    a.clone(),
                    Node {
                        kind: "lit".into(),
                        text: Some("x".into()),
                        ..Node::default()
                    },
                ]),
                ..Node::default()
            },
        );
        assert!(!compiler.node_nullable(&a));
        assert!(compiler.node_first_epsp(&a, &mut vec!["b".into()]));
        assert!(!compiler.node_nullable(&a));
        assert_eq!(
            compiler
                .nullable_contexts
                .lock()
                .unwrap()
                .get(&("a".into(), vec!["b".into()])),
            Some(&true)
        );
        compiler.set_rule(
            "a",
            Node {
                kind: "lit".into(),
                text: Some("x".into()),
                ..Node::default()
            },
        );
        assert!(compiler.nullable_contexts.lock().unwrap().is_empty());
        assert!(!compiler.node_first_epsp(&a, &mut vec!["b".into()]));
    }
}

#[cfg(test)]
mod order_lint_639_tests {
    use super::*;

    fn order_warnings(source: &str) -> Vec<String> {
        let (parsed, mode, glue) =
            crate::parg::frontend::parser::parse_grammar_mode_glue(source).unwrap();
        let tables = Tables::default();
        let compiler = compiler_for_mode_glue(
            &parsed.document,
            &tables,
            &parsed.atomic_rules,
            mode.as_deref(),
            &glue,
        )
        .unwrap();
        compiler.order_warnings().to_vec()
    }

    #[test]
    fn groups_n_branch_literal_alternation_into_one_finding() {
        let branches: Vec<String> = (0..100).map(|i| format!("\"key{i:03}\"")).collect();
        let source = format!(
            "grammar Grouped version \"1.0.0\" {{\n p = {}\n entry e: p\n}}",
            branches.join(" / ")
        );
        let warnings = order_warnings(&source);
        assert_eq!(warnings.len(), 1);
        assert_eq!(
            warnings[0],
            "rule p: 4950 branch pairs are order-dependent (shared first bytes; ordered choice is decisive) among 100 branches; e.g. branches 1 and 2, branches 1 and 3, branches 1 and 4"
        );
    }

    #[test]
    fn keeps_single_pair_message_and_unguarded_warning() {
        let source = "grammar Single version \"1.0.0\" {\n p = \"iso\" / \"ism\"\n entry e: p\n}";
        assert_eq!(
            order_warnings(source),
            vec!["rule p: branches 1 and 2 are order-dependent (shared first bytes; ordered choice is decisive)".to_string()]
        );
    }

    #[test]
    fn suppresses_word_boundary_guarded_keyword_alternation() {
        let source = r#"grammar Keywords version "1.0.0" {
 ws = 1*(%x20 / %x09)
 pq = *ws
 atomic tAB = (pq ((%x41 / %x61) (%x42 / %x62) !((%x61-7A / %x41-5A / %x30-39 / %x5F))) as str) as tAB
 atomic tABS = (pq ((%x41 / %x61) (%x42 / %x62) (%x53 / %x73) !((%x61-7A / %x41-5A / %x30-39 / %x5F))) as str) as tABS
 atomic tAC = (pq ((%x41 / %x61) (%x43 / %x63) !((%x61-7A / %x41-5A / %x30-39 / %x5F))) as str) as tAC
 atomic tAD = (pq ((%x41 / %x61) (%x44 / %x64) !((%x61-7A / %x41-5A / %x30-39 / %x5F))) as str) as tAD
 k = tAB / tABS / tAC / tAD
 entry e: k
}"#;
        assert!(order_warnings(source).is_empty());
    }
}
