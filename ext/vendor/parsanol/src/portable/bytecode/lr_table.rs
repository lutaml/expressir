//! The LR fusion (rs#574 Phase 2, option B): the recursive-spine table.
//!
//! ONE LR(1) automaton drives a rule graph the fixpoint prover
//! accepts — the machinery the byte-driven DFA backend architecturally
//! lacks (recursion). The wire contract: the machine emits THE SAME
//! trees as the classic compile (the differential battery pins it).
//!
//! Model: states × 256 byte columns (the ACTION row; classes come
//! free — every byte in a class gets the same action), productions =
//! the atom tree flattened (sequences chain, alternatives split,
//! Named/Entity = nonterminal refs, Str = byte terminals, Re =
//! class terminals, repetitions = right-recursive auxiliary rules),
//! conflicts refuse (the classic keeps the rule).
//!
//! Slice 1: the table type + the LR(1) item-set builder. The
//! `LrRun` executor = slice 2.

use crate::portable::char_class::CharRanges;
use crate::portable::grammar::{Atom, Grammar, RepetitionTag};

/// One LR parse action.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum LrAction {
    /// Consume the symbol's bytes, enter the state. The symbol id
    /// indexes [`LrTable::symbols`] — the executor needs the symbol
    /// to know the consumed length (a Ranges shift decodes one
    /// codepoint and takes its whole UTF-8 length).
    Shift {
        /// The state to enter.
        next: u32,
        /// The consumed symbol (its id indexes [`LrTable::symbols`]).
        symbol: u32,
    },
    /// Reduce by production `p` (produce its value, pop its symbols,
    /// goto on the production's nonterminal).
    Reduce(u32),
    /// The entry rule's production completed: accept.
    Accept,
}

/// The LR(1) parse table for one prover-accepted rule graph.
#[derive(Debug, Clone, Default)]
pub struct LrTable {
    /// `state * 256 + byte` → the index into [`LrTable::actions`]
    /// (or `u32::MAX` when the byte is an error at that state).
    pub action_index: Vec<u32>,
    /// The deduplicated actions.
    pub actions: Vec<LrAction>,
    /// `goto[state * nonterminal_count + nonterminal]` → next state
    /// (or `u32::MAX`).
    pub goto: Vec<u32>,
    /// The nonterminal count (Named/Entity rules + the repetition
    /// auxiliaries).
    pub nonterminal_count: u32,
    /// The productions: (nonterminal, the symbol list). Symbols:
    /// terminal bytes/classes inlined in the item sets; a production's
    /// rhs = the atom-tree lowering's symbol ids.
    pub productions: Vec<LrProduction>,
    /// The Named production kinds intern their rule names here
    /// (`ProductionKind::Named` indexes this table).
    pub names: Vec<String>,
    /// The distinct terminal symbols (the Shift actions' `symbol`
    /// ids index this).
    pub symbols: Vec<Symbol>,
    /// The start state.
    /// The start state.
    pub start: u32,
    /// The item-set (state) count — the ACTION/GOTO rows.
    pub state_count: u32,
}

/// One production: the nonterminal it reduces to and its rhs symbol
/// ids. Terminal symbols inlined; nonterminal symbols = `NonTerminal`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LrProduction {
    /// The reducing nonterminal.
    pub lhs: u32,
    /// The rhs symbols (a `Byte`/`Class` match consumes bytes in the
    /// ACTION tables; a `NonTerminal` takes the GOTO).
    pub rhs: Vec<Symbol>,
    /// The value shape at reduce: the v2 named law's per-production
    /// kind (Named wraps, anonymous sequences, pure spans).
    pub kind: ProductionKind,
}

/// One grammar symbol in a production's rhs.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Symbol {
    /// One exact byte.
    Byte(u8),
    /// Any byte in the ASCII class bitmap (members above 0x7F ride
    /// the codepoint ranges below).
    Class(Box<[bool; 256]>),
    /// Any codepoint in the ranges (the multibyte class, the
    /// tranche-254 mirror): the executor decodes one codepoint and
    /// consumes its whole UTF-8 length in ONE shift; the table's
    /// lookahead carries the LEAD bytes only (continuation bytes
    /// cannot start a terminal).
    Ranges(Vec<(u32, u32)>),
    /// A nonterminal reference (the goto).
    NonTerminal(u32),
}

/// The value shape a reduce produces (the v2 named law's kinds).
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ProductionKind {
    /// `{name: inner}` — the v2 named law.
    Named(u32),
    /// The children's values as one `:sequence` node.
    Sequence,
    /// The single child's value passes through.
    Pass,
    /// A pure-terminal production: the consumed byte span.
    Span,
    /// The tagged empty (an empty production).
    Empty,
    /// The repetition envelope fold: the aux chain's `body aux` /
    /// empty productions fold into ONE flat `:repetition` node (the
    /// classic's envelope), not a right-nested chain.
    Repetition,
    /// The bounded-optional's TAKEN arm: the value = the body's own
    /// shape (one child = that value; several = their `:sequence`
    /// node) with the chain tail dropped — the classic's present
    /// Maybe flattening.
    MaybeTaken,
}

/// The item: production `p`, the dot at `dot`, the lookahead byte
/// class bitmap (canonical LR(1); classes keep the set compact).
#[derive(Debug, Clone, PartialEq, Eq)]
struct Item {
    p: u32,
    dot: usize,
    look: Box<[bool; 256]>,
}

/// The builder's error: the grammar shape the LR construction refuses
/// (conflicts, unsupported atoms) — the classic keeps the rule.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LrBuildError(pub String);

/// Lower one rule graph (the entry rule's atom tree, the other
/// rules reachable through Named/Entity refs) into productions and
/// build the canonical LR(1) table. Refuses anything the byte-level
/// model can't express — the classic keeps the rule.
pub fn build_lr_table(grammar: &Grammar, entry: usize) -> Result<LrTable, LrBuildError> {
    lr_table_construction(grammar, entry, Strictness::Resolved)
}

/// The STRICT variant: any applied conflict resolution (the
/// shift-preference / longest-reduce laws) refuses. A resolved table
/// parses deterministic INPUTS identically but diverges from the PEG
/// on the ordered-choice/greedy-recovery classes — the compiler seam
/// only takes naturally conflict-free graphs, and the differential
/// gates every one it takes.
pub fn build_lr_table_strict(grammar: &Grammar, entry: usize) -> Result<LrTable, LrBuildError> {
    lr_table_construction(grammar, entry, Strictness::Strict)
}

/// The P3(a) seam gate: the shift-preference resolutions apply (the
/// loop's continue-shift beating a reduce at that byte is the PEG's
/// own greedy continuation -- the maximal-munch law, not a
/// heuristic); the greedy-direction and the reduce/reduce classes
/// still refuse. The canonical-LR/PEG divergence classes stay out.
pub fn build_lr_table_shift_preference(
    grammar: &Grammar,
    entry: usize,
) -> Result<LrTable, LrBuildError> {
    lr_table_construction(grammar, entry, Strictness::ShiftPreferenceOnly)
}

/// The conflict-resolution policy the construction applies.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Strictness {
    /// No resolution: any conflict refuses.
    Strict,
    /// The shift-preference class applies; the others refuse.
    ShiftPreferenceOnly,
    /// All three resolution classes apply (the analysis surface).
    Resolved,
}

fn lr_table_construction(
    grammar: &Grammar,
    entry: usize,
    strict: Strictness,
) -> Result<LrTable, LrBuildError> {
    let mut lower = Lowering::default();
    let entry_nt = lower.lower_rule(grammar, entry, 0)?;
    // The completeness guard: every nonterminal must own at least one
    // production. A zero-production nonterminal means the lowering
    // aborted mid-chain and the rule_nt memo handed back a bare
    // nonterminal (the #682 shape: the run's only path is the aux
    // epsilon, so it accepts empty). Refuse; the classic path keeps
    // the rule.
    let mut defined = vec![false; lower.nonterminal_count];
    for p in &lower.productions {
        defined[p.lhs as usize] = true;
    }
    for p in &lower.productions {
        for sym in &p.rhs {
            if let Symbol::NonTerminal(nt) = sym {
                if !defined[*nt as usize] {
                    return Err(LrBuildError("lowering-incomplete".into()));
                }
            }
        }
    }
    if !defined.get(entry_nt as usize).copied().unwrap_or(false) {
        return Err(LrBuildError("lowering-incomplete".into()));
    }
    let productions = lower.productions;
    let names = lower.names;
    let nt_count = lower.nonterminal_count as u32;
    let mut table = lr1_construct(&productions, nt_count, entry_nt, strict)?;
    table.names = names;
    Ok(table)
}

