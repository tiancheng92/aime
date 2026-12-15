use super::{INVALID, TOO_SMALL, aime_hints, distance};
use std::ptr;

fn code(s: &str) -> u64 {
    let mut cell = [0; 8];
    cell[..s.len()].copy_from_slice(s.as_bytes());
    cell[6] = s.len() as u8;
    u64::from_le_bytes(cell)
}

fn segment(rows: &[(&str, i64)]) -> Vec<u64> {
    let width = rows[0].0.split(' ').count();
    let mut data = vec![((rows.len() as u64) << 8) | width as u64];
    for (s, weight) in rows {
        assert_eq!(width, s.split(' ').count());
        data.push(*weight as u64);
        data.extend(s.split(' ').map(code));
    }
    data
}

fn run(mode: u32, input: &str, mask: u32, en: u32, data: &[u64]) -> (i32, Vec<u16>) {
    let capacity = data.len() / 3;
    let mut out = vec![u16::MAX; capacity + 1];
    let status = unsafe {
        aime_hints(
            mode,
            input.as_ptr(),
            input.len(),
            mask,
            en,
            data.as_ptr(),
            data.len(),
            out.as_mut_ptr(),
            capacity,
        )
    };
    let n = if mode == 0 || status <= 0 {
        0
    } else {
        status as usize
    };
    assert!(out[n..].iter().all(|&v| v == u16::MAX));
    (status, out[..n].to_vec())
}

#[test]
fn initials_alternates_and_trailing_prefixes() {
    for (reading, text, mask, en, expected) in [
        ("zhong guo", "zhg", 2047, 0, 1),
        ("chong shan", "chsh", 0, 0, 1),
        ("zhong guo", "zhogu", 0, 0, 0),
        ("zhong guo", "zhonggu", 0, 0, 1),
        ("nve lve", "nuelue", 0, 0, 1),
        ("nve lve", "nuelu", 0, 0, 1),
        ("jue qun xue yuan", "jveqvnxveyvan", 0, 0, 1),
        ("ju", "jv", 0, 0, 1),
        ("nu", "nv", 0, 0, 0),
        ("ren ming", "renmin", 0, 0, 1),
        ("ren ming", "renmin", 256, 0, 0),
        ("ren ming", "renm", 256, 0, 1),
        ("eng", "en", 128, 0, 0),
        ("eng", "en", 128, 1, 1),
        ("eng eng", "eneng", 128, 2, 0),
        ("eng eng", "eneng", 128, 1, 1),
        ("zhong", "zong", 1, 0, 0),
    ] {
        assert_eq!(
            run(0, text, mask, en, &segment(&[(reading, 1)])).0,
            expected,
            "{reading}, {text}, {mask}, {en}"
        );
    }
}

#[test]
fn boundaries_keep_each_reading_intact() {
    let a = segment(&[("wei shi", 3), ("wei shen", 2), ("ni hao", 1)]);
    let b = segment(&[("me", 1), ("ma", 2)]);
    let data = [a, b].concat();
    assert_eq!(run(0, "weishenme", 0, 0, &data).0, 1);
    assert_eq!(run(0, "wshm", 0, 0, &data).0, 1);
    assert_eq!(run(0, "weishema", 0, 0, &data).0, 0);
    assert_eq!(run(0, "weihaoma", 0, 0, &data).0, 0);
    assert_eq!(run(0, "nihaoma", 0, 0, &data).0, 1);
    let e = [segment(&[("ni hao", 1)]), segment(&[("eng", 1)])].concat();
    assert_eq!(run(0, "nihaoen", 128, 4, &e).0, 1);
    assert_eq!(run(0, "nihaoen", 128, 2, &e).0, 0);
}

#[test]
fn best_uses_fuzzy_then_transposition_then_weight_then_input_order() {
    let data = segment(&[("za za", 100), ("zhang zhang", -5)]);
    assert_eq!(run(1, "zanzan", 0, 0, &data), (1, vec![0]));
    assert_eq!(run(1, "zanzan", 1 | 64, 0, &data), (1, vec![1]));
    let ties = segment(&[("fan", 2), ("gan", 8), ("ang", 10), ("ang", 10)]);
    assert_eq!(run(1, "agn", 0, 0, &ties), (1, vec![2]));
    let weights = segment(&[("an", i64::MIN), ("an", i64::MAX), ("an", i64::MAX)]);
    assert_eq!(run(1, "an", 0, 0, &weights), (1, vec![1]));
    let no_cap = segment(&[("wu", 1), ("bu", 2), ("du", 3), ("mu", 4), ("fu", 5)]);
    assert_eq!(run(1, "fu", 0, 0, &no_cap), (1, vec![4]));
    assert_eq!(distance(b"abc", b"acb"), 1);
    assert_eq!(distance(b"ca", b"abc"), 3);
    assert_eq!(distance(&[b'a'; 192], &[b'b'; 48]), 192);
}

