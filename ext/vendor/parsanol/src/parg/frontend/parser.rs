//! The PARG parser (rs#298 slice 2): token stream → document tree,
//! structure-parity with the Ruby parser. Slice scope: the structural
//! core — grammar/version, rules and expressions (choice/sequence/
//! repetition/optional/predicates/captures/references, literals,
//! `%x`/`%i`/`%s`/`%p`, brace bodies, atomic rules), entries, and the
//! embedded tests. Bindings blocks, preprocess, tables, and resync
//! are slice 3: the parity test records those fixtures as
//! expected-skips, never as silent passes.

use std::collections::BTreeMap;

use super::{lex, LexError, Token, TokenKind};
use serde::Serialize;

/// A tree node, mirroring the Ruby parser's Node (kind + payloads).
/// Serialization matches `node_to_h` in tools/dump_parg_document.rb
/// EXACTLY: per-kind payload keys, in its order, with explicit nulls
/// (rep's `max: null`) — the parity wire.
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct Node {
    /// The kind: lit / class / category / seq / alt / rep / opt / pred
    /// / cap / ref (the Ruby Node's names).
    pub kind: String,
    /// `lit`: the matched text (unquoted, unescaped).
    pub text: Option<String>,
    /// `lit`: case-insensitive (`%i`).
    pub fold: Option<bool>,
    /// `class`: inclusive codepoint ranges.
    pub ranges: Option<Vec<(u32, u32)>>,
    /// `category`: the general-category code inside `%p{…}`.
    pub code: Option<String>,
    /// `seq`: the juxtaposed children.
    pub items: Option<Vec<Node>>,
    /// `alt`: the ordered branches.
    pub branches: Option<Vec<Node>>,
    /// `rep`: the minimum iteration count.
    pub min: Option<u32>,
    /// `rep`: the maximum (none = unbounded).
    pub max: Option<u32>,
    /// rep / opt / pred / cap: the wrapped expression.
    pub child: Option<Box<Node>>,
    /// `cap`: the capture name; `ref`: the referenced rule.
    pub name: Option<String>,
    /// `pred`: true for `&x`, false for `!x`.
    pub positive: Option<bool>,
    /// `pred`: the behind-guard form (`!<x` / `&<x`).
    pub behind: Option<bool>,
    /// `table`: the table name.
    pub table: Option<String>,
    /// `table`: the column expanded into alternatives.
    pub column: Option<String>,
    /// State atoms: the map key of a `slot.key` path (#644).
    pub key: Option<String>,
    /// `state_copy`: the destination slot (#644).
    pub dst: Option<String>,
    /// State atoms: integer literal (`count` / condition operand) (#644).
    pub int: Option<i64>,
    /// `switch`: the ordered arms (#644).
    pub arms: Option<Vec<SwitchArmNode>>,
}

/// One arm of a state `switch` (#644).
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct SwitchArmNode {
    /// "literal" | "default" | "cond"
    pub kind: String,
    /// literal arm text
    pub value: Option<String>,
    /// condition operator: eq / ne / lt / le / gt / ge
    pub op: Option<String>,
    /// condition operand kind: "text" | "int" | "slot"
    pub operand: Option<String>,
    /// condition text operand
    pub text: Option<String>,
    /// condition integer operand
    pub int: Option<i64>,
    /// condition slot operand
    pub slot: Option<String>,
    /// target rule name
    pub rule: String,
}

impl Node {
    fn leaf(kind: &str) -> Self {
        Node {
            kind: kind.to_string(),
            text: None,
            fold: None,
            ranges: None,
            code: None,
            items: None,
            branches: None,
            min: None,
            max: None,
            child: None,
            name: None,
            positive: None,
            behind: None,
            table: None,
            column: None,
            key: None,
            dst: None,
            int: None,
            arms: None,
        }
    }

    fn with(mut self, set: impl FnOnce(&mut Self)) -> Self {
        set(&mut self);
        self
    }
}

fn seq(items: Vec<Node>) -> Node {
    Node::leaf("seq").with(|n| n.items = Some(items))
}

fn alt(branches: Vec<Node>) -> Node {
    Node::leaf("alt").with(|n| n.branches = Some(branches))
}

fn rep(child: Node, min: u32, max: Option<u32>) -> Node {
    Node::leaf("rep").with(|n| {
        n.min = Some(min);
        n.max = max;
        n.child = Some(Box::new(child));
    })
}

/// A lazy (minimal) repetition node (parsanol-ruby#641): `*?`, `1*?`,
/// `n*m?`, `n?`.
fn lazy_rep(child: Node, min: u32, max: Option<u32>) -> Node {
    Node::leaf("lazy_rep").with(|n| {
        n.min = Some(min);
        n.max = max;
        n.child = Some(Box::new(child));
    })
}

fn opt(child: Node) -> Node {
    Node::leaf("opt").with(|n| n.child = Some(Box::new(child)))
}

/// A lazy optional node: `[? x ]`.
fn lazy_opt(child: Node) -> Node {
    Node::leaf("lazy_opt").with(|n| n.child = Some(Box::new(child)))
}

fn pred(positive: bool, behind: bool, child: Node) -> Node {
    Node::leaf("pred").with(|n| {
        n.positive = Some(positive);
        if behind {
            n.behind = Some(true);
        }
        n.child = Some(Box::new(child));
    })
}

fn cap(name: String, child: Node) -> Node {
    Node::leaf("cap").with(|n| {
        n.name = Some(name);
        n.child = Some(Box::new(child));
    })
}

fn ref_node(name: String) -> Node {
    Node::leaf("ref").with(|n| n.name = Some(name))
}

fn lit_fold(text: String) -> Node {
    Node::leaf("lit").with(|n| {
        n.text = Some(text);
        n.fold = Some(true);
    })
}

fn plain_lit(text: String) -> Node {
    lit_fold(text).with(|n| n.fold = Some(false))
}

fn class_node(ranges: Vec<(u32, u32)>) -> Node {
    Node::leaf("class").with(|n| n.ranges = Some(ranges))
}

fn category(code: String) -> Node {
    Node::leaf("category").with(|n| n.code = Some(code))
}

fn shorthand(letter: String) -> Node {
    Node::leaf("shorthand").with(|n| n.code = Some(letter))
}

fn named_class(name: String) -> Node {
    Node::leaf("named_class").with(|n| n.code = Some(name))
}

fn word_boundary(positive: bool) -> Node {
    Node::leaf("boundary").with(|n| n.positive = Some(positive))
}

/// Apply a `%i` / `%s` case-fold prefix to a primary (parsanol-ruby#642).
fn fold_node(inner: Node, fold: bool) -> Result<Node, ParseError> {
    match inner.kind.as_str() {
        "lit" => {
            let mut node = inner;
            node.fold = Some(fold);
            Ok(node)
        }
        "class" | "category" | "named_class" | "shorthand" => {
            let mut node = inner;
            node.fold = if fold { Some(true) } else { None };
            Ok(node)
        }
        other => Err(ParseError {
            message: format!(
                "case-fold prefix applies to a literal or character class, got {other:?}"
            ),
        }),
    }
}

fn hex_node(spec: &str) -> Result<Node, ParseError> {
    // `%x` was stripped by the lexer: `30-39` | `30` | `30.31.32`.
    let parse = |text: &str| u32::from_str_radix(text, 16).ok();
    let bad = || ParseError {
        message: format!("bad %x spec {spec:?}"),
    };
    if let Some((lo, hi)) = spec.split_once('-') {
        let lo = parse(lo).ok_or_else(bad)?;
        let hi = parse(hi).ok_or_else(bad)?;
        // RFC 5234 value ranges ascend: a descending range would build
        // an inverted class (and panic the class pattern downstream).
        // The fuzzer found this via `%x3a-39` (rs#466).
        if lo > hi {
            return Err(ParseError {
                message: format!("bad %x spec {spec:?}: the range descends ({lo:#x} > {hi:#x})"),
            });
        }
        Ok(class_node(vec![(lo, hi)]))
    } else if spec.contains('.') {
        let mut items = Vec::new();
        for part in spec.split('.') {
            let value = parse(part).ok_or_else(bad)?;
            items.push(class_node(vec![(value, value)]));
        }
        // A dotted sequence is a SEQUENCE of single-codepoint classes.
        Ok(seq(items))
    } else {
        let value = parse(spec).ok_or_else(bad)?;
        Ok(class_node(vec![(value, value)]))
    }
}

fn unquote(quoted: &str) -> Result<String, ParseError> {
    let body = quoted
        .strip_prefix('"')
        .and_then(|rest| rest.strip_suffix('"'))
        .ok_or_else(|| ParseError {
            message: format!("not a quoted string: {quoted:?}"),
        })?;
    let mut out = String::new();
    let mut chars = body.chars();
    while let Some(ch) = chars.next() {
        if ch != '\\' {
            out.push(ch);
            continue;
        }
        match chars.next() {
            Some('"') => out.push('"'),
            Some('\\') => out.push('\\'),
            Some('n') => out.push('\n'),
            Some('t') => out.push('\t'),
            Some('r') => out.push('\r'),
            Some(other) => {
                out.push('\\');
                out.push(other);
            }
            None => out.push('\\'),
        }
    }
    Ok(out)
}

/// One binding: capture -> path, with its type/cardinality and the
/// optional preprocess step name.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct Binding {
    /// The `as` capture the binding reads.
    pub capture: String,
    /// The bound path (`name`, `name[].leaf`).
    pub path: String,
    /// The value type (string/integer/float/boolean).
    #[serde(rename = "type")]
    pub kind: String,
    /// The cardinality (`0..1`, `0..*`, …).
    pub card: Option<String>,
    /// The preprocess step name, when declared.
    pub preprocess: Option<String>,
}

