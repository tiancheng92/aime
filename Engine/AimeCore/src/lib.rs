//! C ABI for the AIME input engine. Raw buffers borrow caller storage only for the duration of a call.

mod abbr;
mod beam;
mod completion;
mod composition;
mod edges;
mod fuzzy;
mod hints;
mod menu;
mod ngram;
mod personal;
mod prediction;
mod rerank;
mod rows;
mod shuangpin;
mod terminal;
mod tokenizer;
mod typo;

#[cfg(test)]
mod tests;

#[cfg(test)]
mod personal_tests;

#[cfg(test)]
mod abbr_tests;

use std::ffi::c_void;
use std::mem::MaybeUninit;
use std::panic::catch_unwind;
use std::{ptr, slice};
use typo::Index;

const INVALID: i32 = -1;
const TOO_SMALL: i32 = -2;
const INTERNAL: i32 = -3;

#[repr(C)]
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct AimeTypoHit {
    pub code: [u8; typo::CODE_SIZE],
    pub length: u8,
    pub multiplier: u8,
}

const _: () = assert!(size_of::<AimeTypoHit>() == 24 && align_of::<AimeTypoHit>() == 1);

#[unsafe(no_mangle)]
pub extern "C" fn aime_core_abi_version() -> u32 {
    1
}

// Structural checks only. Ownership, accessible memory and lifetimes are
// always part of the caller's contract for raw pointers.
fn valid_buffer<T>(p: *const T, len: usize) -> bool {
    !p.is_null()
        && p.is_aligned()
        && len <= isize::MAX as usize / size_of::<T>()
        && p.addr().checked_add(len * size_of::<T>()).is_some()
}

/// # Safety
/// A non-null `bytes` must be readable for `len` bytes during this call.
/// Release a non-null result with `aime_typo_free`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn aime_typo_create(bytes: *const u8, len: usize) -> *mut c_void {
    catch_unwind(|| {
        if len == 0 || !valid_buffer(bytes, len) {
            return ptr::null_mut();
        }
        // SAFETY: The caller supplies the readable allocation. Size checked above.
        let bytes = unsafe { slice::from_raw_parts(bytes, len) };
        Index::parse(bytes).map_or(ptr::null_mut(), |index| {
            Box::into_raw(Box::new(index)).cast()
        })
    })
    .unwrap_or(ptr::null_mut())
}

/// # Safety
/// `handle` must be null or the unique owner returned from `aime_typo_create`.
/// It must not be freed before the last concurrent reader finishes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn aime_typo_free(handle: *mut c_void) {
    let _ = catch_unwind(|| {
        let index = handle.cast::<Index>();
        if valid_buffer(index, 1) {
            // SAFETY: The create call transferred exactly this Box to the caller.
            drop(unsafe { Box::from_raw(index) });
        }
    });
}

/// # Safety
/// A non-null `handle` must refer to a live index for this call. The input
/// buffer must be readable for `len` bytes, and the non-overlapping output
/// writable for `capacity` records. Neither allocation is retained.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn aime_typo_probe(
    handle: *const c_void,
    input: *const u8,
    len: usize,
    valid: u8,
    out: *mut AimeTypoHit,
    capacity: usize,
) -> i32 {
    catch_unwind(|| {
        let index = handle.cast::<Index>();
        if !valid_buffer(index, 1)
            || !typo::SEGMENT.contains(&len)
            || valid > 1
            || !valid_buffer(input, len)
            || (capacity != 0 && !valid_buffer(out, capacity))
        {
            return INVALID;
        }
        // SAFETY: Both pointers are live for the duration of the call by contract.
        // The index is immutable and the byte slice has a bounded nonzero length.
        let (index, input) = unsafe { (&*index, slice::from_raw_parts(input, len)) };
        if !input.iter().all(u8::is_ascii_lowercase) {
            return INVALID;
        }
        // Stage only the initialized prefix. Failure never exposes partial
        // results and even a dense dictionary requires no heap allocation.
        let mut hits = [MaybeUninit::<AimeTypoHit>::uninit(); typo::MAX_HITS];
        let mut count = 0;
        index.probe(input, valid != 0, |word, multiplier| {
            if count < capacity {
                let (code, length) = typo::unpack(word);
                hits[count].write(AimeTypoHit {
                    code,
                    length,
                    multiplier,
                });
            }
            count += 1;
        });
        if count > capacity {
            return TOO_SMALL;
        }
        if count != 0 {
            // SAFETY: Each of the first count records was written once above.
            // Output is a separate allocation and its capacity has been checked.
            unsafe { ptr::copy_nonoverlapping(hits.as_ptr().cast::<AimeTypoHit>(), out, count) };
        }
        count as i32
    })
    .unwrap_or(INTERNAL)
}

