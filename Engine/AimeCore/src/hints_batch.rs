//! Read a whole candidate menu from the signed, mapped Wanxiang table.
//! Only visited groups are decoded. No database cursor or mmap pointer escapes.
use super::{MAX_INPUT, MAX_SYLLABLES, Segment, matches, select};
use crate::{INTERNAL, INVALID, TOO_SMALL, valid_buffer};
use std::{panic::catch_unwind, ptr, slice, str};

const HEADER: usize = 48;
const MAX_ROWS: usize = 256;
const MAX_HINT: usize = 128; // length + 8 * 15 UTF-8 bytes + 7 spaces
type Checked<T> = Result<T, i32>;

fn take<'a>(bytes: &mut &'a [u8], n: usize) -> Checked<&'a [u8]> {
    let (head, tail) = bytes.split_at_checked(n).ok_or(INVALID)?;
    *bytes = tail;
    Ok(head)
}

struct Table<'a> {
    bytes: &'a [u8],
    slots: usize,
}

struct Entry<'a> {
    group: Segment<'a>,
    wrong: Option<Segment<'a>>,
    tones: &'a [u8],
}

impl<'a> Table<'a> {
    fn new(bytes: &'a [u8]) -> Checked<Self> {
        if bytes.len() < HEADER || &bytes[..8] != b"AIMEHNT1" {
            return Err(INVALID);
        }
        let slots = u32::from_le_bytes(bytes[8..12].try_into().unwrap()) as usize;
        let size = u32::from_le_bytes(bytes[12..16].try_into().unwrap()) as usize;
        if !slots.is_power_of_two()
            || slots > (size.saturating_sub(HEADER)) / 4
            || size != bytes.len()
        {
            return Err(INVALID);
        }
        Ok(Self { bytes, slots })
    }

    fn lookup(&self, word: &[u8], width: usize) -> Checked<Option<Entry<'a>>> {
        let hash = word.iter().fold(2166136261u32, |h, &b| {
            (h ^ u32::from(b)).wrapping_mul(16777619)
        });
        let mask = self.slots - 1;
        let mut slot = hash as usize & mask;
        for _ in 0..self.slots {
            let pos = HEADER + slot * 4;
            let offset = u32::from_le_bytes(self.bytes[pos..pos + 4].try_into().unwrap()) as usize;
            if offset == 0 {
                return Ok(None);
            }
            if offset < HEADER + self.slots * 4 {
                return Err(INVALID);
            }
            let mut bytes = self.bytes.get(offset..).ok_or(INVALID)?;
            let header = take(&mut bytes, 4)?;
            if take(&mut bytes, header[0] as usize)? != word {
                slot = (slot + 1) & mask;
                continue;
            }
            let count = header[2] as usize;
            if width != header[1] as usize || count == 0 || header[3] > 1 {
                return Err(INVALID);
            }
            let start = (self.bytes.len() - bytes.len()).next_multiple_of(8);
            let mut body = self.bytes.get(start..).ok_or(INVALID)?;
            let mut group = || -> Checked<Segment<'a>> {
                let data = take(&mut body, count * (width + 1) * 8)?;
                // SAFETY: All u64 bit patterns are valid. Reject unaligned
                // slices and mismatched byte order before using these rows.
                let (prefix, rows, suffix) = unsafe { data.align_to::<u64>() };
                let segment = Segment { width, rows };
                if !prefix.is_empty()
                    || !suffix.is_empty()
                    || !cfg!(target_endian = "little")
                    || !segment.valid_codes()
                {
                    return Err(INVALID);
                }
                Ok(segment)
            };
            let standard = group()?;
            let wrong = if header[3] == 1 { Some(group()?) } else { None };
            return Ok(Some(Entry {
                group: standard,
                wrong,
                tones: body,
            }));
        }
        Err(INVALID)
    }
}