/// One preprocess step. The v1 vocabulary is `table_lookup`;
/// v1.1 (binding_version 2) adds `const_map`, `default_when_absent`,
/// and `rename` — all four ops share the same `{op, table, from, to}`
/// wire shape: `const_map` carries ONE mapping entry per step
/// (a multi-entry source line emits sequential steps, preserving the
/// declared order), `default_when_absent` carries the fill in `to`,
/// and `rename` aligns `from` to `to`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct Step {
    /// The step operation.
    pub op: String,
    /// The table to read (`table_lookup`; empty for the other ops).
    pub table: String,
    /// The key column (`table_lookup`) / mapping source (`const_map`)
    /// / renamed key (`rename`); empty for `default_when_absent`.
    pub from: String,
    /// The value column (`table_lookup`) / mapping target (`const_map`)
    /// / the fill literal (`default_when_absent`) / replacement key
    /// (`rename`).
    pub to: String,
}

/// One embedded test line: kind, its input, and the expectations.
impl Serialize for Node {
    fn serialize<S: serde::Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        use serde::ser::SerializeMap;
        let mut map = serializer.serialize_map(None)?;
        map.serialize_entry("kind", &self.kind)?;
        match self.kind.as_str() {
            "lit" => {
                map.serialize_entry("text", &self.text)?;
                map.serialize_entry("fold", &self.fold)?;
            }
            "class" => {
                map.serialize_entry("ranges", &self.ranges)?;
                if self.fold == Some(true) {
                    map.serialize_entry("fold", &true)?;
                }
            }
            "category" | "named_class" | "shorthand" => {
                map.serialize_entry("code", &self.code)?;
                if self.fold == Some(true) {
                    map.serialize_entry("fold", &true)?;
                }
            }
            "boundary" => map.serialize_entry("positive", &self.positive)?,
            "seq" => map.serialize_entry("items", &self.items)?,
            "alt" => map.serialize_entry("branches", &self.branches)?,
            "rep" | "lazy_rep" => {
                map.serialize_entry("min", &self.min)?;
                map.serialize_entry("max", &self.max)?;
                map.serialize_entry("child", &self.child)?;
            }
            "opt" | "lazy_opt" => map.serialize_entry("child", &self.child)?,
            "pred" => {
                map.serialize_entry("positive", &self.positive)?;
                if self.behind == Some(true) {
                    map.serialize_entry("behind", &true)?;
                }
                map.serialize_entry("child", &self.child)?;
            }
            "cap" => {
                map.serialize_entry("name", &self.name)?;
                map.serialize_entry("child", &self.child)?;
            }
            "ref" => map.serialize_entry("name", &self.name)?,
            "table" => {
                map.serialize_entry("table", &self.table)?;
                map.serialize_entry("column", &self.column)?;
            }
            "state_scope" => map.serialize_entry("child", &self.child)?,
            "set" => {
                map.serialize_entry("slot", &self.name)?;
                map.serialize_entry("key", &self.key)?;
                map.serialize_entry("value", &self.text)?;
                map.serialize_entry("child", &self.child)?;
            }
            "state_push" => {
                map.serialize_entry("slot", &self.name)?;
                map.serialize_entry("value", &self.text)?;
                map.serialize_entry("child", &self.child)?;
            }
            "state_pop" | "state_peek" | "state_shift" | "state_inc" | "state_dec" => {
                map.serialize_entry("slot", &self.name)?;
            }
            "state_count" => {
                map.serialize_entry("slot", &self.name)?;
                map.serialize_entry("value", &self.int)?;
            }
            "state_copy" => {
                map.serialize_entry("src", &self.name)?;
                map.serialize_entry("dst", &self.dst)?;
            }
            "state_eq" => {
                map.serialize_entry("slot", &self.name)?;
                map.serialize_entry("key", &self.key)?;
                map.serialize_entry("value", &self.text)?;
            }
            "state_match" => {
                map.serialize_entry("slot", &self.name)?;
                map.serialize_entry("key", &self.key)?;
            }
            "switch" => {
                map.serialize_entry("slot", &self.name)?;
                map.serialize_entry("key", &self.key)?;
                let arms: Vec<serde_json::Value> = self
                    .arms
                    .as_deref()
                    .unwrap_or_default()
                    .iter()
                    .map(|arm| {
                        serde_json::json!({
                            "type": arm.kind,
                            "value": arm.value,
                            "op": arm.op,
                            "operand": arm.operand,
                            "text": arm.text,
                            "int": arm.int,
                            "slot": arm.slot,
                            "rule": arm.rule,
                        })
                    })
                    .collect();
                map.serialize_entry("arms", &arms)?;
            }
            _ => {}
        }
        map.end()
    }
}

/// One embedded test line: kind, its input, and the expectations.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct TestLine {
    /// accept / reject / capture / example / shape.
    pub kind: String,
    /// The named entry the test rides, if declared.
    pub entry: Option<String>,
    /// The test input (unescaped).
    pub input: String,
    /// The capture/example expectations; `{}` when the line has none.
    pub expect: serde_json::Value,
}

/// The parsed document: the structural fields the Ruby parser's
/// Document carries (the parity wire).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Default)]
pub struct Document {
    /// `grammar NAME version …`'s name.
    pub grammar_name: String,
    /// The quoted version string.
    pub version: String,
    /// `entry NAME: rule` declarations, in order.
    pub entries: Vec<(String, String)>,
    /// Every embedded test line, in order.
    pub tests: Vec<TestLine>,
    /// Rules in declaration order (the Ruby hash preserves it).
    /// Rules in declaration order (the Ruby hash preserves it).
    pub rules: Vec<(String, Node)>,
    /// `bindings RULE { … }` sections, keyed by rule.
    pub bindings: BTreeMap<String, Vec<Binding>>,
    /// `preprocess NAME { … }` sections, keyed by name.
    pub preprocess: BTreeMap<String, Vec<Step>>,
    /// `resync RULE = pattern` declarations, keyed by rule.
    pub resyncs: BTreeMap<String, Node>,
    /// Top-level `use NAME` imports.
    pub uses: Vec<String>,
    /// The `skip = …` declaration's expression, when present.
    pub skip_declaration: Option<Box<Node>>,
    /// The `capture:` name on the skip declaration, when present.
    pub skip_capture: Option<String>,
}

/// A parse failure: what and (loosely) where.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ParseError {
    /// The human message, matching the Ruby parser's tone.
    pub message: String,
}

impl std::fmt::Display for ParseError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "{}", self.message)
    }
}

impl std::error::Error for ParseError {}

impl From<LexError> for ParseError {
    fn from(err: LexError) -> Self {
        ParseError {
            message: format!("{err}"),
        }
    }
}

/// What the file parser produces: document, atomic names, docs, mode,
/// glue names. Glue rides the private tuple (never a public struct):
/// adding to an exhaustively-constructible pub struct is a semver
/// major, and the declaration is compile-time-only (ruby#364).
type ParsedFile = (
    Document,
    Vec<String>,
    BTreeMap<String, String>,
    Option<String>,
    Vec<String>,
    StateDeclarations,
);

/// Declared PARG state slots (#644): the raw type spelling per slot
/// (the envelope's historical "states" map), the canonical kind used
/// by compile-time validation, and the declared default values.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct StateDeclarations {
    /// slot name -> raw declared type spelling ("string", "symbol", ...)
    pub states: BTreeMap<String, String>,
    /// slot name -> canonical kind ("string" | "stack" | "counter" | "map")
    pub kinds: BTreeMap<String, String>,
    /// slot name -> declared default value
    pub defaults: BTreeMap<String, crate::portable::grammar::StateDefaultValue>,
}

impl StateDeclarations {
    /// Whether no state slots/patterns are declared.
    pub fn is_empty(&self) -> bool {
        self.states.is_empty() && self.defaults.is_empty()
    }
}

/// The parse output that compiles from: the parity document plus the
/// out-of-band facts the envelope and the compiler need (atomic rule
/// names, the file's own entries, rule docs, and the source text).
/// Fields live here rather than on the public `Document` — adding to
/// an exhaustively-constructible pub struct is a semver major.
#[derive(Debug, Clone, PartialEq)]
pub struct ParsedSource {
    /// The parity document.
    pub document: Document,
    /// `atomic NAME = …` rule names, in declaration order.
    pub atomic_rules: Vec<String>,
    /// The entries this file declared (import merging adds more).
    pub own_entries: Vec<String>,
    /// `##` doc comments by rule name (the LSP hover contract).
    pub docs: BTreeMap<String, String>,
    /// The verbatim source (the envelope carries it + its hash).
    pub source: String,
}

/// Parse PARG source into the parity document.
pub fn parse(source: &str) -> Result<Document, ParseError> {
    Ok(parse_grammar(source)?.document)
}

/// Parse PARG source into everything the compiler and envelope need,
/// plus the header's `mode` declaration (ruby#304: `"modern"`; none
/// for classic grammars). The mode rides beside the parse output —
/// a field on the public ParsedSource would break exhaustive
/// literals (semver major).
pub fn parse_grammar_with_mode(source: &str) -> Result<(ParsedSource, Option<String>), ParseError> {
    parse_grammar_mode(source)
}

/// The glue-carrying parse (parsanol-ruby#364): the declared glue
/// names ride the tuple for the same reason mode does — a field on
/// the public structs is a semver major, and the declaration is
/// compile-time-only.
pub fn parse_grammar_with_glue(
    source: &str,
) -> Result<(ParsedSource, Option<String>, Vec<String>), ParseError> {
    parse_grammar_mode_glue(source)
}

