//! The fast path's decision (token-width fast path, stage 4b, part 1).
//!
//! The predicate of design section 2 over the session state the earlier
//! stages built: the certificate's grammar gate (O2/O3), the leaf
//! table's lookup (L), the producer's rigidity (C, O1), the read-extent
//! marks (U, O5) and the certified re-lex (R). Pure functions of the
//! grammar, the table, the marks and the new input: no parser, no
//! arena, no session. The step that ACTS on a plan -- the one pool
//! write, the spine bookkeeping, the next-boundary sanity (N) -- is
//! part 2.
//!
//! ```text
//! S  the caller's to prove: not fresh, one dirty region, a pending
//!    shift, the switch on, and `grammar_ok` (passed in here)
//! L  the edit lies STRICTLY inside one row of the shifted table
//! C  the row's producer is certified rigid
//! U  no failed attempt read a byte the edit changed
//! R  the producer's certified re-lex on the NEW input ends exactly at
//!    the row's old end plus the edit's delta (the end identity)
//! ```

use crate::portable::char_class::{utf8_char_len, CharacterPattern};
use crate::portable::grammar::{Atom, Grammar};
use crate::portable::read_marks::ReadMarks;
use crate::portable::regex_cache;
use crate::portable::string_shape;
use crate::portable::token_cert::TokenCert;
use crate::portable::token_leaf::LeafTable;

/// The session's certified kernel atoms with their scan specs (computed
/// once per grammar): the re-lex reads them instead of re-detecting the
/// kernel on every step (a detection per call measured as most of the
/// fast-path step).
pub(crate) type SpanSpecs = [(usize, std::sync::Arc<string_shape::StringSpanSpec>)];

/// The edit under test, in the coordinates the table and the marks
/// were shifted INTO: `start` is stable, `old_length` is what the edit
/// replaced, `delta` its length change (so the old end is
/// `start + old_length` and the new end adds `delta`).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct FastEdit {
    pub start: usize,
    pub old_length: usize,
    pub delta: i64,
}

/// What an accepted edit becomes: the one leaf and its new extent.
#[allow(dead_code)] // constructed by the step (stage 4b, part 2)
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct FastPlan {
    /// The pool slot holding the leaf (a hash-pool slot carries
    /// `AstArena::INDEX_HASH`).
    pub slot: u32,
    /// The leaf's start (unchanged: the edit is strictly inside).
    pub offset: u32,
    /// The leaf's new length.
    pub length: u32,
    /// The atom whose derivation the plan re-lexed.
    pub producer: usize,
}

/// The certified re-lex (obligation O1): the producer's derivation at
/// `pos` on `input`, answered as an end only for the admitted classes
/// and only when it yields exactly one input reference -- a literal's
/// exact bytes, one class codepoint, or a certified string-shape kernel
/// (its scan stops at the closing quote and never reads past it).
/// Everything else, and every failure, is `None`: the incumbent decides.
#[allow(dead_code)] // called by the step (stage 4b, part 2)
pub(crate) fn relex(
    grammar: &Grammar,
    atom: usize,
    input: &str,
    pos: usize,
    span_specs: &SpanSpecs,
) -> Option<usize> {
    let bytes = input.as_bytes();
    match grammar.atoms.get(atom)? {
        Atom::Str { pattern } => bytes
            .get(pos..)?
            .starts_with(pattern.as_bytes())
            .then(|| pos + pattern.len()),
        Atom::Re { pattern } => {
            let b = *bytes.get(pos)?;
            if let Some(char_pattern) = CharacterPattern::from_pattern(pattern) {
                let char_len = match char_pattern {
                    CharacterPattern::Any
                    | CharacterPattern::NonDigit
                    | CharacterPattern::NonSpace
                    | CharacterPattern::NonWord => utf8_char_len(b),
                    _ => 1,
                };
                return char_pattern.matches(b).then(|| pos + char_len);
            }
            regex_cache::get_or_decode_class(pattern)?
                .match_at(bytes, pos)
                .map(|len| pos + len)
        }
        // The scan's Err is the failure extent: the kernel did not
        // close where the leaf must.
        Atom::Named { atom: inner, .. } => {
            let spec = match span_specs.iter().find(|&&(i, _)| i == atom) {
                Some((_, spec)) => spec.clone(),
                // Not memoized (a bare predicate call): detect here.
                None => std::sync::Arc::new(string_shape::detect(grammar, *inner)?),
            };
            spec.scan(bytes, pos).ok()
        }
        _ => None,
    }
}

