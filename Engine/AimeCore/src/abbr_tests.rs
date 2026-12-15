use super::*;

fn packed(code: &str) -> u32 {
    code.bytes().fold(0, |result, byte| {
        (result << 5)
            | if byte == b';' {
                27
            } else {
                u32::from(byte - b'a' + 1)
            }
    })
}

struct Owned(*mut c_void);

// SAFETY: The test shares the immutable index only under scoped borrows.
unsafe impl Sync for Owned {}

impl Drop for Owned {
    fn drop(&mut self) {
        // SAFETY: The sole owning pointer is released after the last borrow.
        unsafe { aime_abbr_free(self.0) };
    }
}

impl Owned {
    fn new(rows: &[(&str, u8)], table: &[(&str, &str)]) -> Self {
        let mut bytes = Vec::new();
        let mut offsets = vec![0];
        let mut counts = Vec::new();
        for &(code, count) in rows {
            bytes.extend_from_slice(code.as_bytes());
            offsets.push(bytes.len() as u32);
            counts.push(count);
        }
        let (syllables, keys): (Vec<_>, Vec<_>) =
            table.iter().map(|&(s, k)| (packed(s), packed(k))).unzip();
        // SAFETY: All buffers are allocated for their stated lengths. The
        // helper drops them before the first query to check snapshot ownership.
        let raw = unsafe {
            aime_abbr_create(
                bytes.as_ptr(),
                bytes.len(),
                offsets.as_ptr(),
                offsets.len(),
                counts.as_ptr(),
                syllables.as_ptr(),
                keys.as_ptr(),
                table.len(),
            )
        };
        assert!(!raw.is_null());
        Self(raw)
    }

    fn lookup(
        &self,
        query: &[u8],
        starts: &[u32],
        matched: &mut u32,
        output: &mut [u32],
        all: u8,
    ) -> i32 {
        let out = if output.is_empty() {
            ptr::null_mut()
        } else {
            output.as_mut_ptr()
        };
        // SAFETY: Live owner and disjoint borrows cover this synchronous call.
        unsafe {
            aime_abbr_lookup(
                self.0,
                query.as_ptr(),
                query.len(),
                starts.as_ptr(),
                starts.len(),
                matched,
                out,
                output.len(),
                all,
            )
        }
    }

    fn expect(&self, query: &[u8], starts: &[u32], start: u32, ids: &[u32]) {
        let mut output = vec![u32::MAX; ids.len() + 1];
        for (all, capacity) in [
            (1, 0),
            (1, ids.len().saturating_sub(1)),
            (1, ids.len()),
            (0, 3),
            (0, 0),
        ] {
            let mut matched = u32::MAX;
            output.resize(capacity + 1, u32::MAX);
            output.fill(u32::MAX);
            let n = self.lookup(query, starts, &mut matched, &mut output[..capacity], all);
            let count = if all == 1 {
                ids.len()
            } else {
                ids.len().min(capacity)
            };
            assert_eq!(
                n, count as i32,
                "query={query:?}, all={all}, cap={capacity}"
            );
            assert_eq!(matched, if count == 0 { u32::MAX } else { start });
            let written = if count <= capacity { count } else { 0 };
            assert_eq!(&output[..written], &ids[..written]);
            assert!(output[written..].iter().all(|&id| id == u32::MAX));
        }
    }
}

#[test]
fn full_and_partial_readings_first_allowed_tail_and_ordinals() {
    let index = Owned::new(
        &[
            ("qiaodanzhishi", 4),
            ("qiaodanzhishi", 0),
            ("", 4),
            ("qiao'shi", 2),
            ("qiaodanzhishi", 4),
            ("danzhishi", 3),
            ("niqiaodanzhishi", 5),
            ("danzhishi", 1),
            ("qiaodanzhishi", 13),
            ("中文", 2),
            ("qiaodanzhishi", 3),
        ],
        &[
            ("qiao", "qiao"),
            ("dan", "dan"),
            ("zhi", "zhi"),
            ("shi", "shi"),
            ("ni", "ni"),
        ],
    );
    for keys in ["qdzs", "qiaodzs", "qiaodanzhis"] {
        index.expect(keys.as_bytes(), &[0], 0, &[0, 4]);
    }
    index.expect(b"nqdzs", &[0, 1, 2], 0, &[6]);
    index.expect(b"nqdzs", &[1, 2], 1, &[0, 4]);
    index.expect(b"nqdzs", &[2], 2, &[5]);
    index.expect(b"xqdzs", &[0, 1, 2], 1, &[0, 4]);
    index.expect(b"xqdzs", &[0], 0, &[]);
    index.expect(b"qdzs", &[], 0, &[]);
    for miss in [
        "qiaodanzhishi",
        "qdz",
        "qzs",
        "qdzx",
        "qzdshi",
        "qdzss",
        "qd",
    ] {
        index.expect(miss.as_bytes(), &[0], 0, &[]);
    }
}