/// The state-declaration-carrying parse (#644): the declared state
/// slots/defaults ride the tuple like mode and glue (never a public
/// Document field — semver).
pub fn parse_grammar_with_state(
    source: &str,
) -> Result<(ParsedSource, Option<String>, Vec<String>, StateDeclarations), ParseError> {
    parse_grammar_mode_glue_state(source)
}

/// The document plus its `atomic` rule names (the slice-4b shape).
pub fn parse_with_atomic(source: &str) -> Result<(Document, Vec<String>), ParseError> {
    parse_grammar(source).map(|parsed| (parsed.document, parsed.atomic_rules))
}

/// Parse PARG source into everything the compiler and envelope need.
pub fn parse_grammar(source: &str) -> Result<ParsedSource, ParseError> {
    Ok(parse_grammar_mode(source)?.0)
}

/// The mode-bearing inner parse (the public variants shape their own
/// returns).
pub(crate) fn parse_grammar_mode(
    source: &str,
) -> Result<(ParsedSource, Option<String>), ParseError> {
    parse_grammar_mode_glue(source).map(|(parsed, mode, _glue_rules)| (parsed, mode))
}

/// The glue-carrying parse (parsanol-ruby#364): the glue names ride
/// the tuple for the same reason mode does — a field on the public
/// structs is a semver major, and the declaration is compile-time-only
/// (the artifact's atoms are ordinary either way).
pub(crate) fn parse_grammar_mode_glue(
    source: &str,
) -> Result<(ParsedSource, Option<String>, Vec<String>), ParseError> {
    parse_grammar_mode_glue_state(source)
        .map(|(parsed, mode, glue_rules, _states)| (parsed, mode, glue_rules))
}

pub(crate) fn parse_grammar_mode_glue_state(
    source: &str,
) -> Result<(ParsedSource, Option<String>, Vec<String>, StateDeclarations), ParseError> {
    let tokens = lex(source)?;
    let (document, atomic_rules, docs, mode, glue_rules, states) = Parser::new(tokens).file()?;
    let own_entries = document
        .entries
        .iter()
        .map(|(name, _)| name.clone())
        .collect();
    Ok((
        ParsedSource {
            document,
            atomic_rules,
            own_entries,
            docs,
            source: source.to_string(),
        },
        mode,
        glue_rules,
        states,
    ))
}

struct Parser {
    tokens: Vec<Token>,
    pos: usize,
}

impl Parser {
    fn new(tokens: Vec<Token>) -> Self {
        Parser { tokens, pos: 0 }
    }

    fn peek(&self) -> Option<&Token> {
        self.tokens.get(self.pos)
    }

    fn peek_at(&self, ahead: usize) -> Option<&Token> {
        self.tokens.get(self.pos + ahead)
    }

    fn is_punct(&self, char: &str) -> bool {
        self.peek()
            .is_some_and(|t| t.kind == TokenKind::Punct && t.value == char)
    }

    fn bump(&mut self) -> Option<Token> {
        let token = self.tokens.get(self.pos).cloned();
        if token.is_some() {
            self.pos += 1;
        }
        token
    }

    fn accept_newline(&mut self) -> bool {
        if self.peek().map(|t| t.kind) == Some(TokenKind::Newline) {
            self.pos += 1;
            true
        } else {
            false
        }
    }

    fn skip_blank(&mut self) {
        while self.accept_newline() {}
    }

    fn expect_punct(&mut self, char: &str) -> Result<(), ParseError> {
        if self.is_punct(char) {
            self.pos += 1;
            Ok(())
        } else {
            Err(ParseError {
                message: format!(
                    "expected {char:?}, got {:?}",
                    self.peek()
                        .map(|t| (t.kind.as_ruby_name(), t.value.clone()))
                ),
            })
        }
    }

    fn expect_ident(&mut self) -> Result<String, ParseError> {
        if self.peek().map(|t| t.kind) == Some(TokenKind::Ident) {
            let name = self.peek().unwrap().value.clone();
            self.pos += 1;
            Ok(name)
        } else {
            Err(ParseError {
                message: format!(
                    "expected identifier, got {:?}",
                    self.peek()
                        .map(|t| (t.kind.as_ruby_name(), t.value.clone()))
                ),
            })
        }
    }

    fn expect_keyword(&mut self, keyword: &str) -> Result<(), ParseError> {
        let got = self.expect_ident()?;
        if got == keyword {
            Ok(())
        } else {
            Err(ParseError {
                message: format!("expected keyword {keyword:?}, got {got:?}"),
            })
        }
    }

    fn expect_arrow(&mut self) -> Result<(), ParseError> {
        if self.peek().map(|t| t.kind) == Some(TokenKind::Arrow) {
            self.pos += 1;
            Ok(())
        } else {
            Err(ParseError {
                message: format!(
                    "expected \"->\", got {:?}",
                    self.peek()
                        .map(|t| (t.kind.as_ruby_name(), t.value.clone()))
                ),
            })
        }
    }

    fn expect_string(&mut self) -> Result<String, ParseError> {
        if self.peek().map(|t| t.kind) == Some(TokenKind::Str) {
            let value = self.peek().unwrap().value.clone();
            self.pos += 1;
            Ok(value)
        } else {
            Err(ParseError {
                message: format!(
                    "expected string, got {:?}",
                    self.peek()
                        .map(|t| (t.kind.as_ruby_name(), t.value.clone()))
                ),
            })
        }
    }

    /// The header's edition spellings: the bare numbers are canonical
    /// (Rust's Cargo.toml model); the quoted forms stay accepted as
    /// aliases for grammars written before the numeric surface.
    /// Returns the canonical level, "v1"/"v2" — everything downstream
    /// sees only those.
    fn edition_value(&mut self) -> Result<String, ParseError> {
        let raw = match self.peek().map(|t| t.kind) {
            Some(TokenKind::Num) => self.bump().expect("peeked").value,
            Some(TokenKind::Str) => unquote(&self.bump().expect("peeked").value)?,
            _ => {
                return Err(ParseError {
                    message: "edition must be the number 2 or the quoted alias \"v2\"".to_string(),
                })
            }
        };
        match raw.as_str() {
            "2" | "v2" => Ok("v2".to_string()),
            other => Err(ParseError {
                message: format!(
                    "edition {other:?} is not supported -- edition 1 was removed; \
                     write edition \"v2\" (named trees + spans)"
                ),
            }),
        }
    }

    fn file(&mut self) -> Result<ParsedFile, ParseError> {
        let mut document = Document::default();
        let mut document_docs = BTreeMap::new();
        let mut atomic_rules = Vec::new();
        let mut glue_rules = Vec::new();
        let mut states = StateDeclarations::default();
        let mut mode = None;
        // Top-level items: `##` doc comments and `use` imports precede
        // the grammar block.
        loop {
            self.skip_blank();
            match self.peek().map(|t| t.kind) {
                Some(TokenKind::Doc) => {
                    self.bump();
                }
                Some(TokenKind::Ident)
                    if self.peek().map(|t| t.value.clone()) == Some("use".to_string()) =>
                {
                    self.bump();
                    let name = self.expect_ident()?;
                    document.uses.push(name);
                }
                _ => break,
            }
        }
        self.expect_keyword("grammar")?;
        document.grammar_name = self.expect_ident()?;
        self.expect_keyword("version")?;
        document.version = unquote(&self.expect_string()?)?;
        // `edition` — the language edition (ruby#304, ruby#357's
        // consolidation; Rust's Cargo.toml `edition` is the model):
        // edition 2 = fully named trees + explicit spans, and the ONLY
        // edition (edition 1 was removed). The edition is canonicalized
        // here — everything downstream only ever sees "v2". The
        // pre-1.3.113 `mode` alias was removed (the owner's
        // 2026-10-31 ruling): the header fails with the fix named.
        let keyword = self.peek().map(|t| t.value.clone());
        if self.peek().map(|t| t.kind) == Some(TokenKind::Ident) {
            match keyword.as_deref() {
                Some("edition") => {
                    self.bump();
                    mode = Some(self.edition_value()?);
                }
                Some("mode") => {
                    return Err(ParseError {
                        message: "the grammar header keyword is edition; mode (the \
                                  pre-1.3.113 alias) was removed — write edition \"v2\""
                            .to_string(),
                    });
                }
                _ => {}
            }
        }
        self.expect_punct("{")?;
        self.block(
            &mut document,
            &mut document_docs,
            &mut atomic_rules,
            &mut glue_rules,
            &mut Vec::new(),
            &mut states,
        )?;
        self.skip_blank();
        Ok((
            document,
            atomic_rules,
            document_docs,
            mode,
            glue_rules,
            states,
        ))
    }