#[test]
fn bit_distance_matches_scalar_osa() {
    // Independent scalar recurrence, including swaps of neighboring letters.
    fn check(input: &[u8], reading: &[u8]) {
        let mut older = [0u8; super::MAX_JOINED + 1];
        let mut previous: [u8; super::MAX_JOINED + 1] = std::array::from_fn(|j| j as u8);
        let mut current = older;
        for (i, &a) in input.iter().enumerate() {
            current[0] = (i + 1) as u8;
            for (j, &b) in reading.iter().enumerate() {
                let mut cost =
                    (previous[j + 1].min(current[j]) + 1).min(previous[j] + u8::from(a != b));
                if i > 0 && j > 0 && a == reading[j - 1] && input[i - 1] == b {
                    cost = cost.min(older[j - 1] + 1);
                }
                current[j + 1] = cost;
            }
            older = previous;
            previous = current;
        }
        assert_eq!(
            distance(input, reading),
            previous[reading.len()],
            "{input:?}, {reading:?}"
        );
    }

    // Repeated letters and overlapping transpositions exhaustively.
    let words: Vec<Vec<u8>> = (2..256u32)
        .map(|bits| {
            (0..bits.ilog2())
                .map(|i| b'a' + ((bits >> i) & 1) as u8)
                .collect()
        })
        .collect();
    for a in &words {
        for b in &words {
            check(a, b);
        }
    }
    let mut state = 42u32;
    for width in [3, 26] {
        let mut next = || {
            state = state.wrapping_mul(1664525).wrapping_add(1013904223);
            b'a' + ((state >> 16) % width) as u8
        };
        for len in 1..=super::MAX_INPUT {
            let input: Vec<_> = (0..len).map(|_| next()).collect();
            let reading: Vec<_> = (0..super::MAX_JOINED).map(|_| next()).collect();
            check(&input, &reading);
            check(&input, &reading[..1 + len % reading.len()]);
        }
    }
}

#[test]
fn align_backtracks_in_original_order_and_never_accepts_prefixes() {
    let data = [
        segment(&[("a", 9), ("an", 1), ("an", 40)]),
        segment(&[("guo", 1), ("guo", 9)]),
    ]
    .concat();
    assert_eq!(run(2, "anguo", 0, 0, &data), (2, vec![1, 0]));
    for input in ["ang", "angu", "anguoh", "ag", "angg"] {
        assert_eq!(run(2, input, 2047, 0, &data), (0, vec![]));
    }
    let first = [
        segment(&[("a", 0), ("an", 90)]),
        segment(&[("n", 0), ("nn", 10)]),
    ]
    .concat();
    assert_eq!(run(2, "ann", 0, 0, &first), (2, vec![0, 1]));
}

#[test]
fn composed_cap_is_local_and_last_segment_varies_fastest() {
    let three = segment(&[("a", 0), ("b", 0), ("c", 0), ("d", 900)]);
    let two = segment(&[("e", 0), ("f", 0)]);
    // Three by two. Another three would exceed 16, but two still fits.
    let data = [three.clone(), two.clone(), three.clone(), two.clone()].concat();
    assert_eq!(run(3, "cfbf", 0, 0, &data), (4, vec![2, 1, 0, 1]));
    assert_eq!(run(3, "d", 0, 0, &three), (1, vec![0]));
    let sixteen = [two.clone(), two.clone(), two.clone(), two.clone(), two].concat();
    assert_eq!(run(3, "fffff", 0, 0, &sixteen), (5, vec![1, 1, 1, 1, 0]));
    let tie = [
        segment(&[("a", 1), ("ab", 2)]),
        segment(&[("c", 1), ("bc", 2)]),
    ]
    .concat();
    assert_eq!(run(3, "abc", 0, 0, &tie), (2, vec![0, 1]));
    let heavy = [
        segment(&[("a", i64::MIN), ("a", i64::MAX)]),
        segment(&[("a", i64::MAX)]),
    ]
    .concat();
    assert_eq!(run(3, "aa", 0, 0, &heavy), (2, vec![1, 0]));
}

#[test]
fn maximum_dimensions_and_large_reading_sets() {
    let data = segment(&[("zhuang", 1)]).repeat(8);
    let long = "zhuang".repeat(8);
    assert_eq!(run(0, &long, 2047, 255, &data).0, 1);
    assert_eq!(run(2, &long, 0, 0, &data), (8, vec![0; 8]));
    assert_eq!(run(3, &"a".repeat(192), 0, 0, &data), (8, vec![0; 8]));
    assert_eq!(run(0, &"a".repeat(192), 0, 0, &data).0, 0);
    assert_eq!(run(2, &"a".repeat(192), 0, 0, &data).0, 0);
    let mut rows = vec![("a", 3); 1023];
    rows[1022] = ("b", 0);
    assert_eq!(run(1, "b", 0, 0, &segment(&rows)), (1, vec![1022]));
    let mut full = segment(&[("a", 1); 1021]);
    full.extend(segment(&[("b", 2), ("c", 3)]));
    assert_eq!(full.len(), 2048);
    assert_eq!(run(2, "ac", 0, 0, &full), (2, vec![0, 1]));
}

