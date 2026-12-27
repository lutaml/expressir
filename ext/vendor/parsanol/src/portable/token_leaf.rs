//! The fast path's leaf table (token-width fast path, stage 2).
//!
//! The splice tiers find the edited leaf by walking the run table; the
//! walk fails to pair candidates in whole regimes (design §2.1: the
//! bridge tails). The leaf table is the O(log n) lookup that walk
//! performs, held as session state instead: one row per input leaf,
//! sorted by offset, each carrying the leaf's slot, its producer and
//! the producer's certificate (S1, [`crate::portable::token_cert`]).
//!
//! Seeding pairs the arena's leaves with the parser's recorded frames
//! by exact span and takes the INNERMOST certified record as the
//! producer: by the recording rule every `try_atom_impl` whose value is
//! an input reference records a frame, innermost first, so the first
//! certified candidate in record order is the producer the fast path
//! re-lexes (design obligation O1). A leaf with no certified producer
//! is `Unsafe` forever -- the row may be looked up but never edited
//! through the fast path.
//!
//! Maintenance (the edit steps) is deliberately not here yet: an FP step
//! changes one row's length in place (order-stable), and a probe/bridge
//! step re-pairs the re-derived item's rows; stage 4 wires both behind
//! `PARG_NO_TOKEN_FASTPATH`. This stage is the table and its pairing
//! rule, with tests.

use crate::portable::token_cert::SlotCert;

/// One input leaf: the row the fast path looks up by offset.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct LeafRow {
    /// The leaf's start in the input.
    pub offset: u32,
    /// The leaf's length in bytes.
    pub length: u32,
    /// The input-reference slot holding it.
    pub slot: u32,
    /// The producer's certificate (`Unsafe` refuses the fast path).
    pub cert: SlotCert,
    /// The atom whose derivation produced the leaf (the innermost
    /// certified frame); `usize::MAX` when no certified frame paired.
    pub producer: usize,
    /// The spine run and item the leaf was recorded under, once the
    /// maintenance steps attach it (`None` at seeding).
    pub run: Option<(u16, u32)>,
}

/// The leaf table: rows sorted by offset (leaves never overlap at the
/// same offset; a strictly-inside edit adds or removes none).
#[derive(Debug, Clone)]
pub struct LeafTable {
    rows: Vec<LeafRow>,
    /// The arena's span shifts not yet applied to the rows (the step's
    /// O(rows) pass deferred: a shift is monotonic, so the rows stay
    /// sorted under it and lookups apply the pending shifts to a key).
    /// Materialized when a few accumulate.
    pending: Vec<(u32, i64)>,
    /// Whether the rows are known to be non-decreasing by offset. The
    /// repair's edits locate their rows by binary search, so an
    /// operation that could invert the order (a deletion's shift) drops
    /// the claim and the next edit re-proves it with one scan.
    sorted: bool,
    /// Rows retired by a boundary splice (marked with [`TOMBSTONE_SLOT`],
    /// skipped by every lookup and dropped by the next materialization).
    tombstones: usize,
    /// Rows inserted by a boundary splice since the last materialization:
    /// `(row, pending index at insertion)`. The row's offset is in the
    /// coordinates after `pending[..base]`; later pending shifts apply to
    /// it. Kept tiny (a materialization runs every few shifts).
    fresh: Vec<(LeafRow, usize)>,
}

/// Apply a slice of pending shifts to an offset (the same rule as
/// [`LeafTable::key`]).
#[inline]
fn apply_shifts(pending: &[(u32, i64)], offset: u32) -> u32 {
    let mut o = offset as i64;
    for &(cutoff, delta) in pending {
        if o >= cutoff as i64 {
            o += delta;
        }
    }
    o.max(0) as u32
}

/// Where a located leaf row lives: the materialized rows or the small
/// fresh side list.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum RowSlot {
    Rows(usize),
    Fresh(usize),
}

/// A retired row's slot marker: no live pool slot carries it.
const TOMBSTONE_SLOT: u32 = u32::MAX;

#[inline]
fn is_tombstone(row: &LeafRow) -> bool {
    row.slot == TOMBSTONE_SLOT
}

impl Default for LeafTable {
    fn default() -> Self {
        Self {
            rows: Vec::new(),
            pending: Vec::new(),
            sorted: true,
            tombstones: 0,
            fresh: Vec::new(),
        }
    }
}

/// Pending shifts kept before a materialization (each lookup applies
/// them per probe; a materialization is one O(rows) pass).
const PENDING_MAX: usize = 4;
/// A stretch of rows, `[lo, hi)`, and how far it moves.
type Stretch = (usize, usize, usize);
/// The most pieces a composed batch of [`PENDING_MAX`] shifts can split
/// the stored-offset axis into (each shift splits every piece once).
const MAX_PIECES: usize = 1 << PENDING_MAX;

#[inline]
fn push_piece(buf: &mut [(u32, i64); MAX_PIECES], n: &mut usize, start: u32, shift: i64) {
    if *n > 0 && buf[*n - 1].1 == shift {
        return;
    }
    debug_assert!(*n < MAX_PIECES);
    buf[*n] = (start, shift);
    *n += 1;
}

/// The first index at or after `from` whose offset is greater than
/// `offset` (what `rows.partition_point(|r| r.offset <= offset)` gives).
/// Galloped from `from` so a cluster of adds near one region costs a few
/// probes instead of one full-table binary search each.
#[inline]
fn partition_le_from(rows: &[LeafRow], from: usize, offset: u32) -> usize {
    let n = rows.len();
    if from >= n || rows[from].offset > offset {
        return from;
    }
    let mut lo = from;
    let mut step = 1usize;
    loop {
        let hi = lo.saturating_add(step);
        if hi >= n {
            return lo + 1 + rows[lo + 1..].partition_point(|r| r.offset <= offset);
        }
        if rows[hi].offset > offset {
            return lo + 1 + rows[lo + 1..hi].partition_point(|r| r.offset <= offset);
        }
        lo = hi;
        step = step.saturating_mul(2).max(1);
    }
}

impl LeafTable {
    /// Seed from a parse.
    ///
    /// `leaves` are `(slot, offset, length)` in any order (the arena's
    /// input references); `records` are `(atom, start, end)` in ABSOLUTE
    /// input coordinates, innermost first (the recording order);
    /// `cert` classifies an atom (the S1 certificate's `slot`). A leaf
    /// whose span matches no certified record is `Unsafe`.
    pub fn seed(
        leaves: impl IntoIterator<Item = (u32, u32, u32)>,
        records: &[(usize, u32, u32)],
        cert: impl Fn(usize) -> SlotCert,
    ) -> Self {
        // Pair by span in one pass, dense over the input and without a
        // hash: `head[start]` is the first rigid record at a start (an
        // index into `rigid`, stored + 1), `next` chains the rest.
        // Record order is innermost first, so a span is keyed once (the
        // first certified record wins) and never overwritten. Chains are
        // short (a literal and a class at most). O(leaves + records).
        let mut head: Vec<u32> = Vec::new();
        let mut next: Vec<u32> = Vec::new();
        let mut rigid: Vec<(u32, u32, usize)> = Vec::new(); // (end, start, atom)
        for &(atom, start, end) in records {
            if !cert(atom).is_rigid() {
                continue;
            }
            if head.len() <= start as usize {
                head.resize(start as usize + 1, 0);
            }
            let mut cursor = head[start as usize];
            let mut present = false;
            while cursor != 0 {
                let (e, _, _) = rigid[cursor as usize - 1];
                if e == end {
                    present = true;
                    break;
                }
                cursor = next[cursor as usize - 1];
            }
            if present {
                continue;
            }
            next.push(head[start as usize]);
            head[start as usize] = rigid.len() as u32 + 1;
            rigid.push((end, start, atom));
        }
        let producer_of = |offset: u32, length: u32| -> Option<usize> {
            let mut cursor = head.get(offset as usize).copied().unwrap_or(0);
            while cursor != 0 {
                let (end, _, atom) = rigid[cursor as usize - 1];
                if end == offset + length {
                    return Some(atom);
                }
                cursor = next[cursor as usize - 1];
            }
            None
        };
        let mut rows: Vec<LeafRow> = leaves
            .into_iter()
            .map(|(slot, offset, length)| {
                let producer = producer_of(offset, length);
                LeafRow {
                    offset,
                    length,
                    slot,
                    cert: producer.map(&cert).unwrap_or(SlotCert::Unsafe),
                    producer: producer.unwrap_or(usize::MAX),
                    run: None,
                }
            })
            .collect();
        rows.sort_unstable_by_key(|row| row.offset);
        Self {
            rows,
            pending: Vec::new(),
            sorted: true,
            tombstones: 0,
            fresh: Vec::new(),
        }
    }

