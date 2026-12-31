use super::*;
use std::collections::BTreeMap;

struct Table {
    ids: Vec<i32>,
    scores: Vec<f32>,
    starts: Vec<i32>,
    edges: Vec<u8>,
    targets: Vec<i32>,
    bytes: [i32; 256],
}

impl Table {
    fn new(pieces: &[(&str, i32, f32)]) -> Self {
        let mut table = Self {
            ids: vec![-1],
            scores: vec![f32::NEG_INFINITY],
            starts: vec![0],
            edges: vec![],
            targets: vec![],
            bytes: std::array::from_fn(|i| 1000 + i as i32),
        };
        let mut children = vec![BTreeMap::new()];
        for &(text, id, score) in pieces {
            let mut node = 0;
            for byte in text.bytes() {
                let next = children.len();
                node = *children[node].entry(byte).or_insert(next);
                if node == next {
                    children.push(BTreeMap::new());
                    table.ids.push(-1);
                    table.scores.push(f32::NEG_INFINITY);
                }
            }
            table.ids[node] = id;
            table.scores[node] = score;
        }
        for map in children {
            for (label, target) in map {
                table.edges.push(label);
                table.targets.push(target as i32);
            }
            table.starts.push(table.edges.len() as i32);
        }
        table
    }

    fn raw(&self) -> AimeTokenizerTable {
        AimeTokenizerTable {
            ids: self.ids.as_ptr(),
            scores: self.scores.as_ptr(),
            starts: self.starts.as_ptr(),
            edges: self.edges.as_ptr(),
            targets: self.targets.as_ptr(),
            byte_tokens: self.bytes.as_ptr(),
            nodes: self.ids.len(),
            edge_count: self.edges.len(),
        }
    }

    fn encode(&self, mode: u32, rows: &[&str]) -> Result<Vec<Vec<i32>>, i32> {
        let mut input = Vec::new();
        let mut ends = vec![];
        for row in rows {
            input.extend_from_slice(row.as_bytes());
            ends.push(input.len() as u32);
        }
        let cap = 3 * (input.len() + rows.len());
        let mut out = vec![-9; cap + 1];
        let mut offsets = vec![u32::MAX; rows.len() + 1];
        let got = unsafe {
            aime_tokenize(
                &self.raw(),
                input.as_ptr(),
                input.len(),
                ends.as_ptr(),
                rows.len(),
                mode,
                out.as_mut_ptr(),
                cap,
                offsets.as_mut_ptr(),
            )
        };
        if got < 0 {
            assert!(out.iter().all(|&id| id == -9));
            assert!(offsets.iter().all(|&end| end == u32::MAX));
            return Err(got);
        }
        assert!(out[got as usize..].iter().all(|&id| id == -9));
        assert_eq!(offsets.pop(), Some(u32::MAX));
        assert_eq!(offsets.last().copied(), Some(got as u32));
        let mut start = 0;
        Ok(offsets
            .into_iter()
            .map(|end| {
                let row = out[start..end as usize].to_vec();
                start = end as usize;
                row
            })
            .collect())
    }
}

#[test]
fn global_path_first_tie_duplicate_and_byte_fallback() {
    let t = Table::new(&[
        ("a", 5, -9.),
        ("a", 6, -1.),
        ("b", 7, -1.),
        ("ab", 8, -2.),
        ("bc", 9, -1.),
        ("abc", 10, -4.),
        ("c", 11, -5.),
        ("xy", 12, -2.),
        ("z", 13, -999.),
    ]);
    assert_eq!(
        t.encode(0, &["a", "ab", "abc", "z", "x"]).unwrap(),
        [vec![6], vec![8], vec![6, 9], vec![13], vec![1120]]
    );
    let unknown = "字é🌏\u{301}";
    let expected = unknown
        .bytes()
        .map(|b| 1000 + i32::from(b))
        .collect::<Vec<_>>();
    assert_eq!(
        t.encode(0, &[unknown]).unwrap(),
        std::slice::from_ref(&expected)
    );
    assert_eq!(
        t.encode(1, &[unknown]).unwrap(),
        [[vec![1226, 1150, 1129], expected].concat()]
    );
}

