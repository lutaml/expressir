//! Structured parse diagnostics (rs#1010 / parsanol-ruby#646).
//!
//! The machine-readable failure contract shared by every runtime:
//! the Rust engine (walker and bytecode VM), the PARG artifact wire,
//! the Ruby FFI error object, and the C-ABI/wasm JSON doors all
//! expose the same object:
//!
//! ```json
//! {
//!   "code": "unexpected_token",
//!   "offset": 12,
//!   "line": 2,
//!   "column": 4,
//!   "expected": ["';'", "EOF"],
//!   "rule_path": ["document", "pair"],
//!   "message": "Parse failed at offset 12 ...",
//!   "severity": "error"
//! }
//! ```
//!
//! ## Determinism
//!
//! * `offset` is a UTF-8 **byte** offset into the input.
//! * `line` is 1-based; `column` is 1-based and counts **characters**
//!   since the last newline (the Slice contract every wire field
//!   already uses).
//! * `expected` is deduplicated and sorted in byte order, so the set
//!   rendering never depends on the order a particular engine happened
//!   to visit alternatives.
//! * `rule_path` lists grammar rule names outermost-first. It is empty
//!   for grammars that carry no rule names (bare portable grammars).
//!
//! ## Code catalog (severity is always `error`)
//!
//! | code | meaning |
//! |---|---|
//! | `unexpected_token` | a terminal failed before the end of input |
//! | `unexpected_eof` | a terminal failed at the end of input |
//! | `trailing_input` | the root matched but input remained |
//! | `invalid_grammar` | the grammar itself was rejected |
//! | `internal_error` | an engine invariant failed |
//! | `input_too_large` | input exceeded the configured size limit |
//! | `recursion_limit` | rule recursion exceeded its budget |
//! | `call_depth_limit` | engine call depth exceeded its budget |
//! | `timeout` | the parse exceeded its time budget |
//! | `memory_limit` | the parse exceeded its memory budget |
//! | `builder_error` | a streaming builder rejected a node |

use serde::{Deserialize, Serialize};

use super::ast::ParseError;

/// Stable diagnostic code strings (rs#1010). Never rename a shipped
/// code: consumers branch on these.
pub mod codes {
    /// A terminal failed at a position before the end of input.
    pub const UNEXPECTED_TOKEN: &str = "unexpected_token";
    /// A terminal failed at the end of input.
    pub const UNEXPECTED_EOF: &str = "unexpected_eof";
    /// The root matched but left trailing input unconsumed.
    pub const TRAILING_INPUT: &str = "trailing_input";
    /// The grammar itself was rejected.
    pub const INVALID_GRAMMAR: &str = "invalid_grammar";
    /// An internal engine error (never a syntax refusal).
    pub const INTERNAL_ERROR: &str = "internal_error";
    /// The input exceeded the configured size limit.
    pub const INPUT_TOO_LARGE: &str = "input_too_large";
    /// Rule recursion exceeded its budget.
    pub const RECURSION_LIMIT: &str = "recursion_limit";
    /// Engine call depth exceeded its budget (VM atom-call guard).
    pub const CALL_DEPTH_LIMIT: &str = "call_depth_limit";
    /// The parse exceeded its time budget.
    pub const TIMEOUT: &str = "timeout";
    /// The parse exceeded its memory budget.
    pub const MEMORY_LIMIT: &str = "memory_limit";
    /// A streaming builder rejected a node.
    pub const BUILDER_ERROR: &str = "builder_error";

    /// Every shipped code, in catalog order — the Ruby/Python/TS
    /// mirrors pin the same list.
    pub const ALL: &[&str] = &[
        UNEXPECTED_TOKEN,
        UNEXPECTED_EOF,
        TRAILING_INPUT,
        INVALID_GRAMMAR,
        INTERNAL_ERROR,
        INPUT_TOO_LARGE,
        RECURSION_LIMIT,
        CALL_DEPTH_LIMIT,
        TIMEOUT,
        MEMORY_LIMIT,
        BUILDER_ERROR,
    ];
}

/// The severity every parse diagnostic carries. Diagnostics are always
/// errors; lint diagnostics (a separate surface) are the warning tier.
pub const SEVERITY_ERROR: &str = "error";