    /// Whether the rows are non-decreasing by offset; a dropped claim
    /// is re-proved by one scan.
    fn sorted(&mut self) -> bool {
        if !self.sorted {
            self.sorted = self.rows.windows(2).all(|w| w[0].offset <= w[1].offset);
        }
        self.sorted
    }

    /// A row's offset in the CURRENT coordinates: the pending shifts
    /// applied in order (each cutoff is in the coordinates the earlier
    /// shifts produced).
    #[inline]
    fn key(&self, row: &LeafRow) -> u32 {
        let mut offset = row.offset as i64;
        for &(cutoff, delta) in &self.pending {
            if offset >= cutoff as i64 {
                offset += delta;
            }
        }
        offset.max(0) as u32
    }

    /// The row as the current coordinates see it.
    #[inline]
    fn effective(&self, row: &LeafRow) -> LeafRow {
        let mut row = *row;
        row.offset = self.key(&row);
        row
    }

    /// The arena's span shift (the same rule as `AstArena::shift_input_refs`):
    /// every leaf at or past `stale_start` moved by `delta`. Monotonic --
    /// the rows below stay, the rest move by one delta, so the order
    /// stands. Deferred: the rows are not walked until a few shifts
    /// accumulate; lookups apply the pending shifts to their key.
    pub fn shift(&mut self, stale_start: u32, delta: i64) {
        if self.pending.len() >= PENDING_MAX {
            self.materialize();
        }
        self.pending.push((stale_start, delta));
    }

    /// Apply the pending shifts to the rows.
    ///
    /// The batch composes into a PIECEWISE TRANSLATION over the stored
    /// offset axis: inside a piece the current offset is `stored + s`,
    /// and a shift `(cutoff, delta)` moves every current offset at or
    /// past the cutoff, which inside that piece is the stored range at or
    /// past `cutoff - s`. Each shift splits the pieces there (at most
    /// `2^PENDING_MAX`), so the rows walk in ONE forward pass with a
    /// piece cursor -- no per-row shift loop, and every stretch of rows
    /// that moves together moves by one add. (The old form ran one suffix
    /// walk per shift and a separate pass when a deletion met a row
    /// inside its deleted byte, then dropped the sorted claim -- forcing
    /// a whole-table re-proof scan even when the order stood.)
    ///
    /// The shifts apply in order with one clamp after all of them, the
    /// same value `key` gives, and the pass proves the order itself: the
    /// rows stored before the first moving stretch are untouched, and the
    /// suffix is checked against its predecessor as it is rewritten.
    fn materialize(&mut self) {
        if self.tombstones > 0 {
            self.rows.retain(|row| !is_tombstone(row));
            self.tombstones = 0;
        }
        let pending = std::mem::take(&mut self.pending);
        let fresh = std::mem::take(&mut self.fresh);
        if !pending.is_empty() {
            self.apply_pending(&pending);
        }
        if !fresh.is_empty() {
            let fresh_rows: Vec<LeafRow> = fresh
                .into_iter()
                .filter(|(row, _)| !is_tombstone(row))
                .map(|(mut row, base)| {
                    row.offset = apply_shifts(&pending[base..], row.offset);
                    row
                })
                .collect();
            self.merge_rows(fresh_rows);
        }
    }

    /// Apply a batch of pending shifts to the stored rows (the piecewise
    /// translation over the stored-offset axis; see [`Self::materialize`]).
    fn apply_pending(&mut self, pending: &[(u32, i64)]) {
        let mut pieces = [(0u32, 0i64); MAX_PIECES];
        let mut next = [(0u32, 0i64); MAX_PIECES];
        let mut np = 1usize;
        pieces[0] = (0, 0);
        for &(cutoff, delta) in pending {
            let mut nn = 0usize;
            let mut i = 0usize;
            while i < np {
                let (lo, s) = pieces[i];
                let hi = if i + 1 < np {
                    pieces[i + 1].0 as i64
                } else {
                    u32::MAX as i64 + 1
                };
                let t = cutoff as i64 - s;
                if t <= lo as i64 {
                    push_piece(&mut next, &mut nn, lo, s + delta);
                } else if t >= hi {
                    push_piece(&mut next, &mut nn, lo, s);
                } else {
                    push_piece(&mut next, &mut nn, lo, s);
                    push_piece(&mut next, &mut nn, t as u32, s + delta);
                }
                i += 1;
            }
            pieces[..nn].copy_from_slice(&next[..nn]);
            np = nn;
        }
        // The first piece that moves anything: rows stored below it keep
        // their offset (every piece before it has shift 0).
        let Some(start_piece) = (0..np).find(|&i| pieces[i].1 != 0) else {
            // The batch composes to the identity: no row moves.
            return;
        };
        if self.sorted {
            // The order can only invert where two consecutive NONEMPTY
            // pieces meet: inside a piece the map is strictly increasing
            // and the rows are sorted, so only the last row of one piece
            // against the first row of the next can invert.
            let mut ordered = true;
            let mut pts = [0usize; MAX_PIECES + 1];
            let mut i = 1usize;
            while i < np {
                pts[i] = self.rows.partition_point(|row| row.offset < pieces[i].0);
                i += 1;
            }
            pts[np] = self.rows.len();
            let mut prev_piece: Option<usize> = None;
            let mut i = 0usize;
            while i < np {
                if pts[i] < pts[i + 1] {
                    if let Some(j) = prev_piece {
                        let left =
                            (self.rows[pts[i] - 1].offset as i64 + pieces[j].1).max(0) as u32;
                        let right = (self.rows[pts[i]].offset as i64 + pieces[i].1).max(0) as u32;
                        if left > right {
                            ordered = false;
                            break;
                        }
                    }
                    prev_piece = Some(i);
                }
                i += 1;
            }
            let start = pts[start_piece];
            let clamp = pieces[..np].iter().any(|&(lo, s)| lo as i64 + s < 0);
            let mut shift = pieces[0].1;
            let mut next = 1usize;
            if clamp {
                for row in &mut self.rows[start..] {
                    while next < np && pieces[next].0 <= row.offset {
                        shift = pieces[next].1;
                        next += 1;
                    }
                    let o = row.offset as i64 + shift;
                    row.offset = if o < 0 { 0 } else { o as u32 };
                }
            } else {
                for row in &mut self.rows[start..] {
                    while next < np && pieces[next].0 <= row.offset {
                        shift = pieces[next].1;
                        next += 1;
                    }
                    row.offset = (row.offset as i64 + shift) as u32;
                }
            }
            self.sorted = ordered;
            return;
        }
        // The order claim was already dropped: rows are not sorted, so
        // each row finds its piece by binary search (at most 16 pieces)
        // and the pass re-proves the order exactly.
        let mut prev = 0u32;
        let mut ordered = true;
        for (i, row) in self.rows.iter_mut().enumerate() {
            let pi = pieces[..np].partition_point(|&(s, _)| s <= row.offset) - 1;
            let offset = (row.offset as i64 + pieces[pi].1).max(0) as u32;
            if i > 0 {
                ordered &= prev <= offset;
            }
            prev = offset;
            row.offset = offset;
        }
        self.sorted = ordered;
    }