#[test]
fn context_and_candidate_mask_space_splitting_and_exact_chunks() {
    let t = Table::new(&[
        ("a", 5, -1.),
        ("b", 6, -1.),
        ("▁", 7, -1.),
        ("▁a", 8, -1.),
        ("▁b", 9, -1.),
        ("a▁b", 10, 3.),
        ("a b", 11, 3.),
        ("<mask>", 12, 3.),
        ("▁你", 13, 3.),
        ("你", 14, -1.),
    ]);
    let rows = [
        "",
        "a",
        " a",
        "a b",
        "a  b",
        "a<mask><mask>b",
        "<mask>a",
        "a ",
        " ",
        "你",
        "",
    ];
    assert_eq!(
        t.encode(0, &rows).unwrap(),
        [
            vec![],
            vec![5],
            vec![8],
            vec![5, 9],
            vec![5, 7, 9],
            vec![5, 7, 9],
            vec![8],
            vec![5, 7],
            vec![7],
            vec![14],
            vec![]
        ]
    );
    assert_eq!(
        t.encode(1, &rows).unwrap(),
        [
            vec![],
            vec![8],
            vec![8],
            vec![8, 9],
            vec![8, 7, 9],
            vec![8, 7, 9],
            vec![8],
            vec![8, 7],
            vec![7],
            vec![13],
            vec![]
        ]
    );
    assert_eq!(
        t.encode(0, &["a▁b", "a b", "<mask>", "▁你", ""]).unwrap(),
        [vec![5, 9], vec![5, 9], vec![7], vec![13], vec![]]
    );
    let unicode = Table::new(&[
        ("a▁\u{301}b", 1, 0.),
        ("a \u{301}b", 2, 0.),
        ("a<mask>\u{301}b", 3, 0.),
        ("▁▁\u{301}b", 4, 0.),
        ("a\u{600}▁b", 5, 0.),
        ("▁", 6, 0.),
        ("👋", 7, 0.),
        ("▁👋", 8, 0.),
        ("👋▁👋", 9, 1.),
    ]);
    assert_eq!(
        unicode
            .encode(
                0,
                &[
                    "a▁\u{301}b",
                    "a \u{301}b",
                    "a<mask>\u{301}b",
                    "a\u{600}<mask>b",
                    "👋<mask>👋"
                ]
            )
            .unwrap(),
        [vec![1], vec![2], vec![3], vec![5], vec![7, 8]]
    );
    assert_eq!(
        unicode.encode(1, &["▁\u{301}b", " 👋"]).unwrap(),
        [vec![4], vec![8]]
    );
    assert_eq!(
        t.encode(0, &["a 你", "你<mask>", "你<mask>你"]).unwrap(),
        [vec![5, 13], vec![14, 7], vec![14, 13]]
    );
    assert_eq!(t.encode(1, &["你<mask> a"]).unwrap(), [vec![13, 7, 8]]);
    assert!(t.encode(1, &["a b", "你", "<mask>"]).is_ok());
}

#[test]
fn concurrent_replays_reuse_each_threads_working_buffers() {
    let t = Table::new(&[("上", 5, -1.), ("▁", 6, -1.), ("▁上", 7, -1.)]);
    let buffers = || {
        SCRATCH.with_borrow(|s| {
            [
                (s.path.as_ptr() as usize, s.path.capacity()),
                (s.prefixed.as_ptr() as usize, s.prefixed.capacity()),
                (s.tokens.as_ptr() as usize, s.tokens.capacity()),
            ]
        })
    };
    std::thread::scope(|scope| {
        for n in 1..=4 {
            let table = &t;
            scope.spawn(move || {
                let context = "上".repeat(n * 32);
                let replay = || {
                    let batch = table
                        .encode(1, &["已输入的上文: 上", &context, "上 上"])
                        .unwrap();
                    assert_eq!(batch[1].len(), n * 32);
                    assert_eq!(batch[2], [7, 7]);
                    assert_eq!(table.encode(0, &["上"; 12]).unwrap(), vec![vec![5]; 12]);
                };
                replay();
                let initial = buffers();
                for _ in 0..256 {
                    replay();
                    assert_eq!(buffers(), initial);
                }
            });
        }
    });
}

