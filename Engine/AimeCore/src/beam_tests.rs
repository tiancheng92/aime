use super::*;

const SENTINEL: AimeBeamPick = AimeBeamPick {
    token: -99,
    parent: -99,
    score: -99.0,
};

fn row(scores: &[u16], ids: &[isize], score: f32) -> AimeBeamRow {
    assert_eq!(scores.len(), VOCAB);
    AimeBeamRow {
        scores: scores.as_ptr(),
        ids: ids.as_ptr(),
        count: ids.len(),
        score,
    }
}

fn run(rows: &[AimeBeamRow], keep: usize, eos: i32, first: u32) -> Vec<AimeBeamPick> {
    let mut output = [SENTINEL; MAX_ROWS * MAX_KEEP + 1];
    let n = unsafe {
        aime_beam(
            rows.as_ptr(),
            rows.len(),
            keep,
            eos,
            first,
            output.as_mut_ptr(),
            rows.len() * keep,
        )
    };
    assert!(n >= 0);
    assert!(output[n as usize..].iter().all(|v| *v == SENTINEL));
    output[..n as usize].to_vec()
}

// Arithmetic definition independent of the production exponent rebiasing.
fn reference_half(bits: u16) -> Option<f32> {
    let fraction = f64::from(bits & 1023) / 1024.0;
    let exp = i32::from((bits >> 10) & 31);
    let magnitude = match exp {
        31 => return None,
        0 => fraction * 2f64.powi(-14),
        _ => (1.0 + fraction) * 2f64.powi(exp - 15),
    };
    Some(
        (if bits & 0x8000 == 0 {
            magnitude
        } else {
            -magnitude
        }) as f32,
    )
}

#[test]
fn all_finite_half_patterns_expand_exactly() {
    let mut n = 0;
    for bits in 0..=u16::MAX {
        if let Some(value) = reference_half(bits) {
            assert_eq!(expand(bits).to_bits(), value.to_bits(), "{bits:04x}");
            n += 1;
        }
    }
    assert_eq!(n, 63488);
}

#[test]
fn skips_nonfinite_and_first_eos_before_cutoff_and_keeps_signed_zero_order() {
    let mut scores = vec![0; VOCAB];
    scores[..10].copy_from_slice(&[
        0x7c00, 0xfc00, 0x7c01, 0xffff, 0x8000, 0, 1, 0x8001, 0x3c00, 0xfbff,
    ]);
    let ids = [0, 1, 2, 3, 8, 8, 4, 5, 6, 7, 9, 6, 5];
    let rows = [row(&scores, &ids, -0.0)];
    let picks = run(&rows, 8, 8, 1);
    assert_eq!(
        picks.iter().map(|p| p.token).collect::<Vec<_>>(),
        [6, 6, 4, 5, 5, 7, 9]
    );
    assert_eq!(picks[2].score.to_bits(), (-0.0f32).to_bits());
    assert_eq!(picks[3].score.to_bits(), 0);
    let picks = run(&rows, 8, 8, 0);
    assert_eq!(
        picks.iter().map(|p| p.token).collect::<Vec<_>>(),
        [8, 8, 6, 6, 4, 5, 5, 7]
    );
    assert!(run(&[row(&scores, &ids[..4], 0.)], 8, 8, 0).is_empty());
    assert!(run(&[row(&scores, &[], 0.)], 8, 8, 0).is_empty());
}

