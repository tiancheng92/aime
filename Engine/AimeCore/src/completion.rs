//! Preserve the original Swift array indices. Only merge treats "--flag"
//! and "--flag=" as the same value. Filtering and insertion use raw bytes.

use super::{
    INTERNAL, INVALID, TOO_SMALL, borrowed,
    terminal::{AimeTerminalItem, text},
    valid_buffer,
};
use std::collections::{HashMap, HashSet, hash_map::Entry};
use std::{mem::MaybeUninit, panic::catch_unwind, slice};

#[cfg(test)]
#[path = "completion_tests.rs"]
mod tests;

const MAX_STATIC: usize = 16_384;
const MAX_DYNAMIC: usize = 64;
const MAX_LOCAL: usize = 512;
const REJECT: i32 = -5;
const HEADER: usize = 20;
const MAGIC: u32 = 0x3131_5441;

/// # Safety
/// A nonempty destination must be writable for capacity elements, and disjoint
/// from the input buffers for the returned lifetime.
unsafe fn output<'a>(out: *mut u32, capacity: usize) -> Option<&'a mut [MaybeUninit<u32>]> {
    if capacity == 0 {
        return Some(&mut []);
    }
    if !valid_buffer(out, capacity) {
        return None;
    }
    // SAFETY: Caller provides writable slots. No initial values are required.
    Some(unsafe { slice::from_raw_parts_mut(out.cast(), capacity) })
}

#[inline]
fn merge_key(value: &[u8]) -> &[u8] {
    if value.starts_with(b"--") && value.ends_with(b"=") {
        &value[..value.len() - 1]
    } else {
        value
    }
}

// One bit per original dynamic index. For long catalogs only hash the small
// dynamic side; existing static keys remove bits without growing the map.
fn additions(bytes: &[u8], ends: &[u32], base: usize, options_only: bool) -> u64 {
    let key = |i: usize| {
        let start = if i == 0 { 0 } else { ends[i - 1] as usize };
        merge_key(&bytes[start..ends[i] as usize])
    };
    let mut selected = 0u64;
    let dynamic = ends.len() - base;
    if dynamic <= 4 || ends.len() <= 16 {
        for i in base..ends.len() {
            let k = key(i);
            if (!options_only || k.starts_with(b"-")) && !(0..i).any(|j| key(j) == k) {
                selected |= 1 << (i - base);
            }
        }
    } else {
        let mut first = HashMap::with_capacity(dynamic);
        for i in base..ends.len() {
            let k = key(i);
            if options_only && !k.starts_with(b"-") {
                continue;
            }
            if let Entry::Vacant(slot) = first.entry(k) {
                let bit = 1u64 << (i - base);
                slot.insert(bit);
                selected |= bit;
            }
        }
        for i in 0..base {
            if selected == 0 {
                break;
            }
            if let Some(&bit) = first.get(key(i)) {
                selected &= !bit;
            }
        }
    }
    selected
}

/// # Safety
/// Caller supplies len readable bytes and count cumulative ends. The output
/// has capacity disjoint writable u32s. Zero-length ranges may be null.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn aime_completion_merge(
    bytes: *const u8,
    len: usize,
    ends: *const u32,
    count: usize,
    base: usize,
    mode: u32,
    out: *mut u32,
    capacity: usize,
) -> i32 {
    catch_unwind(|| {
        if len > u32::MAX as usize
            || base > MAX_STATIC
            || count < base
            || count - base > MAX_STATIC
            || mode > 2
        {
            return INVALID;
        }
        // SAFETY: Sizes checked above; caller supplies three disjoint ranges.
        let (Some(bytes), Some(ends), Some(out)) = (unsafe {
            (
                borrowed(bytes, len),
                borrowed(ends, count),
                output(out, capacity),
            )
        }) else {
            return INVALID;
        };
        if ends.last().copied().unwrap_or(0) as usize != len || !ends.is_sorted() {
            return INVALID;
        }
        if mode == 2 || count - base > MAX_DYNAMIC || !bytes.is_ascii() {
            // Canonical equality must preserve the first input spelling. Mode
            // 2 is a union of local and static rows, not ZLE flag expansion.
            let mut seen = HashSet::with_capacity(count);
            let mut written = 0;
            let mut start = 0;
            for (i, &end) in ends.iter().enumerate() {
                let value = &bytes[start..end as usize];
                start = end as usize;
                if i >= base && mode == 1 && !text::starts_dash(value) {
                    continue;
                }
                let Some(key) = (if mode == 2 {
                    text::key(value)
                } else {
                    option_key(value)
                }) else {
                    return INVALID;
                };
                if seen.insert(key) && i >= base {
                    let Some(dst) = out.get_mut(written) else {
                        return TOO_SMALL;
                    };
                    dst.write((i - base + 1) as u32);
                    written += 1;
                }
            }
            return written as i32;
        }
        let mut selected = additions(bytes, ends, base, mode == 1);
        let total = selected.count_ones() as usize;
        if total > out.len() {
            return TOO_SMALL;
        }
        for dst in &mut out[..total] {
            dst.write(selected.trailing_zeros() + 1);
            selected &= selected - 1;
        }
        total as i32
    })
    .unwrap_or(INTERNAL)
}

