//! Immutable lookup snapshot. Only the caller owns terms, frequency and SQLite.
//! Codes and ordinals are sorted together so each result group is a slice.

use super::{INTERNAL, INVALID, fuzzy, valid_buffer};
use std::{ffi::c_void, ops::Range, panic::catch_unwind, ptr, slice};

// Keep the two-letter fast path for pinyin even when an older dictionary
// contains mixed codes. The outer buckets preserve UTF-8 byte order. Zero
// sorts a one-byte key before all longer keys with the same initial.
const WIDTH: usize = 29;
const BUCKETS: usize = (WIDTH - 1) * WIDTH;

fn bucket(key: &[u8]) -> usize {
    let digit = |c: u8| usize::from(c.clamp(b'a' - 1, b'z' + 1) - (b'a' - 1));
    let first = digit(key[0]) * WIDTH;
    // Multiple legacy initials share each outer bucket. Splitting those by
    // the second byte would put "Ba" before "Az", breaking prefix searches.
    if !key[0].is_ascii_lowercase() {
        return first;
    }
    first + key.get(1).map_or(0, |&c| digit(c) + 1)
}

fn code<'a>(bytes: &'a [u8], offsets: &[u32], row: usize) -> &'a [u8] {
    &bytes[offsets[row] as usize..offsets[row + 1] as usize]
}

pub struct Index {
    bytes: Vec<u8>,
    offsets: Vec<u32>,
    ids: Vec<u32>,
    buckets: [u32; BUCKETS + 1],
    mask: u32,
}

impl Index {
    pub fn create(bytes: &[u8], offsets: &[u32]) -> Option<Self> {
        let n = offsets.len().checked_sub(1)?;
        let text = std::str::from_utf8(bytes).ok()?;
        if n > i32::MAX as usize
            || offsets[0] != 0
            || offsets[n] as usize != bytes.len()
            || !offsets.windows(2).all(|pair| pair[0] < pair[1])
            || !offsets
                .iter()
                .all(|&offset| text.is_char_boundary(offset as usize))
        {
            return None;
        }

        // Counting-sort on the first two letters, then sort each small bucket
        // in-place. The input slices stay borrowed until the final copy.
        let mut buckets = [0u32; BUCKETS + 1];
        let input = |id: usize| code(bytes, offsets, id);
        for id in 0..n {
            buckets[bucket(input(id))] += 1;
        }
        let mut end = 0;
        for slot in &mut buckets {
            end += *slot;
            *slot = end;
        }
        let mut ids = Vec::new();
        ids.try_reserve_exact(n).ok()?;
        ids.resize(n, 0);
        for id in (0..n).rev() {
            let pos = &mut buckets[bucket(input(id))];
            *pos -= 1;
            ids[*pos as usize] = id as u32;
        }
        for pair in buckets.windows(2) {
            ids[pair[0] as usize..pair[1] as usize].sort_unstable_by(|&a, &b| {
                input(a as usize).cmp(input(b as usize)).then(a.cmp(&b))
            });
        }
        let mut packed = Vec::new();
        let mut starts = Vec::new();
        packed.try_reserve_exact(bytes.len()).ok()?;
        starts.try_reserve_exact(n + 1).ok()?;
        starts.push(0);
        for &id in &ids {
            packed.extend_from_slice(input(id as usize));
            starts.push(packed.len() as u32);
        }
        Some(Self {
            bytes: packed,
            offsets: starts,
            ids,
            buckets,
            mask: 0,
        })
    }

    fn derive(&self, mask: u32) -> Option<Self> {
        if self.mask != 0 || !(1..=2047).contains(&mask) {
            return None;
        }
        // The packed rows are in code order. Recover the original slot order
        // before sorting the new codes, including ties introduced by folding.
        let n = self.ids.len();
        let mut rows = vec![0u32; n];
        for (row, &id) in self.ids.iter().enumerate() {
            rows[id as usize] = row as u32;
        }
        let mut bytes = Vec::with_capacity(self.bytes.len());
        let mut offsets = Vec::with_capacity(n + 1);
        offsets.push(0);
        for row in rows {
            let start = bytes.len();
            bytes.extend_from_slice(self.at(row as usize));
            let len = fuzzy::canonical(&mut bytes[start..], mask).len();
            bytes.truncate(start + len);
            offsets.push(bytes.len() as u32);
        }
        let mut result = Self::create(&bytes, &offsets)?;
        result.mask = mask;
        Some(result)
    }