/// One repetition body's match outcome for the boundary-insertion
/// simulation: a single rigid leaf, a clean failure, or a shape the
/// simulation cannot certify (refuse).
enum BodyMatch {
    Leaf(usize, usize),
    Fail,
    Unknown,
}

/// Whether `producer` is a rigid terminal reachable from `atom` through
/// the wrapper shapes a single-leaf repetition body may use.
fn body_contains_producer(
    grammar: &Grammar,
    cert: &TokenCert,
    atom: usize,
    producer: usize,
    depth: usize,
) -> bool {
    if depth > 64 {
        return false;
    }
    if cert.slot(atom).is_rigid() {
        return atom == producer;
    }
    match grammar.atoms.get(atom) {
        Some(Atom::Entity { atom }) => {
            body_contains_producer(grammar, cert, *atom, producer, depth + 1)
        }
        Some(Atom::Alternative { atoms }) => atoms
            .iter()
            .any(|&a| body_contains_producer(grammar, cert, a, producer, depth + 1)),
        Some(Atom::Sequence { atoms }) => atoms
            .iter()
            .any(|&a| body_contains_producer(grammar, cert, a, producer, depth + 1)),
        Some(Atom::Repetition { atom, .. }) => {
            body_contains_producer(grammar, cert, *atom, producer, depth + 1)
        }
        _ => false,
    }
}

/// Whether every leaf the body can produce at an iteration boundary is a
/// single rigid leaf through wrappers the simulation understands (a
/// repetition whose body is a Sequence or an unsupported atom is never
/// spliced: its item shape is not one leaf).
fn body_is_single_leaf(grammar: &Grammar, cert: &TokenCert, atom: usize, depth: usize) -> bool {
    if depth > 64 {
        return false;
    }
    if cert.slot(atom).is_rigid() {
        return true;
    }
    match grammar.atoms.get(atom) {
        Some(Atom::Entity { atom }) => body_is_single_leaf(grammar, cert, *atom, depth + 1),
        Some(Atom::Alternative { atoms }) => {
            !atoms.is_empty()
                && atoms
                    .iter()
                    .all(|&a| body_is_single_leaf(grammar, cert, a, depth + 1))
        }
        _ => false,
    }
}

/// Simulate one repetition body at `pos` on `input` over the admitted
/// rigid classes and their ordered alternatives.
fn simulate_body(
    grammar: &Grammar,
    cert: &TokenCert,
    input: &str,
    pos: usize,
    atom: usize,
    span_specs: &SpanSpecs,
    depth: usize,
) -> BodyMatch {
    if depth > 64 {
        return BodyMatch::Unknown;
    }
    if cert.slot(atom).is_rigid() {
        return match relex(grammar, atom, input, pos, span_specs) {
            Some(end) => BodyMatch::Leaf(atom, end),
            None => BodyMatch::Fail,
        };
    }
    match grammar.atoms.get(atom) {
        Some(Atom::Entity { atom }) => {
            simulate_body(grammar, cert, input, pos, *atom, span_specs, depth + 1)
        }
        Some(Atom::Alternative { atoms }) => {
            for &a in atoms {
                match simulate_body(grammar, cert, input, pos, a, span_specs, depth + 1) {
                    BodyMatch::Fail => continue,
                    other => return other,
                }
            }
            BodyMatch::Fail
        }
        _ => BodyMatch::Unknown,
    }
}

