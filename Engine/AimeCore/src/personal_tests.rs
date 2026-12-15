use super::*;

struct Snapshot(*mut c_void);

impl Drop for Snapshot {
    fn drop(&mut self) {
        // SAFETY: This is the only owner. Scoped readers have all returned.
        unsafe { aime_personal_free(self.0) }
    }
}

// SAFETY: Readers only use the immutable C lookup. The sole owner cannot be
// dropped until all references from thread::scope have expired.
unsafe impl Sync for Snapshot {}

impl Snapshot {
    fn create(codes: &[impl AsRef<[u8]>]) -> Self {
        let mut bytes = Vec::new();
        let mut offsets = vec![0];
        for code in codes {
            bytes.extend_from_slice(code.as_ref());
            offsets.push(bytes.len() as u32);
        }
        // SAFETY: The temporary buffers cover the declared lengths exactly.
        let raw = unsafe {
            aime_personal_create(bytes.as_ptr(), bytes.len(), offsets.as_ptr(), offsets.len())
        };
        assert!(!raw.is_null());
        // Destroy the source material before the first read.
        bytes.fill(0);
        offsets.fill(u32::MAX);
        Self(raw)
    }

    fn lookup(&self, key: &[u8], mode: u8, out: &mut [u32]) -> i32 {
        let buffer = if out.is_empty() {
            ptr::null_mut()
        } else {
            out.as_mut_ptr()
        };
        // SAFETY: The live owner and non-overlapping slices cover the entire call.
        unsafe { aime_personal_lookup(self.0, key.as_ptr(), key.len(), mode, buffer, out.len()) }
    }

    fn expect(&self, key: &[u8], mode: u8, ids: &[u32]) {
        let n = ids.len();
        let mut out = vec![u32::MAX; n + 1];
        assert_eq!(self.lookup(key, mode, &mut []), n as i32);
        if n > 0 {
            assert_eq!(self.lookup(key, mode, &mut out[..n - 1]), n as i32);
            assert!(out.iter().all(|&x| x == u32::MAX));
        }
        assert_eq!(self.lookup(key, mode, &mut out[..n]), n as i32);
        assert_eq!(out[n], u32::MAX);
        assert_eq!(&out[..n], ids, "mode={mode}, key={key:?}");
    }
}

#[test]
fn exact_completion_and_longest_strict_prefix_keep_all_ids() {
    let index = Snapshot::create(&[
        "abcde", "a", "abcd", "ab", "b", "abcde", "abcd", "abcdef", "abc", "abcdeea", "a", "zz",
        "z", "abcdf", "abcdz",
    ]);
    index.expect(b"abcde", 0, &[0, 5]);
    index.expect(b"a", 0, &[1, 10]);
    index.expect(b"abcde", 1, &[0, 5, 9, 7]);
    index.expect(b"a", 1, &[1, 10, 3, 8, 2, 6, 0, 5, 9, 7, 13, 14]);
    index.expect(b"z", 1, &[12, 11]);
    index.expect(b"zz", 1, &[11]);
    index.expect(b"abcd", 2, &[]);
    index.expect(b"abcdef", 2, &[0, 5, 2, 6]);
    index.expect(b"abcdefg", 2, &[7, 0, 5, 2, 6]);
    index.expect(b"abcdzz", 2, &[14, 2, 6]);
    index.expect(b"abcdff", 2, &[13, 2, 6]);
    index.expect(b"abcdez", 2, &[0, 5, 2, 6]);
    for mode in 0..=2 {
        index.expect(b"zzzzz", mode, &[]);
    }
}

