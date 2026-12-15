use super::*;

#[test]
fn short_ascii_and_han_match_full_normalization() {
    for scalar in '\u{4e00}'..='\u{9fff}' {
        let text = format!("A{scalar}好\0");
        let bytes = text.as_bytes();
        assert!(Key::simple(bytes));
        assert!(Key::new(bytes) == Key::normalized(&text.nfc().collect::<String>()));
    }
    for bytes in [
        b"\xe4\xb7\xbf".as_slice(),
        b"\xe4\xb8",
        b"\xe5\x7f\x80",
        b"\xe9\xbf\xc0",
        b"\xea\x80\x80",
        "神".as_bytes(),
        "一e\u{301}".as_bytes(),
    ] {
        assert!(!Key::simple(bytes));
        let normalized = String::from_utf8_lossy(bytes).nfc().collect::<String>();
        assert!(Key::new(bytes) == Key::normalized(&normalized));
    }
    let word = "天地玄黄宇";
    assert!(matches!(Key::new(word.as_bytes()), Key::Short(_)));
    assert!(matches!(
        Key::new(format!("{word}a").as_bytes()),
        Key::Long(_)
    ));
}

fn select(filter: *mut c_void, words: &[&[u8]], limit: usize) -> Vec<u32> {
    let mut data = Vec::new();
    let mut rows = Vec::new();
    for &word in words {
        rows.push(Row {
            offset: data.len(),
            length: word.len(),
            suffix_length: 3,
            index: 200 + rows.len() as i32,
        });
        data.extend_from_slice(word);
        data.extend_from_slice(b"xyz");
    }
    let mut out = vec![u32::MAX; limit];
    // SAFETY: live exclusive filter and separate input and output allocations.
    let n = unsafe {
        aime_rows_select(
            filter,
            data.as_ptr(),
            data.len(),
            rows.as_ptr().cast(),
            rows.len(),
            out.as_mut_ptr(),
            limit,
        )
    };
    assert!((0..=limit as i32).contains(&n));
    out.truncate(n as usize);
    out
}

#[test]
fn seeded_canonical_rows_keep_first_position_and_span_pages() {
    let seed = "拼音é";
    // SAFETY: all pointers are borrowed from live arrays; unique owner below.
    unsafe {
        let filter = aime_rows_create(seed.as_ptr(), seed.len(), [6, seed.len()].as_ptr(), 2, 4);
        assert!(!filter.is_null());
        let long = "重复候选应该保持首次出现的序号".as_bytes();
        let words: &[&[u8]] = &[b"e\xcc\x81", "拼音".as_bytes(), long, long, b"A", b"a"];
        assert_eq!(select(filter, words, 2), [2, 4]);
        assert_eq!(select(filter, &[long, b"A", b"a"], 3), [2]);
        assert_eq!(select(filter, &["가".as_bytes(), "가".as_bytes()], 2), [0]);
        assert_eq!(select(filter, &[b"X"], 0), []);
        assert_eq!(select(filter, &[b"X"], 1), [0]);
        aime_rows_free(filter);
    }
}

#[test]
fn malformed_utf8_matches_swift_replacement_and_preserves_boundaries() {
    // SAFETY: no input words, one owner.
    unsafe {
        let filter = aime_rows_create(ptr::null(), 0, ptr::null(), 0, 8);
        assert!(!filter.is_null());
        let words: &[&[u8]] = &[
            b"\xff",
            "�".as_bytes(),
            b"\xe2\x82",
            b"",
            b"\0",
            b"\xff\xff",
            "��".as_bytes(),
            b"",
        ];
        assert_eq!(select(filter, words, words.len()), [0, 3, 4, 5]);
        aime_rows_free(filter);
    }
}

#[test]
fn bad_seed_or_row_offsets_return_errors() {
    let data = b"abcd";
    // SAFETY: the storage itself is valid; only the contained offsets are bad.
    unsafe {
        assert!(aime_rows_create(data.as_ptr(), 4, [3, 2, 4].as_ptr(), 3, 1).is_null());
        assert!(aime_rows_create(data.as_ptr(), 4, [6].as_ptr(), 1, 1).is_null());
        let filter = aime_rows_create(ptr::null(), 0, ptr::null(), 0, 1);
        let row = Row {
            offset: 2,
            length: usize::MAX,
            suffix_length: -1,
            index: 0,
        };
        let mut out = u32::MAX;
        assert_eq!(
            aime_rows_select(
                filter,
                data.as_ptr(),
                4,
                ptr::from_ref(&row).cast(),
                1,
                &mut out,
                1
            ),
            INVALID
        );
        assert_eq!(out, u32::MAX);
        aime_rows_free(filter);
        aime_rows_free(ptr::null_mut());
    }
}