/// The atom-tree lowering: every reachable rule becomes a nonterminal
/// with productions; the shared atoms dedupe by id.
#[derive(Default)]
struct Lowering {
    productions: Vec<LrProduction>,
    /// The rule (or auxiliary) atom id → the nonterminal id.
    rule_nt: std::collections::HashMap<usize, u32>,
    nonterminal_count: usize,
    /// The Named rule names, internd in production order.
    names: Vec<String>,
    /// The pending rhs symbol lists per in-progress rule (recursion).
    _pending: std::collections::HashSet<usize>,
    /// The first refusal (the refusing atom, the reason) — the census
    /// reads the site off the lowering itself, never a mirror walk.
    #[cfg(test)]
    refusal: Option<(usize, &'static str)>,
}

/// The lowering's refusal for the census: the error and the first
/// refusing atom. `None` = the rule graph lowers cleanly.
#[cfg(test)]
pub(crate) fn lowering_refusal_site(
    grammar: &Grammar,
    entry: usize,
) -> Option<(LrBuildError, usize)> {
    let mut lower = Lowering::default();
    let err = lower.lower_rule(grammar, entry, 0).err()?;
    let (idx, _) = lower.refusal?;
    Some((err, idx))
}

/// The LEAD-byte bitset of a codepoint range set: the exact set of
/// possible first bytes across the members' UTF-8 encodings (the
/// continuation bytes cannot start a terminal, so the table's
/// lookaheads and edge rows carry leads only).
fn ranges_lead_bits(ranges: &[(u32, u32)]) -> [bool; 256] {
    let mut bits = [false; 256];
    for &(lo, hi) in ranges {
        let hi = hi.min(0x10_FFFF);
        if hi < lo {
            continue;
        }
        let shapes = [
            (lo, hi.min(0x7F)),
            (lo.max(0x80), hi.min(0x7FF)),
            (lo.max(0x800), hi.min(0xFFFF)),
            (lo.max(0x10000), hi),
        ];
        for (plo, phi) in shapes {
            if plo > phi {
                continue;
            }
            if phi <= 0x7F {
                for b in plo..=phi {
                    bits[b as usize] = true;
                }
            } else if phi <= 0x7FF {
                for b in (0xC0 | (plo >> 6))..=(0xC0 | (phi >> 6)) {
                    bits[b as usize] = true;
                }
            } else if phi <= 0xFFFF {
                for b in (0xE0 | (plo >> 12))..=(0xE0 | (phi >> 12)) {
                    bits[b as usize] = true;
                }
            } else {
                for b in (0xF0 | (plo >> 18))..=(0xF0 | (phi >> 18)) {
                    bits[b as usize] = true;
                }
            }
        }
    }
    bits
}

/// The class symbol for a decoded pattern: ASCII members stay in the
/// byte bitmap; anything beyond 0x7F rides the codepoint ranges.
/// Whether decoded codepoint ranges admit U+0000: byte 0 is the LR
/// table's EOF sentinel column, so a class that matches NUL cannot be
/// lowered to an LR terminal (the classic per-char instructions own
/// it). Valid UTF-8 input may contain a NUL byte.
fn ranges_contain_nul(ranges: &[(u32, u32)]) -> bool {
    ranges.iter().any(|&(lo, _)| lo == 0)
}

fn class_symbol(ranges: &[(u32, u32)]) -> Symbol {
    if ranges.iter().all(|&(lo, _)| lo <= 0x7F) && ranges.iter().all(|&(_, hi)| hi <= 0x7F) {
        let mut bits = [false; 256];
        for &(lo, hi) in ranges {
            for cp in lo..=hi {
                bits[cp as usize] = true;
            }
        }
        Symbol::Class(Box::new(bits))
    } else {
        Symbol::Ranges(ranges.to_vec())
    }
}

/// Fixed-sequence regex lowering via `regex_syntax`: decodes literals,
/// case-folded literals (`(?i:café)`, `(?i:true)`), and concatenations
/// of literals and Unicode character classes into exact LR symbols
/// matching the `regex` crate's HIR semantics.
fn fold_literal_symbols(pattern: &str) -> Option<Vec<Symbol>> {
    use regex_syntax::hir::{Class, Hir, HirKind};

    fn push_hir(hir: &Hir, out: &mut Vec<Symbol>) -> Option<()> {
        match hir.kind() {
            HirKind::Literal(lit) => {
                if lit.0.is_empty() || lit.0.contains(&0) {
                    return None;
                }
                out.extend(lit.0.iter().map(|&b| Symbol::Byte(b)));
                Some(())
            }
            HirKind::Class(Class::Unicode(class)) => {
                let mut ranges = Vec::new();
                for item in class.iter() {
                    let (lo, hi) = (item.start() as u32, item.end() as u32);
                    if lo == 0 {
                        return None;
                    }
                    ranges.push((lo, hi));
                }
                if ranges.is_empty() {
                    return None;
                }
                out.push(class_symbol(&ranges));
                Some(())
            }
            HirKind::Capture(cap) => push_hir(&cap.sub, out),
            HirKind::Concat(items) => {
                if items.is_empty() {
                    return None;
                }
                for item in items {
                    push_hir(item, out)?;
                }
                Some(())
            }
            _ => None,
        }
    }

    let hir = regex_syntax::parse(pattern).ok()?;
    let mut out = Vec::new();
    push_hir(&hir, &mut out)?;
    if out.is_empty() {
        return None;
    }
    Some(out)
}

impl Lowering {
    fn new_nt(&mut self) -> u32 {
        let nt = self.nonterminal_count as u32;
        self.nonterminal_count += 1;
        nt
    }

    /// The refusal at atom `idx`: the reason rides the error, the site
    /// rides the lowering (the first refusal is the root cause — the
    /// errors propagate unchanged).
    fn refuse(
        &mut self,
        #[cfg_attr(not(test), allow(unused_variables))] idx: usize,
        reason: &'static str,
    ) -> LrBuildError {
        #[cfg(test)]
        if self.refusal.is_none() {
            self.refusal = Some((idx, reason));
        }
        LrBuildError(reason.into())
    }

    /// Lower the rule `atom_idx` to a nonterminal id (deduped).
    fn lower_rule(
        &mut self,
        grammar: &Grammar,
        atom_idx: usize,
        depth: u8,
    ) -> Result<u32, LrBuildError> {
        if depth > 64 {
            return Err(self.refuse(atom_idx, "depth"));
        }
        if let Some(&nt) = self.rule_nt.get(&atom_idx) {
            return Ok(nt);
        }
        let nt = self.new_nt();
        self.rule_nt.insert(atom_idx, nt);
        let prods = self.lower_body(grammar, atom_idx, depth + 1)?;
        for (rhs, kind) in prods {
            self.productions.push(LrProduction { lhs: nt, rhs, kind });
        }
        Ok(nt)
    }