#[test]
fn empty_snapshot_bad_offsets_and_invalid_queries() {
    // SAFETY: All non-null arrays have the stated lengths. The invalid structural
    // inputs below must be rejected before dereferencing any malformed pointer.
    unsafe {
        let empty = Snapshot(aime_personal_create(ptr::null(), 0, [0].as_ptr(), 1));
        assert!(!empty.0.is_null());
        for mode in 0..=2 {
            empty.expect(b"hello", mode, &[]);
        }
        for offsets in [
            vec![],
            vec![1],
            vec![0],
            vec![0, 0, 4],
            vec![0, 4, 4],
            vec![1, 4],
            vec![0, 3, 2, 4],
            vec![0, 3],
            vec![0, 5],
            vec![0, u32::MAX, 4],
        ] {
            assert!(
                aime_personal_create(b"abcd".as_ptr(), 4, offsets.as_ptr(), offsets.len())
                    .is_null()
            );
        }
        let p = b"abcd".as_ptr();
        let offsets = [0, 4];
        let off = offsets.as_ptr();
        let unaligned = off.cast::<u8>().add(1).cast::<u32>();
        assert!(aime_personal_create(ptr::null(), 4, off, 2).is_null());
        assert!(aime_personal_create(p, 4, ptr::null(), 2).is_null());
        assert!(aime_personal_create(p, 4, unaligned, 2).is_null());
        assert!(aime_personal_create(p, usize::MAX, off, 2).is_null());
        assert!(aime_personal_create(p, 4, off, usize::MAX).is_null());
        assert!(aime_personal_create(ptr::null(), 0, off, 2).is_null());
        aime_personal_free(ptr::null_mut());

        let index = Snapshot::create(&["abcd"]);
        let mut out = [u32::MAX; 2];
        // A valid concatenation must also have valid boundaries per code.
        assert!(aime_personal_create("星a".as_ptr(), 4, [0, 1, 4].as_ptr(), 3).is_null());
        for bad in [b"".as_slice(), b"ab\xffd"] {
            assert!(aime_personal_create(bad.as_ptr(), bad.len(), off, 2).is_null());
            assert_eq!(index.lookup(bad, 0, &mut out), INVALID);
        }
        assert_eq!(index.lookup(b"abcd", 3, &mut out), INVALID);
        let buffer = out.as_mut_ptr();
        let misaligned = buffer.cast::<u8>().add(1).cast::<u32>();
        assert_eq!(
            aime_personal_lookup(ptr::null(), p, 4, 0, buffer, 2),
            INVALID
        );
        assert_eq!(
            aime_personal_lookup(index.0, ptr::null(), 4, 0, buffer, 2),
            INVALID
        );
        assert_eq!(
            aime_personal_lookup(index.0, p, 4, 0, ptr::null_mut(), 1),
            INVALID
        );
        assert_eq!(
            aime_personal_lookup(index.0, p, 4, 0, misaligned, 1),
            INVALID
        );
        assert_eq!(
            aime_personal_lookup(index.0, p, usize::MAX, 0, buffer, 2),
            INVALID
        );
        assert_eq!(
            aime_personal_lookup(index.0, p, 4, 0, buffer, usize::MAX),
            INVALID
        );
        assert_eq!(out, [u32::MAX; 2]);
    }
}

#[test]
fn mixed_legacy_codes_preserve_byte_order_and_original_ids() {
    let index = Snapshot::create(&[
        "xq",
        "xQ2星",
        "x",
        "xQ2星光",
        "x!",
        "xQ2星",
        "x~",
        "星",
        "xyz",
        "xQ2昙",
    ]);
    index.expect(b"x", 1, &[2, 4, 9, 1, 5, 3, 0, 8, 6]);
    index.expect("xQ2星".as_bytes(), 0, &[1, 5]);
    index.expect("xQ2星光a".as_bytes(), 2, &[3, 1, 5]);
    index.expect("星".as_bytes(), 1, &[7]);
}

#[test]
fn one_byte_legacy_prefixes_keep_all_subgroups_sorted() {
    let index = Snapshot::create(&["Az", "Ba", "A", "Aa", "A!", "Az", "~z", "{a", "~", "~星"]);
    index.expect(b"A", 1, &[2, 4, 3, 0, 5]);
    index.expect(b"B", 1, &[1]);
    index.expect(b"~", 1, &[8, 6, 9]);
    index.expect(b"{", 1, &[7]);
    index.expect(b"Az", 0, &[0, 5]);
}

#[test]
fn live_readers_are_independent_of_replacements() {
    let first = Snapshot::create(&["hello", "helloworld", "hello"]);
    std::thread::scope(|scope| {
        for _ in 0..4 {
            scope.spawn(|| {
                for _ in 0..100 {
                    first.expect(b"helloworld", 2, &[0, 2]);
                }
            });
        }
        for _ in 0..20 {
            let newer = Snapshot::create(&["helloworld", "hello"]);
            newer.expect(b"helloworld", 2, &[1]);
        }
    });
    first.expect(b"hello", 1, &[0, 2, 1]);
}

