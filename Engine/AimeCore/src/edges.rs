//! Byte boundaries reachable by concatenating complete pinyin syllables.
use super::{INTERNAL, INVALID, TOO_SMALL, valid_buffer};
use std::{ffi::c_void, panic::catch_unwind, ptr, slice};

const INLINE: usize = 192;

// Keep terminal bits on the parent. Leaves need no extra nodes.
#[derive(Default)]
struct Node {
    next: [u32; 26],
    terminal: u32,
}

pub(crate) struct Index(Box<[Node]>);

impl Index {
    fn parse(bytes: &[u8]) -> Option<Self> {
        let mut nodes = vec![Node::default()];
        for row in bytes
            .strip_suffix(b"\n")
            .unwrap_or(bytes)
            .split(|&b| b == b'\n')
        {
            if !(1..=6).contains(&row.len()) || !row.iter().all(u8::is_ascii_lowercase) {
                return None;
            }
            let (&last, rest) = row.split_last()?;
            let mut at = 0;
            for &b in rest {
                let letter = usize::from(b - b'a');
                if nodes[at].next[letter] == 0 {
                    nodes[at].next[letter] = u32::try_from(nodes.len()).ok()?;
                    nodes.push(Node::default());
                }
                at = nodes[at].next[letter] as usize;
            }
            nodes[at].terminal |= 1 << (last - b'a');
        }
        Some(Self(nodes.into_boxed_slice()))
    }

    #[inline]
    pub(crate) fn visit(&self, input: &[u8], mut hit: impl FnMut(usize) -> bool) {
        let mut at = 0;
        for (i, &b) in input.iter().take(6).enumerate() {
            if !b.is_ascii_lowercase() {
                break;
            }
            let letter = usize::from(b - b'a');
            let node = &self.0[at];
            if node.terminal & (1 << letter) != 0 && hit(i + 1) {
                break;
            }
            at = node.next[letter] as usize;
            if at == 0 {
                break;
            }
        }
    }

    fn edges(&self, input: &[u8], p: &mut [u8], s: &mut [u8]) {
        let end = input.len();
        p[0] = 1;
        s[end] = 1;
        for i in 0..end {
            if p[i] != 0 {
                self.visit(&input[i..], |n| {
                    p[i + n] = 1;
                    false
                });
            }
        }
        // Valid input keeps just the last suffix bit.
        if p[end] == 0 {
            // Later positions are resolved. Reuse the forward trie and
            // stop at the first syllable reaching a complete suffix.
            for i in (0..end).rev() {
                self.visit(&input[i..], |n| {
                    s[i] = s[i + n];
                    s[i] != 0
                });
            }
        }
    }
}

/// # Safety
/// Non-null bytes must be readable for len bytes during construction.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn aime_edges_create(bytes: *const u8, len: usize) -> *mut c_void {
    catch_unwind(|| {
        if len == 0 || !valid_buffer(bytes, len) {
            return ptr::null_mut();
        }
        // SAFETY: Caller supplies readable storage. Nothing is retained.
        let bytes = unsafe { slice::from_raw_parts(bytes, len) };
        Index::parse(bytes).map_or(ptr::null_mut(), |x| Box::into_raw(Box::new(x)).cast())
    })
    .unwrap_or(ptr::null_mut())
}

/// # Safety
/// Return the original handle once after all readers finish. Null is allowed.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn aime_edges_free(handle: *mut c_void) {
    let _ = catch_unwind(|| {
        let index = handle.cast::<Index>();
        if valid_buffer(index, 1) {
            // SAFETY: The caller returns the unique owned handle.
            drop(unsafe { Box::from_raw(index) });
        }
    });
}

