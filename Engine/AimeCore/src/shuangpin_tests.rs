use super::{
    AimeShuangpinUnit as Unit, INVALID, MISS, TOO_SMALL, aime_shuangpin_decode_units as decode,
    aime_shuangpin_pinyin as pinyin, aime_shuangpin_suffix as suffix,
};
use std::ptr;

type Table = [u64; 756];
const SENTINEL: Unit = Unit {
    slot: 999,
    start: 255,
    kind: 255,
};

fn cell(bytes: &[u8], kind: u8) -> u64 {
    let mut buf = [0; 8];
    buf[..bytes.len()].copy_from_slice(bytes);
    buf[6] = bytes.len() as u8;
    buf[7] = kind;
    u64::from_le_bytes(buf)
}

fn fixture() -> Table {
    let mut table = [0; 756];
    table[21 * 28 + 8] = cell(b"zhi", 1); // vi
    table[8 * 28 + 21] = cell(b"zhi", 2); // iv
    table[21 * 28 + 27] = cell(b"zh", 3); // v
    table[14 * 28 + 27] = cell(b"", 3); // o
    table[12 * 28 + 26] = cell(b"ming", 1); // m;
    table[26 * 28 + 12] = cell(b"ming", 2); // ;m
    table[755] = cell(b"ing", 3); // ;
    table[0] = cell(b"zhuang", 1);
    table
}

fn spelling(t: &Table, input: &[u8], complete: u8) -> Result<Vec<u8>, i32> {
    let mut out = [0xff; 577];
    let n = unsafe {
        pinyin(
            t.as_ptr(),
            input.as_ptr(),
            input.len(),
            complete,
            out.as_mut_ptr(),
            576,
        )
    };
    if n < 0 {
        assert_eq!(out, [0xff; 577]);
        Err(n)
    } else {
        assert!(out[n as usize..].iter().all(|&b| b == 0xff));
        Ok(out[..n as usize].to_vec())
    }
}

fn offset(t: &Table, input: &[u8], rest: &[u8]) -> i32 {
    unsafe {
        suffix(
            t.as_ptr(),
            input.as_ptr(),
            input.len(),
            rest.as_ptr(),
            rest.len(),
        )
    }
}

#[test]
fn pairs_swaps_separators_and_partial_ranges() {
    let t = fixture();
    let input = b"'Vi''iV'M;;m'V'o';";
    let mut units = [SENTINEL; 8];
    let n = unsafe {
        decode(
            t.as_ptr(),
            input.as_ptr(),
            input.len(),
            units.as_mut_ptr(),
            7,
        )
    };
    assert_eq!(n, 7);
    assert_eq!(
        units.map(|u| (u.slot, u.start, u.kind)),
        [
            (596, 1, 1),
            (245, 5, 2),
            (362, 8, 1),
            (740, 10, 2),
            (615, 13, 3),
            (419, 15, 3),
            (755, 17, 3),
            (999, 255, 255)
        ]
    );
    assert_eq!(spelling(&t, input, 0).unwrap(), b"zhizhimingmingzhing");
    assert_eq!(spelling(&t, input, 1), Err(MISS));
    assert_eq!(spelling(&t, b"iV'm;", 255).unwrap(), b"zhiming");
    assert_eq!(spelling(&t, b"O", 0).unwrap(), b"");
    assert_eq!(spelling(&t, b"O", 255), Err(MISS));
}

#[test]
fn suffix_uses_only_whole_readings_preserving_raw_offsets() {
    let t = fixture();
    let input = b"''Vi'o''M;'o''";
    for (rest, expected) in [
        (&b"zhiming"[..], 2),
        (b"ming", 8),
        (b"ing", MISS),
        (b"Ming", MISS),
        (b"ziming", MISS),
        (b"longerzhiming", MISS),
        (b"", input.len() as i32),
    ] {
        assert_eq!(offset(&t, input, rest), expected);
    }
    assert_eq!(offset(&t, b"Vi'v", b"zh"), 3);
    assert_eq!(offset(&t, b"Vi'v", b"zhizh"), 0);
    assert_eq!(offset(&t, b"Vi'v", b"h"), MISS);
    assert_eq!(offset(&t, b"o'o", b"a"), MISS);
    assert_eq!(offset(&t, b"xx'vi", b"zhi"), MISS);
    assert_eq!(offset(&t, b"xx'vi", b""), MISS);
    assert_eq!(offset(&t, b"vi'xx", b""), MISS);
    assert_eq!(offset(&t, b"vi", &[b'a'; 1152]), MISS);
    assert_eq!(offset(&t, b"vi", &[b'a'; 1153]), MISS);
}

#[test]
fn zero_output_and_empty_suffix_still_validate_input() {
    let table = fixture();
    let t = table.as_ptr();
    let input = b"'''";
    unsafe {
        assert_eq!(decode(t, input.as_ptr(), 3, ptr::null_mut(), 0), 0);
        assert_eq!(pinyin(t, input.as_ptr(), 3, 1, ptr::null_mut(), 0), 0);
        assert_eq!(suffix(t, input.as_ptr(), 3, ptr::null(), 0), 3);
        assert_eq!(suffix(t, input.as_ptr(), 3, b"a".as_ptr(), 1), MISS);
        assert_eq!(pinyin(t, b"o".as_ptr(), 1, 0, ptr::null_mut(), 0), 0);
        assert_eq!(decode(t, b"o".as_ptr(), 1, ptr::null_mut(), 0), TOO_SMALL);
        assert_eq!(
            pinyin(t, b"vi".as_ptr(), 2, 1, ptr::null_mut(), 0),
            TOO_SMALL
        );
        assert_eq!(suffix(t, b"xx".as_ptr(), 2, ptr::null(), 0), MISS);
    }
}

