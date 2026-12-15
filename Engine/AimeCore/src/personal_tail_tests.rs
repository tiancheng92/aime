use super::*;

fn index(codes: &[&str]) -> Index {
    let mut bytes = Vec::new();
    let mut offsets = vec![0];
    for code in codes {
        bytes.extend_from_slice(code.as_bytes());
        offsets.push(bytes.len() as u32);
    }
    Index::create(&bytes, &offsets).unwrap()
}

#[test]
fn tails_keep_distinct_exact_and_completion_slots() {
    let raw = index(&[
        "xing",
        "xin",
        "xing",
        "xingq",
        "xinq",
        "xingquexuan",
        "oxing",
        "woxing",
    ]);
    let fuzzy = raw.derive(256).unwrap();
    let hits = raw.tails(Some(&fuzzy), b"woxing", &[], true, 0).0;
    let order: Vec<_> = hits.iter().map(|r| (r.start, r.id, r.missing)).collect();
    assert_eq!(
        order,
        [
            (1, 6, 0),
            (2, 0, 0),
            (2, 2, 0),
            (2, 1, 0),
            (2, 3, 1),
            (2, 4, 1)
        ]
    );
    assert_eq!(hits[3].group, 1);
    // A final g can both complete the raw spelling and collapse into a fuzzy exact reading.
    let raw = index(&["beijing"]);
    let fuzzy = raw.derive(256).unwrap();
    let hits = raw.tails(Some(&fuzzy), b"wobeijin", &[], true, 0).0;
    assert_eq!(hits.len(), 2);
    assert_eq!((hits[0].group, hits[0].missing), (1, 0));
    assert_eq!((hits[1].group, hits[1].missing), (2, 1));
}

#[test]
fn decoded_offsets_preserve_partial_syllables_and_legacy_graphemes() {
    let raw = index(&["xing", "xingq", "xing星", "xing👩‍💻", "ing", "xingabcde"]);
    let hits = raw.tails(None, b"woxing", &[0, 2], false, 0).0;
    assert_eq!(hits.len(), 3);
    assert!(hits.iter().all(|r| r.start == 1 && r.missing == 1));
    let complete = raw.tails(None, b"woxing", &[0, 2], true, 0).0;
    assert_eq!(complete.len(), 4);
    assert_eq!(complete[0].id, 0);
    assert!(raw.tails(None, b"woxing", &[0], true, 0).0.is_empty());
}

#[test]
fn dense_pages_preserve_whole_groups_and_allow_resumption() {
    let raw = index(&["aaaaaaaa"; PAGE_ROWS + 1]);
    let pointer = (&raw as *const Index).cast::<c_void>();
    let mut out = AimePersonalPage {
        rows: ptr::null_mut(),
        count: 0,
        next: 42,
    };
    let query = |key: &[u8], starts: &[u32], complete, first, out: &mut AimePersonalPage| {
        // SAFETY: snapshots and nonoverlapping slices are valid for the call.
        unsafe {
            aime_personal_tail_page(
                pointer,
                ptr::null(),
                key.as_ptr(),
                key.len(),
                starts.as_ptr(),
                starts.len(),
                complete,
                first,
                ptr::null_mut(),
                0,
                out,
            )
        }
    };
    for starts in [&[1][..], &[0, 0], &[0, 4], &[0, 2, 1]] {
        assert_eq!(query(b"abcd", starts, 1, 0, &mut out), INVALID);
    }
    assert_eq!(query(b"ABCD", &[], 1, 0, &mut out), INVALID);
    assert_eq!(query(b"abcd", &[], 2, 0, &mut out), INVALID);
    assert_eq!(query(b"abcd", &[], 1, 2, &mut out), INVALID);
    assert_eq!(out.next, 42);
    let mut first = 0;
    let mut seen = Vec::new();
    loop {
        assert_eq!(query(b"aaaaaaaa", &[], 1, first, &mut out), 0);
        first = out.next as usize;
        if out.count > 0 {
            assert_eq!(out.count as usize, PAGE_ROWS + 1);
            // SAFETY: inspect the returned page before releasing it once.
            let rows = unsafe { slice::from_raw_parts(out.rows, out.count as usize) };
            seen.push(rows[0].start);
            assert!(
                rows.iter()
                    .enumerate()
                    .all(|(i, r)| r.start == rows[0].start && r.id == i as u32)
            );
            // SAFETY: descriptor came from the query just above, no outstanding reads.
            unsafe { aime_personal_tail_free(&mut out) };
            assert!(out.rows.is_null());
        }
        if first == 0 {
            break;
        }
    }
    assert_eq!(seen, [1, 2, 3, 4]);
}

#[test]
fn small_tail_pages_use_the_caller_buffer() {
    let raw = index(&["abcd", "abcde"]);
    let pointer = (&raw as *const Index).cast::<c_void>();
    let mut out = AimePersonalPage {
        rows: ptr::null_mut(),
        count: 0,
        next: 0,
    };
    let mut scratch = [AimePersonalTail {
        start: 0,
        id: 0,
        group: 0,
        missing: 0,
    }; 2];
    // SAFETY: live snapshot, disjoint descriptor and two writable rows.
    let status = unsafe {
        aime_personal_tail_page(
            pointer,
            ptr::null(),
            b"abcd".as_ptr(),
            4,
            ptr::null(),
            0,
            1,
            0,
            scratch.as_mut_ptr(),
            scratch.len(),
            &mut out,
        )
    };
    assert_eq!(status, 0);
    assert!(out.rows.is_null());
    assert_eq!((out.count, out.next), (1, 0));
    assert_eq!((scratch[0].id, scratch[0].missing), (1, 1));
}
