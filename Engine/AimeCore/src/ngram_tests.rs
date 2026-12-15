use super::*;
use std::ptr;

const IDS: [i32; 10] = [0, 1, 3, 2, 5, -1, 4, 1, 2, 6];
const IDMAP: [i32; 6] = [i32::MIN, 0, 123, -70, i32::MAX, -7];
const ROWS: usize = 251;

struct Fixture {
    codes: Vec<u8>,
    books: Vec<u16>,
}

impl Fixture {
    fn new() -> Self {
        let codes = (0..ROWS * 16)
            .map(|i| (i / 16 + 31 * (i % 16)) as u8)
            .collect();
        let mut books: Vec<u16> = (0..16384).map(|i| (i as u16).wrapping_mul(4723)).collect();
        // Include both signed zeros and NaN payloads without loading as floats.
        books[..8].copy_from_slice(&[0, 0x8000, 0x7c00, 0xfc00, 0x7e01, 0x7c01, 0xffff, 0x0001]);
        Self { codes, books }
    }

    fn raw(&self) -> AimeNGramTable {
        AimeNGramTable {
            idmap: IDMAP.as_ptr(),
            codes: self.codes.as_ptr(),
            codebooks: self.books.as_ptr(),
            vocab_size: IDMAP.len(),
            rows: ROWS,
            codes_len: self.codes.len(),
        }
    }

    fn verify(&self, mode: u32, ids: &[i32], prefix: usize, markers: &[i32], row_ids: &[i32]) {
        let n = row_ids.len() * 64;
        let mut dst = vec![0xabba; n + 1];
        let rc = unsafe {
            aime_ngram(
                &self.raw(),
                mode,
                ids.as_ptr(),
                ids.len(),
                prefix,
                markers.as_ptr(),
                markers.len(),
                dst.as_mut_ptr(),
                n,
            )
        };
        assert_eq!(rc, n as i32);
        assert_eq!(dst[n], 0xabba);
        for (index, &row) in row_ids.iter().enumerate() {
            for lane in 0..64 {
                let expected = if row < 0 {
                    0
                } else {
                    let p = lane / 4;
                    let code = self.codes[row as usize * 16 + p] as usize;
                    self.books[1024 * p + 4 * code + lane % 4]
                };
                assert_eq!(
                    dst[index * 64 + lane],
                    expected,
                    "row {index} source {row} lane {lane}"
                );
            }
        }
    }
}

// Expected row IDs below use an independent wrapping signed-64-bit reference.
#[test]
fn context_marker_resets_overlap_and_bucket_padding() {
    let t = Fixture::new();
    let mut rows = [-1; 64];
    rows[..20].copy_from_slice(&[
        -1, -1, 10, 10, 108, 70, -1, -1, -1, -1, 11, 218, 240, 98, 217, 51, 6, 168, -1, -1,
    ]);
    t.verify(0, &IDS, 4, &[5, 8, 7, 7, 99, -1], &rows);
    t.verify(0, &IDS, 4, &[5, 7, 8], &rows);
    rows[10..].fill(-1);
    for m in [&[][..], &[-1, 5], &[9, 5], &[10, 5], &[i32::MAX, 5]] {
        t.verify(0, &IDS, 4, m, &rows);
    }
    t.verify(
        0,
        &IDS,
        4,
        &[0, 3, 1],
        &[
            8, 200, 217, 51, 108, 180, 6, 168, 6, 245, 151, 36, 240, 173, 249, 16, 93, 147, -1, -1,
        ],
    );
    t.verify(0, &IDS[..2], 2, &[], &[-1; 4]);
    t.verify(0, &[0; 256], 2, &[], &[-1; 512]);
}

#[test]
fn decoder_four_rows_use_only_prefix() {
    let t = Fixture::new();
    for (prefix, expected) in [
        (2, [199, 43, 208, 143]),
        (3, [66, 176, 208, 186]),
        (4, [112, 72, 208, 5]),
        (10, [248, 61, 208, 27]),
    ] {
        t.verify(1, &IDS, prefix, &[], &expected);
        t.verify(1, &IDS[..prefix], prefix, &[], &expected);
    }
}

#[test]
fn pq16_bits_sequential_repeated_and_arbitrary_rows() {
    let t = Fixture::new();
    let mut ids = (0..ROWS as i32).collect::<Vec<_>>();
    t.verify(2, &ids, 0, &[], &ids);
    ids.resize(4096, 0);
    let mut seed = 0x751b4813u32;
    for i in &mut ids {
        seed = seed.wrapping_mul(1664525).wrapping_add(1013904223);
        *i = (seed % ROWS as u32) as i32;
    }
    t.verify(2, &ids, 0, &[], &ids);
    t.verify(2, &[0, 1, 1, 0], 0, &[], &[0, 1, 1, 0]);
}

