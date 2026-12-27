//! The token certificate for the incremental session's parser-free
//! token-width fast path (#795, #798): which atoms re-lex a leaf without
//! a derivation, and which grammar features forbid the shortcut.
//!
//! A pure function of the atoms, computed once per session and never
//! consulted by the incumbent splice path -- a certificate can only
//! enable a refusal-gated shortcut, never change a result. This is the
//! design's stage 1: computed and specified, not yet wired.

use super::char_class::CharacterPattern;
use super::grammar::{Atom, Grammar};
use super::{regex_cache, string_shape};

/// What a leaf's producer promises about a re-lex.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SlotCert {
    /// A literal: reads exactly its pattern's bytes or fails; the value
    /// is one input reference.
    Lit,
    /// A one-codepoint character class: reads one codepoint or fails.
    Class,
    /// A string-shape kernel the detector certifies: the scan stops at
    /// the closing quote and never reads past it.
    Span,
    /// Never admitted: general regexes, constants, zero-width atoms,
    /// wrappers, everything else.
    Unsafe,
}

impl SlotCert {
    /// Rigid: the re-lex is a function of the bytes at the leaf's start
    /// alone and yields exactly one input reference (design obligation
    /// O1).
    #[inline]
    pub fn is_rigid(self) -> bool {
        matches!(self, SlotCert::Lit | SlotCert::Class | SlotCert::Span)
    }
}

/// The certificate of one grammar: the per-atom slot class, and the
/// features that read state the fast path does not re-run (obligations
/// O2 and O3) -- any of which refuses the fast path for the WHOLE
/// grammar, whatever the edited leaf's own class.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TokenCert {
    fastpath_ok: bool,
    slots: Vec<SlotCert>,
    refusals: Vec<&'static str>,
}

impl TokenCert {
    /// Classify every atom and collect the grammar-wide refusals.
    pub fn compute(grammar: &Grammar) -> Self {
        let mut refusals: Vec<&'static str> = Vec::new();
        let mut slots = Vec::with_capacity(grammar.atoms.len());
        for atom in &grammar.atoms {
            let (cert, refusal) = match atom {
                Atom::Str { .. } => (SlotCert::Lit, None),
                // The parser's own line between a class and the regex
                // engine: a well-known ASCII class, or a single HIR class
                // literal -- one codepoint, or a refusal at this byte.
                Atom::Re { pattern } => (
                    if CharacterPattern::from_pattern(pattern).is_some()
                        || regex_cache::get_or_decode_class(pattern).is_some()
                    {
                        SlotCert::Class
                    } else {
                        SlotCert::Unsafe
                    },
                    None,
                ),
                Atom::Named { atom, .. } => (
                    if string_shape::detect(grammar, *atom).is_some() {
                        SlotCert::Span
                    } else {
                        SlotCert::Unsafe
                    },
                    None,
                ),
                Atom::Dynamic { .. } => (SlotCert::Unsafe, Some("Dynamic")),
                Atom::Custom { .. } => (SlotCert::Unsafe, Some("Custom")),
                Atom::CustomRef { .. } => (SlotCert::Unsafe, Some("CustomRef")),
                Atom::StateSet { .. } => (SlotCert::Unsafe, Some("StateSet")),
                Atom::StatePush { .. } => (SlotCert::Unsafe, Some("StatePush")),
                Atom::StatePop { .. } => (SlotCert::Unsafe, Some("StatePop")),
                Atom::StatePeek { .. } => (SlotCert::Unsafe, Some("StatePeek")),
                Atom::StateShift { .. } => (SlotCert::Unsafe, Some("StateShift")),
                Atom::StateInc { .. } => (SlotCert::Unsafe, Some("StateInc")),
                Atom::StateDec { .. } => (SlotCert::Unsafe, Some("StateDec")),
                Atom::StateCount { .. } => (SlotCert::Unsafe, Some("StateCount")),
                Atom::StateCopy { .. } => (SlotCert::Unsafe, Some("StateCopy")),
                Atom::StateEq { .. } => (SlotCert::Unsafe, Some("StateEq")),
                Atom::StateMatch { .. } => (SlotCert::Unsafe, Some("StateMatch")),
                Atom::StateSwitch { .. } => (SlotCert::Unsafe, Some("StateSwitch")),
                Atom::StateMapSet { .. } => (SlotCert::Unsafe, Some("StateMapSet")),
                Atom::StateMapMatch { .. } => (SlotCert::Unsafe, Some("StateMapMatch")),
                Atom::StateMapEq { .. } => (SlotCert::Unsafe, Some("StateMapEq")),
                Atom::StateSwitchCond { .. } => (SlotCert::Unsafe, Some("StateSwitchCond")),
                Atom::StateSeed { .. } => (SlotCert::Unsafe, Some("StateSeed")),
                Atom::Lookahead { .. } => (SlotCert::Unsafe, Some("Lookahead")),
                Atom::Lookbehind { .. } => (SlotCert::Unsafe, Some("Lookbehind")),
                Atom::WordBoundary { .. } => (SlotCert::Unsafe, Some("WordBoundary")),
                Atom::Trivia { .. } => (SlotCert::Unsafe, Some("Trivia")),
                Atom::TriviaCapture { .. } => (SlotCert::Unsafe, Some("TriviaCapture")),
                _ => (SlotCert::Unsafe, None),
            };
            slots.push(cert);
            if let Some(refusal) = refusal {
                refusals.push(refusal);
            }
        }
        refusals.sort_unstable();
        refusals.dedup();
        Self {
            fastpath_ok: refusals.is_empty(),
            slots,
            refusals,
        }
    }

