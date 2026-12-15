//! Zhiyi PQ16 n-gram lookup. Copy the Float16 bit patterns without conversion.

use super::{INTERNAL, INVALID, TOO_SMALL, borrowed, valid_buffer};
use std::{mem::MaybeUninit, panic::catch_unwind, slice};

#[cfg(test)]
#[path = "ngram_tests.rs"]
mod tests;

const NONE: i64 = -7;
const MAX_SEQUENCE: usize = 256;
const WIDTH: usize = 64;
type Block = [u16; 4];
type Row = [MaybeUninit<Block>; 16];
type Codebooks = [[Block; 256]; 16];
const ZERO: Row = [MaybeUninit::new([0; 4]); 16];

#[repr(C)]
pub struct AimeNGramTable {
    pub idmap: *const i32,
    pub codes: *const u8,
    pub codebooks: *const u16,
    pub vocab_size: usize,
    pub rows: usize,
    pub codes_len: usize,
}

struct Table<'a> {
    idmap: &'a [i32],
    codes: &'a [[u8; 16]],
    books: &'a Codebooks,
}

impl<'a> Table<'a> {
    /// # Safety
    /// The caller keeps the descriptor's arrays readable and unchanged for 'a.
    unsafe fn load(raw: &'a AimeNGramTable) -> Option<Self> {
        if !(1..=u32::MAX as usize).contains(&raw.vocab_size)
            || !(1..=u32::MAX as usize).contains(&raw.rows)
            || raw.rows.checked_mul(16)? != raw.codes_len
            || !valid_buffer(raw.codebooks.cast::<Codebooks>(), 1)
        {
            return None;
        }
        // SAFETY: These arrays have the element alignment of the original
        // scalar storage. The row byte count was checked before borrowing.
        unsafe {
            Some(Self {
                idmap: borrowed(raw.idmap, raw.vocab_size)?,
                codes: borrowed(raw.codes.cast::<[u8; 16]>(), raw.rows)?,
                books: &*raw.codebooks.cast::<Codebooks>(),
            })
        }
    }

    #[inline]
    fn old_id(&self, token: i32) -> i64 {
        self.idmap
            .get(token as usize)
            .map_or(NONE, |&id| i64::from(id))
    }

    #[inline]
    fn hash<const N: usize>(&self, salt: i64, tokens: [i64; N]) -> usize {
        let mut x = salt.wrapping_mul(0x9e37_79b1).wrapping_add(12345);
        for token in tokens {
            x = (x ^ token.wrapping_add(1)).wrapping_mul(0x0100_0000_01b3);
            x ^= x >> 29; // Swift Int64 uses an arithmetic right shift.
        }
        x.rem_euclid(self.codes.len() as i64) as usize
    }

    #[inline]
    fn write(&self, index: usize, dst: &mut Row) {
        let codes = &self.codes[index];
        for part in 0..16 {
            dst[part].write(self.books[part][codes[part] as usize]);
        }
    }

    #[inline]
    fn left(&self, prefix: &[i32], offset: usize) -> i64 {
        prefix
            .len()
            .checked_sub(1 + offset)
            .map_or(NONE, |index| self.old_id(prefix[index]))
    }

    fn extra(&self, prefix: &[i32], out: &mut [Row]) {
        let a = self.left(prefix, 1);
        let b = self.left(prefix, 2);
        let c = self.left(prefix, 3);
        self.write(self.hash(11, [b, a]), &mut out[0]);
        self.write(self.hash(12, [c, b, a]), &mut out[1]);
        self.write(self.hash(13, [NONE, NONE]), &mut out[2]);
        self.write(self.hash(14, [a, NONE]), &mut out[3]);
    }

    fn encode(&self, ids: &[i32], prefix: usize, markers: &[i32], out: &mut [Row]) {
        let last = ids.len() - 1;
        // Only the first marker determines whether candidate processing starts.
        // Later markers form an unordered set, exactly as in Swift.
        let first = markers.first().map_or(last, |&m| (m as usize).min(last));
        let mut reset = [false; MAX_SEQUENCE];
        for &m in markers {
            if let Some(slot) = reset.get_mut(m as usize) {
                *slot = true;
            }
        }
        let c1 = self.left(&ids[..prefix], 1);
        let c2 = self.left(&ids[..prefix], 2);
        let (mut prev2, mut prev1) = (NONE, NONE);
        for (p, &id) in ids[..last].iter().enumerate() {
            let token = self.old_id(id);
            let rows = &mut out[p * 2..p * 2 + 2];
            // Candidate values replace the context if the ranges overlap.
            if p >= first || (p > 0 && p < prefix - 1) {
                if p >= first && reset[p] {
                    (prev2, prev1) = (c2, c1);
                }
                self.write(self.hash(1, [prev1, token]), &mut rows[0]);
                self.write(self.hash(2, [prev2, prev1, token]), &mut rows[1]);
            } else {
                rows.fill(ZERO);
            }
            (prev2, prev1) = (prev1, token);
        }
        // EOS and every unused row of the selected model bucket.
        out[last * 2..].fill(ZERO);
    }
}

/// # Safety
/// The descriptor holds vocab_size i32s, rows * 16 bytes and 16384 u16s.
/// Keep those and the len IDs and count markers readable throughout the call.
/// A zero marker count may use null. The disjoint destination must hold
/// capacity writable u16s and need not be initialized.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn aime_ngram(
    table: *const AimeNGramTable,
    mode: u32,
    ids: *const i32,
    len: usize,
    prefix: usize,
    markers: *const i32,
    count: usize,
    out: *mut u16,
    capacity: usize,
) -> i32 {
    catch_unwind(|| {
        let required = match mode {
            0 | 1 if (2..=MAX_SEQUENCE).contains(&len) && (2..=len).contains(&prefix) => {
                if mode == 0 && count <= 12 {
                    len * 2 * WIDTH
                } else if mode == 1 && count == 0 {
                    4 * WIDTH
                } else {
                    return INVALID;
                }
            }
            2 if (1..=4096).contains(&len) && prefix == 0 && count == 0 => len * WIDTH,
            _ => return INVALID,
        };
        if !valid_buffer(table, 1) || (capacity != 0 && !valid_buffer(out, capacity)) {
            return INVALID;
        }
        // SAFETY: Caller provides live inputs. Each borrowed length is bounded.
        let (Some(table), Some(ids), Some(markers)) = (unsafe {
            (
                Table::load(&*table),
                borrowed(ids, len),
                borrowed(markers, count),
            )
        }) else {
            return INVALID;
        };
        if mode == 2 && ids.iter().any(|&row| row as usize >= table.codes.len()) {
            return INVALID;
        }
        if capacity < required {
            return TOO_SMALL;
        }
        if (mode == 0
            && (capacity > MAX_SEQUENCE * 2 * WIDTH || !capacity.is_multiple_of(2 * WIDTH)))
            || (mode != 0 && capacity != required)
        {
            return INVALID;
        }
        // SAFETY: Capacity is an exact multiple of 64 u16s. Row has u16
        // alignment and wraps every block in MaybeUninit. Nothing is read
        // from the destination, and all validation precedes the first write.
        let rows = unsafe { slice::from_raw_parts_mut(out.cast::<Row>(), capacity / WIDTH) };
        match mode {
            0 => table.encode(ids, prefix, markers, rows),
            1 => table.extra(&ids[..prefix], rows),
            _ => {
                for (&id, dst) in ids.iter().zip(rows) {
                    table.write(id as usize, dst);
                }
            }
        }
        capacity as i32
    })
    .unwrap_or(INTERNAL)
}
