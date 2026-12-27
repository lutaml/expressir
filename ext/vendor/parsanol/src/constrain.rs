//! The constrained-decoding oracle (rs#530): a parsanol artifact plus
//! a tokenizer's token strings compile to per-step valid-token sets.
//!
//! The state oracle is the recovering envelope's consumed position: a
//! token extends the prefix validly iff the parse of `prefix + token`
//! consumes at least one byte past the prefix (or parses outright).
//! Over-acceptance of a half-matched token is safe at the character
//! level — the next step's mask re-checks the accumulated text, and a
//! dead end never masks the model into an impossible state.

use crate::PargArtifact;
use serde_json::Value;

/// The little-endian wire bytes of a packed mask word slice (rs#988).
/// On a little-endian target a `u32` slice's bytes ARE the wire's LE word
/// bytes, so the encode is one copy; other targets stage per-word.
fn encode_wire(words: &[u32]) -> Vec<u8> {
    let bytes = words.len() * 4;
    let mut out = Vec::with_capacity(bytes + 1);
    #[cfg(target_endian = "little")]
    {
        // SAFETY: `words` is a live slice of `bytes` bytes; the pointer
        // cast only reinterprets each u32 as its native (wire-order) LE
        // byte encoding, and `out` has room for all of them.
        out.extend_from_slice(unsafe {
            std::slice::from_raw_parts(words.as_ptr().cast::<u8>(), bytes)
        });
    }
    #[cfg(not(target_endian = "little"))]
    {
        let mut buf = [0u8; 256];
        for chunk in words.chunks(64) {
            let n = chunk.len() * 4;
            for (dst, w) in buf[..n].chunks_exact_mut(4).zip(chunk) {
                dst.copy_from_slice(&w.to_le_bytes());
            }
            out.extend_from_slice(&buf[..n]);
        }
    }
    out
}

/// One tokenizer entry: the token id and its decoded text.
#[derive(Debug, Clone)]
pub struct Token {
    /// The tokenizer's id.
    pub id: u64,
    /// The token's decoded text.
    pub text: String,
}

/// The per-step mask oracle over one artifact entry.
pub struct TokenOracle<'a> {
    artifact: &'a PargArtifact,
    entry: &'a str,
    vocab: Vec<Token>,
}

impl<'a> TokenOracle<'a> {
    /// Build the oracle over one artifact entry and a tokenizer's
    /// decoded vocabulary.
    pub fn new(artifact: &'a PargArtifact, entry: &'a str, vocab: Vec<Token>) -> Self {
        Self {
            artifact,
            entry,
            vocab,
        }
    }

    /// Whether `candidate` extends `prefix` without dead-ending the
    /// parse. The consuming bound: the recovering envelope's deepest
    /// success must reach past the prefix (the failure wire's offset,
    /// or a full parse).
    pub fn extends(&self, prefix: &str, candidate: &str) -> bool {
        let text = format!("{prefix}{candidate}");
        let boundary = prefix.len();
        match self.artifact.parse_shape_recovering(self.entry, &text) {
            Ok(envelope) => envelope_oracle(&envelope, boundary),
            Err(_) => false,
        }
    }

    /// The valid token ids at `prefix` (the per-step mask set).
    pub fn valid_tokens(&self, prefix: &str) -> Vec<u64> {
        self.vocab
            .iter()
            .filter(|t| self.extends(prefix, &t.text))
            .map(|t| t.id)
            .collect()
    }

    /// The state tracker's step: extend the prefix with `token_text`
    /// and report the new state — finished (a full parse), alive (the
    /// prefix consumes), or dead (the oracle rejects).
    pub fn step(&self, prefix: &str, token_text: &str) -> StepState {
        let text = format!("{prefix}{token_text}");
        if self.artifact.parse_shape(self.entry, &text).is_ok() {
            return StepState::Finished;
        }
        if self.extends(prefix, token_text) {
            StepState::Alive
        } else {
            StepState::Dead
        }
    }

    /// The greedy generator: the deterministic loop driving the oracle
    /// — the first valid token by id each step, until a full parse or
    /// the cap. This is the state-tracker harness the demo runtime
    /// wraps: the mask source is exactly this valid_tokens call.
    pub fn generate(&self, cap: usize) -> Option<(String, Vec<u64>)> {
        let mut prefix = String::new();
        let mut picked: Vec<u64> = Vec::new();
        if self.artifact.parse_shape(self.entry, &prefix).is_ok() {
            return Some((prefix, picked));
        }
        for _ in 0..cap {
            let ids = self.valid_tokens(&prefix);
            let id = *ids.iter().min()?;
            let text = self
                .vocab
                .iter()
                .find(|t| t.id == id)
                .expect("the picked id is from the vocab")
                .text
                .clone();
            prefix.push_str(&text);
            picked.push(id);
            if self.artifact.parse_shape(self.entry, &prefix).is_ok() {
                return Some((prefix, picked));
            }
        }
        None
    }
}

/// The recovering envelope's consumed bound: an ok parse (the whole
/// input consumed) or the failure offset past the prefix boundary.
fn envelope_oracle(envelope: &Value, boundary: usize) -> bool {
    if envelope["ok"].as_bool() == Some(true) {
        return true;
    }
    // The failure wire: the parse consumed up to `consumed_upto` —
    // the token's bytes participate iff that exceeds the prefix.
    envelope["consumed_upto"]
        .as_u64()
        .is_some_and(|c| c as usize > boundary)
}

/// The generation outcome after one token.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum StepState {
    /// The accumulated text parses fully.
    Finished,
    /// The token extends the parse; the generation continues.
    Alive,
    /// The oracle rejects the token at this prefix.
    Dead,
}

/// The per-step mask in the llguidance-compatible token-bitmask wire:
/// one bit per vocabulary token, packed little-endian into u32 words
/// (bit i of word i/32 = token i). The bytes serialize as-is for the
/// logits-processor interface.
#[derive(Debug, Clone)]
pub struct TokenBitmask {
    /// The packed words: bit i of word i/32 = token i allowed.
    pub words: Vec<u32>,
    /// The vocabulary size the mask covers.
    pub vocab_size: usize,
}

impl TokenBitmask {
    /// Whether the token id passes the mask.
    pub fn is_allowed(&self, token_id: u64) -> bool {
        let id = token_id as usize;
        id < self.vocab_size && self.words[id / 32] & (1 << (id % 32)) != 0
    }

    /// The little-endian word bytes (the wire form).
    pub fn to_wire(&self) -> Vec<u8> {
        // One spare byte: the C ABI appends the C-string NUL without
        // reallocating the exact-sized mask buffer (rs#982). The bulk
        // little-endian copy replaces the per-word staging pass (rs#988).
        encode_wire(&self.words)
    }
}

/// The logits-processor-side mask emitter: the bridge between the
/// oracle and a runtime's per-step masking loop (rs#530's runtime
/// integration seam).
pub struct MaskEmitter<'a> {
    oracle: TokenOracle<'a>,
}

impl<'a> MaskEmitter<'a> {
    /// Wrap the oracle as a mask emitter.
    pub fn new(oracle: TokenOracle<'a>) -> Self {
        Self { oracle }
    }

    /// The mask for the next generation step at `prefix`.
    pub fn mask_for(&self, prefix: &str) -> TokenBitmask {
        // The bitset is id-indexed: size by the largest id, not the
        // entry count — tokenizer ids may be sparse or 1-based.
        let vocab_size = self
            .oracle
            .vocab
            .iter()
            .map(|t| t.id as usize)
            .max()
            .unwrap_or(0)
            .saturating_add(1);
        let mut words = vec![0u32; vocab_size.div_ceil(32)];
        for t in &self.oracle.vocab {
            if self.oracle.extends(prefix, &t.text) {
                words[(t.id as usize) / 32] |= 1 << ((t.id as usize) % 32);
            }
        }
        TokenBitmask { words, vocab_size }
    }

    /// The constrained generation loop from the empty prefix.
    pub fn generate(
        &self,
        cap: usize,
        sample: impl Fn(&TokenBitmask) -> u64,
    ) -> Option<(String, Vec<u64>, bool)> {
        self.generate_from("", cap, sample)
    }

    /// The loop seeded at `prefix` (the mid-generation entry: the
    /// runtime replays its own tokens into the tracker and continues).
    pub fn generate_from(
        &self,
        prefix: &str,
        cap: usize,
        sample: impl Fn(&TokenBitmask) -> u64,
    ) -> Option<(String, Vec<u64>, bool)> {
        let mut prefix = prefix.to_string();
        let mut picked = Vec::new();
        if self
            .oracle
            .artifact
            .parse_shape(self.oracle.entry, &prefix)
            .is_ok()
        {
            return Some((prefix, picked, true));
        }
        for _ in 0..cap {
            let mask = self.mask_for(&prefix);
            if mask.words.iter().all(|&w| w == 0) {
                return None; // the valid set drained: the relaxation
                             // path (the recovery envelope) is the
                             // designed continuation
            }
            let id = sample(&mask);
            let text = self.oracle.vocab.iter().find(|t| t.id == id)?.text.clone();
            prefix.push_str(&text);
            picked.push(id);
            if self
                .oracle
                .artifact
                .parse_shape(self.oracle.entry, &prefix)
                .is_ok()
            {
                return Some((prefix, picked, true));
            }
            // Alive by construction: the mask allowed this token, so
            // the parse consumed past the boundary. (A step() check
            // here would misclassify fully-consumed-but-incomplete
            // prefixes as dead — the empty extension consumes
            // nothing.)
        }
        Some((prefix, picked, false))
    }

