use super::*;
use std::mem::MaybeUninit;

#[test]
fn single_key_checks_are_atomic_even_with_a_bad_suffix() {
    let mut state = Composition::default();
    assert!(matches!(state.apply(1, 0, b"a", b""), Some(Change::Edit)));
    for key in [
        b"".as_slice(),
        b"ab",
        b" ",
        b"\x7f",
        b"\xff",
        "你".as_bytes(),
    ] {
        assert!(state.apply(1, 0, key, b"").is_none());
    }
    assert!(state.apply(1, 0, b"b", b"\xff").is_none());
    assert_eq!((state.spelling(), state.caret), ("a", 1));
    assert!(matches!(state.apply(1, 0, b";", b""), Some(Change::Edit)));
    state.navigate(true, Some(1));
    assert!(matches!(state.apply(1, 0, b"b", b""), Some(Change::Edit)));
    assert_eq!((state.query(), state.caret), ("ab;", 2));
}

#[test]
fn reset_clears_segments_and_prefix_and_limits_retained_storage() {
    let mut state = Composition::default();
    state.insert("nihaoma");
    state.choose("你", "haoma");
    state.navigate(true, Some(3));
    assert_eq!(state.query(), "hao");
    let keys = state.keys.as_ptr();
    state.reset();
    assert_eq!(state.keys.as_ptr(), keys);
    assert!(state.segments.is_empty() && state.converted.is_empty());
    assert_eq!((state.query(), state.caret, state.head), ("", 0, 0));
    assert!(!state.prefix);
    assert!(matches!(state.undo(), Change::None));
    state.insert(&"x".repeat(4096));
    state.reset();
    assert_eq!(state.keys.capacity(), 0);
}

#[test]
fn conversion_keeps_keys_and_undo_offsets_across_edits() {
    let mut state = Composition::default();
    state.insert("nihaoma");
    assert!(matches!(state.choose("你", "haoma"), Change::Edit));
    assert!(matches!(state.choose("好👩‍💻", "ma"), Change::Edit));
    assert_eq!(
        (state.converted.as_str(), state.spelling()),
        ("你好👩‍💻", "ma")
    );
    state.delete(true);
    state.insert("e");
    state.navigate(true, Some(0));
    assert!(matches!(state.navigate(true, None), Change::Edit));
    assert_eq!(
        (state.converted.as_str(), state.spelling(), state.caret),
        ("你", "haome", 3)
    );
    state.navigate(true, Some(0));
    state.delete(true);
    assert_eq!((state.spelling(), state.caret), ("nihaome", 2));
    assert!(state.converted.is_empty());
    assert!(matches!(state.choose("你好么", ""), Change::Commit));
    assert_eq!(state.keys, "nihaome");
}

#[test]
fn syllable_query_preserves_the_unqueried_tail_and_skips_separators() {
    let mut state = Composition::default();
    state.insert("xi''an'hao");
    state.navigate(true, Some(7));
    assert_eq!(state.query(), "xi''an");
    assert_eq!(state.consumed("an"), Some(4));
    assert_eq!(state.consumed(""), Some(7));
    assert!(matches!(state.choose("西", "bad"), Change::None));
    assert_eq!(state.query(), "xi''an");
    state.choose("西", "an");
    assert_eq!(state.query(), "an'hao");
    state.navigate(true, Some(2));
    assert_eq!(state.query(), "an");
    state.navigate(false, None);
    assert_eq!(state.query(), "an'hao");
    state.navigate(true, Some(2));
    state.choose("安", "");
    assert_eq!((state.spelling(), state.caret), ("hao", 3));
    assert_eq!(state.converted, "西安");
}

#[test]
fn deletion_at_edges_and_inside_a_segment() {
    let mut s = Composition::default();
    assert!(matches!(s.delete(true), Change::None));
    assert!(matches!(s.delete(false), Change::None));
    s.insert("abz");
    assert!(matches!(s.navigate(true, Some(usize::MAX)), Change::None));
    s.navigate(true, None);
    s.insert("x");
    s.delete(false);
    assert_eq!((s.spelling(), s.caret), ("abx", 3));
    assert!(matches!(s.choose("错", "abx"), Change::None));
    s.choose("词", "x");
    s.delete(true);
    assert_eq!((s.spelling(), s.caret), ("ab", 2));
    assert!(s.segments.is_empty());
    assert!(s.converted.is_empty());
}

#[test]
fn session_abi_rejects_invalid_arguments_and_resets_without_leaking_state() {
    let h = aime_composition_create();
    let mut out = MaybeUninit::<AimePreedit>::uninit();
    let mut send = |op, text: &[u8]| unsafe {
        aime_composition_apply(
            h,
            op,
            0,
            text.as_ptr(),
            text.len(),
            ptr::null(),
            0,
            out.as_mut_ptr(),
        )
    };
    assert_eq!(send(2, b"b;"), 1);
    assert_eq!(send(1, b";"), 0);
    assert_eq!(send(1, b"g"), 1);
    assert_eq!(send(1, b";"), 1);
    assert_eq!(send(1, b"'"), 1);
    assert_eq!(send(1, b";"), 0);
    assert_eq!(send(1, &[0xff]), INVALID);
    assert_eq!(send(2, b"abc"), INVALID);
    assert_eq!(send(66, &[]), INVALID);
    assert_eq!(send(9, "测试".as_bytes()), 3);
    assert_eq!(
        unsafe { aime_composition_consumed(h, b"g;'".as_ptr(), 3) },
        2
    );
    assert_eq!(send(0, &[]), 1);
    // SAFETY: The successful reset wrote a valid view, and no calls mutated it.
    unsafe {
        let view = out.assume_init();
        assert_eq!(
            (view.len, view.head, view.caret, view.converted_len),
            (0, 0, 0, 0)
        );
        assert_eq!(
            aime_composition_apply(h, 1, 0, ptr::null(), 1, ptr::null(), 0, ptr::null_mut()),
            INVALID
        );
        aime_composition_free(h);
    }
}