/// # Safety
/// Both arrays must be readable for their declared lengths and unmodified for
/// the duration of the call. Only the byte buffer may be null for length zero.
/// A non-null result must be released once with `aime_personal_free`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn aime_personal_create(
    bytes: *const u8,
    len: usize,
    offsets: *const u32,
    offsets_len: usize,
) -> *mut c_void {
    catch_unwind(|| {
        if len > u32::MAX as usize
            || offsets_len == 0
            || offsets_len - 1 > i32::MAX as usize
            || offsets_len - 1 > len
            || !valid_buffer(offsets, offsets_len)
            || (len != 0 && !valid_buffer(bytes, len))
        {
            return ptr::null_mut();
        }
        // SAFETY: Caller supplies valid input ranges. Check structural bounds
        // above and never build a slice from a null pointer, even if empty.
        let offsets = unsafe { slice::from_raw_parts(offsets, offsets_len) };
        let bytes = if len == 0 {
            &[]
        } else {
            // SAFETY: Non-null input with checked length, borrowed for this call.
            unsafe { slice::from_raw_parts(bytes, len) }
        };
        personal::Index::create(bytes, offsets).map_or(ptr::null_mut(), |index| {
            Box::into_raw(Box::new(index)).cast()
        })
    })
    .unwrap_or(ptr::null_mut())
}

/// # Safety
/// `handle` must be null or an unreleased index from `aime_personal_create`.
/// Every concurrent lookup must have returned before releasing the index.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn aime_personal_free(handle: *mut c_void) {
    let _ = catch_unwind(|| {
        let index = handle.cast::<personal::Index>();
        if valid_buffer(index, 1) {
            // SAFETY: The caller returns the sole owning pointer from create.
            drop(unsafe { Box::from_raw(index) });
        }
    });
}

/// # Safety
/// `handle` must be a live personal index. The query must be readable for
/// `len` bytes. If capacity is nonzero, `out` must point to a separate
/// writable allocation holding at least that many u32s. No pointers escape.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn aime_personal_lookup(
    handle: *const c_void,
    code: *const u8,
    len: usize,
    mode: u8,
    out: *mut u32,
    capacity: usize,
) -> i32 {
    catch_unwind(|| {
        let index = handle.cast::<personal::Index>();
        if !valid_buffer(index, 1)
            || mode > 2
            || len == 0
            || len > u32::MAX as usize
            || !valid_buffer(code, len)
            || (capacity != 0 && !valid_buffer(out, capacity))
        {
            return INVALID;
        }
        // SAFETY: The caller keeps the index and query live throughout lookup.
        let (index, key) = unsafe { (&*index, slice::from_raw_parts(code, len)) };
        if std::str::from_utf8(key).is_err() {
            return INVALID;
        }
        let result = index.lookup(key, mode);
        if result.count > 0 && result.count <= capacity {
            let mut offset = 0;
            for group in result.groups() {
                // SAFETY: Disjoint source and destination. The sum of group
                // lengths is result.count, which fits entirely in the buffer.
                unsafe { ptr::copy_nonoverlapping(group.as_ptr(), out.add(offset), group.len()) };
                offset += group.len();
            }
        }
        // Groups are disjoint and the input count was bounded by INT32_MAX.
        result.count as i32
    })
    .unwrap_or(INTERNAL)
}