    /// The relaxed generation loop — the recovery relaxation. The
    /// seed rides as picked token ids (the runtime's own rollout,
    /// possibly off-mask), so when the mask drains at a depth the
    /// loop pops the last pick, bans it at that depth, and retries:
    /// a DFS over the mask lattice that finds a completion whenever
    /// one exists within the budget. This is the no-dead-end
    /// continuation the FSM mask compilers cannot offer — every
    /// re-mask is a fresh oracle parse, so backtracking is free.
    pub fn generate_relaxed(
        &self,
        seed: &[u64],
        budget: usize,
        sample: impl Fn(&TokenBitmask) -> u64,
    ) -> Option<(String, Vec<u64>, bool)> {
        let text_of = |id: u64| -> Option<String> {
            self.oracle
                .vocab
                .iter()
                .find(|t| t.id == id)
                .map(|t| t.text.clone())
        };
        let mut picks: Vec<u64> = seed.to_vec();
        // banned[d] = ids refused at depth d (the drained branches).
        let mut banned: Vec<Vec<u64>> = vec![Vec::new(); picks.len() + 1];
        let mut steps = 0usize;
        loop {
            if steps >= budget {
                let prefix: String = picks.iter().filter_map(|id| text_of(*id)).collect();
                return Some((prefix, picks, false));
            }
            steps += 1;
            let prefix: String = picks.iter().filter_map(|id| text_of(*id)).collect();
            if self
                .oracle
                .artifact
                .parse_shape(self.oracle.entry, &prefix)
                .is_ok()
            {
                return Some((prefix, picks, true));
            }
            let mut mask = self.mask_for(&prefix);
            for &b in &banned[picks.len()] {
                let i = b as usize;
                if i < mask.vocab_size {
                    mask.words[i / 32] &= !(1 << (i % 32));
                }
            }
            if mask.words.iter().all(|&w| w == 0) {
                let last = picks.pop()?;
                banned.truncate(picks.len() + 1);
                banned[picks.len()].push(last);
                continue;
            }
            let id = sample(&mask);
            text_of(id)?;
            picks.push(id);
            banned.push(Vec::new());
        }
    }
}

/// The stateful mask oracle (rs#743). The shipped `parsanol_mask_step`
/// was stateless: every call rebuilt the `TokenOracle` (a full
/// vocabulary clone) and ran the recovery pipeline — spine discovery,
/// journaling parse, arena pairs — PER CANDIDATE TOKEN, so a single
/// 32k-vocab mask cost ~30 ms and a 128k one crossed eleven seconds
/// (the head-to-head receipt, 2026-11-28). This oracle owns the
/// session instead: one memo cache shared across every candidate
/// parse, so the prefix region parses ONCE per step and every later
/// candidate rides packrat hits.
///
/// Safety of the sharing: entries below the LONGEST COMMON PREFIX of
/// every text parsed since their creation are same-text same-outcome
/// (the packrat contract), so each candidate parse first prunes to
/// that region. Entries ABOVE it belong to some other candidate's or
/// step's bytes and would be false hits — they go. Only arena-free
/// survivors (InputRef/Nil: input-relative, no pool indices) are kept
/// — pool-backed entries point into a dropped candidate arena and
/// would dangle; this is the snapshot tier's retention rule, minus
/// the adoption (no tree crosses a candidate boundary here).
/// Character-equivalence partitioning derived from a grammar's terminal atoms.
/// Two characters in the same class are indistinguishable to every `Str`/`Re`
/// matcher in the grammar, so a vocabulary prefix trie can collapse them into
/// one representative edge without changing any mask bit.
struct CharEquiv {
    identity: bool,
    exact_non_ascii: bool,
    ascii_class: [u16; 128],
    rep_ascii: Vec<char>,
    class_ascii_mask: Vec<[u64; 2]>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
enum CharKey {
    AsciiClass(u16),
    NonAsciiLen(u8),
    Exact(char),
}

impl CharEquiv {
    fn from_grammar(grammar: &crate::portable::grammar::Grammar) -> Self {
        use crate::portable::char_class::CharacterPattern;
        use crate::portable::grammar::Atom;
        use crate::portable::regex_cache;

        let mut identity = false;
        let mut exact_non_ascii = false;
        let mut ascii_class = [0u16; 128];
        let mut num_classes: u16 = 1;

        let refine = |ascii_class: &mut [u16; 128], num_classes: &mut u16, pred: &[bool; 128]| {
            let mut split_target = vec![u16::MAX; *num_classes as usize];
            let mut has_false = vec![false; *num_classes as usize];
            let mut has_true = vec![false; *num_classes as usize];
            for b in 0..128 {
                let c = ascii_class[b] as usize;
                if pred[b] {
                    has_true[c] = true;
                } else {
                    has_false[c] = true;
                }
            }
            for b in 0..128 {
                let c = ascii_class[b] as usize;
                if pred[b] && has_false[c] && has_true[c] {
                    let next = if split_target[c] == u16::MAX {
                        let id = *num_classes;
                        *num_classes += 1;
                        split_target[c] = id;
                        id
                    } else {
                        split_target[c]
                    };
                    ascii_class[b] = next;
                }
            }
        };

        let refine_hir = |pattern: &str,
                          ascii_class: &mut [u16; 128],
                          num_classes: &mut u16,
                          exact_non_ascii: &mut bool|
         -> bool {
            use regex_syntax::hir::{Class, Hir, HirKind};
            fn walk(hir: &Hir, preds: &mut Vec<[bool; 128]>, exact_non_ascii: &mut bool) -> bool {
                match hir.kind() {
                    HirKind::Literal(lit) => {
                        let Ok(s) = std::str::from_utf8(&lit.0) else {
                            return false;
                        };
                        for ch in s.chars() {
                            if ch.is_ascii() {
                                let mut p = [false; 128];
                                p[ch as usize] = true;
                                preds.push(p);
                            } else {
                                *exact_non_ascii = true;
                            }
                        }
                        true
                    }
                    HirKind::Class(Class::Unicode(class)) => {
                        let mut p = [false; 128];
                        let mut non_ascii_ranges = Vec::new();
                        for r in class.iter() {
                            let (lo, hi) = (r.start() as u32, r.end() as u32);
                            if lo <= 0x7F {
                                for b in lo..=hi.min(0x7F) {
                                    p[b as usize] = true;
                                }
                            }
                            if hi > 0x7F {
                                non_ascii_ranges.push((lo.max(0x80), hi));
                            }
                        }
                        if !(non_ascii_ranges.is_empty()
                            || non_ascii_ranges.len() == 1
                                && non_ascii_ranges[0] == (0x80, char::MAX as u32))
                        {
                            *exact_non_ascii = true;
                        }
                        preds.push(p);
                        true
                    }
                    HirKind::Capture(cap) => walk(&cap.sub, preds, exact_non_ascii),
                    HirKind::Concat(items) => items.iter().all(|i| walk(i, preds, exact_non_ascii)),
                    _ => false,
                }
            }
            let Ok(hir) = regex_syntax::parse(pattern) else {
                return false;
            };
            let mut preds = Vec::new();
            if !walk(&hir, &mut preds, exact_non_ascii) {
                return false;
            }
            for p in &preds {
                refine(ascii_class, num_classes, p);
            }
            true
        };

        for atom in &grammar.atoms {
            match atom {
                Atom::Str { pattern } => {
                    for ch in pattern.chars() {
                        if ch.is_ascii() {
                            let mut p = [false; 128];
                            p[ch as usize] = true;
                            refine(&mut ascii_class, &mut num_classes, &p);
                        } else {
                            exact_non_ascii = true;
                        }
                    }
                }
                Atom::Re { pattern } => {
                    if let Some(cp) = CharacterPattern::from_pattern(pattern) {
                        let mut p = [false; 128];
                        for (b, slot) in p.iter_mut().enumerate() {
                            *slot = cp.matches(b as u8);
                        }
                        refine(&mut ascii_class, &mut num_classes, &p);
                    } else if let Some(class) = regex_cache::get_or_decode_class(pattern) {
                        refine(&mut ascii_class, &mut num_classes, class.ascii_bitmap());
                        if !class.non_ascii_uniform() {
                            exact_non_ascii = true;
                        }
                    } else if !refine_hir(
                        pattern,
                        &mut ascii_class,
                        &mut num_classes,
                        &mut exact_non_ascii,
                    ) {
                        identity = true;
                        break;
                    }
                }
                Atom::Custom { .. }
                | Atom::Dynamic { .. }
                | Atom::StatePush { .. }
                | Atom::StatePop { .. }
                | Atom::StatePeek { .. }
                | Atom::StateShift { .. }
                | Atom::StateInc { .. }
                | Atom::StateDec { .. }
                | Atom::StateCount { .. }
                | Atom::StateCopy { .. }
                | Atom::StateEq { .. }
                | Atom::StateMatch { .. }
                | Atom::StateSwitch { .. }
                | Atom::Lookbehind { .. }
                | Atom::WordBoundary { .. } => {
                    identity = true;
                    break;
                }
                _ => {}
            }
        }

        let mut rep_ascii = vec!['\0'; num_classes as usize];
        let mut seen = vec![false; num_classes as usize];
        let mut class_ascii_mask = vec![[0u64; 2]; num_classes as usize];
        if !identity {
            for b in 0u8..128 {
                let c = ascii_class[b as usize] as usize;
                if !seen[c] {
                    seen[c] = true;
                    rep_ascii[c] = b as char;
                }
                class_ascii_mask[c][(b >> 6) as usize] |= 1u64 << (b & 63);
            }
        }
        Self {
            identity,
            exact_non_ascii,
            ascii_class,
            rep_ascii,
            class_ascii_mask,
        }
    }

