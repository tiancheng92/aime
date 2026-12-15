use super::*;
use std::ptr;

fn merge(values: &[&str], base: usize, flags: u32) -> Result<Vec<u32>, i32> {
    let mut bytes = vec![];
    let ends: Vec<_> = values
        .iter()
        .map(|s| {
            bytes.extend_from_slice(s.as_bytes());
            bytes.len() as u32
        })
        .collect();
    let mut out = [u32::MAX; 65];
    let n = unsafe {
        aime_completion_merge(
            bytes.as_ptr(),
            bytes.len(),
            ends.as_ptr(),
            ends.len(),
            base,
            flags,
            out.as_mut_ptr(),
            64,
        )
    };
    if n < 0 {
        return Err(n);
    }
    assert!(out[n as usize..].iter().all(|&i| i == u32::MAX));
    Ok(out[..n as usize].to_vec())
}

struct Catalog {
    data: Vec<u8>,
    items: Vec<AimeTerminalItem>,
}

impl Catalog {
    fn new(values: &[&str]) -> Self {
        let mut data = vec![0; 20];
        data[..4].copy_from_slice(&MAGIC.to_le_bytes());
        data[16..20].copy_from_slice(&16384u32.to_le_bytes());
        let mut positions = HashMap::new();
        let mut items = vec![];
        let mut put = |s: &str| {
            *positions.entry(s.to_owned()).or_insert_with(|| {
                let pos = data.len() as u32;
                data.extend((s.len() as u32).to_le_bytes());
                data.extend(s.as_bytes());
                data.resize(data.len().next_multiple_of(4), 0);
                pos
            })
        };
        for (i, value) in values.iter().enumerate() {
            let detail = put(if i % 2 == 0 { "说明甲" } else { "说明乙" });
            items.push(AimeTerminalItem {
                value: put(value),
                detail,
            });
        }
        let n = data.len() as u32;
        data[4..8].copy_from_slice(&n.to_le_bytes());
        Self { data, items }
    }

    fn filter(&self, prefix: &str, tail: &str, cap: usize) -> Result<Vec<u32>, i32> {
        let mut out = vec![u32::MAX; cap + 1];
        let n = unsafe {
            aime_completion_filter(
                self.data.as_ptr(),
                self.data.len(),
                self.items.as_ptr(),
                self.items.len(),
                prefix.as_ptr(),
                prefix.len(),
                tail.as_ptr(),
                tail.len(),
                out.as_mut_ptr(),
                cap,
            )
        };
        assert_eq!(out[cap], u32::MAX);
        if n < 0 {
            return Err(n);
        }
        assert!(out[n as usize..].iter().all(|&i| i == u32::MAX));
        out.truncate(n as usize);
        Ok(out)
    }
}

fn suffix(value: &str, prefix: &str, tail: &str) -> i32 {
    unsafe {
        aime_completion_suffix(
            value.as_ptr(),
            value.len(),
            prefix.as_ptr(),
            prefix.len(),
            tail.as_ptr(),
            tail.len(),
        )
    }
}

#[test]
fn merge_retains_dynamic_positions_and_normalizes_only_one_long_equals() {
    let values = [
        "--color=",
        "--color",
        "script",
        "-s=",
        "--color",
        "--color=",
        "-s",
        "-s=",
        "script",
        "--color==",
        "run",
        "run",
        "--new=",
        "--new",
        "-",
        "",
    ];
    assert_eq!(merge(&values, 4, 0), Ok(vec![3, 6, 7, 9, 11, 12]));
    assert_eq!(merge(&values, 4, 1), Ok(vec![3, 6, 9, 11]));
    assert_eq!(merge(&["", "", "abc", "", "ABC"], 1, 0), Ok(vec![2, 4]));
    assert_eq!(merge(&["--key=", "--key=", "--key"], 3, 0), Ok(vec![]));
    assert_eq!(merge(&[], 0, 1), Ok(vec![]));
    assert_eq!(merge(&["--color=", "--color", "中文"], 1, 1), Ok(vec![]));
    assert_eq!(merge(&["目录", "file"], 1, 0), Ok(vec![1]));
}

