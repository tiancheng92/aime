use super::*;
use std::{collections::BTreeMap, ptr};

struct Pack {
    data: Vec<u8>,
    strings: BTreeMap<String, u32>,
}

impl Pack {
    fn words(&mut self, fields: &[u32]) -> u32 {
        if fields.is_empty() {
            return 0;
        }
        let offset = self.data.len() as u32;
        self.data
            .extend(fields.iter().flat_map(|n| n.to_le_bytes()));
        offset
    }
    fn text(&mut self, s: &str) -> u32 {
        if let Some(&offset) = self.strings.get(s) {
            return offset;
        }
        let offset = self.words(&[s.len() as u32]);
        self.data.extend_from_slice(s.as_bytes());
        self.data.resize(self.data.len().next_multiple_of(4), 0);
        self.strings.insert(s.to_owned(), offset);
        offset
    }
    fn optional(&mut self, s: &str) -> u32 {
        if s.is_empty() { 0 } else { self.text(s) }
    }
    fn choices(&mut self, values: &[&str]) -> u32 {
        let mut fields = vec![];
        for v in values {
            fields.extend([self.text(v), self.text("说明")]);
        }
        self.words(&fields)
    }
    fn flag(
        &mut self,
        names: [&str; 4],
        bits: u32,
        values: &[&str],
        excludes: &[&str],
    ) -> [u32; 10] {
        let excluded: Vec<u32> = excludes.iter().map(|name| self.text(name)).collect();
        [
            self.text(names[0]),
            self.text("说明"),
            self.optional(names[1]),
            self.optional(names[2]),
            bits,
            self.choices(values),
            values.len() as u32,
            self.words(&excluded),
            excluded.len() as u32,
            self.text(names[3]),
        ]
    }
    fn node(
        &mut self,
        name: &str,
        source: u32,
        bits: u32,
        children: &[u32],
        first: &[&str],
        options: &[[u32; 10]],
    ) -> u32 {
        let fields = [
            self.text(name),
            self.text("说明"),
            source,
            bits,
            self.words(children),
            children.len() as u32,
            self.choices(first),
            first.len() as u32,
            self.words(options.as_flattened()),
            options.len() as u32,
        ];
        self.words(&fields)
    }
    fn catalog() -> Self {
        let mut p = Pack {
            data: vec![0; HEADER],
            strings: BTreeMap::new(),
        };
        p.text("");
        let options = [
            p.flag(["--all", "-a", "verbosity", "--all"], 0, &[], &["--plain"]),
            p.flag(["--quiet", "-q", "verbosity", "--quiet"], 0, &[], &[]),
            p.flag(["--plain", "-p", "", "--plain"], 0, &[], &[]),
            p.flag(
                ["--color", "-c", "", "--color="],
                VALUES,
                &["red", "green"],
                &[],
            ),
            p.flag(["--dir", "-d", "", "--dir"], VALUES | SEPARATE, &[], &[]),
            p.flag(
                ["--format", "-f", "", "--format="],
                VALUES | OPTIONAL,
                &["wide"],
                &[],
            ),
            p.flag(["-C", "", "", "-C"], VALUES | SEPARATE, &[], &[]),
            p.flag(["-xy", "", "", "-xy"], 0, &[], &[]),
            p.flag(["-x", "", "", "-x"], 0, &[], &[]),
            p.flag(["-y", "", "", "-y"], 0, &[], &[]),
        ];
        let terraform = p.flag(["-chdir", "", "", "-chdir="], VALUES, &["src"], &[]);
        let child = p.node("build", 0, 4, &[], &[], &options);
        let switch = p.node("switch", 1, 0, &[], &[], &[]);
        let roots = [
            p.node("app", 0, 2, &[switch, child], &["extra"], &options),
            p.node("cd", 3, 2, &[], &[], &options),
            p.node("dirs", 0, 4, &[], &[], &[]),
            p.node("files", 4, 4, &[], &[], &options),
            p.node("npm", 2, 0, &[], &[], &[]),
            p.node("terraform", 0, 0, &[], &[], &[terraform]),
            p.node("tool", 0, 1, &[], &[], &options),
        ];
        let offset = p.words(&roots);
        let len = p.data.len() as u32;
        for (i, value) in [MAGIC, len, offset, roots.len() as u32, 64]
            .iter()
            .enumerate()
        {
            p.data[4 * i..4 * i + 4].copy_from_slice(&value.to_le_bytes());
        }
        p
    }
    fn raw(
        &self,
        before: &str,
        after: &str,
        cap: usize,
    ) -> std::result::Result<(AimeTerminalMatch, Vec<String>), i32> {
        let sentinel = AimeTerminalMatch {
            prefix_start: u32::MAX,
            source: 77,
            flags: 77,
        };
        let mut result = sentinel;
        let mut items = vec![
            AimeTerminalItem {
                value: 0,
                detail: 0
            };
            cap
        ];
        let n = unsafe {
            aime_terminal_match(
                self.data.as_ptr(),
                self.data.len(),
                before.as_ptr(),
                before.len(),
                after.as_ptr(),
                after.len(),
                &mut result,
                items.as_mut_ptr(),
                cap,
            )
        };
        if n < 0 {
            assert_eq!(result, sentinel);
            return Err(n);
        }
        let names = items[..n as usize]
            .iter()
            .map(|item| {
                assert_eq!(item.detail, self.strings["说明"]);
                self.strings
                    .iter()
                    .find(|(_, off)| **off == item.value)
                    .unwrap()
                    .0
                    .clone()
            })
            .collect();
        Ok((result, names))
    }
    fn check(
        &self,
        before: &str,
        after: &str,
        prefix: &str,
        source: u32,
        flags: u32,
        names: &[&str],
    ) {
        let (result, items) = self.raw(before, after, 64).unwrap();
        assert_eq!(
            &before[result.prefix_start as usize..],
            prefix,
            "{before} {after}"
        );
        assert_eq!(
            (result.source, result.flags),
            (source, flags),
            "{before} {after}"
        );
        assert_eq!(items, names, "{before} {after}");
    }
}