#[test]
fn f32_rounding_and_mandatory_vocabulary_match() {
    // -16777216 - 1 rounds to -16777216 before adding 1. Computing the
    // whole sum in f64 would instead tie and keep the earlier "abc" path.
    let t = Table::new(&[
        ("a", 5, -16_777_216.),
        ("b", 6, -1.),
        ("c", 7, 1.),
        ("abc", 8, -16_777_216.),
    ]);
    assert_eq!(t.encode(0, &["abc"]).unwrap(), [vec![5, 6, 7]]);
    let t = Table::new(&[("x", 5, -1000.), ("xy", 6, -2000.), ("y", 7, -1500.)]);
    assert_eq!(t.encode(0, &["xy", "x"]).unwrap(), [vec![6], vec![5]]);
}

#[test]
fn maximum_expansion_many_rows_and_reused_scratch() {
    let t = Table::new(&[]);
    let size = 65_537;
    let all_spaces = " ".repeat(size);
    let ids = t.encode(1, &[&all_spaces]).unwrap();
    assert_eq!(ids[0].len(), size * 3);
    assert!(ids[0].chunks(3).all(|chunk| chunk == [1226, 1150, 1129]));
    let long = "x".repeat(size);
    assert_eq!(t.encode(1, &[&long]).unwrap()[0].len(), size + 3);
    assert_eq!(
        t.encode(0, &["x"; MAX_ROWS]).unwrap(),
        vec![vec![1120]; MAX_ROWS]
    );
    assert_eq!(
        t.encode(0, &["", "", "x", ""]).unwrap(),
        [vec![], vec![], vec![1120], vec![]]
    );
    assert_eq!(t.encode(0, &[&long, &long]).unwrap()[1].len(), size);
    assert_eq!(t.encode(0, &[""; MAX_ROWS + 1]), Err(INVALID));
}

#[test]
fn visits_only_used_trie_entries_and_rejects_invalid_indices() {
    let mut t = Table::new(&[("a", 5, -1.), ("b", 6, -1.)]);
    t.scores[2] = f32::NAN;
    assert_eq!(t.encode(0, &["a"]).unwrap(), [vec![5]]);
    assert_eq!(t.encode(0, &["a", "b"]), Err(INVALID));
    t.scores[2] = -1.;
    for target in [0, -1, 3, i32::MAX] {
        t.targets[1] = target;
        assert_eq!(t.encode(0, &["a"]).unwrap(), [vec![5]]);
        assert_eq!(t.encode(0, &["ab"]), Err(INVALID));
    }
    t.targets[1] = 2;
    t.ids[2] = -2;
    assert_eq!(t.encode(0, &["b"]), Err(INVALID));
    t.ids[2] = 6;
    t.bytes[120] = -1;
    assert_eq!(t.encode(0, &["a", "x"]), Err(INVALID));
    for invalid in [-1, 3, i32::MAX] {
        t.starts[1] = invalid;
        assert_eq!(t.encode(0, &["a"]), Err(INVALID));
    }
}

