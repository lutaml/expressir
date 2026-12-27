//! The lazy edit frame of `DenseCache`.
//!
//! A position-keyed memo under edits pays, per keystroke, one pass over
//! every entry to classify it against the edit and one re-slot of every
//! entry above it — because the slot hash is over the position, and the
//! edit moved the positions. The frame removes both passes: the table's
//! keys stay in the coordinates of the frame's first document, an edit
//! only registers what changed, lookups translate current -> frame,
//! hits translate back, and the entries the edit invalidated are masked
//! on hit instead of being dropped. The full re-key (the eager prune's
//! pass and rebuild) runs at a budget instead of every keystroke.
//!
//! The translation is piecewise-constant over four kinds of region:
//! the plain areas (original bytes: one running offset), each edit's
//! replaced span (its old frame interval, linearly), each edit's
//! overflow (an insertion wider than the span it replaced gets fresh
//! frame coordinates beyond the frame's end — no live entry sits
//! there), and the suffix. An edit whose replaced span touches bytes an
//! earlier edit of this frame inserted would split a region in two; the
//! caller compacts first in that case, so no region is ever partially
//! replaced and every record stays exact.

use super::{CacheEntry, NodeTag};

/// Positions per bucket of a [`PieceShift`].
const BUCKET_SHIFT: u32 = 8;
const BUCKET: u32 = 1 << BUCKET_SHIFT;

/// A piecewise-constant offset `delta(p)` over a position axis: the
/// value at each bucket's start is the base; the breakpoints strictly
/// inside the buckets live in one flat array as running differences,
/// `off[b]..off[b + 1]` being bucket `b`'s — a rebuild is two
/// allocations, whatever the bucket count (one Vec per bucket was a
/// hundred mallocs per keystroke).
#[derive(Debug, Clone)]
struct PieceShift {
    base: Vec<i32>,
    off: Vec<u32>,
    splits: Vec<(u32, i32)>,
}

impl PieceShift {
    fn buckets(axis_len: u32) -> usize {
        (axis_len >> BUCKET_SHIFT) as usize + 2
    }

    /// Build from the breakpoints `(pos, value)` — the absolute value
    /// that holds from `pos` on — sorted by position; the later of two
    /// breakpoints at one position wins.
    fn build(points: &[(u32, i32)], axis_len: u32) -> Self {
        let mut out = Self {
            base: Vec::new(),
            off: Vec::new(),
            splits: Vec::new(),
        };
        out.refill(points, axis_len);
        out
    }

    /// [`Self::build`] over buffers the axis already owns. A rebuild was
    /// three allocations (and three frees of the axis it replaced) per
    /// axis per keystroke — on the fast path every one of them is a cold
    /// allocator round trip and a cold block the step then reads.
    fn refill(&mut self, points: &[(u32, i32)], axis_len: u32) {
        let n = Self::buckets(axis_len).max(2);
        self.base.clear();
        self.off.clear();
        self.splits.clear();
        self.base.reserve(n);
        self.off.reserve(n + 1);
        self.splits.reserve(points.len());
        // The value holding at a bucket's start is the last breakpoint
        // at or before it — carried across buckets that hold none.
        let mut current = 0i32;
        let mut pi = 0usize;
        for b in 0..n {
            let start = (b as u32) * BUCKET;
            while pi < points.len() && points[pi].0 <= start {
                current = points[pi].1;
                pi += 1;
            }
            self.base.push(current);
            self.off.push(self.splits.len() as u32);
            let mut prev = current;
            while pi < points.len() && points[pi].0 < start + BUCKET {
                self.splits.push((points[pi].0, points[pi].1 - prev));
                prev = points[pi].1;
                pi += 1;
            }
            current = prev;
        }
        self.off.push(self.splits.len() as u32);
    }

    #[inline]
    fn at(&self, p: u32) -> i32 {
        let b = ((p >> BUCKET_SHIFT) as usize).min(self.base.len() - 1);
        let mut d = self.base[b];
        for &(s, add) in &self.splits[self.off[b] as usize..self.off[b + 1] as usize] {
            if p >= s {
                d += add;
            } else {
                break;
            }
        }
        d
    }
}

/// Sort the intervals by start and replace each end with the running
/// maximum end over that prefix. A query then answers `exists: start <=
/// hi && end > lo` with one binary search over the starts and one read
/// of the prefix maximum -- exact for every `(lo, hi)` (including a
/// deletion's degenerate `start == end` kill, and spans whose endpoints
/// run out of order), with no coalescing that could alter the predicate.
fn prefix_max_intervals(list: &mut [(u32, u32)]) {
    list.sort_unstable_by_key(|&(s, _)| s);
    let mut max_end = 0u32;
    for item in list.iter_mut() {
        max_end = max_end.max(item.1);
        item.1 = max_end;
    }
}

/// One edit of the frame: its replaced span in frame coordinates, its
/// overflow arena (if any), and the span's live extent in current
/// coordinates (maintained under later edits below it).
#[derive(Debug, Clone, Copy)]
struct EditRec {
    c_f: u32,
    e_f: u32,
    ov: u32,
    c: u32,
    e_new: u32,
}

