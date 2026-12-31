use super::*;

fn layout(prefix: usize, base: usize, explicit: usize, mixed: usize, flags: u32) -> AimeMenuLayout {
    AimeMenuLayout {
        imported_prefix: prefix,
        base_end: base,
        explicit_end: explicit,
        mixed_end: mixed,
        flags,
    }
}

fn check(words: &[&str], groups: AimeMenuLayout, limit: usize, expected: &[u32], longest: usize) {
    let mut bytes = Vec::new();
    let mut ends = Vec::new();
    for text in words {
        bytes.extend_from_slice(text.as_bytes());
        ends.push(bytes.len() as u32);
    }
    let mut out = vec![u32::MAX; words.len()];
    let mut length = usize::MAX;
    let count = unsafe {
        aime_menu_merge(
            bytes.as_ptr(),
            bytes.len(),
            ends.as_ptr(),
            ends.len(),
            groups,
            limit,
            out.as_mut_ptr(),
            out.len(),
            &mut length,
        )
    };
    assert_eq!(count, expected.len() as i32);
    assert_eq!(&out[..expected.len()], expected);
    assert!(out[expected.len()..].iter().all(|v| *v == u32::MAX));
    assert_eq!(length, longest);
}

#[test]
fn source_priority_and_winning_actions() {
    let words = [
        "旧", "词", "后", "旧", "显式", "混合", "词", "专业", "input",
    ];
    check(
        &words,
        layout(1, 3, 5, 6, COMPLETE_FIRST),
        20,
        &[3, 4, 1, 5, 7, 2, 8],
        2,
    );
    check(&words, layout(1, 3, 5, 6, 0), 3, &[3, 4, 8], 2);
    check(&words, layout(1, 3, 5, 6, 0), 1, &[3], 1);
    check(&words, layout(1, 3, 5, 6, 0), 0, &[], 0);
    let domain = ["前", "先", "余", "专业", "先", "xian"];
    check(
        &domain,
        layout(1, 3, 3, 3, COMPLETE_FIRST),
        10,
        &[0, 1, 3, 2],
        2,
    );
    check(&domain, layout(1, 3, 3, 3, 0), 10, &[0, 3, 4, 2], 2);
}

#[test]
fn full_pinyin_keeps_the_system_action_and_defers_mixed_variants() {
    let words = ["爱上", "哀伤", "AIS行", "AIS", "AIS航", "爱上", "aishang"];
    let full = layout(0, 2, 2, 5, COMPLETE_FIRST);
    check(&words, full, 1, &[0], 2);
    check(&words, full, 4, &[0, 2, 1, 6], 4);
    check(&words, full, 9, &[0, 2, 1, 3, 4, 6], 4);
    check(&words, layout(0, 2, 2, 5, 0), 4, &[2, 3, 4, 6], 4);
    check(
        &["raw", "K8s", "raw"],
        layout(0, 1, 1, 2, NO_LOCAL_WORD),
        2,
        &[1, 0],
        3,
    );
}

#[test]
fn literal_and_grapheme_boundaries() {
    check(
        &["a", "甲", "a"],
        layout(0, 1, 1, 1, NO_LOCAL_WORD),
        1,
        &[0],
        0,
    );
    check(
        &["A", "很长的词", "a"],
        layout(1, 2, 2, 2, IMPORTED_ENGLISH),
        2,
        &[0, 2],
        1,
    );
    check(
        &["A", "raw", "raw"],
        layout(1, 2, 2, 2, IMPORTED_ENGLISH),
        2,
        &[0, 1],
        1,
    );
    check(
        &["é", "e\u{301}", "👩‍💻🇨🇳", "x"],
        layout(1, 1, 2, 2, 0),
        10,
        &[1, 2, 3],
        2,
    );
    check(&["新", "raw"], layout(0, 0, 0, 1, 0), 9, &[0, 1], 1);
}