#[test]
fn validates_every_row_and_output_size_before_writing() {
    let t = Fixture::new();
    let mut out = vec![0xaaaa; 257 * 128];
    let mut check =
        |mode: u32, ids: &[i32], prefix: usize, markers: &[i32], cap: usize, status: i32| {
            assert_eq!(
                unsafe {
                    aime_ngram(
                        &t.raw(),
                        mode,
                        ids.as_ptr(),
                        ids.len(),
                        prefix,
                        markers.as_ptr(),
                        markers.len(),
                        out.as_mut_ptr(),
                        cap,
                    )
                },
                status
            );
            assert!(out.iter().all(|&v| v == 0xaaaa));
        };
    check(2, &[0, 1, -1], 0, &[], 192, INVALID);
    check(2, &[0, 1, ROWS as i32], 0, &[], 192, INVALID);
    check(2, &[0], 1, &[], 64, INVALID);
    check(2, &[], 0, &[], 0, INVALID);
    check(2, &[0; 4097], 0, &[], 128, INVALID);
    check(2, &[0], 0, &[], 65, INVALID);
    check(2, &[0], 0, &[], 63, TOO_SMALL);
    check(2, &[0], 0, &[1], 64, INVALID);
    check(1, &IDS, 4, &[1], 256, INVALID);
    check(1, &IDS, 4, &[], 255, TOO_SMALL);
    check(1, &IDS, 4, &[], 257, INVALID);
    check(0, &IDS, 1, &[], 1280, INVALID);
    check(0, &IDS, 11, &[], 1280, INVALID);
    check(0, &IDS, 4, &[0; 13], 1280, INVALID);
    check(0, &IDS, 4, &[], 257 * 128, INVALID);
    check(0, &IDS, 4, &[], 1279, TOO_SMALL);
    check(0, &IDS, 4, &[], 1281, INVALID);
    check(0, &[0; 257], 2, &[], 256 * 128, INVALID);
    check(0, &[0], 2, &[], 256, INVALID);
    check(3, &IDS, 4, &[], 1280, INVALID);
}

#[test]
fn corrupt_descriptors_and_invalid_pointers_leave_output_intact() {
    let t = Fixture::new();
    let mut out = [0xabcd; 256];
    let ids = IDS.as_ptr();
    let mut bad = |table: *const AimeNGramTable| {
        assert_eq!(
            unsafe {
                aime_ngram(
                    table,
                    1,
                    ids,
                    IDS.len(),
                    2,
                    ptr::null(),
                    0,
                    out.as_mut_ptr(),
                    256,
                )
            },
            INVALID
        );
    };
    bad(ptr::null());
    for value in [0, u32::MAX as usize + 1, usize::MAX] {
        bad(&AimeNGramTable {
            rows: value,
            ..t.raw()
        });
        bad(&AimeNGramTable {
            vocab_size: value,
            ..t.raw()
        });
    }
    bad(&AimeNGramTable {
        codes_len: t.codes.len() - 1,
        ..t.raw()
    });
    bad(&AimeNGramTable {
        codes_len: t.codes.len() + 1,
        ..t.raw()
    });
    bad(&AimeNGramTable {
        idmap: ptr::null(),
        ..t.raw()
    });
    bad(&AimeNGramTable {
        codes: ptr::null(),
        ..t.raw()
    });
    bad(&AimeNGramTable {
        codebooks: ptr::null(),
        ..t.raw()
    });
    unsafe {
        assert_eq!(
            aime_ngram(
                &t.raw(),
                0,
                ids,
                2,
                2,
                ptr::null(),
                1,
                out.as_mut_ptr(),
                256
            ),
            INVALID
        );
        assert_eq!(
            aime_ngram(
                &t.raw(),
                1,
                ptr::null(),
                2,
                2,
                ptr::null(),
                0,
                out.as_mut_ptr(),
                256
            ),
            INVALID
        );
        assert_eq!(
            aime_ngram(&t.raw(), 1, ids, 2, 2, ptr::null(), 0, ptr::null_mut(), 256),
            INVALID
        );
        assert_eq!(
            aime_ngram(
                &t.raw(),
                1,
                ids,
                2,
                2,
                ptr::null(),
                0,
                out.as_mut_ptr(),
                usize::MAX
            ),
            INVALID
        );
        assert_eq!(
            aime_ngram(&t.raw(), 1, ids, 2, 2, ptr::null(), 0, ptr::null_mut(), 0),
            TOO_SMALL
        );
    }
    assert_eq!(out, [0xabcd; 256]);
}
