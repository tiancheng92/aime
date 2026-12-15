//! Swift resolves the scheme's standard, swapped and prefix entries once.
//! Decode only the slots touched by a query, in raw keystroke order.

use super::{INTERNAL, INVALID, TOO_SMALL, valid_buffer};
use std::panic::{UnwindSafe, catch_unwind};
use std::{ptr, slice};

#[cfg(test)]
#[path = "shuangpin_tests.rs"]
mod tests;

const MISS: i32 = -4;
const MAX_READING: usize = 6;
// A partial consumes one key and either a separator or the end of the input.
// Each unit can expand to six bytes. The joined length must fit the signed ABI result.
const MAX_KEYS: usize = (i32::MAX as usize / MAX_READING) * 2;
const INLINE_UNITS: usize = 96;
const COLUMNS: usize = 28;
const SINGLE: usize = 27;
const SLOTS: usize = 27 * COLUMNS;
const PARTIAL: u8 = 3;

#[repr(C)]
#[derive(Clone, Copy, Debug, Default, Eq, PartialEq)]
pub struct AimeShuangpinUnit {
    pub start: u32,
    pub slot: u16,
    pub kind: u8,
}

const _: () = assert!(size_of::<AimeShuangpinUnit>() == 8 && align_of::<AimeShuangpinUnit>() == 4);

fn key(b: u8) -> usize {
    if b == b';' {
        26
    } else {
        usize::from(b.to_ascii_lowercase() - b'a')
    }
}

struct Decoder<'a> {
    table: &'a [u64],
    input: &'a [u8],
}

impl<'a> Decoder<'a> {
    /// # Safety
    /// The caller keeps the table and input readable and unchanged for 'a.
    unsafe fn new(table: *const u64, input: *const u8, len: usize) -> Result<Self, i32> {
        if !(1..=MAX_KEYS).contains(&len)
            || !valid_buffer(table, SLOTS)
            || !valid_buffer(input, len)
        {
            return Err(INVALID);
        }
        // SAFETY: The caller provides both allocations. Bounds checked above.
        let (table, input) = unsafe {
            (
                slice::from_raw_parts(table, SLOTS),
                slice::from_raw_parts(input, len),
            )
        };
        // Reject invalid text even when an earlier pair has no reading.
        if !input
            .iter()
            .all(|b| b.is_ascii_alphabetic() || matches!(b, b';' | b'\''))
        {
            return Err(INVALID);
        }
        Ok(Self { table, input })
    }

    fn visit(&self, mut emit: impl FnMut(AimeShuangpinUnit, &[u8])) -> Result<(), i32> {
        let mut i = 0;
        while i < self.input.len() {
            if self.input[i] == b'\'' {
                i += 1;
                continue;
            }
            let second = match self.input.get(i + 1) {
                None | Some(b'\'') => SINGLE,
                Some(&b) => key(b),
            };
            let slot = key(self.input[i]) * COLUMNS + second;
            let word = self.table[slot];
            if word == 0 {
                return Err(MISS);
            }
            let cell = word.to_le_bytes();
            let n = usize::from(cell[6]);
            let kind = cell[7];
            let valid_kind = if second == SINGLE {
                kind == PARTIAL
            } else {
                matches!(kind, 1 | 2) && n != 0
            };
            if !valid_kind
                || n > MAX_READING
                || !cell[..n].iter().all(u8::is_ascii_alphabetic)
                || cell[n..MAX_READING].iter().any(|&b| b != 0)
            {
                return Err(INVALID);
            }
            emit(
                AimeShuangpinUnit {
                    slot: slot as u16,
                    start: i as u32,
                    kind,
                },
                &cell[..n],
            );
            i += if second == SINGLE { 1 } else { 2 };
        }
        Ok(())
    }

    fn units<'b>(
        &self,
        staging: &'b mut [AimeShuangpinUnit],
    ) -> Result<&'b [AimeShuangpinUnit], i32> {
        let mut count = 0;
        self.visit(|unit, _| {
            staging[count] = unit;
            count += 1;
        })?;
        Ok(&staging[..count])
    }
}

// Keep ordinary typing on the stack. Validate long compositions into a growable
// buffer before publishing any output, with the same behavior on late errors.
fn staging<'a, T: Copy + Default>(
    inline: &'a mut [T],
    heap: &'a mut Vec<T>,
    required: usize,
) -> Result<&'a mut [T], i32> {
    if required <= inline.len() {
        return Ok(inline);
    }
    heap.try_reserve_exact(required).map_err(|_| INTERNAL)?;
    heap.resize(required, T::default());
    Ok(heap)
}