    #[allow(clippy::too_many_arguments)]
    fn block(
        &mut self,
        document: &mut Document,
        document_docs: &mut BTreeMap<String, String>,
        atomic_rules: &mut Vec<String>,
        glue_rules: &mut Vec<String>,
        docs: &mut Vec<String>,
        states: &mut StateDeclarations,
    ) -> Result<(), ParseError> {
        loop {
            self.skip_blank();
            let Some(token) = self.peek().cloned() else {
                return Err(ParseError {
                    message: "unterminated grammar block".to_string(),
                });
            };
            match token.kind {
                TokenKind::Punct if token.value == "}" => {
                    self.pos += 1;
                    return Ok(());
                }
                TokenKind::Doc => {
                    self.bump();
                    let stripped = token
                        .value
                        .strip_prefix("##")
                        .unwrap_or(&token.value)
                        .strip_prefix(' ')
                        .unwrap_or(token.value.strip_prefix("##").unwrap_or(&token.value));
                    docs.push(stripped.to_string());
                }
                TokenKind::Ident => match token.value.as_str() {
                    "entry" => {
                        docs.clear();
                        self.entry(document)?;
                    }
                    "test" => {
                        docs.clear();
                        self.test(document)?;
                    }
                    "bindings" => {
                        docs.clear();
                        self.bindings_block(document)?;
                    }
                    "preprocess" => {
                        docs.clear();
                        self.preprocess_block(document)?;
                    }
                    "resync" => {
                        docs.clear();
                        self.resync_rule(document)?;
                    }
                    "glue" => {
                        docs.clear();
                        self.glue_names(glue_rules)?;
                    }
                    "state" => {
                        docs.clear();
                        self.state_declaration(states)?;
                    }
                    "render" | "derive" | "import" => {
                        // No corpus fixture exercises these; recognized
                        // and skipped.
                        self.skip_construct()?;
                    }
                    _ => {
                        let (name, atomic) = self.rule(document)?;
                        if !docs.is_empty() {
                            document_docs.entry(name.clone()).or_insert(docs.join("\n"));
                            docs.clear();
                        }
                        if atomic {
                            atomic_rules.push(name);
                        }
                    }
                },
                _ => {
                    let previous = if self.pos >= 2 {
                        self.tokens
                            .get(self.pos - 2)
                            .map(|t| format!("{} {:?}", t.kind.as_ruby_name(), t.value))
                            .unwrap_or_default()
                    } else {
                        String::new()
                    };
                    return Err(ParseError {
                        message: format!(
                            "unexpected {} {:?} in block (after {})",
                            token.kind.as_ruby_name(),
                            token.value,
                            previous
                        ),
                    });
                }
            }
        }
    }

    /// `glue <rule> [<rule>…]` (parsanol-ruby#364): names rules whose
    /// references edition 2 never wraps. Same-line names accumulate;
    /// the declaration may appear any number of times.
    fn glue_names(&mut self, glue_rules: &mut Vec<String>) -> Result<(), ParseError> {
        self.pos += 1; // the `glue` keyword
        let mut names = Vec::new();
        while matches!(self.peek().map(|t| t.kind), Some(TokenKind::Ident)) {
            names.push(self.expect_ident()?);
        }
        if names.is_empty() {
            return Err(ParseError {
                message: "glue must name at least one rule".to_string(),
            });
        }
        glue_rules.extend(names);
        Ok(())
    }

    /// `state <slot>: <type> [= <default>]` (#644): a typed state-slot
    /// declaration with an optional initial value.
    fn state_declaration(&mut self, states: &mut StateDeclarations) -> Result<(), ParseError> {
        self.pos += 1; // the `state` keyword
        let slot = self.expect_ident()?;
        if states.states.contains_key(&slot) {
            return Err(ParseError {
                message: format!("duplicate state declaration for {slot:?}"),
            });
        }
        self.expect_punct(":")?;
        let type_name = self.expect_ident()?;
        let kind = match type_name.as_str() {
            "string" | "text" | "symbol" => "string",
            "stack" => "stack",
            "counter" => "counter",
            "map" => "map",
            other => {
                return Err(ParseError {
                    message: format!(
                        "unknown state slot type {other:?} for {slot:?} \
                         (use string, stack, counter, or map)"
                    ),
                })
            }
        };
        states.states.insert(slot.clone(), type_name);
        states.kinds.insert(slot.clone(), kind.to_string());
        if self.is_punct("=") {
            self.pos += 1;
            let value = self.state_default(kind, &slot)?;
            states.defaults.insert(slot, value);
        }
        Ok(())
    }

    fn state_default(
        &mut self,
        kind: &str,
        slot: &str,
    ) -> Result<crate::portable::grammar::StateDefaultValue, ParseError> {
        use crate::portable::grammar::StateDefaultValue;
        match kind {
            "string" => {
                if self.peek().map(|t| t.kind) != Some(TokenKind::Str) {
                    return Err(ParseError {
                        message: format!("state {slot:?}: string default must be a quoted string"),
                    });
                }
                let value = unquote(&self.bump().expect("peeked").value)?;
                Ok(StateDefaultValue::Text(value))
            }
            "counter" => {
                let mut negative = false;
                if self.is_punct("-") {
                    self.pos += 1;
                    negative = true;
                }
                let value = self.counter_integer(slot)?;
                Ok(StateDefaultValue::Counter(if negative {
                    -value
                } else {
                    value
                }))
            }
            "stack" => {
                self.expect_punct("[")?;
                let mut values = Vec::new();
                self.skip_blank();
                while !self.is_punct("]") {
                    if self.peek().map(|t| t.kind) != Some(TokenKind::Str) {
                        return Err(ParseError {
                            message: format!(
                                "state {slot:?}: stack default entries must be quoted strings"
                            ),
                        });
                    }
                    values.push(unquote(&self.bump().expect("peeked").value)?);
                    self.skip_blank();
                    if self.is_punct(",") {
                        self.pos += 1;
                    }
                    self.skip_blank();
                }
                self.expect_punct("]")?;
                Ok(StateDefaultValue::Stack(values))
            }
            "map" => {
                self.expect_punct("{")?;
                let mut entries = BTreeMap::new();
                self.skip_blank();
                while !self.is_punct("}") {
                    if self.peek().map(|t| t.kind) != Some(TokenKind::Str) {
                        return Err(ParseError {
                            message: format!(
                                "state {slot:?}: map default keys must be quoted strings"
                            ),
                        });
                    }
                    let key = unquote(&self.bump().expect("peeked").value)?;
                    self.expect_punct(":")?;
                    if self.peek().map(|t| t.kind) != Some(TokenKind::Str) {
                        return Err(ParseError {
                            message: format!(
                                "state {slot:?}: map default values must be quoted strings"
                            ),
                        });
                    }
                    let value = unquote(&self.bump().expect("peeked").value)?;
                    entries.insert(key, value);
                    self.skip_blank();
                    if self.is_punct(",") {
                        self.pos += 1;
                    }
                    self.skip_blank();
                }
                self.expect_punct("}")?;
                Ok(StateDefaultValue::Map(entries))
            }
            other => Err(ParseError {
                message: format!("state {slot:?}: unknown state kind {other:?}"),
            }),
        }
    }

    fn counter_integer(&mut self, slot: &str) -> Result<i64, ParseError> {
        let Some(token) = self.peek().cloned() else {
            return Err(ParseError {
                message: format!("state {slot:?}: counter value must be an integer"),
            });
        };
        if token.kind != TokenKind::Num {
            return Err(ParseError {
                message: format!("state {slot:?}: counter value must be an integer"),
            });
        }
        self.pos += 1;
        token.value.parse::<i64>().map_err(|_| ParseError {
            message: format!("state {slot:?}: counter value {} overflows", token.value),
        })
    }

    fn signed_integer(&mut self) -> Result<i64, ParseError> {
        let mut negative = false;
        if self.is_punct("-") {
            self.pos += 1;
            negative = true;
        }
        let Some(token) = self.peek().cloned() else {
            return Err(ParseError {
                message: "expected an integer".to_string(),
            });
        };
        if token.kind != TokenKind::Num {
            return Err(ParseError {
                message: format!("expected an integer, got {:?}", token.value),
            });
        }
        self.pos += 1;
        let value = token.value.parse::<i64>().map_err(|_| ParseError {
            message: format!("integer {} overflows", token.value),
        })?;
        Ok(if negative { -value } else { value })
    }

    fn entry(&mut self, document: &mut Document) -> Result<(), ParseError> {
        self.bump();
        let name = self.expect_ident()?;
        self.expect_punct(":")?;
        let rule = self.expect_ident()?;
        document.entries.push((name, rule));
        Ok(())
    }

    fn test(&mut self, document: &mut Document) -> Result<(), ParseError> {
        self.bump();
        // `test NAME { … }` associates the tests with entry NAME; an
        // explicit `entry X` line inside overrides it.
        let mut entry: Option<String> = if self.peek().map(|t| t.kind) == Some(TokenKind::Ident) {
            Some(self.expect_ident()?)
        } else {
            None
        };
        self.expect_punct("{")?;
        loop {
            self.skip_blank();
            let Some(token) = self.peek().cloned() else {
                return Err(ParseError {
                    message: "unterminated test block".to_string(),
                });
            };
            match token.kind {
                TokenKind::Punct if token.value == "}" => {
                    self.pos += 1;
                    return Ok(());
                }
                TokenKind::Ident if token.value == "entry" => {
                    self.bump();
                    entry = Some(self.expect_ident()?);
                }
                TokenKind::Ident => {
                    let kind = token.value.clone();
                    self.bump();
                    let input = unquote(&self.expect_string()?)?;
                    // capture/example/shape carry expectations — any
                    // value form: `{ … }`, a bare `[ … ]` tree, or a
                    // plain string. accept/reject carry none.
                    let expects_value = matches!(kind.as_str(), "capture" | "example" | "shape");
                    let starts_value = self
                        .peek()
                        .map(|t| {
                            matches!(t.kind, TokenKind::Str | TokenKind::Num)
                                || self.is_punct("[")
                                || self.is_punct("{")
                                || self.is_punct("-")
                        })
                        .unwrap_or(false);
                    let expect = if expects_value && starts_value {
                        self.expect_value()?
                    } else {
                        serde_json::Value::Object(serde_json::Map::new())
                    };
                    document.tests.push(TestLine {
                        kind,
                        entry: entry.clone(),
                        input,
                        expect,
                    });
                }
                _ => {
                    return Err(ParseError {
                        message: format!("unexpected {} in test", token.kind.as_ruby_name()),
                    })
                }
            }
        }
    }