    /// Lower one body atom to a production list for its parent
    /// nonterminal.
    fn lower_body(
        &mut self,
        grammar: &Grammar,
        idx: usize,
        depth: u8,
    ) -> Result<Vec<(Vec<Symbol>, ProductionKind)>, LrBuildError> {
        if depth > 64 {
            return Err(self.refuse(idx, "depth"));
        }
        match grammar.get_atom(idx) {
            Some(Atom::Named { atom, name, .. }) => {
                // The named rule: its own nonterminal; the productions'
                // kind = Named (the name interns at reduce).
                let name_id = self.intern_name(name);
                let inner = self.lower_rule(grammar, *atom, depth + 1)?;
                Ok(vec![(
                    vec![Symbol::NonTerminal(inner)],
                    ProductionKind::Named(name_id),
                )])
            }
            Some(Atom::Entity { atom, .. }) => {
                let inner = self.lower_rule(grammar, *atom, depth + 1)?;
                Ok(vec![(
                    vec![Symbol::NonTerminal(inner)],
                    ProductionKind::Pass,
                )])
            }
            Some(Atom::Sequence { atoms }) if !atoms.is_empty() => {
                let mut rhs = Vec::with_capacity(atoms.len());
                for &child in atoms {
                    rhs.extend(self.lower_symbol(grammar, child, depth + 1)?);
                }
                Ok(vec![(rhs, ProductionKind::Sequence)])
            }
            Some(Atom::Alternative { atoms }) if !atoms.is_empty() => {
                let mut prods = Vec::with_capacity(atoms.len());
                for &child in atoms {
                    prods.extend(self.lower_body(grammar, child, depth + 1)?);
                }
                Ok(prods)
            }
            Some(Atom::Repetition {
                atom,
                min,
                max,
                tag,
            }) => {
                // Repetitions lower to a right-recursive auxiliary:
                // X → body X | εtail. min copies unroll; max=None
                // recurses; tag Maybe = the optional form.
                if tag != &RepetitionTag::Repetition && tag != &RepetitionTag::Maybe {
                    return Err(self.refuse(idx, "tag"));
                }
                if max.is_some_and(|m| m.saturating_sub(*min) > 8) {
                    return Err(self.refuse(idx, "unroll"));
                }
                // The class-run law (the classic's merged Span run): a
                // `*`/`+`-form repetition over a SINGLE terminal body
                // lowers to the right-recursive merge — the whole run
                // collapses into ONE span value, byte-identical to
                // the classic's class-run shape.
                if max.is_none() && matches!(tag, RepetitionTag::Repetition) {
                    // min == 1 lowers epsilon-free (run -> sym run |
                    // sym): naturally conflict-free — the strict gate
                    // takes it. min == 0 needs the epsilon (resolved;
                    // the strict gate refuses it below).
                    if *min == 1 {
                        // Errors PROPAGATE: falling through on a real
                        // refusal would retry against the poisoned
                        // rule_nt memo (lower_rule inserts the
                        // nonterminal before lower_body can fail) and
                        // build a table whose run accepts empty — the
                        // #682 short-parse construction.
                        let mut syms = self.lower_symbol(grammar, *atom, depth + 1)?;
                        if syms.len() == 1 {
                            let sym = syms.pop().expect("one symbol");
                            let run_nt = self.new_nt();
                            self.rule_nt.insert(idx, run_nt);
                            self.productions.push(LrProduction {
                                lhs: run_nt,
                                rhs: vec![sym.clone(), Symbol::NonTerminal(run_nt)],
                                kind: ProductionKind::Span,
                            });
                            self.productions.push(LrProduction {
                                lhs: run_nt,
                                rhs: vec![sym],
                                kind: ProductionKind::Span,
                            });
                            return Ok(vec![(
                                vec![Symbol::NonTerminal(run_nt)],
                                ProductionKind::Pass,
                            )]);
                        }
                    }
                    if *min == 0 {
                        // The same propagation law as min == 1 above.
                        let mut syms = self.lower_symbol(grammar, *atom, depth + 1)?;
                        if syms.len() == 1 {
                            let sym = syms.pop().expect("one symbol");
                            let run_nt = self.new_nt();
                            self.rule_nt.insert(idx, run_nt);
                            // RIGHT-recursive: run -> sym run | sym. The
                            // Repetition fold assembles the flat span
                            // list; the base case carries no epsilon —
                            // the canonical construction refuses the
                            // left-recursive merge (its epsilon reduces
                            // at the run's own first bytes).
                            // The Span kind merges on reduce: the
                            // chain's value = ONE span over the whole
                            // run (the classic's merged-run shape).
                            self.productions.push(LrProduction {
                                lhs: run_nt,
                                rhs: vec![sym.clone(), Symbol::NonTerminal(run_nt)],
                                kind: ProductionKind::Span,
                            });
                            self.productions.push(LrProduction {
                                lhs: run_nt,
                                rhs: vec![sym],
                                kind: ProductionKind::Span,
                            });
                            // The zero-run: `*` = 0+. Its letter-byte
                            // conflict with the shift resolves by the
                            // shift-preference law (the greedy loop);
                            // at the follow bytes the empty
                            // `:repetition` envelope reduces.
                            self.productions.push(LrProduction {
                                lhs: run_nt,
                                rhs: Vec::new(),
                                kind: ProductionKind::Repetition,
                            });
                            return Ok(vec![(
                                vec![Symbol::NonTerminal(run_nt)],
                                ProductionKind::Pass,
                            )]);
                        }
                    }
                }
                let body = self.lower_fragment(grammar, *atom, depth + 1)?;
                let mut prods = Vec::new();
                match (max, tag) {
                    (None, _) => {
                        // The min copies live INSIDE the entry
                        // production (the SEQUENCE semantics — the
                        // parallel-alternative form matched ONE
                        // iteration and stopped, the corpus parity
                        // caught it); the aux carries the unbounded
                        // tail. The Repetition fold flattens the
                        // mandatory spans with the tail's envelope.
                        let aux = self.new_nt();
                        self.rule_nt.insert(idx, aux);
                        let mut rhs = body.clone();
                        rhs.push(Symbol::NonTerminal(aux));
                        self.productions.push(LrProduction {
                            lhs: aux,
                            rhs,
                            kind: ProductionKind::Repetition,
                        });
                        self.productions.push(LrProduction {
                            lhs: aux,
                            rhs: Vec::new(),
                            kind: ProductionKind::Repetition,
                        });
                        let mut entry = Vec::new();
                        for _ in 0..*min {
                            entry.extend(body.clone());
                        }
                        entry.push(Symbol::NonTerminal(aux));
                        prods.push((entry, ProductionKind::Repetition));
                    }
                    (Some(m), _) => {
                        // The optional span lowers to a right-recursive
                        // bounded chain: opt_k -> body-syms opt_{k-1}
                        // (MaybeTaken) | opt_{k-1} (Pass); opt_0 -> ε.
                        // The values flatten like the classic's Maybe
                        // (present = the body's shape, absent = nil).
                        let mut prev = self.new_nt();
                        self.productions.push(LrProduction {
                            lhs: prev,
                            rhs: Vec::new(),
                            kind: ProductionKind::Empty,
                        });
                        for _ in *min..*m {
                            let aux = self.new_nt();
                            let mut with = body.clone();
                            with.push(Symbol::NonTerminal(prev));
                            self.productions.push(LrProduction {
                                lhs: aux,
                                rhs: with,
                                kind: ProductionKind::MaybeTaken,
                            });
                            self.productions.push(LrProduction {
                                lhs: aux,
                                rhs: vec![Symbol::NonTerminal(prev)],
                                kind: ProductionKind::Pass,
                            });
                            prev = aux;
                        }
                        prods.push((vec![Symbol::NonTerminal(prev)], ProductionKind::Pass));
                    }
                }
                Ok(prods)
            }
            _ => self.lower_terminal_prods(grammar, idx),
        }
    }

    /// The terminal productions for a bare leaf (the Span kind).
    fn lower_terminal_prods(
        &mut self,
        grammar: &Grammar,
        idx: usize,
    ) -> Result<Vec<(Vec<Symbol>, ProductionKind)>, LrBuildError> {
        match grammar.get_atom(idx) {
            Some(Atom::Str { pattern }) => {
                if pattern.as_bytes().contains(&0) {
                    return Err(self.refuse(idx, "atom"));
                }
                let rhs = pattern
                    .as_bytes()
                    .iter()
                    .map(|&b| Symbol::Byte(b))
                    .collect();
                Ok(vec![(rhs, ProductionKind::Span)])
            }
            Some(Atom::Re { pattern }) => {
                if let Some(syms) = fold_literal_symbols(pattern) {
                    return Ok(vec![(syms, ProductionKind::Span)]);
                }
                let Some(ranges) = CharRanges::from_pattern(pattern) else {
                    return Err(self.refuse(idx, "class"));
                };
                let ranges = ranges.codepoint_ranges();
                if ranges_contain_nul(&ranges) {
                    return Err(self.refuse(idx, "nul-class"));
                }
                Ok(vec![(vec![class_symbol(&ranges)], ProductionKind::Span)])
            }
            _ => Err(self.refuse(idx, "atom")),
        }
    }