#[test]
fn static_and_dynamic_size_transitions_match_reference_set() {
    let pool = [
        "",
        "one",
        "two",
        "--two=",
        "--two",
        "-two=",
        "-two",
        "--three==",
        "--three=",
        "--three",
        "bin/",
        "bin",
        "-",
        "--=",
        "--",
        "-z",
    ];
    let mut seed = 0xe2873859u32;
    for base in [0, 1, 7, 8, 12, 15, 16, 17, 63, 64, 97, 1024] {
        for dynamic in [0, 1, 4, 5, 7, 8, 16, 64] {
            let values: Vec<_> = (0..base + dynamic)
                .map(|_| {
                    seed ^= seed << 13;
                    seed ^= seed >> 17;
                    seed ^= seed << 5;
                    pool[(seed as usize) % pool.len()]
                })
                .collect();
            for flags in [0, 1] {
                let mut seen = HashSet::new();
                let mut expected = vec![];
                for (i, &value) in values.iter().enumerate() {
                    let key = if value.starts_with("--") {
                        value.strip_suffix('=').unwrap_or(value)
                    } else {
                        value
                    };
                    if seen.insert(key) && i >= base && (flags == 0 || value.starts_with('-')) {
                        expected.push((i - base + 1) as u32);
                    }
                }
                assert_eq!(merge(&values, base, flags), Ok(expected));
            }
        }
    }
    let mut values = vec!["--same="; 16384 + 64];
    values[16384 + 63] = "--last";
    assert_eq!(merge(&values, 16384, 1), Ok(vec![64]));
    assert_eq!(merge(&["a"; 65], 0, 0), Ok(vec![1]));
    assert_eq!(merge(&["a"; 16385], 16385, 0), Err(INVALID));
}

#[test]
fn raw_filter_values_preserve_first_detail_and_never_use_merge_keys() {
    let packed = Catalog::new(&[
        "--config=",
        "--config",
        "--config=",
        "--confirm",
        "config",
        "--config",
        "--",
        "",
        "目录/",
    ]);
    assert_eq!(packed.filter("", "", 9), Ok(vec![1, 2, 4, 5, 7, 9]));
    assert_eq!(packed.filter("--", "", 9), Ok(vec![1, 2, 4]));
    assert_eq!(packed.filter("--c", "ig", 9), Ok(vec![1, 2]));
    assert_eq!(packed.filter("--c", "ig=", 9), Ok(vec![1]));
    assert_eq!(packed.filter("--conf", "ig", 9), Ok(vec![]));
    assert_eq!(packed.filter("--config", "", 9), Ok(vec![1]));
    assert_eq!(packed.filter("--CONF", "", 0), Ok(vec![]));
    assert_eq!(packed.filter("", "", 5), Err(TOO_SMALL));
    assert_eq!(packed.filter("目", "", 0), Err(TOO_SMALL));
    assert_eq!(packed.filter("目", "", 1), Ok(vec![9]));
    assert_eq!(Catalog::new(&[]).filter("", "", 0), Ok(vec![]));
}

#[test]
fn filter_and_suffix_share_gap_and_separator_rules() {
    for (value, prefix, tail, expected) in [
        ("--config=", "--c", "ig", 6),
        ("--config=", "--c", "ig=", 6),
        ("--config=", "--conf", "ig", REJECT),
        ("--config=", "--config", "", 1),
        ("-color=", "-c", "or", 5),
        ("name=", "n", "me", REJECT),
        ("name=", "n", "me=", 4),
        ("bin/", "b", "n", 3),
        ("bin/", "b", "in", REJECT),
        ("bin/", "b", "n/", 3),
        ("bin/", "b", "/", 3),
        ("bin/", "bin", "", 1),
        ("bin//", "b", "n/", REJECT),
        ("bingo", "bi", "go", 3),
        ("bingo", "bi", "ngo", REJECT),
        ("bingo", "BI", "o", REJECT),
        ("bingo", "", "bingo", REJECT),
        ("bingo", "bingo", "", REJECT),
        ("", "", "", REJECT),
        ("a中文b", "a", "b", 7),
        ("x🌏y", "x", "y", 5),
        ("a b", "a", "b", 2),
    ] {
        assert_eq!(
            suffix(value, prefix, tail),
            expected,
            "{value} {prefix} {tail}"
        );
        let indices = if expected > 0 { vec![1] } else { vec![] };
        assert_eq!(
            Catalog::new(&[value, value]).filter(prefix, tail, 2),
            Ok(indices)
        );
    }
    assert_eq!(suffix("中文路径/", "中", "径"), 10);
    assert_eq!(suffix("中文路径/", "中文路", "径"), REJECT);
}