    fn at(&self, row: usize) -> &[u8] {
        code(&self.bytes, &self.offsets, row)
    }

    // Returns the first row >= key in the given range, or the range end.
    fn lower(&self, range: Range<usize>, key: &[u8]) -> usize {
        let mut lo = range.start;
        let mut hi = range.end;
        while lo < hi {
            let mid = lo + (hi - lo) / 2;
            if self.at(mid) < key {
                lo = mid + 1;
            } else {
                hi = mid;
            }
        }
        lo
    }

    // At the lower bound all exact matches, or all completions, are contiguous.
    fn group(&self, start: usize, end: usize, key: &[u8], completions: bool) -> &[u32] {
        let matches = |row| {
            if completions {
                self.at(row).starts_with(key)
            } else {
                self.at(row) == key
            }
        };
        if start == end || !matches(start) {
            return &[];
        }
        let mut lo = start + 1;
        let mut hi = end;
        if lo < hi && matches(lo) {
            lo += 1;
            while lo < hi {
                let mid = lo + (hi - lo) / 2;
                if matches(mid) {
                    lo = mid + 1;
                } else {
                    hi = mid;
                }
            }
        }
        &self.ids[start..lo]
    }

    /// The caller validates nonempty UTF-8 keys and mode before entry.
    pub fn lookup(&self, key: &[u8], mode: u8) -> Matches<'_> {
        let first = bucket(key);
        let last = first
            + if key.len() == 1 && mode == 1 {
                WIDTH
            } else {
                1
            };
        let start = self.buckets[first] as usize;
        let end = self.buckets[last] as usize;
        let mut result = Matches::default();
        if start == end || (mode == 2 && key.len() <= 4) {
            return result;
        }
        let mut stop = self.lower(start..end, key);
        if mode != 2 {
            result.push(self.group(stop, end, key, mode == 1));
            return result;
        }

        // A strict prefix precedes key. No earlier row can share more letters
        // with key than its predecessor. Jump over that entire subtree, then
        // repeat for shorter prefixes. This also bounds work on long misses.
        while start < stop {
            let previous = self.at(stop - 1);
            let shared = previous.iter().zip(key).take_while(|(a, b)| a == b).count();
            if shared < 4 {
                break;
            }
            let prefix = &key[..shared];
            let lower = self.lower(start..stop, prefix);
            result.push(self.group(lower, stop, prefix, false));
            stop = lower;
        }
        result
    }
}

// No allocation for an empty result, an exact/completion query, or a single
// matching prefix. Keep slices until the total is known for atomic capacity checks.
#[derive(Default)]
pub struct Matches<'a> {
    first: &'a [u32],
    extra: Vec<&'a [u32]>,
    pub count: usize,
}

impl<'a> Matches<'a> {
    fn push(&mut self, group: &'a [u32]) {
        if group.is_empty() {
            return;
        }
        if self.first.is_empty() {
            self.first = group;
        } else {
            self.extra.push(group);
        }
        self.count += group.len();
    }

    pub fn groups(&self) -> impl Iterator<Item = &'a [u32]> + '_ {
        std::iter::once(self.first).chain(self.extra.iter().copied())
    }
}

/// # Safety
/// The caller keeps the raw index alive during this call and releases a
/// non-null result once with aime_personal_free. Neither snapshot borrows the other.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn aime_personal_derive(handle: *const c_void, mask: u32) -> *mut c_void {
    catch_unwind(|| {
        let index = handle.cast::<Index>();
        if !valid_buffer(index, 1) {
            return ptr::null_mut();
        }
        // SAFETY: The source is immutable and borrowed from the caller.
        unsafe { &*index }
            .derive(mask)
            .map_or(ptr::null_mut(), |derived| {
                Box::into_raw(Box::new(derived)).cast()
            })
    })
    .unwrap_or(ptr::null_mut())
}