#[test]
fn long_personal_entries_align_across_bitset_boundaries() {
    let data = segment(&[("an", 2), ("a", 1)]).repeat(192);
    assert_eq!(run(2, &"a".repeat(192), 0, 0, &data), (192, vec![1; 192]));
    let data = segment(&[("shuang", 2), ("su", 1)]).repeat(32);
    assert_eq!(run(2, &"shuang".repeat(32), 0, 0, &data), (32, vec![0; 32]));
    assert_eq!(run(2, &"shuang".repeat(31), 0, 0, &data).0, 0);
    for mode in [0, 1, 3] {
        assert_eq!(run(mode, "a", 0, 0, &data).0, INVALID);
    }
}

#[test]
fn alignment_scales_with_the_path_and_keeps_dictionary_order() {
    // An explicit stack of choices must safely handle more characters than
    // a recursive traversal could fit in a worker thread's call stack.
    let n = 65_536;
    let data = segment(&[("hang", 1), ("xing", 2)]).repeat(n);
    let input = "xing".repeat(n);
    assert_eq!(run(2, &input, 0, 0, &data), (n as i32, vec![1; n]));
    let mut rows = vec![("a", 1); n];
    rows[n - 1] = ("b", 1);
    assert_eq!(run(2, "b", 0, 0, &segment(&rows)), (1, vec![u16::MAX]));
    rows.push(("a", 0));
    assert_eq!(run(2, "b", 0, 0, &segment(&rows)).0, INVALID);

    let data = segment(&[("a", 1), ("aa", 1)]).repeat(256);
    let input = "a".repeat(384);
    let expected = [vec![0; 128], vec![1; 128]].concat();
    assert_eq!(run(2, &input, 0, 0, &data), (256, expected));
    assert_eq!(run(2, &(input + "b"), 0, 0, &data), (0, vec![]));
}

#[test]
fn invalid_layouts_alphabets_and_modes_are_rejected() {
    let valid = segment(&[("ni", 1)]);
    let long = valid.repeat(193);
    assert_eq!(run(2, "a", 0, 0, &long).0, 0);
    for mode in [0, 1, 3] {
        assert_eq!(run(mode, "a", 0, 0, &long).0, INVALID);
        assert_eq!(run(mode, &"a".repeat(193), 0, 0, &valid).0, INVALID);
    }
    for data in [
        vec![],
        vec![0],
        vec![0x100, 0],
        vec![0x1],
        vec![0x101, 1],
        vec![0x109, 0],
        vec![u64::MAX, 1, 2],
        vec![0x101, 0, 0],
        vec![0x101, 0, code("N")],
        vec![0x101, 0, code("a") | (1 << 56)],
        vec![0x101, 0, code("a") | 0xff00],
        vec![0x101, 0, 7 << 48],
        vec![0; 2049],
        segment(&[("a", 1), ("a", 2), ("a", 3), ("a1", 4)]),
    ] {
        for mode in 0..=3 {
            assert_eq!(run(mode, "a", 0, 0, &data).0, INVALID);
        }
    }
    for text in ["", "A", "a1", "你", &"a".repeat(193)] {
        assert_eq!(run(0, text, 0, 0, &valid).0, INVALID);
    }
    assert_eq!(run(4, "a", 0, 0, &valid).0, INVALID);
    assert_eq!(run(1, "a", 2048, 0, &valid).0, INVALID);
    assert_eq!(run(1, "a", 0, 2, &valid).0, INVALID);
    assert_eq!(run(1, "a", 0, 0, &valid.repeat(2)).0, INVALID);
    assert_eq!(run(2, "a", 0, 0, &segment(&[("ni hao", 1)])).0, INVALID);
}

#[test]
fn bad_buffers_and_short_outputs_never_publish_partial_choices() {
    let data = segment(&[("a", 1)]).repeat(2);
    let p = data.as_ptr();
    let n = data.len();
    let text = b"aa".as_ptr();
    let mut out = [74u16; 2];
    let dst = out.as_mut_ptr();
    unsafe {
        assert_eq!(aime_hints(0, text, 2, 0, 0, p, n, ptr::null_mut(), 0), 1);
        assert_eq!(aime_hints(2, text, 2, 0, 0, p, n, dst, 1), TOO_SMALL);
        assert_eq!(
            aime_hints(3, text, 2, 0, 0, p, n, ptr::null_mut(), 0),
            TOO_SMALL
        );
        assert_eq!(
            aime_hints(3, text, 2, 0, 0, p, n, ptr::null_mut(), 2),
            INVALID
        );
        assert_eq!(aime_hints(2, ptr::null(), 2, 0, 0, p, n, dst, 2), INVALID);
        assert_eq!(
            aime_hints(2, text, 2, 0, 0, ptr::null(), n, dst, 2),
            INVALID
        );
        assert_eq!(aime_hints(2, text, 2, 0, 0, p, n, dst, usize::MAX), INVALID);
    }
    assert_eq!(out, [74u16; 2]);
}
