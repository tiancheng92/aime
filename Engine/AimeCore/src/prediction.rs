//! Memory-mapped prediction weights. The Swift owner verifies the payload hash
//! once. A lookup touches only the selected first-character bucket.
use super::{INTERNAL, INVALID, valid_buffer};
use std::{panic::catch_unwind, slice, str};

const FIRST: usize = 0x4e00;
const END: usize = 0xa000;
const HEADER: usize = 8 + 4 * (END - FIRST + 1);
const ROW: usize = 14; // Five big-endian BMP scalars (zero padded), LE weight

fn number(bytes: &[u8], offset: usize) -> u32 {
    u32::from_le_bytes(bytes[offset..offset + 4].try_into().unwrap())
}

struct Table<'a> {
    offsets: &'a [u8],
    rows: &'a [[u8; ROW]],
}

impl<'a> Table<'a> {
    fn open(data: &'a [u8]) -> Option<Self> {
        if data.len() < HEADER || !data.starts_with(b"AIMEPRD1") {
            return None;
        }
        let (rows, tail) = data[HEADER..].as_chunks::<ROW>();
        if !tail.is_empty()
            || number(data, 8) != 0
            || number(data, HEADER - 4) as usize != rows.len()
        {
            return None;
        }
        Some(Self {
            offsets: &data[8..HEADER],
            rows,
        })
    }

    fn get(&self, term: &str) -> Option<u32> {
        // Only 2..6 basic CJK scalars occur in the source dictionary.
        if !(6..=18).contains(&term.len()) {
            return Some(0);
        }
        let mut chars = term.chars();
        let first = chars.next()? as usize;
        if !(FIRST..END).contains(&first) {
            return Some(0);
        }
        let mut key = [0u8; 10];
        for (i, c) in chars.enumerate() {
            if i >= 5 || !(FIRST..END).contains(&(c as usize)) {
                return Some(0);
            }
            key[2 * i..2 * i + 2].copy_from_slice(&(c as u16).to_be_bytes());
        }
        let at = 4 * (first - FIRST);
        let start = number(self.offsets, at) as usize;
        let end = number(self.offsets, at + 4) as usize;
        let bucket = self.rows.get(start..end)?;
        Some(match bucket.binary_search_by(|row| row[..10].cmp(&key)) {
            Ok(i) => number(&bucket[i], 10),
            Err(_) => 0,
        })
    }
}

/// # Safety
/// The caller owns the immutable table, UTF-8 buffer and count end offsets
/// for this call. The separate output has count writable u32 slots.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn aime_prediction_weights(
    data: *const u8,
    len: usize,
    bytes: *const u8,
    bytes_len: usize,
    ends: *const u32,
    count: usize,
    out: *mut u32,
) -> i32 {
    catch_unwind(|| {
        if count == 0
            || count > i32::MAX as usize
            || bytes_len > u32::MAX as usize
            || !valid_buffer(data, len)
            || (bytes_len != 0 && !valid_buffer(bytes, bytes_len))
            || !valid_buffer(ends, count)
            || !valid_buffer(out, count)
        {
            return INVALID;
        }
        // SAFETY: The caller keeps these disjoint buffers alive throughout the call.
        let (data, bytes, ends) = unsafe {
            (
                slice::from_raw_parts(data, len),
                if bytes_len == 0 {
                    &[]
                } else {
                    slice::from_raw_parts(bytes, bytes_len)
                },
                slice::from_raw_parts(ends, count),
            )
        };
        let (Some(table), Ok(text)) = (Table::open(data), str::from_utf8(bytes)) else {
            return INVALID;
        };
        if ends[count - 1] as usize != bytes_len {
            return INVALID;
        }
        let mut start = 0;
        for (i, &offset) in ends.iter().enumerate() {
            let end = offset as usize;
            let Some(weight) = text.get(start..end).and_then(|word| table.get(word)) else {
                return INVALID;
            };
            // SAFETY: i is less than count. The caller discards all rows on error.
            unsafe { out.add(i).write(weight) };
            start = end;
        }
        count as i32
    })
    .unwrap_or(INTERNAL)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn exact_unknown_duplicates_and_invalid_bounds() {
        let mut data = b"AIMEPRD1".to_vec();
        for i in FIRST..=END {
            data.extend_from_slice(&u32::from(i > '今' as usize).to_le_bytes());
        }
        data.extend_from_slice(&('天' as u16).to_be_bytes());
        data.extend_from_slice(&[0; 8]);
        data.extend_from_slice(&98765u32.to_le_bytes());
        let run = |data: &[u8], text: &str, ends: &[u32]| {
            let mut got = vec![1u32; ends.len()];
            // SAFETY: Test slices are disjoint and live until the call returns.
            let result = unsafe {
                aime_prediction_weights(
                    data.as_ptr(),
                    data.len(),
                    text.as_ptr(),
                    text.len(),
                    ends.as_ptr(),
                    ends.len(),
                    got.as_mut_ptr(),
                )
            };
            (result, got)
        };
        assert_eq!(
            run(&data, "今天明天今天", &[0, 6, 12, 18]),
            (4, vec![0, 98765, 0, 98765])
        );
        assert_eq!(run(&data, "今天abc", &[9]), (1, vec![0]));
        assert_eq!(run(&data, "今天", &[1, 6]).0, INVALID);
        assert_eq!(run(&data, "今天", &[6, 3, 6]).0, INVALID);
        assert_eq!(run(&data, "今天", &[3]).0, INVALID);
        assert_eq!(run(&data[..HEADER - 1], "今天", &[6]).0, INVALID);
        let at = 8 + ('今' as usize - FIRST) * 4;
        data[at..at + 4].copy_from_slice(&u32::MAX.to_le_bytes());
        assert_eq!(run(&data, "今天", &[6]).0, INVALID);
    }
}
