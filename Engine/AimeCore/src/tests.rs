use super::*;
use std::collections::HashSet;

const SENTINEL: AimeTypoHit = AimeTypoHit {
    code: [0xff; 22],
    length: 0xff,
    multiplier: 0xff,
};

// Run through the exported functions, including ownership and byte layout.
struct Owned(*mut c_void);

impl Owned {
    fn from(codes: &[u8]) -> Self {
        // SAFETY: codes is a live slice and no borrow escapes the call.
        let handle = unsafe { aime_typo_create(codes.as_ptr(), codes.len()) };
        assert!(!handle.is_null());
        Self(handle)
    }

    fn probe(&self, input: &[u8], valid: u8, out: &mut [AimeTypoHit]) -> i32 {
        // SAFETY: self owns a live index, and the slice borrows are disjoint.
        unsafe {
            aime_typo_probe(
                self.0,
                input.as_ptr(),
                input.len(),
                valid,
                out.as_mut_ptr(),
                out.len(),
            )
        }
    }
}

impl Drop for Owned {
    fn drop(&mut self) {
        // SAFETY: Owned is not cloned and no query can outlive this borrow.
        unsafe { aime_typo_free(self.0) };
    }
}

#[test]
fn abi_and_invalid_tables() {
    assert_eq!(aime_core_abi_version(), 1);
    assert_eq!(std::mem::offset_of!(AimeTypoHit, length), 22);
    assert_eq!(std::mem::offset_of!(AimeTypoHit, multiplier), 23);
    for bytes in [
        b"".as_slice(),
        b"\n",
        b"\na",
        b"a\n\n",
        b"a\n\nb",
        b"Abc",
        b"a\r\n",
        b"\xff",
        b"a\0b",
        &[b'z'; 23],
    ] {
        // SAFETY: The inputs are well-formed slices, though their data is invalid.
        assert!(unsafe { aime_typo_create(bytes.as_ptr(), bytes.len()) }.is_null());
    }
    // SAFETY: Null and impossible-sized buffers are rejected before any access.
    unsafe {
        assert!(aime_typo_create(ptr::null(), 1).is_null());
        assert!(aime_typo_create(b"x".as_ptr(), usize::MAX).is_null());
        aime_typo_free(ptr::null_mut());
    }
    let _shortest = Owned::from(b"a");
    let _longest = Owned::from(&[b'z'; 22]);
}

#[test]
fn errors_leave_output_untouched() {
    let index = Owned::from(b"aaa\naaa\n");
    let mut out = [SENTINEL; 4];
    for bad in [
        b"".as_slice(),
        b"abc",
        b"abcD",
        b"abc\xff",
        b"ab'c",
        &[b'a'; 22],
    ] {
        assert_eq!(index.probe(bad, 0, &mut out), INVALID);
    }
    assert_eq!(index.probe(b"aaaa", 2, &mut out), INVALID);
    assert_eq!(index.probe(b"aaaa", 0, &mut out[..3]), TOO_SMALL);
    let input = b"aaaa".as_ptr();
    let buffer = out.as_mut_ptr();
    // SAFETY: Valid slice/handle pairs except for invalid structural arguments,
    // checked before creating a slice or copying any results.
    unsafe {
        assert_eq!(
            aime_typo_probe(ptr::null(), input, 4, 0, buffer, 4),
            INVALID
        );
        assert_eq!(
            aime_typo_probe(index.0, ptr::null(), 4, 0, buffer, 4),
            INVALID
        );
        assert_eq!(
            aime_typo_probe(index.0, input, 4, 0, ptr::null_mut(), 4),
            INVALID
        );
        assert_eq!(
            aime_typo_probe(index.0, input, usize::MAX, 0, buffer, 4),
            INVALID
        );
        assert_eq!(
            aime_typo_probe(index.0, input, 4, 0, buffer, usize::MAX),
            INVALID
        );
        assert_eq!(
            aime_typo_probe(index.0, input, 4, 0, ptr::null_mut(), 0),
            TOO_SMALL
        );
        assert_eq!(
            aime_typo_probe(index.0, b"bbbb".as_ptr(), 4, 0, ptr::null_mut(), 0),
            0
        );
    }
    assert_eq!(out, [SENTINEL; 4]);
    assert_eq!(index.probe(b"aaaa", 0, &mut out), 4);
    assert_eq!(out.map(|hit| hit.multiplier), [4, 4, 4, 1]);
    for hit in out {
        assert_eq!(hit.length, 3);
        assert_eq!(&hit.code[..3], b"aaa");
        assert_eq!(&hit.code[3..], &[0; 19]);
    }
}