impl EditRec {
    fn l_old(&self) -> u32 {
        self.e_f - self.c_f
    }
    fn l_new(&self) -> u32 {
        self.e_new - self.c
    }
}

/// The edits since the frame opened.
pub(crate) const FRAME_EDITS: usize = 32;

/// The edit a registration describes: the old input's span
/// `[cutoff, end_old)` (current coordinates) is replaced by one
/// `delta` bytes longer; `input_len` is the new input's length;
/// `kill_to_end` is the no-shift prune's rule (every entry ending at or
/// after the cutoff dies, the suffix included).
#[derive(Debug, Clone, Copy)]
pub struct FrameEdit {
    /// The replaced span's start in the old input.
    pub cutoff: u32,
    /// The replaced span's end in the old input.
    pub end_old: u32,
    /// The new span's length minus the old's.
    pub delta: i64,
    /// The new input's length.
    pub input_len: usize,
    /// Whether the input's length changed.
    pub input_len_changed: bool,
    /// The no-shift rule: every entry ending at or after the cutoff dies.
    pub kill_to_end: bool,
}

/// One edit's straddler kill. Two views of the eager rule, because
/// neither alone is exact under the frame: an entry whose span contains
/// an inserted byte has no faithful frame interval (its frame span is
/// compressed around the overflow arena), so live entries are judged on
/// their CURRENT span against the bytes the edit replaced; and a
/// deletion's dead byte has no current position at all, so an entry
/// that STARTS inside the old interval is dead on that alone. Neither
/// view ever over-kills: an arena-compressed span never starts inside
/// an old interval it does not occupy, and a current span meets the
/// replaced bytes exactly when the eager prune dropped it.
#[derive(Debug, Clone, Copy)]
struct Kill {
    c_f: u32,
    e_f: u32,
    /// The edit's entry bound: entries at index >= it are its own.
    before: usize,
    /// The replaced bytes' extent in current coordinates — the image
    /// of the span under every later edit (clamped into a range a later
    /// edit replaced, shifted above one, hulled across one).
    c_cur: u32,
    e_cur: u32,
    /// The no-shift prune: everything ending at or after `c_cur` dies.
    to_end: bool,
}

#[derive(Debug, Clone)]
pub(super) struct EditFrame {
    to_frame: PieceShift,
    to_cur: PieceShift,
    edits: Vec<EditRec>,
    /// The straddler kills in edit order. An entry is subject to the
    /// kills it is older than (`idx < before`), and `before` never
    /// decreases along the edit order — so the applicable kills are a
    /// SUFFIX, and the predicate is a box test then a scan over that
    /// suffix: `hull_cur[r]` is the bounding box of the current extents
    /// of the kills `n - r..` (`hull_frame[r]` the same of their old
    /// frame intervals; region 0 the empty suffix). The frame is bounded
    /// at FRAME_EDITS kills, so the scan is short; the box rejects most
    /// lookups in one compare, and building the boxes is O(edits), not
    /// the O(edits^2) a merged-union index cost per keystroke.
    kills: Vec<Kill>,
    hull_cur: Vec<(u32, u32)>,
    hull_frame: Vec<(u32, u32)>,
    /// Whether `before` is non-decreasing along the edit order (the
    /// suffix premise); when a removal broke it, the predicate scans.
    before_monotone: bool,
    /// Entries before this index that are the root at position 0 are
    /// dead (an input-length change invalidates the root's match
    /// boundary).
    root_kill_before: Option<usize>,
    /// The overflow arena's high-water mark (frame coordinates).
    high_water: u32,
    /// The frame document's length: frame positions past it are arena.
    frame_len: u32,
    /// The grammar's root atom — the root at position 0 dies on an
    /// input-length change.
    root_atom: u16,
    opened_len: usize,
    /// [`Self::rebuild`]'s scratch: the records in the axis's own order,
    /// and the breakpoints. Refilled per edit, never reallocated once
    /// grown (the frame is bounded at `FRAME_EDITS` records).
    sorted: Vec<EditRec>,
    points: Vec<(u32, i32)>,
}

impl EditFrame {
    pub(super) fn new(input_len: usize, entries_len: usize) -> Self {
        let frame_len = input_len as u32;
        Self {
            to_frame: PieceShift::build(&[(0, 0)], frame_len),
            to_cur: PieceShift::build(&[(0, 0)], frame_len),
            edits: Vec::new(),
            kills: Vec::new(),
            // Region 0 is the empty suffix: a box nothing meets.
            hull_cur: vec![(u32::MAX, 0)],
            hull_frame: vec![(u32::MAX, 0)],
            before_monotone: true,
            root_kill_before: None,
            high_water: frame_len.saturating_add(1),
            frame_len,
            root_atom: 0,
            opened_len: entries_len,
            sorted: Vec::new(),
            points: Vec::new(),
        }
    }