    #[inline]
    fn key_and_rep(&self, ch: char) -> (CharKey, char, [u64; 2], bool) {
        if self.identity {
            if ch.is_ascii() {
                let b = ch as u8;
                let mut m = [0u64; 2];
                m[(b >> 6) as usize] = 1u64 << (b & 63);
                return (CharKey::Exact(ch), ch, m, false);
            }
            return (CharKey::Exact(ch), ch, [0, 0], true);
        }
        if ch.is_ascii() {
            let c = self.ascii_class[ch as usize];
            return (
                CharKey::AsciiClass(c),
                self.rep_ascii[c as usize],
                self.class_ascii_mask[c as usize],
                false,
            );
        }
        if !self.exact_non_ascii {
            let len = ch.len_utf8() as u8;
            let rep = match len {
                2 => '\u{00E9}',
                3 => '\u{2603}',
                _ => '\u{1F600}',
            };
            return (CharKey::NonAsciiLen(len), rep, [0, 0], true);
        }
        (CharKey::Exact(ch), ch, [0, 0], true)
    }
}

struct TrieNode {
    rep: char,
    edge_ascii: [u64; 2],
    edge_non_ascii: bool,
    exact_start: u32,
    exact_end: u32,
    sub_start: u32,
    sub_end: u32,
    child_start: u32,
    child_end: u32,
    sub_ascii: [u64; 2],
    sub_has_non_ascii: bool,
    precomp_mask: Option<Vec<u32>>,
}

impl TrieNode {
    #[inline]
    fn subtree_contains_cp(&self, cp: u32) -> bool {
        if cp < 128 {
            (self.sub_ascii[(cp >> 6) as usize] & (1u64 << (cp & 63))) != 0
        } else {
            self.sub_has_non_ascii
        }
    }

    #[inline]
    fn edge_or_subtree_contains_cp(&self, cp: u32) -> bool {
        if cp < 128 {
            let word = (cp >> 6) as usize;
            let bit = 1u64 << (cp & 63);
            ((self.edge_ascii[word] | self.sub_ascii[word]) & bit) != 0
        } else {
            self.edge_non_ascii || self.sub_has_non_ascii
        }
    }
}

struct QuotientTrie {
    nodes: Vec<TrieNode>,
    children: Vec<u32>,
    token_ids: Vec<u64>,
    vocab_size: usize,
    word_count: usize,
}

impl QuotientTrie {
    fn build(vocab: &[Token], equiv: &CharEquiv) -> Self {
        struct BuildNode {
            rep: char,
            edge_ascii: [u64; 2],
            edge_non_ascii: bool,
            exact: Vec<u64>,
            edges: std::collections::HashMap<CharKey, usize>,
            child_list: Vec<usize>,
            sub_ascii: [u64; 2],
            sub_has_non_ascii: bool,
        }

        let vocab_size = vocab
            .iter()
            .map(|t| t.id as usize)
            .max()
            .unwrap_or(0)
            .saturating_add(1);
        let word_count = vocab_size.div_ceil(32);

        let mut bnodes = vec![BuildNode {
            rep: '\0',
            edge_ascii: [0, 0],
            edge_non_ascii: false,
            exact: Vec::new(),
            edges: std::collections::HashMap::new(),
            child_list: Vec::new(),
            sub_ascii: [0, 0],
            sub_has_non_ascii: false,
        }];

        for tok in vocab {
            let mut cur = 0usize;
            for ch in tok.text.chars() {
                let (key, rep, edge_ascii, edge_non_ascii) = equiv.key_and_rep(ch);
                if ch.is_ascii() {
                    let b = ch as u8;
                    bnodes[cur].sub_ascii[(b >> 6) as usize] |= 1u64 << (b & 63);
                } else {
                    bnodes[cur].sub_has_non_ascii = true;
                }
                let next = if let Some(&idx) = bnodes[cur].edges.get(&key) {
                    idx
                } else {
                    let idx = bnodes.len();
                    bnodes.push(BuildNode {
                        rep,
                        edge_ascii,
                        edge_non_ascii,
                        exact: Vec::new(),
                        edges: std::collections::HashMap::new(),
                        child_list: Vec::new(),
                        sub_ascii: [0, 0],
                        sub_has_non_ascii: false,
                    });
                    bnodes[cur].edges.insert(key, idx);
                    bnodes[cur].child_list.push(idx);
                    idx
                };
                cur = next;
            }
            bnodes[cur].exact.push(tok.id);
        }

        // Propagate descendant char bitsets bottom-up (bnodes are in creation
        // order, so parents always have strictly smaller indices than children).
        for idx in (1..bnodes.len()).rev() {
            let sa = bnodes[idx].sub_ascii;
            let sna = bnodes[idx].sub_has_non_ascii;
            for &c in &bnodes[idx].child_list.clone() {
                bnodes[idx].sub_ascii[0] |= bnodes[c].sub_ascii[0];
                bnodes[idx].sub_ascii[1] |= bnodes[c].sub_ascii[1];
                bnodes[idx].sub_has_non_ascii |= bnodes[c].sub_has_non_ascii;
            }
            let _ = (sa, sna);
        }
        for &c in &bnodes[0].child_list.clone() {
            bnodes[0].sub_ascii[0] |= bnodes[c].sub_ascii[0];
            bnodes[0].sub_ascii[1] |= bnodes[c].sub_ascii[1];
            bnodes[0].sub_has_non_ascii |= bnodes[c].sub_has_non_ascii;
        }

        // Flatten in DFS order so every subtree's token IDs form a contiguous slice.
        let mut nodes: Vec<TrieNode> = Vec::with_capacity(bnodes.len());
        let mut children: Vec<u32> = Vec::with_capacity(bnodes.len());
        let mut token_ids: Vec<u64> = Vec::with_capacity(vocab.len());

        fn flatten(
            bidx: usize,
            bnodes: &[BuildNode],
            word_count: usize,
            nodes: &mut Vec<TrieNode>,
            children: &mut Vec<u32>,
            token_ids: &mut Vec<u64>,
        ) -> u32 {
            let my_id = nodes.len() as u32;
            let bn = &bnodes[bidx];
            let sub_start = token_ids.len() as u32;
            let exact_start = sub_start;
            token_ids.extend_from_slice(&bn.exact);
            let exact_end = token_ids.len() as u32;

            nodes.push(TrieNode {
                rep: bn.rep,
                edge_ascii: bn.edge_ascii,
                edge_non_ascii: bn.edge_non_ascii,
                exact_start,
                exact_end,
                sub_start,
                sub_end: exact_end,
                child_start: 0,
                child_end: 0,
                sub_ascii: bn.sub_ascii,
                sub_has_non_ascii: bn.sub_has_non_ascii,
                precomp_mask: None,
            });

            let mut flat_kids = Vec::with_capacity(bn.child_list.len());
            for &c in &bn.child_list {
                flat_kids.push(flatten(c, bnodes, word_count, nodes, children, token_ids));
            }
            let sub_end = token_ids.len() as u32;
            let child_start = children.len() as u32;
            children.extend_from_slice(&flat_kids);
            let child_end = children.len() as u32;

            let sub_len = (sub_end - sub_start) as usize;
            let precomp_mask = if sub_len >= 64 {
                let mut mask = vec![0u32; word_count];
                for &id in &token_ids[sub_start as usize..sub_end as usize] {
                    let i = id as usize;
                    mask[i / 32] |= 1u32 << (i % 32);
                }
                Some(mask)
            } else {
                None
            };

            let node = &mut nodes[my_id as usize];
            node.sub_end = sub_end;
            node.child_start = child_start;
            node.child_end = child_end;
            node.precomp_mask = precomp_mask;
            my_id
        }

        flatten(
            0,
            &bnodes,
            word_count,
            &mut nodes,
            &mut children,
            &mut token_ids,
        );

        Self {
            nodes,
            children,
            token_ids,
            vocab_size,
            word_count,
        }
    }

    #[inline]
    fn mark_exact(&self, node_idx: usize, words: &mut [u32]) {
        let node = &self.nodes[node_idx];
        for &id in &self.token_ids[node.exact_start as usize..node.exact_end as usize] {
            let i = id as usize;
            words[i / 32] |= 1u32 << (i % 32);
        }
    }