// Return the whole continuation, including the visible tail and any catalog
// separator. Dropping '=' or '/' affects only the suffix comparison.
#[inline]
fn continuation(value: &[u8], prefix: &[u8], tail: &[u8]) -> Option<usize> {
    let typed = prefix.len().checked_add(tail.len())?;
    if value.len() <= typed || !value.starts_with(prefix) {
        return None;
    }
    if !tail.is_empty() {
        let separator =
            (text::starts_dash(value) && value.ends_with(b"=") && !tail.ends_with(b"="))
                || (value.ends_with(b"/") && !tail.ends_with(b"/"));
        let name = &value[..value.len() - usize::from(separator)];
        if name.len() <= typed || !name.ends_with(tail) {
            return None;
        }
    }
    Some(value.len() - prefix.len())
}

/// Keep the first visible spelling and its original one-based index.
/// Directory separators participate in filtering and duplicate detection.
///
/// The 64-entry cap applies after prefix, tail and safety checks.
///
/// # Safety
/// Caller keeps all byte ranges and count cumulative offsets readable. Output
/// is disjoint, writable for capacity u32s. Empty ranges may be null.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn aime_completion_local(
    bytes: *const u8,
    len: usize,
    ends: *const u32,
    count: usize,
    prefix: *const u8,
    prefix_len: usize,
    tail: *const u8,
    tail_len: usize,
    flags: u32,
    out: *mut u32,
    capacity: usize,
) -> i32 {
    catch_unwind(|| {
        if len > u32::MAX as usize || !(1..=MAX_LOCAL).contains(&count) || flags > 3 {
            return INVALID;
        }
        // SAFETY: The caller retains all arrays. Helpers check pointer bounds.
        let (Some(bytes), Some(ends), Some(prefix), Some(tail), Some(out)) = (unsafe {
            (
                borrowed(bytes, len),
                borrowed(ends, count),
                borrowed(prefix, prefix_len),
                borrowed(tail, tail_len),
                output(out, capacity),
            )
        }) else {
            return INVALID;
        };
        if ends.last().copied() != Some(len as u32) || !ends.is_sorted() {
            return INVALID;
        }
        let directories = flags & 2 != 0;
        let directory_tail = tail.strip_suffix(b"/").unwrap_or(tail);
        let mut seen = None;
        let mut written = 0;
        let mut start = 0;
        for (index, &end) in ends.iter().enumerate() {
            let name = &bytes[start..end as usize];
            start = end as usize;
            if !(1..=255).contains(&name.len()) {
                continue;
            }
            // Directories are displayed with a final slash. Compare and
            // deduplicate without that common byte, keeping the caller's
            // spelling. An empty tail allows the slash alone to complete.
            let key = if directories {
                let stem = name.strip_suffix(b"/").unwrap_or(name);
                let Some(rest) = stem.strip_prefix(prefix) else {
                    continue;
                };
                if !tail.is_empty()
                    && (rest.len() <= directory_tail.len() || !rest.ends_with(directory_tail))
                {
                    continue;
                }
                stem
            } else {
                if continuation(name, prefix, tail).is_none() {
                    continue;
                }
                name
            };
            // Only matching names need Unicode and shell safety checks.
            if (flags & 1 == 0 && text::starts_dash(name))
                || name.contains(&b'=')
                || !text::safe(name, false)
            {
                continue;
            }
            let Some(key) = text::key(key) else {
                return INVALID;
            };
            let seen = seen.get_or_insert_with(|| HashSet::with_capacity(count.min(MAX_DYNAMIC)));
            if !seen.insert(key) {
                continue;
            }
            let Some(dst) = out.get_mut(written) else {
                return TOO_SMALL;
            };
            dst.write(index as u32 + 1);
            written += 1;
            if written == MAX_DYNAMIC {
                break;
            }
        }
        written as i32
    })
    .unwrap_or(INTERNAL)
}