#[test]
fn copied_table_and_complete_spelling() {
    let mut bytes = b"bacd\ncbad\ndbca\nabcda".to_vec();
    let index = Owned::from(&bytes);
    bytes.fill(0);
    let mut out = [SENTINEL; 5];
    for (valid, expected) in [
        (0, vec![("bacd", 3), ("cbad", 1), ("dbca", 1), ("abcda", 1)]),
        (1, vec![("bacd", 3), ("abcda", 1)]),
    ] {
        assert_eq!(index.probe(b"abcd", valid, &mut out), expected.len() as i32);
        for (hit, (code, weight)) in out.iter().zip(expected) {
            assert_eq!(&hit.code[..usize::from(hit.length)], code.as_bytes());
            assert_eq!(hit.multiplier, weight);
        }
    }
}

// Independent oracle using the Swift implementation's mutable byte operations
// and keyboard coordinates. It shares no packed operations or neighbor table.
fn reference(input: &[u8], valid: bool) -> Vec<(Vec<u8>, u8)> {
    let mut keys = Vec::new();
    for (y, row) in [b"qwertyuiop".as_slice(), b"asdfghjkl", b"zxcvbnm"]
        .iter()
        .enumerate()
    {
        for (x, &key) in row.iter().enumerate() {
            keys.push((key, x * 4 + [0, 1, 3][y], y));
        }
    }
    let mut hits = Vec::new();
    for (i, &key) in input.iter().enumerate() {
        let mut chunk = input.to_vec();
        chunk.remove(i);
        let weight = if chunk.get(i) == Some(&key) { 4 } else { 1 };
        hits.push((chunk, weight));
        let &(_, x, y) = keys.iter().find(|&&(c, _, _)| c == key).unwrap();
        for &(c, a, b) in &keys {
            if c != key && a.abs_diff(x) <= 4 && b.abs_diff(y) <= 1 {
                let mut chunk = input.to_vec();
                chunk[i] = c;
                hits.push((chunk, 1));
            }
        }
        for j in i + 1..input.len().min(i + if valid { 2 } else { 4 }) {
            if input[j] != key {
                let mut chunk = input.to_vec();
                chunk.swap(i, j);
                hits.push((chunk, if j == i + 1 { 3 } else { 1 }));
            }
        }
    }
    for i in 0..=input.len() {
        for c in b'a'..=b'z' {
            let mut chunk = input.to_vec();
            chunk.insert(i, c);
            hits.push((chunk, 1));
        }
    }
    hits
}

#[test]
fn differential_all_lengths_all_keys_and_both_swap_windows() {
    let mut seed = 193u32;
    let mut inputs = vec![
        b"abcdefghijklmnopqrstu".to_vec(),
        b"vwxyz".to_vec(),
        vec![b'a'; 21],
    ];
    for len in 4..=21 {
        inputs.push(
            (0..len)
                .map(|_| {
                    seed = seed.wrapping_mul(1664525).wrapping_add(1013904223);
                    b'a' + ((seed >> 16) % 26) as u8
                })
                .collect(),
        );
    }
    for input in inputs {
        let variants = reference(&input, false);
        for step in [1, 7] {
            let dictionary: HashSet<_> = variants
                .iter()
                .step_by(step)
                .map(|(code, _)| code.as_slice())
                .collect();
            let lines = dictionary.iter().copied().collect::<Vec<_>>().join(&b'\n');
            let index = Owned::from(&lines);
            drop(lines);
            for valid in [false, true] {
                let expected: Vec<_> = reference(&input, valid)
                    .into_iter()
                    .filter(|(code, _)| dictionary.contains(code.as_slice()))
                    .collect();
                let mut out = vec![SENTINEL; expected.len() + 1];
                assert_eq!(
                    index.probe(&input, valid.into(), &mut out),
                    expected.len() as i32
                );
                assert_eq!(out.pop(), Some(SENTINEL));
                for (hit, (code, weight)) in out.into_iter().zip(expected) {
                    assert_eq!(&hit.code[..usize::from(hit.length)], code);
                    assert_eq!(hit.multiplier, weight);
                }
            }
        }
    }
}