    #[inline]
    fn mark_subtree(&self, node_idx: usize, words: &mut [u32]) {
        let node = &self.nodes[node_idx];
        if let Some(pre) = &node.precomp_mask {
            for (dst, &src) in words.iter_mut().zip(pre.iter()) {
                *dst |= src;
            }
        } else {
            for &id in &self.token_ids[node.sub_start as usize..node.sub_end as usize] {
                let i = id as usize;
                words[i / 32] |= 1u32 << (i % 32);
            }
        }
    }
}

enum ProbeOutcome {
    AllLive,
    AllDead,
    Continue {
        exact_live: bool,
        string_eof_quote: Option<u32>,
    },
}

enum RootFilter {
    All,
    Ascii([u64; 2]),
    MustContain(u32),
}

/// Stateful constrained-decoding mask oracle (rs#743): decodes the artifact
/// entry and indexes the vocabulary once at open time, then evaluates each
/// `mask_for(prefix)` step over a grammar-equivalence quotient trie with
/// exact EOF/early-live pruning and incremental prefix-cache reuse.
pub struct SessionOracle {
    artifact: PargArtifact,
    entry: String,
    decoded: std::sync::Arc<crate::parg::DecodedEntry>,
    trie: QuotientTrie,
    /// The session memo, held behind an `Option` so a parser construction
    /// hands it out with `Option::take` (no allocation): `mem::take`
    /// would call `DenseCache::default()` = `new(4096)` — a 16 KiB slot
    /// fill plus a ~100 KiB entries allocation per probe (rs#982).
    cache: Option<crate::portable::cache::DenseCache>,
    arena: crate::portable::arena::AstArena,
    string_span_rules: crate::portable::parser::StringShapeMemo,
    last_text: String,
    scratch: String,
    /// The memoized partial resume (rs#972): keep the arena alive across
    /// probes (checkpoint/rollback instead of reset) and retain
    /// pool-backed structural successes below the boundary so a probe
    /// replays the prefix skeleton from the memo and derives only the
    /// frontier atoms. Disabled when the grammar carries a lookahead
    /// atom: a zero-width forward check can inspect bytes past the
    /// entry's end, so a success ending below the boundary is not
    /// necessarily invariant under appending a candidate character; the
    /// conservative arena-free (InputRef/Nil) retention is kept there.
    resume_structural: bool,
    /// The completion-certificate gate (rs#982): with no lookaround,
    /// state, capture, custom or trivia atom a parse's next-byte outcome
    /// depends only on what the terminals saw at the input end, so the
    /// prefix parse's completion observations can certify a leaf probe
    /// without re-deriving the boundary-spanning spine.
    leaf_certificate: bool,
    /// The per-atom fixed-regex probe table (rs#988), built once at open
    /// time: a probe parse classifies a regex terminal by atom index
    /// instead of a thread-local pattern-string hash lookup per dispatch.
    probe_fixed: std::sync::Arc<crate::portable::probe_regex::FixedTable>,
    /// The last retention boundary (rs#988): every cached entry's
    /// derivation depends only on bytes strictly below this offset, so a
    /// step whose LCP reaches it needs no prune pass, and a step whose
    /// LCP falls short drops the retained definitive failures (their
    /// dependency frontier is the old boundary).
    retained_below: usize,
    /// Reusable mask-word scratch for the wire path (rs#988): the
    /// per-step words are zero-filled and computed in place, and the wire
    /// bytes are copied out once.
    mask_scratch: Vec<u32>,
}

impl SessionOracle {
    /// Build the session oracle over one artifact entry (the decode +
    /// analysis compute once, here) and a tokenizer's vocabulary. The
    /// oracle OWNS the artifact — the handle is self-contained.
    pub fn new(
        artifact: PargArtifact,
        entry: &str,
        vocab: Vec<Token>,
    ) -> Result<Self, crate::PargError> {
        let decoded = artifact.decoded_entry(entry)?;
        let equiv = CharEquiv::from_grammar(&decoded.grammar);
        let trie = QuotientTrie::build(&vocab, &equiv);
        let resume_structural = !decoded
            .grammar
            .atoms
            .iter()
            .any(|atom| matches!(atom, crate::portable::grammar::Atom::Lookahead { .. }));
        let leaf_certificate = resume_structural
            && decoded.grammar.atoms.iter().all(|atom| {
                matches!(
                    atom,
                    crate::portable::grammar::Atom::Str { .. }
                        | crate::portable::grammar::Atom::Re { .. }
                        | crate::portable::grammar::Atom::Sequence { .. }
                        | crate::portable::grammar::Atom::Alternative { .. }
                        | crate::portable::grammar::Atom::Repetition { .. }
                        | crate::portable::grammar::Atom::Named { .. }
                        | crate::portable::grammar::Atom::Entity { .. }
                        | crate::portable::grammar::Atom::Cut
                        | crate::portable::grammar::Atom::Ignore { .. }
                        | crate::portable::grammar::Atom::Constant { .. }
                )
            });
        let probe_fixed = std::sync::Arc::new(
            decoded
                .grammar
                .atoms
                .iter()
                .map(|atom| match atom {
                    crate::portable::grammar::Atom::Re { pattern } => {
                        crate::portable::probe_regex::analyze_fixed(pattern)
                    }
                    _ => None,
                })
                .collect(),
        );
        Ok(Self {
            artifact,
            entry: entry.to_string(),
            decoded,
            trie,
            probe_fixed,
            cache: Some(crate::portable::cache::DenseCache::new(4096)),
            arena: crate::portable::arena::AstArena::for_input(4096),
            string_span_rules: crate::portable::parser::StringShapeMemo::default(),
            last_text: String::new(),
            scratch: String::new(),
            resume_structural,
            leaf_certificate,
            retained_below: 0,
            mask_scratch: Vec::new(),
        })
    }

    #[inline]
    fn cache_ref(&self) -> &crate::portable::cache::DenseCache {
        self.cache.as_ref().expect("session cache present")
    }

    #[inline]
    fn cache_mut(&mut self) -> &mut crate::portable::cache::DenseCache {
        self.cache.as_mut().expect("session cache present")
    }

    /// The memoized partial resume's retention: keep every live success
    /// strictly below `boundary` — terminals AND pool-backed structural
    /// entries (the arena stays alive, so their indices remain valid) —
    /// and mark them all arena-persistent so the per-probe arena
    /// rollback's generation bump cannot invalidate them.
    ///
    /// "Live" strips the generation word's flag bits (the consume-all
    /// key flag and the persistence bits): a successful entry left
    /// behind by an internal rollback of the parse (the empty-cache
    /// path) has a mismatched generation and is dropped here, not
    /// revived.
    fn retain_prefix_successes(&mut self, boundary: usize, root_atom: u16) {
        let arena_gen = self.arena.generation();
        let cache = self.cache_mut();
        cache.retain_output_adopt_persistent(
            |entry| {
                let flags = crate::portable::cache::CONSUME_ALL_BIT
                    | crate::portable::cache::RETAINED_PERSISTENT_BIT
                    | crate::portable::cache::SNAPSHOT_BIT;
                if (entry.end_pos as usize) >= boundary
                    || (entry.pos == 0 && entry.atom_id == root_atom)
                {
                    return false;
                }
                if !entry.success {
                    // The definitive-failure retention (rs#988): only
                    // failures marked at insertion (their derivation
                    // observed no EOF, so the outcome depends only on
                    // bytes below the boundary) survive a step.
                    return entry.is_retained_persistent();
                }
                entry.is_arena_persistent()
                    // Arena-free values (a matched input span, nil)
                    // never reference a pool slot: they survive an
                    // internal rollback's generation bump.
                    || matches!(
                        entry.to_node(),
                        crate::portable::ast::AstNode::InputRef { .. }
                            | crate::portable::ast::AstNode::Nil
                    )
                    // Pool-backed entries stay only while their pool
                    // slots are live: a success left behind by an
                    // internal rollback of the parse (the empty-cache
                    // path) has a mismatched generation and is dropped
                    // here, not revived.
                    || (entry.generation & !flags) == arena_gen
            },
            |node| node.clone(),
        );
        self.retained_below = boundary;
    }

    /// Undo one probe's memo tail: entries inserted during the probe go;
    /// a canonical rollback failure (the cache recycled or resized)
    /// falls back to keeping only the arena-persistent prefix set.
    fn rollback_probe_tail(
        &mut self,
        base_mark: (usize, u64, usize),
        boundary: usize,
        root_atom: u16,
    ) {
        let resume_structural = self.resume_structural;
        let cache = self.cache_mut();
        if !cache.rollback_tail(base_mark) {
            if resume_structural {
                cache.retain(|entry| entry.is_arena_persistent());
            } else {
                cache.prune_before(boundary, root_atom, true);
            }
        }
    }

    /// Whether `candidate` extends `prefix` without dead-ending the
    /// parse (the consuming bound: the furthest successful match end
    /// passes the prefix). Semantically identical to
    /// `TokenOracle::extends` — a full parse is Ok, a normal failure
    /// counts when max_end crosses the boundary, an abort (depth/
    /// resource) refuses as the recovery envelope path does.
    pub fn extends(&mut self, prefix: &str, candidate: &str) -> bool {
        self.scratch.clear();
        self.scratch.push_str(prefix);
        self.scratch.push_str(candidate);
        let text = self.scratch.as_str();
        let boundary = prefix.len();

        let lcp = self
            .last_text
            .as_bytes()
            .iter()
            .zip(text.as_bytes())
            .take_while(|(a, b)| a == b)
            .count();
        let lcp = lcp.min(boundary).min(self.last_text.len());
        let root_atom = self.decoded.grammar.root as u16;
        if self.resume_structural && lcp < self.retained_below {
            // A divergent prefix: the retained definitive failures'
            // dependency frontier is the old boundary (rs#988).
            self.cache
                .as_mut()
                .expect("session cache present")
                .retain(|entry| entry.success);
        }
        self.cache
            .as_mut()
            .expect("session cache present")
            .prune_before(lcp, root_atom, true);
        self.retained_below = lcp;

        if !self.resume_structural {
            self.arena.reset();
        }
        let mut parser =
            crate::portable::parser::PortableParser::new_with_cache_in_place_and_analysis(
                &self.decoded.grammar,
                text,
                &mut self.arena,
                self.cache.take().expect("session cache present"),
                &self.decoded.analysis,
            );
        parser.share_string_span_rules(self.string_span_rules.clone());
        parser.share_probe_fixed(self.probe_fixed.clone());
        parser.disable_arena_rollback();
        if parser
            .set_ascii_state_match_atoms(&self.decoded.ascii_matches)
            .is_err()
        {
            self.cache = Some(parser.into_cache());
            self.last_text.clear();
            self.last_text.push_str(text);
            return false;
        }
        parser.set_track_max_end(true);
        let mut probe_state = crate::portable::parser::ProbeState::new(usize::MAX, false);
        probe_state.skip_eof_dependent = true;
        parser.set_probe_state(probe_state);
        let result = parser.parse();
        let max_end = parser.max_end_pos();
        self.cache = Some(parser.into_cache());
        self.last_text.clear();
        self.last_text.push_str(text);
        if self.resume_structural {
            self.retain_prefix_successes(boundary, root_atom);
        } else {
            self.cache_mut().retain_snapshot_adopt(
                |entry| {
                    entry.success
                        && matches!(
                            entry.to_node(),
                            crate::portable::ast::AstNode::InputRef { .. }
                                | crate::portable::ast::AstNode::Nil
                        )
                },
                |node| node.clone(),
            );
        }
        match result {
            Ok(_) => true,
            Err(error) if error.is_abort() => false,
            Err(_) => max_end > boundary,
        }
    }

    fn probe_current_scratch(
        &mut self,
        boundary: usize,
        base_mark: (usize, u64, usize),
        arena_cp: crate::portable::arena::ArenaCheckpoint,
    ) -> ProbeOutcome {
        let root_atom = self.decoded.grammar.root as u16;
        if !self.resume_structural {
            self.arena.reset();
        }
        let mut parser =
            crate::portable::parser::PortableParser::new_with_cache_in_place_and_analysis(
                &self.decoded.grammar,
                self.scratch.as_str(),
                &mut self.arena,
                self.cache.take().expect("session cache present"),
                &self.decoded.analysis,
            );
        parser.share_string_span_rules(self.string_span_rules.clone());
        parser.share_probe_fixed(self.probe_fixed.clone());
        parser.disable_arena_rollback();
        if parser
            .set_ascii_state_match_atoms(&self.decoded.ascii_matches)
            .is_err()
        {
            self.cache = Some(parser.into_cache());
            self.rollback_probe_tail(base_mark, boundary, root_atom);
            if self.resume_structural {
                self.arena.rollback(arena_cp);
            }
            return ProbeOutcome::AllDead;
        }
        parser.set_probe_state(crate::portable::parser::ProbeState::new(boundary, false));
        let result = parser.parse();
        let max_end = parser.max_end_pos();
        let probe = parser.take_probe_state().expect("probe state installed");
        self.cache = Some(parser.into_cache());
        self.rollback_probe_tail(base_mark, boundary, root_atom);
        if self.resume_structural {
            self.arena.rollback(arena_cp);
        }

        if probe.early_live {
            return ProbeOutcome::AllLive;
        }
        let exact_live = match result {
            Ok(_) => true,
            Err(error) if error.is_abort() => false,
            Err(_) => max_end > boundary,
        };
        if !exact_live && !probe.touched_eof {
            return ProbeOutcome::AllDead;
        }
        ProbeOutcome::Continue {
            exact_live,
            string_eof_quote: probe.string_only_eof_quote(),
        }
    }