    fn expect_pairs(&mut self) -> Result<serde_json::Value, ParseError> {
        let mut map = serde_json::Map::new();
        loop {
            self.skip_blank();
            if self.is_punct("}") {
                return Ok(serde_json::Value::Object(map));
            }
            let key = self.expect_ident()?;
            self.expect_punct(":")?;
            let value = self.expect_value()?;
            map.insert(key, value);
            self.skip_blank();
            if self.is_punct(",") {
                self.pos += 1;
            }
        }
    }

    fn expect_value(&mut self) -> Result<serde_json::Value, ParseError> {
        self.skip_blank();
        // A negative expectation: the lexer emits `-` and `2.5` apart.
        let mut negative = false;
        if self.is_punct("-") && self.peek_at(1).map(|t| t.kind) == Some(TokenKind::Num) {
            self.pos += 1;
            negative = true;
        }
        let Some(token) = self.peek().cloned() else {
            return Err(ParseError {
                message: "unexpected end of value".to_string(),
            });
        };
        match token.kind {
            TokenKind::Str => {
                self.pos += 1;
                Ok(serde_json::Value::String(unquote(&token.value)?))
            }
            TokenKind::Num => {
                self.pos += 1;
                // Test expectations carry floats as `1.5` — the lexer's
                // `\d+` splits them; rejoin the fractional part.
                let mut text = token.value.clone();
                if self.is_punct(".") && self.peek_at(1).map(|t| t.kind) == Some(TokenKind::Num) {
                    self.pos += 1;
                    text.push('.');
                    text.push_str(&self.peek().unwrap().value);
                    self.pos += 1;
                }
                if negative {
                    text.insert(0, '-');
                }
                let number: serde_json::Number = if text.contains('.') {
                    let float = text.parse::<f64>().map_err(|_| ParseError {
                        message: format!("bad number {text}"),
                    })?;
                    serde_json::Number::from_f64(float).ok_or_else(|| ParseError {
                        message: format!("bad number {text}"),
                    })?
                } else {
                    text.parse().map_err(|_| ParseError {
                        message: format!("bad number {text}"),
                    })?
                };
                Ok(serde_json::Value::Number(number))
            }
            TokenKind::Ident => match token.value.as_str() {
                "true" => {
                    self.pos += 1;
                    Ok(serde_json::Value::Bool(true))
                }
                "false" => {
                    self.pos += 1;
                    Ok(serde_json::Value::Bool(false))
                }
                "null" => {
                    self.pos += 1;
                    Ok(serde_json::Value::Null)
                }
                other => Err(ParseError {
                    message: format!("unexpected value {other:?}"),
                }),
            },
            TokenKind::Punct if token.value == "[" => {
                self.pos += 1;
                let mut items = Vec::new();
                loop {
                    self.skip_blank();
                    if self.is_punct("]") {
                        self.pos += 1;
                        break;
                    }
                    items.push(self.expect_value()?);
                    self.skip_blank();
                    if self.is_punct(",") {
                        self.pos += 1;
                    }
                }
                Ok(serde_json::Value::Array(items))
            }
            TokenKind::Punct if token.value == "{" => {
                self.pos += 1;
                let value = self.expect_pairs()?;
                self.expect_punct("}")?;
                Ok(value)
            }
            _ => Err(ParseError {
                message: format!(
                    "unexpected {} {:?} in value (after {:?}; upcoming: {}; pos={})",
                    token.kind.as_ruby_name(),
                    token.value,
                    self.tokens
                        .get(self.pos.saturating_sub(1))
                        .map(|t| format!("{} {:?}", t.kind.as_ruby_name(), t.value))
                        .unwrap_or_else(|| "start".to_string()),
                    self.tokens
                        .iter()
                        .skip(self.pos)
                        .take(4)
                        .map(|t| format!("{} {:?}", t.kind.as_ruby_name(), t.value))
                        .collect::<Vec<_>>()
                        .join(", "),
                    self.pos,
                ),
            }),
        }
    }

    fn bindings_block(&mut self, document: &mut Document) -> Result<(), ParseError> {
        self.bump(); // bindings
        let rule = self.expect_ident()?;
        self.expect_punct("{")?;
        let mut list = Vec::new();
        loop {
            self.skip_blank();
            if self.is_punct("}") {
                self.pos += 1;
                break;
            }
            let capture = self.expect_ident()?;
            self.expect_arrow()?;
            let path = self.path_string()?;
            let mut binding = Binding {
                capture,
                path,
                kind: "string".to_string(),
                card: None,
                preprocess: None,
            };
            if self.is_punct("(") {
                self.pos += 1;
                binding.kind = self.expect_ident()?;
                if self.is_punct(",") {
                    self.pos += 1;
                    binding.card = Some(self.cardinality()?);
                }
                self.expect_punct(")")?;
            }
            if self.peek().map(|t| t.kind) == Some(TokenKind::Ident)
                && self.peek().map(|t| t.value.clone()) == Some("preprocess".to_string())
            {
                self.bump();
                self.expect_punct(":")?;
                binding.preprocess = Some(self.expect_ident()?);
            }
            list.push(binding);
        }
        document.bindings.insert(rule, list);
        Ok(())
    }

    /// A binding path: `name` with `.name` and `[]` segments, as text.
    fn path_string(&mut self) -> Result<String, ParseError> {
        let mut path = self.expect_ident()?;
        loop {
            if self.is_punct(".") {
                self.pos += 1;
                path.push('.');
                path.push_str(&self.expect_ident()?);
            } else if self.is_punct("[") {
                self.pos += 1;
                self.expect_punct("]")?;
                path.push_str("[]");
            } else {
                break;
            }
        }
        Ok(path)
    }

    fn cardinality(&mut self) -> Result<String, ParseError> {
        let mut card = String::new();
        loop {
            match self.peek() {
                Some(token) if token.kind == TokenKind::Num => {
                    card.push_str(&token.value);
                    self.pos += 1;
                }
                Some(token)
                    if token.kind == TokenKind::Punct
                        && (token.value == "." || token.value == "*") =>
                {
                    card.push_str(&token.value);
                    self.pos += 1;
                }
                _ => break,
            }
        }
        Ok(card)
    }

    fn preprocess_block(&mut self, document: &mut Document) -> Result<(), ParseError> {
        self.bump(); // preprocess
        let name = self.expect_ident()?;
        self.expect_punct("{")?;
        let mut steps = Vec::new();
        loop {
            self.skip_blank();
            if self.is_punct("}") {
                self.pos += 1;
                break;
            }
            let op = self.expect_ident()?;
            let step = match op.as_str() {
                "table_lookup" => {
                    let table = self.expect_ident()?;
                    let from = self.expect_ident()?;
                    self.expect_arrow()?;
                    let to = self.expect_ident()?;
                    Step {
                        op,
                        table,
                        from,
                        to,
                    }
                }
                // One mapping entry per step; the reference compiler
                // emits the same sequence from the multi-entry line.
                "const_map" => {
                    let mut emitted = Vec::new();
                    loop {
                        let key = self.expect_preprocess_literal()?;
                        self.expect_arrow()?;
                        let value = self.expect_preprocess_literal()?;
                        emitted.push(Step {
                            op: op.clone(),
                            table: String::new(),
                            from: key,
                            to: value,
                        });
                        if !self.accept_punct(",") {
                            break;
                        }
                        self.skip_blank();
                    }
                    steps.extend(emitted);
                    continue;
                }
                "default_when_absent" => {
                    let to = self.expect_preprocess_literal()?;
                    Step {
                        op,
                        table: String::new(),
                        from: String::new(),
                        to,
                    }
                }
                "rename" => {
                    let from = self.expect_ident()?;
                    self.expect_arrow()?;
                    let to = self.expect_ident()?;
                    Step {
                        op,
                        table: String::new(),
                        from,
                        to,
                    }
                }
                other => {
                    return Err(ParseError {
                        message: format!("unknown preprocess op {other:?}"),
                    })
                }
            };
            steps.push(step);
        }
        document.preprocess.insert(name, steps);
        Ok(())
    }

    /// A preprocess literal: a quoted string (unquoted), a bare
    /// identifier, or a number kept as its string form — the
    /// vocabulary is string-valued.
    fn expect_preprocess_literal(&mut self) -> Result<String, ParseError> {
        match self.peek().map(|t| t.kind) {
            Some(TokenKind::Str) => {
                let token = self.bump().unwrap();
                unquote(&token.value)
            }
            Some(TokenKind::Istring | TokenKind::Sstring) => {
                let token = self.bump().unwrap();
                // %i/%s values arrive without their prefix but still
                // quoted; strip the quotes the same way unquote does.
                unquote(&format!("\"{}\"", token.value))
            }
            Some(TokenKind::Ident) => self.expect_ident(),
            Some(TokenKind::Num) => {
                let token = self.bump().unwrap();
                Ok(token.value)
            }
            other => Err(ParseError {
                message: format!(
                    "expected a preprocess literal, got {:?}",
                    other.map(|k| k.as_ruby_name())
                ),
            }),
        }
    }

    fn accept_punct(&mut self, char: &str) -> bool {
        if self.is_punct(char) {
            self.pos += 1;
            true
        } else {
            false
        }
    }