#[test]
fn eos_stays_in_parent_order_and_live_ties_preserve_local_rank() {
    let mut values = vec![0; VOCAB];
    values[2] = 0x3c00; // 1
    values[3] = 0x4000; // 2
    let ids = [1, 2, 3, 1, 3];
    let rows = [row(&values, &ids, 0.), row(&values, &ids, 1.)];
    let picks = run(&rows, 8, 1, 0);
    let keys = picks
        .iter()
        .map(|p| (p.parent, p.token, p.score))
        .collect::<Vec<_>>();
    assert_eq!(
        keys,
        [
            (0, 1, 0.),
            (0, 1, 0.),
            (1, 1, 1.),
            (1, 1, 1.),
            (1, 3, 3.),
            (1, 3, 3.),
            (0, 3, 2.),
            (0, 3, 2.),
            (1, 2, 2.),
            (0, 2, 1.)
        ]
    );
    // These totals all round to the same f32, so local rank must still
    // outrank the original ID order, then parent order resolves ties.
    let tied = [row(&values, &ids, f32::MAX), row(&values, &ids, f32::MAX)];
    let picks = run(&tied, 8, 0, 0);
    assert_eq!(
        picks
            .iter()
            .map(|p| (p.parent, p.token))
            .collect::<Vec<_>>(),
        [
            (0, 3),
            (0, 3),
            (0, 2),
            (0, 1),
            (0, 1),
            (1, 3),
            (1, 3),
            (1, 2)
        ]
    );
}

#[test]
fn all_eos_can_fill_the_entire_output() {
    let values = vec![0; VOCAB];
    let ids = vec![9; VOCAB];
    let rows: Vec<_> = (0..8).map(|i| row(&values, &ids, i as f32)).collect();
    let picks = run(&rows, 24, 9, 0);
    assert_eq!(picks.len(), 192);
    for (index, pick) in picks.into_iter().enumerate() {
        assert_eq!(
            pick,
            AimeBeamPick {
                token: 9,
                parent: (index / 24) as i32,
                score: (index / 24) as f32
            }
        );
    }
    assert!(run(&rows, 24, 9, 1).is_empty());
}

#[test]
fn arbitrary_patterns_compare_with_full_stable_sort() {
    let mut seed = 0x1347_838fu32;
    let mut random = || {
        seed ^= seed << 13;
        seed ^= seed >> 17;
        seed ^= seed << 5;
        seed
    };
    let scores: Vec<Vec<u16>> = (0..8)
        .map(|_| (0..VOCAB).map(|_| random() as u16).collect())
        .collect();
    for keep in [8, 16, 24] {
        for first in [0, 1] {
            for count in 1..=8 {
                let mut lists = vec![];
                let mut ended = vec![];
                let mut next = vec![];
                let mut parents = vec![];
                for (parent, values) in scores[..count].iter().enumerate() {
                    let base = [0., -3.25, 16_777_216., -0.0, f32::MIN][random() as usize % 5];
                    let mut local = vec![];
                    let mut ids = vec![];
                    for _ in 0..random() % 450 {
                        let id = match random() % 5 {
                            0 => 42,
                            1 => 12_287,
                            _ => random() as usize % VOCAB,
                        };
                        ids.push(id as isize);
                        if first == 1 && id == 42 {
                            continue;
                        }
                        if let Some(score) = reference_half(values[id]) {
                            local.push((id, score));
                        }
                    }
                    local.sort_by(|a, b| b.1.partial_cmp(&a.1).unwrap());
                    for (id, score) in local.into_iter().take(keep) {
                        let pick = AimeBeamPick {
                            token: id as i32,
                            parent: parent as i32,
                            score: base + score,
                        };
                        if id == 42 {
                            ended.push(pick)
                        } else {
                            next.push(pick)
                        }
                    }
                    lists.push(ids);
                    parents.push(base);
                }
                next.sort_by(|a, b| b.score.partial_cmp(&a.score).unwrap());
                ended.extend(next.into_iter().take(keep));
                let rows: Vec<_> = (0..count)
                    .map(|i| row(&scores[i], &lists[i], parents[i]))
                    .collect();
                let actual = run(&rows, keep, 42, first);
                assert_eq!(actual, ended);
                for (a, b) in actual.iter().zip(&ended) {
                    assert_eq!(a.score.to_bits(), b.score.to_bits())
                }
            }
        }
    }
}