#[test]
fn many_interned_items_keep_original_order_after_inline_overflow() {
    let names: Vec<_> = (0..8192).map(|i| format!("--key{i:04}")).collect();
    let values: Vec<_> = names
        .iter()
        .chain(names.iter().rev())
        .map(String::as_str)
        .collect();
    let catalog = Catalog::new(&values);
    assert_eq!(catalog.filter("--", "", 8192), Ok((1..=8192).collect()));
    assert_eq!(catalog.filter("--key000", "", 10), Ok((1..=10).collect()));
    assert_eq!(
        catalog.filter("--key", "00", 100),
        Ok((1..=8192).step_by(100).collect())
    );
    assert_eq!(catalog.filter("--", "", 32), Err(TOO_SMALL));
}

#[test]
fn rejects_bad_offsets_headers_and_truncated_cards() {
    let mut packed = Catalog::new(&["--a"]);
    let value = packed.items[0].value;
    for bad in [0, 16, 21, u32::MAX, packed.data.len() as u32] {
        packed.items[0].value = bad;
        assert_eq!(packed.filter("", "", 1), Err(INVALID));
    }
    packed.items[0].value = value;
    let detail = packed.items[0].detail;
    packed.items[0].detail = 16;
    assert_eq!(packed.filter("", "", 1), Err(INVALID));
    packed.items[0].detail = detail;
    for pos in [0, 4, value as usize, detail as usize] {
        let old = packed.data[pos..pos + 4].to_vec();
        packed.data[pos..pos + 4].copy_from_slice(&u32::MAX.to_le_bytes());
        assert_eq!(packed.filter("", "", 1), Err(INVALID));
        packed.data[pos..pos + 4].copy_from_slice(&old);
    }
}

#[test]
fn invalid_counts_lengths_and_pointers() {
    let mut dst = 13;
    let bytes = b"ab".as_ptr();
    let p = Catalog::new(&["abc"]);
    let run = |ends: &[u32], base, flags, cap| unsafe {
        aime_completion_merge(
            bytes,
            2,
            ends.as_ptr(),
            ends.len(),
            base,
            flags,
            ptr::null_mut(),
            cap,
        )
    };
    assert_eq!(run(&[], 0, 0, 0), INVALID);
    assert_eq!(run(&[1], 0, 0, 0), INVALID);
    assert_eq!(run(&[3, 2], 0, 0, 0), INVALID);
    assert_eq!(run(&[2, 1, 2], 0, 0, 0), INVALID);
    assert_eq!(run(&[2], 2, 0, 0), INVALID);
    assert_eq!(run(&[2], 0, 3, 0), INVALID);
    assert_eq!(run(&[2], 0, 0, 0), TOO_SMALL);
    assert_eq!(run(&[2], 0, 0, 1), INVALID);
    unsafe {
        assert_eq!(
            aime_completion_merge(ptr::null(), 0, ptr::null(), 0, 0, 0, ptr::null_mut(), 0),
            0
        );
        assert_eq!(
            aime_completion_merge(ptr::null(), 2, &2, 1, 0, 0, &mut dst, 1),
            INVALID
        );
        assert_eq!(
            aime_completion_merge(bytes, 2, ptr::null(), 1, 0, 0, &mut dst, 1),
            INVALID
        );
        assert_eq!(
            aime_completion_merge(bytes, 2, &2, 1, 0, 0, &mut dst, usize::MAX),
            INVALID
        );
        assert_eq!(
            aime_completion_filter(
                p.data.as_ptr(),
                p.data.len(),
                ptr::null(),
                1,
                ptr::null(),
                0,
                ptr::null(),
                0,
                &mut dst,
                1
            ),
            INVALID
        );
        assert_eq!(
            aime_completion_filter(
                p.data.as_ptr(),
                p.data.len(),
                p.items.as_ptr(),
                1,
                ptr::null(),
                0,
                ptr::null(),
                0,
                ptr::null_mut(),
                0
            ),
            TOO_SMALL
        );
        assert_eq!(
            aime_completion_suffix(ptr::null(), 4, ptr::null(), 0, ptr::null(), 0),
            INVALID
        );
        assert_eq!(
            aime_completion_suffix(bytes, 2, ptr::null(), 1, ptr::null(), 0),
            INVALID
        );
        assert_eq!(
            aime_completion_suffix(bytes, 2, ptr::null(), 0, ptr::null(), 1),
            INVALID
        );
        assert_eq!(
            aime_completion_suffix(bytes, 2, ptr::null(), 0, ptr::null(), 0),
            2
        );
    }
    assert_eq!(dst, 13);
}