#[repr(C)]
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct AimePersonalTail {
    start: u32,
    id: u32,
    group: u32,
    missing: u32,
}

impl Index {
    // One lower bound finds both the whole suffix and its continuations.
    // Keep the group boundary so the caller can rerank only ties after a learn.
    fn collect_tail(
        &self,
        key: &[u8],
        start: u32,
        exact: bool,
        completions: bool,
        group: &mut u32,
        hits: &mut Vec<AimePersonalTail>,
    ) {
        use unicode_segmentation::UnicodeSegmentation;
        let bucket = bucket(key);
        let end = self.buckets[bucket + if key.len() == 1 { WIDTH } else { 1 }] as usize;
        let first = self.lower(self.buckets[bucket] as usize..end, key);
        let mut previous = &[][..];
        let mut missing = 0;
        for row in first..end {
            let code = self.at(row);
            if !code.starts_with(key) {
                break;
            }
            let order = if code.len() == key.len() {
                if !exact {
                    continue;
                }
                u32::from(self.mask != 0)
            } else {
                if !completions {
                    break;
                }
                if previous != code {
                    previous = code;
                    // Only legacy readings may have a non-ASCII continuation.
                    let count = if code.is_ascii() {
                        code.len()
                    } else {
                        std::str::from_utf8(code).unwrap().graphemes(true).count()
                    };
                    missing = count.saturating_sub(key.len());
                    *group += 1;
                }
                if missing == 0 || missing > key.len() {
                    continue;
                }
                *group
            };
            hits.push(AimePersonalTail {
                start,
                id: self.ids[row],
                group: order,
                missing: if order < 2 { 0 } else { missing as u32 },
            });
        }
    }

    fn tails(
        &self,
        folded: Option<&Self>,
        spelling: &[u8],
        starts: &[u32],
        complete: bool,
        first: usize,
    ) -> (Vec<AimePersonalTail>, u32) {
        let mut hits = Vec::new();
        let mut scratch = Vec::new();
        let count = if starts.is_empty() {
            spelling.len().saturating_sub(2)
        } else {
            starts.len()
        };
        for start in first..count {
            let offset = starts.get(start).map_or(start, |&i| i as usize);
            let key = &spelling[offset..];
            let exact = start != 0 && complete;
            let completions = key.len() >= 4;
            if !exact && !completions {
                continue;
            }
            let begin = hits.len();
            let mut group = 1;
            self.collect_tail(key, start as u32, exact, completions, &mut group, &mut hits);
            let split = hits.len();
            if let Some(index) = folded {
                scratch.clear();
                scratch.extend_from_slice(key);
                let canonical = fuzzy::canonical(&mut scratch, index.mask);
                index.collect_tail(
                    canonical,
                    start as u32,
                    exact,
                    completions,
                    &mut group,
                    &mut hits,
                );
                if split > begin && hits.len() > split {
                    // A raw completion can also be a fuzzy exact hit. Preserve
                    // both slots until the separate per-class limits are applied.
                    hits[begin..].sort_unstable_by_key(|r| (r.missing != 0, r.id, r.group));
                    let mut n = begin;
                    for i in begin..hits.len() {
                        if n == begin
                            || hits[i].id != hits[n - 1].id
                            || (hits[i].missing == 0) != (hits[n - 1].missing == 0)
                        {
                            hits[n] = hits[i];
                            n += 1;
                        }
                    }
                    hits.truncate(n);
                    hits[begin..].sort_unstable_by_key(|r| (r.group, r.id));
                }
            }
            // Never split a suffix: Swift resolves ties and duplicate terms
            // within each suffix. Avoid accumulating a dense bucket for every
            // shorter suffix of the same long input.
            if hits.len() >= PAGE_ROWS && start + 1 < count {
                return (hits, (start + 1) as u32);
            }
        }
        (hits, 0)
    }
}