    /// Whether the replaced span touches bytes an edit of this frame
    /// inserted (the interior of a live region): the caller compacts
    /// before registering such an edit.
    pub(super) fn touches(&self, cutoff: u32, edit_end_old: u32) -> bool {
        self.edits
            .iter()
            .any(|r| cutoff < r.e_new && r.c < edit_end_old)
    }

    pub(super) fn at_budget(&self, entries_len: usize) -> bool {
        self.edits.len() >= FRAME_EDITS || entries_len > self.opened_len.saturating_mul(2) + 256
    }

    /// Register an edit: the span `[cutoff, edit_end_old)` of the old
    /// input (current coordinates) is replaced by one of length
    /// `edit_end_old - cutoff + delta`. `before` is the entry count at
    /// the edit — entries at index >= it are this edit's own. Returns
    /// false when the edit's frame start is an inserted byte's arena
    /// position (a second record would claim that interval): the
    /// caller re-keys and registers again.
    pub(super) fn register(&mut self, edit: FrameEdit, before: usize, root_atom: u16) -> bool {
        let FrameEdit {
            cutoff,
            end_old: edit_end_old,
            delta,
            input_len,
            input_len_changed,
            kill_to_end,
        } = edit;
        let e_new = (edit_end_old as i64 + delta).max(0) as u32;
        let c_f0 = (cutoff as i64 + self.to_frame.at(cutoff) as i64) as u32;
        if c_f0 > self.frame_len {
            return false;
        }
        self.root_atom = root_atom;
        // Existing records wholly above the edit move with it; no
        // record intersects the replaced span (the caller compacted).
        for r in &mut self.edits {
            if r.c >= edit_end_old {
                r.c = (r.c as i64 + delta).max(0) as u32;
                r.e_new = (r.e_new as i64 + delta).max(0) as u32;
            }
        }
        let (x, y) = (cutoff, edit_end_old);
        let shift = |p: u32| (p as i64 + delta).max(0) as u32;
        for k in &mut self.kills {
            let c = k.c_cur;
            let e = k.e_cur;
            k.c_cur = if c >= y {
                shift(c)
            } else if c >= x {
                x
            } else {
                c
            };
            k.e_cur = if e <= x {
                e
            } else if e >= y {
                shift(e)
            } else {
                x
            };
        }
        let c_f = (cutoff as i64 + self.to_frame.at(cutoff) as i64) as u32;
        let e_f = c_f + (edit_end_old - cutoff);
        let mut overflow = false;
        let mut ov = 0u32;
        if delta > 0 {
            // A guard position after every arena: an entry ending at the
            // arena's end must keep mapping past it, never into the
            // next arena.
            ov = self.high_water;
            self.high_water += delta as u32 + 1;
            overflow = true;
        }
        let l_old = edit_end_old - cutoff;
        if e_new != cutoff || l_old > 0 || overflow {
            self.edits.push(EditRec {
                c_f,
                e_f,
                ov,
                c: cutoff,
                e_new,
            });
        }
        self.kills.push(Kill {
            c_f,
            e_f,
            before,
            c_cur: cutoff,
            e_cur: e_new,
            to_end: kill_to_end,
        });
        if self.kills.last().is_some_and(|k| k.before > before) {
            self.before_monotone = false;
        }
        self.rebuild_hulls();
        if input_len_changed {
            self.root_kill_before = Some(before);
        }
        self.rebuild(input_len as u32);
        true
    }

    /// Lay both axes out from the records.
    fn rebuild(&mut self, input_len: u32) {
        // Records at one current start lay out with the empty region
        // first (a deletion whose new span is empty): a live region that
        // begins at that position must win it, and the deletion's
        // suffix resumes after the region. (Deleting the byte before an
        // inserted one puts the insertion's start at the deletion's
        // end.) Two deletions meet at one current start when the newer
        // one removed the byte beside the older one's dead interval:
        // the plain area then resumes at the FARTHEST old end (#917) —
        // the later record's nearer end mapped every position past the
        // point into the dead interval, and an entry stored there read
        // back shifted.
        //
        // The sort copies and the breakpoint lists are the frame's own
        // scratch, refilled per edit: a per-keystroke clone of the
        // records plus two fresh point lists were five of the step's
        // allocations, and both axes then replaced three more each.
        self.sorted.clear();
        self.sorted.extend_from_slice(&self.edits);
        self.sorted.sort_by_key(|r| (r.c, r.e_new, r.e_f));
        self.points.clear();
        self.points.reserve(3 * self.sorted.len() + 1);
        self.points.push((0, 0));
        for r in &self.sorted {
            let (l_old, l_new) = (r.l_old(), r.l_new());
            // A replaced span (never a pure insertion: its frame
            // interval is empty) maps linearly over its old interval.
            if l_old > 0 && l_new > 0 {
                self.points.push((r.c, r.c_f as i32 - r.c as i32));
            }
            if l_new > l_old {
                // The insertion's excess lives in the overflow arena.
                self.points
                    .push((r.c + l_old, r.ov as i32 - (r.c + l_old) as i32));
            }
            // The plain area after the region resumes at the old end.
            self.points.push((r.e_new, r.e_f as i32 - r.e_new as i32));
        }
        self.points.sort_by_key(|p| p.0);
        let axis_len = (input_len + 1).max(self.high_water);
        self.to_frame.refill(&self.points, axis_len);

        self.sorted.clear();
        self.sorted.extend_from_slice(&self.edits);
        self.sorted.sort_by_key(|r| (r.c_f, r.e_f));
        self.points.clear();
        self.points.reserve(3 * self.sorted.len() + 1);
        self.points.push((0, 0));
        for r in &self.sorted {
            let (l_old, l_new) = (r.l_old(), r.l_new());
            // The old interval's live prefix maps into the new span.
            if l_old > 0 && l_new > 0 {
                self.points.push((r.c_f, r.c as i32 - r.c_f as i32));
            }
            if l_new > l_old {
                self.points.push((r.ov, (r.c + l_old) as i32 - r.ov as i32));
            }
            self.points.push((r.e_f, r.e_new as i32 - r.e_f as i32));
        }
        self.points.sort_by_key(|p| p.0);
        let axis_len = self.high_water + 1;
        self.to_cur.refill(&self.points, axis_len);
    }