const LONG: &[&str] = &[
    "--all",
    "--quiet",
    "--plain",
    "--color=",
    "--dir",
    "--format=",
    "-C",
    "-xy",
    "-x",
    "-y",
];

#[test]
fn path_kind_uses_root_and_distinguishes_local_sources() {
    let p = Pack::catalog();
    p.check("  app  ", "", "", 0, 0, &["switch", "build", "extra"]);
    p.check("app switch f", "", "f", 1, 2, &[]);
    p.check("app build abc", "", "abc", 0, 10, &[]);
    p.check("app -C work build abc", "", "abc", 0, 0, &[]);
    p.check(
        "app build -",
        " -C",
        "-",
        0,
        0,
        &[
            "--all",
            "-a",
            "--quiet",
            "-q",
            "--plain",
            "-p",
            "--color=",
            "-c",
            "--dir",
            "-d",
            "--format=",
            "-f",
            "-xy",
            "-x",
            "-y",
        ],
    );
    p.check("cd src", "", "src", 3, 14, &[]);
    p.check("cd one two", "", "two", 0, 0, &[]);
    p.check("dirs x", "", "x", 0, 14, &[]);
    p.check("files a b c", "", "c", 4, 10, &[]);
    p.check("files -- -foo", "", "-foo", 4, 11, &[]);
    p.check("files x", " -C", "x", 0, 0, &[]);
    p.check("files -C where a", "", "a", 0, 0, &[]);
    p.check("npm r", "", "r", 2, 2, &[]);
    p.check("tool file", "", "file", 0, 6, &[]);
    p.check("tool -- -foo", "", "-foo", 0, 7, &[]);
    p.check("terraform -", "", "-", 0, 0, &["-chdir="]);
    p.check("terraform -chdir=s", "", "s", 0, 0, &["src"]);
}