/// The producer atom for a boundary insertion: the inserted bytes at
/// `pos` (in the NEW input) must be one certified rigid leaf admitted by
/// every repetition context that could hold the sibling leaf whose
/// innermost certified producer is `sibling_producer`. The repetition's
/// item count grows from `new_count - 1` to `new_count`; bounds and the
/// ordered body match must agree. None refuses (the incumbent decides).
#[allow(clippy::too_many_arguments)] // the boundary splice's context
pub(crate) fn boundary_insert_producer(
    grammar: &Grammar,
    cert: &TokenCert,
    input: &str,
    pos: usize,
    new_len: usize,
    new_count: usize,
    sibling_producer: usize,
    span_specs: &SpanSpecs,
) -> Option<(usize, usize)> {
    let mut chosen: Option<(usize, usize)> = None;
    let mut found = false;
    for atom in &grammar.atoms {
        let Atom::Repetition {
            atom: body,
            min,
            max,
            ..
        } = atom
        else {
            continue;
        };
        if !body_is_single_leaf(grammar, cert, *body, 0) {
            continue;
        }
        if !body_contains_producer(grammar, cert, *body, sibling_producer, 0) {
            continue;
        }
        found = true;
        if new_count < *min || max.is_some_and(|m| new_count > m) {
            return None;
        }
        match simulate_body(grammar, cert, input, pos, *body, span_specs, 0) {
            BodyMatch::Leaf(producer, end) if end == pos + new_len => match chosen {
                Some(prev) if prev != (producer, *body) => return None,
                _ => chosen = Some((producer, *body)),
            },
            _ => return None,
        }
    }
    if !found {
        return None;
    }
    chosen
}

/// Whether a repetition context admits removing one of its direct leaf
/// items: some repetition body reaches `producer`, every such body has
/// the single-leaf shape, and every one admits `new_count` items.
pub(crate) fn boundary_removal_ok(
    grammar: &Grammar,
    cert: &TokenCert,
    producer: usize,
    new_count: usize,
) -> Option<usize> {
    let mut body_atom: Option<usize> = None;
    for atom in &grammar.atoms {
        let Atom::Repetition {
            atom: body,
            min,
            max,
            ..
        } = atom
        else {
            continue;
        };
        if !body_is_single_leaf(grammar, cert, *body, 0) {
            continue;
        }
        if !body_contains_producer(grammar, cert, *body, producer, 0) {
            continue;
        }
        if new_count < *min || max.is_some_and(|m| new_count > m) {
            return None;
        }
        match body_atom {
            Some(prev) if prev != *body => return None,
            _ => body_atom = Some(*body),
        }
    }
    body_atom
}

/// The predicate over the session state (everything but S and N).
///
/// `es` and `ol` are the edit's start and old length (in the
/// coordinates both the table and the marks were shifted INTO: the
/// prefix is unchanged, the edit's start is stable), `delta` its
/// length change; `input` is the NEW text. The table is the shifted
/// one: the edited row still carries its OLD length (the step rewrites
/// it), and the marks carry the session's history -- the replaced span
/// included, which the splice keeps marked when anything in it was
/// read, so consulting before or after the splice is equally sound.
#[allow(dead_code)] // called by the step (stage 4b, part 2)
pub(crate) fn plan(
    grammar: &Grammar,
    grammar_ok: bool,
    table: &LeafTable,
    marks: Option<&ReadMarks>,
    input: &str,
    edit: FastEdit,
    span_specs: &SpanSpecs,
) -> Option<FastPlan> {
    if !grammar_ok {
        return None;
    }
    let FastEdit {
        start: es,
        old_length: ol,
        delta,
    } = edit;
    let ee = es + ol;
    // L: strictly inside one row. An insertion (`es == ee`) is inside
    // when it is not the row's own start.
    let row = table.effective_row_at(es as u32)?;
    let ls = row.offset as usize;
    let le = ls + row.length as usize;
    if !(ls < es && ee < le) {
        return None;
    }
    // C: the producer is certified rigid.
    if !row.cert.is_rigid() || row.producer == usize::MAX {
        return None;
    }
    // U (O5): a failed attempt flips only if a byte it READ changed --
    // one that read other bytes cannot.
    if let Some(marks) = marks {
        if marks.edit_read(es, ol, (ol as i64 + delta).max(0) as usize) {
            return None;
        }
    }
    // R: the end identity. A different end means the producer's shape
    // changed (a quote typed inside the string, an escape broken).
    let end = relex(grammar, row.producer, input, ls, span_specs)?;
    if end != ((le as i64) + delta).max(0) as usize {
        return None;
    }
    Some(FastPlan {
        slot: row.slot,
        offset: row.offset,
        length: (end - ls) as u32,
        producer: row.producer,
    })
}