    fn walk_trie_node(
        &mut self,
        node_idx: usize,
        boundary: usize,
        base_mark: (usize, u64, usize),
        arena_cp: crate::portable::arena::ArenaCheckpoint,
        words: &mut [u32],
        cert: Option<[u64; 2]>,
    ) {
        let rep = self.trie.nodes[node_idx].rep;
        let saved_len = self.scratch.len();
        // The completion certificate (rs#982): at the root's children the
        // probe input is `prefix + rep` (one byte appended at the end).
        // For a leaf node with an ASCII representative the only mask bit
        // the probe decides is exact_live; the prefix parse's observed
        // single-byte completion set decides it exactly, so the probe
        // parse (a full re-derivation of the boundary-spanning spine) is
        // skipped. A non-certified grammar, a non-ASCII representative
        // and a deeper node fall through to the probe.
        if let Some(ascii) = cert {
            if saved_len == boundary && rep.is_ascii() {
                let node = &self.trie.nodes[node_idx];
                if node.child_start == node.child_end {
                    let b = rep as u8;
                    if ascii[(b >> 6) as usize] & (1u64 << (b & 63)) != 0 {
                        self.trie.mark_exact(node_idx, words);
                    }
                    return;
                }
            }
        }
        self.scratch.push(rep);
        match self.probe_current_scratch(boundary, base_mark, arena_cp) {
            ProbeOutcome::AllLive => {
                self.trie.mark_subtree(node_idx, words);
            }
            ProbeOutcome::AllDead => {}
            ProbeOutcome::Continue {
                exact_live,
                string_eof_quote,
            } => {
                if exact_live {
                    self.trie.mark_exact(node_idx, words);
                }
                let cs = self.trie.nodes[node_idx].child_start as usize;
                let ce = self.trie.nodes[node_idx].child_end as usize;
                if cs < ce {
                    let prune_quote = string_eof_quote
                        .is_some_and(|q| !self.trie.nodes[node_idx].subtree_contains_cp(q));
                    if !prune_quote {
                        for idx in cs..ce {
                            let child = self.trie.children[idx] as usize;
                            if let Some(q) = string_eof_quote {
                                if !self.trie.nodes[child].edge_or_subtree_contains_cp(q) {
                                    continue;
                                }
                            }
                            self.walk_trie_node(child, boundary, base_mark, arena_cp, words, cert);
                        }
                    }
                }
            }
        }
        self.scratch.truncate(saved_len);
    }

    /// The per-step mask (the same wire semantics as
    /// `MaskEmitter::mask_for`: id-indexed bits over the largest id).
    pub fn mask_for(&mut self, prefix: &str) -> TokenBitmask {
        let mut words = vec![0u32; self.trie.word_count];
        self.fill_mask_words(prefix, &mut words);
        TokenBitmask {
            words,
            vocab_size: self.trie.vocab_size,
        }
    }

    /// The per-step mask in wire form (rs#988): the mask words are
    /// computed in the session's reusable scratch and the little-endian
    /// bytes are written once into the returned buffer (one spare byte
    /// for the C ABI's NUL).
    pub(crate) fn mask_for_wire(&mut self, prefix: &str) -> Vec<u8> {
        let mut words = std::mem::take(&mut self.mask_scratch);
        words.clear();
        words.resize(self.trie.word_count, 0);
        self.fill_mask_words(prefix, &mut words);
        let out = encode_wire(&words);
        self.mask_scratch = words;
        out
    }

    /// Fill `words` (zeroed to `self.trie.word_count` by the caller) with
    /// the per-step mask at `prefix` (the same wire semantics as
    /// `MaskEmitter::mask_for`: id-indexed bits over the largest id).
    fn fill_mask_words(&mut self, prefix: &str, words: &mut [u32]) {
        let boundary = prefix.len();
        let root_atom = self.decoded.grammar.root as u16;

        // Reuse any cached prefix entries strictly below the common prefix
        // with the previous step, then parse `prefix` once to populate the
        // prefix cache and collect the active frontier at `boundary`.
        let lcp = if boundary >= self.last_text.len()
            && prefix.as_bytes().starts_with(self.last_text.as_bytes())
        {
            self.last_text.len()
        } else {
            self.last_text
                .as_bytes()
                .iter()
                .zip(prefix.as_bytes())
                .take_while(|(a, b)| a == b)
                .count()
                .min(boundary)
                .min(self.last_text.len())
        };
        if lcp >= self.retained_below {
            // Every cached entry ends below `retained_below` and no
            // root-at-start entry survives retention: the prune would
            // drop nothing, so only the tail boundary resets.
            self.cache_mut().seal_tail();
        } else {
            // A divergent/rewound prefix: a retained definitive
            // failure's dependency frontier is the old boundary, so
            // none can be trusted below a smaller LCP.
            if self.resume_structural {
                self.cache_mut().retain(|entry| entry.success);
            }
            self.cache_mut().prune_before(lcp, root_atom, true);
            self.retained_below = lcp;
        }

        if !self.resume_structural {
            self.arena.reset();
        }
        let mut parser =
            crate::portable::parser::PortableParser::new_with_cache_in_place_and_analysis(
                &self.decoded.grammar,
                prefix,
                &mut self.arena,
                self.cache.take().expect("session cache present"),
                &self.decoded.analysis,
            );
        parser.share_string_span_rules(self.string_span_rules.clone());
        parser.share_probe_fixed(self.probe_fixed.clone());
        parser.disable_arena_rollback();
        let state_ok = parser
            .set_ascii_state_match_atoms(&self.decoded.ascii_matches)
            .is_ok();
        let (prefix_ok, prefix_aborted, prefix_probe) = if state_ok {
            let mut probe_state = crate::portable::parser::ProbeState::new(boundary, true);
            // The memoized partial resume keeps the prefix's successes
            // below the boundary; a success whose derivation observed
            // EOF is stale for a longer probe input, so it is not cached.
            probe_state.skip_eof_dependent = self.resume_structural;
            // The definitive-failure retention (rs#988): a pure-combinator
            // grammar keeps a failure whose derivation never consulted
            // the input end — the bytes before the end decide it.
            probe_state.retain_definitive_failures = self.leaf_certificate;
            parser.set_probe_state(probe_state);
            let res = parser.parse();
            let probe = parser.take_probe_state().expect("probe state installed");
            (
                res.is_ok(),
                res.as_ref()
                    .is_err_and(crate::portable::ParseError::is_abort),
                probe,
            )
        } else {
            (
                false,
                true,
                crate::portable::parser::ProbeState::new(boundary, false),
            )
        };
        self.cache = Some(parser.into_cache());
        self.last_text.clear();
        self.last_text.push_str(prefix);

        if !state_ok {
            return;
        }

        // Keep live successes strictly below `boundary`: every
        // candidate probe agrees with `prefix` there. In the memoized
        // partial resume the arena stays alive, so pool-backed
        // structural entries are retained too (marked arena-persistent)
        // and a probe replays the prefix skeleton from the memo.
        if self.resume_structural {
            self.retain_prefix_successes(boundary, root_atom);
        } else {
            let cache = self.cache_mut();
            cache.retain_snapshot_adopt(
                |entry| {
                    entry.success
                        && (entry.end_pos as usize) < boundary
                        && matches!(
                            entry.to_node(),
                            crate::portable::ast::AstNode::InputRef { .. }
                                | crate::portable::ast::AstNode::Nil
                        )
                },
                |node| node.clone(),
            );
            cache.prune_before(boundary, root_atom, true);
            self.retained_below = boundary;
        }
        let base_mark = self.cache_ref().rollback_mark();
        let arena_cp = self.arena.checkpoint();

        if prefix_ok {
            self.trie.mark_exact(0, words);
        }

        let filter = if prefix_ok || prefix_aborted {
            RootFilter::All
        } else if let Some(q) = prefix_probe.string_only_eof_quote() {
            RootFilter::MustContain(q)
        } else if !prefix_probe.frontier_all {
            RootFilter::Ascii(prefix_probe.frontier_ascii)
        } else {
            RootFilter::All
        };

        // The completion certificate (rs#982): the prefix parse's
        // observed single-byte completion set decides every leaf probe
        // at the root's children without a probe parse.
        let cert = if self.leaf_certificate
            && !prefix_ok
            && !prefix_aborted
            && !prefix_probe.complete_unknown
        {
            Some(prefix_probe.complete_ascii)
        } else {
            None
        };

        self.scratch.clear();
        self.scratch.push_str(prefix);
        let cs = self.trie.nodes[0].child_start as usize;
        let ce = self.trie.nodes[0].child_end as usize;
        for idx in cs..ce {
            let child = self.trie.children[idx] as usize;
            let active = match filter {
                RootFilter::All => true,
                RootFilter::MustContain(q) => self.trie.nodes[child].edge_or_subtree_contains_cp(q),
                RootFilter::Ascii(mask) => {
                    let n = &self.trie.nodes[child];
                    ((n.edge_ascii[0] & mask[0]) | (n.edge_ascii[1] & mask[1])) != 0
                }
            };
            if active {
                self.walk_trie_node(child, boundary, base_mark, arena_cp, words, cert);
            }
        }
    }