#[test]
fn choose_exact_count_longest_split_before_double_pinyin_mapping() {
    let rows = [("xianan", 2), ("xianan", 3)];
    // Two units permit xian + an and xia + nan. Three require xi + an + an.
    let mut table = [
        ("xi", "xi"),
        ("xia", "xa"),
        ("xian", "x;"),
        ("an", "an"),
        ("nan", "na"),
    ];
    let index = Owned::new(&rows, &table);
    index.expect(b"x;a", &[0], 0, &[0]);
    index.expect(b"x;an", &[0], 0, &[]);
    index.expect(b"xaa", &[0], 0, &[1]);
    index.expect(b"xna", &[0], 0, &[]);
    table[2].1 = "";
    let unsupported = Owned::new(&rows, &table);
    unsupported.expect(b"xna", &[0], 0, &[]);
    unsupported.expect(b"x;a", &[0], 0, &[]);
    unsupported.expect(b"xaa", &[0], 0, &[1]);
    // The longest candidate is invalid at the next unit; a shorter split succeeds.
    let shorter = Owned::new(&rows[..1], &[("xian", "x;"), ("xia", "xa"), ("nan", "na")]);
    shorter.expect(b"xna", &[0], 0, &[0]);
}

#[test]
fn dense_collisions_maximum_reading_and_parallel_readers() {
    let longest = "a".repeat(72);
    let dense = Owned::new(&vec![(longest.as_str(), 12); 120], &[("aaaaaa", "aaaaaa")]);
    let expected: Vec<_> = (0..120).collect();
    dense.expect(&[b'a'; 72], &[0], 0, &[]);
    dense.expect(&[b'a'; 11], &[0], 0, &[]);
    dense.expect(&[b'a'; 12], &[0], 0, &expected);
    dense.expect(&[b'a'; 4096], &[0, 100, 4024, 4025, 4030], 4025, &expected);
    std::thread::scope(|scope| {
        for _ in 0..4 {
            scope.spawn(|| dense.expect(&[b'a'; 71], &[0], 0, &expected));
        }
        let newer = Owned::new(&[("aaaaaa", 2)], &[("aaa", "b;")]);
        newer.expect(b"b;b", &[0], 0, &[0]);
    });
}

#[test]
fn ffi_empty_arrays_invalid_codes_offsets_tables_and_starts() {
    let none = ptr::null();
    // SAFETY: Nonempty buffers are backed by live arrays except structural
    // errors that must be rejected before a slice is created.
    unsafe {
        let raw = aime_abbr_create(none, 0, [0].as_ptr(), 1, none, ptr::null(), ptr::null(), 0);
        assert!(!raw.is_null());
        Owned(raw).expect(b"qdzs", &[0], 0, &[]);
        aime_abbr_free(ptr::null_mut());
        let data = b"aaaa".as_ptr();
        let counts = [2, 2];
        let mappings = [1, 2];
        let create = |offsets: &[u32], syllables: &[u32], keys: &[u32]| {
            assert_eq!(syllables.len(), keys.len());
            aime_abbr_create(
                data,
                4,
                offsets.as_ptr(),
                offsets.len(),
                counts.as_ptr(),
                syllables.as_ptr(),
                keys.as_ptr(),
                keys.len(),
            )
        };
        for offsets in [&[][..], &[1, 4], &[0, 5, 4], &[0, 3], &[0, 5]] {
            assert!(create(offsets, &mappings, &mappings).is_null());
        }
        for bad in [0, 32, 28, u32::MAX, 1 << 30] {
            assert!(create(&[0, 4], &[bad], &[1]).is_null());
            if bad != 0 {
                assert!(create(&[0, 4], &[1], &[bad]).is_null());
            }
        }
        assert!(create(&[0, 4], &[1, 1], &[1, 2]).is_null());
        let p = mappings.as_ptr();
        assert!(aime_abbr_create(data, 4, [0, 4].as_ptr(), 2, none, p, p, 2).is_null());
        assert!(aime_abbr_create(data, 4, p, usize::MAX, none, p, p, 2).is_null());
        assert!(aime_abbr_create(data, usize::MAX, p, 2, none, p, p, 2).is_null());
        assert!(aime_abbr_create(data, 4, p, 2, counts.as_ptr(), p, p, usize::MAX).is_null());
    }
    let index = Owned::new(&[("aaaa", 2)], &[("aa", "aa")]);
    let mut matched = 99;
    let mut out = [77];
    for bad in [b"".as_slice(), b"a'a", b"Aaa", b"a\xffa", b"a\0a", b"aa1"] {
        assert_eq!(index.lookup(bad, &[0], &mut matched, &mut out, 1), INVALID);
    }
    for starts in [&[0, 0][..], &[1, 0], &[0, 3], &[u32::MAX]] {
        assert_eq!(
            index.lookup(b"aaa", starts, &mut matched, &mut out, 0),
            INVALID
        );
    }
    assert_eq!(
        index.lookup(b"aaa", &[0], &mut matched, &mut out, 2),
        INVALID
    );
    // SAFETY: Invalid NULL and overflowing arguments are checked before use.
    unsafe {
        let query = b"aaa".as_ptr();
        let starts = [0];
        let p = starts.as_ptr();
        let w = out.as_mut_ptr();
        assert_eq!(
            aime_abbr_lookup(index.0, query, 3, p, 1, ptr::null_mut(), w, 1, 0),
            INVALID
        );
        assert_eq!(
            aime_abbr_lookup(index.0, query, 3, ptr::null(), 1, &mut matched, w, 1, 0),
            INVALID
        );
        assert_eq!(
            aime_abbr_lookup(index.0, query, 3, p, 1, &mut matched, w, usize::MAX, 1),
            INVALID
        );
        assert_eq!(
            aime_abbr_lookup(index.0, query, 3, p, 1, &mut matched, ptr::null_mut(), 1, 0),
            INVALID
        );
    }
    assert_eq!(matched, 99);
    assert_eq!(out, [77]);
}