/// # Safety
/// Non-null handle must stay live, input readable for len bytes, and outputs
/// writable for capacity bytes in memory separate from the index.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn aime_syllable_edges(
    handle: *const c_void,
    input: *const u8,
    len: usize,
    prefix: *mut u8,
    suffix: *mut u8,
    capacity: usize,
) -> i32 {
    catch_unwind(|| {
        let index = handle.cast::<Index>();
        if !valid_buffer(index, 1)
            || !(1..i32::MAX as usize).contains(&len)
            || !valid_buffer(input, len)
            || (capacity != 0
                && (!valid_buffer(prefix, capacity) || !valid_buffer(suffix, capacity)))
        {
            return INVALID;
        }
        // SAFETY: Lengths checked above; caller guarantees lifetime.
        let (index, bytes) = unsafe { (&*index, slice::from_raw_parts(input, len)) };
        if !bytes.iter().all(u8::is_ascii_lowercase) {
            return INVALID;
        }
        let n = len + 1;
        if capacity < n {
            return TOO_SMALL;
        }
        let aliases = |a: usize| a < input.addr() + len && input.addr() < a + n;
        if prefix.addr().abs_diff(suffix.addr()) < n
            || aliases(prefix.addr())
            || aliases(suffix.addr())
        {
            return INVALID;
        }
        let mut local = [0; 2 * (INLINE + 1)];
        let mut long = Vec::new();
        let storage = if len <= INLINE {
            &mut local[..2 * n]
        } else {
            if long.try_reserve_exact(2 * n).is_err() {
                return INTERNAL;
            }
            long.resize(2 * n, 0);
            long.as_mut_slice()
        };
        let (p, s) = storage.split_at_mut(n);
        index.edges(bytes, p, s);
        // SAFETY: Validated both outputs. Publish only after all work succeeds.
        unsafe {
            ptr::copy_nonoverlapping(p.as_ptr(), prefix, n);
            ptr::copy_nonoverlapping(s.as_ptr(), suffix, n);
        }
        n as i32
    })
    .unwrap_or(INTERNAL)
}