#[test]
fn options_values_blank_optional_and_separate() {
    let p = Pack::catalog();
    p.check("tool ", "", "", 0, 6, LONG);
    p.check("tool --", "", "--", 0, 0, LONG);
    p.check(
        "tool -",
        "",
        "-",
        0,
        0,
        &[
            "--all",
            "-a",
            "--quiet",
            "-q",
            "--plain",
            "-p",
            "--color=",
            "-c",
            "--dir",
            "-d",
            "--format=",
            "-f",
            "-C",
            "-xy",
            "-x",
            "-y",
        ],
    );
    for text in [
        "tool -c gr",
        "tool --color=gr",
        "tool --color gr",
        "tool -c=gr",
    ] {
        p.check(text, "", "gr", 0, 0, &["red", "green"]);
    }
    p.check("tool -c a=b", "", "a=b", 0, 0, &["red", "green"]);
    p.check("tool -c=red=gr", "", "red=gr", 0, 0, &["red", "green"]);
    p.check("tool -d partial", "", "partial", 0, 0, &[]);
    p.check("tool --format=", "", "", 0, 0, &["wide"]);
    p.check("tool --format partial", "", "partial", 0, 6, &[]);
    p.check("tool -c=red more", "", "more", 0, 6, &[]);
    p.check("tool -c red more", "", "more", 0, 6, &[]);
    p.check("tool --color ", "", "", 0, 0, &["red", "green"]);
}

#[test]
fn groups_aliases_compounds_and_right_hand_context() {
    let p = Pack::catalog();
    let excluded = &["--color=", "--dir", "--format=", "-C", "-xy", "-x", "-y"];
    p.check("tool -a --", "", "--", 0, 0, excluded);
    p.check("tool --", " --all=unused", "--", 0, 0, excluded);
    p.check("tool --", "--unknown --all", "--", 0, 0, excluded);
    p.check("tool --", "--all", "--", 0, 0, LONG);
    p.check("tool --", " -- --unknown", "--", 0, 0, LONG);
    p.check(
        "tool -xy --",
        "",
        "--",
        0,
        0,
        &[
            "--all",
            "--quiet",
            "--plain",
            "--color=",
            "--dir",
            "--format=",
            "-C",
            "-x",
            "-y",
        ],
    );
    p.check(
        "tool -ax --",
        "",
        "--",
        0,
        0,
        &["--color=", "--dir", "--format=", "-C", "-xy", "-y"],
    );
    p.check("app -a build --", "", "--", 0, 0, excluded);
    p.check(
        "tool -aaaaaaaaaxy --",
        "",
        "--",
        0,
        0,
        &["--color=", "--dir", "--format=", "-C", "-xy"],
    );
}

#[test]
fn reject_unsafe_or_unrecognized_context_and_handle_unicode() {
    let p = Pack::catalog();
    for bad in [
        "",
        " ",
        "tool",
        "unknown ",
        "app other ",
        "app -- switch ",
        "tool --bogus ",
        "tool -ac ",
        "tool -x=1 ",
        "tool -c= ",
        "tool -d=work",
        "tool -c -x ",
        "tool -- x=y",
        "tool key=val ",
        "tool -c a=b ",
        "tool xxx\\",
        "tool https://host/",
        "tool a;",
        "tool a\t",
        "tool $HOME",
        "tool 'arg",
        "tool foo|cat ",
        "tool && ",
        "tool #",
    ] {
        assert_eq!(p.raw(bad, "", 32), Err(REJECT), "{bad}");
    }
    for bad in [
        " --unknown",
        " -ax",
        " xxx\\",
        "|",
        " -- 'quoted",
        " //a://b",
    ] {
        assert_eq!(p.raw("tool --", bad, 64), Err(REJECT), "{bad}");
    }
    p.check("tool 目录", "", "目录", 0, 6, &[]);
    assert!(p.raw("tool ", "中文", 64).is_ok());
    assert_eq!(p.raw("tool 🐈", "", 64), Err(REJECT));
    assert_eq!(p.raw("tool --color=\u{301} ", "", 64), Err(REJECT));
    p.check(
        "files -a ../abc_1:foo,+-",
        "",
        "../abc_1:foo,+-",
        4,
        10,
        &[],
    );
}

