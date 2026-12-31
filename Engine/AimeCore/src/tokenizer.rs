//! Batched Unigram segmentation over Swift's borrowed flat byte trie.

use super::{INTERNAL, INVALID, TOO_SMALL, borrowed, valid_buffer};
use std::{cell::RefCell, panic::catch_unwind, ptr, str};
use unicode_segmentation::UnicodeSegmentation;

#[cfg(test)]
#[path = "tokenizer_tests.rs"]
mod tests;

const MAX_ROWS: usize = 256;
// One metaspace per row plus three byte IDs for each possible space.
const MAX_BYTES: usize = i32::MAX as usize / 3 - MAX_ROWS;
const MAX_TABLE: usize = 4_194_304;
const METASPACE: &[u8] = "▁".as_bytes();
const BYTE_FALLBACK: i32 = -2;

#[repr(C)]
pub struct AimeTokenizerTable {
    pub ids: *const i32,
    pub scores: *const f32,
    pub starts: *const i32,
    pub edges: *const u8,
    pub targets: *const i32,
    pub byte_tokens: *const i32,
    pub nodes: usize,
    pub edge_count: usize,
}

struct Trie<'a> {
    ids: &'a [i32],
    scores: &'a [f32],
    starts: &'a [i32],
    edges: &'a [u8],
    targets: &'a [i32],
    byte_tokens: &'a [i32],
}

impl<'a> Trie<'a> {
    /// # Safety
    /// Swift retains the table arrays unchanged for the duration of 'a.
    unsafe fn load(table: &'a AimeTokenizerTable) -> Option<Self> {
        let nodes = table.nodes;
        let edges = table.edge_count;
        if !(1..=MAX_TABLE).contains(&nodes) || edges > MAX_TABLE {
            return None;
        }
        // SAFETY: Caller provides the arrays. borrowed checks each pointer and length.
        let trie = unsafe {
            Self {
                ids: borrowed(table.ids, nodes)?,
                scores: borrowed(table.scores, nodes)?,
                starts: borrowed(table.starts, nodes + 1)?,
                edges: borrowed(table.edges, edges)?,
                targets: borrowed(table.targets, edges)?,
                byte_tokens: borrowed(table.byte_tokens, 256)?,
            }
        };
        (trie.starts[0] == 0 && trie.starts[nodes] as usize == edges).then_some(trie)
    }

    #[inline]
    fn child(&self, node: usize, byte: u8) -> Result<Option<usize>, i32> {
        let start = self.starts[node] as usize;
        let end = self.starts[node + 1] as usize;
        let edges = self.edges.get(start..end).ok_or(INVALID)?;
        let Ok(offset) = edges.binary_search(&byte) else {
            return Ok(None);
        };
        let target = self.targets[start + offset] as usize;
        // Swift appends children after their parents. Reject cycles as well
        // as out-of-bounds targets, inspecting only traversed edges.
        if target <= node || target >= self.ids.len() {
            return Err(INVALID);
        }
        Ok(Some(target))
    }

    fn viterbi(
        &self,
        bytes: &[u8],
        path: &mut Vec<Step>,
        tokens: &mut Vec<i32>,
    ) -> Result<(), i32> {
        if bytes.is_empty() {
            return Ok(());
        }
        path.clear();
        path.try_reserve(bytes.len() + 1).map_err(|_| INTERNAL)?;
        path.resize(bytes.len() + 1, Step::UNREACHED);
        path[0].score = 0.0;
        for i in 0..bytes.len() {
            let base = path[i].score;
            if !base.is_finite() {
                continue;
            }
            let mut node = 0;
            let mut matched = false;
            for j in i..bytes.len() {
                let Some(next) = self.child(node, bytes[j])? else {
                    break;
                };
                node = next;
                let id = self.ids[node];
                if id == -1 {
                    continue;
                }
                if id < 0 || !self.scores[node].is_finite() {
                    return Err(INVALID);
                }
                matched = true;
                let score = base + self.scores[node];
                if !score.is_finite() {
                    return Err(INVALID);
                }
                // Strict > preserves the first path reaching a tie.
                if score > path[j + 1].score {
                    path[j + 1] = Step {
                        score,
                        prev: i as u32,
                        token: id,
                    };
                }
            }
            // A vocabulary match suppresses fallback even if it lost to an
            // earlier path. Unknown scalars consume one token per UTF-8 byte.
            if !matched {
                let width = match bytes[i] {
                    0xc0..=0xdf => 2,
                    0xe0..=0xef => 3,
                    0xf0..=0xf7 => 4,
                    _ => 1,
                };
                let end = (i + width).min(bytes.len());
                let score = base - 100.0 * (end - i) as f32;
                if score > path[end].score {
                    path[end] = Step {
                        score,
                        prev: i as u32,
                        token: BYTE_FALLBACK,
                    };
                }
            }
        }

        // Emit in reverse while backtracking. Only reverse this segment,
        // not earlier rows or segments in the same output buffer.
        let first = tokens.len();
        let mut end = bytes.len();
        while end != 0 {
            let step = path[end];
            let start = step.prev as usize;
            if step.token == BYTE_FALLBACK {
                for &byte in bytes[start..end].iter().rev() {
                    let id = self.byte_tokens[byte as usize];
                    if id < 0 {
                        return Err(INVALID);
                    }
                    tokens.push(id);
                }
            } else if step.token >= 0 {
                tokens.push(step.token);
            } else {
                return Err(INVALID);
            }
            end = start;
        }
        tokens[first..].reverse();
        Ok(())
    }
}