    /// Merge sorted fresh rows (current coordinates) into the sorted table.
    fn merge_rows(&mut self, mut fresh: Vec<LeafRow>) {
        if fresh.is_empty() {
            return;
        }
        fresh.sort_unstable_by_key(|r| r.offset);
        if !self.sorted {
            self.rows.extend(fresh);
            self.rows.sort_unstable_by_key(|r| r.offset);
            self.sorted = true;
            return;
        }
        let n = self.rows.len();
        let k = fresh.len();
        if n == 0 {
            self.rows = fresh;
            return;
        }
        self.rows.reserve(k);
        let filler = self.rows[n - 1];
        self.rows.resize_with(n + k, || filler);
        let (mut i, mut j, mut d) = (n, k, n + k);
        while j > 0 {
            if i == 0 || fresh[j - 1].offset >= self.rows[i - 1].offset {
                self.rows[d - 1] = fresh[j - 1];
                j -= 1;
            } else {
                self.rows[d - 1] = self.rows[i - 1];
                i -= 1;
            }
            d -= 1;
        }
    }

    /// The fresh row at `i` in the current coordinates.
    #[inline]
    fn fresh_at(&self, i: usize) -> LeafRow {
        let (row, base) = self.fresh[i];
        let mut row = row;
        row.offset = apply_shifts(&self.pending[base..], row.offset);
        row
    }

    /// Whether a live row (including a fresh one) starts at `offset` in
    /// the current coordinates.
    pub(crate) fn has_live_row_at_current(&self, offset: u32) -> bool {
        if (0..self.fresh.len()).any(|i| {
            let r = self.fresh_at(i);
            !is_tombstone(&r) && r.offset == offset
        }) {
            return true;
        }
        let index = self.rows.partition_point(|row| self.key(row) <= offset);
        let mut i = index;
        while i > 0 {
            i -= 1;
            let row = &self.rows[i];
            if is_tombstone(row) {
                continue;
            }
            return self.key(row) == offset;
        }
        false
    }

    /// Record a boundary-inserted row (validated by the caller to start
    /// at `row.offset`, in the current coordinates): merged at the next
    /// materialization.
    pub(crate) fn push_fresh_row(&mut self, row: LeafRow) {
        debug_assert!(!is_tombstone(&row));
        self.fresh.push((row, self.pending.len()));
    }

    /// Force the pending shifts into the stored coordinates (the
    /// item-scoped repair works on stored offsets; the incumbent step
    /// pays one O(rows) pass either way).
    pub fn materialize_now(&mut self) {
        self.materialize();
    }

    /// Remove the rows whose offset lies inside one of `drop_spans`
    /// (the item the step re-derived, and the fresh sibling tails) and
    /// return them (the caller restores the memo-hit survivors by
    /// slot). `drop_spans` must be SORTED by start (the repair sorts
    /// the fresh leaves' spans); rows keep their order.
    pub fn drop_spans(&mut self, drop_spans: &[(u32, u32)]) -> Vec<LeafRow> {
        let dropped = self.rows_in_spans(drop_spans);
        if !dropped.is_empty() {
            self.replace_spans(drop_spans, Vec::new());
        }
        dropped
    }

    /// The rows whose offset lies inside `drop_spans` (sorted by
    /// start), in row order; the table stands.
    pub fn rows_in_spans(&mut self, drop_spans: &[(u32, u32)]) -> Vec<LeafRow> {
        self.materialize();
        if drop_spans.is_empty() {
            return Vec::new();
        }
        if self.sorted() {
            let rows = &self.rows;
            return self
                .dead_ranges(drop_spans)
                .into_iter()
                .flat_map(|(a, b)| rows[a..b].iter().copied())
                .collect();
        }
        let dead = Self::in_spans(drop_spans);
        self.rows
            .iter()
            .filter(|row| dead(row.offset))
            .copied()
            .collect()
    }

    /// Remove the rows inside `drop_spans` (sorted by start) and merge
    /// `add` in, keeping the table's order: the item-scoped repair's
    /// table edit in one pass.
    pub fn replace_spans(&mut self, drop_spans: &[(u32, u32)], mut add: Vec<LeafRow>) {
        if drop_spans.is_empty() && add.is_empty() {
            return;
        }
        add.sort_unstable_by_key(|row| row.offset);
        self.materialize();
        if self.sorted() {
            let ranges = self.dead_ranges(drop_spans);
            self.splice(&ranges, &add);
        } else {
            self.drop_unsorted(drop_spans);
            self.insert_unsorted(add);
        }
    }

    /// Insert rows (already sorted by offset) keeping the table's
    /// order: the item-scoped repair's adds, merged with the survivors.
    pub fn insert_sorted(&mut self, add: Vec<LeafRow>) {
        if add.is_empty() {
            return;
        }
        self.replace_spans(&[], add);
    }

    /// The index ranges of the rows inside `spans`: span `j` kills
    /// `[lo, min(hi, the start of the span two later))`, which is
    /// exactly what the scan's last-two rule tests, as contiguous
    /// ranges over rows sorted by offset.
    fn dead_ranges(&self, spans: &[(u32, u32)]) -> Vec<(usize, usize)> {
        let mut ranges: Vec<(usize, usize)> = Vec::new();
        for (j, &(lo, hi)) in spans.iter().enumerate() {
            let end = spans.get(j + 2).map_or(hi, |&(next, _)| hi.min(next));
            let a = self.rows.partition_point(|row| row.offset < lo);
            let b = self.rows.partition_point(|row| row.offset < end);
            if a >= b {
                continue;
            }
            match ranges.last_mut() {
                Some(last) if a <= last.1 => last.1 = last.1.max(b),
                _ => ranges.push((a, b)),
            }
        }
        ranges
    }