#[inline]
fn packed_string(data: &[u8], offset: u32) -> Option<&[u8]> {
    if (offset as usize) < HEADER || offset & 3 != 0 {
        return None;
    }
    let (n, bytes) = data.get(offset as usize..)?.split_first_chunk::<4>()?;
    bytes.get(..u32::from_le_bytes(*n) as usize)
}

/// # Safety
/// The caller keeps both arrays readable and unchanged for the borrow.
unsafe fn packed_inputs<'a>(
    data: *const u8,
    len: usize,
    items: *const AimeTerminalItem,
    count: usize,
) -> Option<(&'a [u8], &'a [AimeTerminalItem])> {
    if !(HEADER..=u32::MAX as usize).contains(&len) || count > MAX_STATIC {
        return None;
    }
    // SAFETY: Caller provides live allocations. Both pointers are checked.
    let (data, items) = unsafe { (borrowed(data, len)?, borrowed(items, count)?) };
    if data[..4] != MAGIC.to_le_bytes() || data[4..8] != (len as u32).to_le_bytes() {
        return None;
    }
    Some((data, items))
}

/// Match by original value only. Swift verifies the selected item's detail.
///
/// # Safety
/// The catalog, count items and requested value remain readable throughout
/// the call. Zero-length arrays may be null.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn aime_completion_find(
    data: *const u8,
    len: usize,
    items: *const AimeTerminalItem,
    count: usize,
    value: *const u8,
    value_len: usize,
) -> i32 {
    catch_unwind(|| {
        // SAFETY: All arrays are retained by Swift and checked before use.
        let (Some((data, items)), Some(value)) = (unsafe {
            (
                packed_inputs(data, len, items, count),
                borrowed(value, value_len),
            )
        }) else {
            return INVALID;
        };
        for (index, item) in items.iter().enumerate() {
            let Some(candidate) = packed_string(data, item.value) else {
                return INVALID;
            };
            if text::equal(candidate, value) {
                return index as i32 + 1;
            }
        }
        REJECT
    })
    .unwrap_or(INTERNAL)
}

// Local entries have priority. The visitor removes collisions with those
// entries and records which dynamic words are already represented.
fn filtered<'a>(
    data: &'a [u8],
    items: &[AimeTerminalItem],
    prefix: &[u8],
    tail: &[u8],
    out: &mut [MaybeUninit<u32>],
    mut include: impl FnMut(&'a [u8], usize) -> Result<bool, i32>,
) -> Result<usize, i32> {
    // String equality is interned by the Swift packer. Build a hash set
    // only if the number of distinct matches outgrows the inline buffer.
    let mut small = [0u32; 32];
    let mut large = None;
    let mut unique = 0;
    let mut written = 0;
    for (i, item) in items.iter().enumerate() {
        let Some(value) = packed_string(data, item.value) else {
            return Err(INVALID);
        };
        if continuation(value, prefix, tail).is_none() {
            continue;
        }
        if unique < small.len() {
            if small[..unique].contains(&item.value) {
                continue;
            }
            small[unique] = item.value;
        } else {
            let seen = large.get_or_insert_with(|| {
                let mut set = HashSet::with_capacity(items.len());
                set.extend(small);
                set
            });
            if !seen.insert(item.value) {
                continue;
            }
        }
        if packed_string(data, item.detail).is_none() {
            return Err(INVALID);
        }
        unique += 1;
        if !include(value, written)? {
            continue;
        }
        let Some(dst) = out.get_mut(written) else {
            return Err(TOO_SMALL);
        };
        dst.write(i as u32 + 1);
        written += 1;
    }
    Ok(written)
}

#[repr(C)]
pub struct AimeCompletionValues {
    bytes: *const u8,
    len: usize,
    ends: *const u32,
    local_count: usize,
    argument_count: usize,
    options_only: u32,
}