/// # Safety
/// The caller keeps the storage readable and unchanged for the returned
/// borrow. A zero-length input may be null.
unsafe fn borrowed<'a, T>(data: *const T, len: usize) -> Option<&'a [T]> {
    if len == 0 {
        return Some(&[]);
    }
    if !valid_buffer(data, len) {
        return None;
    }
    // SAFETY: Caller provides accessible storage; alignment and length checked above.
    Some(unsafe { slice::from_raw_parts(data, len) })
}

/// # Safety
/// All nonempty input arrays must be readable throughout the call. The number
/// of counts is offsets_len - 1; the last two arrays each have syllable_count
/// entries. Release the owned result once using `aime_abbr_free`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn aime_abbr_create(
    bytes: *const u8,
    len: usize,
    offsets: *const u32,
    offsets_len: usize,
    counts: *const u8,
    syllables: *const u32,
    keys: *const u32,
    syllable_count: usize,
) -> *mut c_void {
    catch_unwind(|| {
        let n = offsets_len.checked_sub(1)?;
        if n > i32::MAX as usize || len > u32::MAX as usize || syllable_count > u32::MAX as usize {
            return None;
        }
        // SAFETY: The caller provides live arrays. Construction retains no borrows.
        let index = unsafe {
            abbr::Index::create(
                borrowed(bytes, len)?,
                borrowed(offsets, offsets_len)?,
                borrowed(counts, n)?,
                borrowed(syllables, syllable_count)?,
                borrowed(keys, syllable_count)?,
            )
        }?;
        Some(Box::into_raw(Box::new(index)).cast())
    })
    .ok()
    .flatten()
    .unwrap_or(ptr::null_mut())
}

/// # Safety
/// `handle` must be null or the unique owner from `aime_abbr_create`. All
/// concurrent queries must have finished before releasing the index.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn aime_abbr_free(handle: *mut c_void) {
    let _ = catch_unwind(|| {
        let index = handle.cast::<abbr::Index>();
        if valid_buffer(index, 1) {
            // SAFETY: The caller returns the original owning pointer exactly once.
            drop(unsafe { Box::from_raw(index) });
        }
    });
}

/// # Safety
/// Keep the index and both input slices live for this call. The two disjoint
/// outputs must be writable for one start and capacity IDs and must not overlap
/// input storage. No caller-owned pointers are retained.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn aime_abbr_lookup(
    handle: *const c_void,
    input: *const u8,
    len: usize,
    starts: *const u32,
    starts_len: usize,
    matched_start: *mut u32,
    out: *mut u32,
    capacity: usize,
    all: u8,
) -> i32 {
    catch_unwind(|| {
        let index = handle.cast::<abbr::Index>();
        if !valid_buffer(index, 1)
            || len == 0
            || len > u32::MAX as usize
            || !valid_buffer(input, len)
            || starts_len > len
            || !valid_buffer(matched_start, 1)
            || (capacity != 0 && !valid_buffer(out, capacity))
            || all > 1
        {
            return INVALID;
        }
        // SAFETY: Caller keeps the index and arrays readable during lookup.
        let Some(starts) = (unsafe { borrowed(starts, starts_len) }) else {
            return INVALID;
        };
        let (index, input) = unsafe { (&*index, slice::from_raw_parts(input, len)) };
        if starts.last().is_some_and(|&last| last as usize >= len)
            || starts.windows(2).any(|pair| pair[0] >= pair[1])
            || !input.iter().all(|c| c.is_ascii_lowercase() || *c == b';')
        {
            return INVALID;
        }
        let result = index.lookup(input, starts, capacity, all == 1);
        if result.count != 0 {
            if result.count <= capacity {
                let mut offset = 0;
                for group in result.groups() {
                    // SAFETY: The groups total result.count initialized IDs,
                    // and the caller guarantees a separate writable destination.
                    unsafe {
                        ptr::copy_nonoverlapping(group.as_ptr(), out.add(offset), group.len())
                    };
                    offset += group.len();
                }
            }
            // SAFETY: A non-null aligned output for one start was checked above.
            unsafe { matched_start.write(result.start) };
        }
        result.count as i32
    })
    .unwrap_or(INTERNAL)
}
