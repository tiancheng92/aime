//! Stable permutation for the eligible Rime slots selected by Swift.

use super::{INTERNAL, INVALID, TOO_SMALL, valid_buffer};
use std::{panic::catch_unwind, ptr, slice};

const MAX_CANDIDATES: usize = u8::MAX as usize + 1;

/// Returns zero for the identity permutation. Otherwise writes every source
/// index in destination order and returns the candidate count.
///
/// # Safety
/// For nonzero count the caller keeps `logits` readable for that many floats.
/// For nonzero capacity `out` must hold that many disjoint writable bytes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn aime_rerank(
    logits: *const f32,
    count: usize,
    has_context: u32,
    out: *mut u8,
    capacity: usize,
) -> i32 {
    catch_unwind(|| {
        if count > MAX_CANDIDATES
            || has_context > 1
            || (count != 0 && !valid_buffer(logits, count))
            || (capacity != 0 && !valid_buffer(out, capacity))
        {
            return INVALID;
        }
        if count == 0 {
            return 0;
        }
        // SAFETY: The caller supplies the checked, nonempty range.
        let logits = unsafe { slice::from_raw_parts(logits, count) };
        let mut best = logits[0];
        for &value in logits {
            if value > best {
                best = value;
            }
        }
        let margin = best - logits[0];
        if count == 1 || (has_context == 0 && (margin.is_nan() || margin < 1.5)) {
            return 0;
        }

        let penalty: f32 = if has_context == 1 { 0.35 } else { 0.45 };
        let mut scores = [0.0; MAX_CANDIDATES];
        let mut order = [0; MAX_CANDIDATES];
        let mut changed = false;
        for (index, &value) in logits.iter().enumerate() {
            // Match Swift Float: round the product before subtracting. A fused
            // multiply-add can break a tie at otherwise identical scores.
            let score = value - penalty * index as f32;
            let mut at = index;
            // Insert after equal scores so ties stay in original Rime order.
            while at > 0 && score > scores[at - 1] {
                scores[at] = scores[at - 1];
                order[at] = order[at - 1];
                at -= 1;
            }
            scores[at] = score;
            order[at] = index as u8;
            changed |= at != index;
        }
        if !changed {
            return 0;
        }
        if capacity < count {
            return TOO_SMALL;
        }
        // SAFETY: The caller's disjoint output has room for the full order.
        unsafe { ptr::copy_nonoverlapping(order.as_ptr(), out, count) };
        count as i32
    })
    .unwrap_or(INTERNAL)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn check(logits: &[f32], context: u32, expected: &[u8]) {
        let mut dst = [0xff; MAX_CANDIDATES + 1];
        let status = unsafe {
            aime_rerank(
                logits.as_ptr(),
                logits.len(),
                context,
                dst.as_mut_ptr(),
                logits.len(),
            )
        };
        assert_eq!(status, expected.len() as i32, "{context} {logits:?}");
        assert_eq!(&dst[..expected.len()], expected, "{context} {logits:?}");
        assert!(dst[expected.len()..].iter().all(|&b| b == 0xff));
    }

    #[test]
    fn margin_is_inclusive_and_uses_float_subtraction() {
        let below = f32::from_bits(1.5f32.to_bits() - 1);
        let above = f32::from_bits(1.5f32.to_bits() + 1);
        check(&[0.0, below], 0, &[]);
        check(&[0.0, 1.5], 0, &[1, 0]);
        check(&[0.0, above], 0, &[1, 0]);
        check(&[0.0, below], 1, &[1, 0]);
        // The exact difference is half an ulp below 1.5 and rounds up in f32.
        check(&[-f32::EPSILON / 2.0, below], 0, &[1, 0]);
        // A flat first-to-best margin also protects the tail.
        check(&[2.0, -4.0, 3.0], 0, &[]);
        check(&[2.0, -4.0, 3.0], 1, &[2, 0, 1]);
    }

    #[test]
    fn equal_adjusted_scores_preserve_rank_including_signed_zero() {
        for (context, penalty) in [(0, 0.45f32), (1, 0.35f32)] {
            let adjusted_tie: [f32; 12] = std::array::from_fn(|i| penalty * i as f32);
            check(&adjusted_tie, context, &[]);
            check(&[-0.0, penalty, 2.0 * penalty, 3.0], context, &[3, 0, 1, 2]);
            check(&[0.0, -0.0, 0.0], context, &[]);
        }
        let above = f32::from_bits(0.35f32.to_bits() + 1);
        check(&[0.0, 0.35], 1, &[]);
        check(&[0.0, above], 1, &[1, 0]);
    }

    #[test]
    fn finite_extremes_and_full_reversal() {
        for context in 0..=1 {
            check(&[], context, &[]);
            check(&[f32::MAX], context, &[]);
            check(
                &[f32::MIN, f32::MAX, f32::MAX, f32::MIN],
                context,
                &[1, 2, 0, 3],
            );
            check(&[f32::MAX; 9], context, &[]);
            let ascending: [f32; 12] = std::array::from_fn(|i| i as f32);
            check(&ascending, context, &[11, 10, 9, 8, 7, 6, 5, 4, 3, 2, 1, 0]);
        }
    }

    #[test]
    fn exceptional_rows_preserve_the_stable_order_and_margin() {
        check(&[0., f32::INFINITY], 0, &[1, 0]);
        check(&[f32::NEG_INFINITY, 2., 1.], 1, &[1, 2, 0]);
        check(&[f32::NAN, 2., 1.], 0, &[]);
        check(&[f32::NAN, 2., 1.], 1, &[]);
        let all: [f32; MAX_CANDIDATES] = std::array::from_fn(|i| i as f32);
        let reverse: [u8; MAX_CANDIDATES] = std::array::from_fn(|i| (255 - i) as u8);
        check(&all, 1, &reverse);
    }

    #[test]
    fn invalid_parameters_never_publish() {
        let mut out = [0xaa; 13];
        let dst = out.as_mut_ptr();
        let changed = [0.0, 2.0];
        let src = changed.as_ptr();
        unsafe {
            assert_eq!(aime_rerank(ptr::null(), 0, 0, ptr::null_mut(), 0), 0);
            assert_eq!(aime_rerank(src, 1, 1, ptr::null_mut(), 0), 0);
            assert_eq!(aime_rerank([2.0, 1.0].as_ptr(), 2, 1, dst, 1), 0);
            assert_eq!(aime_rerank([1.0; 257].as_ptr(), 257, 1, dst, 13), INVALID);
            assert_eq!(aime_rerank(src, usize::MAX, 0, dst, 13), INVALID);
            assert_eq!(aime_rerank(ptr::null(), 2, 0, dst, 13), INVALID);
            assert_eq!(
                aime_rerank(src.cast::<u8>().add(1).cast(), 1, 1, dst, 13),
                INVALID
            );
            assert_eq!(aime_rerank(src, 2, 2, dst, 13), INVALID);
            assert_eq!(aime_rerank(src, 2, 1, ptr::null_mut(), 2), INVALID);
            assert_eq!(aime_rerank(src, 2, 1, dst, usize::MAX), INVALID);
            assert_eq!(aime_rerank(src, 2, 1, dst, 1), TOO_SMALL);
            assert_eq!(aime_rerank(src, 2, 1, ptr::null_mut(), 0), TOO_SMALL);
        }
        assert_eq!(out, [0xaa; 13]);
    }

    #[test]
    fn arbitrary_finite_bits_and_tie_clusters_match_reference_sort() {
        let mut seed = 0x71f1_37a5u32;
        for count in 0..=12 {
            for turn in 0..256 {
                let values: Vec<f32> = (0..count)
                    .map(|i| {
                        seed ^= seed << 13;
                        seed ^= seed >> 17;
                        seed ^= seed << 5;
                        let bits = f32::from_bits(seed);
                        match turn % 4 {
                            0 if bits.is_finite() => bits,
                            1 => (seed % 4) as f32 + 0.35 * i as f32,
                            2 => (seed % 4) as f32 + 0.45 * i as f32,
                            _ => (seed as i32) as f32 / 123_456_789.0,
                        }
                    })
                    .collect();
                for context in 0..=1 {
                    let best = values.iter().copied().fold(f32::NEG_INFINITY, f32::max);
                    let mut order = (0..count).collect::<Vec<u8>>();
                    if context == 1 || (count > 0 && best - values[0] >= 1.5) {
                        let penalty = if context == 1 { 0.35 } else { 0.45 };
                        let scores: Vec<f32> = values
                            .iter()
                            .enumerate()
                            .map(|(i, &v)| v - penalty * i as f32)
                            .collect();
                        order.sort_by(|&a, &b| {
                            scores[b as usize]
                                .partial_cmp(&scores[a as usize])
                                .unwrap()
                                .then(a.cmp(&b))
                        });
                    }
                    if order.iter().copied().eq(0..count) {
                        order.clear();
                    }
                    check(&values, context, &order);
                }
            }
        }
    }
}