#[test]
fn malformed_offsets_utf8_and_insufficient_space_leave_both_outputs_untouched() {
    let t = Table::new(&[]);
    let table = t.raw();
    let call = |raw: &[u8], ends: &[u32], mode: u32, capacity: usize| {
        let mut tokens = [42; 8];
        let mut offsets = [77; 5];
        let status = unsafe {
            aime_tokenize(
                &table,
                raw.as_ptr(),
                raw.len(),
                ends.as_ptr(),
                ends.len(),
                mode,
                tokens.as_mut_ptr(),
                capacity,
                offsets.as_mut_ptr(),
            )
        };
        assert_eq!(tokens, [42; 8]);
        assert_eq!(offsets, [77; 5]);
        status
    };
    assert_eq!(call(b"ab", &[], 0, 8), INVALID);
    assert_eq!(call(b"ab", &[2, 1, 2], 0, 8), INVALID);
    assert_eq!(call(b"ab", &[3, 2], 0, 8), INVALID);
    assert_eq!(call(b"ab", &[1], 0, 8), INVALID);
    assert_eq!(call("字".as_bytes(), &[1, 3], 0, 8), INVALID);
    assert_eq!(call(&[0xff], &[1], 0, 8), INVALID);
    assert_eq!(call(b"ab", &[2], 3, 8), INVALID);
    assert_eq!(call(b"ab", &[1, 2], 0, 1), TOO_SMALL);
    assert_eq!(call(b"ab", &[1, 2], 1, 7), TOO_SMALL);
}

#[test]
fn empty_arrays_and_bad_pointer_contracts() {
    let t = Table::new(&[]);
    let mut table = t.raw();
    table.edges = ptr::null();
    table.targets = ptr::null();
    let mut out = 42;
    unsafe {
        assert_eq!(
            aime_tokenize(
                &table,
                ptr::null(),
                0,
                &0,
                1,
                1,
                ptr::null_mut(),
                0,
                &mut out
            ),
            0
        );
        assert_eq!(out, 0);
        out = 42;
        assert_eq!(
            aime_tokenize(
                &table,
                b"x".as_ptr(),
                1,
                &1,
                1,
                0,
                ptr::null_mut(),
                0,
                &mut out
            ),
            TOO_SMALL
        );
        assert_eq!(
            aime_tokenize(
                ptr::null(),
                ptr::null(),
                0,
                &0,
                1,
                0,
                ptr::null_mut(),
                0,
                &mut out
            ),
            INVALID
        );
        assert_eq!(
            aime_tokenize(
                &table,
                ptr::null(),
                1,
                &1,
                1,
                0,
                ptr::null_mut(),
                0,
                &mut out
            ),
            INVALID
        );
        assert_eq!(
            aime_tokenize(
                &table,
                ptr::null(),
                0,
                ptr::null(),
                1,
                0,
                ptr::null_mut(),
                0,
                &mut out
            ),
            INVALID
        );
        assert_eq!(
            aime_tokenize(
                &table,
                ptr::null(),
                0,
                &0,
                1,
                0,
                ptr::null_mut(),
                1,
                &mut out
            ),
            INVALID
        );
        assert_eq!(
            aime_tokenize(
                &table,
                ptr::null(),
                0,
                &0,
                1,
                0,
                ptr::null_mut(),
                0,
                ptr::null_mut()
            ),
            INVALID
        );
        table.nodes = MAX_TABLE + 1;
        assert_eq!(
            aime_tokenize(
                &table,
                ptr::null(),
                0,
                &0,
                1,
                0,
                ptr::null_mut(),
                0,
                &mut out
            ),
            INVALID
        );
        table.nodes = 1;
        table.edge_count = MAX_TABLE + 1;
        assert_eq!(
            aime_tokenize(
                &table,
                ptr::null(),
                0,
                &0,
                1,
                0,
                ptr::null_mut(),
                0,
                &mut out
            ),
            INVALID
        );
        table.edge_count = 0;
        table.ids = ptr::null();
        assert_eq!(
            aime_tokenize(
                &table,
                ptr::null(),
                0,
                &0,
                1,
                0,
                ptr::null_mut(),
                0,
                &mut out
            ),
            INVALID
        );
    }
    assert_eq!(out, 42);
}

#[test]
fn vime_preserves_whitespace_and_literal_special_tokens() {
    let table = Table::new(&[("a", 3, -1.), ("▁", 4, -1.), ("a▁a", 5, -1.), ("<mask>", 6, -1.)]);
    assert_eq!(
        table.encode(2, &["a", "a a", "  a ", "<mask>"]).unwrap(),
        [vec![3], vec![5], vec![4, 4, 3, 4], vec![6]]
    );
}