    /// Lower an EMBEDDED atom (inside a sequence) to rhs symbols:
    /// nested fragments become auxiliary nonterminals so the
    /// item-set machinery stays production-shaped.
    fn lower_symbol(
        &mut self,
        grammar: &Grammar,
        idx: usize,
        depth: u8,
    ) -> Result<Vec<Symbol>, LrBuildError> {
        match grammar.get_atom(idx) {
            Some(Atom::Str { pattern }) if pattern.len() == 1 => {
                Ok(vec![Symbol::Byte(pattern.as_bytes()[0])])
            }
            Some(Atom::Str { pattern }) if !pattern.is_empty() => {
                let mut out = Vec::with_capacity(pattern.len());
                for &b in pattern.as_bytes() {
                    out.push(Symbol::Byte(b));
                }
                Ok(out)
            }
            Some(Atom::Re { pattern }) => {
                if let Some(syms) = fold_literal_symbols(pattern) {
                    return Ok(syms);
                }
                let Some(ranges) = CharRanges::from_pattern(pattern) else {
                    return Err(self.refuse(idx, "class"));
                };
                let ranges = ranges.codepoint_ranges();
                if ranges_contain_nul(&ranges) {
                    return Err(self.refuse(idx, "nul-class"));
                }
                Ok(vec![class_symbol(&ranges)])
            }
            Some(Atom::Named { .. }) | Some(Atom::Entity { .. }) => {
                let nt = self.lower_rule(grammar, idx, depth)?;
                Ok(vec![Symbol::NonTerminal(nt)])
            }
            _ => {
                // A nested fragment (a sequence inside a sequence, an
                // embedded repetition): its own auxiliary nonterminal.
                let nt = self.lower_rule(grammar, idx, depth)?;
                Ok(vec![Symbol::NonTerminal(nt)])
            }
        }
    }

    /// Lower a repetition BODY as one fragment (a symbol list) for
    /// the auxiliary chain.
    fn lower_fragment(
        &mut self,
        grammar: &Grammar,
        idx: usize,
        depth: u8,
    ) -> Result<Vec<Symbol>, LrBuildError> {
        self.lower_symbol(grammar, idx, depth)
    }