    /// The scan's drop test: the spans are sorted by start and
    /// leaf-sized, so the containing one, if any, is among the last two
    /// starting at or before the offset.
    fn in_spans(spans: &[(u32, u32)]) -> impl Fn(u32) -> bool + '_ {
        move |off| {
            let idx = spans.partition_point(|&(lo, _)| lo <= off);
            spans[..idx]
                .iter()
                .rev()
                .take(2)
                .any(|&(lo, hi)| off >= lo && off < hi)
        }
    }

    /// Remove the dead ranges and merge the sorted `add` in, over rows
    /// sorted by offset. The live rows between two consecutive changes
    /// share one shift, and such a stretch moves whole (`copy_within`):
    /// a row moves at most once, and a row between balanced changes --
    /// the repair's usual shape -- not at all. An add lands after a row
    /// of equal offset (the forward merge's rule).
    fn splice(&mut self, ranges: &[(usize, usize)], add: &[LeafRow]) {
        let n = self.rows.len();
        let dead: usize = ranges.iter().map(|&(a, b)| b - a).sum();
        // Each add's place: after every row not above it, past the dead
        // rows and the adds before it.
        let mut lands: Vec<usize> = Vec::with_capacity(add.len());
        let mut places: Vec<usize> = Vec::with_capacity(add.len());
        let (mut dead_le, mut r) = (0usize, 0usize);
        let mut cursor = 0usize;
        for (t, row) in add.iter().enumerate() {
            let land = partition_le_from(&self.rows, cursor, row.offset);
            cursor = land;
            while r < ranges.len() && ranges[r].1 <= land {
                dead_le += ranges[r].1 - ranges[r].0;
                r += 1;
            }
            let partly = ranges
                .get(r)
                .filter(|&&(a, _)| a < land)
                .map_or(0, |&(a, _)| land - a);
            lands.push(land);
            places.push(land - dead_le - partly + t);
        }
        // The changes as row positions: every dead range's two edges
        // and every add's land. The rows between two of them move by
        // `adds below - dead below`, which only a change alters.
        let mut bounds: Vec<usize> = Vec::with_capacity(2 + 2 * ranges.len() + add.len());
        bounds.extend([0, n]);
        bounds.extend(ranges.iter().flat_map(|&(a, b)| [a, b]));
        bounds.extend(lands.iter().copied());
        bounds.sort_unstable();
        bounds.dedup();
        // A positive shift moves up, highest first; a negative one
        // moves down, lowest first. Either way the cells a stretch
        // takes are its own, dead, or already moved: a stretch of the
        // other direction is never adjacent (dead cells sit between).
        let (mut up, mut down): (Vec<Stretch>, Vec<Stretch>) = (Vec::new(), Vec::new());
        let (mut dead_below, mut r) = (0usize, 0usize);
        let mut add_below = 0usize;
        for w in bounds.windows(2) {
            let (lo, hi) = (w[0], w[1]);
            while r < ranges.len() && ranges[r].1 <= lo {
                dead_below += ranges[r].1 - ranges[r].0;
                r += 1;
            }
            if ranges.get(r).is_some_and(|&(a, b)| a <= lo && hi <= b) {
                continue;
            }
            // `bounds` ascend, so the rows' offset at `lo` ascends too:
            // the add cursor only moves forward.
            let limit = self.rows[lo].offset;
            while add_below < add.len() && add[add_below].offset < limit {
                add_below += 1;
            }
            let adds_below = add_below;
            match adds_below.cmp(&dead_below) {
                std::cmp::Ordering::Greater => up.push((lo, hi, adds_below - dead_below)),
                std::cmp::Ordering::Less => down.push((lo, hi, dead_below - adds_below)),
                std::cmp::Ordering::Equal => {}
            }
        }
        let final_len = n - dead + add.len();
        self.rows.reserve(add.len());
        if final_len > n {
            self.rows.resize_with(final_len, || add[0]);
        }
        for &(lo, hi, shift) in up.iter().rev() {
            self.rows.copy_within(lo..hi, lo + shift);
        }
        for &(lo, hi, shift) in down.iter() {
            self.rows.copy_within(lo..hi, lo - shift);
        }
        for (row, place) in add.iter().zip(places) {
            self.rows[place] = *row;
        }
        self.rows.truncate(final_len);
    }

    /// The order-independent drop: every row takes the scan's test.
    fn drop_unsorted(&mut self, drop_spans: &[(u32, u32)]) -> Vec<LeafRow> {
        if drop_spans.is_empty() {
            return Vec::new();
        }
        let dead = Self::in_spans(drop_spans);
        let mut rows = std::mem::take(&mut self.rows);
        let mut dropped = Vec::new();
        let mut kept = Vec::with_capacity(rows.len());
        let (mut ordered, mut prev) = (true, 0);
        for row in rows.drain(..) {
            if dead(row.offset) {
                dropped.push(row);
            } else {
                ordered &= prev <= row.offset;
                prev = row.offset;
                kept.push(row);
            }
        }
        self.rows = kept;
        self.sorted = ordered;
        dropped
    }

    /// The order-independent insert: the forward merge into a new table.
    fn insert_unsorted(&mut self, add: Vec<LeafRow>) {
        let mut rows = std::mem::take(&mut self.rows);
        let mut out = Vec::with_capacity(rows.len() + add.len());
        let mut ai = 0usize;
        for row in rows.drain(..) {
            while ai < add.len() && add[ai].offset < row.offset {
                out.push(add[ai]);
                ai += 1;
            }
            out.push(row);
        }
        out.extend_from_slice(&add[ai..]);
        self.rows = out;
    }

    /// Give a row its producer (the lazy kernel pairing at consult).
    pub fn set_producer_at(&mut self, index: usize, producer: usize, cert: SlotCert) {
        self.rows[index].producer = producer;
        self.rows[index].cert = cert;
    }

    /// The rows, sorted by offset, in the table's STORED coordinates --
    /// before any pending shift (the step defers shifts; the engine reads
    /// the current coordinates through the `effective_` readers).
    pub fn rows(&self) -> &[LeafRow] {
        &self.rows
    }

    /// The rows, sorted by offset, in the current coordinates (the
    /// pending shifts applied; tests and diagnostics).
    pub fn effective_rows(&self) -> Vec<LeafRow> {
        let mut out: Vec<LeafRow> = self
            .rows
            .iter()
            .filter(|row| !is_tombstone(row))
            .map(|row| self.effective(row))
            .collect();
        for i in 0..self.fresh.len() {
            let row = self.fresh_at(i);
            if is_tombstone(&row) {
                continue;
            }
            let pos = out.partition_point(|r| r.offset <= row.offset);
            out.insert(pos, row);
        }
        out
    }

    /// The row at `index` in the current coordinates.
    pub fn row_at_index(&self, index: usize) -> LeafRow {
        self.effective(&self.rows[index])
    }

    /// The index of the row CONTAINING `offset` (the edit point's
    /// leaf): the last row starting at or before it, when that row's
    /// span covers it.
    pub fn row_index_at(&self, offset: u32) -> Option<usize> {
        // A fresh root-leaf row has no index; a lookup landing on it
        // declines (the boundary splice / incumbent handles it).
        if (0..self.fresh.len()).any(|i| {
            let r = self.fresh_at(i);
            !is_tombstone(&r) && r.offset <= offset && offset < r.offset + r.length
        }) {
            return None;
        }
        // The last row whose (current) offset is at or before `offset`.
        let index = self.rows.partition_point(|row| self.key(row) <= offset);
        let mut i = index;
        while i > 0 {
            i -= 1;
            let row = &self.rows[i];
            if is_tombstone(row) {
                continue;
            }
            return (offset < self.key(row) + row.length).then_some(i);
        }
        None
    }

    /// The row CONTAINING `offset` in the table's stored coordinates
    /// (before any pending shift).
    pub fn row_at(&self, offset: u32) -> Option<&LeafRow> {
        let index = self.rows.binary_search_by_key(&offset, |row| row.offset);
        let index = match index {
            Ok(index) => index,
            Err(0) => return None,
            Err(insert) => insert - 1,
        };
        let row = &self.rows[index];
        (offset < row.offset + row.length).then_some(row)
    }

    /// The row CONTAINING `offset` (the edit point's leaf) in the CURRENT
    /// coordinates -- what the fast path consults.
    pub fn effective_row_at(&self, offset: u32) -> Option<LeafRow> {
        Some(self.row_at_index(self.row_index_at(offset)?))
    }

    /// The row after the one at `index` (the next boundary, sorted by
    /// offset) in the table's stored coordinates.
    pub fn row_after(&self, index: usize) -> Option<&LeafRow> {
        let end = self.rows[index].offset + self.rows[index].length;
        self.rows[index + 1..]
            .iter()
            .find(|row| !is_tombstone(row) && row.offset >= end)
    }

    /// The row after the one at `index` (the next boundary, sorted by
    /// offset) in the CURRENT coordinates -- what the fast path's
    /// boundary check reads.
    pub fn effective_row_after(&self, index: usize) -> Option<LeafRow> {
        let end = self.key(&self.rows[index]) + self.rows[index].length;
        self.rows[index + 1..]
            .iter()
            .filter(|row| !is_tombstone(row))
            .map(|row| self.effective(row))
            .find(|row| row.offset >= end)
    }

    /// Rewrite one row's length in place (the fast path's step: the
    /// edit lay strictly inside the leaf, so its start and the sort
    /// order stand).
    pub fn set_length_at(&mut self, index: usize, length: u32) {
        self.rows[index].length = length;
    }

    /// Whether every row carries a certified producer (the fast path's
    /// per-leaf gate; the grammar-wide gate is `TokenCert::fastpath_ok`).
    pub fn all_certified(&self) -> bool {
        self.rows
            .iter()
            .filter(|row| !is_tombstone(row))
            .all(|row| row.cert.is_rigid())
            && self.fresh.iter().all(|(row, _)| row.cert.is_rigid())
    }

    /// Whether the rows' order claim holds (re-proving it with one scan
    /// when a deletion dropped it).
    pub(crate) fn ensure_ordered(&mut self) -> bool {
        self.sorted()
    }

    /// The last shift applied to the table, when any: the step's own
    /// shift (a boundary splice reads the pre-shift coordinates here).
    pub(crate) fn last_pending_shift(&self) -> Option<(u32, i64)> {
        self.pending.last().copied()
    }

    /// Retire the row at `index` (a boundary splice's deleted leaf): the
    /// row stays in place as a tombstone -- skipped by every lookup and
    /// dropped by the next materialization -- so the removal is O(1).
    pub(crate) fn tombstone_at(&mut self, index: usize) {
        debug_assert!(!is_tombstone(&self.rows[index]));
        self.rows[index].slot = TOMBSTONE_SLOT;
        self.rows[index].length = 0;
        self.rows[index].producer = usize::MAX;
        self.tombstones += 1;
    }

    /// Point the row at `index` at a new pool slot after a rebuilt
    /// container cloned its leaf: true when the row still holds
    /// `old_slot` (the boundary splice's validated retarget).
    pub(crate) fn retarget_slot_at(&mut self, index: usize, old_slot: u32, new_slot: u32) -> bool {
        let row = &mut self.rows[index];
        if is_tombstone(row) || row.slot != old_slot {
            return false;
        }
        row.slot = new_slot;
        true
    }

    /// Like [`Self::locate_starting_before_last_shift`], for
    /// materialized rows only (the historical test/diagnostic surface).
    #[cfg(test)]
    pub(crate) fn row_starting_before_last_shift(&self, offset: u32) -> Option<(usize, LeafRow)> {
        match self.locate_starting_before_last_shift(offset)? {
            (RowSlot::Rows(i), row) => Some((i, row)),
            (RowSlot::Fresh(_), _) => None,
        }
    }

    /// The row starting at `offset` in the coordinates BEFORE the last
    /// pending shift (the step's own shift), with its pre-shift effective
    /// offset. Finds both materialized and fresh rows.
    pub(crate) fn locate_starting_before_last_shift(
        &self,
        offset: u32,
    ) -> Option<(RowSlot, LeafRow)> {
        let n = self.pending.len();
        if n == 0 {
            return None;
        }
        for i in 0..self.fresh.len() {
            let (row, base) = self.fresh[i];
            if is_tombstone(&row) {
                continue;
            }
            let k = apply_shifts(&self.pending[base..n.saturating_sub(1)], row.offset);
            if k == offset {
                let mut eff = row;
                eff.offset = k;
                return Some((RowSlot::Fresh(i), eff));
            }
        }
        let key_before = |row: &LeafRow| -> u32 {
            let mut o = row.offset as i64;
            for &(cutoff, delta) in &self.pending[..n - 1] {
                if o >= cutoff as i64 {
                    o += delta;
                }
            }
            o.max(0) as u32
        };
        let mut lo = 0usize;
        let mut hi = self.rows.len();
        while lo < hi {
            let mid = lo + (hi - lo) / 2;
            if key_before(&self.rows[mid]) <= offset {
                lo = mid + 1;
            } else {
                hi = mid;
            }
        }
        let mut i = lo;
        while i > 0 {
            i -= 1;
            let row = &self.rows[i];
            if is_tombstone(row) {
                continue;
            }
            let k = key_before(row);
            if k < offset {
                break;
            }
            if k == offset {
                let mut eff = *row;
                eff.offset = k;
                return Some((RowSlot::Rows(i), eff));
            }
        }
        None
    }

    /// The current-coordinate row of a fresh-list entry.
    pub(crate) fn fresh_row_current(&self, index: usize) -> LeafRow {
        self.fresh_at(index)
    }

    /// Retire a fresh row in place (its slot/length clear; dropped by the
    /// next materialization).
    pub(crate) fn tombstone_fresh_at(&mut self, index: usize) {
        debug_assert!(!is_tombstone(&self.fresh[index].0));
        let row = &mut self.fresh[index].0;
        row.slot = TOMBSTONE_SLOT;
        row.length = 0;
        row.producer = usize::MAX;
        self.tombstones += 1;
    }

    /// The row starting at `offset` in the CURRENT coordinates whose
    /// `slot` is `slot`, finding both materialized and fresh rows.
    pub(crate) fn exact_at_current_any(&self, offset: u32) -> Option<(RowSlot, LeafRow)> {
        for i in 0..self.fresh.len() {
            let row = self.fresh_at(i);
            if !is_tombstone(&row) && row.offset == offset {
                return Some((RowSlot::Fresh(i), row));
            }
        }
        let index = self.rows.partition_point(|row| self.key(row) <= offset);
        let mut i = index;
        while i > 0 {
            i -= 1;
            let row = &self.rows[i];
            let k = self.key(row);
            if k < offset {
                break;
            }
            if k == offset && !is_tombstone(row) {
                let mut eff = *row;
                eff.offset = k;
                return Some((RowSlot::Rows(i), eff));
            }
        }
        None
    }

    /// The row starting at `offset` in the CURRENT coordinates whose
    /// `slot` is `slot` (a deletion's shift can land a stale row on the
    /// same offset as a live neighbour; the slot disambiguates).
    #[cfg(test)]
    pub(crate) fn row_exact_with_slot(&self, offset: u32, slot: u32) -> Option<(usize, LeafRow)> {
        if (0..self.fresh.len()).any(|i| {
            let r = self.fresh_at(i);
            !is_tombstone(&r) && r.offset == offset
        }) {
            return None;
        }
        let index = self.rows.partition_point(|row| self.key(row) <= offset);
        let mut i = index;
        while i > 0 {
            i -= 1;
            let row = &self.rows[i];
            let k = self.key(row);
            if k < offset {
                break;
            }
            if k == offset && !is_tombstone(row) && row.slot == slot {
                let mut eff = *row;
                eff.offset = k;
                return Some((i, eff));
            }
        }
        None
    }

    /// Like [`Self::row_exact_with_slot`], but also finds a fresh row
    /// (the side list a boundary insertion appends to).
    pub(crate) fn locate_exact_with_slot(
        &self,
        offset: u32,
        slot: u32,
    ) -> Option<(RowSlot, LeafRow)> {
        for i in 0..self.fresh.len() {
            let row = self.fresh_at(i);
            if !is_tombstone(&row) && row.offset == offset {
                return (row.slot == slot).then_some((RowSlot::Fresh(i), row));
            }
        }
        let index = self.rows.partition_point(|row| self.key(row) <= offset);
        let mut i = index;
        while i > 0 {
            i -= 1;
            let row = &self.rows[i];
            let k = self.key(row);
            if k < offset {
                break;
            }
            if k == offset && !is_tombstone(row) && row.slot == slot {
                let mut eff = *row;
                eff.offset = k;
                return Some((RowSlot::Rows(i), eff));
            }
        }
        None
    }

    /// Retarget a located row (materialized or fresh) to a rebuilt
    /// container's cloned slot.
    pub(crate) fn retarget_slot_loc(&mut self, loc: RowSlot, old_slot: u32, new_slot: u32) -> bool {
        match loc {
            RowSlot::Rows(i) => self.retarget_slot_at(i, old_slot, new_slot),
            RowSlot::Fresh(i) => {
                let row = &mut self.fresh[i].0;
                if is_tombstone(row) || row.slot != old_slot {
                    return false;
                }
                row.slot = new_slot;
                true
            }
        }
    }

    /// The row starting exactly at `offset` in the CURRENT coordinates
    /// (the pending shifts applied); tombstones skipped.
    #[cfg(test)]
    pub(crate) fn row_exact_at_current(&self, offset: u32) -> Option<(usize, LeafRow)> {
        if (0..self.fresh.len()).any(|i| {
            let r = self.fresh_at(i);
            !is_tombstone(&r) && r.offset == offset
        }) {
            return None;
        }
        let index = self.rows.partition_point(|row| self.key(row) <= offset);
        let mut i = index;
        while i > 0 {
            i -= 1;
            let row = &self.rows[i];
            let k = self.key(row);
            if k < offset {
                break;
            }
            if k == offset && !is_tombstone(row) {
                let mut eff = *row;
                eff.offset = k;
                return Some((i, eff));
            }
        }
        None
    }

    /// Insert one row in sorted order (materializing the pending shifts
    /// first); false when the table is out of order or another row starts
    /// at the same offset.
    #[cfg(test)]
    pub(crate) fn insert_row_sorted(&mut self, row: LeafRow) -> bool {
        if is_tombstone(&row) {
            return false;
        }
        self.materialize();
        if !self.sorted() {
            return false;
        }
        let pos = self.rows.partition_point(|r| r.offset < row.offset);
        if pos > 0 && self.rows[pos - 1].offset == row.offset {
            return false;
        }
        if self.rows.get(pos).is_some_and(|r| r.offset == row.offset) {
            return false;
        }
        self.rows.insert(pos, row);
        true
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    // Two atoms: 7 is a certified literal, 3 an unsafe wrapper.
    fn cert(atom: usize) -> SlotCert {
        match atom {
            7 => SlotCert::Lit,
            8 => SlotCert::Class,
            _ => SlotCert::Unsafe,
        }
    }

    #[test]
    fn seeds_rows_sorted_by_offset_with_the_innermost_certified_producer() {
        let leaves = [(4, 12, 3), (1, 0, 5), (2, 5, 7)];
        // For the leaf at 5..12 two frames pair the span: an unsafe one
        // records first and a certified literal follows. The pairing
        // skips the unsafe frame and takes the literal.
        let records = [(3usize, 5u32, 12u32), (7, 5, 12), (8, 0, 5)];
        let table = LeafTable::seed(leaves, &records, cert);
        let offsets: Vec<u32> = table
            .effective_rows()
            .iter()
            .map(|row| row.offset)
            .collect();
        assert_eq!(offsets, [0, 5, 12]);
        assert_eq!(table.effective_rows()[0].cert, SlotCert::Class);
        assert_eq!(table.effective_rows()[0].producer, 8);
        assert_eq!(
            table.effective_rows()[1].producer,
            7,
            "the certified frame wins over the earlier unsafe one"
        );
        assert_eq!(table.effective_rows()[1].cert, SlotCert::Lit);
        assert_eq!(table.effective_row_at(5).map(|row| row.slot), Some(2));
        assert_eq!(table.effective_row_at(6).map(|row| row.slot), Some(2));
        assert_eq!(table.effective_row_at(11).map(|row| row.slot), Some(2));
        assert_eq!(table.effective_row_at(15), None);
        assert!(!table.all_certified());
    }

    #[test]
    fn a_leaf_without_records_is_unsafe() {
        let table = LeafTable::seed([(9, 3, 2)], &[], cert);
        assert_eq!(table.effective_rows()[0].cert, SlotCert::Unsafe);
        assert_eq!(table.effective_rows()[0].producer, usize::MAX);
        assert_eq!(table.effective_row_at(3).map(|row| row.length), Some(2));
    }

    #[test]
    fn a_span_mismatch_does_not_pair() {
        // The record ends one byte past the leaf: not the same leaf.
        let table = LeafTable::seed([(1, 4, 2)], &[(7usize, 4u32, 7u32)], cert);
        assert_eq!(table.effective_rows()[0].cert, SlotCert::Unsafe);
        assert_eq!(table.effective_rows()[0].producer, usize::MAX);
    }

    #[test]
    fn the_shift_moves_the_suffix_rows_and_keeps_the_order() {
        let table = LeafTable::seed(
            [(1, 0, 2), (2, 2, 2), (3, 4, 2)],
            &[(7, 0, 2), (8, 2, 4)],
            cert,
        );
        let mut table = table;
        table.shift(2, 3);
        let offsets: Vec<(u32, u32, u32)> = table
            .effective_rows()
            .iter()
            .map(|r| (r.offset, r.length, r.slot))
            .collect();
        assert_eq!(offsets, vec![(0, 2, 1), (5, 2, 2), (7, 2, 3)]);
        assert_eq!(table.effective_row_at(6).map(|r| r.slot), Some(2));
        // A deletion moves the suffix back.
        table.shift(5, -4);
        let offsets: Vec<(u32, u32)> = table
            .effective_rows()
            .iter()
            .map(|r| (r.offset, r.slot))
            .collect();
        assert_eq!(offsets, vec![(0, 1), (1, 2), (3, 3)]);
        // Lookups see the current coordinates while the shifts pend.
        assert_eq!(table.effective_row_at(1).map(|r| r.slot), Some(2));
        assert_eq!(
            table.effective_row_at(0).map(|r| (r.slot, r.offset)),
            Some((1, 0))
        );
        // (The two artificial shifts made the rows overlap: the next row
        // starting at or after row 0's end [0, 2) is slot 3's at 3.)
        assert_eq!(table.effective_row_after(0).map(|r| r.offset), Some(3));
        // Many shifts materialize once and agree with the lookups.
        for i in 0..10 {
            table.shift(100 + i, 1);
        }
        let materialized: Vec<u32> = table.effective_rows().iter().map(|r| r.offset).collect();
        let by_lookup: Vec<u32> = (0..materialized.len())
            .map(|i| table.row_at_index(i).offset)
            .collect();
        assert_eq!(materialized, by_lookup);
    }

    #[test]
    fn a_fully_certified_table_reports_it() {
        let table = LeafTable::seed([(1, 0, 2), (2, 2, 2)], &[(7, 0, 2), (8, 2, 4)], cert);
        assert!(table.all_certified());
        assert!(table.effective_rows().iter().all(|row| row.run.is_none()));
    }

    fn row(offset: u32, length: u32, slot: u32) -> LeafRow {
        LeafRow {
            offset,
            length,
            slot,
            cert: SlotCert::Lit,
            producer: 7,
            run: None,
        }
    }

    // The item-scoped repair's table ops: the re-derived region drops
    // its rows and the re-paired rows splice in, in place, with the
    // pending shifts materialized first.
    #[test]
    fn the_region_edits_drop_and_splice_in_order() {
        let mut table = LeafTable::seed(
            [(1, 0, 4), (2, 4, 4), (3, 8, 4), (4, 12, 4)],
            &[(7, 0, 4), (8, 4, 8), (7, 8, 4), (8, 12, 4)],
            cert,
        );
        // Pending shifts apply to the drop test: the rows at 8 and 12
        // moved +3 by an arena shift before the edit lands.
        table.shift(8, 3);
        let dropped = table.drop_spans(&[(9, 14)]);
        let survivors: Vec<u32> = table.effective_rows().iter().map(|r| r.slot).collect();
        assert_eq!(survivors, vec![1, 2, 4], "only the rows in the span go");
        assert_eq!(
            dropped.iter().map(|r| r.slot).collect::<Vec<_>>(),
            vec![3],
            "the dropped row comes back in CURRENT coordinates"
        );
        assert_eq!(dropped[0].offset, 11, "8 + the pending shift 3");
        // The re-paired rows splice in sorted.
        table.insert_sorted(vec![row(9, 2, 9), row(11, 4, 10)]);
        let offsets: Vec<u32> = table.effective_rows().iter().map(|r| r.offset).collect();
        assert_eq!(offsets, vec![0, 4, 9, 11, 15]);
        assert_eq!(table.effective_row_at(12).map(|r| r.slot), Some(10));
    }

    #[test]
    fn a_drop_outside_every_row_is_a_no_op() {
        let mut table = LeafTable::seed([(1, 0, 4)], &[(7, 0, 4)], cert);
        let dropped = table.drop_spans(&[(100, 200)]);
        assert!(dropped.is_empty());
        assert_eq!(table.effective_rows().len(), 1);
        table.insert_sorted(vec![]);
        assert_eq!(table.effective_rows().len(), 1);
    }

    #[test]
    fn the_repair_row_of_a_region_carries_the_recorded_producer() {
        // (the pairing itself is exercised through the engine; here the
        // table only carries the row it is given)
        let mut table = LeafTable::seed([(1, 0, 4)], &[(7, 0, 4)], cert);
        table.drop_spans(&[(0, 5)]);
        table.insert_sorted(vec![row(0, 4, 1)]);
        let only = table.row_at_index(0);
        assert_eq!(only.producer, 7);
        assert_eq!(only.cert, SlotCert::Lit);
    }

    struct Rng(u64);

    impl Rng {
        fn next(&mut self) -> u64 {
            self.0 = self
                .0
                .wrapping_mul(6364136223846793005)
                .wrapping_add(1442695040888963407);
            self.0 >> 33
        }
        fn below(&mut self, n: usize) -> usize {
            (self.next() % n.max(1) as u64) as usize
        }
    }

    fn brief(rows: &[LeafRow]) -> Vec<(u32, u32, u32)> {
        rows.iter().map(|r| (r.offset, r.length, r.slot)).collect()
    }

    fn table_of(rows: Vec<LeafRow>) -> LeafTable {
        LeafTable {
            rows,
            pending: Vec::new(),
            sorted: true,
            tombstones: 0,
            fresh: Vec::new(),
        }
    }

    /// The per-row scan the edit replaced: the drop test on every row,
    /// then the forward merge.
    fn scanned(
        rows: &[LeafRow],
        spans: &[(u32, u32)],
        add: &[LeafRow],
    ) -> (Vec<LeafRow>, Vec<LeafRow>) {
        let dead = LeafTable::in_spans(spans);
        let (mut dropped, mut out) = (Vec::new(), Vec::new());
        let mut ai = 0usize;
        for row in rows {
            if dead(row.offset) {
                dropped.push(*row);
                continue;
            }
            while ai < add.len() && add[ai].offset < row.offset {
                out.push(add[ai]);
                ai += 1;
            }
            out.push(*row);
        }
        out.extend_from_slice(&add[ai..]);
        (dropped, out)
    }

    fn a_sorted_table(rng: &mut Rng, n: usize) -> Vec<LeafRow> {
        let mut rows = Vec::with_capacity(n);
        let mut offset = 0u32;
        for slot in 0..n {
            // A zero step keeps two rows on one offset.
            offset += rng.below(4) as u32;
            rows.push(row(offset, 1 + rng.below(5) as u32, slot as u32 + 1));
        }
        rows
    }

    fn random_spans(rng: &mut Rng, span_of: u32) -> Vec<(u32, u32)> {
        let mut spans: Vec<(u32, u32)> = (0..rng.below(6))
            .map(|_| {
                let lo = rng.below(span_of as usize + 3) as u32;
                // Wide spans overlap several rows: only the scan's
                // last-two rule decides then.
                (lo, lo + 1 + rng.below(30) as u32)
            })
            .collect();
        spans.sort_unstable();
        spans
    }

    fn random_adds(rng: &mut Rng, span_of: u32) -> Vec<LeafRow> {
        let mut offsets: Vec<u32> = (0..rng.below(6))
            .map(|_| rng.below(span_of as usize + 4) as u32)
            .collect();
        // One offset per add: the order of equals is the sort's choice.
        offsets.sort_unstable();
        offsets.dedup();
        offsets
            .into_iter()
            .map(|offset| row(offset, 1 + rng.below(4) as u32, 10_000 + offset))
            .collect()
    }

    /// The per-row composition the suffix shifts replaced: every shift
    /// per row, clamped once at the end.
    fn composed(rows: &mut [LeafRow], pending: &[(u32, i64)]) {
        for row in rows {
            let mut offset = row.offset as i64;
            for &(cutoff, delta) in pending {
                if offset >= cutoff as i64 {
                    offset += delta;
                }
            }
            row.offset = offset.max(0) as u32;
        }
    }

    fn random_shifts(rng: &mut Rng, span_of: u32) -> Vec<(u32, i64)> {
        (0..rng.below(4))
            .map(|_| {
                let delta = rng.below(13) as i64 - 6;
                (
                    rng.below(span_of as usize + 1) as u32,
                    if delta == 0 { 1 } else { delta },
                )
            })
            .collect()
    }

    fn claims_only_a_real_order(table: &mut LeafTable, case: usize) {
        let inverted = table.rows.windows(2).any(|w| w[0].offset > w[1].offset);
        assert!(
            !inverted || !table.sorted,
            "case {case}: the order lost is still claimed"
        );
        assert_eq!(table.sorted(), !inverted, "case {case}: the re-proof");
    }

    #[test]
    fn the_edit_equals_the_scan_it_replaced() {
        let mut rng = Rng(0x798);
        for case in 0..6000 {
            // Every seventh case is a wide table with few changes: the
            // pass must not even visit the rows between them.
            let n = rng.below(80) + if case % 7 == 0 { 400 } else { 0 };
            let rows = a_sorted_table(&mut rng, n);
            // The repair's shifts pend first: it materializes them,
            // and a deletion's can leave the rows out of order.
            let pending = random_shifts(&mut rng, rows.last().map_or(0, |r| r.offset));
            let mut current = rows.clone();
            composed(&mut current, &pending);
            let top = current.last().map_or(0, |r| r.offset);
            let spans = random_spans(&mut rng, top);
            let add = random_adds(&mut rng, top);
            let (want_dropped, want_rows) = scanned(&current, &spans, &add);

            let mut table = table_of(rows.clone());
            for &(cutoff, delta) in &pending {
                table.shift(cutoff, delta);
            }
            let dropped = table.rows_in_spans(&spans);
            assert_eq!(
                brief(&dropped),
                brief(&want_dropped),
                "case {case}: pending {pending:?} spans {spans:?} rows {:?}",
                brief(&current)
            );
            table.replace_spans(&spans, add.clone());
            assert_eq!(
                brief(&table.rows),
                brief(&want_rows),
                "case {case}: pending {pending:?} spans {spans:?} add {:?} rows {:?}",
                brief(&add),
                brief(&current)
            );
            claims_only_a_real_order(&mut table, case);

            let mut split = table_of(rows);
            for &(cutoff, delta) in &pending {
                split.shift(cutoff, delta);
            }
            let dropped = split.drop_spans(&spans);
            assert_eq!(brief(&dropped), brief(&want_dropped), "case {case}");
            split.insert_sorted(add);
            assert_eq!(brief(&split.rows), brief(&want_rows), "case {case}");
            claims_only_a_real_order(&mut split, case);
        }
    }

    #[test]
    fn a_deletions_inverted_rows_fall_back_to_the_scan() {
        // The edit deletes 11..15, whose rows start at 12 and 14: the
        // shift moves them below the row at 10.
        let rows = vec![row(10, 1, 1), row(12, 1, 2), row(14, 1, 3), row(20, 1, 4)];
        let mut table = table_of(rows.clone());
        table.shift(11, -4);
        let spans = [(8, 13)];
        let (want_dropped, want_rows) = scanned(
            &[row(10, 1, 1), row(8, 1, 2), row(10, 1, 3), row(16, 1, 4)],
            &spans,
            &[row(11, 2, 9)],
        );
        assert_eq!(
            table.rows_in_spans(&spans),
            want_dropped,
            "the scan's answer on the inverted rows"
        );
        assert!(!table.sorted, "the order is not claimed");
        table.replace_spans(&spans, vec![row(11, 2, 9)]);
        assert_eq!(table.rows, want_rows);
        assert_eq!(
            table.rows.iter().map(|r| r.offset).collect::<Vec<_>>(),
            vec![11, 16]
        );
        assert!(table.sorted, "the scan re-proves the order it kept");
    }

    #[test]
    fn a_one_byte_deletion_keeps_the_sorted_claim_when_no_row_inverts() {
        // A row starting at the deleted byte moves down by one, level
        // with the row before it: the order stands, so the claim stays
        // (the old conservative check dropped it and paid a pointless
        // whole-table re-proof scan).
        let mut table = table_of(vec![row(10, 1, 1), row(12, 1, 2), row(20, 1, 3)]);
        table.shift(12, -1);
        assert!(table.rows_in_spans(&[(0, 0)]).is_empty());
        assert!(table.sorted, "the order stands");
        assert_eq!(
            table.rows.iter().map(|r| r.offset).collect::<Vec<_>>(),
            vec![10, 11, 19]
        );
    }

    #[test]
    fn a_mixed_batch_composes_in_one_piecewise_pass() {
        // An insertion and a deletion in one batch compose per row, in
        // the shift order, with the cutoff of each measured in the
        // coordinates the earlier shift produced.
        let mut table = table_of(vec![row(0, 1, 1), row(5, 1, 2), row(10, 1, 3)]);
        table.shift(10, 3);
        table.shift(5, -1);
        assert!(table.rows_in_spans(&[(0, 0)]).is_empty());
        assert_eq!(
            table.rows.iter().map(|r| r.offset).collect::<Vec<_>>(),
            vec![0, 4, 12]
        );
        assert!(table.sorted);
    }

    #[test]
    fn the_suffix_shift_equals_the_per_row_shift() {
        let mut rng = Rng(0x12_06);
        for case in 0..6000 {
            let n = rng.below(60) + if case % 11 == 0 { 500 } else { 0 };
            let rows = a_sorted_table(&mut rng, n);
            let mut pending = random_shifts(&mut rng, rows.last().map_or(0, |r| r.offset) + 3);
            // Past the pending budget the shifts compose in batches.
            pending.extend(random_shifts(
                &mut rng,
                rows.last().map_or(0, |r| r.offset) + 3,
            ));
            pending.extend(random_shifts(
                &mut rng,
                rows.last().map_or(0, |r| r.offset) + 3,
            ));
            let mut table = table_of(rows.clone());
            for &(cutoff, delta) in &pending {
                table.shift(cutoff, delta);
            }
            let mut want = rows;
            for batch in pending.chunks(PENDING_MAX) {
                composed(&mut want, batch);
            }
            table.materialize_now();
            assert_eq!(brief(&table.rows), brief(&want), "case {case}");
            assert!(table.pending.is_empty());
            claims_only_a_real_order(&mut table, case);
        }
    }
    #[test]
    fn a_tombstoned_row_is_skipped_and_purged_by_materialization() {
        let mut table = LeafTable::seed(
            [(1, 0, 3), (2, 3, 1), (3, 4, 3)],
            &[(7, 0, 3), (8, 3, 4), (7, 4, 7)],
            cert,
        );
        table.shift(3, -1);
        let (i, row) = table
            .row_starting_before_last_shift(3)
            .expect("the deleted leaf starts before the shift");
        assert_eq!((row.slot, row.offset), (2, 3));
        table.tombstone_at(i);
        assert_eq!(table.effective_rows().len(), 2);
        assert!(table.row_index_at(3).is_some());
        assert_eq!(
            table.row_exact_at_current(3).map(|(_, r)| r.offset),
            Some(3)
        );
        table.materialize_now();
        assert_eq!(table.rows().len(), 2);
    }

    #[test]
    fn slot_lookup_disambiguates_tied_offsets_after_a_deletion_shift() {
        let mut table = LeafTable::seed([(1, 3, 1), (2, 4, 1)], &[(7, 3, 4), (8, 4, 5)], cert);
        table.shift(4, -1);
        assert_eq!(
            table
                .row_exact_with_slot(3, 1)
                .map(|(_, r)| (r.slot, r.offset)),
            Some((1, 3))
        );
        assert_eq!(
            table
                .row_exact_with_slot(3, 2)
                .map(|(_, r)| (r.slot, r.offset)),
            Some((2, 3))
        );
        assert!(table.row_exact_with_slot(3, 99).is_none());
        assert!(table.retarget_slot_at(0, 1, 9));
        assert_eq!(table.effective_rows()[0].slot, 9);
        assert!(!table.retarget_slot_at(0, 1, 10));
    }

    #[test]
    fn a_sorted_insert_keeps_the_order_and_materializes() {
        let mut table = LeafTable::seed([(1, 0, 2), (2, 4, 2)], &[(7, 0, 2), (7, 4, 6)], cert);
        table.shift(2, 2);
        let row = LeafRow {
            offset: 2,
            length: 1,
            slot: 3,
            cert: SlotCert::Lit,
            producer: 7,
            run: None,
        };
        assert!(table.insert_row_sorted(row));
        let offsets: Vec<u32> = table.effective_rows().iter().map(|r| r.offset).collect();
        assert_eq!(offsets, vec![0, 2, 6]);
        let dup = LeafRow {
            offset: 2,
            length: 1,
            slot: 4,
            cert: SlotCert::Lit,
            producer: 7,
            run: None,
        };
        assert!(!table.insert_row_sorted(dup));
    }
    #[test]
    fn a_fresh_row_is_located_and_merged_by_materialization() {
        let mut table = LeafTable::seed([(1, 0, 2), (2, 4, 2)], &[(7, 0, 2), (7, 4, 6)], cert);
        table.shift(4, 1);
        let row = LeafRow {
            offset: 4,
            length: 1,
            slot: 3,
            cert: SlotCert::Lit,
            producer: 7,
            run: None,
        };
        table.push_fresh_row(row);
        assert!(table.has_live_row_at_current(4));
        assert!(table.row_exact_at_current(4).is_none());
        let (loc, got) = table.locate_exact_with_slot(4, 3).expect("fresh row");
        assert_eq!(loc, RowSlot::Fresh(0));
        assert_eq!(got.slot, 3);
        assert!(table.retarget_slot_loc(loc, 3, 9));
        let offsets: Vec<u32> = table.effective_rows().iter().map(|r| r.offset).collect();
        assert_eq!(offsets, vec![0, 4, 5]);
        table.shift(2, 1);
        let offsets: Vec<u32> = table.effective_rows().iter().map(|r| r.offset).collect();
        assert_eq!(offsets, vec![0, 5, 6]);
        table.materialize_now();
        let offsets: Vec<u32> = table.effective_rows().iter().map(|r| r.offset).collect();
        assert_eq!(offsets, vec![0, 5, 6]);
        assert_eq!(table.effective_rows()[1].slot, 9);
        assert_eq!(table.rows().len(), 3);
    }
}