// ZLE's --option and the catalog's --option= identify the same flag.
// A combining mark on either dash changes the grapheme.
fn option_key(value: &[u8]) -> Option<std::borrow::Cow<'_, [u8]>> {
    text::key(
        if text::starts_dash(value.strip_prefix(b"-").unwrap_or_default()) {
            merge_key(value)
        } else {
            value
        },
    )
}

/// Merge at the filter site. Keep only the small dynamic side in a hash
/// table, with a bit for each argument in the original, unfiltered ARGS.
///
/// # Safety
/// All inputs must remain readable through the call, including the nested
/// buffers described by values. Output must be disjoint and writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn aime_completion_menu(
    data: *const u8,
    len: usize,
    items: *const AimeTerminalItem,
    count: usize,
    prefix: *const u8,
    prefix_len: usize,
    tail: *const u8,
    tail_len: usize,
    values: *const AimeCompletionValues,
    out: *mut u32,
    capacity: usize,
) -> i32 {
    catch_unwind(|| {
        if !valid_buffer(values, 1) {
            return INVALID;
        }
        // SAFETY: the caller retains the descriptor and all its buffers.
        let v = unsafe { &*values };
        if v.local_count > MAX_DYNAMIC
            || v.argument_count > MAX_DYNAMIC
            || v.options_only > 1
            || v.len > 1 << 20
        {
            return INVALID;
        }
        // SAFETY: All ranges are borrowed for this call only. Invalid
        // pointers, capacities and bounds are checked by these helpers.
        let (Some((data, items)), Some(prefix), Some(tail), Some(bytes), Some(ends), Some(out)) =
            (unsafe {
                (
                    packed_inputs(data, len, items, count),
                    borrowed(prefix, prefix_len),
                    borrowed(tail, tail_len),
                    borrowed(v.bytes, v.len),
                    borrowed(v.ends, v.local_count + v.argument_count),
                    output(out, capacity),
                )
            })
        else {
            return INVALID;
        };
        if ends.last().copied().unwrap_or(0) as usize != v.len || !ends.is_sorted() {
            return INVALID;
        }
        let field = |i: usize| {
            let start = if i == 0 { 0 } else { ends[i - 1] as usize };
            &bytes[start..ends[i] as usize]
        };
        let mut local = HashSet::with_capacity(v.local_count);
        let mut args = HashMap::with_capacity(v.argument_count);
        let mut keep = 0u64;
        for i in 0..v.argument_count {
            let value = field(v.local_count + i);
            if v.options_only != 0 && !text::starts_dash(value) {
                continue;
            }
            let Some(key) = option_key(value) else {
                return INVALID;
            };
            if let Entry::Vacant(slot) = args.entry(key) {
                let bit = 1u64 << i;
                slot.insert(bit);
                keep |= bit;
            }
        }
        for i in 0..v.local_count {
            let value = field(i);
            let Some(key) = text::key(value) else {
                return INVALID;
            };
            local.insert(key);
            if keep != 0 {
                let Some(key) = option_key(value) else {
                    return INVALID;
                };
                if let Some(&bit) = args.get(&key) {
                    keep &= !bit;
                }
            }
        }
        let mut packed_bytes = v.len;
        let mut written = match filtered(data, items, prefix, tail, out, |value, n| {
            if !local.is_empty() && local.contains(&text::key(value).ok_or(INVALID)?) {
                return Ok(false);
            }
            if v.argument_count != 0 && v.local_count + n >= MAX_STATIC {
                return Err(INVALID);
            }
            packed_bytes += value.len();
            if packed_bytes > 1 << 20 {
                return Err(INVALID);
            }
            if keep != 0 {
                let key = option_key(value).ok_or(INVALID)?;
                if let Some(&bit) = args.get(&key) {
                    keep &= !bit;
                }
            }
            Ok(true)
        }) {
            Ok(n) => n,
            Err(err) => return err,
        };
        while keep != 0 {
            let Some(dst) = out.get_mut(written) else {
                return TOO_SMALL;
            };
            dst.write(count as u32 + keep.trailing_zeros() + 1);
            written += 1;
            keep &= keep - 1;
        }
        written as i32
    })
    .unwrap_or(INTERNAL)
}