#[test]
fn selected_value_uses_first_canonically_equal_occurrence() {
    fn find(catalog: &Catalog, value: &str) -> i32 {
        unsafe {
            aime_completion_find(
                catalog.data.as_ptr(),
                catalog.data.len(),
                catalog.items.as_ptr(),
                catalog.items.len(),
                value.as_ptr(),
                value.len(),
            )
        }
    }
    let mut data = Catalog::new(&["--key=", "--key", "--key", "", "path/"]);
    assert_eq!(find(&data, "--key="), 1);
    assert_eq!(find(&data, "--key"), 2);
    assert_eq!(find(&data, ""), 4);
    assert_eq!(find(&data, "path"), REJECT);
    assert_eq!(find(&data, "path/"), 5);
    assert_eq!(find(&data, "目录"), REJECT);
    assert_eq!(find(&Catalog::new(&[]), "name"), REJECT);
    let unicode = Catalog::new(&["first", "K", "K", "last"]);
    assert_eq!(find(&unicode, "first"), 1);
    assert_eq!(find(&unicode, "K"), 2);
    assert_eq!(find(&unicode, "last"), 4);
    data.items[1].value = 16;
    assert_eq!(find(&data, "--key"), INVALID);
    assert_eq!(find(&data, "--key="), 1);
    data.data[0] = 0;
    assert_eq!(find(&data, "--key="), INVALID);
    unsafe {
        assert_eq!(
            aime_completion_find(ptr::null(), 20, ptr::null(), 0, ptr::null(), 0),
            INVALID
        );
        assert_eq!(
            aime_completion_find(
                unicode.data.as_ptr(),
                unicode.data.len(),
                ptr::null(),
                1,
                ptr::null(),
                0
            ),
            INVALID
        );
        assert_eq!(
            aime_completion_find(
                unicode.data.as_ptr(),
                unicode.data.len(),
                ptr::null(),
                0,
                ptr::null(),
                1
            ),
            INVALID
        );
    }
}

fn local(
    names: &[&str],
    prefix: &str,
    tail: &str,
    flags: u32,
    capacity: usize,
) -> Result<Vec<u32>, i32> {
    let mut bytes = vec![];
    let ends: Vec<_> = names
        .iter()
        .map(|name| {
            bytes.extend_from_slice(name.as_bytes());
            bytes.len() as u32
        })
        .collect();
    let mut out = vec![u32::MAX; capacity + 1];
    let n = unsafe {
        aime_completion_local(
            bytes.as_ptr(),
            bytes.len(),
            ends.as_ptr(),
            ends.len(),
            prefix.as_ptr(),
            prefix.len(),
            tail.as_ptr(),
            tail.len(),
            flags,
            out.as_mut_ptr(),
            capacity,
        )
    };
    assert_eq!(out[capacity], u32::MAX);
    if n < 0 {
        return Err(n);
    }
    assert!(out[n as usize..].iter().all(|&i| i == u32::MAX));
    out.truncate(n as usize);
    Ok(out)
}

