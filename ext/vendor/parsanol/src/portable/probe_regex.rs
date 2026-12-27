//! Exact probe-time observations for fixed-length regex terminals (rs#955).
//!
//! During constrained-decoding probes (`ProbeState`) a general regex atom
//! currently marks the probe's EOF frontier as "all characters", because a
//! general regex can match a prefix of the input and fail only at EOF. That
//! conservatism is not needed when the pattern is a fixed-length sequence of
//! single-character literal/class positions: the match outcome at a position
//! is a per-position character predicate, so a failure is definitive as soon
//! as an existing ASCII byte violates its position's set, and at EOF the only
//! possible next bytes are the set at the current position.
//!
//! Each position carries an ASCII byte set and a "may admit non-ASCII" flag:
//! regex-syntax folds case-insensitive literals into Unicode classes (e.g.
//! `(?i:false)`'s `s` also matches `ſ` U+017F), so a position's class can
//! contain non-ASCII members. ASCII bytes are still decided exactly by the
//! ASCII set; non-ASCII input bytes fall back to the real regex (`Unknown`),
//! and an EOF continuation at a position admitting non-ASCII sets the
//! conservative frontier-all boolean alongside the exact ASCII bits.
//!
//! Anything not of this fixed shape returns `None` and the caller keeps the
//! conservative general-regex observation.

use std::cell::RefCell;
use std::collections::HashMap;
use std::sync::Arc;

/// The classification of an anchored match at a position, decided from the
/// fixed position sets without running the regex engine.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum FixedMatch {
    /// The full pattern matches at `pos` (length `len()`).
    Match,
    /// The existing bytes prove the pattern cannot match at `pos`; appending
    /// text cannot change it.
    Mismatch,
    /// The input ended mid-pattern after matching every available byte; the
    /// next position allows the given ASCII bytes (and possibly non-ASCII
    /// characters when `non_ascii` is set).
    Partial { ascii: [u64; 2], non_ascii: bool },
    /// A non-ASCII byte appeared in the checked span; the caller must run
    /// the real regex (the conservative probe observation applies).
    Unknown,
}

#[derive(Clone, Copy, Default)]
struct PosSet {
    ascii: [u64; 2],
    non_ascii: bool,
}

/// A fixed-length pattern: one character set per position.
pub(crate) struct FixedRegex {
    positions: Vec<PosSet>,
}

impl FixedRegex {
    pub(crate) fn len(&self) -> usize {
        self.positions.len()
    }

    /// The set allowed at the first position, when non-empty.
    pub(crate) fn start_set(&self) -> Option<([u64; 2], bool)> {
        let p = self.positions.first()?;
        (p.ascii != [0, 0] || p.non_ascii).then_some((p.ascii, p.non_ascii))
    }

    /// Decide the match at `pos` given the input and its remaining length.
    /// `remaining` must be > 0.
    pub(crate) fn classify(&self, input: &[u8], pos: usize, remaining: usize) -> FixedMatch {
        let plen = self.positions.len();
        let check = remaining.min(plen);
        for i in 0..check {
            let b = input[pos + i];
            if b >= 128 {
                return FixedMatch::Unknown;
            }
            if self.positions[i].ascii[(b >> 6) as usize] & (1u64 << (b & 63)) == 0 {
                return FixedMatch::Mismatch;
            }
        }
        if remaining >= plen {
            FixedMatch::Match
        } else {
            let p = self.positions[remaining];
            if p.ascii == [0, 0] && !p.non_ascii {
                FixedMatch::Mismatch
            } else {
                FixedMatch::Partial {
                    ascii: p.ascii,
                    non_ascii: p.non_ascii,
                }
            }
        }
    }
}

fn analyze(pattern: &str) -> Option<FixedRegex> {
    let hir = regex_syntax::parse(pattern).ok()?;
    let mut positions: Vec<PosSet> = Vec::new();
    walk(&hir, &mut positions)?;
    if positions.is_empty() {
        return None;
    }
    Some(FixedRegex { positions })
}

/// A per-atom table of the fixed-regex analyses (rs#988): built once by
/// the session oracle and shared with every parse it constructs, so a
/// probe parse classifies a terminal without a pattern-string lookup.
pub(crate) type FixedTable = Vec<Option<Arc<FixedRegex>>>;

/// Analyze a pattern without the thread-local string cache (rs#988): the
/// caller keeps the result in a per-atom table indexed by atom id.
pub(crate) fn analyze_fixed(pattern: &str) -> Option<Arc<FixedRegex>> {
    analyze(pattern).map(Arc::new)
}

fn push_byte(set: &mut [u64; 2], b: u8) {
    set[(b >> 6) as usize] |= 1u64 << (b & 63);
}