/// Split a complete spelling into exactly `count` syllables for word learning.
/// The bitset at each position records every reachable suffix syllable count.
/// Reconstruct longest-first without searching the same suffix twice.
///
/// # Safety
/// The index and input must stay readable for the call. The caller supplies
/// count writable bytes for ends, disjoint from both inputs.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn aime_syllable_split(
    handle: *const c_void,
    input: *const u8,
    len: usize,
    ends: *mut u8,
    count: usize,
) -> i32 {
    catch_unwind(|| {
        let index = handle.cast::<Index>();
        if !valid_buffer(index, 1)
            || !(2..=32).contains(&count)
            || !(count..=count * 6).contains(&len)
            || !valid_buffer(input, len)
            || !valid_buffer(ends, count)
        {
            return INVALID;
        }
        // SAFETY: The caller guarantees the checked input lifetimes.
        let (index, bytes) = unsafe { (&*index, slice::from_raw_parts(input, len)) };
        if !bytes.iter().all(u8::is_ascii_lowercase) {
            return INVALID;
        }
        let mut reachable = [0u64; 32 * 6 + 1];
        reachable[len] = 1;
        for pos in (0..len).rev() {
            index.visit(&bytes[pos..], |n| {
                reachable[pos] |= reachable[pos + n] << 1;
                false
            });
        }
        if reachable[0] & (1 << count) == 0 {
            return 0;
        }
        let mut pos = 0;
        let mut result = [0u8; 32];
        for (i, end) in result[..count].iter_mut().enumerate() {
            let mut next = pos;
            index.visit(&bytes[pos..], |n| {
                if reachable[pos + n] & (1 << (count - i - 1)) != 0 {
                    next = pos + n;
                }
                false
            });
            *end = next as u8;
            pos = next;
        }
        // SAFETY: count is bounded by both arrays and no inputs remain borrowed.
        unsafe { ptr::copy_nonoverlapping(result.as_ptr(), ends, count) };
        count as i32
    })
    .unwrap_or(INTERNAL)
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn exact_split_uses_longest_viable_units() {
        let rows = b"a\naa\naaa\nabcdef";
        let mut out = [0xff; 32];
        // SAFETY: Sizes match each live allocation, and the handle is uniquely owned.
        unsafe {
            let h = aime_edges_create(rows.as_ptr(), rows.len());
            assert!(!h.is_null());
            assert_eq!(
                aime_syllable_split(h, b"aaaa".as_ptr(), 4, out.as_mut_ptr(), 2),
                2
            );
            assert_eq!(&out[..3], &[3, 4, 0xff]);
            assert_eq!(
                aime_syllable_split(h, b"aaax".as_ptr(), 4, out.as_mut_ptr(), 2),
                0
            );
            assert_eq!(&out[..3], &[3, 4, 0xff]);
            let text = "abcdef".repeat(32);
            assert_eq!(
                aime_syllable_split(h, text.as_ptr(), text.len(), out.as_mut_ptr(), 32),
                32
            );
            assert_eq!(out[31], 192);
            assert_eq!(
                aime_syllable_split(h, text.as_ptr(), text.len(), out.as_mut_ptr(), 33),
                INVALID
            );
            aime_edges_free(h);
        }
    }

    #[test]
    fn exhaustive_boundaries() {
        let rows = b"a\nab\nabc\nbc\nbca\nabcabc";
        let index = Index::parse(rows).unwrap();
        for k in 0..4096 {
            let input = (0..6)
                .map(|i| b'a' + ((k >> (2 * i)) & 3) as u8)
                .collect::<Vec<_>>();
            let mut left = [0; 7];
            let mut right = [0; 7];
            index.edges(&input, &mut left, &mut right);
            let mut p = [0; 7];
            let mut s = [0; 7];
            p[0] = 1;
            s[6] = 1;
            for i in 0..6 {
                for w in rows.split(|&b| b == 10) {
                    if p[i] != 0 && input[i..].starts_with(w) {
                        p[i + w.len()] = 1;
                    }
                }
            }
            if p[6] == 0 {
                for j in (1..=6).rev() {
                    for w in rows.split(|&b| b == 10) {
                        if s[j] != 0 && input[..j].ends_with(w) {
                            s[j - w.len()] = 1;
                        }
                    }
                }
            }
            assert_eq!((left, right), (p, s));
        }
    }
    #[test]
    fn abi() {
        // SAFETY: Buffers are live and sized for each call.
        unsafe {
            for row in ["", "\n", "a\n\n", "a\n\nb", "abcdefg", "A", "a1", "中"] {
                assert!(aime_edges_create(row.as_ptr(), row.len()).is_null());
            }
            let h = aime_edges_create(b"a\n".as_ptr(), 2);
            assert!(!h.is_null());
            let mut p = [9; 194];
            let mut s = p;
            for (input, cap, status) in [
                (&b"a"[..], 1, TOO_SMALL),
                (b"", 2, INVALID),
                (b"A", 2, INVALID),
                (&[97; 193], 193, TOO_SMALL),
            ] {
                assert_eq!(
                    aime_syllable_edges(
                        h,
                        input.as_ptr(),
                        input.len(),
                        p.as_mut_ptr(),
                        s.as_mut_ptr(),
                        cap
                    ),
                    status
                );
                assert_eq!((p, s), ([9; 194], [9; 194]));
            }
            assert_eq!(
                aime_syllable_edges(
                    h,
                    [97; 192].as_ptr(),
                    192,
                    p.as_mut_ptr(),
                    s.as_mut_ptr(),
                    194
                ),
                193
            );
            assert_eq!(p[..193], [1; 193]);
            assert_eq!(s[..192], [0; 192]);
            assert_eq!((s[192], p[193], s[193]), (1, 9, 9));
            let mut long = vec![b'a'; 8193];
            long[4096] = b'x';
            let mut p = vec![9; long.len() + 1];
            let mut s = p.clone();
            assert_eq!(
                aime_syllable_edges(
                    h,
                    long.as_ptr(),
                    long.len(),
                    p.as_mut_ptr(),
                    s.as_mut_ptr(),
                    p.len()
                ),
                8194
            );
            assert_eq!(&p[4096..=4097], &[1, 0]);
            assert_eq!(&s[4096..=4097], &[0, 1]);
            aime_edges_free(h);
            aime_edges_free(ptr::null_mut());
        }
    }
}
