//! One VimeML decode step. Swift still owns text, group state and EOS merging.

use super::{INTERNAL, INVALID, TOO_SMALL, borrowed, valid_buffer};
use std::{mem::MaybeUninit, panic::catch_unwind, ptr};

#[cfg(test)]
#[path = "beam_tests.rs"]
mod tests;

const VOCAB: usize = 12_288;
const MAX_ROWS: usize = 16;
const MAX_KEEP: usize = 24;

#[repr(C)]
pub struct AimeBeamRow {
    pub scores: *const u16,
    pub ids: *const isize,
    pub count: usize,
    pub score: f32,
}

#[repr(C)]
#[derive(Clone, Copy, Default, Debug, PartialEq)]
pub struct AimeBeamPick {
    pub token: i32,
    pub parent: i32,
    pub score: f32,
}

#[derive(Clone, Copy, Default)]
struct Candidate {
    key: i16,
    bits: u16,
    token: i32,
}

// All finite binary16 values, including subnormals, are exactly representable
// in f32. Preserve negative zero when forming the parent score.
#[inline]
fn expand(bits: u16) -> f32 {
    let sign = u32::from(bits & 0x8000) << 16;
    let magnitude = u32::from(bits & 0x7fff);
    let value = if magnitude < 1024 {
        (magnitude as f32 * (1.0 / 16_777_216.0)).to_bits()
    } else {
        (magnitude << 13) + ((127 - 15) << 23)
    };
    f32::from_bits(sign | value)
}

// Finite half magnitudes are ordered as integers. Negation reverses the
// negative side and maps both signed zeros to the same key.
#[inline]
fn rank_key(bits: u16) -> i16 {
    let magnitude = (bits & 0x7fff) as i16;
    if bits & 0x8000 == 0 {
        magnitude
    } else {
        -magnitude
    }
}

fn top(scores: &[u16], ids: &[isize], skip: isize, best: &mut [Candidate]) -> Result<usize, i32> {
    let mut used = 0;
    let mut cutoff = i16::MIN;
    for group in ids.chunks(8) {
        // One conservative upper bound for eight candidates. The cutoff never
        // decreases. Including EOS and nonfinite scores can only widen the
        // bound, never hide a valid winner. Validate every ID even on misses.
        if group.len() == 8 && cutoff != i16::MIN {
            let mut upper = i16::MIN;
            for &id in group {
                let bits = *scores.get(id as usize).ok_or(INVALID)?;
                upper = upper.max(rank_key(bits));
            }
            if upper <= cutoff {
                continue;
            }
        }
        // A possible hit, the initial fill or a short tail uses the original
        // stable insertion rule. A preceding hit can raise this group's cutoff.
        for &id in group {
            let bits = *scores.get(id as usize).ok_or(INVALID)?;
            if bits & 0x7fff >= 0x7c00 || id == skip {
                continue;
            }
            let key = rank_key(bits);
            if key <= cutoff {
                continue;
            }
            let mut at = used.min(best.len() - 1);
            while at > 0 && best[at - 1].key < key {
                best[at] = best[at - 1];
                at -= 1;
            }
            best[at] = Candidate {
                key,
                bits,
                token: id as i32,
            };
            used = (used + 1).min(best.len());
            if used == best.len() {
                cutoff = best[used - 1].key;
            }
        }
    }
    Ok(used)
}

fn insert(next: &mut [AimeBeamPick], used: &mut usize, pick: AimeBeamPick) {
    if *used == next.len() && pick.score <= next[*used - 1].score {
        return;
    }
    let mut at = (*used).min(next.len() - 1);
    while at > 0 && next[at - 1].score < pick.score {
        next[at] = next[at - 1];
        at -= 1;
    }
    next[at] = pick;
    *used = (*used + 1).min(next.len());
}

/// # Safety
/// The caller keeps count row descriptors readable. Each borrows 12288 half
/// bit patterns and row.count native signed IDs (nullable when empty).
/// The disjoint destination has capacity writable picks.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn aime_beam(
    rows: *const AimeBeamRow,
    count: usize,
    keep: usize,
    eos: i32,
    first: u32,
    out: *mut AimeBeamPick,
    capacity: usize,
) -> i32 {
    catch_unwind(|| {
        if !(1..=MAX_ROWS).contains(&count)
            || !matches!(keep, 8 | 16 | 24)
            || eos as usize >= VOCAB
            || first > 1
            || (capacity != 0 && !valid_buffer(out, capacity))
        {
            return INVALID;
        }
        // SAFETY: The caller supplies a live array of row descriptors.
        let Some(rows) = (unsafe { borrowed(rows, count) }) else {
            return INVALID;
        };
        if capacity < count * keep {
            return TOO_SMALL;
        }
        let skip = if first == 1 { eos as isize } else { -1 };
        let mut best = [Candidate::default(); MAX_KEEP];
        let mut finished = [MaybeUninit::<AimeBeamPick>::uninit(); MAX_ROWS * MAX_KEEP];
        let mut next = [AimeBeamPick::default(); MAX_KEEP];
        let (mut done, mut active) = (0, 0);
        for (parent, row) in rows.iter().enumerate() {
            // IDs can repeat. Validate each index, not the total against vocabulary size.
            if !row.score.is_finite() {
                return INVALID;
            }
            // SAFETY: Swift retains both arrays during this call. borrowed
            // checks each range before constructing the slice.
            let (Some(scores), Some(ids)) =
                (unsafe { (borrowed(row.scores, VOCAB), borrowed(row.ids, row.count)) })
            else {
                return INVALID;
            };
            let Ok(n) = top(scores, ids, skip, &mut best[..keep]) else {
                return INVALID;
            };
            for candidate in &best[..n] {
                let score = row.score + expand(candidate.bits);
                if !score.is_finite() {
                    return INVALID;
                }
                let pick = AimeBeamPick {
                    token: candidate.token,
                    parent: parent as i32,
                    score,
                };
                if pick.token == eos {
                    finished[done].write(pick);
                    done += 1;
                } else {
                    insert(&mut next[..keep], &mut active, pick);
                }
            }
        }
        // SAFETY: Both prefixes are initialized and disjoint from the output.
        // Each row contributed at most keep items, so their sum fits. Commit
        // only after every ID and score has passed validation.
        unsafe {
            ptr::copy_nonoverlapping(finished.as_ptr().cast::<AimeBeamPick>(), out, done);
            ptr::copy_nonoverlapping(next.as_ptr(), out.add(done), active);
        }
        (done + active) as i32
    })
    .unwrap_or(INTERNAL)
}