    /// Current -> frame.
    #[inline]
    pub(super) fn to_frame(&self, p: u32) -> u32 {
        (p as i64 + self.to_frame.at(p) as i64).max(0) as u32
    }

    /// Frame -> current (alive entries only: dead frame regions have
    /// no current position).
    #[inline]
    pub(super) fn to_cur(&self, q: u32) -> u32 {
        (q as i64 + self.to_cur.at(q) as i64).max(0) as u32
    }

    /// A frame-coordinate entry as the parser sees it: positions (and
    /// an InputRef's offset) in current coordinates.
    #[inline]
    pub(super) fn cur_entry(&self, entry: CacheEntry) -> CacheEntry {
        let mut e = entry;
        e.pos = self.to_cur(e.pos);
        e.end_pos = self.to_cur(e.end_pos);
        if e.node_tag == NodeTag::InputRef {
            e.node_data_a = self.to_cur(e.node_data_a);
        }
        e
    }

    /// A parser entry (current coordinates) as the table stores it.
    #[inline]
    pub(super) fn frame_entry(&self, entry: CacheEntry) -> CacheEntry {
        let mut e = entry;
        e.pos = self.to_frame(e.pos);
        e.end_pos = self.to_frame(e.end_pos);
        if e.node_tag == NodeTag::InputRef {
            e.node_data_a = self.to_frame(e.node_data_a);
        }
        e
    }

    /// The lowest current start and the lowest frame start among the
    /// kills: an entry whose current end and frame start fall below them
    /// is alive without a view.
    pub(super) fn lowest_kill_starts(&self) -> (u32, u32) {
        let lo_cur = self.kills.iter().map(|k| k.c_cur).min().unwrap_or(u32::MAX);
        let lo_frame = self.kills.iter().map(|k| k.c_f).min().unwrap_or(u32::MAX);
        (lo_cur, lo_frame)
    }

    pub(super) fn kills_len(&self) -> usize {
        self.kills.len()
    }

    pub(super) fn kill_before(&self, i: usize) -> usize {
        self.kills[i].before
    }

    /// The root at 0 after an input-length change, for an entry older
    /// than that change.
    pub(super) fn root_killed(&self, idx: usize, pos: u32, atom: u16) -> bool {
        self.root_kill_before
            .is_some_and(|before| idx < before && pos == 0 && atom == self.root_atom)
    }

    /// The scan form of the predicate (a removal broke the `before`
    /// order), for an entry with its current span translated.
    pub(super) fn killed_scan_entry(
        &self,
        idx: usize,
        pos: u32,
        pos_cur: u32,
        end_cur: u32,
        atom: u16,
    ) -> bool {
        if pos == 0 && atom == self.root_atom {
            if let Some(before) = self.root_kill_before {
                if idx < before {
                    return true;
                }
            }
        }
        self.killed_scan(idx, pos, pos_cur, end_cur)
    }

    /// Whether `before` is non-decreasing along the edit order.
    pub(super) fn before_monotone(&self) -> bool {
        self.before_monotone
    }

    /// The entry bound of the latest edit: entries at index >= it are
    /// younger than every kill and alive by construction.
    pub(super) fn first_fresh(&self) -> usize {
        self.kills
            .iter()
            .map(|k| k.before)
            .chain(self.root_kill_before)
            .max()
            .unwrap_or(0)
    }