#[test]
fn local_validates_unicode_before_returning_original_positions() {
    let values = [
        "",
        "-branch",
        "main",
        "main",
        "ab-._/:+,09XY",
        "a=b",
        "https://host",
        "x y",
        "a|b",
        "目录",
        "目录=1",
        "🚀",
        "a；",
        "目录;",
        "x\0y",
    ];
    assert_eq!(local(&values, "", "", 0, 16), Ok(vec![3, 5, 10]));
    assert_eq!(local(&values, "", "", 1, 16), Ok(vec![2, 3, 5, 10]));
    assert_eq!(local(&values, "目", "", 0, 16), Ok(vec![10]));
    assert_eq!(local(&values, "-", "", 0, 16), Ok(vec![]));
    assert_eq!(local(&values, "-", "", 1, 16), Ok(vec![2]));
}

#[test]
fn local_directory_adds_exactly_one_slash_before_continuation() {
    let values = ["bin", "bin/", "binocular", "-bin"];
    assert_eq!(local(&values, "bin", "", 2, 6), Ok(vec![1, 3]));
    assert_eq!(local(&values, "bin/", "", 2, 6), Ok(vec![]));
    assert_eq!(local(&values, "b", "n", 2, 6), Ok(vec![1]));
    assert_eq!(local(&values, "b", "in", 2, 6), Ok(vec![]));
    assert_eq!(local(&values, "b", "n/", 2, 6), Ok(vec![1]));
    assert_eq!(local(&values, "b", "n/", 0, 6), Ok(vec![2]));
    assert_eq!(local(&values, "-b", "n", 3, 6), Ok(vec![4]));
    assert_eq!(
        local(
            &["目录", "目录/", "-中文", "中=文", "x://目录"],
            "bin",
            "X",
            2,
            6
        ),
        Ok(vec![])
    );
    let max = "a".repeat(255);
    assert_eq!(
        local(&[&max, &"a".repeat(256)], &max, "", 2, 2),
        Ok(vec![1])
    );
}

#[test]
fn local_directories_match_materialized_slashes_at_each_cursor_position() {
    let names = [
        "bin",
        "bin/",
        "bin//",
        "/",
        "bin/lib",
        "目录/",
        "café",
        "cafe\u{301}/",
    ];
    for prefix in [
        "", "b", "bin", "bin/", "bin//", "目", "目录", "café", "cafe",
    ] {
        for tail in ["", "/", "//", "n", "n/", "in/", "lib/", "录/", "é"] {
            let mut seen = HashSet::new();
            let mut expected = Vec::new();
            for (i, &name) in names.iter().enumerate() {
                let display = if name.ends_with('/') {
                    name.to_string()
                } else {
                    format!("{name}/")
                };
                if continuation(display.as_bytes(), prefix.as_bytes(), tail.as_bytes()).is_some()
                    && seen.insert(text::key(display.as_bytes()).unwrap().into_owned())
                {
                    expected.push(i as u32 + 1);
                }
            }
            assert_eq!(
                local(&names, prefix, tail, 2, names.len()),
                Ok(expected),
                "{prefix}|{tail}"
            );
        }
    }
}