fn append_tone(out: &mut Vec<u8>, mut tones: &[u8], index: usize, width: usize) -> Checked<()> {
    for i in 0..=index {
        let len = take(&mut tones, 1)?[0] as usize;
        if len == 0 || len > width * 15 {
            return Err(INVALID);
        }
        let text = take(&mut tones, len)?;
        if i == index {
            str::from_utf8(text).map_err(|_| INVALID)?;
            out.extend_from_slice(text);
        }
    }
    Ok(())
}

#[derive(Default)]
struct Parts<'a> {
    groups: [Segment<'a>; MAX_SYLLABLES],
    tones: [&'a [u8]; MAX_SYLLABLES],
    count: usize,
}

impl<'a> Parts<'a> {
    fn push(&mut self, entry: Entry<'a>) {
        self.groups[self.count] = entry.group;
        self.tones[self.count] = entry.tones;
        self.count += 1;
    }

    fn groups(&self) -> &[Segment<'a>] {
        &self.groups[..self.count]
    }

    fn append(&self, keys: &[u8], mask: u32, out: &mut Vec<u8>) -> Checked<()> {
        let best = select(keys, self.groups(), mask, self.count > 1);
        for (i, &index) in best[..self.count].iter().enumerate() {
            if i != 0 {
                out.push(b' ');
            }
            append_tone(out, self.tones[i], index as usize, self.groups[i].width)?;
        }
        Ok(())
    }
}

struct Word<'a, 'b> {
    table: &'a Table<'a>,
    text: &'b [u8],
    offsets: [usize; MAX_SYLLABLES + 1],
    width: usize,
    en_mask: u32,
}

impl<'a, 'b> Word<'a, 'b> {
    fn new(table: &'a Table<'a>, text: &'b [u8]) -> Checked<Self> {
        let mut offsets = [0; MAX_SYLLABLES + 1];
        let mut en_mask = 0;
        let mut width = 0;
        for ch in str::from_utf8(text).map_err(|_| INVALID)?.chars() {
            if width == MAX_SYLLABLES {
                return Err(INVALID);
            }
            if ch == '嗯' {
                en_mask |= 1 << width;
            }
            offsets[width + 1] = offsets[width] + ch.len_utf8();
            width += 1;
        }
        if width == 0 {
            return Err(INVALID);
        }
        Ok(Self {
            table,
            text,
            offsets,
            width,
            en_mask,
        })
    }

    fn entry(&self, start: usize, end: usize) -> Checked<Option<Entry<'a>>> {
        self.table.lookup(
            &self.text[self.offsets[start]..self.offsets[end]],
            end - start,
        )
    }

    // As in the SQLite path, never take the entire word as a subphrase.
    // Even a known prefix can have a valid alternative assembled from chars.
    fn parts(&self, n: usize, singles: bool) -> Checked<Option<Parts<'a>>> {
        let mut parts = Parts::default();
        let mut start = 0;
        while start < n {
            let span = if singles { 1 } else { (n - start).min(n - 1) };
            let mut end = start + span;
            loop {
                if let Some(entry) = self.entry(start, end)?
                    && entry.wrong.is_none()
                {
                    parts.push(entry);
                    start = end;
                    break;
                }
                if end == start + 1 {
                    return Ok(None);
                }
                end -= 1;
            }
        }
        Ok(Some(parts))
    }

    fn composed_match(&self, keys: &[u8], mask: u32, n: usize, parts: &Parts<'a>) -> Checked<bool> {
        if matches(keys, parts.groups(), n, mask, self.en_mask) {
            return Ok(true);
        }
        Ok(parts.count < n
            && self
                .parts(n, true)?
                .is_some_and(|singles| matches(keys, singles.groups(), n, mask, self.en_mask)))
    }

    fn completion(&self, keys: &[u8]) -> Checked<bool> {
        for n in (1..self.width).rev() {
            if keys.len() > 6 * n {
                break;
            }
            if let Some(entry) = self.entry(0, n)?
                && entry.wrong.is_none()
                && matches(keys, &[entry.group], n, 0, self.en_mask)
            {
                return Ok(true);
            }
            if n > 1
                && let Some(parts) = self.parts(n, false)?
                && self.composed_match(keys, 0, n, &parts)?
            {
                return Ok(true);
            }
        }
        Ok(false)
    }

    fn hint(&self, keys: &[u8], force: bool, mask: u32, out: &mut Vec<u8>) -> Checked<()> {
        let n = self.width;
        if !force && keys.len() < n {
            return Ok(());
        }
        if let Some(entry) = self.entry(0, n)? {
            if !force && matches(keys, &[entry.group], n, mask, self.en_mask) {
                return Ok(());
            }
            if let Some(wrong) = entry.wrong {
                // A cuoyin-only entry is not a standard dictionary reading.
                if !force {
                    if self.completion(keys)? {
                        return Ok(());
                    }
                    let best = wrong
                        .readings()
                        .position(|row| {
                            matches(
                                keys,
                                &[Segment {
                                    width: n,
                                    rows: row,
                                }],
                                n,
                                mask,
                                self.en_mask,
                            )
                        })
                        .unwrap_or(0);
                    return append_tone(out, entry.tones, best, n);
                }
            } else {
                if !force && self.completion(keys)? {
                    return Ok(());
                }
                let index = select(keys, &[entry.group], mask, false)[0];
                return append_tone(out, entry.tones, index as usize, n);
            }
        }
        if n > 1
            && let Some(parts) = self.parts(n, false)?
        {
            if !force && (self.composed_match(keys, mask, n, &parts)? || self.completion(keys)?) {
                return Ok(());
            }
            parts.append(keys, mask, out)?;
        }
        Ok(())
    }
}