fn walk(hir: &regex_syntax::hir::Hir, positions: &mut Vec<PosSet>) -> Option<()> {
    use regex_syntax::hir::{Class, HirKind};
    match hir.kind() {
        HirKind::Literal(lit) => {
            let s = std::str::from_utf8(&lit.0).ok()?;
            for ch in s.chars() {
                if !ch.is_ascii() {
                    return None;
                }
                let mut set = PosSet::default();
                push_byte(&mut set.ascii, ch as u8);
                positions.push(set);
            }
            Some(())
        }
        HirKind::Class(Class::Unicode(class)) => {
            let mut set = PosSet::default();
            for r in class.iter() {
                let (lo, hi) = (r.start() as u32, r.end() as u32);
                if hi > 0x7F {
                    set.non_ascii = true;
                }
                let hi_ascii = hi.min(0x7F);
                let mut b = lo;
                while b <= hi_ascii {
                    push_byte(&mut set.ascii, b as u8);
                    b += 1;
                }
            }
            positions.push(set);
            Some(())
        }
        HirKind::Class(Class::Bytes(class)) => {
            let mut set = PosSet::default();
            for r in class.iter() {
                if u32::from(r.end()) > 0x7F {
                    return None;
                }
                for b in r.start()..=r.end() {
                    push_byte(&mut set.ascii, b);
                }
            }
            positions.push(set);
            Some(())
        }
        HirKind::Capture(cap) => walk(&cap.sub, positions),
        HirKind::Concat(items) => {
            for item in items {
                walk(item, positions)?;
            }
            Some(())
        }
        _ => None,
    }
}

thread_local! {
    static FIXED_CACHE: RefCell<HashMap<String, Option<Arc<FixedRegex>>>> =
        RefCell::new(HashMap::new());
}

/// The fixed-shape analysis of `pattern`, cached per thread. `None` when the
/// pattern is not a fixed-length sequence of single-character positions (the
/// caller keeps the conservative observation).
pub(crate) fn fixed_for(pattern: &str) -> Option<Arc<FixedRegex>> {
    if let Some(hit) = FIXED_CACHE.with(|cache| cache.borrow().get(pattern).cloned()) {
        return hit;
    }
    let analyzed = analyze(pattern).map(Arc::new);
    FIXED_CACHE.with(|cache| {
        cache
            .borrow_mut()
            .insert(pattern.to_string(), analyzed.clone())
    });
    analyzed
}

#[cfg(test)]
mod tests {
    use super::*;

    fn has(set: [u64; 2], b: u8) -> bool {
        set[(b >> 6) as usize] & (1u64 << (b & 63)) != 0
    }

    #[test]
    fn case_insensitive_literal_expands_to_position_sets() {
        let fixed = fixed_for("(?i:true)").expect("the case-folded literal is fixed");
        assert_eq!(fixed.len(), 4);
        assert_eq!(fixed.classify(b"TRUE", 0, 4), FixedMatch::Match);
        assert_eq!(fixed.classify(b"true", 0, 4), FixedMatch::Match);
        assert_eq!(fixed.classify(b"tRuE!", 0, 5), FixedMatch::Match);
        assert_eq!(fixed.classify(b"trux", 0, 4), FixedMatch::Mismatch);
        match fixed.classify(b"tru", 0, 3) {
            FixedMatch::Partial { ascii, non_ascii } => {
                assert!(has(ascii, b'E'));
                assert!(has(ascii, b'e'));
                assert!(!has(ascii, b'x'));
                assert!(!non_ascii);
            }
            other => panic!("expected Partial, got {other:?}"),
        }
    }

    #[test]
    fn case_folded_class_with_non_ascii_member_stays_fixed() {
        // (?i:false)'s `s` folds to long s (U+017F), a non-ASCII member.
        let fixed = fixed_for("(?i:false)").expect("case-folded false is fixed");
        assert_eq!(fixed.len(), 5);
        assert_eq!(fixed.classify(b"FALSE", 0, 5), FixedMatch::Match);
        assert_eq!(fixed.classify(b"false", 0, 5), FixedMatch::Match);
        assert_eq!(fixed.classify(b"falsx", 0, 5), FixedMatch::Mismatch);
        match fixed.classify(b"fal", 0, 3) {
            FixedMatch::Partial { ascii, non_ascii } => {
                assert!(has(ascii, b's'));
                assert!(has(ascii, b'S'));
                assert!(non_ascii, "the s position also admits U+017F");
            }
            other => panic!("expected Partial, got {other:?}"),
        }
        // A non-ASCII input byte defers to the real regex.
        let long_s = "fal\u{017F}e";
        let bytes = long_s.as_bytes();
        assert_eq!(fixed.classify(bytes, 0, bytes.len()), FixedMatch::Unknown);
        // The null literal has no non-ASCII fold member.
        let null = fixed_for("(?i:null)").expect("null is fixed");
        match null.classify(b"nu", 0, 2) {
            FixedMatch::Partial { ascii, non_ascii } => {
                assert!(has(ascii, b'l'));
                assert!(!non_ascii);
            }
            other => panic!("expected Partial, got {other:?}"),
        }
    }

    #[test]
    fn general_patterns_bail_out() {
        assert!(fixed_for("[0-9]+").is_none());
        assert!(fixed_for("(?i:true)+").is_none());
        let fixed = fixed_for("[\\x30-\\x39]").expect("digit class is fixed length 1");
        assert_eq!(fixed.len(), 1);
        assert_eq!(fixed.classify(b"5", 0, 1), FixedMatch::Match);
        assert_eq!(fixed.classify(b"x", 0, 1), FixedMatch::Mismatch);
    }
}