#[test]
fn local_deduplicates_before_limiting_and_checks_bounds() {
    assert_eq!(local(&["aa"; 512], "a", "", 0, 512), Ok(vec![1]));
    assert_eq!(local(&["ab"; 512], "a", "", 2, 0), Err(TOO_SMALL));
    assert_eq!(local(&["ab"; 513], "a", "", 2, 513), Err(INVALID));
    assert_eq!(local(&[], "", "", 0, 0), Err(INVALID));
    assert_eq!(local(&["a"], "", "", 4, 1), Err(INVALID));
    assert_eq!(local(&[""], "", "", 0, 0), Ok(vec![]));
    unsafe {
        for ends in [[0, 1], [3, 2]] {
            assert_eq!(
                aime_completion_local(
                    b"ab".as_ptr(),
                    2,
                    ends.as_ptr(),
                    2,
                    ptr::null(),
                    0,
                    ptr::null(),
                    0,
                    0,
                    ptr::null_mut(),
                    0
                ),
                INVALID
            );
        }
        assert_eq!(
            aime_completion_local(
                b"ab".as_ptr(),
                2,
                &2,
                1,
                ptr::null(),
                1,
                ptr::null(),
                0,
                0,
                ptr::null_mut(),
                0
            ),
            INVALID
        );
        assert_eq!(
            aime_completion_local(
                b"ab".as_ptr(),
                2,
                &2,
                1,
                ptr::null(),
                0,
                ptr::null(),
                0,
                0,
                ptr::null_mut(),
                0
            ),
            TOO_SMALL
        );
    }
}

#[test]
fn unicode_identity_retains_first_spelling_and_original_selection() {
    let rows = [
        "café",
        "cafe\u{301}",
        "K",
        "K",
        "--café=",
        "--cafe\u{301}",
        "-\u{301}flag",
        "--new",
    ];
    assert_eq!(merge(&rows, 1, 0), Ok(vec![2, 4, 6, 7]));
    assert_eq!(merge(&rows, 1, 1), Ok(vec![4, 7]));
    assert_eq!(merge(&rows, 1, 2), Ok(vec![2, 4, 5, 6, 7]));
    assert_eq!(
        local(&["café", "cafe\u{301}", "中文", "中文/"], "", "", 2, 4),
        Ok(vec![1, 3])
    );
    let values = ["--cafe\u{301}", "候选", "--café", "说明", "--café", "候选"];
    let mut bytes = Vec::new();
    let ends: Vec<_> = values
        .iter()
        .map(|s| {
            bytes.extend_from_slice(s.as_bytes());
            bytes.len() as u32
        })
        .collect();
    unsafe {
        assert_eq!(
            aime_completion_argument(bytes.as_ptr(), bytes.len(), ends.as_ptr(), ends.len()),
            2
        );
        assert_eq!(
            aime_completion_argument(bytes.as_ptr(), bytes.len(), ends.as_ptr(), 3),
            INVALID
        );
        assert_eq!(
            aime_completion_argument(ptr::null(), 1, ends.as_ptr(), ends.len()),
            INVALID
        );
    }
}

#[test]
fn boundary_checks_for_word_tails_and_outbound_edits() {
    let can = |left: &str, right: &str| unsafe {
        aime_completion_can_insert(left.as_ptr(), left.len(), right.as_ptr(), right.len())
    };
    let valid = |s: &str| unsafe { aime_completion_valid_suffix(s.as_ptr(), s.len()) };
    assert_eq!(can("git sw", "ch"), 1);
    assert_eq!(can("cd 目", "录"), 1);
    assert_eq!(can("cd ", "录"), 0);
    assert_eq!(can("", "ch"), 0);
    for bad in ["|cat", "host://value", "x\n", "🐈", "$y", " &", "x\0"] {
        assert_eq!(can("git sw", bad), 0);
    }
    assert_eq!(valid("目录,cafe\u{301}/"), 1);
    assert_eq!(valid(&"x".repeat(256)), 1);
    assert_eq!(valid(&"x".repeat(257)), 0);
    for bad in ["", "$()", "prod;rm", "x\0", "a|b", "a b"] {
        assert_eq!(valid(bad), 0);
    }
    unsafe {
        assert_eq!(aime_completion_valid_suffix(ptr::null(), 1), INVALID);
        assert_eq!(
            aime_completion_can_insert(ptr::null(), 1, ptr::null(), 0),
            INVALID
        );
    }
}