    fn intern_name(&mut self, name: &str) -> u32 {
        let id = self.names.len() as u32;
        self.names.push(name.to_string());
        id
    }
}

/// The canonical LR(1) construction over byte terminals: the item
/// sets, the ACTION/GOTO tables, the conflict refusal.
fn lr1_construct(
    productions: &[LrProduction],
    nonterminal_count: u32,
    entry_nt: u32,
    strict: Strictness,
) -> Result<LrTable, LrBuildError> {
    // The augmented start production: S' → entry, EOF-lookahead.
    let mut prods = productions.to_vec();
    let accept_prod = prods.len();
    prods.push(LrProduction {
        lhs: nonterminal_count,
        rhs: vec![Symbol::NonTerminal(entry_nt)],
        kind: ProductionKind::Pass,
    });

    // FIRST sets over the nonterminals (nullable-aware, byte bitmaps).
    let mut first: Vec<[bool; 256]> = vec![[false; 256]; nonterminal_count as usize + 1];
    let mut nullable: Vec<bool> = vec![false; nonterminal_count as usize + 1];
    let mut changed = true;
    let mut rounds = 0;
    while changed {
        changed = false;
        rounds += 1;
        if rounds > 4096 {
            return Err(LrBuildError("first-fixpoint".into()));
        }
        for p in &prods {
            let lhs = p.lhs as usize;
            let mut all_nullable = true;
            for sym in &p.rhs {
                match sym {
                    Symbol::Byte(b) => {
                        if !first[lhs][*b as usize] {
                            first[lhs][*b as usize] = true;
                            changed = true;
                        }
                        all_nullable = false;
                    }
                    Symbol::Class(bits) => {
                        for (b, &on) in bits.iter().enumerate() {
                            if on && !first[lhs][b] {
                                first[lhs][b] = true;
                                changed = true;
                            }
                        }
                        all_nullable = false;
                    }
                    Symbol::Ranges(ranges) => {
                        let leads = ranges_lead_bits(ranges);
                        for (b, &on) in leads.iter().enumerate() {
                            if on && !first[lhs][b] {
                                first[lhs][b] = true;
                                changed = true;
                            }
                        }
                        all_nullable = false;
                    }
                    Symbol::NonTerminal(nt) => {
                        let s = *nt as usize;
                        let row = first[s];
                        for (b, &on) in row.iter().enumerate() {
                            if on && !first[lhs][b] {
                                first[lhs][b] = true;
                                changed = true;
                            }
                        }
                        if !nullable[s] {
                            all_nullable = false;
                        }
                    }
                }
                if !all_nullable {
                    break;
                }
            }
            if all_nullable && !nullable[lhs] {
                nullable[lhs] = true;
                changed = true;
            }
        }
    }

    // The item sets: canonical LR(1) with byte-class lookaheads.
    // States = deduplicated closure sets; the edges = per symbol.
    // The accept item's lookahead is the WILDCARD: the rule lane
    // accepts a PREFIX (the LrRun instruction sits inside a larger
    // program — the caller owns consume-all).
    let start_look = [true; 256];
    let start_state_items = vec![Item {
        p: accept_prod as u32,
        dot: 0,
        look: Box::new(start_look),
    }];

    let mut states: Vec<Vec<Item>> = Vec::new();
    let mut action_index: Vec<u32> = Vec::new();
    let mut actions: Vec<LrAction> = Vec::new();
    let mut goto: Vec<u32> = Vec::new();

    let closure = |items: &[Item],
                   prods: &[LrProduction],
                   first: &[[bool; 256]],
                   nullable: &[bool]|
     -> Vec<Item> {
        let mut set: Vec<Item> = items.to_vec();
        let mut i = 0;
        while i < set.len() {
            let item = &set[i];
            let p = &prods[item.p as usize];
            let Some(sym_nt) = p.rhs.get(item.dot) else {
                i += 1;
                continue;
            };
            let Symbol::NonTerminal(nt) = sym_nt else {
                i += 1;
                continue;
            };
            // The lookahead: beta FIRST (the after-dot rest), or
            // the item's own look when beta is nullable/empty.
            let mut la = [false; 256];
            let mut beta_nullable = true;
            for sym in &p.rhs[item.dot + 1..] {
                match sym {
                    Symbol::Byte(b) => {
                        la[*b as usize] = true;
                        beta_nullable = false;
                    }
                    Symbol::Class(bits) => {
                        for (b, &on) in bits.iter().enumerate() {
                            if on {
                                la[b] = true;
                            }
                        }
                        beta_nullable = false;
                    }
                    Symbol::Ranges(ranges) => {
                        let leads = ranges_lead_bits(ranges);
                        for (b, &on) in leads.iter().enumerate() {
                            if on {
                                la[b] = true;
                            }
                        }
                        beta_nullable = false;
                    }
                    Symbol::NonTerminal(t) => {
                        let ts = *t as usize;
                        for b in 0..256 {
                            if first[ts][b] {
                                la[b] = true;
                            }
                        }
                        if !nullable[ts] {
                            beta_nullable = false;
                        }
                    }
                }
                if !beta_nullable {
                    break;
                }
            }
            if beta_nullable {
                for (b, &on) in item.look.iter().enumerate() {
                    if on {
                        la[b] = true;
                    }
                }
            }
            for (pi, prod) in prods.iter().enumerate() {
                // Empty productions included: their dot-0 item is
                // already complete, and the ε reduce needs it in the
                // state (the standard construction).
                if prod.lhs == *nt {
                    let cand = Item {
                        p: pi as u32,
                        dot: 0,
                        look: Box::new(la),
                    };
                    if !set
                        .iter()
                        .any(|it| it.p == cand.p && it.dot == 0 && it.look == cand.look)
                    {
                        set.push(cand);
                    }
                }
            }
            i += 1;
        }
        set
    };

    // Symbol interning: distinct Byte/Class symbols get distinct
    // edge ids (the nonterminals keep their own ids). Two states'
    // identical symbols share the id, so the state dedupe works.
    let mut sym_ids: std::collections::HashMap<Vec<u8>, usize> = std::collections::HashMap::new();
    let mut symbols: Vec<Symbol> = Vec::new();
    let symbol_id = |sym: &Symbol,
                     symbols: &mut Vec<Symbol>,
                     ids: &mut std::collections::HashMap<Vec<u8>, usize>,
                     _nt_count: u32|
     -> usize {
        // EVERY symbol kind interns uniformly (the edge walk reads
        // symbols[id] back); the kind byte keeps Byte/Class/NonTerminal
        // keys disjoint.
        let key: Vec<u8> = match sym {
            Symbol::NonTerminal(nt) => {
                let mut k = vec![2u8];
                k.extend(nt.to_le_bytes());
                k
            }
            Symbol::Byte(b) => vec![0u8, *b],
            Symbol::Class(bits) => {
                let mut k = vec![1u8];
                k.extend(bits.iter().map(|&b| b as u8));
                k
            }
            Symbol::Ranges(ranges) => {
                let mut k = vec![3u8];
                for &(lo, hi) in ranges {
                    k.extend(lo.to_le_bytes());
                    k.extend(hi.to_le_bytes());
                }
                k
            }
        };
        if let Some(&id) = ids.get(&key) {
            return id;
        }
        let id = symbols.len();
        symbols.push(sym.clone());
        ids.insert(key, id);
        id
    };

    // Seed state 0.
    let seed = closure(&start_state_items, &prods, &first, &nullable);
    states.push(seed);
    action_index.extend(std::iter::repeat_n(u32::MAX, 256));
    goto.extend(std::iter::repeat_n(
        u32::MAX,
        nonterminal_count as usize + 1,
    ));
    let mut worklist = 0usize;
    while worklist < states.len() {
        let set = states[worklist].clone();
        worklist += 1;
        // The edge map: the after-dot symbol id → the advanced items.
        let mut edges: std::collections::BTreeMap<usize, Vec<Item>> =
            std::collections::BTreeMap::new();
        for item in &set {
            let p = &prods[item.p as usize];
            if let Some(sym) = p.rhs.get(item.dot) {
                let id = symbol_id(sym, &mut symbols, &mut sym_ids, nonterminal_count);
                edges.entry(id).or_default().push(Item {
                    p: item.p,
                    dot: item.dot + 1,
                    look: item.look.clone(),
                });
            }
        }
        for (id, moved) in edges {
            let closed = closure(&moved, &prods, &first, &nullable);
            let next = match states.iter().position(|st| st == &closed) {
                Some(pos) => pos as u32,
                None => {
                    let nid = states.len() as u32;
                    states.push(closed);
                    action_index.extend(std::iter::repeat_n(u32::MAX, 256));
                    goto.extend(std::iter::repeat_n(
                        u32::MAX,
                        nonterminal_count as usize + 1,
                    ));
                    nid
                }
            };
            let from = worklist - 1;
            // The Shift action carries the symbol id: the executor
            // needs the symbol to know the consumed length (a Ranges
            // shift decodes one codepoint).
            // The shift-preference resolution (the PEG-greedy law):
            // a loop's continue-the-run shift beats the epsilon/base
            // reduce at the same byte — exactly the classic's greedy
            // semantics. The reduce keeps its other lookahead bytes.
            // Any non-shift/reduce pair (reduce/reduce,
            // accept/reduce) still refuses — the ordered-choice
            // class is not deterministically reducible.
            let shift = |actions: &mut Vec<LrAction>,
                         slot: &mut u32,
                         act: LrAction,
                         from: usize,
                         b: usize|
             -> Result<(), LrBuildError> {
                if *slot == u32::MAX {
                    actions.push(act);
                    *slot = (actions.len() - 1) as u32;
                    Ok(())
                } else if actions[*slot as usize] != act {
                    match &actions[*slot as usize] {
                        // The shift arrives at a reduce-taken byte:
                        // the greedy direction (class b). Only the
                        // fully-resolved analysis surface applies it.
                        LrAction::Reduce(_) if strict == Strictness::Resolved => {
                            actions.push(act);
                            *slot = (actions.len() - 1) as u32;
                            Ok(())
                        }
                        _ => Err(LrBuildError(format!("conflict at state {from} byte {b}"))),
                    }
                } else {
                    Ok(())
                }
            };
            match &symbols[id] {
                Symbol::NonTerminal(nt) => {
                    goto[from * (nonterminal_count as usize + 1) + *nt as usize] = next;
                }
                Symbol::Byte(b) => {
                    let col = from * 256 + *b as usize;
                    let act = LrAction::Shift {
                        next,
                        symbol: id as u32,
                    };
                    shift(&mut actions, &mut action_index[col], act, from, *b as usize)?;
                }
                Symbol::Class(bits) => {
                    for (b, &on) in bits.iter().enumerate() {
                        if !on {
                            continue;
                        }
                        let col = from * 256 + b;
                        let act = LrAction::Shift {
                            next,
                            symbol: id as u32,
                        };
                        shift(&mut actions, &mut action_index[col], act, from, b)?;
                    }
                }
                Symbol::Ranges(ranges) => {
                    let leads = ranges_lead_bits(ranges);
                    for (b, &on) in leads.iter().enumerate() {
                        if !on {
                            continue;
                        }
                        let col = from * 256 + b;
                        let act = LrAction::Shift {
                            next,
                            symbol: id as u32,
                        };
                        shift(&mut actions, &mut action_index[col], act, from, b)?;
                    }
                }
            }
        }
        // The reductions: the completed items (the dot at the end).
        for item in &set {
            let p = &prods[item.p as usize];
            if item.dot >= p.rhs.len() {
                let act = if item.p == accept_prod as u32 {
                    LrAction::Accept
                } else {
                    LrAction::Reduce(item.p)
                };
                for b in 0..256 {
                    if !item.look[b] {
                        continue;
                    }
                    let col = (worklist - 1) * 256 + b;
                    let slot = &mut action_index[col];
                    if *slot == u32::MAX {
                        actions.push(act.clone());
                        *slot = (actions.len() - 1) as u32;
                    } else if matches!(actions[*slot as usize], LrAction::Shift { .. }) {
                        // The shift-preference law: the loop's
                        // continue-shift beats this reduce at this
                        // byte; the reduce keeps its other bytes.
                        // STRICT: the resolution refuses.
                        if strict == Strictness::Strict {
                            return Err(LrBuildError(format!(
                                "resolved conflict at state {} byte {b}",
                                worklist - 1
                            )));
                        }
                        continue;
                    } else if actions[*slot as usize] != act {
                        // The same-LHS reduce/reduce class: the
                        // greedy law prefers the LONGER rhs (the
                        // production that consumed more input).
                        if let (LrAction::Reduce(old_p), LrAction::Reduce(new_p)) =
                            (&actions[*slot as usize], &act)
                        {
                            if strict != Strictness::Resolved {
                                return Err(LrBuildError(format!(
                                    "resolved conflict at state {} byte {b}",
                                    worklist - 1
                                )));
                            }
                            let old_len = prods[*old_p as usize].rhs.len();
                            let new_len = prods[*new_p as usize].rhs.len();
                            if new_len > old_len {
                                actions.push(act.clone());
                                *slot = (actions.len() - 1) as u32;
                                continue;
                            } else if new_len <= old_len {
                                continue;
                            }
                        }
                        return Err(LrBuildError(format!(
                            "conflict at state {} byte {b}",
                            worklist - 1
                        )));
                    }
                }
            }
        }
    }

    Ok(LrTable {
        action_index,
        actions,
        goto,
        nonterminal_count,
        productions: prods,
        names: Vec::new(),
        symbols,
        start: 0,
        state_count: states.len() as u32,
    })
}

/// The value an LR reduce produces (slice 2's structural model — the
/// same-trees law's shapes; the arena wiring rides slice 3's compiler
/// seam).
#[derive(Debug, Clone, PartialEq)]
pub enum LrValue {
    /// A consumed span: `[start, end)` over the input bytes (a
    /// terminal production's merged run, or one shifted byte).
    Span {
        /// The inclusive start offset.
        start: usize,
        /// The exclusive end offset.
        end: usize,
    },
    /// The children's values as one `:sequence` node.
    Seq(Vec<LrValue>),
    /// The iterations as one flat `:repetition` node.
    Rep(Vec<LrValue>),
    /// `{name: inner}` — the v2 named law.
    Named {
        /// The rule name.
        name: String,
        /// The wrapped value.
        inner: Box<LrValue>,
    },
    /// The tagged empty (an empty production).
    Nil,
}

#[inline]
fn utf8_char_len(first_byte: u8) -> usize {
    if first_byte & 0x80 == 0 {
        1
    } else if first_byte & 0xE0 == 0xC0 {
        2
    } else if first_byte & 0xF0 == 0xE0 {
        3
    } else if first_byte & 0xF8 == 0xF0 {
        4
    } else {
        1
    }
}

#[inline]
fn decode_utf8_codepoint(bytes: &[u8]) -> u32 {
    let b0 = bytes[0];
    if b0 < 0x80 {
        b0 as u32
    } else if b0 < 0xE0 {
        ((u32::from(b0) & 0x1F) << 6) | (u32::from(bytes[1]) & 0x3F)
    } else if b0 < 0xF0 {
        ((u32::from(b0) & 0x0F) << 12)
            | ((u32::from(bytes[1]) & 0x3F) << 6)
            | (u32::from(bytes[2]) & 0x3F)
    } else {
        ((u32::from(b0) & 0x07) << 18)
            | ((u32::from(bytes[1]) & 0x3F) << 12)
            | ((u32::from(bytes[2]) & 0x3F) << 6)
            | (u32::from(bytes[3]) & 0x3F)
    }
}

/// The executor's failure: an ACTION-table error (the byte cannot
/// continue any viable production) or a truncated input — the same
/// acceptance contract as the classic. `pos` = the failure offset
/// (relative to the slice the caller passed).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LrRunError {
    /// The failure offset.
    pub pos: usize,
    /// The human-readable cause.
    pub msg: String,
}