// A literal string implementation of the Swift rules. It deliberately has
// no trie, packing, masks, position bitsets or buckets in common with Rust.
fn reference_units<'a>(
    code: &str,
    count: usize,
    table: &[(&str, &'a str)],
) -> Option<Vec<&'a str>> {
    if count == 0 {
        return code.is_empty().then(Vec::new);
    }
    for len in (1..=code.len().min(6)).rev() {
        if let Some(&(_, key)) = table
            .iter()
            .find(|&&(syllable, _)| syllable == &code[..len])
            && let Some(mut rest) = reference_units(&code[len..], count - 1, table)
        {
            rest.insert(0, key);
            return Some(rest);
        }
    }
    None
}

fn reference_match(typed: &str, units: &[&str]) -> bool {
    let Some((unit, rest)) = units.split_first() else {
        return typed.is_empty();
    };
    (1..=unit.len()).any(|n| {
        typed
            .strip_prefix(&unit[..n])
            .is_some_and(|tail| reference_match(tail, rest))
    })
}

#[test]
fn differential_ambiguous_readings_and_allowed_starts() {
    let readings = [
        "a", "aa", "an", "ang", "na", "nan", "n", "ga", "gan", "gang", "ba", "ban",
    ];
    let mut seed = 963u32;
    let mut next = || {
        seed = seed.wrapping_mul(1664525).wrapping_add(1013904223);
        (seed >> 16) as usize
    };
    let mut data = Vec::new();
    for i in 0..240 {
        let n = 2 + i % 5;
        let code: String = (0..n).map(|_| readings[next() % readings.len()]).collect();
        data.push((code, n as u8));
    }
    let rows: Vec<_> = data.iter().map(|(code, n)| (code.as_str(), *n)).collect();
    for layout in [
        readings,
        [
            "aa", "ab", "a;", "ag", "na", "nn", "", "ga", "gn", "g;", "ba", "bn",
        ],
    ] {
        let table: Vec<_> = readings.into_iter().zip(layout).collect();
        let index = Owned::new(&rows, &table);
        let expected: Vec<_> = rows
            .iter()
            .enumerate()
            .filter_map(|(id, &(code, count))| {
                let units = reference_units(code, usize::from(count), &table)?;
                if units.contains(&"") {
                    return None;
                }
                let length: usize = units.iter().map(|unit| unit.len()).sum();
                Some((id as u32, units, length))
            })
            .collect();
        for (_, units, _) in &expected {
            let mut query = "b".repeat(next() % 4);
            for &unit in units {
                query.push_str(&unit[..1 + next() % unit.len()]);
            }
            let starts: Vec<_> = (0..query.len() as u32).step_by(1 + next() % 2).collect();
            let mut ids = Vec::new();
            let mut matched = 0;
            for &start in &starts {
                let typed = &query[start as usize..];
                for &(id, ref parts, length) in &expected {
                    if typed.len() >= 3 && typed.len() < length && reference_match(typed, parts) {
                        ids.push(id);
                    }
                }
                if !ids.is_empty() {
                    matched = start;
                    break;
                }
            }
            index.expect(query.as_bytes(), &starts, matched, &ids);
        }
    }
}