const PAGE_ROWS: usize = 1024;

#[repr(C)]
pub struct AimePersonalPage {
    rows: *mut AimePersonalTail,
    count: u32,
    next: u32,
}

/// # Safety
/// Both snapshots are live and immutable. The input buffers must be readable
/// for the given lengths. The page and capacity scratch slots are writable
/// and disjoint from one another and the inputs.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn aime_personal_tail_page(
    raw: *const c_void,
    folded: *const c_void,
    input: *const u8,
    len: usize,
    starts: *const u32,
    starts_len: usize,
    complete: u8,
    first: usize,
    scratch: *mut AimePersonalTail,
    capacity: usize,
    out: *mut AimePersonalPage,
) -> i32 {
    catch_unwind(|| {
        let raw = raw.cast::<Index>();
        let folded = folded.cast::<Index>();
        if !valid_buffer(raw, 1)
            || (!folded.is_null() && !valid_buffer(folded, 1))
            || !(1..=i32::MAX as usize).contains(&len)
            || !valid_buffer(input, len)
            || starts_len > len
            || (starts_len != 0 && !valid_buffer(starts, starts_len))
            || complete > 1
            || (capacity != 0 && !valid_buffer(scratch, capacity))
            || !valid_buffer(out, 1)
        {
            return INVALID;
        }
        // SAFETY: Pointers are borrowed only for this call. Structural checks above.
        let (raw, folded, input) =
            unsafe { (&*raw, folded.as_ref(), slice::from_raw_parts(input, len)) };
        let starts = if starts_len == 0 {
            &[]
        } else {
            // SAFETY: Nonempty, aligned, borrowed offset buffer.
            unsafe { slice::from_raw_parts(starts, starts_len) }
        };
        let count = if starts.is_empty() {
            len.saturating_sub(2)
        } else {
            starts.len()
        };
        if (first > 0 && first >= count)
            || raw.mask != 0
            || folded.is_some_and(|f| f.mask == 0 || f.ids.len() != raw.ids.len())
            || !input.iter().all(u8::is_ascii_lowercase)
            || starts.first().is_some_and(|&i| i != 0)
            || starts.last().is_some_and(|&i| i as usize >= len)
            || starts.windows(2).any(|w| w[0] >= w[1])
        {
            return INVALID;
        }
        let (hits, next) = raw.tails(folded, input, starts, complete != 0, first);
        let Ok(count) = u32::try_from(hits.len()) else {
            return INVALID;
        };
        let rows = if hits.len() <= capacity {
            if count != 0 {
                // SAFETY: The caller supplies enough disjoint temporary storage.
                unsafe { ptr::copy_nonoverlapping(hits.as_ptr(), scratch, hits.len()) };
            }
            ptr::null_mut()
        } else {
            Box::into_raw(hits.into_boxed_slice()).cast()
        };
        // SAFETY: Caller provides a disjoint, aligned page descriptor.
        unsafe { out.write(AimePersonalPage { rows, count, next }) };
        0
    })
    .unwrap_or(INTERNAL)
}

/// # Safety
/// page is null or a live, unmodified descriptor from aime_personal_tail_page.
/// The caller has stopped reading the owned rows before releasing this page.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn aime_personal_tail_free(page: *mut AimePersonalPage) {
    if !valid_buffer(page, 1) {
        return;
    }
    // SAFETY: Caller returns the unique descriptor and its original row count.
    let page = unsafe { &mut *page };
    if page.count != 0 && valid_buffer(page.rows, page.count as usize) {
        let rows = ptr::slice_from_raw_parts_mut(page.rows, page.count as usize);
        // SAFETY: Reconstruct exactly the boxed slice transferred to the caller.
        unsafe { drop(Box::from_raw(rows)) };
        page.rows = ptr::null_mut();
        page.count = 0;
    }
    page.next = 0;
}

#[cfg(test)]
#[path = "personal_tail_tests.rs"]
mod tail_tests;

#[path = "latin.rs"]
mod latin;
