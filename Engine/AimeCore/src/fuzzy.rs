//! Canonicalize a UTF-8 reading according to the persisted fuzzy mask.

use super::{INTERNAL, INVALID, TOO_SMALL, valid_buffer};
use std::{mem::MaybeUninit, panic::catch_unwind, ptr, slice, str};

#[cfg(test)]
#[path = "fuzzy_tests.rs"]
mod tests;

const INLINE: usize = 256;
// Bit positions are persisted by PinyinLexicon.groups.
const ZH: u32 = 1 << 0;
const CH: u32 = 1 << 1;
const SH: u32 = 1 << 2;
const NL: u32 = 1 << 3;
const FH: u32 = 1 << 4;
const FHU: u32 = 1 << 5;
const AN: u32 = 1 << 6;
const EN: u32 = 1 << 7;
const IN: u32 = 1 << 8;
const IAN: u32 = 1 << 9;
const UAN: u32 = 1 << 10;
const ALL: u32 = (1 << 11) - 1;

// Each pass reads at or ahead of its write cursor and never grows the input.
fn initials(bytes: &mut [u8], mask: u32) -> &mut [u8] {
    let mut end = 0;
    let mut i = 0;
    while i < bytes.len() {
        let b = bytes[i];
        let collapse = match b {
            b'z' => mask & ZH != 0,
            b'c' => mask & CH != 0,
            b's' => mask & SH != 0,
            _ => false,
        };
        bytes[end] = if b == b'l' && mask & NL != 0 { b'n' } else { b };
        end += 1;
        i += if collapse && bytes.get(i + 1) == Some(&b'h') {
            2
        } else {
            1
        };
    }
    &mut bytes[..end]
}

fn fold_h(bytes: &mut [u8], mask: u32) -> &mut [u8] {
    let mut end = 0;
    let mut i = 0;
    while i < bytes.len() {
        // f/hu precedes f/h. Neither rule changes z, c or s, so the last
        // written byte is sufficient to protect the remaining zh/ch/sh.
        let mut b = bytes[i];
        if b == b'h' && (end == 0 || !matches!(bytes[end - 1], b'z' | b'c' | b's')) {
            if mask & FHU != 0 {
                let (replacement, consumed): (&[u8], usize) = match &bytes[i..] {
                    [b'h', b'o', b'n', b'g', ..] => (b"feng", 4),
                    [b'h', b'u', b'a' | b'o', ..] => (b"f", 2),
                    [b'h', b'u', b'i', ..] => (b"fei", 3),
                    [b'h', b'u', b'n', rest @ ..]
                        if !matches!(
                            rest.first(),
                            Some(b'a' | b'e' | b'i' | b'o' | b'u' | b'v')
                        ) =>
                    {
                        (b"fen", 3)
                    }
                    [b'h', b'u', ..] => (b"fu", 2),
                    _ => (&[], 0),
                };
                if consumed != 0 {
                    bytes[end..end + replacement.len()].copy_from_slice(replacement);
                    end += replacement.len();
                    i += consumed;
                    continue;
                }
            }
            if mask & FH != 0 {
                b = b'f';
            }
        }
        bytes[end] = b;
        end += 1;
        i += 1;
    }
    &mut bytes[..end]
}

fn finals(bytes: &mut [u8], mask: u32) -> &mut [u8] {
    let mut end = 0;
    for i in 0..bytes.len() {
        let b = bytes[i];
        // Inspect the normalized prefix, including prior deletions (e.g. angg).
        if b == b'g' {
            let groups = match &bytes[..end] {
                [.., b'i', b'a', b'n'] => AN | IAN,
                [.., b'u', b'a', b'n'] => AN | UAN,
                [.., b'a', b'n'] => AN,
                [.., b'e', b'n'] => EN,
                [.., b'i', b'n'] => IN,
                _ => 0,
            };
            if mask & groups != 0 {
                continue;
            }
        }
        bytes[end] = b;
        end += 1;
    }
    &mut bytes[..end]
}

pub(super) fn canonical(bytes: &mut [u8], mask: u32) -> &[u8] {
    let mut stage = bytes;
    if mask & (ZH | CH | SH | NL) != 0 {
        stage = initials(stage, mask);
    }
    if mask & (FHU | FH) != 0 {
        stage = fold_h(stage, mask);
    }
    if mask & (AN | EN | IN | IAN | UAN) != 0 {
        stage = finals(stage, mask);
    }
    stage
}

/// Return the canonical UTF-8 byte count. On error leave the output untouched.
///
/// # Safety
/// The caller keeps `input` readable for `len` bytes and `out` writable for
/// `capacity` bytes throughout this call. Input and output may overlap.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn aime_fuzzy_canonical(
    input: *const u8,
    len: usize,
    mask: u32,
    out: *mut u8,
    capacity: usize,
) -> i32 {
    catch_unwind(|| {
        if !(1..=i32::MAX as usize).contains(&len)
            || !(1..=ALL).contains(&mask)
            || !valid_buffer(input, len)
            || (capacity != 0 && !valid_buffer(out, capacity))
        {
            return INVALID;
        }
        // SAFETY: The caller guarantees a readable buffer. All reads finish
        // before writing the result, even if the input and output overlap.
        let source = unsafe { slice::from_raw_parts(input, len) };
        if str::from_utf8(source).is_err() {
            return INVALID;
        }
        if capacity < len {
            return TOO_SMALL;
        }
        // Keep normal key sequences on the stack. Imported readings may be
        // arbitrarily longer. Never write past the shortened result.
        let mut inline = MaybeUninit::<[u8; INLINE]>::uninit();
        let mut long = Vec::new();
        let bytes = if len <= INLINE {
            let buffer = inline.as_mut_ptr().cast::<u8>();
            // SAFETY: len fits and only the initialized prefix becomes a slice.
            unsafe {
                ptr::copy_nonoverlapping(input, buffer, len);
                slice::from_raw_parts_mut(buffer, len)
            }
        } else {
            if long.try_reserve_exact(len).is_err() {
                return INTERNAL;
            }
            long.extend_from_slice(source);
            long.as_mut_slice()
        };
        let result = canonical(bytes, mask);
        // SAFETY: All passes preserve non-ASCII bytes and only shrink or replace
        // ASCII. The caller supplies at least len writable bytes, disjoint
        // from the temporary buffer. All reads from input have finished.
        unsafe { ptr::copy_nonoverlapping(result.as_ptr(), out, result.len()) };
        result.len() as i32
    })
    .unwrap_or(INTERNAL)
}
