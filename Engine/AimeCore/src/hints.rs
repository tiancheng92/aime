//! Reading selection and syllable matching for PinyinCorrectionHints.
//! Both the mapped menu and the per-entry ABI use the same ordered rows.

use super::{INTERNAL, INVALID, TOO_SMALL, fuzzy::canonical, valid_buffer};
use std::{cmp::Reverse, collections::HashMap, panic::catch_unwind, ptr, slice};

#[path = "hints_batch.rs"]
mod batch;

#[cfg(test)]
#[path = "hints_tests.rs"]
mod tests;

const MAX_INPUT: usize = 192;
const MAX_WORDS: usize = 2048;
const MAX_SYLLABLES: usize = 8;
const MAX_CODE: usize = 6;
const MAX_PACKET: usize = i32::MAX as usize;
const MAX_READINGS: usize = (u16::MAX as usize) + 1;
const MAX_JOINED: usize = MAX_SYLLABLES * MAX_CODE;
const MATCH: u32 = 0;
const BEST: u32 = 1;
const ALIGN: u32 = 2;
const COMPOSE: u32 = 3;
type Choices = [u16; MAX_SYLLABLES];

#[derive(Clone, Copy, Default)]
struct Segment<'a> {
    width: usize,
    rows: &'a [u64],
}

impl Segment<'_> {
    fn readings(&self) -> slice::ChunksExact<'_, u64> {
        self.rows.chunks_exact(self.width + 1)
    }

    fn valid_codes(&self) -> bool {
        self.readings().all(|row| {
            row[1..].iter().all(|word| {
                let cell = word.to_le_bytes();
                let len = usize::from(cell[6]);
                (1..=MAX_CODE).contains(&len)
                    && cell[7] == 0
                    && cell[..len].iter().all(u8::is_ascii_lowercase)
                    && cell[len..MAX_CODE].iter().all(|&b| b == 0)
            })
        })
    }
}

// A segment header is followed by rows of one signed weight and width syllables.
// Validate the entire packet, including choices that the composition cap omits.
fn parse<'a>(mut data: &'a [u64], segments: &mut [Segment<'a>]) -> Option<(usize, usize)> {
    let (mut count, mut total) = (0, 0);
    while let Some((&header, tail)) = data.split_first() {
        let width = (header & 0xff) as usize;
        let readings = usize::try_from(header >> 8).ok()?;
        if !(1..=segments.len() - total).contains(&width) || !(1..=MAX_READINGS).contains(&readings)
        {
            return None;
        }
        let (rows, rest) = tail.split_at_checked(readings * (width + 1))?;
        let segment = Segment { width, rows };
        if !segment.valid_codes() {
            return None;
        }
        segments[count] = segment;
        count += 1;
        total += width;
        data = rest;
    }
    Some((count, total))
}

fn code(cell: &[u8; 8]) -> &[u8] {
    &cell[..usize::from(cell[6])]
}

fn normalized<'a>(input: &[u8], mask: u32, scratch: &'a mut [u8]) -> &'a [u8] {
    let bytes = &mut scratch[..input.len()];
    bytes.copy_from_slice(input);
    canonical(bytes, mask)
}

fn syllable_matches(piece: &[u8], target: &[u8], en: bool, last: bool, mask: u32) -> bool {
    if piece.len() > target.len() || piece[0] != target[0] {
        return false;
    }
    if piece.len() == 1 || piece == target || (en && piece == b"en" && target == b"eng") {
        return true;
    }
    // Standard alternatives only change the second letter. The same rule
    // applies to a trailing prefix of the alternate spelling.
    let alternate = match target {
        b"nve" | b"lve" => piece[1] == b'u',
        [b'j' | b'q' | b'x' | b'y', b'u', ..] => piece[1] == b'v',
        _ => false,
    } && target[2..].starts_with(&piece[2..]);
    if !target.starts_with(piece) && !alternate {
        return false;
    }
    if piece.len() == target.len() || matches!(piece, b"zh" | b"ch" | b"sh") {
        return true;
    }
    // A fuzzy twin such as min/ming is a completed fuzzy spelling, even
    // though the shorter string also happens to be an exact prefix.
    last && (mask == 0
        || normalized(piece, mask, &mut [0; MAX_CODE])
            != normalized(target, mask, &mut [0; MAX_CODE]))
}