/// Which gate refused (the instrument: `PARG_FASTPATH_DIAG` names the
/// first refusal per step). Mirrors [`plan`]; `None` means the plan
/// would be accepted (the caller's N check decides the rest).
#[allow(dead_code)] // read under PARG_FASTPATH_DIAG
pub(crate) fn refusal(
    grammar: &Grammar,
    grammar_ok: bool,
    table: &LeafTable,
    marks: Option<&ReadMarks>,
    input: &str,
    edit: FastEdit,
    span_specs: &SpanSpecs,
) -> Option<&'static str> {
    let FastEdit {
        start: es,
        old_length: ol,
        delta,
    } = edit;
    if !grammar_ok {
        return Some("S:grammar");
    }
    let Some(row) = table.effective_row_at(es as u32) else {
        return Some("L:no-row");
    };
    let (ls, le) = (
        row.offset as usize,
        row.offset as usize + row.length as usize,
    );
    if !(ls < es && es + ol < le) {
        return Some("L:boundary");
    }
    if !row.cert.is_rigid() || row.producer == usize::MAX {
        return Some("C:unsafe");
    }
    if let Some(marks) = marks {
        if marks.edit_read(es, ol, (ol as i64 + delta).max(0) as usize) {
            return Some("U:contested");
        }
    }
    match relex(grammar, row.producer, input, ls, span_specs) {
        None => Some("R:no-match"),
        Some(end) if end != ((le as i64) + delta).max(0) as usize => Some("R:end"),
        Some(_) => None,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::portable::grammar::RepetitionTag;
    use crate::portable::token_cert::{SlotCert, TokenCert};
    use crate::portable::token_leaf::LeafTable;

    /// `Str "abcdef"` at atom 0, `Re "[0-9]"` at atom 1.
    fn literal_grammar() -> Grammar {
        let mut g = Grammar::new();
        let lit = g.add_atom(Atom::Str {
            pattern: "abcdef".to_string(),
        });
        let _digit = g.add_atom(Atom::Re {
            pattern: "[0-9]".to_string(),
        });
        let general = g.add_atom(Atom::Re {
            pattern: "[0-9][0-9]*".to_string(),
        });
        g.root = g.add_atom(Atom::Sequence {
            atoms: vec![lit, _digit, general],
        });
        g
    }

    /// The canonical JSON string kernel `string_shape` certifies; the
    /// `Named` rule is the last atom.
    fn kernel_grammar() -> (Grammar, usize) {
        let mut g = Grammar::new();
        let quote = g.add_atom(Atom::Str {
            pattern: "\"".to_string(),
        });
        let plain = g.add_atom(Atom::Re {
            pattern: "[\\x20\\x21\\x23-\\x5b\\x5d-\\x{10ffff}]".to_string(),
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
            tag: RepetitionTag::Repetition,
        });
        let body = g.add_atom(Atom::Sequence {
            atoms: vec![quote, rep, quote],
        });
        let named = g.add_atom(Atom::Named {
            name: "string".to_string(),
            atom: body,
        });
        g.root = named;
        (g, named)
    }

    fn table(
        grammar: &Grammar,
        leaves: &[(u32, u32, u32)],
        records: &[(usize, u32, u32)],
    ) -> LeafTable {
        let cert = TokenCert::compute(grammar);
        LeafTable::seed(leaves.iter().copied(), records, |atom| cert.slot(atom))
    }

    #[test]
    fn the_relex_is_the_producers_derivation_for_the_admitted_classes_only() {
        let g = literal_grammar();
        assert_eq!(relex(&g, 0, "xxabcdef", 2, &[]), Some(8));
        assert_eq!(relex(&g, 0, "abcdeg", 0, &[]), None);
        assert_eq!(
            relex(&g, 0, "abcde", 0, &[]),
            None,
            "a pattern past the input fails"
        );
        assert_eq!(relex(&g, 1, "a7b", 1, &[]), Some(2), "one class codepoint");
        assert_eq!(relex(&g, 1, "axb", 1, &[]), None);
        assert_eq!(
            relex(&g, 2, "a12", 1, &[]),
            None,
            "a general regex is never admitted, matching or not"
        );
        assert_eq!(
            relex(&g, 99, "abc", 0, &[]),
            None,
            "an index past the atoms"
        );
    }

    #[test]
    fn the_relex_scans_a_certified_kernel_to_its_closing_quote() {
        let (g, named) = kernel_grammar();
        assert_eq!(SlotCert::Span, TokenCert::compute(&g).slot(named));
        assert_eq!(relex(&g, named, "x\"ab\\ncd\"  ", 1, &[]), Some(9));
        // An unterminated kernel: the scan never finds the quote.
        assert_eq!(relex(&g, named, "\"ab\\ncd", 0, &[]), None);
    }

    #[test]
    fn a_literal_leaf_plans_only_an_edit_that_leaves_its_bytes_alone() {
        let g = literal_grammar();
        // The leaf "abcdef" at [3, 9) in slot 7.
        let table = table(&g, &[(7, 3, 6)], &[(0, 3, 9)]);
        // A same-length replacement of a byte by itself plans.
        let plan = super::plan(
            &g,
            true,
            &table,
            None,
            "xx_abcdef_zz",
            FastEdit {
                start: 5,
                old_length: 1,
                delta: 0,
            },
            &[],
        )
        .expect("a plan");
        assert_eq!(
            plan,
            FastPlan {
                slot: 7,
                offset: 3,
                length: 6,
                producer: 0
            }
        );
        // Any change to a literal's bytes breaks the match: the re-lex
        // refuses an insertion or a deletion inside it (the incumbent
        // then decides, and the tree changes anyway).
        assert!(super::plan(
            &g,
            true,
            &table,
            None,
            "xx_abcQdef_zz",
            FastEdit {
                start: 5,
                old_length: 1,
                delta: 1
            },
            &[]
        )
        .is_none());
        assert!(super::plan(
            &g,
            true,
            &table,
            None,
            "xx_abdef_zz",
            FastEdit {
                start: 5,
                old_length: 1,
                delta: -1
            },
            &[]
        )
        .is_none());
        assert!(super::plan(
            &g,
            true,
            &table,
            None,
            "xx_abcdeQ_zz",
            FastEdit {
                start: 5,
                old_length: 1,
                delta: 0
            },
            &[]
        )
        .is_none());
    }

    #[test]
    fn every_refusal_names_its_obligation() {
        let g = literal_grammar();
        let table = table(
            &g,
            &[(7, 3, 6), (8, 10, 1), (9, 12, 2)],
            &[(0, 3, 9), (1, 10, 11), (2, 12, 14)],
        );
        // L: an edit AT the leaf's start, or spanning its end, is not
        // strictly inside -- and neither is one past every leaf.
        assert!(super::plan(
            &g,
            true,
            &table,
            None,
            "xx_abcdef_zz",
            FastEdit {
                start: 3,
                old_length: 1,
                delta: 0
            },
            &[]
        )
        .is_none());
        assert!(
            super::plan(
                &g,
                true,
                &table,
                None,
                "xx_abcdef_zz",
                FastEdit {
                    start: 8,
                    old_length: 1,
                    delta: 0
                },
                &[]
            )
            .is_none(),
            "ee == le"
        );
        assert!(
            super::plan(
                &g,
                true,
                &table,
                None,
                "xx_abcdef_zz",
                FastEdit {
                    start: 1,
                    old_length: 1,
                    delta: 0
                },
                &[]
            )
            .is_none(),
            "before the first leaf"
        );
        // C: the general-regex leaf (atom 2) is Unsafe whatever the edit.
        let cert = TokenCert::compute(&g);
        assert_eq!(cert.slot(2), SlotCert::Unsafe);
        assert!(super::plan(
            &g,
            true,
            &table,
            None,
            "xx_abcdef_12zz",
            FastEdit {
                start: 13,
                old_length: 1,
                delta: 0
            },
            &[]
        )
        .is_none());
        // S: the grammar-wide gate.
        assert!(super::plan(
            &g,
            false,
            &table,
            None,
            "xx_abcdef_zz",
            FastEdit {
                start: 5,
                old_length: 1,
                delta: 0
            },
            &[]
        )
        .is_none());
        // R: the end identity -- an edit that changes the literal's shape
        // ("abcdeQ") makes the re-lex fail; one that still matches but
        // ends elsewhere cannot plan either.
        assert!(super::plan(
            &g,
            true,
            &table,
            None,
            "xx_abcdeQ_zz",
            FastEdit {
                start: 5,
                old_length: 1,
                delta: 1
            },
            &[]
        )
        .is_none());
        assert!(super::plan(
            &g,
            true,
            &table,
            None,
            "xx_abcdefQ_zz",
            FastEdit {
                start: 5,
                old_length: 1,
                delta: 2
            },
            &[]
        )
        .is_none());
        // U (O5): a failed attempt read the EDITED byte -- it could
        // flip to success on the new one: refused.
        let mut marks = ReadMarks::new(16);
        marks.record(5, 6);
        assert!(super::plan(
            &g,
            true,
            &table,
            Some(&marks),
            "xx_abcdef_zz",
            FastEdit {
                start: 5,
                old_length: 1,
                delta: 0
            },
            &[]
        )
        .is_none());
        // A failed attempt read OTHER bytes of the leaf (byte 4, or the
        // whole pattern from its start): for it the edited byte is
        // unchanged, so the plan stands.
        let mut marks = ReadMarks::new(16);
        marks.record(4, 5);
        assert!(super::plan(
            &g,
            true,
            &table,
            Some(&marks),
            "xx_abcdef_zz",
            FastEdit {
                start: 5,
                old_length: 1,
                delta: 0
            },
            &[]
        )
        .is_some());
        let mut marks = ReadMarks::new(16);
        marks.record(3, 5);
        assert!(super::plan(
            &g,
            true,
            &table,
            Some(&marks),
            "xx_abcdef_zz",
            FastEdit {
                start: 5,
                old_length: 1,
                delta: 0
            },
            &[]
        )
        .is_some());
        // An extent reaching the edited byte from before it: refused.
        let mut marks = ReadMarks::new(16);
        marks.record(3, 6);
        assert!(super::plan(
            &g,
            true,
            &table,
            Some(&marks),
            "xx_abcdef_zz",
            FastEdit {
                start: 5,
                old_length: 1,
                delta: 0
            },
            &[]
        )
        .is_none());
        // The insertion cases are read_marks.rs's (`edit_read`): an
        // extent that read across the insertion point refuses, a
        // first-byte mark beside it does not.
    }

    #[test]
    fn an_edit_inside_a_kernel_string_plans_through_the_scan() {
        let (g, named) = kernel_grammar();
        // The string leaf `"ab\ncd"` (8 bytes) at [2, 10) in a
        // hash-pool slot (flagged).
        let slot = 4 | crate::portable::arena::AstArena::INDEX_HASH;
        let table = table(&g, &[(slot, 2, 8)], &[(named, 2, 10)]);
        // Typing "XY" inside the string body (delta +2): the kernel
        // grows to [2, 12).
        let plan = super::plan(
            &g,
            true,
            &table,
            None,
            "  \"abXY\\ncd\" ",
            FastEdit {
                start: 5,
                old_length: 0,
                delta: 2,
            },
            &[],
        )
        .expect("a plan");
        assert_eq!(
            plan,
            FastPlan {
                slot,
                offset: 2,
                length: 10,
                producer: named
            }
        );
        // Deleting the "ab" body (delta -2) plans the same way.
        let plan = super::plan(
            &g,
            true,
            &table,
            None,
            "  \"\\ncd\" ",
            FastEdit {
                start: 3,
                old_length: 2,
                delta: -2,
            },
            &[],
        )
        .expect("a plan");
        assert_eq!(plan.length, 6);
        // Typing a quote INSIDE the string changes the kernel's shape:
        // the scan stops at the early quote, the end identity refuses.
        assert!(super::plan(
            &g,
            true,
            &table,
            None,
            "  \"ab\"\\ncd\" ",
            FastEdit {
                start: 5,
                old_length: 0,
                delta: 1
            },
            &[]
        )
        .is_none());
        // Breaking the escape form: the scan fails to close.
        assert!(super::plan(
            &g,
            true,
            &table,
            None,
            "  \"ab\\zcd\" ",
            FastEdit {
                start: 6,
                old_length: 1,
                delta: 0
            },
            &[]
        )
        .is_none());
    }
}