#[test]
fn malformed_rows_and_parameters_leave_destination_untouched() {
    let scores = vec![0; VOCAB];
    let good = [1, 2, 3];
    let invalid = [1, 2, 3, 12288];
    let negative = [-1];
    let mut dst = [SENTINEL; 192];
    let mut verify =
        |rows: &[AimeBeamRow], keep: usize, eos: i32, first: u32, cap: usize, status: i32| {
            assert_eq!(
                unsafe {
                    aime_beam(
                        rows.as_ptr(),
                        rows.len(),
                        keep,
                        eos,
                        first,
                        dst.as_mut_ptr(),
                        cap,
                    )
                },
                status
            );
            assert!(dst.iter().all(|v| *v == SENTINEL));
        };
    let valid = || row(&scores, &good, 0.);
    for bad in [
        row(&scores, &invalid, 0.),
        row(&scores, &negative, 0.),
        row(&scores, &good, f32::INFINITY),
        row(&scores, &good, f32::NEG_INFINITY),
        row(&scores, &good, f32::NAN),
        AimeBeamRow {
            scores: ptr::null(),
            ..valid()
        },
        AimeBeamRow {
            ids: ptr::null(),
            ..valid()
        },
        AimeBeamRow {
            count: usize::MAX,
            ..valid()
        },
    ] {
        verify(&[valid(), bad], 8, 1, 0, 16, INVALID);
    }
    verify(&[], 8, 1, 0, 8, INVALID);
    verify(
        &std::array::from_fn::<_, 17, _>(|_| valid()),
        8,
        1,
        0,
        72,
        INVALID,
    );
    for keep in [0, 7, 12, 25, usize::MAX] {
        verify(&[valid()], keep, 1, 0, 8, INVALID);
    }
    verify(&[valid()], 8, -1, 0, 8, INVALID);
    verify(&[valid()], 8, 12288, 0, 8, INVALID);
    verify(&[valid()], 8, 1, 2, 8, INVALID);
    verify(&[valid()], 8, 1, 0, usize::MAX, INVALID);
    verify(&[valid(), valid()], 8, 1, 0, 15, TOO_SMALL);
    unsafe {
        assert_eq!(
            aime_beam(ptr::null(), 1, 8, 1, 0, dst.as_mut_ptr(), 8),
            INVALID
        );
        assert_eq!(aime_beam(&valid(), 1, 8, 1, 0, ptr::null_mut(), 8), INVALID);
        assert_eq!(
            aime_beam(&valid(), 1, 8, 1, 0, ptr::null_mut(), 0),
            TOO_SMALL
        );
    }
    assert!(dst.iter().all(|v| *v == SENTINEL));
    let empty = AimeBeamRow {
        count: 0,
        ids: ptr::null(),
        ..valid()
    };
    assert!(run(&[empty], 8, 1, 0).is_empty());
}

#[test]
fn full_groups_skip_ties_but_check_late_hits_invalid_ids_and_tails() {
    let mut scores = vec![0xbc00; VOCAB]; // -1 across the first two groups
    scores[16] = 0x7c00; // non-finite upper bound
    scores[17] = 0x4000; // first-step EOS
    scores[23] = 0x3c00; // last entry of third group
    scores[24] = 0x3800; // tail
    let mut ids: Vec<isize> = (0..25).collect();
    let picks = run(&[row(&scores, &ids, 0.)], 8, 17, 1);
    assert_eq!(
        picks.iter().map(|p| p.token).collect::<Vec<_>>(),
        [23, 24, 0, 1, 2, 3, 4, 5]
    );
    ids[15] = -1;
    let mut dst = [SENTINEL; 8];
    let input = row(&scores, &ids, 0.);
    assert_eq!(
        unsafe { aime_beam(&input, 1, 8, 17, 1, dst.as_mut_ptr(), 8) },
        INVALID
    );
    assert_eq!(dst, [SENTINEL; 8]);
}

#[test]
fn repeated_ids_can_outnumber_the_vocabulary() {
    let scores = vec![0; VOCAB];
    let list = vec![17; VOCAB + 1];
    let picks = run(&[row(&scores, &list, 0.)], 8, 1, 0);
    assert_eq!(picks.len(), 8);
    assert!(picks.iter().all(|p| p.token == 17));
}