    /// The per-suffix bounding boxes: region `r` hulls the kills
    /// `n - r..` (region 0 is the empty suffix), grown one kill at a
    /// time from the end of the edit order — O(edits), where the merged
    /// unions it replaces were O(edits^2) per keystroke.
    fn rebuild_hulls(&mut self) {
        let n = self.kills.len();
        self.hull_cur.clear();
        self.hull_frame.clear();
        self.hull_cur.reserve(n + 1);
        self.hull_frame.reserve(n + 1);
        self.hull_cur.push((u32::MAX, 0));
        self.hull_frame.push((u32::MAX, 0));
        for r in 1..=n {
            let k = &self.kills[n - r];
            let (clo, chi) = self.hull_cur[r - 1];
            let hi = if k.to_end { u32::MAX } else { k.e_cur };
            self.hull_cur.push((clo.min(k.c_cur), chi.max(hi)));
            let (flo, fhi) = self.hull_frame[r - 1];
            self.hull_frame.push((flo.min(k.c_f), fhi.max(k.e_f)));
        }
    }

    /// Whether an entry (frame coordinates, with its current span
    /// already translated) that existed before some edit of the frame
    /// is dead: it starts inside that edit's old interval (a deletion's
    /// dead byte has no current position), or its current span meets the
    /// bytes the edit replaced — the no-shift rule: ends at or after the
    /// cutoff — or it is the root at 0 after an input-length change.
    #[inline]
    pub(super) fn killed(
        &self,
        idx: usize,
        pos: u32,
        end: u32,
        pos_cur: u32,
        end_cur: u32,
        atom: u16,
    ) -> bool {
        let _ = end;
        if idx >= self.first_fresh() {
            return false;
        }
        let root = self.root_atom;
        if let Some(before) = self.root_kill_before {
            if idx < before && pos == 0 && atom == root {
                return true;
            }
        }
        if !self.before_monotone {
            return self.killed_scan(idx, pos, pos_cur, end_cur);
        }
        let s = self.kills.partition_point(|k| k.before <= idx);
        let r = self.kills.len() - s;
        self.suffix_kills(r, pos, pos_cur, end_cur)
    }
    /// The two views over the suffix `r` (`kills[n - r..]`): a bounding
    /// box per view, then a scan of the suffix's kills under the
    /// per-kill rule of `killed_scan` — the forms agree by construction.
    #[inline]
    fn suffix_kills(&self, r: usize, pos: u32, pos_cur: u32, end_cur: u32) -> bool {
        if r == 0 {
            return false;
        }
        let kills = &self.kills[self.kills.len() - r..];
        let (flo, fhi) = self.hull_frame[r];
        if pos >= flo && pos < fhi && kills.iter().any(|k| pos >= k.c_f && pos < k.e_f) {
            return true;
        }
        let (clo, chi) = self.hull_cur[r];
        pos_cur < chi
            && end_cur >= clo
            && kills
                .iter()
                .any(|k| k.c_cur <= end_cur && (k.to_end || pos_cur < k.e_cur))
    }

    fn killed_scan(&self, idx: usize, pos: u32, pos_cur: u32, end_cur: u32) -> bool {
        for k in &self.kills {
            if idx >= k.before {
                continue;
            }
            if pos >= k.c_f && pos < k.e_f {
                return true;
            }
            if k.c_cur <= end_cur && (k.to_end || pos_cur < k.e_cur) {
                return true;
            }
        }
        false
    }

    /// A dense current-coordinate delta table over the frame axis, for
    /// the compaction's bulk translation: one load per position instead
    /// of a piecewise lookup. Positions past the table translate by
    /// `to_cur`. Fills the caller's buffer by runs of equal delta: the
    /// per-compaction allocation of the whole axis was one cold block
    /// per compaction, and the per-position scalar fill a second pass
    /// over it.
    pub(super) fn fill_dense_to_cur(&mut self, dense: &mut Vec<i32>) {
        let n = self.high_water.saturating_add(2) as usize;
        dense.resize(n, 0);
        self.points.clear();
        let mut b = 0usize;
        while b < self.to_cur.base.len() {
            let start = (b as u32) * BUCKET;
            self.points.push((start, self.to_cur.base[b]));
            let mut prev = self.to_cur.base[b];
            for &(s, add) in
                &self.to_cur.splits[self.to_cur.off[b] as usize..self.to_cur.off[b + 1] as usize]
            {
                prev += add;
                self.points.push((s, prev));
            }
            b += 1;
        }
        self.points.sort_by_key(|p| p.0);
        let mut at = 0usize;
        let mut cur = 0i32;
        for &(pos, val) in &self.points {
            let p = (pos as usize).min(n);
            if p > at {
                dense[at..p].fill(cur);
                at = p;
            }
            cur = val;
        }
        if at < n {
            dense[at..].fill(cur);
        }
    }