fn matches(input: &[u8], segments: &[Segment<'_>], total: usize, mask: u32, en_mask: u32) -> bool {
    let n = input.len();
    if !(total..=total * MAX_CODE).contains(&n) {
        return false;
    }
    // Bit p means exactly p keystrokes were consumed. At most 48 keys can
    // match eight syllables. Keep alternatives separate until a segment ends.
    let mut starts = 1u64;
    let mut offset = 0;
    for segment in segments {
        let mut ends = 0;
        for reading in segment.readings() {
            let mut positions = starts;
            for (j, word) in reading[1..].iter().enumerate() {
                let index = offset + j;
                let left = total - index - 1;
                let cell = word.to_le_bytes();
                let mut next = 0;
                while positions != 0 {
                    let pos = positions.trailing_zeros() as usize;
                    positions &= positions - 1;
                    let first = (pos + 1).max(n.saturating_sub(left * MAX_CODE));
                    let last = (pos + MAX_CODE).min(n - left);
                    for end in first..=last {
                        if syllable_matches(
                            &input[pos..end],
                            code(&cell),
                            en_mask & (1 << index) != 0,
                            left == 0,
                            mask,
                        ) {
                            next |= 1u64 << end;
                        }
                    }
                }
                positions = next;
                if positions == 0 {
                    break;
                }
            }
            ends |= positions;
            if ends & (1u64 << n) != 0 {
                return true;
            }
        }
        if ends == 0 {
            return false;
        }
        starts = ends;
        offset += segment.width;
    }
    false
}

// Try readings in dictionary order, keeping the path in the output scratch
// buffer. Only failed positions need memoization. Group 64 neighboring offsets
// together so an ambiguous run does not allocate a hash entry per prefix.
fn align(input: &[u8], segments: &[Segment<'_>], chosen: &mut [u16]) -> bool {
    let mut failed = HashMap::<(u32, u32), u64>::new();
    let mut short = [0u64; MAX_SYLLABLES];
    let (mut depth, mut pos, mut next) = (0, 0usize, 0);
    'search: while depth < segments.len() {
        let key = (depth as u32, (pos / 64) as u32);
        let bit = 1u64 << (pos % 64);
        // With up to eight syllables, a valid input cannot exceed 48 keys.
        let visited = if segments.len() <= MAX_SYLLABLES {
            short[depth]
        } else {
            failed.get(&key).copied().unwrap_or(0)
        };
        if visited & bit == 0 {
            let remaining = segments.len() - depth - 1;
            for (index, row) in segments[depth].readings().enumerate().skip(next) {
                let cell = row[1].to_le_bytes();
                let target = code(&cell);
                let Some(tail) = input[pos..].strip_prefix(target) else {
                    continue;
                };
                if tail.len() < remaining || tail.len().div_ceil(MAX_CODE) > remaining {
                    continue;
                }
                chosen[depth] = index as u16;
                depth += 1;
                pos += target.len();
                next = 0;
                continue 'search;
            }
            if segments.len() <= MAX_SYLLABLES {
                short[depth] |= bit;
            } else {
                *failed.entry(key).or_default() |= bit;
            }
        }
        if depth == 0 {
            return false;
        }
        depth -= 1;
        let index = usize::from(chosen[depth]);
        // ALIGN validates exactly one syllable per row after its weight.
        let cell = segments[depth].rows[2 * index + 1].to_le_bytes();
        pos -= code(&cell).len();
        next = index + 1;
    }
    true
}

// Bit-parallel optimal string alignment (Hyyrö's extension of Myers).
// A reading has at most 48 letters, so all columns of one DP row fit
// in a single word. Both slices have already passed lowercase validation.
fn distance(input: &[u8], joined: &[u8]) -> u8 {
    const { assert!(MAX_JOINED <= 64 && MAX_INPUT < 255) };
    let mut positions = [0u64; 26];
    for (i, &letter) in joined.iter().enumerate() {
        positions[usize::from(letter - b'a')] |= 1 << i;
    }
    let last = 1u64 << (joined.len() - 1);
    let mut score = joined.len() as u8;
    // Horizontal differences of +1 and -1. Row zero is 0, 1, ..., len.
    let (mut plus, mut minus) = (!0u64, 0u64);
    let (mut prior_matches, mut prior_zero) = (0u64, 0u64);
    for &letter in input {
        let matches = positions[usize::from(letter - b'a')];
        // A reversed adjacent pair can avoid a diagonal increment where
        // the previous row incurred one. Do not chain overlapping swaps.
        let swap = ((matches & !prior_zero) << 1) & prior_matches;
        let carry = (matches & plus).wrapping_add(plus) ^ plus;
        let zero = carry | matches | minus | swap;
        let up = minus | !(zero | plus);
        let down = plus & zero;
        score += u8::from(up & last != 0);
        score -= u8::from(down & last != 0);
        let shifted = (up << 1) | 1;
        plus = (down << 1) | !(zero | shifted);
        minus = shifted & zero;
        prior_matches = matches;
        prior_zero = zero;
    }
    score
}

fn select(input: &[u8], segments: &[Segment<'_>], mask: u32, compose: bool) -> Choices {
    let mut limits = [1; MAX_SYLLABLES];
    let mut count = 1;
    for (i, segment) in segments.iter().enumerate() {
        let rows = segment.readings().len();
        let limit = if compose { rows.min(3) } else { rows };
        // The cap only fixes this segment. Later segments can still expand.
        if !compose || count * limit <= 16 {
            limits[i] = limit;
            count *= limit;
        }
    }
    let mut winner = [0; MAX_SYLLABLES];
    if count == 1 {
        return winner;
    }
    let mut scratch = [0; MAX_INPUT];
    let canonical_input = if mask == 0 {
        &[][..]
    } else {
        normalized(input, mask, &mut scratch)
    };
    let mut best = None;
    for combo in 0..count {
        // The last segment varies fastest, matching Swift's nested loops.
        let mut candidate = [0; MAX_SYLLABLES];
        let mut remaining = combo;
        for i in (0..segments.len()).rev() {
            candidate[i] = (remaining % limits[i]) as u16;
            remaining /= limits[i];
        }
        let mut joined = [0; MAX_JOINED];
        let mut n = 0;
        let mut weight = 0i128;
        for (segment, index) in segments.iter().zip(candidate) {
            let stride = segment.width + 1;
            let start = usize::from(index) * stride;
            let row = &segment.rows[start..start + stride];
            weight += i128::from(row[0] as i64);
            for word in &row[1..] {
                let cell = word.to_le_bytes();
                let part = code(&cell);
                joined[n..n + part.len()].copy_from_slice(part);
                n += part.len();
            }
        }
        let reading = &joined[..n];
        let fuzzy = mask != 0 && canonical_input == normalized(reading, mask, &mut [0; MAX_JOINED]);
        let score = (fuzzy, Reverse(distance(input, reading)), weight);
        if best.is_none_or(|prior| score > prior) {
            best = Some(score);
            winner = candidate;
        }
    }
    winner
}

/// # Safety
/// Keep input and data readable for len bytes and words u64s respectively.
/// For modes 1..=3 and nonzero capacity, out must point to a disjoint writable
/// allocation of at least capacity u16s. Mode 0 ignores the output buffer.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn aime_hints(
    mode: u32,
    input: *const u8,
    len: usize,
    mask: u32,
    en_mask: u32,
    data: *const u64,
    words: usize,
    out: *mut u16,
    capacity: usize,
) -> i32 {
    catch_unwind(|| {
        let (max_input, max_words) = if mode == ALIGN {
            (MAX_PACKET, MAX_PACKET)
        } else {
            (MAX_INPUT, MAX_WORDS)
        };
        if mode > COMPOSE
            || mask > 2047
            || !(1..=max_input).contains(&len)
            || !valid_buffer(input, len)
            || !(1..=max_words).contains(&words)
            || !valid_buffer(data, words)
            || (mode != MATCH && capacity != 0 && !valid_buffer(out, capacity))
        {
            return INVALID;
        }
        // SAFETY: The caller provides live buffers with the checked sizes.
        let (input, data) = unsafe {
            (
                slice::from_raw_parts(input, len),
                slice::from_raw_parts(data, words),
            )
        };
        if !input.iter().all(u8::is_ascii_lowercase) {
            return INVALID;
        }
        // A single-character packet needs at least a header, a weight and
        // a code per character. Size long storage from the actual packet.
        let mut small = [Segment::default(); MAX_SYLLABLES];
        let mut long = Vec::new();
        let storage: &mut [_] = if mode == ALIGN && words / 3 > MAX_SYLLABLES {
            let size = words / 3;
            if long.try_reserve_exact(size).is_err() {
                return INTERNAL;
            }
            long.resize(size, Segment::default());
            &mut long
        } else {
            &mut small
        };
        let Some((count, total)) = parse(data, storage) else {
            return INVALID;
        };
        let segments = &storage[..count];
        if (total < 32 && en_mask >> total != 0)
            || (mode == BEST && count != 1)
            || (mode == ALIGN && total != count)
        {
            return INVALID;
        }
        if mode == MATCH {
            return i32::from(matches(input, segments, total, mask, en_mask));
        }
        let mut long_choices = Vec::new();
        let mut local = [0; MAX_SYLLABLES];
        let chosen: &[u16] = if mode == ALIGN {
            if len < count || len.div_ceil(MAX_CODE) > count {
                return 0;
            }
            let choices: &mut [u16] = if count > local.len() {
                if long_choices.try_reserve_exact(count).is_err() {
                    return INTERNAL;
                }
                long_choices.resize(count, 0);
                &mut long_choices
            } else {
                &mut local
            };
            if !align(input, segments, choices) {
                return 0;
            }
            choices
        } else {
            local = select(input, segments, mask, mode == COMPOSE);
            &local
        };
        if capacity < count {
            return TOO_SMALL;
        }
        // SAFETY: Output is nonnull, disjoint and large enough. All fallible
        // work completed before this single publication of selected indices.
        unsafe { ptr::copy_nonoverlapping(chosen.as_ptr(), out, count) };
        count as i32
    })
    .unwrap_or(INTERNAL)
}