#[test]
fn malformed_requests_never_publish_partial_results() {
    let valid = layout(0, 1, 1, 1, 0);
    let mut out = [77; 2];
    let mut size = 99;
    for (bytes, ends, groups, capacity, status) in [
        (&b"ab"[..], [1, 2], valid, 0, TOO_SMALL),
        (b"ab", [2, 1], valid, 2, INVALID),
        ("é".as_bytes(), [1, 2], valid, 2, INVALID),
        (b"a\xff", [1, 2], valid, 2, INVALID),
        (b"ab", [1, 2], layout(2, 1, 1, 1, 0), 2, INVALID),
        (b"ab", [1, 2], layout(0, 1, 1, 2, 0), 2, INVALID),
        (b"ab", [1, 2], layout(0, 1, 1, 1, 8), 2, INVALID),
    ] {
        let result = unsafe {
            aime_menu_merge(
                bytes.as_ptr(),
                bytes.len(),
                ends.as_ptr(),
                ends.len(),
                groups,
                5,
                out.as_mut_ptr(),
                capacity,
                &mut size,
            )
        };
        assert_eq!(result, status);
        assert_eq!(out, [77; 2]);
        assert_eq!(size, 99);
    }
}

#[test]
fn date_expansion_respects_first_alias_and_original_action() {
    let bytes = "xé朔e\u{301}xdate";
    let ends = [1, 3, 6, 9, 10, 14];
    let mut out = [99; 4];
    for (mode, expected) in [(0, [2, 3, 4]), (1, [0, 2, 3])] {
        let n = unsafe {
            aime_menu_expand(
                bytes.as_ptr(),
                bytes.len(),
                ends.as_ptr(),
                ends.len(),
                2,
                4,
                mode,
                ptr::null(),
                None,
                ptr::null_mut(),
                out.as_mut_ptr(),
                out.len(),
            )
        };
        assert_eq!(n, 3);
        assert_eq!(out[..3], expected);
        assert_eq!(out[3], 99);
    }
}

#[test]
fn emoji_reserves_base_text_and_does_not_preview_truncated_rows() {
    unsafe extern "C" fn coverage(context: *mut c_void, i: usize) -> u8 {
        // SAFETY: The caller passes exclusive access to the local counter.
        unsafe {
            *context.cast::<u32>() |= 1 << i;
        }
        u8::from(i != 1)
    }
    // Rows: abcr, extras xcx (owner a), y (owner b), z (owner c), raw r.
    let words = b"abcrxcxyzr";
    let ends: Vec<u32> = (1..=words.len() as u32).collect();
    let mut out = [99; 8];
    let mut seen = 0_u32;
    let call = |owners: &[u32], limit, seen: &mut u32, out: &mut [i32]| unsafe {
        aime_menu_expand(
            words.as_ptr(),
            words.len(),
            ends.as_ptr(),
            ends.len(),
            4,
            limit,
            2,
            owners.as_ptr(),
            Some(coverage),
            ptr::from_mut(seen).cast(),
            out.as_mut_ptr(),
            out.len(),
        )
    };
    let owners = [0, 0, 0, 1, 2];
    assert_eq!(call(&owners, 4, &mut seen, &mut out), 4);
    assert_eq!(out[..4], [0, 4, 1, !3]);
    assert_eq!(seen, 0b011);
    seen = 0;
    assert_eq!(call(&owners, 8, &mut seen, &mut out), 6);
    assert_eq!(out[..6], [0, 4, 1, 2, 8, 3]);
    assert_eq!(seen, 0b111);
    for bad in [[0, 0, 0, 1, 4], [0, 1, 0, 1, 2]] {
        let mut untouched = [77; 8];
        seen = 0;
        assert_eq!(call(&bad, 8, &mut seen, &mut untouched), INVALID);
        assert_eq!(untouched, [77; 8]);
        assert_eq!(seen, 0);
    }
}