    /// The kills' intervals from `from` on, in frame coordinates
    /// `[c_f, e_f)` and current coordinates `[c_cur, e_cur)` (the
    /// `kill_to_end` kills run to the axis's end), as start-sorted
    /// prefix-max-end lists: one query per entry in the compaction's
    /// bulk pass instead of the per-kill scan (31 kills x 48k entries
    /// was the compaction's 2 ms spike).
    pub(super) fn merge_kill_intervals(
        &self,
        from: usize,
        frame: &mut Vec<(u32, u32)>,
        cur: &mut Vec<(u32, u32)>,
    ) {
        frame.clear();
        cur.clear();
        for k in &self.kills[from..] {
            if k.c_f < k.e_f {
                frame.push((k.c_f, k.e_f));
            }
            // A deletion's current extent is a POINT (`c_cur == e_cur`):
            // its predicate `c_cur <= entry.end && entry.start < e_cur`
            // still kills the entries straddling the deleted byte, so a
            // degenerate interval is kept (the query below preserves
            // that predicate for it).
            let end = if k.to_end { u32::MAX } else { k.e_cur };
            if k.c_cur <= end {
                cur.push((k.c_cur, end));
            }
        }
        prefix_max_intervals(frame);
        prefix_max_intervals(cur);
    }

    /// Whether a point falls inside one of the kill intervals:
    /// `exists: start <= p && end > p`.
    #[inline]
    pub(super) fn point_in_merged(list: &[(u32, u32)], p: u32) -> bool {
        if list.is_empty() {
            return false;
        }
        let i = list.partition_point(|&(s, _)| s <= p);
        i > 0 && list[i - 1].1 > p
    }

    /// Whether the closed span `[lo, hi]` meets one of the kill
    /// intervals: `exists: start <= hi && end > lo` (the current-
    /// coordinate kill test: the kill starts at or before the entry's
    /// end and ends past its start).
    #[inline]
    pub(super) fn span_meets_merged(list: &[(u32, u32)], lo: u32, hi: u32) -> bool {
        if list.is_empty() {
            return false;
        }
        let i = list.partition_point(|&(s, _)| s <= hi);
        i > 0 && list[i - 1].1 > lo
    }

    pub(super) fn edits(&self) -> usize {
        self.edits.len()
    }

    #[cfg(test)]
    pub(super) fn kills_debug(&self) -> String {
        format!("{:?}", self.kills)
    }

    #[cfg(test)]
    pub(super) fn records_debug(&self) -> String {
        format!("{:?}", self.edits)
    }

    #[cfg(test)]
    pub(super) fn high_water(&self) -> u32 {
        self.high_water
    }

    pub(super) fn memory_usage(&self) -> usize {
        let shift_mem =
            |p: &PieceShift| p.base.capacity() * 4 + p.off.capacity() * 4 + p.splits.capacity() * 8;
        shift_mem(&self.to_frame)
            + shift_mem(&self.to_cur)
            + self.edits.capacity() * std::mem::size_of::<EditRec>()
            + self.kills.capacity() * std::mem::size_of::<Kill>()
            + self.hull_cur.capacity() * 8
            + self.hull_frame.capacity() * 8
    }
}

/// The frame's own regression specs run the map against hand-derived
/// coordinates: every position on an edited document carries exactly
/// one frame position, and the map must reproduce it.
#[cfg(test)]
mod tests {
    use super::*;

    fn frame_edit(
        cutoff: u32,
        end_old: u32,
        delta: i64,
        len: usize,
        ilc: bool,
        to_end: bool,
    ) -> FrameEdit {
        FrameEdit {
            cutoff,
            end_old,
            delta,
            input_len: len,
            input_len_changed: ilc,
            kill_to_end: to_end,
        }
    }

    /// The compaction's merged-interval query answers exactly what the
    /// per-kill predicate does, for every suffix and every (stored,
    /// current) span -- including a deletion's degenerate current
    /// interval (the straddlers it kills) and a no-shift kill to the
    /// axis's end.
    #[test]
    fn the_merged_kill_intervals_match_the_per_kill_predicate() {
        let mut f = EditFrame::new(50, 0);
        assert!(f.register(frame_edit(10, 12, -2, 48, true, false), 0, 0));
        assert!(f.register(frame_edit(20, 20, 3, 51, false, false), 5, 0));
        assert!(f.register(frame_edit(30, 33, 0, 51, false, false), 9, 0));
        assert!(f.register(frame_edit(5, 5, 0, 51, false, true), 12, 0));
        let hi = f.high_water();
        for s in 0..=f.kills_len() {
            let mut fr = Vec::new();
            let mut cu = Vec::new();
            f.merge_kill_intervals(s, &mut fr, &mut cu);
            for pos in 0..=hi {
                let pos_cur = f.to_cur(pos);
                for end in pos..=hi {
                    let end_cur = f.to_cur(end);
                    let old = f.suffix_kills(f.kills_len() - s, pos, pos_cur, end_cur);
                    let new = EditFrame::point_in_merged(&fr, pos)
                        || EditFrame::span_meets_merged(&cu, pos_cur, end_cur);
                    assert_eq!(
                        old, new,
                        "s={s} pos={pos} end={end} cur={pos_cur}..{end_cur} fr={fr:?} cu={cu:?}"
                    );
                }
            }
        }
    }