/// # Safety
/// Caller keeps the catalog, count items, prefix and tail readable. The output
/// is writable for capacity indices, disjoint from all input. Discard every
/// partial index if the return value is negative. Empty ranges may be null.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn aime_completion_filter(
    data: *const u8,
    len: usize,
    items: *const AimeTerminalItem,
    count: usize,
    prefix: *const u8,
    prefix_len: usize,
    tail: *const u8,
    tail_len: usize,
    out: *mut u32,
    capacity: usize,
) -> i32 {
    catch_unwind(|| {
        // SAFETY: Caller retains all arrays while borrowed. Helpers check the
        // pointer and byte bounds before constructing slices.
        let (Some((data, items)), Some(prefix), Some(tail), Some(out)) = (unsafe {
            (
                packed_inputs(data, len, items, count),
                borrowed(prefix, prefix_len),
                borrowed(tail, tail_len),
                output(out, capacity),
            )
        }) else {
            return INVALID;
        };
        filtered(data, items, prefix, tail, out, |_, _| Ok(true)).map_or_else(|e| e, |n| n as i32)
    })
    .unwrap_or(INTERNAL)
}

/// # Safety
/// Caller keeps all three byte ranges readable. Zero-length ranges may be
/// null. The caller validates membership and the surrounding edit separately.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn aime_completion_suffix(
    value: *const u8,
    len: usize,
    prefix: *const u8,
    prefix_len: usize,
    tail: *const u8,
    tail_len: usize,
) -> i32 {
    catch_unwind(|| {
        if len > i32::MAX as usize {
            return INVALID;
        }
        // SAFETY: The caller keeps each structurally checked input alive.
        let (Some(value), Some(prefix), Some(tail)) = (unsafe {
            (
                borrowed(value, len),
                borrowed(prefix, prefix_len),
                borrowed(tail, tail_len),
            )
        }) else {
            return INVALID;
        };
        continuation(value, prefix, tail).map_or(REJECT, |n| n as i32)
    })
    .unwrap_or(INTERNAL)
}

/// Match complete value and detail pairs. Dynamic arguments always refer to
/// their original array position even when deduplication kept a catalog row.
///
/// # Safety
/// The input bytes and cumulative end offsets are readable for this call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn aime_completion_argument(
    bytes: *const u8,
    len: usize,
    ends: *const u32,
    count: usize,
) -> i32 {
    catch_unwind(|| {
        if len > u32::MAX as usize
            || !(2..=2 * (MAX_STATIC + MAX_DYNAMIC + 1)).contains(&count)
            || !count.is_multiple_of(2)
        {
            return INVALID;
        }
        // SAFETY: Caller owns both ranges. The lengths and offsets are checked.
        let (Some(bytes), Some(ends)) = (unsafe { (borrowed(bytes, len), borrowed(ends, count)) })
        else {
            return INVALID;
        };
        if ends.last().copied() != Some(len as u32) || !ends.is_sorted() {
            return INVALID;
        }
        let field = |i: usize| {
            let start = if i == 0 { 0 } else { ends[i - 1] as usize };
            &bytes[start..ends[i] as usize]
        };
        for i in (2..count).step_by(2) {
            if text::equal(field(0), field(i)) && text::equal(field(1), field(i + 1)) {
                return (i / 2) as i32;
            }
        }
        REJECT
    })
    .unwrap_or(INTERNAL)
}

/// # Safety
/// Caller keeps both fragments readable. Empty ranges may be null.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn aime_completion_can_insert(
    before: *const u8,
    before_len: usize,
    after: *const u8,
    after_len: usize,
) -> i32 {
    catch_unwind(|| {
        if before_len > 2048 || after_len > 2048 {
            return 0;
        }
        // SAFETY: Both lengths are bounded, and the caller owns both strings.
        let (Some(before), Some(after)) =
            (unsafe { (borrowed(before, before_len), borrowed(after, after_len)) })
        else {
            return INVALID;
        };
        i32::from(
            after.is_empty()
                || (!before.is_empty() && !before.ends_with(b" ") && text::safe(after, false)),
        )
    })
    .unwrap_or(INTERNAL)
}

/// # Safety
/// The caller supplies a readable UTF-8 suffix for this invocation.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn aime_completion_valid_suffix(value: *const u8, len: usize) -> i32 {
    catch_unwind(|| {
        if len > 256 {
            return 0;
        }
        // SAFETY: Caller keeps the bounded byte range live.
        let Some(value) = (unsafe { borrowed(value, len) }) else {
            return INVALID;
        };
        i32::from(text::valid_suffix(value))
    })
    .unwrap_or(INTERNAL)
}