#[test]
fn long_prefix_ladder_and_dense_buckets() {
    let ladder: Vec<_> = (1..=160).rev().map(|n| vec![b'a'; n]).collect();
    let ids: Vec<_> = (1..=156).collect();
    let index = Snapshot::create(&ladder);
    index.expect(&[b'a'; 160], 2, &ids);
    let dense = Snapshot::create(&vec!["a"; 100_000]);
    dense.expect(b"a", 0, &(0..100_000).collect::<Vec<_>>());
    dense.expect(b"a", 2, &[]);
}

#[test]
fn differential_against_unsorted_scan() {
    let mut codes = Vec::new();
    for a in b'a'..=b'z' {
        codes.push(vec![a]);
        for b in b'a'..=b'z' {
            codes.push(vec![a, b]);
        }
    }
    let mut seed = 0x53beef_u32;
    for n in 0..3000 {
        let mut code = Vec::new();
        for _ in 0..(n % 19) + 1 {
            seed = seed.wrapping_mul(1664525).wrapping_add(1013904223);
            code.push(b'a' + ((seed >> 16) % 5) as u8);
        }
        if n % 3 == 0 {
            codes.push(code.clone());
        }
        codes.push(code);
    }
    codes.reverse();
    let index = Snapshot::create(&codes);
    for input in codes.iter().step_by(43) {
        let mut extended = input.clone();
        extended.extend_from_slice(b"zy");
        for key in [input.as_slice(), &extended, &input[..input.len().min(3)]] {
            for mode in 0..=2 {
                let mut rows: Vec<_> = codes
                    .iter()
                    .enumerate()
                    .filter(|(_, word)| match mode {
                        0 => word.as_slice() == key,
                        1 => word.starts_with(key),
                        _ => word.len() >= 4 && word.len() < key.len() && key.starts_with(word),
                    })
                    .collect();
                // A stable reference sort leaves equal codes in original order.
                rows.sort_by(|(_, a), (_, b)| {
                    if mode == 2 {
                        b.len().cmp(&a.len())
                    } else {
                        a.cmp(b)
                    }
                });
                let expected: Vec<_> = rows.iter().map(|(id, _)| *id as u32).collect();
                index.expect(key, mode, &expected);
            }
        }
    }
}

#[test]
fn derived_index_owns_rows_and_preserves_ids_for_all_masks() {
    let readings = [
        "xingquexuan",
        "xinque",
        "xinquexuan",
        "zhongguo",
        "zongguo",
        "xQ2星",
        "huai",
        "hun",
        "xiang",
        "xin",
        "xing",
        "lin",
        "ning",
        "huan",
        "shen",
        "seng",
    ];
    let raw = Snapshot::create(&readings);
    for mask in 1..=2047 {
        // SAFETY: raw stays live and immutable until the end of the loop.
        let derived = Snapshot(unsafe { personal::aime_personal_derive(raw.0, mask) });
        assert!(!derived.0.is_null());
        let rows: Vec<_> = readings
            .iter()
            .map(|s| {
                let mut bytes = s.as_bytes().to_vec();
                fuzzy::canonical(&mut bytes, mask).to_vec()
            })
            .collect();
        let reference = Snapshot::create(&rows);
        for key in [b"x".as_slice(), b"hu", b"z", b"n", b"s"] {
            let mut expected = [0; 16];
            let n = reference.lookup(key, 1, &mut expected);
            derived.expect(key, 1, &expected[..n as usize]);
        }
    }
    // SAFETY: live snapshots or null (invalid); only the derived owner is retained.
    unsafe {
        assert!(personal::aime_personal_derive(ptr::null(), 1).is_null());
        assert!(personal::aime_personal_derive(raw.0, 0).is_null());
        assert!(personal::aime_personal_derive(raw.0, 2048).is_null());
        let retained = Snapshot(personal::aime_personal_derive(raw.0, 256));
        drop(raw);
        retained.expect(b"xin", 0, &[9, 10]);
        assert!(personal::aime_personal_derive(retained.0, 1).is_null());
    }
}
