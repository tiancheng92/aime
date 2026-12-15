//! One deduplication set per Rime iterator. The producer reuses its buffer on
//! every step, so keep canonical keys, never references to the previous page.
use crate::{INTERNAL, INVALID, borrowed, valid_buffer};
use std::{
    collections::HashSet,
    ffi::c_void,
    hash::{Hash, Hasher},
    panic::catch_unwind,
    ptr,
};
use unicode_normalization::{IsNormalized, UnicodeNormalization, is_nfc_quick};

// Matches AIRimeRow in CRime/rime_bridge.h. Only the word bytes are compared.
// The ordinal and optional suffix remain in the original row for the host.
#[repr(C)]
#[derive(Clone, Copy)]
struct Row {
    offset: usize,
    length: usize,
    suffix_length: isize,
    index: i32,
}

// Up to five Han characters fit inline, avoiding a heap allocation per row.
#[derive(PartialEq, Eq)]
enum Key {
    Short([u8; 16]),
    Long(Box<str>),
}

impl Hash for Key {
    fn hash<H: Hasher>(&self, state: &mut H) {
        match self {
            // Length already occupies the last byte. No need to hash a
            // second length and an enum tag for every short candidate.
            Self::Short(bytes) => state.write(bytes),
            Self::Long(text) => {
                state.write_u8(0xff); // Never starts a short UTF-8 key.
                text.hash(state);
            }
        }
    }
}

impl Key {
    fn new(bytes: &[u8]) -> Self {
        if bytes.len() < 16 && Self::simple(bytes) {
            return Self::short(bytes);
        }
        let text = String::from_utf8_lossy(bytes);
        if !text.is_ascii() && is_nfc_quick(text.chars()) != IsNormalized::Yes {
            return Self::normalized(&text.nfc().collect::<String>());
        }
        Self::normalized(&text)
    }

    // ASCII and U+4E00..=U+9FFF are already NFC in any combination.
    // Check all three bytes, leaving malformed UTF-8, compatibility
    // ideographs and combining characters to the full Unicode path.
    fn simple(mut bytes: &[u8]) -> bool {
        while !bytes.is_empty() {
            bytes = match bytes {
                [0..=0x7f, tail @ ..] => tail,
                [0xe4, 0xb8..=0xbf, 0x80..=0xbf, tail @ ..]
                | [0xe5..=0xe9, 0x80..=0xbf, 0x80..=0xbf, tail @ ..] => tail,
                _ => return false,
            };
        }
        true
    }

    fn normalized(text: &str) -> Self {
        if text.len() >= 16 {
            return Self::Long(text.into());
        }
        Self::short(text.as_bytes())
    }

    fn short(bytes: &[u8]) -> Self {
        let mut key = [0; 16];
        key[..bytes.len()].copy_from_slice(bytes);
        key[15] = bytes.len() as u8;
        Self::Short(key)
    }
}

type Seen = HashSet<Key>;

/// # Safety
/// Input spans are readable for the duration of this call. Release a successful
/// result exactly once with aime_rows_free.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn aime_rows_create(
    bytes: *const u8,
    len: usize,
    ends: *const usize,
    words: usize,
    batch: usize,
) -> *mut c_void {
    catch_unwind(|| {
        // SAFETY: caller supplies both spans; borrowed validates their shapes.
        let bytes = unsafe { borrowed(bytes, len) }?;
        let ends = unsafe { borrowed(ends, words) }?;
        if ends.last().copied().unwrap_or(0) != len {
            return None;
        }
        let mut seen = Seen::new();
        seen.try_reserve(words.checked_add(batch.min(128))?).ok()?;
        let mut start = 0;
        for &end in ends {
            seen.insert(Key::new(bytes.get(start..end)?));
            start = end;
        }
        Some(Box::into_raw(Box::new(seen)).cast())
    })
    .ok()
    .flatten()
    .unwrap_or(ptr::null_mut())
}

/// # Safety
/// The filter is uniquely borrowed from aime_rows_create. The two input spans
/// are readable and disjoint from limit writable u32s at out.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn aime_rows_select(
    filter: *mut c_void,
    bytes: *const u8,
    len: usize,
    rows: *const c_void,
    count: usize,
    out: *mut u32,
    limit: usize,
) -> i32 {
    catch_unwind(|| {
        let seen = filter.cast::<Seen>();
        if !valid_buffer(seen, 1)
            || count > i32::MAX as usize
            || (limit != 0 && !valid_buffer(out, limit))
        {
            return INVALID;
        }
        // SAFETY: caller owns all storage and guarantees exclusive filter access.
        let (Some(bytes), Some(rows)) =
            (unsafe { (borrowed(bytes, len), borrowed(rows.cast::<Row>(), count)) })
        else {
            return INVALID;
        };
        let seen = unsafe { &mut *seen };
        let mut accepted = 0;
        for (i, row) in rows.iter().enumerate() {
            if accepted == limit {
                break;
            }
            let Some(word) = bytes
                .get(row.offset..)
                .and_then(|tail| tail.get(..row.length))
            else {
                return INVALID;
            };
            if seen.insert(Key::new(word)) {
                // SAFETY: accepted is strictly less than the output capacity.
                unsafe { out.add(accepted).write(i as u32) };
                accepted += 1;
            }
        }
        accepted as i32
    })
    .unwrap_or(INTERNAL)
}

/// # Safety
/// filter is null or a uniquely owned live result from aime_rows_create.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn aime_rows_free(filter: *mut c_void) {
    let _ = catch_unwind(|| {
        let seen = filter.cast::<Seen>();
        if valid_buffer(seen, 1) {
            // SAFETY: create transferred ownership of this allocation.
            drop(unsafe { Box::from_raw(seen) });
        }
    });
}

#[cfg(test)]
#[path = "rows_tests.rs"]
mod tests;