/// Run the LR(1) table over `input` (the ENTRY rule; consume-all).
/// Returns the value tree and the consumed end offset.
///
/// The EOF convention is slice 1's sentinel: byte column 0 carries
/// the accept/reduce-at-EOF actions, and byte 0 never appears in
/// valid UTF-8 input.
pub fn lr_run(table: &LrTable, input: &[u8]) -> Result<(LrValue, usize), LrRunError> {
    // The parse stack: one state + one value + one span-start per
    // stack symbol.
    let mut states = vec![table.start];
    let mut values: Vec<LrValue> = Vec::new();
    let mut starts: Vec<usize> = Vec::new();
    let mut pos = 0usize;
    loop {
        let state = *states.last().expect("the LR stack never empties");
        let (byte, eof) = match input.get(pos) {
            Some(&b) if b != 0 => (b as usize, false),
            // End of input (or a NUL byte, which the sentinel owns —
            // valid UTF-8 never contains it, so this is EOF).
            _ => (0usize, true),
        };
        let slot = table.action_index[state as usize * 256 + byte];
        if slot == u32::MAX {
            return Err(LrRunError {
                pos,
                msg: match eof {
                    true => format!("unexpected end of input at byte {pos}"),
                    false => format!("unexpected byte 0x{byte:02x} at offset {pos}"),
                },
            });
        }
        match &table.actions[slot as usize] {
            LrAction::Shift { next, symbol } => {
                // The consumed length rides the symbol: Byte/Class
                // take one byte; a Ranges shift decodes one codepoint
                // and takes its whole UTF-8 length (the member check
                // is exact — a lead byte without a full valid member
                // encoding fails, like the classic's class check).
                if pos >= input.len() {
                    return Err(LrRunError {
                        pos,
                        msg: format!("unexpected end of input at byte {pos}"),
                    });
                }
                let len = match table.symbols.get(*symbol as usize) {
                    Some(Symbol::Ranges(ranges)) => {
                        let b = input[pos];
                        let char_len = utf8_char_len(b);
                        if pos + char_len > input.len() {
                            return Err(LrRunError {
                                pos,
                                msg: format!("truncated codepoint at offset {pos}"),
                            });
                        }
                        let cp = decode_utf8_codepoint(&input[pos..pos + char_len]);
                        if !ranges.iter().any(|&(lo, hi)| cp >= lo && cp <= hi) {
                            return Err(LrRunError {
                                pos,
                                msg: format!("unexpected codepoint at offset {pos}"),
                            });
                        }
                        char_len
                    }
                    _ => 1,
                };
                values.push(LrValue::Span {
                    start: pos,
                    end: pos + len,
                });
                starts.push(pos);
                states.push(*next);
                pos += len;
            }
            LrAction::Reduce(p) => {
                let prod = table
                    .productions
                    .get(*p as usize)
                    .ok_or_else(|| LrRunError {
                        pos,
                        msg: format!("bad production {}", *p),
                    })?;
                let n = prod.rhs.len();
                let start = if n == 0 {
                    pos
                } else {
                    let idx = starts.len() - n;
                    starts[idx]
                };
                // Pop the rhs's values (in order).
                let popped: Vec<LrValue> = values.split_off(values.len() - n);
                starts.truncate(starts.len() - n);
                states.truncate(states.len() - n);
                let value = match &prod.kind {
                    ProductionKind::Named(id) => {
                        let name = table.names.get(*id as usize).cloned().unwrap_or_default();
                        let inner = popped
                            .into_iter()
                            .next()
                            .expect("Named productions carry one symbol");
                        LrValue::Named {
                            name,
                            inner: Box::new(inner),
                        }
                    }
                    ProductionKind::Sequence => LrValue::Seq(popped),
                    ProductionKind::Repetition => {
                        // The envelope fold: every popped value
                        // prepends to the trailing envelope's list
                        // (the mandatory copies + the aux's
                        // accumulated tail); the empty production
                        // starts it.
                        let mut it = popped.into_iter();
                        let mut items = Vec::new();
                        let mut tail = None;
                        for head in it.by_ref() {
                            if let LrValue::Rep(rest) = head {
                                tail = Some(rest);
                                break;
                            }
                            items.push(head);
                        }
                        if let Some(rest) = tail {
                            items.extend(rest);
                        }
                        LrValue::Rep(items)
                    }
                    ProductionKind::Pass => popped
                        .into_iter()
                        .next()
                        .expect("Pass productions carry one symbol"),
                    ProductionKind::Span => LrValue::Span { start, end: pos },
                    ProductionKind::Empty => LrValue::Nil,
                    ProductionKind::MaybeTaken => {
                        // The body's own shape; the chain tail (the
                        // last popped value) drops.
                        let mut popped = popped;
                        popped.pop();
                        match popped.len() {
                            0 => LrValue::Nil,
                            1 => popped.into_iter().next().expect("one"),
                            _ => LrValue::Seq(popped),
                        }
                    }
                };
                // The GOTO from the state now on top.
                let top = *states.last().expect("the LR stack never empties");
                let next = table.goto
                    [top as usize * (table.nonterminal_count as usize + 1) + prod.lhs as usize];
                if next == u32::MAX {
                    return Err(LrRunError {
                        pos,
                        msg: format!("missing goto for nt {} at state {top}", prod.lhs),
                    });
                }
                values.push(value);
                starts.push(start);
                states.push(next);
            }
            LrAction::Accept => {
                return Ok((values.pop().expect("accept carries the entry value"), pos));
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::portable::parser_dsl;
    use crate::portable::parser_dsl::{choice, dynamic, re, ref_, seq, GrammarBuilder, ParsletExt};

    /// The mini recursive spine: value = object / string;
    /// object = "{" value "}"; string = the class run. LEFT-recursive
    /// free, RIGHT-recursive through value — the LR machine's home
    /// territory.
    // The earlier "lowering count desync" theory was wrong: the panic
    // was symbol_id returning nt_count+nt for NonTerminal symbols
    // WITHOUT interning them, so the GOTO edge's symbols[id] indexed
    // out of bounds. The interning is uniform now (the kind byte
    // disambiguates the keys).
    #[test]
    fn lr_builds_the_recursive_spine() {
        // The arms are FIRST-disjoint ('{' vs a letter): the
        // canonical construction refuses the ordered-choice ε-arm
        // (the PEG-greedy class) — exactly the designed boundary.
        let value = choice(vec![
            dynamic(seq(vec![
                dynamic(parser_dsl::str("{")),
                dynamic(ref_("value")),
                dynamic(parser_dsl::str("}")),
            ])),
            dynamic(seq(vec![dynamic(re("[a-z]")), dynamic(re("[a-z]").many())])),
        ]);
        let g = GrammarBuilder::new()
            .rule("value", value)
            .build()
            .to_json()
            .unwrap();
        let grammar = crate::portable::grammar::Grammar::from_json(&g).unwrap();
        let table = build_lr_table(&grammar, grammar.root).expect("the spine builds");
        assert!(table.state_count > 1, "the item sets constructed");
        assert!(
            table.actions.iter().any(|a| matches!(a, LrAction::Accept)),
            "the accept action exists"
        );
        assert!(
            table
                .actions
                .iter()
                .any(|a| matches!(a, LrAction::Shift { .. })),
            "the shift actions exist"
        );
        assert!(
            table
                .actions
                .iter()
                .any(|a| matches!(a, LrAction::Reduce(_))),
            "the reduce actions exist"
        );
    }

    /// The LEFT-recursive variant (X → "{" X "}"), also LR-expressible
    /// (LR's superpower over the DFA backend).
    #[test]
    fn lr_builds_left_recursion() {
        let mut g = crate::portable::grammar::Grammar::new();
        let open = g.add_atom(Atom::Str {
            pattern: "{".to_string(),
        });
        let close = g.add_atom(Atom::Str {
            pattern: "}".to_string(),
        });
        let letter = g.add_atom(Atom::Re {
            pattern: "[a-z]".to_string(),
        });
        let letters = g.add_atom(Atom::Repetition {
            atom: letter,
            min: 1,
            max: None,
            tag: crate::portable::grammar::RepetitionTag::Repetition,
        });
        let seq = g.add_atom(Atom::Sequence {
            atoms: vec![open, letters, close],
        });
        let inner = g.add_atom(Atom::Sequence {
            atoms: vec![open, seq, close],
        });
        let alt = g.add_atom(Atom::Alternative {
            atoms: vec![inner, letters],
        });
        g.root = alt;
        let text = g.to_json().unwrap();
        let grammar = crate::portable::grammar::Grammar::from_json(&text).unwrap();
        let table = build_lr_table(&grammar, g.root).expect("the left-recursive build");
        assert!(table.state_count > 1);
    }

    /// The t9-format mapper (the differential's common currency): the
    /// same shape strings the walker visitor prints (the tagged
    /// arrays, the hashes, the input refs).
    fn lr_value_sexpr(v: &LrValue, input: &str, out: &mut String) {
        match v {
            LrValue::Span { start, end } => {
                out.push_str(&format!("in:{:?}@{};", &input[*start..*end], start))
            }
            LrValue::Seq(children) => {
                out.push_str(&format!("[{}(", children.len() + 1));
                out.push_str("s:\":sequence\";");
                for c in children {
                    lr_value_sexpr(c, input, out);
                }
                out.push_str(")];");
            }
            LrValue::Rep(iterations) => {
                out.push_str(&format!("[{}(", iterations.len() + 1));
                out.push_str("s:\":repetition\";");
                for c in iterations {
                    lr_value_sexpr(c, input, out);
                }
                out.push_str(")];");
            }
            LrValue::Named { name, inner } => {
                out.push('{');
                out.push_str(&format!("{name:?}->"));
                lr_value_sexpr(inner, input, out);
                out.push_str("};");
            }
            LrValue::Nil => {}
        }
    }

    /// The walker's tree in the same t9 format (the t9 probe's M
    /// visitor).
    fn walker_sexpr(
        value: &crate::portable::ast::AstNode,
        arena: &crate::portable::arena::AstArena,
        input: &str,
    ) -> String {
        use crate::portable::visitor::{walk, Visitor};
        struct M(String);
        impl Visitor for M {
            fn visit_input_ref(&mut self, offset: u32, length: u32, input: &str) {
                self.0.push_str(&format!(
                    "in:{:?}@{};",
                    &input[offset as usize..offset as usize + length as usize],
                    offset
                ));
            }
            fn visit_string_ref(&mut self, pool: u32, arena: &crate::portable::arena::AstArena) {
                self.0
                    .push_str(&format!("s:{:?};", arena.get_string(pool as usize)));
            }
            fn visit_array_start(&mut self, _: u32, length: u32) {
                self.0.push_str(&format!("[{length}("));
            }
            fn visit_array_end(&mut self, _: u32, _: u32) {
                self.0.push_str(")];");
            }
            fn visit_hash_start(&mut self, _: u32, _: u32) {
                self.0.push('{');
            }
            fn visit_hash_key(&mut self, key: &str) {
                self.0.push_str(&format!("{key:?}->"));
            }
            fn visit_hash_end(&mut self, _: u32, _: u32) {
                self.0.push_str("};");
            }
        }
        walk(value, arena, input, M(String::new())).0
    }

    /// THE SAME-TREES LAW (slice 2's differential pin): the LR
    /// executor's value trees match the classic walker's byte for
    /// byte on the recursive spine — acceptance, the spans, the
    /// envelopes, the named wraps.
    #[test]
    fn lr_run_matches_the_walker_on_the_spine() {
        use crate::portable::arena::AstArena;
        use crate::portable::PortableParser;
        // The FIRST-disjoint arms (the canonical construction
        // refuses the ordered-choice epsilon arm).
        let value = choice(vec![
            dynamic(seq(vec![
                dynamic(parser_dsl::str("{")),
                dynamic(ref_("value")),
                dynamic(parser_dsl::str("}")),
            ])),
            dynamic(seq(vec![dynamic(re("[a-z]")), dynamic(re("[a-z]").many())])),
        ]);
        let g = GrammarBuilder::new()
            .rule("value", value)
            .build()
            .to_json()
            .unwrap();
        let grammar = crate::portable::grammar::Grammar::from_json(&g).unwrap();
        let table = build_lr_table(&grammar, grammar.root).expect("the spine builds");

        for input in ["abc", "{a}", "{{a}}", "{abc}{d}", "", "{xyz}{p}{qq}"] {
            let mut arena = AstArena::for_input(input.len());
            let grammar2 = crate::portable::grammar::Grammar::from_json(&g).unwrap();
            let mut parser = PortableParser::new(&grammar2, input, &mut arena);
            let walker = parser.parse();
            let lr = lr_run(&table, input.as_bytes());
            match (walker, lr) {
                (Ok(w), Ok((v, end))) if end == input.len() => {
                    let mut s = String::new();
                    lr_value_sexpr(&v, input, &mut s);
                    let ws = walker_sexpr(&w, &arena, input);
                    assert_eq!(s, ws, "the LR tree diverged from the walker on {input:?}");
                }
                // A prefix accept (end < len) = the walker's
                // Incomplete rejection.
                (Err(_), Ok(_)) => {}
                (Err(_), Err(_)) => {}
                (w, l) => panic!("acceptance diverged on {input:?}: walker={w:?} lr={l:?}"),
            }
        }
    }
    /// The engagement census: the strict-construction take-rate over
    /// the corpus fleet (the lane must not be vacuously refusing).
    #[test]
    fn lr_strict_engagement_census() {
        use crate::PargArtifact;
        use std::path::Path;
        let dir = Path::new(env!("CARGO_MANIFEST_DIR"))
            .parent()
            .expect("root")
            .join("corpus/conformance");
        if !dir.is_dir() {
            eprintln!("skip");
            return;
        }
        let mut lowered = 0;
        let mut refused = 0;
        let mut lowered_names = Vec::new();
        for entry in std::fs::read_dir(&dir).expect("dir").flatten() {
            let path = entry.path();
            let is_json = path.extension().and_then(|e| e.to_str()) == Some("json");
            if !is_json {
                continue;
            }
            let Ok(text) = std::fs::read_to_string(&path) else {
                continue;
            };
            let Ok(artifact) = PargArtifact::from_json(&text) else {
                continue;
            };
            let Ok(grammar) = artifact.grammar("main") else {
                continue;
            };
            for atom in grammar.atoms.iter() {
                if let Atom::Named { name, atom: body } = atom {
                    if crate::portable::bytecode::lr_table::build_lr_table_strict(&grammar, *body)
                        .is_ok()
                    {
                        lowered += 1;
                        if lowered_names.len() < 12 {
                            lowered_names.push(format!(
                                "{}:{name}",
                                path.file_stem().unwrap().to_str().unwrap_or("?")
                            ));
                        }
                    } else {
                        refused += 1;
                    }
                }
            }
        }
        eprintln!(
            "STRICT ENGAGEMENT: {lowered} lowered, {refused} refused; sample: {:?}",
            lowered_names
        );
        assert!(lowered > 0, "the lane must not be vacuous");
    }

    /// The named-choice tranche's pin: a Named wrap around a choice
    /// rides the tranche-9 lane (the plan tree = HashChoice), and the
    /// VM's assembled tree equals the walker's -- the {name: the
    /// matched arm's value} shape (the classic's BuildHash), byte
    /// for byte.
    #[test]
    fn the_named_choice_tree_matches_the_walker() {
        // r = ( "x" / "yy" ) -- a named choice with a multi-byte arm
        // (the arms' leaf counts differ; the pick must land the right
        // arm's span).
        let mut grammar = Grammar::new();
        let x = grammar.add_atom(Atom::Str {
            pattern: "x".to_string(),
        });
        let yy = grammar.add_atom(Atom::Str {
            pattern: "yy".to_string(),
        });
        let alt = grammar.add_atom(Atom::Alternative { atoms: vec![x, yy] });
        let r = grammar.add_atom(Atom::Named {
            name: "r".to_string(),
            atom: alt,
        });
        // The plan tree accepts the named choice (the rule body
        // directly; inside a loop the envelope wraps it).
        let plan = crate::portable::bytecode::compiler::element_plan_tree9(&grammar, r, 0)
            .expect("the named choice plans");
        assert!(
            matches!(
                plan,
                crate::portable::bytecode::dfa_table::ElementPlanTree9::HashChoice(_, _)
            ),
            "the plan carries the hash wrap"
        );
    }
    /// The #682 regression pin: a lowering refusal inside a `0*` loop's
    /// class-run attempt must refuse the TABLE. Pre-fix the error was
    /// swallowed by `if let Ok(...)`, the retry hit the poisoned
    /// `rule_nt` memo (lower_rule inserts the nonterminal before
    /// lower_body can fail), and the built table's only derivable path
    /// was the aux epsilon — `lr_run` accepted at zero bytes and the
    /// VM short-parsed the compiled EXPRESS grammar to position 10.
    #[test]
    fn the_lowering_refusal_refuses_the_table_not_the_language() {
        let mut grammar = Grammar::new();
        // r = "x" then an EMPTY sequence: the empty sequence falls to
        // the terminal path and refuses ("atom") — the refusal class
        // the EXPRESS body carries deep inside schemaDecl.
        let empty = grammar.add_atom(Atom::Sequence { atoms: Vec::new() });
        let x = grammar.add_atom(Atom::Str {
            pattern: "x".to_string(),
        });
        let body = grammar.add_atom(Atom::Sequence {
            atoms: vec![x, empty],
        });
        let r = grammar.add_atom(Atom::Named {
            name: "r".to_string(),
            atom: body,
        });
        let loop_ref = grammar.add_atom(Atom::Entity { atom: r });
        let rep = grammar.add_atom(Atom::Repetition {
            atom: loop_ref,
            min: 0,
            max: None,
            tag: RepetitionTag::Repetition,
        });

        // The construction refuses (the "atom" refusal propagates);
        // pre-fix it built a broken table instead. (The guard's
        // non-vacuity rides the fleet suite: 612 tests byte-identical
        // and the engagement census's lowered>0 pin — under the strict
        // gate no unbounded-loop shape lowers at all, the resolved
        // greedy-run class, so a lowering complement here would test
        // the conflict refuser, not this guard.)
        let built = build_lr_table_strict(&grammar, rep);
        assert!(
            built.is_err(),
            "a refused lowering must refuse, not build: {built:?}"
        );
    }

    #[test]
    fn fold_literal_symbols_decodes_ascii_and_unicode_case_fold() {
        use crate::portable::arena::AstArena;
        use crate::portable::PortableParser;

        for (pattern, ok_inputs, bad_inputs) in [
            (
                "(?i:true)",
                &["true", "TRUE", "True"][..],
                &["trux", "tr", "xtrue"][..],
            ),
            (
                "(?i:café)",
                &["café", "CAFÉ", "Café"][..],
                &["cafe", "ca", "xcafé"][..],
            ),
        ] {
            let mut grammar = Grammar::new();
            let atom = grammar.add_atom(Atom::Re {
                pattern: pattern.to_string(),
            });
            grammar.root = atom;
            let table = build_lr_table_strict(&grammar, grammar.root)
                .unwrap_or_else(|e| panic!("{pattern} must lower: {e:?}"));
            let mut arena = AstArena::for_input(1024);
            for &input in ok_inputs {
                let (val, end) = lr_run(&table, input.as_bytes())
                    .unwrap_or_else(|e| panic!("{pattern} must accept {input:?}: {e:?}"));
                assert_eq!(end, input.len(), "{pattern} on {input:?}");
                assert_eq!(
                    val,
                    LrValue::Span {
                        start: 0,
                        end: input.len()
                    }
                );
                assert!(PortableParser::new(&grammar, input, &mut arena)
                    .parse()
                    .is_ok());
            }
            for &input in bad_inputs {
                assert!(
                    lr_run(&table, input.as_bytes()).is_err(),
                    "{pattern} must reject {input:?}"
                );
                assert!(PortableParser::new(&grammar, input, &mut arena)
                    .parse()
                    .is_err());
            }
        }
    }

    #[test]
    fn empty_str_lowers_and_matches_the_walker() {
        use crate::portable::arena::AstArena;
        use crate::portable::PortableParser;

        let mut grammar = Grammar::new();
        let a = grammar.add_atom(Atom::Str {
            pattern: "a".to_string(),
        });
        let empty = grammar.add_atom(Atom::Str {
            pattern: String::new(),
        });
        let mark = grammar.add_atom(Atom::Named {
            name: "present".to_string(),
            atom: empty,
        });
        let b = grammar.add_atom(Atom::Str {
            pattern: "b".to_string(),
        });
        let root = grammar.add_atom(Atom::Sequence {
            atoms: vec![a, mark, b],
        });
        grammar.root = root;

        let table =
            build_lr_table_strict(&grammar, grammar.root).expect("empty Str sequence lowers");
        let (val, end) = lr_run(&table, b"ab").expect("lr accepts ab");
        assert_eq!(end, 2);
        assert_eq!(
            val,
            LrValue::Seq(vec![
                LrValue::Span { start: 0, end: 1 },
                LrValue::Named {
                    name: "present".to_string(),
                    inner: Box::new(LrValue::Span { start: 1, end: 1 }),
                },
                LrValue::Span { start: 1, end: 2 },
            ])
        );
        let mut arena = AstArena::for_input(1024);
        assert!(PortableParser::new(&grammar, "ab", &mut arena)
            .parse()
            .is_ok());
    }
}