/// One machine-readable parse failure (rs#1010).
///
/// Serialises to the cross-runtime JSON object: `code`, `offset`,
/// `line`, `column`, `expected`, `rule_path`, `message`, `severity`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ParseDiagnostic {
    /// Stable machine-readable code (see [`codes`]).
    pub code: String,
    /// Byte offset of the failure.
    pub offset: usize,
    /// One-based line of `offset`.
    pub line: usize,
    /// One-based character column of `offset`.
    pub column: usize,
    /// Expected terminals/labels at `offset`, deduplicated and sorted.
    pub expected: Vec<String>,
    /// Grammar rule names outermost-first (empty when unavailable).
    pub rule_path: Vec<String>,
    /// Human-readable message, deterministic for identical diagnostics.
    pub message: String,
    /// Always [`SEVERITY_ERROR`].
    pub severity: String,
}

/// The wire's line/column at a byte offset: line counts newlines,
/// column counts characters since the last one (the Slice contract).
#[inline]
pub fn line_column(input: &str, offset: usize) -> (usize, usize) {
    let offset = offset.min(input.len());
    let before = &input[..offset];
    let line = before.matches('\n').count() + 1;
    let tail = match before.rfind('\n') {
        Some(index) => &before[index + 1..],
        None => before,
    };
    (line, tail.chars().count() + 1)
}

/// The canonical message for a syntax diagnostic. Ruby's
/// `Parsanol::ParseDiagnostic` builds the identical string from the
/// same fields.
pub fn syntax_message(offset: usize, line: usize, column: usize, expected: &[String]) -> String {
    if expected.is_empty() {
        format!("Parse failed at offset {offset} (line {line}, column {column})")
    } else {
        format!(
            "Parse failed at offset {offset} (line {line}, column {column}): expected {}",
            expected.join(", ")
        )
    }
}

impl ParseDiagnostic {
    /// Build a diagnostic from raw parts. `expected` is deduplicated
    /// and sorted (byte order) — the deterministic ordering contract.
    pub fn new(
        code: impl Into<String>,
        offset: usize,
        input: &str,
        expected: Vec<String>,
        rule_path: Vec<String>,
        message: impl Into<String>,
    ) -> Self {
        let mut expected = expected;
        expected.sort();
        expected.dedup();
        let (line, column) = line_column(input, offset);
        Self {
            code: code.into(),
            offset,
            line,
            column,
            expected,
            rule_path,
            message: message.into(),
            severity: SEVERITY_ERROR.to_string(),
        }
    }

    /// A syntax failure diagnostic (unexpected token / unexpected EOF)
    /// with the canonical message.
    pub fn syntax(
        offset: usize,
        input: &str,
        expected: Vec<String>,
        rule_path: Vec<String>,
    ) -> Self {
        let mut expected = expected;
        expected.sort();
        expected.dedup();
        let (line, column) = line_column(input, offset);
        let code = if offset >= input.len() {
            codes::UNEXPECTED_EOF
        } else {
            codes::UNEXPECTED_TOKEN
        };
        let message = syntax_message(offset, line, column, &expected);
        Self {
            code: code.to_string(),
            offset,
            line,
            column,
            expected,
            rule_path,
            message,
            severity: SEVERITY_ERROR.to_string(),
        }
    }

    /// A non-syntax diagnostic (abort/limit/grammar error) anchored at
    /// the start of the input.
    pub fn abort(code: impl Into<String>, message: impl Into<String>) -> Self {
        Self {
            code: code.into(),
            offset: 0,
            line: 1,
            column: 1,
            expected: Vec::new(),
            rule_path: Vec::new(),
            message: message.into(),
            severity: SEVERITY_ERROR.to_string(),
        }
    }