    #[test]
    fn piece_shift_reproduces_its_breakpoints() {
        let ps = PieceShift::build(&[(0, 0), (300, 5), (520, -2), (600, 9)], 700);
        assert_eq!(ps.at(0), 0);
        assert_eq!(ps.at(299), 0);
        assert_eq!(ps.at(300), 5);
        assert_eq!(ps.at(519), 5);
        assert_eq!(ps.at(520), -2);
        assert_eq!(ps.at(599), -2);
        assert_eq!(ps.at(600), 9);
        assert_eq!(ps.at(700), 9);
    }

    #[test]
    fn an_insertion_splits_the_axis_and_keeps_the_suffix() {
        let mut f = EditFrame::new(10, 0);
        f.register(frame_edit(4, 4, 2, 12, true, false), 0, 0);
        // Prefix unchanged.
        assert_eq!(f.to_frame(0), 0);
        assert_eq!(f.to_frame(3), 3);
        // The inserted bytes land in the overflow arena (beyond 10).
        assert_eq!(f.to_frame(4), 11);
        assert_eq!(f.to_frame(5), 12);
        // The suffix shifts back by two.
        assert_eq!(f.to_frame(6), 4);
        assert_eq!(f.to_frame(12), 10);
        // And back.
        assert_eq!(f.to_cur(11), 4);
        assert_eq!(f.to_cur(12), 5);
        assert_eq!(f.to_cur(4), 6);
        assert_eq!(f.to_cur(10), 12);
    }

    #[test]
    fn a_replacement_maps_its_new_span_over_the_old_interval() {
        let mut f = EditFrame::new(10, 0);
        // "cd" -> "xyz"
        f.register(frame_edit(2, 4, 1, 11, true, false), 0, 0);
        assert_eq!(f.to_frame(2), 2);
        assert_eq!(f.to_frame(3), 3);
        // The wider insertion's excess overflows.
        assert_eq!(f.to_frame(4), 11);
        assert_eq!(f.to_frame(5), 4);
        assert_eq!(f.to_cur(3), 3);
        assert_eq!(f.to_cur(11), 4);
        // The old EOF sits after everything inserted before it.
        assert_eq!(f.to_cur(10), 11);
        // Shrinking "xyz" -> "q" replaces the inserted bytes: refused
        // (the caller re-keys first).
        assert!(f.touches(2, 5));
    }

    #[test]
    fn the_kills_judge_the_frame_interval_and_the_current_span() {
        let mut f = EditFrame::new(10, 0);
        f.register(frame_edit(4, 6, 0, 10, false, false), 7, 0);
        let k = |f: &EditFrame, idx: usize, pos: u32, end: u32| {
            f.killed(idx, pos, end, f.to_cur(pos), f.to_cur(end), 1)
        };
        // Pre-existing straddlers die on both sides of the interval,
        // and so does the span ending exactly at its start (its match
        // boundary was the byte there).
        assert!(k(&f, 0, 2, 5));
        assert!(k(&f, 0, 5, 9));
        assert!(k(&f, 0, 4, 4));
        assert!(k(&f, 0, 2, 4));
        // Wholly below or wholly above survive.
        assert!(!k(&f, 0, 2, 3));
        assert!(!k(&f, 0, 6, 9));
        // The edit's own entries survive even when they straddle.
        assert!(!k(&f, 7, 2, 9));
        // A pure insertion at 8 kills the span that crosses 8 and the
        // one ending exactly there, not the one below.
        f.register(frame_edit(8, 8, 1, 11, false, false), 9, 0);
        assert!(k(&f, 0, 2, 9));
        assert!(k(&f, 0, 6, 8));
        assert!(!k(&f, 0, 6, 7));
        assert_eq!(f.to_frame(8), 11);
        assert_eq!(f.to_frame(9), 8);
        // The kill interval moves with a later edit below it.
        f.register(frame_edit(1, 1, 2, 13, false, false), 9, 0);
        assert!(k(&f, 0, 4, 6));
        // The entry starting at that edit's cutoff is shiftable there
        // (the eager prune kept it); the one straddling the first
        // replacement is dead wherever it sits now.
        assert!(!k(&f, 0, 1, 2));
        assert!(k(&f, 0, 3, 5));
        // A deletion's dead byte: the new span is empty, the frame
        // interval still kills it.
        let mut d = EditFrame::new(10, 0);
        d.register(frame_edit(4, 5, -1, 9, false, false), 3, 0);
        assert!(d.killed(0, 4, 5, d.to_cur(4), d.to_cur(5), 1));
        assert!(d.killed(0, 2, 4, d.to_cur(2), d.to_cur(4), 1));
        assert!(!d.killed(0, 2, 3, d.to_cur(2), d.to_cur(3), 1));
        assert!(!d.killed(0, 5, 8, d.to_cur(5), d.to_cur(8), 1));
        assert_eq!(d.to_frame(4), 5);
        // An entry in an arena below a no-shift kill survives it; one
        // at or after the cutoff dies.
        let mut g = EditFrame::new(10, 0);
        g.register(frame_edit(2, 2, 1, 11, false, false), 0, 0);
        g.register(frame_edit(6, 6, 0, 11, false, true), 5, 0);
        assert!(!g.killed(0, 11, 12, g.to_cur(11), g.to_cur(12), 1));
        assert!(g.killed(0, 7, 8, g.to_cur(7), g.to_cur(8), 1));
        assert!(g.killed(0, 4, 6, g.to_cur(4), g.to_cur(6), 1));
        assert!(g.killed(0, 4, 5, g.to_cur(4), g.to_cur(5), 1));
        assert!(!g.killed(0, 3, 4, g.to_cur(3), g.to_cur(4), 1));
        // An entry whose span holds the inserted byte has no faithful
        // frame interval (it compresses around the arena); an edit made
        // right at that byte is judged on the current span.
        let mut h = EditFrame::new(10, 0);
        assert!(h.register(frame_edit(4, 4, 1, 11, false, false), 0, 0));
        assert!(!h.register(frame_edit(4, 4, 1, 12, false, false), 3, 0));
        assert!(h.register(frame_edit(5, 5, 1, 12, false, false), 3, 0));
        // An edit right at an inserted byte is refused: its frame start
        // would be that byte's arena position.
        assert_eq!(h.to_frame(4), 11);
        assert_eq!(h.to_frame(5), 13);
        assert_eq!(h.to_frame(6), 4);
        assert_eq!(h.to_frame(7), 5);
        assert_eq!(h.to_cur(11), 4);
        assert_eq!(h.to_cur(13), 5);
        assert_eq!(h.to_cur(4), 6);
        assert!(h.killed(0, 2, 6, h.to_cur(2), h.to_cur(6), 1));
        assert!(h.killed(0, 1, 7, h.to_cur(1), h.to_cur(7), 1));
        assert!(!h.killed(0, 5, 7, h.to_cur(5), h.to_cur(7), 1));
    }