    fn resync_rule(&mut self, document: &mut Document) -> Result<(), ParseError> {
        self.bump(); // resync
        let rule = self.expect_ident()?;
        self.expect_punct("=")?;
        let pattern = self.line_expression()?.ok_or_else(|| ParseError {
            message: "resync pattern is empty".to_string(),
        })?;
        document.resyncs.insert(rule, pattern);
        self.accept_newline();
        Ok(())
    }

    /// Slice-3 constructs: skip to the matching closing brace.
    fn skip_construct(&mut self) -> Result<(), ParseError> {
        let mut depth = 0usize;
        loop {
            let Some(token) = self.bump() else {
                return Err(ParseError {
                    message: "unterminated construct".to_string(),
                });
            };
            if token.kind == TokenKind::Punct {
                match token.value.as_str() {
                    "{" => depth += 1,
                    "}" => {
                        depth -= 1;
                        if depth == 0 {
                            return Ok(());
                        }
                    }
                    _ => {}
                }
            }
        }
    }

    fn rule(&mut self, document: &mut Document) -> Result<(String, bool), ParseError> {
        let first = self.expect_ident()?;
        if self.is_punct("=") {
            self.pos += 1;
            // `skip = X` is the skip DECLARATION, not a rule named
            // skip: the Ruby document carries no `skip` rule, and the
            // referenced rule re-attaches at the END of the rules
            // list (the observed wire). The declaration's own
            // semantics (injection, capture mode) are slice 3.
            if first == "skip" {
                let body = self.line_expression()?;
                if self.peek().map(|t| t.kind) == Some(TokenKind::Ident)
                    && self.peek().map(|t| t.value.clone()) == Some("capture".to_string())
                    && self.peek_at(1).map(|t| t.value.clone()) == Some(":".to_string())
                {
                    self.pos += 2;
                    document.skip_capture = Some(self.expect_ident()?);
                }
                if let Some(node) = body {
                    // The re-attach quirk: a skip REFERENCE moves its
                    // rule to the end of the list (the Ruby wire).
                    if node.kind == "ref" {
                        if let Some(target) = &node.name {
                            if let Some(index) =
                                document.rules.iter().position(|(n, _)| n == target)
                            {
                                let rule = document.rules.remove(index);
                                document.rules.push(rule);
                            }
                        }
                    }
                    document.skip_declaration = Some(Box::new(node));
                }
                self.accept_newline();
                return Ok((first, false));
            }
            self.rule_body(document, first.clone())?;
            return Ok((first, false));
        }
        // `atomic NAME = …` — the keyword, then the real name.
        let name = self.expect_ident()?;
        self.expect_punct("=")?;
        self.rule_body(document, name.clone())?;
        Ok((name, true))
    }

    fn rule_body(&mut self, document: &mut Document, name: String) -> Result<(), ParseError> {
        // Brace bodies (ruby#302): `name = { ... }` is
        // self-delimiting. The brace may also sit on the next line:
        // `name =` NL `{`. Peek past the newline; restore when it is
        // not a brace so line-mode error behavior is untouched (the
        // Ruby parser's exact order).
        let mut brace = self.is_punct("{");
        if !brace {
            let saved = self.pos;
            self.accept_newline();
            self.skip_blank();
            if self.is_punct("{") {
                brace = true;
            } else {
                self.pos = saved;
            }
        }
        let node = if brace {
            self.pos += 1;
            let body = self.brace_choice()?;
            self.expect_punct("}")?;
            body
        } else {
            let line = self.line_expression()?;
            self.accept_newline();
            self.skip_blank();
            line.ok_or_else(|| ParseError {
                message: format!("rule {name:?} has an empty body"),
            })?
        };
        document.rules.push((name, node));
        Ok(())
    }

    // ---- brace bodies: newlines are whitespace ----

    fn brace_choice(&mut self) -> Result<Node, ParseError> {
        let mut branches = vec![self.brace_sequence()?];
        while self.is_punct("/") {
            self.pos += 1;
            branches.push(self.brace_sequence()?);
        }
        Ok(if branches.len() == 1 {
            branches.pop().unwrap()
        } else {
            alt(branches)
        })
    }

    fn brace_sequence(&mut self) -> Result<Node, ParseError> {
        let mut items = Vec::new();
        loop {
            self.skip_blank();
            if self.is_punct("/") || self.is_punct("}") {
                break;
            }
            match self.brace_element()? {
                Some(element) => items.push(element),
                None => break,
            }
        }
        if items.is_empty() {
            return Err(ParseError {
                message: "empty brace body".to_string(),
            });
        }
        Ok(if items.len() == 1 {
            items.pop().unwrap()
        } else {
            seq(items)
        })
    }

    fn brace_element(&mut self) -> Result<Option<Node>, ParseError> {
        self.skip_blank();
        if self.is_punct("}") || self.peek().is_none() {
            return Ok(None);
        }
        if self.is_punct("!") || self.is_punct("&") {
            let positive = self.is_punct("&");
            self.pos += 1;
            let behind = self.is_punct("<");
            if behind {
                self.pos += 1;
            }
            let child = self.brace_element()?.ok_or_else(|| ParseError {
                message: "predicate needs a target".to_string(),
            })?;
            return Ok(Some(pred(positive, behind, child)));
        }
        if let Some((min, max, lazy)) = self.repetition_prefix()? {
            // `1*X as n` captures the WHOLE repetition (cap outside the
            // rep) — the Ruby wire's shape.
            let child = self.brace_primary()?.ok_or_else(|| ParseError {
                message: "repetition needs a target".to_string(),
            })?;
            let node = if lazy {
                lazy_rep(child, min, max)
            } else {
                rep(child, min, max)
            };
            return Ok(Some(self.postfix_capture(node, true)?));
        }
        match self.brace_primary()? {
            Some(primary) => Ok(Some(self.postfix_capture(primary, true)?)),
            None => Ok(None),
        }
    }

    fn repetition_prefix(&mut self) -> Result<Option<(u32, Option<u32>, bool)>, ParseError> {
        if self.peek().map(|t| t.kind) == Some(TokenKind::Num) {
            let min = self
                .peek()
                .unwrap()
                .value
                .parse::<u32>()
                .map_err(|_| ParseError {
                    message: format!("bad repetition {}", self.peek().unwrap().value),
                })?;
            self.pos += 1;
            // A bare `<n>` prefix is the RFC 5234 exact form: `2digit`
            // is exactly two (the ABNF importer emits it). The `*`
            // spelling is the open/range form.
            if self.is_punct("*") {
                self.pos += 1;
                let max = self.optional_number()?;
                let lazy = self.take_lazy_marker();
                return Ok(Some((min, max, lazy)));
            }
            let lazy = self.take_lazy_marker();
            return Ok(Some((min, Some(min), lazy)));
        }
        if self.is_punct("*") {
            self.pos += 1;
            let max = self.optional_number()?;
            let lazy = self.take_lazy_marker();
            return Ok(Some((0, max, lazy)));
        }
        Ok(None)
    }

    /// Consume a trailing `?` on a repetition prefix (lazy marker).
    fn take_lazy_marker(&mut self) -> bool {
        if self.is_punct("?") {
            self.pos += 1;
            true
        } else {
            false
        }
    }

    fn optional_number(&mut self) -> Result<Option<u32>, ParseError> {
        if self.peek().map(|t| t.kind) == Some(TokenKind::Num) {
            let value = self.peek().unwrap().value.clone();
            let parsed = value.parse::<u32>().map_err(|_| ParseError {
                message: format!("bad repetition {value}"),
            })?;
            self.pos += 1;
            Ok(Some(parsed))
        } else {
            Ok(None)
        }
    }

    fn brace_primary(&mut self) -> Result<Option<Node>, ParseError> {
        self.skip_blank();
        if self.is_punct("}") || self.is_punct("/") || self.peek().is_none() {
            return Ok(None);
        }
        let Some(token) = self.peek().cloned() else {
            return Ok(None);
        };
        match token.kind {
            TokenKind::Punct if token.value == "(" => {
                self.pos += 1;
                let node = self.brace_choice()?;
                self.expect_punct(")")?;
                Ok(Some(node))
            }
            TokenKind::Punct if token.value == "[" => {
                self.pos += 1;
                let lazy = self.take_lazy_marker();
                let node = self.brace_choice()?;
                self.expect_punct("]")?;
                Ok(Some(if lazy { lazy_opt(node) } else { opt(node) }))
            }
            TokenKind::Str => {
                self.pos += 1;
                Ok(Some(plain_lit(unquote(&token.value)?)))
            }
            TokenKind::Istring => {
                self.pos += 1;
                Ok(Some(lit_fold(unquote(&token.value)?)))
            }
            TokenKind::Sstring => {
                self.pos += 1;
                Ok(Some(plain_lit(unquote(&token.value)?)))
            }
            TokenKind::Hex => {
                self.pos += 1;
                Ok(Some(hex_node(&token.value)?))
            }
            TokenKind::Category => {
                self.pos += 1;
                let code = token
                    .value
                    .strip_prefix("%p{")
                    .and_then(|rest| rest.strip_suffix('}'))
                    .unwrap_or_default()
                    .to_string();
                Ok(Some(category(code)))
            }
            TokenKind::NamedClass => {
                self.pos += 1;
                let name = token
                    .value
                    .strip_prefix("%c{")
                    .and_then(|rest| rest.strip_suffix('}'))
                    .unwrap_or_default()
                    .to_string();
                Ok(Some(named_class(name)))
            }
            TokenKind::Shorthand => {
                self.pos += 1;
                Ok(Some(shorthand(token.value[1..].to_string())))
            }
            TokenKind::Boundary => {
                self.pos += 1;
                Ok(Some(word_boundary(&token.value[1..] == "b")))
            }
            TokenKind::Fold | TokenKind::Unfold => {
                let fold = token.kind == TokenKind::Fold;
                self.pos += 1;
                let inner = self.brace_primary()?.ok_or_else(|| ParseError {
                    message: "case-fold prefix needs a target".to_string(),
                })?;
                Ok(Some(fold_node(inner, fold)?))
            }
            TokenKind::Ident
                if token.value == "alt"
                    && self.peek_at(1).map(|t| t.value.clone())
                        == Some("from_table".to_string()) =>
            {
                // The table-driven capture: the edition-2 re-wrap
                // moved `alt from_table` into the brace lane
                // (pubid-grammar dda4262), where this special case
                // was line-primary-only — the plain Ident arm below
                // parsed it as a rule reference and the compile
                // failed with `unknown rule "alt"`.
                self.pos += 2;
                let table = unquote(&self.expect_string()?)?;
                self.expect_keyword("column")?;
                let column = unquote(&self.expect_string()?)?;
                Ok(Some(Node::leaf("table").with(|n| {
                    n.table = Some(table);
                    n.column = Some(column);
                })))
            }
            TokenKind::Ident => {
                if let Some(node) = self.state_atom_primary(true)? {
                    return Ok(Some(node));
                }
                self.pos += 1;
                let mut name = token.value;
                // Qualified references: helper.code (use imports).
                while self.is_punct(".")
                    && self.peek_at(1).map(|t| t.kind) == Some(TokenKind::Ident)
                {
                    self.pos += 1;
                    name.push('.');
                    name.push_str(&self.expect_ident()?);
                }
                Ok(Some(ref_node(name)))
            }
            _ => Ok(None),
        }
    }

