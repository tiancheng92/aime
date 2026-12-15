use super::{INVALID, TOO_SMALL, aime_fuzzy_canonical};
use std::ptr;

fn check(input: &str, mask: u32, expected: &str) {
    let mut out = vec![0xa5; input.len() + 1];
    let len = unsafe {
        aime_fuzzy_canonical(
            input.as_ptr(),
            input.len(),
            mask,
            out.as_mut_ptr(),
            input.len(),
        )
    };
    assert_eq!(len, expected.len() as i32, "mask {mask}, input {input}");
    assert_eq!(
        &out[..expected.len()],
        expected.as_bytes(),
        "mask {mask}, input {input}"
    );
    assert!(out[expected.len()..=input.len()].iter().all(|&b| b == 0xa5));
}

#[test]
fn all_masks_match_persisted_bit_order() {
    // Keep the bit values independent of the implementation constants.
    let groups = [
        ("zh", "z", 1),
        ("ch", "c", 2),
        ("sh", "s", 4),
        ("la", "na", 8),
        ("ha", "fa", 16),
        ("hua", "fa", 32),
        ("ang", "an", 64),
        ("eng", "en", 128),
        ("ing", "in", 256),
        ("iang", "ian", 64 | 512),
        ("uang", "uan", 64 | 1024),
    ];
    let input = groups.map(|g| g.0).join("'");
    for mask in 1..=2047 {
        let expected = groups
            .map(|(plain, folded, flags)| {
                if mask & flags != 0 {
                    folded
                } else if plain == "hua" && mask & 16 != 0 {
                    "fua"
                } else {
                    plain
                }
            })
            .join("'");
        check(&input, mask, &expected);
    }
}

#[test]
fn hu_uses_lookahead_and_respects_initials() {
    check(
        "h ho hon hu hua huo hui hun hong hue huv",
        32,
        "h ho hon fu fa fo fei fen feng fue fuv",
    );
    check(
        "huna hune huni huno hunu hunv hunx hun中 hun",
        32,
        "funa fune funi funo funu funv fenx fen中 fen",
    );
    check(
        "zhua chui shun zhong huahong hu ha",
        48,
        "zhua chui shun zhong fafeng fu fa",
    );
    check(
        "zhua chui shun zhong huahong hu ha",
        55,
        "zua cui sun zong fafeng fu fa",
    );
    check("zhhua chhui shhong hhhh", 55, "zhua chui shong ffff");
}

#[test]
fn passes_observe_previous_output() {
    check("hul holg hulv", 8 | 32, "fen feng funv");
    check("hua hong hung huang", 32 | 128 | 1024, "fa fen fen fang");
    check("huang", 1024, "huan");
    check("huang", 32 | 1024, "fang");
    check("huang", 32 | 64, "fan");
    check(
        "iang uang ang angg enggg ingg g ng",
        64 | 128 | 256,
        "ian uan an an en in g ng",
    );
    check("iang uang ang", 512, "ian uang ang");
    check("iang uang ang", 1024, "iang uan ang");
}

#[test]
fn arbitrary_utf8_length_and_overlapping_buffers() {
    check("h", 2047, "f");
    check(
        "ZH👋吕lü\0hūshang・hü xīng e\u{301}h",
        2047,
        "ZH👋吕nü\0fūsan・fü xīng e\u{301}f",
    );
    check(&"👋".repeat(1024), 2047, &"👋".repeat(1024));
    check(&"zh".repeat(2048), 1, &"z".repeat(2048));
    check(&"zhang星".repeat(4097), 65, &"zan星".repeat(4097));
    let mut data = *b"zhang____";
    let start = data.as_mut_ptr();
    assert_eq!(
        unsafe { aime_fuzzy_canonical(start, 5, 65, start.add(1), 8) },
        3
    );
    assert_eq!(&data, b"zzang____");
}

#[test]
fn errors_preserve_output() {
    let cases: &[(&[u8], u32, usize, i32)] = &[
        (b"", 1, 4, INVALID),
        (b"h", 0, 1, INVALID),
        (b"h", 2048, 1, INVALID),
        (b"h", u32::MAX, 1, INVALID),
        (b"zh\xff", 1, 3, INVALID),
        (b"\xe4\xb8", 1, 2, INVALID),
        (b"zh", 1, 1, TOO_SMALL),
        (b"h", 1, 0, TOO_SMALL),
    ];
    let mut dst = [0xa5; 16];
    for &(input, mask, capacity, error) in cases {
        assert_eq!(
            unsafe {
                aime_fuzzy_canonical(
                    input.as_ptr(),
                    input.len(),
                    mask,
                    dst.as_mut_ptr(),
                    capacity,
                )
            },
            error
        );
        assert_eq!(dst, [0xa5; 16]);
    }
    let src = b"h".as_ptr();
    let out = dst.as_mut_ptr();
    unsafe {
        assert_eq!(aime_fuzzy_canonical(ptr::null(), 1, 1, out, 1), INVALID);
        assert_eq!(aime_fuzzy_canonical(src, 1, 1, ptr::null_mut(), 1), INVALID);
        assert_eq!(
            aime_fuzzy_canonical(src, 1, 1, ptr::null_mut(), 0),
            TOO_SMALL
        );
        assert_eq!(aime_fuzzy_canonical(src, 1, 1, out, usize::MAX), INVALID);
        assert_eq!(aime_fuzzy_canonical(src, usize::MAX, 1, out, 1), INVALID);
    }
    assert_eq!(dst, [0xa5; 16]);
}
