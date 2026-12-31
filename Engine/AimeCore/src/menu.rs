//! Merge by text while retaining the winning row's original host action.
use super::{INTERNAL, INVALID, TOO_SMALL, borrowed, valid_buffer};
use std::{borrow::Cow, collections::HashSet, ffi::c_void, panic::catch_unwind, ptr, str};
use unicode_normalization::{UnicodeNormalization, is_nfc};
use unicode_segmentation::UnicodeSegmentation;

#[cfg(test)]
#[path = "menu_tests.rs"]
mod tests;

const IMPORTED_ENGLISH: u32 = 1;
const COMPLETE_FIRST: u32 = 2;
const NO_LOCAL_WORD: u32 = 4;

#[repr(C)]
#[derive(Clone, Copy)]
pub struct AimeMenuLayout {
    pub imported_prefix: usize,
    pub base_end: usize,
    pub explicit_end: usize,
    pub mixed_end: usize,
    pub flags: u32,
}

fn merge(words: &[Cow<'_, str>], layout: AimeMenuLayout, limit: usize) -> Vec<u32> {
    let AimeMenuLayout {
        imported_prefix,
        base_end,
        explicit_end,
        mixed_end,
        flags,
    } = layout;
    let raw = words.len() - 1;
    let has_mixed = explicit_end != mixed_end;
    let keep_input = has_mixed || base_end != explicit_end || flags & IMPORTED_ENGLISH != 0;
    let pin = imported_prefix < base_end
        && (flags & COMPLETE_FIRST != 0
            || (!has_mixed && flags & NO_LOCAL_WORD != 0 && words[imported_prefix] == words[raw]));
    let mut seen = HashSet::with_capacity(limit.min(words.len()));
    let mut order = Vec::with_capacity(limit.min(words.len()));
    // An explicit import wins even over the same text in the base prefix.
    // Keep one mixed alternative near a complete Chinese match. Its suffix
    // variants and partial selections must not crowd out the rest of the menu.
    let early_end = if pin && has_mixed {
        explicit_end + 1
    } else {
        mixed_end
    };
    let sources = (base_end..explicit_end)
        .chain(0..imported_prefix)
        .chain(pin.then_some(imported_prefix))
        .chain(explicit_end..early_end)
        .chain(mixed_end..raw)
        .chain(imported_prefix + usize::from(pin)..base_end)
        .chain(early_end..mixed_end);
    for i in sources {
        if order.len() == limit {
            break;
        }
        if seen.insert(words[i].as_ref()) {
            order.push(i as u32);
        }
    }
    if keep_input && limit > 1 && !seen.contains(words[raw].as_ref()) {
        if order.len() == limit {
            order.pop();
        }
        order.push(raw as u32);
    }
    order
}

unsafe fn unpack<'a>(
    bytes: *const u8,
    len: usize,
    ends: *const u32,
    count: usize,
) -> Option<Vec<Cow<'a, str>>> {
    if count == 0 || count > i32::MAX as usize || len > u32::MAX as usize {
        return None;
    }
    // SAFETY: Caller provides readable input ranges. borrowed checks sizes and alignment.
    let (Some(bytes), Some(ends)) = (unsafe { (borrowed(bytes, len), borrowed(ends, count)) })
    else {
        return None;
    };
    let Ok(text) = str::from_utf8(bytes) else {
        return None;
    };
    if ends.last() != Some(&(len as u32)) {
        return None;
    }
    let mut words = Vec::with_capacity(count);
    let mut start = 0;
    for &end in ends {
        let word = text.get(start..end as usize)?;
        // Swift String equality is canonical. Keep the original action and
        // display bytes in Swift; only the deduplication key uses NFC.
        words.push(if word.is_ascii() || is_nfc(word) {
            Cow::Borrowed(word)
        } else {
            Cow::Owned(word.nfc().collect())
        });
        start = end as usize;
    }
    Some(words)
}