    /// Whether the grammar carries nothing the fast path cannot re-run.
    #[inline]
    pub fn fastpath_ok(&self) -> bool {
        self.fastpath_ok
    }

    /// The refusing features, sorted and deduplicated (empty when
    /// [`Self::fastpath_ok`]).
    pub fn refusals(&self) -> &[&'static str] {
        &self.refusals
    }

    /// An atom's slot class; an index past the atoms is `Unsafe`.
    pub fn slot(&self, atom: usize) -> SlotCert {
        self.slots.get(atom).copied().unwrap_or(SlotCert::Unsafe)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::portable::grammar::{LookSpec, RepetitionTag};

    /// The canonical JSON string kernel `string_shape` certifies.
    fn string_kernel() -> Grammar {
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
        let literals = ["\"", "\\", "/", "b", "f", "n", "r", "t"]
            .iter()
            .map(|c| {
                g.add_atom(Atom::Str {
                    pattern: c.to_string(),
                })
            })
            .collect::<Vec<_>>();
        let u = g.add_atom(Atom::Str {
            pattern: "u".to_string(),
        });
        let post_literals = g.add_atom(Atom::Alternative {
            atoms: literals.clone(),
        });
        let hex = g.add_atom(Atom::Re {
            pattern: "[0-9a-fA-F]".to_string(),
        });
        let hexquad = g.add_atom(Atom::Repetition {
            atom: hex,
            min: 4,
            max: Some(4),
            tag: RepetitionTag::Repetition,
        });
        let u_form = g.add_atom(Atom::Sequence {
            atoms: vec![u, hexquad],
        });
        let post = g.add_atom(Atom::Alternative {
            atoms: vec![post_literals, u_form],
        });
        let escape_pair = g.add_atom(Atom::Sequence {
            atoms: vec![esc, post],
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
        g
    }

    #[test]
    fn a_literal_a_class_and_the_kernel_are_rigid_and_nothing_else_is() {
        let grammar = string_kernel();
        let cert = TokenCert::compute(&grammar);
        assert!(cert.fastpath_ok(), "the kernel carries no refusing feature");
        assert!(cert.refusals().is_empty());
        let literal_slots: Vec<usize> = (0..grammar.atoms.len())
            .filter(|&i| cert.slot(i) == SlotCert::Lit)
            .collect();
        let classes: Vec<usize> = (0..grammar.atoms.len())
            .filter(|&i| cert.slot(i) == SlotCert::Class)
            .collect();
        let spans: Vec<usize> = (0..grammar.atoms.len())
            .filter(|&i| cert.slot(i) == SlotCert::Span)
            .collect();
        assert_eq!(
            literal_slots.len(),
            11,
            "the quote, the backslash, eight escape literals and the u of the counted form"
        );
        assert_eq!(classes, vec![1, 13], "the plain run and the hex digit");
        assert_eq!(spans, vec![grammar.root], "the Named kernel only");
        for (index, atom) in grammar.atoms.iter().enumerate() {
            let wrapper = matches!(
                atom,
                Atom::Sequence { .. } | Atom::Alternative { .. } | Atom::Repetition { .. }
            );
            if wrapper {
                assert_eq!(cert.slot(index), SlotCert::Unsafe, "atom {index}");
                assert!(!cert.slot(index).is_rigid());
            }
        }
        assert_eq!(cert.slot(grammar.atoms.len()), SlotCert::Unsafe);
    }

    #[test]
    fn a_general_regex_is_never_admitted() {
        let mut grammar = Grammar::new();
        let keyword = grammar.add_atom(Atom::Re {
            pattern: "(?i:select)".to_string(),
        });
        let repeated = grammar.add_atom(Atom::Re {
            pattern: "a+".to_string(),
        });
        let anchored = grammar.add_atom(Atom::Re {
            pattern: "^a".to_string(),
        });
        let word = grammar.add_atom(Atom::Re {
            pattern: "\\w".to_string(),
        });
        let dot = grammar.add_atom(Atom::Re {
            pattern: ".".to_string(),
        });
        let digits = grammar.add_atom(Atom::Re {
            pattern: "[0-9]".to_string(),
        });
        grammar.root = keyword;
        let cert = TokenCert::compute(&grammar);
        for atom in [keyword, repeated, anchored] {
            assert_eq!(cert.slot(atom), SlotCert::Unsafe, "atom {atom}");
        }
        // One codepoint each: a well-known class, the dot, a range class.
        for atom in [word, dot, digits] {
            assert_eq!(cert.slot(atom), SlotCert::Class, "atom {atom}");
        }
    }

    #[test]
    fn a_named_rule_outside_the_kernel_shape_is_unsafe() {
        let mut grammar = Grammar::new();
        let a = grammar.add_atom(Atom::Str {
            pattern: "a".to_string(),
        });
        let named = grammar.add_atom(Atom::Named {
            name: "lit".to_string(),
            atom: a,
        });
        let sequence = grammar.add_atom(Atom::Sequence { atoms: vec![a, a] });
        let named_sequence = grammar.add_atom(Atom::Named {
            name: "two".to_string(),
            atom: sequence,
        });
        grammar.root = named_sequence;
        let cert = TokenCert::compute(&grammar);
        assert_eq!(cert.slot(named), SlotCert::Unsafe);
        assert_eq!(cert.slot(named_sequence), SlotCert::Unsafe);
        assert_eq!(cert.slot(a), SlotCert::Lit);
    }

    #[test]
    fn the_grammar_refusals_name_their_feature() {
        let refusing: Vec<(&'static str, Atom)> = vec![
            ("Dynamic", Atom::Dynamic { callback_id: 7 }),
            ("Custom", Atom::Custom { id: 1 }),
            (
                "CustomRef",
                Atom::CustomRef {
                    name: "x".to_string(),
                },
            ),
            (
                "StateSet",
                Atom::StateSet {
                    slot: "s".to_string(),
                    value: None,
                    expr: None,
                },
            ),
            (
                "StateMatch",
                Atom::StateMatch {
                    slot: "s".to_string(),
                },
            ),
            (
                "StateSwitch",
                Atom::StateSwitch {
                    slot: "s".to_string(),
                    arms: Default::default(),
                    default: None,
                    arm_targets: Default::default(),
                    default_target: None,
                },
            ),
            (
                "Lookahead",
                Atom::Lookahead {
                    atom: 0,
                    positive: true,
                },
            ),
            (
                "Lookbehind",
                Atom::Lookbehind {
                    look: LookSpec::Literal {
                        count: 1,
                        pattern: "a".to_string(),
                    },
                    positive: true,
                },
            ),
            ("Trivia", Atom::Trivia { atom: 0 }),
            (
                "TriviaCapture",
                Atom::TriviaCapture {
                    atom: 0,
                    rules: Vec::new(),
                    whitespace: None,
                },
            ),
        ];
        for (name, atom) in refusing {
            let mut grammar = string_kernel();
            let index = grammar.add_atom(atom);
            let cert = TokenCert::compute(&grammar);
            assert!(!cert.fastpath_ok(), "{name} refuses the fast path");
            assert_eq!(cert.refusals(), &[name], "{name} names itself");
            assert_eq!(cert.slot(index), SlotCert::Unsafe);
        }
        // Capture writes the store and returns the inner value -- the
        // incumbent token path already skips that write; Cut, Ignore,
        // Scope and Constant produce no leaf to re-lex. None refuses.
        let admitting: Vec<Atom> = vec![
            Atom::Cut,
            Atom::Ignore { atom: 0 },
            Atom::Scope { atom: 0 },
            Atom::Capture {
                name: "c".to_string(),
                atom: 0,
            },
        ];
        for atom in admitting {
            let label = format!("{atom:?}");
            let mut grammar = string_kernel();
            grammar.add_atom(atom);
            let cert = TokenCert::compute(&grammar);
            assert!(cert.fastpath_ok(), "{label} does not refuse");
        }
    }

    /// The design's coverage claim on the real workload: the benchmark
    /// JSON grammar carries no refusing feature, so the grammar gate
    /// passes and every literal and class is a rigid slot.
    #[test]
    fn the_json_benchmark_grammar_certifies() {
        let path = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("../benchmarks/sota/json-artifact.json");
        let Ok(text) = std::fs::read_to_string(&path) else {
            eprintln!("skipping: the benchmark artifact is not beside the crate");
            return;
        };
        let artifact = crate::parg::PargArtifact::from_json(&text).expect("the artifact verifies");
        let grammar = artifact.grammar("main").expect("the entry");
        let cert = TokenCert::compute(&grammar);
        assert!(
            cert.refusals().is_empty(),
            "the JSON grammar carries no refusing feature: {:?}",
            cert.refusals()
        );
        let count = |want: SlotCert| {
            (0..grammar.atoms.len())
                .filter(|&i| cert.slot(i) == want)
                .count()
        };
        // The fixture's shape, pinned: 114 atoms, of which the literals,
        // the one-codepoint classes and the ONE string kernel (the leaf
        // 184 of the 200 doc0 trace edits land inside) are rigid.
        assert_eq!(grammar.atoms.len(), 114);
        assert_eq!(count(SlotCert::Lit), 7);
        assert_eq!(count(SlotCert::Class), 31);
        assert_eq!(count(SlotCert::Span), 1);
        assert_eq!(
            count(SlotCert::Unsafe),
            75,
            "the wrappers and the keyword regexes"
        );
        assert!(cert.fastpath_ok());
    }

    #[test]
    fn the_certificate_is_a_function_of_the_atoms() {
        let grammar = string_kernel();
        assert_eq!(TokenCert::compute(&grammar), TokenCert::compute(&grammar));
    }
}