    fn postfix_capture(&mut self, node: Node, newline_ok: bool) -> Result<Node, ParseError> {
        // LINE rules end at the newline — whitespace crossing is only
        // legal inside brace bodies (where newlines are whitespace).
        if newline_ok {
            self.skip_blank();
        }
        if self.peek().map(|t| t.kind) == Some(TokenKind::Ident)
            && self.peek().map(|t| t.value.clone()) == Some("as".to_string())
        {
            self.pos += 1;
            let name = self.expect_ident()?;
            Ok(cap(name, node))
        } else {
            Ok(node)
        }
    }

    // ---- line rules: a newline terminates ----

    fn line_expression(&mut self) -> Result<Option<Node>, ParseError> {
        let mut branches = vec![self.line_sequence()?];
        while self.is_punct("/") {
            self.pos += 1;
            branches.push(self.line_sequence()?);
        }
        Ok(Some(if branches.len() == 1 {
            branches.pop().unwrap()
        } else {
            alt(branches)
        }))
    }

    fn line_sequence(&mut self) -> Result<Node, ParseError> {
        let mut items = Vec::new();
        loop {
            // `capture:` is the skip declaration's reserved suffix —
            // it terminates the line like a newline (parsanol-ruby#152).
            let capture_suffix = self.peek().map(|t| t.kind) == Some(TokenKind::Ident)
                && self.peek().map(|t| t.value.clone()) == Some("capture".to_string())
                && self.peek_at(1).map(|t| t.value.clone()) == Some(":".to_string());
            if self.peek().map(|t| t.kind) == Some(TokenKind::Newline)
                || self.is_punct("/")
                || self.is_punct("}")
                || capture_suffix
            {
                break;
            }
            match self.line_element()? {
                Some(element) => items.push(element),
                None => break,
            }
        }
        if items.is_empty() {
            let offset = self.peek().map(|t| t.offset).unwrap_or(usize::MAX);
            return Err(ParseError {
                message: format!("empty line (at char offset {offset})"),
            });
        }
        Ok(if items.len() == 1 {
            items.pop().unwrap()
        } else {
            seq(items)
        })
    }

    fn line_element(&mut self) -> Result<Option<Node>, ParseError> {
        let Some(token) = self.peek().cloned() else {
            return Ok(None);
        };
        match token.kind {
            TokenKind::Newline => Ok(None),
            TokenKind::Punct if token.value == "!" || token.value == "&" => {
                let positive = token.value == "&";
                self.pos += 1;
                let behind = self.is_punct("<");
                if behind {
                    self.pos += 1;
                }
                let child = self.line_element()?.ok_or_else(|| ParseError {
                    message: "predicate needs a target".to_string(),
                })?;
                // `!x as k` binds the GUARD (parsanol-ruby#380): the
                // target's own element parse would have consumed the
                // `as` into itself — a capture inside a negated guard
                // never binds (it consumes nothing). Strip it and
                // re-apply over the pred, matching the ruby parser's
                // postfix order.
                let node = match child {
                    n if n.kind == "cap" => cap(
                        n.name.clone().unwrap_or_default(),
                        pred(positive, behind, n.child.map(|c| *c).expect("cap child")),
                    ),
                    inner => pred(positive, behind, inner),
                };
                Ok(Some(node))
            }
            TokenKind::Num => {
                let min = token.value.parse::<u32>().map_err(|_| ParseError {
                    message: format!("bad repetition {}", token.value),
                })?;
                self.pos += 1;
                // A bare `<n>` prefix is the RFC 5234 exact form: `2digit`
                // is exactly two (the ABNF importer emits it).
                let (max, lazy) = if self.is_punct("*") {
                    self.pos += 1;
                    let max = self.optional_number()?;
                    (max, self.take_lazy_marker())
                } else {
                    (Some(min), self.take_lazy_marker())
                };
                // `1*X as n` captures the WHOLE repetition.
                let child = self.line_primary()?.ok_or_else(|| ParseError {
                    message: "repetition needs a target".to_string(),
                })?;
                let node = if lazy {
                    lazy_rep(child, min, max)
                } else {
                    rep(child, min, max)
                };
                Ok(Some(self.postfix_capture(node, false)?))
            }
            TokenKind::Punct if token.value == "*" => {
                self.pos += 1;
                let max = self.optional_number()?;
                let lazy = self.take_lazy_marker();
                let child = self.line_primary()?.ok_or_else(|| ParseError {
                    message: "repetition needs a target".to_string(),
                })?;
                let node = if lazy {
                    lazy_rep(child, 0, max)
                } else {
                    rep(child, 0, max)
                };
                Ok(Some(self.postfix_capture(node, false)?))
            }
            _ => {
                let Some(primary) = self.line_primary()? else {
                    return Ok(None);
                };
                Ok(Some(self.postfix_capture(primary, false)?))
            }
        }
    }

    fn line_primary(&mut self) -> Result<Option<Node>, ParseError> {
        let Some(token) = self.peek().cloned() else {
            return Ok(None);
        };
        match token.kind {
            TokenKind::Newline => Ok(None),
            TokenKind::Punct if token.value == "(" => {
                self.pos += 1;
                let node = self.line_expression()?;
                self.expect_punct(")")?;
                Ok(node)
            }
            TokenKind::Punct if token.value == "[" => {
                self.pos += 1;
                let lazy = self.take_lazy_marker();
                let node = self.line_expression()?;
                self.expect_punct("]")?;
                let inner = node.ok_or_else(|| ParseError {
                    message: "empty optional".to_string(),
                })?;
                Ok(Some(if lazy { lazy_opt(inner) } else { opt(inner) }))
            }
            TokenKind::Str => {
                self.pos += 1;
                Ok(Some(plain_lit(unquote(&token.value)?)))
            }
            TokenKind::Istring => {
                self.pos += 1;
                Ok(Some(lit_fold(unquote(&token.value)?)))
            }
            TokenKind::Sstring => {
                self.pos += 1;
                Ok(Some(plain_lit(unquote(&token.value)?)))
            }
            TokenKind::Hex => {
                self.pos += 1;
                Ok(Some(hex_node(&token.value)?))
            }
            TokenKind::Category => {
                self.pos += 1;
                let code = token
                    .value
                    .strip_prefix("%p{")
                    .and_then(|rest| rest.strip_suffix('}'))
                    .unwrap_or_default()
                    .to_string();
                Ok(Some(category(code)))
            }
            TokenKind::NamedClass => {
                self.pos += 1;
                let name = token
                    .value
                    .strip_prefix("%c{")
                    .and_then(|rest| rest.strip_suffix('}'))
                    .unwrap_or_default()
                    .to_string();
                Ok(Some(named_class(name)))
            }
            TokenKind::Shorthand => {
                self.pos += 1;
                Ok(Some(shorthand(token.value[1..].to_string())))
            }
            TokenKind::Boundary => {
                self.pos += 1;
                Ok(Some(word_boundary(&token.value[1..] == "b")))
            }
            TokenKind::Fold | TokenKind::Unfold => {
                let fold = token.kind == TokenKind::Fold;
                self.pos += 1;
                let inner = self.line_primary()?.ok_or_else(|| ParseError {
                    message: "case-fold prefix needs a target".to_string(),
                })?;
                Ok(Some(fold_node(inner, fold)?))
            }
            TokenKind::Ident
                if token.value == "alt"
                    && self.peek_at(1).map(|t| t.value.clone())
                        == Some("from_table".to_string()) =>
            {
                self.pos += 2;
                let table = unquote(&self.expect_string()?)?;
                self.expect_keyword("column")?;
                let column = unquote(&self.expect_string()?)?;
                Ok(Some(Node::leaf("table").with(|n| {
                    n.table = Some(table);
                    n.column = Some(column);
                })))
            }
            TokenKind::Ident => {
                if let Some(node) = self.state_atom_primary(false)? {
                    return Ok(Some(node));
                }
                self.pos += 1;
                let mut name = token.value;
                // Qualified references: helper.code (use imports).
                while self.is_punct(".")
                    && self.peek_at(1).map(|t| t.kind) == Some(TokenKind::Ident)
                {
                    self.pos += 1;
                    name.push('.');
                    name.push_str(&self.expect_ident()?);
                }
                Ok(Some(ref_node(name)))
            }
            _ => Ok(None),
        }
    }