fn guarded(f: impl FnOnce() -> Result<usize, i32> + UnwindSafe) -> i32 {
    match catch_unwind(f) {
        Ok(Ok(count)) => count as i32,
        Ok(Err(status)) => status,
        Err(_) => INTERNAL,
    }
}

/// # Safety
/// `table` and `input` must remain readable for 756 words and `len` bytes.
/// For nonzero capacity, `out` must hold that many writable, disjoint units.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn aime_shuangpin_decode_units(
    table: *const u64,
    input: *const u8,
    len: usize,
    out: *mut AimeShuangpinUnit,
    capacity: usize,
) -> i32 {
    guarded(|| {
        if capacity != 0 && !valid_buffer(out, capacity) {
            return Err(INVALID);
        }
        // SAFETY: The caller keeps both inputs live throughout decoding.
        let decoder = unsafe { Decoder::new(table, input, len)? };
        let mut inline = [AimeShuangpinUnit::default(); INLINE_UNITS];
        let mut heap = Vec::new();
        let units = decoder.units(staging(&mut inline, &mut heap, len.div_ceil(2))?)?;
        if units.len() > capacity {
            return Err(TOO_SMALL);
        }
        if !units.is_empty() {
            // SAFETY: The caller supplies a disjoint destination, checked above.
            unsafe { ptr::copy_nonoverlapping(units.as_ptr(), out, units.len()) };
        }
        Ok(units.len())
    })
}

/// # Safety
/// `table` and `input` must remain readable for 756 words and `len` bytes.
/// For nonzero capacity, `out` must hold that many writable, disjoint bytes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn aime_shuangpin_pinyin(
    table: *const u64,
    input: *const u8,
    len: usize,
    complete_only: u8,
    out: *mut u8,
    capacity: usize,
) -> i32 {
    guarded(|| {
        if capacity != 0 && !valid_buffer(out, capacity) {
            return Err(INVALID);
        }
        // SAFETY: The caller keeps both inputs live throughout decoding.
        let decoder = unsafe { Decoder::new(table, input, len)? };
        let mut inline = [0; INLINE_UNITS * MAX_READING];
        let mut heap = Vec::new();
        let staging = staging(&mut inline, &mut heap, len.div_ceil(2) * MAX_READING)?;
        let mut end = 0;
        let mut partial = false;
        decoder.visit(|unit, reading| {
            partial |= unit.kind == PARTIAL;
            staging[end..end + reading.len()].copy_from_slice(reading);
            end += reading.len();
        })?;
        if complete_only != 0 && partial {
            return Err(MISS);
        }
        if end > capacity {
            return Err(TOO_SMALL);
        }
        if end > 0 {
            // SAFETY: The caller supplies a disjoint destination, checked above.
            unsafe { ptr::copy_nonoverlapping(staging.as_ptr(), out, end) };
        }
        Ok(end)
    })
}

/// # Safety
/// `table` and `input` must remain readable for 756 words and `len` bytes.
/// `rest` must be readable for `rest_len` bytes and may be null when empty.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn aime_shuangpin_suffix(
    table: *const u64,
    input: *const u8,
    len: usize,
    rest: *const u8,
    rest_len: usize,
) -> i32 {
    guarded(|| {
        if rest_len > i32::MAX as usize || (rest_len != 0 && !valid_buffer(rest, rest_len)) {
            return Err(INVALID);
        }
        // SAFETY: The caller keeps both inputs live throughout decoding.
        let decoder = unsafe { Decoder::new(table, input, len)? };
        let mut inline = [AimeShuangpinUnit::default(); INLINE_UNITS];
        let mut heap = Vec::new();
        let units = decoder.units(staging(&mut inline, &mut heap, len.div_ceil(2))?)?;
        if rest_len == 0 {
            return Ok(len);
        }
        // SAFETY: Nonempty suffix and checked length backed by the caller.
        let mut remaining = unsafe { slice::from_raw_parts(rest, rest_len) };
        // Walk whole syllables backwards. An empty partial must be
        // included when trailing, but never extend an already matched suffix.
        for unit in units.iter().rev() {
            let cell = decoder.table[usize::from(unit.slot)].to_le_bytes();
            let reading = &cell[..usize::from(cell[6])];
            remaining = remaining.strip_suffix(reading).ok_or(MISS)?;
            if remaining.is_empty() {
                return Ok(unit.start as usize);
            }
        }
        Err(MISS)
    })
}