fn page(table: &Table<'_>, mut rows: &[u8], count: usize, mask: u32) -> Checked<Vec<u8>> {
    let mut out = Vec::with_capacity(count * 8);
    for _ in 0..count {
        let header = take(&mut rows, 3)?;
        let text = take(&mut rows, header[0] as usize)?;
        let keys = take(&mut rows, header[1] as usize)?;
        if !(1..=MAX_INPUT).contains(&keys.len())
            || !keys.iter().all(u8::is_ascii_lowercase)
            || header[2] > 1
        {
            return Err(INVALID);
        }
        let pos = out.len();
        out.push(0);
        Word::new(table, text)?.hint(keys, header[2] == 1, mask, &mut out)?;
        out[pos] = (out.len() - pos - 1) as u8;
    }
    if !rows.is_empty() {
        return Err(INVALID);
    }
    Ok(out)
}

/// # Safety
/// Both byte inputs must be borrowed for their declared lengths. The caller
/// supplies a disjoint writable output buffer of at least capacity bytes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn aime_hints_batch(
    table: *const u8,
    table_len: usize,
    rows: *const u8,
    len: usize,
    count: usize,
    mask: u32,
    out: *mut u8,
    capacity: usize,
) -> i32 {
    catch_unwind(|| {
        if !(1..=MAX_ROWS).contains(&count)
            || mask > 2047
            || len == 0
            || !valid_buffer(table, table_len)
            || !table.cast::<u64>().is_aligned()
            || !valid_buffer(rows, len)
            || (capacity != 0 && !valid_buffer(out, capacity))
        {
            return INVALID;
        }
        if capacity < count * MAX_HINT {
            return TOO_SMALL;
        }
        // SAFETY: The caller keeps both checked inputs alive during this call.
        let (bytes, packet) = unsafe {
            (
                slice::from_raw_parts(table, table_len),
                slice::from_raw_parts(rows, len),
            )
        };
        let result = Table::new(bytes).and_then(|table| page(&table, packet, count, mask));
        match result {
            Ok(bytes) if bytes.len() <= capacity => {
                // SAFETY: Capacity is sufficient and the outputs are disjoint.
                unsafe { ptr::copy_nonoverlapping(bytes.as_ptr(), out, bytes.len()) };
                bytes.len() as i32
            }
            Ok(_) => TOO_SMALL,
            Err(error) => error,
        }
    })
    .unwrap_or(INTERNAL)
}

#[cfg(test)]
#[path = "hints_batch_tests.rs"]
mod tests;