/// # Safety
/// Nonempty input arrays must remain readable for the call. The output and
/// length slots must be writable and disjoint from all other buffers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn aime_menu_merge(
    bytes: *const u8,
    len: usize,
    ends: *const u32,
    count: usize,
    layout: AimeMenuLayout,
    limit: usize,
    out: *mut u32,
    capacity: usize,
    max_length: *mut usize,
) -> i32 {
    catch_unwind(|| {
        if layout.imported_prefix > layout.base_end
            || layout.base_end > layout.explicit_end
            || layout.explicit_end > layout.mixed_end
            || layout.mixed_end >= count
            || layout.flags & !(IMPORTED_ENGLISH | COMPLETE_FIRST | NO_LOCAL_WORD) != 0
            || (capacity != 0 && !valid_buffer(out, capacity))
            || !valid_buffer(max_length, 1)
        {
            return INVALID;
        }
        // SAFETY: Caller provides readable input ranges.
        let Some(words) = (unsafe { unpack(bytes, len, ends, count) }) else {
            return INVALID;
        };
        let order = merge(&words, layout, limit);
        if order.len() > capacity {
            return TOO_SMALL;
        }
        let raw = count - 1;
        let longest = order
            .iter()
            .map(|&i| &words[i as usize])
            .filter(|w| **w != words[raw])
            .map(|w| w.graphemes(true).count())
            .max()
            .unwrap_or(0);
        // SAFETY: Validated output lengths. Empty arrays may have null storage.
        unsafe {
            if !order.is_empty() {
                ptr::copy_nonoverlapping(order.as_ptr(), out, order.len());
            }
            max_length.write(longest);
        }
        order.len() as i32
    })
    .unwrap_or(INTERNAL)
}

fn emoji_order(
    words: &[Cow<'_, str>],
    base: usize,
    owners: &[u32],
    limit: usize,
    mut covered: impl FnMut(usize) -> bool,
) -> Vec<u32> {
    // All original rows reserve their text, even those beyond the visible page.
    let mut seen: HashSet<&str> = words[..base].iter().map(|s| s.as_ref()).collect();
    let mut order = Vec::with_capacity(limit.min(words.len()));
    let mut next = 0;
    for i in 0..base {
        if order.len() == limit {
            break;
        }
        order.push(i as u32);
        if order.len() == limit {
            break;
        }
        let start = next;
        while next < owners.len() && owners[next] as usize == i {
            next += 1;
        }
        // Never ask Rime to preview a truncated row, or one without emoji.
        if start == next || !covered(i) {
            continue;
        }
        for j in start..next {
            if seen.insert(words[base + j].as_ref()) {
                order.push((base + j) as u32);
                if order.len() == limit {
                    break;
                }
            }
        }
    }
    if !order.is_empty() {
        let raw = words.last().unwrap();
        if let Some(source) = words[..base].iter().position(|w| w == raw) {
            // The first original occurrence determines the action.
            if !order.contains(&(source as u32)) {
                *order.last_mut().unwrap() = !(source as u32);
            }
        }
    }
    order
}

/// # Safety
/// The caller provides readable row bytes and ends, plus one owner per
/// extra for mode 2. The synchronous callback must accept context and a
/// base index, without modifying these buffers. The output must be disjoint.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn aime_menu_expand(
    bytes: *const u8,
    len: usize,
    ends: *const u32,
    count: usize,
    base: usize,
    limit: usize,
    mode: u32,
    owners: *const u32,
    coverage: Option<unsafe extern "C" fn(*mut c_void, usize) -> u8>,
    context: *mut c_void,
    out: *mut i32,
    capacity: usize,
) -> i32 {
    catch_unwind(|| {
        if base >= count || mode > 2 || (capacity != 0 && !valid_buffer(out, capacity)) {
            return INVALID;
        }
        // SAFETY: Caller provides readable input ranges.
        let Some(words) = (unsafe { unpack(bytes, len, ends, count) }) else {
            return INVALID;
        };
        let order = if mode == 2 {
            let Some(coverage) = coverage else {
                return INVALID;
            };
            // SAFETY: One index for each extra between base and raw.
            let Some(owners) = (unsafe { borrowed(owners, count - base - 1) }) else {
                return INVALID;
            };
            if !owners.is_sorted() || owners.last().is_some_and(|&i| i as usize >= base) {
                return INVALID;
            }
            // SAFETY: The host keeps context valid until the call returns.
            emoji_order(&words, base, owners, limit, |i| unsafe {
                coverage(context, i) == 1
            })
        } else {
            // Expansion words occupy the same slot as domain terms, with
            // only the short date/time aliases preserving the first base row.
            merge(
                &words,
                AimeMenuLayout {
                    imported_prefix: 0,
                    base_end: base,
                    explicit_end: base,
                    mixed_end: base,
                    flags: if mode == 1 { COMPLETE_FIRST } else { 0 },
                },
                limit,
            )
        };
        if order.len() > capacity {
            return TOO_SMALL;
        }
        if !order.is_empty() {
            // SAFETY: Checked capacity. The complemented source is negative in C.
            unsafe {
                ptr::copy_nonoverlapping(order.as_ptr(), out.cast::<u32>(), order.len());
            }
        }
        order.len() as i32
    })
    .unwrap_or(INTERNAL)
}