    // ---- state atoms (#644) ----

    fn is_punct_at(&self, ahead: usize, ch: &str) -> bool {
        self.peek_at(ahead)
            .is_some_and(|t| t.kind == TokenKind::Punct && t.value == ch)
    }

    /// Parses a state machine expression atom when the current token is
    /// one; returns `None` (position unchanged) when the identifier is
    /// an ordinary rule reference. `brace` selects the expression lane
    /// for nested parenthesized expressions / state blocks.
    fn state_atom_primary(&mut self, brace: bool) -> Result<Option<Node>, ParseError> {
        let Some(token) = self.peek().cloned() else {
            return Ok(None);
        };
        if token.kind != TokenKind::Ident {
            return Ok(None);
        }
        match token.value.as_str() {
            "state" => {
                let scope = self.is_punct_at(1, "{");
                self.pos += 1;
                if scope {
                    self.pos += 1; // {
                    let inner = if brace {
                        self.skip_blank();
                        self.brace_choice()?
                    } else {
                        self.line_expression()?.ok_or_else(|| ParseError {
                            message: "empty state block".to_string(),
                        })?
                    };
                    if brace {
                        self.skip_blank();
                    }
                    self.expect_punct("}")?;
                    Ok(Some(
                        Node::leaf("state_scope").with(|n| n.child = Some(Box::new(inner))),
                    ))
                } else {
                    let (slot, key) = self.slot_ref()?;
                    Ok(Some(Node::leaf("state_match").with(|n| {
                        n.name = Some(slot);
                        n.key = key;
                    })))
                }
            }
            "set" => {
                self.pos += 1;
                let (slot, key) = self.slot_ref()?;
                self.expect_punct("=")?;
                let (text, child) = self.state_value(brace)?;
                Ok(Some(Node::leaf("set").with(|n| {
                    n.name = Some(slot);
                    n.key = key;
                    n.text = text;
                    n.child = child;
                })))
            }
            "push" => {
                self.pos += 1;
                let slot = self.expect_ident()?;
                self.expect_punct("=")?;
                let (text, child) = self.state_value(brace)?;
                Ok(Some(Node::leaf("state_push").with(|n| {
                    n.name = Some(slot);
                    n.text = text;
                    n.child = child;
                })))
            }
            "pop" | "peek" | "shift" | "inc" | "dec" => {
                let kind = match token.value.as_str() {
                    "pop" => "state_pop",
                    "peek" => "state_peek",
                    "shift" => "state_shift",
                    "inc" => "state_inc",
                    _ => "state_dec",
                };
                self.pos += 1;
                let slot = self.expect_ident()?;
                Ok(Some(Node::leaf(kind).with(|n| n.name = Some(slot))))
            }
            "count" => {
                self.pos += 1;
                let slot = self.expect_ident()?;
                self.expect_punct("=")?;
                let value = self.signed_integer()?;
                Ok(Some(Node::leaf("state_count").with(|n| {
                    n.name = Some(slot);
                    n.int = Some(value);
                })))
            }
            "copy" => {
                let operator_shape = self.peek_at(1).map(|t| t.kind) == Some(TokenKind::Ident)
                    && self.peek_at(2).map(|t| t.kind) == Some(TokenKind::Arrow);
                if !operator_shape {
                    return Ok(None);
                }
                self.pos += 1;
                let src = self.expect_ident()?;
                self.expect_arrow()?;
                let dst = self.expect_ident()?;
                Ok(Some(Node::leaf("state_copy").with(|n| {
                    n.name = Some(src);
                    n.dst = Some(dst);
                })))
            }
            "eq" => {
                if !self.state_eq_shape() {
                    return Ok(None);
                }
                self.pos += 1;
                let (slot, key) = self.slot_ref()?;
                self.expect_punct("=")?;
                let value = unquote(&self.expect_string()?)?;
                Ok(Some(Node::leaf("state_eq").with(|n| {
                    n.name = Some(slot);
                    n.key = key;
                    n.text = Some(value);
                })))
            }
            "switch" => {
                self.pos += 1;
                let (slot, key) = self.slot_ref()?;
                self.expect_punct("{")?;
                let arms = self.switch_arms()?;
                Ok(Some(Node::leaf("switch").with(|n| {
                    n.name = Some(slot);
                    n.key = key;
                    n.arms = Some(arms);
                })))
            }
            _ => Ok(None),
        }
    }

    fn slot_ref(&mut self) -> Result<(String, Option<String>), ParseError> {
        let slot = self.expect_ident()?;
        let mut key = None;
        if self.is_punct(".") {
            self.pos += 1;
            key = Some(self.expect_ident()?);
        }
        Ok((slot, key))
    }

    fn state_value(
        &mut self,
        brace: bool,
    ) -> Result<(Option<String>, Option<Box<Node>>), ParseError> {
        if self.peek().map(|t| t.kind) == Some(TokenKind::Str) {
            let value = unquote(&self.bump().expect("peeked").value)?;
            return Ok((Some(value), None));
        }
        self.expect_punct("(")?;
        let inner = if brace {
            self.brace_choice()?
        } else {
            self.line_expression()?.ok_or_else(|| ParseError {
                message: "empty state value".to_string(),
            })?
        };
        if brace {
            self.skip_blank();
        }
        self.expect_punct(")")?;
        Ok((None, Some(Box::new(inner))))
    }

    fn state_eq_shape(&self) -> bool {
        if self.peek_at(1).map(|t| t.kind) != Some(TokenKind::Ident) {
            return false;
        }
        let mut index = self.pos + 2;
        if self.is_punct_at(2, ".") && self.peek_at(3).is_some_and(|t| t.kind == TokenKind::Ident) {
            index += 2;
        }
        self.tokens
            .get(index)
            .is_some_and(|t| t.kind == TokenKind::Punct && t.value == "=")
    }

    fn switch_operator(&mut self) -> Option<String> {
        let token = self.peek()?.clone();
        if token.kind != TokenKind::Punct {
            return None;
        }
        let next_eq = self.is_punct_at(1, "=");
        let op = match token.value.as_str() {
            "=" => {
                if next_eq {
                    self.pos += 2;
                } else {
                    self.pos += 1;
                }
                "eq"
            }
            "!" if next_eq => {
                self.pos += 2;
                "ne"
            }
            "<" => {
                if next_eq {
                    self.pos += 2;
                    "le"
                } else {
                    self.pos += 1;
                    "lt"
                }
            }
            ">" => {
                if next_eq {
                    self.pos += 2;
                    "ge"
                } else {
                    self.pos += 1;
                    "gt"
                }
            }
            _ => return None,
        };
        Some(op.to_string())
    }

    fn switch_arms(&mut self) -> Result<Vec<SwitchArmNode>, ParseError> {
        let mut arms = Vec::new();
        self.skip_blank();
        while !self.is_punct("}") {
            let Some(token) = self.peek().cloned() else {
                return Err(ParseError {
                    message: "unterminated switch".to_string(),
                });
            };
            let mut arm = SwitchArmNode::default();
            if token.kind == TokenKind::Ident && token.value == "_" {
                self.pos += 1;
                arm.kind = "default".to_string();
            } else if token.kind == TokenKind::Str {
                self.pos += 1;
                arm.kind = "literal".to_string();
                arm.value = Some(unquote(&token.value)?);
            } else if let Some(op) = self.switch_operator() {
                arm.kind = "cond".to_string();
                arm.op = Some(op);
                self.switch_operand(&mut arm)?;
            } else {
                return Err(ParseError {
                    message: format!(
                        "expected a switch arm (\"value\", a comparison condition, or _), \
                         got {} {:?}",
                        token.kind.as_ruby_name(),
                        token.value
                    ),
                });
            }
            self.expect_arrow()?;
            arm.rule = self.expect_ident()?;
            arms.push(arm);
            self.skip_blank();
        }
        self.expect_punct("}")?;
        Ok(arms)
    }

    fn switch_operand(&mut self, arm: &mut SwitchArmNode) -> Result<(), ParseError> {
        let Some(token) = self.peek().cloned() else {
            return Err(ParseError {
                message: "expected a switch condition operand".to_string(),
            });
        };
        match token.kind {
            TokenKind::Str => {
                self.pos += 1;
                arm.operand = Some("text".to_string());
                arm.text = Some(unquote(&token.value)?);
            }
            TokenKind::Num => {
                self.pos += 1;
                arm.operand = Some("int".to_string());
                arm.int = Some(token.value.parse::<i64>().map_err(|_| ParseError {
                    message: format!("integer {} overflows", token.value),
                })?);
            }
            TokenKind::Punct if token.value == "-" => {
                self.pos += 1;
                let negative = self.signed_integer()?;
                arm.operand = Some("int".to_string());
                arm.int = Some(-negative);
            }
            TokenKind::Ident => {
                self.pos += 1;
                arm.operand = Some("slot".to_string());
                arm.slot = Some(token.value);
            }
            _ => {
                return Err(ParseError {
                    message: format!(
                        "expected a switch condition operand (string, integer, or slot name), \
                         got {} {:?}",
                        token.kind.as_ruby_name(),
                        token.value
                    ),
                })
            }
        }
        Ok(())
    }
}