    /// Build the structured diagnostic for a [`ParseError`], given the
    /// deepest-failure wire `(offset, expected)` the parser recorded and
    /// the rule path active at that failure.
    pub fn from_parse_error(
        error: &ParseError,
        input: &str,
        wire: Option<(usize, Vec<String>)>,
        rule_path: Vec<String>,
    ) -> Self {
        match error {
            ParseError::Failed { position } => {
                let (offset, expected) = match wire {
                    Some((offset, expected)) => (offset, expected),
                    None => (*position, Vec::new()),
                };
                Self::syntax(offset, input, expected, rule_path)
            }
            ParseError::Incomplete { actual, .. } => match wire {
                // A repetition stopped after a failed inner iteration:
                // the deepest failure wire is the useful syntax point.
                Some((offset, expected)) => Self::syntax(offset, input, expected, rule_path),
                // The root succeeded without a deeper failure but the
                // input was not fully consumed.
                None => {
                    let expected = vec!["end of input".to_string()];
                    let (line, column) = line_column(input, *actual);
                    Self {
                        code: codes::TRAILING_INPUT.to_string(),
                        offset: *actual,
                        line,
                        column,
                        expected: expected.clone(),
                        rule_path,
                        message: syntax_message(*actual, line, column, &expected),
                        severity: SEVERITY_ERROR.to_string(),
                    }
                }
            },
            ParseError::InvalidGrammar { reason } => {
                Self::abort(codes::INVALID_GRAMMAR, format!("Invalid grammar: {reason}"))
            }
            ParseError::Internal { message } => {
                Self::abort(codes::INTERNAL_ERROR, format!("Internal error: {message}"))
            }
            ParseError::InputTooLarge {
                input_size,
                max_size,
            } => Self::abort(
                codes::INPUT_TOO_LARGE,
                format!("Input too large: {input_size} bytes exceeds limit of {max_size} bytes"),
            ),
            ParseError::RecursionLimitExceeded { depth, max_depth } => Self::abort(
                codes::RECURSION_LIMIT,
                format!("Recursion limit exceeded: depth {depth} exceeds limit of {max_depth}"),
            ),
            ParseError::TimeoutExceeded {
                elapsed_ms,
                timeout_ms,
            } => Self::abort(
                codes::TIMEOUT,
                format!("Timeout exceeded: {elapsed_ms}ms exceeds limit of {timeout_ms}ms"),
            ),
            ParseError::MemoryLimitExceeded {
                used_bytes,
                max_bytes,
            } => Self::abort(
                codes::MEMORY_LIMIT,
                format!(
                    "Memory limit exceeded: {used_bytes} bytes exceeds limit of {max_bytes} bytes"
                ),
            ),
            ParseError::BuilderError { message } => {
                Self::abort(codes::BUILDER_ERROR, format!("Builder error: {message}"))
            }
        }
    }

    /// The JSON object as a `serde_json::Value`.
    pub fn to_value(&self) -> serde_json::Value {
        serde_json::to_value(self).unwrap_or_else(|_| serde_json::Value::Null)
    }

    /// Compact JSON text (the FFI/wasm wire).
    pub fn to_json(&self) -> String {
        serde_json::to_string(self).unwrap_or_else(|_| "{}".to_string())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn expected_is_sorted_and_deduplicated() {
        let diag = ParseDiagnostic::syntax(
            3,
            "abcX",
            vec!["'z'".into(), "'a'".into(), "'z'".into()],
            vec!["doc".into(), "item".into()],
        );
        assert_eq!(diag.expected, vec!["'a'", "'z'"]);
        assert_eq!(diag.rule_path, vec!["doc", "item"]);
        assert_eq!(diag.code, codes::UNEXPECTED_TOKEN);
        assert_eq!(diag.severity, SEVERITY_ERROR);
        assert_eq!((diag.line, diag.column), (1, 4));
    }

    #[test]
    fn failure_at_end_of_input_is_unexpected_eof() {
        let diag = ParseDiagnostic::syntax(3, "abc", vec!["';'".into()], vec![]);
        assert_eq!(diag.code, codes::UNEXPECTED_EOF);
        assert_eq!(
            diag.message,
            "Parse failed at offset 3 (line 1, column 4): expected ';'"
        );
    }

    #[test]
    fn line_column_counts_characters_not_bytes() {
        let input = "αβ\nγδ!";
        let offset = "αβ\n".len() + "γδ".len();
        assert_eq!(line_column(input, offset), (2, 3));
    }

    #[test]
    fn json_round_trip_has_the_contract_fields() {
        let diag = ParseDiagnostic::syntax(1, "ab", vec!["'x'".into()], vec!["r".into()]);
        let value = diag.to_value();
        for key in [
            "code",
            "offset",
            "line",
            "column",
            "expected",
            "rule_path",
            "message",
            "severity",
        ] {
            assert!(value.get(key).is_some(), "missing {key}: {value}");
        }
        let parsed: ParseDiagnostic = serde_json::from_str(&diag.to_json()).unwrap();
        assert_eq!(parsed, diag);
    }

    #[test]
    fn parse_error_classification() {
        let err = ParseError::TimeoutExceeded {
            elapsed_ms: 10,
            timeout_ms: 5,
        };
        let diag = ParseDiagnostic::from_parse_error(&err, "abc", None, vec![]);
        assert_eq!(diag.code, codes::TIMEOUT);
        assert_eq!((diag.offset, diag.line, diag.column), (0, 1, 1));
    }
}