#[test]
fn inline_capacity_covers_full_pairs_and_partial_at_last_offset() {
    let mut t = fixture();
    let input = [b'A'; 192];
    assert_eq!(spelling(&t, &input, 1).unwrap(), b"zhuang".repeat(96));
    assert_eq!(offset(&t, &input, b"zhuang"), 190);
    t[27] = cell(b"zhuang", 3);
    let alternating = b"'a".repeat(96);
    assert_eq!(spelling(&t, &alternating, 0).unwrap(), b"zhuang".repeat(96));
    assert_eq!(offset(&t, &alternating, b"zhuang"), 191);
    assert_eq!(offset(&t, &alternating[1..], b"zhuang"), 190);
}

#[test]
fn long_input_preserves_offsets_and_rejects_a_bad_tail_atomically() {
    let t = fixture();
    let mut input = b"aa".repeat(256);
    let mut result = vec![SENTINEL; 257];
    let mut joined = vec![0xff; 1536];
    unsafe {
        assert_eq!(
            decode(
                t.as_ptr(),
                input.as_ptr(),
                input.len(),
                result.as_mut_ptr(),
                256
            ),
            256
        );
        assert_eq!(result[255].start, 510);
        assert_eq!(result[256], SENTINEL);
        assert_eq!(
            pinyin(
                t.as_ptr(),
                input.as_ptr(),
                input.len(),
                1,
                joined.as_mut_ptr(),
                joined.len()
            ),
            1536
        );
        assert_eq!(joined, b"zhuang".repeat(256));
        assert_eq!(offset(&t, &input, &joined), 0);
        assert_eq!(offset(&t, &input, b"zhuang"), 510);
        assert_eq!(
            decode(
                t.as_ptr(),
                input.as_ptr(),
                super::MAX_KEYS + 1,
                result.as_mut_ptr(),
                256
            ),
            INVALID
        );
        input.push(b'x');
        result.fill(SENTINEL);
        assert_eq!(
            decode(
                t.as_ptr(),
                input.as_ptr(),
                input.len(),
                result.as_mut_ptr(),
                257
            ),
            MISS
        );
        assert!(result.iter().all(|&unit| unit == SENTINEL));
    }
}

fn assert_failure(table: &Table, input: &[u8], error: i32) {
    let mut out = [SENTINEL; 96];
    let rc = unsafe {
        decode(
            table.as_ptr(),
            input.as_ptr(),
            input.len(),
            out.as_mut_ptr(),
            out.len(),
        )
    };
    assert_eq!(rc, error);
    assert_eq!(out, [SENTINEL; 96]);
    assert_eq!(spelling(table, input, 0), Err(error));
    assert_eq!(offset(table, input, b""), error);
}

#[test]
fn malformed_input_and_visited_slots_only() {
    let mut t = fixture();
    for bad in [&b""[..], b"xx!", b"a1", b"vi#", b"vi\0", b"\xff"] {
        assert_failure(&t, bad, INVALID);
    }
    for missing in [&b"x"[..], b"xx", b"VIxx", b"vix"] {
        assert_failure(&t, missing, MISS);
    }
    for invalid in [
        cell(b"a", 0),
        cell(b"zhi", 3),
        cell(b"zhi", 4),
        cell(b"", 1),
        cell(b"", 2),
        cell(b"a2", 1),
        cell(b"a", 1) | 0xff00,
        7 << 48 | 1 << 56,
        u64::MAX,
    ] {
        t[0] = invalid;
        assert_failure(&t, b"viaa", INVALID);
        assert_eq!(spelling(&t, b"vi", 1).unwrap(), b"zhi");
    }
    t[27] = cell(b"a", 1);
    assert_failure(&t, b"via", INVALID);
}

#[test]
fn invalid_pointers_and_short_buffers_never_write() {
    let table = fixture();
    let t = table.as_ptr();
    let i = b"vivi".as_ptr();
    let mut units = [SENTINEL; 2];
    let mut bytes = [0xff; 6];
    unsafe {
        assert_eq!(decode(t, i, 4, units.as_mut_ptr(), 1), TOO_SMALL);
        assert_eq!(pinyin(t, i, 4, 0, bytes.as_mut_ptr(), 5), TOO_SMALL);
        assert_eq!(decode(ptr::null(), i, 4, units.as_mut_ptr(), 2), INVALID);
        assert_eq!(decode(t, ptr::null(), 4, units.as_mut_ptr(), 2), INVALID);
        assert_eq!(decode(t, i, 4, ptr::null_mut(), 2), INVALID);
        assert_eq!(decode(t, i, 4, units.as_mut_ptr(), usize::MAX), INVALID);
        assert_eq!(pinyin(t, i, 4, 0, ptr::null_mut(), 6), INVALID);
        assert_eq!(pinyin(t, i, usize::MAX, 0, bytes.as_mut_ptr(), 6), INVALID);
        assert_eq!(suffix(t, i, 4, ptr::null(), 1), INVALID);
        assert_eq!(suffix(t, i, 4, i, usize::MAX), INVALID);
    }
    assert_eq!(units, [SENTINEL; 2]);
    assert_eq!(bytes, [0xff; 6]);
}