#[derive(Clone, Copy)]
struct Step {
    score: f32,
    prev: u32,
    token: i32,
}

impl Step {
    const UNREACHED: Self = Self {
        score: f32::NEG_INFINITY,
        prev: 0,
        token: -1,
    };
}

// Own only scratch storage across calls. No pointer into Swift escapes.
struct Scratch {
    path: Vec<Step>,
    prefixed: Vec<u8>,
    tokens: Vec<i32>,
    ends: [u32; MAX_ROWS],
}

thread_local! {
    static SCRATCH: RefCell<Scratch> = const { RefCell::new(Scratch::new()) };
}

impl Scratch {
    const fn new() -> Self {
        Self {
            path: Vec::new(),
            prefixed: Vec::new(),
            tokens: Vec::new(),
            ends: [0; MAX_ROWS],
        }
    }

    fn segment(&mut self, trie: &Trie<'_>, bytes: &[u8], prefix: bool) -> Result<(), i32> {
        let input = if prefix {
            self.prefixed.clear();
            self.prefixed
                .try_reserve(METASPACE.len() + bytes.len())
                .map_err(|_| INTERNAL)?;
            self.prefixed.extend_from_slice(METASPACE);
            self.prefixed.extend_from_slice(bytes);
            &self.prefixed[..]
        } else {
            bytes
        };
        trie.viterbi(input, &mut self.path, &mut self.tokens)
    }

    // Foundation's non-literal search does not replace a separator when a
    // combining mark extends its final scalar. Spacing marks and ZWJ remain
    // replaceable, but the later Character split uses extended graphemes.
    fn unicode_row(&mut self, trie: &Trie<'_>, row: &str, prepend: bool) -> Result<(), i32> {
        let mut normalized = String::with_capacity(row.len());
        let mut rest = row;
        while let Some(i) = rest.find([' ', '<']) {
            let (plain, tail) = rest.split_at(i);
            normalized.push_str(plain);
            let width = if tail.starts_with(' ') {
                1
            } else if tail.starts_with("<mask>") {
                6
            } else {
                normalized.push('<');
                rest = &tail[1..];
                continue;
            };
            rest = &tail[width..];
            if !rest.starts_with('\u{200d}')
                && tail[width - 1..]
                    .graphemes(false)
                    .next()
                    .is_some_and(|g| g.len() > 1)
            {
                normalized.push_str(&tail[..width]);
            } else {
                normalized.push('▁');
            }
        }
        normalized.push_str(rest);
        let mut start = 0;
        let mut prefix = prepend && normalized.graphemes(true).next() != Some("▁");
        for (offset, g) in normalized.grapheme_indices(true).skip(1) {
            if g == "▁" {
                self.segment(trie, &normalized.as_bytes()[start..offset], prefix)?;
                start = offset;
                prefix = false;
            }
        }
        self.segment(trie, &normalized.as_bytes()[start..], prefix)
    }