/// Exercise the combined ABI, including the split between catalog positions
/// and the original unfiltered ZLE argument numbers.
impl Catalog {
    fn menu(
        &self,
        local: &[&str],
        args: &[&str],
        options_only: bool,
        capacity: usize,
    ) -> Result<Vec<u32>, i32> {
        let mut bytes = Vec::new();
        let ends: Vec<_> = local
            .iter()
            .chain(args)
            .map(|field| {
                bytes.extend_from_slice(field.as_bytes());
                bytes.len() as u32
            })
            .collect();
        let values = AimeCompletionValues {
            bytes: bytes.as_ptr(),
            len: bytes.len(),
            ends: ends.as_ptr(),
            local_count: local.len(),
            argument_count: args.len(),
            options_only: options_only.into(),
        };
        let mut out = vec![u32::MAX; capacity + 1];
        let n = unsafe {
            aime_completion_menu(
                self.data.as_ptr(),
                self.data.len(),
                self.items.as_ptr(),
                self.items.len(),
                ptr::null(),
                0,
                ptr::null(),
                0,
                &values,
                out.as_mut_ptr(),
                capacity,
            )
        };
        assert_eq!(out[capacity], u32::MAX);
        if n < 0 {
            return Err(n);
        }
        assert!(out[n as usize..].iter().all(|&i| i == u32::MAX));
        out.truncate(n as usize);
        Ok(out)
    }
}

#[test]
fn menu_local_first_catalog_exact_and_argument_equals() {
    let packed = Catalog::new(&["café", "--flag=", "--flag", "--other", "--other"]);
    let local = ["cafe\u{301}", "--flag"];
    let args = ["--flag", "café", "other", "--other=", "--new", "--new="];
    assert_eq!(packed.menu(&local, &args, false, 4), Ok(vec![2, 4, 8, 10]));
    assert_eq!(packed.menu(&local, &args, true, 3), Ok(vec![2, 4, 10]));
    assert_eq!(packed.menu(&local, &args, true, 2), Err(TOO_SMALL));
    assert_eq!(packed.menu(&[], &[], false, 4), Ok(vec![1, 2, 3, 4]));
    assert_eq!(
        packed.menu(&["café"], &["-\u{301}x", "--e\u{301}=", "--é"], true, 4),
        Ok(vec![2, 3, 4, 7])
    );
}

#[test]
fn menu_uses_last_bit_and_checks_group_sizes() {
    let packed = Catalog::new(&["--a"]);
    let mut args = ["--a="; 64];
    args[63] = "--b";
    assert_eq!(packed.menu(&[], &args, true, 2), Ok(vec![1, 65]));
    assert_eq!(packed.menu(&["--a"], &args, true, 1), Ok(vec![65]));
    assert_eq!(packed.menu(&["--a"; 65], &args, true, 1), Err(INVALID));
    assert_eq!(packed.menu(&[], &["--a"; 65], true, 1), Err(INVALID));
}

#[test]
fn menu_rejects_malformed_positions_and_fields() {
    let mut packed = Catalog::new(&["--a"]);
    packed.items[0].detail = u32::MAX;
    assert_eq!(packed.menu(&[], &["--b"], false, 2), Err(INVALID));
    let bytes = b"ab";
    let ends = [3, 2];
    let values = AimeCompletionValues {
        bytes: bytes.as_ptr(),
        len: bytes.len(),
        ends: ends.as_ptr(),
        local_count: 1,
        argument_count: 1,
        options_only: 0,
    };
    let check = |v: *const AimeCompletionValues| unsafe {
        aime_completion_menu(
            packed.data.as_ptr(),
            packed.data.len(),
            ptr::null(),
            0,
            ptr::null(),
            0,
            ptr::null(),
            0,
            v,
            ptr::null_mut(),
            0,
        )
    };
    assert_eq!(check(ptr::null()), INVALID);
    assert_eq!(check(&values), INVALID);
    assert_eq!(
        check(&AimeCompletionValues {
            ends: ptr::null(),
            ..values
        }),
        INVALID
    );
}