#[test]
fn input_word_count_and_byte_boundaries() {
    let p = Pack::catalog();
    let before = format!("files {}", "x ".repeat(95));
    p.check(&before, "", "", 4, 10, &[]);
    assert_eq!(p.raw(&before, "tail", 1), Err(REJECT));
    assert_eq!(p.raw(&before, " -- ignored", 1), Err(REJECT));
    p.check(
        &format!("files {}", "a".repeat(2042)),
        &"b".repeat(2048),
        &"a".repeat(2042),
        4,
        10,
        &[],
    );
    assert_eq!(
        p.raw(&format!("files {}", "a".repeat(2043)), "", 1),
        Err(REJECT)
    );
    assert_eq!(p.raw("files ", &"b".repeat(2049), 1), Err(REJECT));
    assert_eq!(p.raw("app ", "", 2), Err(TOO_SMALL));
    assert_eq!(p.raw("tool -", "", 15), Err(TOO_SMALL));
    assert!(p.raw("files ", "", 0).is_ok());
}

#[test]
fn malformed_packed_records_and_empty_groups_are_invalid() {
    let mut p = Pack::catalog();
    let root_offset = field(&p.data, 2) as usize;
    let node = field(&p.data[root_offset..], 6) as usize;
    let options = field(&p.data[node..], 8) as usize;
    let empty = p.strings[""];
    for (offset, bad) in [
        (0, 0),
        (4, 12),
        (8, 16),
        (8, 21),
        (12, u32::MAX),
        (root_offset + 6 * 4, u32::MAX),
        (node, 0),
        (node + 8, 5),
        (node + 12, 6),
        (node + 32, 3),
        (node + 36, u32::MAX),
        (options + 4, 0),
        (options + 4, 16), // The capacity word must never serve as a string length.
        (options + 12, empty),
        (options + 16, 8),
        (options + 36, u32::MAX),
        (p.strings["--all"] as usize, u32::MAX),
    ] {
        let old = field(&p.data[offset..], 0);
        p.data[offset..offset + 4].copy_from_slice(&bad.to_le_bytes());
        assert_eq!(p.raw("tool -", "", 64), Err(INVALID), "offset {offset}");
        p.data[offset..offset + 4].copy_from_slice(&old.to_le_bytes());
    }
}

#[test]
fn null_and_short_buffers_do_not_publish_result() {
    let p = Pack::catalog();
    let data = p.data.as_ptr();
    let n = p.data.len();
    let before = b"tool -".as_ptr();
    let mut result = AimeTerminalMatch::default();
    let mut item = AimeTerminalItem {
        value: 0,
        detail: 0,
    };
    unsafe {
        assert_eq!(
            aime_terminal_match(
                data,
                n,
                before,
                6,
                ptr::null(),
                0,
                &mut result,
                ptr::null_mut(),
                0
            ),
            TOO_SMALL
        );
        assert_eq!(
            aime_terminal_match(
                ptr::null(),
                n,
                before,
                6,
                ptr::null(),
                0,
                &mut result,
                &mut item,
                1
            ),
            INVALID
        );
        assert_eq!(
            aime_terminal_match(
                data,
                n,
                ptr::null(),
                6,
                ptr::null(),
                0,
                &mut result,
                &mut item,
                1
            ),
            INVALID
        );
        assert_eq!(
            aime_terminal_match(
                data,
                n,
                before,
                6,
                ptr::null(),
                1,
                &mut result,
                &mut item,
                1
            ),
            INVALID
        );
        assert_eq!(
            aime_terminal_match(
                data,
                n,
                before,
                6,
                ptr::null(),
                0,
                ptr::null_mut(),
                &mut item,
                1
            ),
            INVALID
        );
        assert_eq!(
            aime_terminal_match(
                data,
                n,
                before,
                6,
                ptr::null(),
                0,
                &mut result,
                ptr::null_mut(),
                1
            ),
            INVALID
        );
        assert_eq!(
            aime_terminal_match(
                data,
                n,
                before,
                6,
                ptr::null(),
                0,
                &mut result,
                &mut item,
                usize::MAX
            ),
            INVALID
        );
    }
    assert_eq!(result, AimeTerminalMatch::default());
}