    fn encode(&mut self, trie: &Trie<'_>, row: &str, mode: u32) -> Result<(), i32> {
        if row.is_empty() {
            return Ok(());
        }
        if mode == 2 {
            // VimeML uses identity normalization, literal control spellings and no dummy prefix.
            return if row.contains(' ') {
                self.segment(trie, row.replace(' ', "▁").as_bytes(), false)
            } else {
                self.segment(trie, row.as_bytes(), false)
            };
        }
        let bytes = row.as_bytes();
        if !row.is_ascii() {
            if !row.contains(' ') && !row.contains('▁') && !row.contains("<mask>") {
                return self.segment(trie, bytes, mode == 1);
            }
            // The decoder prompt ends in a space. ASCII and basic Han cannot
            // join the inserted metaspace into a larger grapheme. For other
            // scripts and literal ▁, use the full Unicode grapheme rules.
            if !row
                .chars()
                .all(|ch| ch.is_ascii() || ('一'..='\u{9fff}').contains(&ch))
            {
                return self.unicode_row(trie, row, mode == 1);
            }
        }

        // Each space or <mask> starts a new segment with its own metaspace.
        // Repeated and trailing separators produce standalone metaspaces.
        let mut start = 0;
        let mut pos = 0;
        while pos < bytes.len() {
            let width = match bytes[pos] {
                b' ' => 1,
                b'<' if bytes[pos..].starts_with(b"<mask>") => 6,
                _ => {
                    pos += 1;
                    continue;
                }
            };
            if pos != 0 {
                self.segment(trie, &bytes[start..pos], start != 0 || mode == 1)?;
            }
            pos += width;
            start = pos;
        }
        self.segment(trie, &bytes[start..], start != 0 || mode == 1)
    }

    fn batch(&mut self, trie: &Trie<'_>, raw: &[u8], ends: &[u32], mode: u32) -> Result<(), i32> {
        if ends.last().copied() != Some(raw.len() as u32) {
            return Err(INVALID);
        }
        let input = str::from_utf8(raw).map_err(|_| INVALID)?;
        self.tokens.clear();
        // Worst case: each byte is a space and expands to three fallback IDs.
        let bound = 3 * (raw.len() + ends.len());
        self.tokens.try_reserve(bound).map_err(|_| INTERNAL)?;
        let mut start = 0;
        for (index, &end) in ends.iter().enumerate() {
            let row = input.get(start..end as usize).ok_or(INVALID)?;
            self.encode(trie, row, mode)?;
            self.ends[index] = self.tokens.len() as u32;
            start = end as usize;
        }
        Ok(())
    }
}

/// # Safety
/// The caller keeps all inputs live and unchanged for this call: table arrays
/// have lengths nodes, nodes, nodes+1, edge_count, edge_count, 256 respectively.
/// Input holds length bytes, ends holds count u32s. The disjoint output buffers
/// have room for capacity i32s and count u32s. Empty arrays may be null.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn aime_tokenize(
    table: *const AimeTokenizerTable,
    input: *const u8,
    length: usize,
    ends: *const u32,
    count: usize,
    mode: u32,
    out: *mut i32,
    capacity: usize,
    out_ends: *mut u32,
) -> i32 {
    catch_unwind(|| {
        if !valid_buffer(table, 1)
            || length > MAX_BYTES
            || !(1..=MAX_ROWS).contains(&count)
            || mode > 2
            || (capacity != 0 && !valid_buffer(out, capacity))
            || !valid_buffer(out_ends, count)
        {
            return INVALID;
        }
        // SAFETY: Caller supplies the checked descriptor and borrowed inputs.
        let (Some(trie), Some(raw), Some(ends)) = (unsafe {
            (
                Trie::load(&*table),
                borrowed(input, length),
                borrowed(ends, count),
            )
        }) else {
            return INVALID;
        };
        SCRATCH
            .try_with(|storage| {
                // An unusually large pasted paragraph must not permanently
                // grow the thread-local path/token allocations.
                let mut local;
                let mut cached;
                let scratch = if length > 65_536 {
                    local = Scratch::new();
                    &mut local
                } else {
                    let Ok(buffer) = storage.try_borrow_mut() else {
                        return INTERNAL;
                    };
                    cached = buffer;
                    &mut *cached
                };
                if let Err(status) = scratch.batch(&trie, raw, ends, mode) {
                    return status;
                }
                let n = scratch.tokens.len();
                if n > capacity {
                    return TOO_SMALL;
                }
                // SAFETY: Both destinations have checked sizes and are disjoint
                // from the thread-local scratch. Publish only a complete batch.
                unsafe {
                    if n > 0 {
                        ptr::copy_nonoverlapping(scratch.tokens.as_ptr(), out, n);
                    }
                    ptr::copy_nonoverlapping(scratch.ends.as_ptr(), out_ends, count);
                }
                n as i32
            })
            .unwrap_or(INTERNAL)
    })
    .unwrap_or(INTERNAL)
}