    #[test]
    fn a_deletion_before_an_insertion_keeps_the_inserted_byte_distinct() {
        // "abccz": the inserted byte sits at 1; deleting the byte before
        // it moves the insertion's start onto the deletion's (empty)
        // new span. The two bytes at current 0 and 1 must stay distinct.
        let mut f = EditFrame::new(5, 0);
        assert!(f.register(frame_edit(1, 2, 0, 5, false, false), 0, 0));
        assert!(f.register(frame_edit(1, 1, 1, 6, false, false), 0, 0));
        assert!(f.register(frame_edit(0, 1, -1, 5, false, false), 0, 0));
        let a = f.to_frame(0);
        let b = f.to_frame(1);
        assert_ne!(a, b);
        assert_eq!(f.to_cur(a), 0);
        assert_eq!(f.to_cur(b), 1);
        assert!(f.to_frame(2) != a && f.to_frame(2) != b);
    }

    #[test]
    fn a_deletion_beside_a_deletion_chains_the_plain_area_to_the_farthest_old_end() {
        // "abcde": "b" goes, then "c" beside its dead interval, then
        // "a" on the other side. The three collapse onto one current
        // start, and the plain area past them resumes at the FARTHEST
        // old end (rs#917: the newest record's nearer end won the tie,
        // so every later position mapped into the dead interval, and an
        // entry stored there read back shifted).
        let mut f = EditFrame::new(5, 0);
        assert!(f.register(frame_edit(1, 2, -1, 4, true, false), 0, 0));
        assert!(f.register(frame_edit(1, 2, -1, 3, true, false), 0, 0));
        assert!(f.register(frame_edit(0, 1, -1, 2, true, false), 0, 0));
        assert_eq!(f.to_frame(0), 3);
        assert_eq!(f.to_frame(1), 4);
        assert_eq!(f.to_cur(3), 0);
        assert_eq!(f.to_cur(4), 1);
        // Either side alone chains the same way.
        let mut g = EditFrame::new(5, 0);
        assert!(g.register(frame_edit(1, 2, -1, 4, true, false), 0, 0));
        assert!(g.register(frame_edit(0, 1, -1, 3, true, false), 0, 0));
        assert_eq!(g.to_frame(0), 2);
        assert_eq!(g.to_cur(2), 0);
        let mut h = EditFrame::new(5, 0);
        assert!(h.register(frame_edit(1, 2, -1, 4, true, false), 0, 0));
        assert!(h.register(frame_edit(1, 2, -1, 3, true, false), 0, 0));
        assert_eq!(h.to_frame(1), 3);
        assert_eq!(h.to_cur(3), 1);
    }

    #[test]
    fn an_edit_on_inserted_bytes_is_refused() {
        let mut f = EditFrame::new(10, 0);
        f.register(frame_edit(4, 4, 3, 13, false, false), 0, 0);
        assert!(f.touches(5, 6));
        assert!(f.touches(5, 5));
        assert!(f.touches(6, 9));
        // Adjacent is fine: typing goes on at either end of the run
        // (the region shifts wholesale when the edit is at its start).
        assert!(!f.touches(4, 4));
        assert!(!f.touches(7, 7));
        assert!(!f.touches(2, 4));
        assert!(!f.touches(8, 9));
    }
}