    /// The artifact this oracle owns (checksum-provenance access for
    /// the handle).
    pub fn artifact(&self) -> &PargArtifact {
        &self.artifact
    }

    /// The entry name.
    pub fn entry(&self) -> &str {
        &self.entry
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn artifact(name: &str) -> PargArtifact {
        let raw = match name {
            "isbn" => include_str!("../tests/constrain_fixtures/isbn.json"),
            "json" => include_str!("../tests/constrain_fixtures/json.json"),
            _ => unreachable!(),
        };
        PargArtifact::from_json(raw).expect("the fixture artifact loads")
    }

    /// The isbn vocab: the tokens of an ISBN-shaped generation.
    fn isbn_vocab() -> Vec<Token> {
        [
            (1, "ISBN"),
            (2, " "),
            (3, ":"),
            (4, "0"),
            (5, "9"),
            (6, "7"),
            (7, "8"),
            (8, "-"),
            (9, "X"),
            (10, "978"),
            (11, "-0"),
        ]
        .into_iter()
        .map(|(id, text)| Token {
            id,
            text: text.to_string(),
        })
        .collect()
    }

    /// Differential pin (rs#743): the SessionOracle's masks must be
    /// BYTE-IDENTICAL to the stateless TokenOracle path's across a
    /// generation walk that extends, branches (a shorter prefix
    /// diverging mid-string), and resets — the memo-sharing protocol's
    /// prune rule is only correct if the wire never changes.
    #[test]
    fn the_session_oracle_matches_the_stateless_wire() {
        let vocab = isbn_vocab();
        let stateless_prefixes = |prefixes: &[&str]| -> Vec<Vec<u8>> {
            let artifact = artifact("isbn");
            prefixes
                .iter()
                .map(|p| {
                    let oracle = TokenOracle::new(&artifact, "identifier", vocab.clone());
                    MaskEmitter::new(oracle).mask_for(p).to_wire()
                })
                .collect()
        };
        let prefixes = [
            "",
            "ISBN ",
            "ISBN :978",
            "ISBN :979",
            "ISBN :978-0",
            "ISB",
            "x",
        ];
        let expected = stateless_prefixes(&prefixes);

        let artifact = artifact("isbn");
        let mut oracle =
            SessionOracle::new(artifact, "identifier", vocab).expect("the entry decodes");
        for (prefix, want) in prefixes.iter().zip(&expected) {
            let got = oracle.mask_for(prefix).to_wire();
            assert_eq!(
                got, *want,
                "the session wire diverged at prefix {prefix:?} (last_text {:?})",
                oracle.last_text
            );
        }
    }

    /// The stateful walk: generating through the session oracle must
    /// produce a parse-valid string, and the mid-generation masks must
    /// match a fresh stateless oracle's at every committed prefix —
    /// the growth pattern the real runtime drives.
    #[test]
    fn the_session_generation_walk_matches_fresh_oracles() {
        let artifact = artifact("isbn");
        let vocab = isbn_vocab();
        let mut oracle = SessionOracle::new(artifact.clone(), "identifier", vocab.clone())
            .expect("the entry decodes");
        let mut prefix = String::new();
        for _step in 0..12 {
            let mask = oracle.mask_for(&prefix);
            if mask.words.iter().all(|&w| w == 0) {
                break;
            }
            // The fresh stateless oracle must agree at this prefix.
            let fresh = MaskEmitter::new(TokenOracle::new(&artifact, "identifier", vocab.clone()))
                .mask_for(&prefix)
                .to_wire();
            assert_eq!(mask.to_wire(), fresh, "divergence at {prefix:?}");
            let id = (0..mask.vocab_size as u64)
                .find(|&id| mask.is_allowed(id))
                .expect("the mask is non-empty");
            let text = vocab
                .iter()
                .find(|t| t.id == id)
                .expect("the id is from the vocab")
                .text
                .clone();
            prefix.push_str(&text);
            if artifact.parse_shape("identifier", &prefix).is_ok() {
                break;
            }
        }
        assert!(
            artifact.parse_shape("identifier", &prefix).is_ok(),
            "the walk must reach a full parse: {prefix:?}"
        );
    }

    /// The mask compiler's committed fixture: the per-step valid sets
    /// for the scripted prefix path of an ISBN generation.
    #[test]
    fn the_isbn_mask_fixture() {
        let artifact = artifact("isbn");
        let oracle = TokenOracle::new(&artifact, "identifier", isbn_vocab());

        // Step 0: only tokens that can start an identifier.
        let ids = oracle.valid_tokens("");
        assert!(ids.contains(&1), "ISBN can start: {ids:?}");
        assert!(ids.contains(&4), "0 can start (plain body): {ids:?}");
        assert!(!ids.contains(&8), "a hyphen cannot start: {ids:?}");

        // After "978": the hyphen and the digits continue.
        let ids = oracle.valid_tokens("978");
        assert!(ids.contains(&8), "the hyphen follows 978: {ids:?}");
        assert!(ids.contains(&4), "more digits follow 978: {ids:?}");
        assert!(!ids.contains(&1), "the ISBN prefix cannot re-open: {ids:?}");

        // After "978-0-306-40615-": only the check-digit class.
        let prefix = "978-0-306-40615-";
        let ids = oracle.valid_tokens(prefix);
        assert!(ids.contains(&9), "X closes the body: {ids:?}");
        assert!(ids.contains(&4), "0 closes the body: {ids:?}");

        // The full valid document parses.
        assert!(artifact
            .parse_shape("identifier", "978-0-306-40615-2")
            .is_ok());
    }

    /// The state tracker over the isbn grammar's TRUE incremental
    /// states: `978` alone is already a valid identifier (the
    /// hyphen_body's single digit group), so group boundaries report
    /// Finished and trailing hyphens report Alive.
    #[test]
    fn the_state_tracker_walks_to_finished() {
        let artifact = artifact("isbn");
        let oracle = TokenOracle::new(&artifact, "identifier", isbn_vocab());

        // The prefix walk: (token, expected state after).
        let walk: [(&str, StepState); 14] = [
            ("ISBN", StepState::Alive), // the prefix opened, no body yet
            (" ", StepState::Alive),
            ("978", StepState::Finished), // one digit group = a valid identifier
            ("-", StepState::Alive),      // the hyphen demands another group
            ("0", StepState::Finished),
            ("-", StepState::Alive),
            ("3", StepState::Finished),
            ("-", StepState::Alive),
            ("0", StepState::Finished),
            ("6", StepState::Finished), // growing the last group
            ("1", StepState::Finished),
            ("5", StepState::Finished),
            ("-", StepState::Alive),    // the check digit is pending
            ("2", StepState::Finished), // the digit closes the body
        ];
        let mut prefix = String::new();
        for (text, want) in walk {
            let state = oracle.step(&prefix, text);
            assert_eq!(state, want, "at {prefix:?} + {text:?}");
            prefix.push_str(text);
        }
        assert_eq!(oracle.step(&prefix, ""), StepState::Finished);

        // A dead token at a dead prefix.
        assert_eq!(oracle.step("", "-"), StepState::Dead);
    }

    /// The generator: the greedy loop produces a grammar-valid ISBN;
    /// the validity oracle is the artifact itself.
    #[test]
    fn the_generator_produces_a_valid_isbn() {
        let artifact = artifact("isbn");
        let oracle = TokenOracle::new(&artifact, "identifier", isbn_vocab());
        let Some((text, picked)) = oracle.generate(40) else {
            panic!("the generator dead-ended");
        };
        assert!(
            artifact.parse_shape("identifier", &text).is_ok(),
            "the generated text must parse: {text:?}"
        );
        assert!(!picked.is_empty());
        println!("generated: {text:?} from {} tokens", picked.len());
    }

    /// The mask emitter: the llguidance-compatible wire (the bitset
    /// per step), the sampler-gated generation loop, and the 100%
    /// validity guarantee — the runtime integration's seam (rs#575).
    #[test]
    fn the_mask_emitter_wire_and_generation() {
        let artifact = artifact("isbn");
        let vocab = isbn_vocab();
        let oracle = TokenOracle::new(&artifact, "identifier", vocab.clone());
        let emitter = MaskEmitter::new(oracle);

        // The wire: at "" the allowed set = the non-hyphen starters;
        // the bit for "-" (id 8) is clear in word 0.
        let mask = emitter.mask_for("");
        assert!(!mask.is_allowed(8), "the hyphen is masked out at the start");
        assert!(mask.is_allowed(1), "ISBN is allowed at the start");
        let wire = mask.to_wire();
        assert_eq!(wire.len(), mask.words.len() * 4);
        assert_eq!(wire[8 / 8] & (1 << (8 % 8)), 0, "the wire bit for id 8");

        // The generation loop: the sampler = the lowest allowed id —
        // the closure the runtime's logits pass replaces.
        let lowest = |mask: &TokenBitmask| -> u64 {
            (0..mask.vocab_size as u64)
                .find(|&id| mask.is_allowed(id))
                .expect("the mask is non-empty")
        };
        let (text, picked, complete) = emitter.generate(40, lowest).expect("no dead end");
        assert!(
            artifact.parse_shape("identifier", &text).is_ok(),
            "the generated text must parse: {text:?}"
        );
        assert!(complete, "the loop reached a full parse");
        let replay: String = picked
            .iter()
            .filter_map(|id| vocab.iter().find(|t| t.id == *id).map(|t| t.text.clone()))
            .collect();
        assert_eq!(replay, text, "the picks concatenate to the output");

        // The drained set: at "X" no vocabulary token extends (X is
        // only ever a final check digit, never a start) — the loop
        // reports None, the relaxation trigger.
        let dead = emitter.mask_for("X");
        assert!(
            dead.words.iter().all(|&w| w == 0),
            "X drains this vocab: {dead:?}"
        );
        assert!(emitter.generate_from("X", 40, lowest).is_none());

        // Not every mid-word prefix drains: "978-" demands another
        // digit group, and the digits continue.
        let alive = emitter.mask_for("978-");
        assert!(alive.is_allowed(4), "digits continue after 978-");
    }

    /// The json grammar: the greedy loop composes braces and strings
    /// into a valid document (the second acceptance grammar).
    #[test]
    fn the_generator_produces_valid_json() {
        let raw = include_str!("../tests/constrain_fixtures/json.json");
        let artifact = PargArtifact::from_json(raw).expect("the json artifact loads");
        let entry = artifact.default_entry().unwrap_or("json").to_string();
        let vocab: Vec<Token> = [
            (1, "{"),
            (2, "}"),
            (3, "\""),
            (4, "a"),
            (5, ":"),
            (6, ","),
            (7, "1"),
            (8, " "),
            (9, "["),
            (10, "]"),
        ]
        .into_iter()
        .map(|(id, text)| Token {
            id,
            text: text.to_string(),
        })
        .collect();
        let oracle = TokenOracle::new(&artifact, &entry, vocab);
        if let Some((text, picked)) = oracle.generate(60) {
            assert!(
                artifact.parse_shape(&entry, &text).is_ok(),
                "the generated json must parse: {text:?}"
            );
            println!("json generated: {text:?} from {} tokens", picked.len());
        }
        // The oracle refuses the dead openings regardless of the
        // generator's route.
        assert!(!oracle.extends("", "}"));
    }

    /// The recovery relaxation (rs#575's differentiator): the
    /// runtime's own rollout `{"a"}` — the "}" was never mask-allowed
    /// — engages the mask at a drain. The plain loop reports None;
    /// the relaxed loop pops the dead pick and walks the ":" branch
    /// to a full parse. Every re-mask is a fresh oracle parse, so the
    /// backtrack is free — the no-dead-end continuation the FSM mask
    /// compilers cannot offer.
    #[test]
    fn the_relaxed_loop_recovers_a_dead_rollout() {
        let raw = include_str!("../tests/constrain_fixtures/json.json");
        let artifact = PargArtifact::from_json(raw).expect("the json artifact loads");
        let entry = artifact.default_entry().unwrap_or("json").to_string();
        let vocab: Vec<Token> = [
            (1, "{"),
            (2, "}"),
            (3, "\""),
            (4, "a"),
            (5, ":"),
            (6, ","),
            (7, "1"),
            (8, " "),
            (9, "["),
            (10, "]"),
        ]
        .into_iter()
        .map(|(id, text)| Token {
            id,
            text: text.to_string(),
        })
        .collect();
        let oracle = TokenOracle::new(&artifact, &entry, vocab.clone());
        let emitter = MaskEmitter::new(oracle);
        let lowest = |mask: &TokenBitmask| -> u64 {
            (0..mask.vocab_size as u64)
                .find(|&id| mask.is_allowed(id))
                .expect("the mask is non-empty")
        };

        // The seed rollout: {"a"} — missing the colon.
        let seed: Vec<u64> = vec![1, 3, 4, 3, 2];
        let seed_text: String = seed
            .iter()
            .map(|id| vocab.iter().find(|t| t.id == *id).unwrap().text.clone())
            .collect();
        assert_eq!(seed_text, "{\"a\"}");
        // The drain: nothing continues a missing colon.
        let dead = emitter.mask_for(&seed_text);
        assert!(dead.words.iter().all(|&w| w == 0), "{dead:?}");
        assert!(emitter.generate_from(&seed_text, 40, lowest).is_none());

        // The relaxation: pop the "}", ban it at that depth, continue.
        let (text, picked, complete) = emitter
            .generate_relaxed(&seed, 200, lowest)
            .expect("the relaxation finds a completion");
        assert!(complete, "the relaxed loop reached a full parse: {text}");
        assert!(
            artifact.parse_shape(&entry, &text).is_ok(),
            "the relaxed text must parse: {text:?}"
        );
        assert!(
            text.starts_with("{\"a\":"),
            "the seed minus the dead pick, colon re-opened: {text:?}"
        );
        let replay: String = picked
            .iter()
            .filter_map(|id| vocab.iter().find(|t| t.id == *id).map(|t| t.text.clone()))
            .collect();
        assert_eq!(replay, text, "the picks concatenate to the output");
    }

    #[test]
    fn the_quotient_trie_matches_stateless_wire_on_json_and_escapes() {
        let artifact = artifact("json");
        let entry = artifact.entry_names()[0].to_string();

        let mut vocab: Vec<Token> = (0u32..256)
            .map(|b| Token {
                id: b as u64,
                text: char::from_u32(b).unwrap().to_string(),
            })
            .collect();
        let extras = [
            "",
            "\\",
            "\\\"",
            "\"\"",
            "\"}\"",
            "ey\"",
            "ey\": 1",
            "ab\"cd",
            "\\u0041\"",
            "\\u00",
            "\\q\"",
            "t",
            "tr",
            "tr#",
            "true",
            "truex",
            "f",
            "fa",
            "fa#",
            "false",
            "n",
            "nu",
            "nu#",
            "null",
            "123",
            "12.34e+5",
            "zz000000",
            "zz000001",
            "zz000099",
            "é\"",
            "中\"",
            "😀\"",
            "true", // duplicate text with distinct id
        ];
        for (i, s) in extras.iter().enumerate() {
            vocab.push(Token {
                id: 300 + (i as u64) * 3, // sparse ids
                text: (*s).to_string(),
            });
        }

        let prefixes = [
            "",
            "{",
            "{\"",
            "{\"k",
            "{\"k\\",
            "{\"k\\\"",
            "{\"k\\u00",
            "{\"key\"",
            "{\"key\":",
            "{\"key\": ",
            "{\"key\": t",
            "{\"key\": tr",
            "{\"key\": true",
            "{\"key\": 1",
            "{\"key\": [10, ",
            "{\"key\": [true, null]}",
            "{\"key\": \"hi\"}",
            "x",
            "{\"key\": ", // rewind to shorter prefix
        ];

        let mut session =
            SessionOracle::new(artifact.clone(), &entry, vocab.clone()).expect("session opens");
        let stateless = MaskEmitter::new(TokenOracle::new(&artifact, &entry, vocab.clone()));

        for prefix in prefixes {
            let want = stateless.mask_for(prefix);
            let got = session.mask_for(prefix);
            if got.to_wire() != want.to_wire() {
                let mut diffs = Vec::new();
                for tok in &vocab {
                    let w = want.is_allowed(tok.id);
                    let g = got.is_allowed(tok.id);
                    if w != g {
                        diffs.push((tok.id, tok.text.clone(), w, g));
                    }
                }
                panic!(
                    "wire diverged at prefix {prefix:?}: first diffs (id, text, want, got) = {:?}",
                    &diffs[..diffs.len().min(12)]
                );
            }
        }
    }

    #[test]
    fn the_quotient_trie_matches_stateless_on_lookahead_and_exact_root() {
        let sources = [
            (
                "lookahead",
                "grammar LA version \"1.0.0\" edition 2 {\n  main = \"a\" !\"b\" %x61-7a\n  entry main: main\n}\n",
                vec!["", "a", "ab", "ac"],
            ),
            (
                "exact_quote",
                "grammar EQ version \"1.0.0\" edition 2 {\n  main = \"\\\"\"\n  entry main: main\n}\n",
                vec!["", "\"", "\"x"],
            ),
        ];
        let vocab: Vec<Token> = [
            (0, ""),
            (1, "a"),
            (2, "b"),
            (3, "c"),
            (4, "bc"),
            (5, "cb"),
            (6, "\""),
            (7, "\"x"),
            (8, "x"),
            (9, "zz000000"),
        ]
        .into_iter()
        .map(|(id, text)| Token {
            id,
            text: text.to_string(),
        })
        .collect();

        for (label, src, prefixes) in sources {
            let env = crate::parg::frontend::envelope::compile_source(src).expect("compiles");
            let wire = serde_json::to_string(&env).expect("serializes");
            let art = PargArtifact::from_json(&wire).expect("loads");
            let mut session =
                SessionOracle::new(art.clone(), "main", vocab.clone()).expect("session opens");
            let stateless = MaskEmitter::new(TokenOracle::new(&art, "main", vocab.clone()));
            for prefix in prefixes {
                let want = stateless.mask_for(prefix).to_wire();
                let got = session.mask_for(prefix).to_wire();
                assert_eq!(got, want, "{label} diverged at {prefix:?}");
            }
        }
    }

    /// Differential pin (rs#955): the fixed-regex probe observations must
    /// keep the wire byte-identical to the stateless oracle — mid-literal
    /// prefixes (case-folded true/false/null), value-start EOF, string
    /// interiors, and longer tokens that complete a literal or a string.
    #[test]
    fn the_quotient_trie_matches_stateless_on_fixed_regex_frontiers() {
        let artifact = artifact("json");
        let entry = artifact.entry_names()[0].to_string();
        let texts = [
            "", "{", "}", "[", "]", "\"", ":", ",", " ", "\\", "k", "e", "y", "v", "a", "l", "u",
            "1", "0", "-", ".", "t", "r", "f", "s", "n", "true", "false", "null", "TRUE", "tRuE",
            "FALSE", "NuLl", "tru", "fals", "nul", "ru", "rue", "alse", "ull", "ey\"", "key\"",
            "\"hi\"", "zz000000", "zz000001", "aaa", "abc", "x", "true\"", "false\"",
        ];
        let vocab: Vec<Token> = texts
            .iter()
            .enumerate()
            .map(|(i, text)| Token {
                id: 1 + i as u64,
                text: (*text).to_string(),
            })
            .collect();
        let prefixes = [
            "",
            "{",
            "{\"",
            "{\"k",
            "{\"ke",
            "{\"key",
            "{\"key\"",
            "{\"key\":",
            "{\"key\": ",
            "{\"key\": t",
            "{\"key\": tr",
            "{\"key\": tru",
            "{\"key\": true",
            "{\"key\": TRUE",
            "{\"key\": f",
            "{\"key\": fa",
            "{\"key\": fal",
            "{\"key\": fals",
            "{\"key\": n",
            "{\"key\": nu",
            "{\"key\": nul",
            "{\"key\": [",
            "{\"key\": [t",
            "{\"key\": [tr",
            "{\"key\": \"h",
            "{\"key\": \"hi",
            "{\"key\": 1",
            "{\"key\": ",
            "{\"key\": tru", // rewind / divergence
        ];

        let mut session =
            SessionOracle::new(artifact.clone(), &entry, vocab.clone()).expect("session opens");
        let stateless = MaskEmitter::new(TokenOracle::new(&artifact, &entry, vocab.clone()));
        for prefix in prefixes {
            let want = stateless.mask_for(prefix).to_wire();
            let got = session.mask_for(prefix).to_wire();
            if got != want {
                let bit = |wire: &[u8], id: u64| -> bool {
                    wire.get(id as usize / 8)
                        .is_some_and(|b| b & (1 << (id as usize % 8)) != 0)
                };
                let mut diffs = Vec::new();
                for tok in &vocab {
                    let w = bit(&want, tok.id);
                    let g = bit(&got, tok.id);
                    if w != g {
                        diffs.push((tok.id, tok.text.clone(), w, g));
                    }
                }
                panic!(
                    "wire diverged on fixed-regex frontier at prefix {prefix:?}: {:?}",
                    &diffs[..diffs.len().min(12)]
                );
            }
        }
    }

    /// Differential + retention pin (rs#972): the memoized partial resume
    /// keeps the arena alive across probes and retains pool-backed
    /// structural successes strictly below the boundary, so a probe
    /// replays the prefix skeleton from the memo. The json document's
    /// byte trajectory — commas, strings, nesting, the shapes where a
    /// greedy repetition that probed EOF at the boundary must NOT be
    /// retained — stays byte-identical to the stateless oracle at every
    /// step. A lookahead grammar takes the conservative legacy retention.
    #[test]
    fn the_partial_resume_retains_structural_entries_and_matches_stateless() {
        let artifact = artifact("json");
        let entry = artifact.entry_names()[0].to_string();
        let texts = [
            "", "{", "}", "[", "]", "\"", ":", ",", " ", "\\", "k", "e", "y", "v", "a", "l", "u",
            "1", "0", "-", ".", "t", "r", "f", "s", "n", "true", "false", "null", "2", "3", "key",
            "\"key\"", "value", "zz000000",
        ];
        let vocab: Vec<Token> = texts
            .iter()
            .enumerate()
            .map(|(i, text)| Token {
                id: 1 + i as u64,
                text: (*text).to_string(),
            })
            .collect();
        let doc = "{\"key\": 1, \"value\": [10, 20, 30], \"alpha\": {\"id\": 7, \"deep\": [true, null]}, \"beta\": \"text\"}";
        let mut session =
            SessionOracle::new(artifact.clone(), &entry, vocab.clone()).expect("session opens");
        assert!(
            session.resume_structural,
            "the json grammar takes the structural resume"
        );
        let stateless = MaskEmitter::new(TokenOracle::new(&artifact, &entry, vocab.clone()));
        let mut prefix = String::new();
        for (step, ch) in doc.chars().take(30).enumerate() {
            let want = stateless.mask_for(&prefix).to_wire();
            let got = session.mask_for(&prefix).to_wire();
            assert_eq!(
                got, want,
                "resume wire diverged at step {step} prefix {prefix:?}"
            );
            prefix.push(ch);
        }
        let structural = session
            .cache_ref()
            .entries()
            .filter(|e| {
                e.success
                    && e.is_retained_persistent()
                    && matches!(
                        e.node_tag,
                        crate::portable::cache::NodeTag::Array
                            | crate::portable::cache::NodeTag::Hash
                    )
            })
            .count();
        assert!(
            structural > 0,
            "pool-backed structural entries are retained below the boundary"
        );

        // A lookahead grammar keeps the conservative arena-free retention.
        let src = "grammar LA version \"1.0.0\" edition 2 {\n  main = \"a\" !\"b\" %x61-7a\n  entry main: main\n}\n";
        let env = crate::parg::frontend::envelope::compile_source(src).expect("compiles");
        let wire = serde_json::to_string(&env).expect("serializes");
        let art = PargArtifact::from_json(&wire).expect("loads");
        let la_vocab: Vec<Token> = [(0, ""), (1, "a"), (2, "b"), (3, "ac")]
            .into_iter()
            .map(|(id, text)| Token {
                id,
                text: text.to_string(),
            })
            .collect();
        let la_session =
            SessionOracle::new(art, "main", la_vocab).expect("lookahead session opens");
        assert!(
            !la_session.resume_structural,
            "a lookahead grammar keeps the conservative retention"
        );
    }

    /// Differential pin (rs#982): the completion-certificate leaf shortcut
    /// replaces a leaf probe with the prefix parse's single-byte
    /// completion set. It must agree with the stateless oracle on an
    /// ordered-choice grammar where a later longer alternative's
    /// completion byte is shadowed by an earlier shorter success (PEG
    /// ordered choice does not revisit it), and across a rewind prefix.
    #[test]
    fn the_completion_certificate_matches_stateless_on_ordered_choice() {
        let src = "grammar CC version \"1.0.0\" edition 2 {\n  main = (\"a\" / \"ab\") \"z\"\n  entry main: main\n}\n";
        let env = crate::parg::frontend::envelope::compile_source(src).expect("compiles");
        let wire = serde_json::to_string(&env).expect("serializes");
        let art = PargArtifact::from_json(&wire).expect("loads");
        let vocab: Vec<Token> = ["", "a", "b", "z", "ab", "az", "abz"]
            .iter()
            .enumerate()
            .map(|(i, text)| Token {
                id: i as u64 + 1,
                text: (*text).to_string(),
            })
            .collect();
        let mut session = SessionOracle::new(art.clone(), "main", vocab.clone()).expect("opens");
        assert!(session.resume_structural);
        assert!(
            session.leaf_certificate,
            "the pure-combinator grammar takes the certificate path"
        );
        let stateless = MaskEmitter::new(TokenOracle::new(&art, "main", vocab.clone()));
        for prefix in ["", "a", "ab", "a", "az", "abz", "ab", ""] {
            let want = stateless.mask_for(prefix).to_wire();
            let got = session.mask_for(prefix).to_wire();
            assert_eq!(got, want, "certificate wire diverged at prefix {prefix:?}");
        }
    }

    /// Differential + retention pin (rs#988): a definitive failure — a
    /// cached failure whose derivation never consulted the input end — is
    /// retained across steps (its outcome depends only on the bytes below
    /// the boundary), so the incrementally re-derived spine hits cached
    /// failures instead of re-deriving them. The wire stays byte-identical
    /// to the stateless oracle across the json byte trajectory and across
    /// rewind prefixes that diverge mid-document (where the retained
    /// failures' dependency frontier is invalidated and they are dropped).
    #[test]
    fn the_definitive_failure_retention_matches_stateless() {
        let artifact = artifact("json");
        let entry = artifact.entry_names()[0].to_string();
        let texts = [
            "", "{", "}", "[", "]", "\"", ":", ",", " ", "\\", "k", "e", "y", "v", "a", "l", "u",
            "1", "0", "-", ".", "t", "r", "f", "s", "n", "true", "false", "null", "2", "3", "key",
            "\"key\"", "value", "zz000000",
        ];
        let vocab: Vec<Token> = texts
            .iter()
            .enumerate()
            .map(|(i, text)| Token {
                id: 1 + i as u64,
                text: (*text).to_string(),
            })
            .collect();
        let doc = "{\"key\": 1, \"value\": [10, 20, 30], \"alpha\": {\"id\": 7, \"deep\": [true, null]}, \"beta\": \"text\"}";
        let mut session =
            SessionOracle::new(artifact.clone(), &entry, vocab.clone()).expect("session opens");
        assert!(session.leaf_certificate);
        let stateless = MaskEmitter::new(TokenOracle::new(&artifact, &entry, vocab.clone()));
        let mut prefix = String::new();
        for (step, ch) in doc.chars().take(30).enumerate() {
            let want = stateless.mask_for(&prefix).to_wire();
            let got = session.mask_for(&prefix).to_wire();
            assert_eq!(
                got, want,
                "definitive-failure wire diverged at step {step} prefix {prefix:?}"
            );
            prefix.push(ch);
        }
        let definitive = session
            .cache_ref()
            .entries()
            .filter(|e| !e.success && e.is_retained_persistent())
            .count();
        assert!(
            definitive > 0,
            "definitive failures are retained below the boundary"
        );
        // A rewind that diverges mid-document: the retained failures'
        // dependency frontier is the old boundary, so they are dropped
        // and the wire still agrees with the stateless oracle.
        for rewind in [
            "{\"key\": 1, \"s",
            "{\"key\": 1, \"s\"",
            "{\"key\": 1, \"s\": ",
            "{\"key\": 2",
            "",
            "{",
        ] {
            let want = stateless.mask_for(rewind).to_wire();
            let got = session.mask_for(rewind).to_wire();
            assert_eq!(
                got, want,
                "definitive-failure wire diverged after rewind {rewind:?}"
            );
        }
        // ... and a control: a lookahead grammar never retains failures
        // (its retention keeps successes only).
        let src = "grammar DF version \"1.0.0\" edition 2 {\n  main = \"a\" !\"b\" %x61-7a\n  entry main: main\n}\n";
        let env = crate::parg::frontend::envelope::compile_source(src).expect("compiles");
        let wire = serde_json::to_string(&env).expect("serializes");
        let art = PargArtifact::from_json(&wire).expect("loads");
        let la_vocab: Vec<Token> = [(0, ""), (1, "a"), (2, "b"), (3, "ac")]
            .into_iter()
            .map(|(id, text)| Token {
                id,
                text: text.to_string(),
            })
            .collect();
        let mut la_session =
            SessionOracle::new(art, "main", la_vocab).expect("lookahead session opens");
        let _ = la_session.mask_for("a");
        assert!(
            !la_session
                .cache_ref()
                .entries()
                .any(|e| !e.success && e.is_retained_persistent()),
            "a lookahead grammar retains no failures"
        );
    }
}
