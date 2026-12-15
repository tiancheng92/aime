use super::{HEADER, INVALID, MAX_HINT, TOO_SMALL, aime_hints_batch};

#[repr(align(8))]
struct Fixture([u8; 84]);

fn fixture() -> Fixture {
    let mut data = Fixture([0; 84]);
    let b = &mut data.0;
    b[..8].copy_from_slice(b"AIMEHNT1");
    b[8] = 2;
    b[12] = 84;
    let slot = "好"
        .as_bytes()
        .iter()
        .fold(1usize, |h, &c| (h ^ c as usize) & 1);
    b[HEADER + 4 * slot] = 56;
    b[56..60].copy_from_slice(&[3, 1, 1, 0]);
    b[60..63].copy_from_slice("好".as_bytes());
    b[72..75].copy_from_slice(b"hao");
    b[78] = 3;
    b[80..84].copy_from_slice(b"\x03hao");
    data
}

fn row(keys: &str, force: bool) -> Vec<u8> {
    let mut row = vec![3, keys.len() as u8, u8::from(force)];
    row.extend_from_slice("好".as_bytes());
    row.extend_from_slice(keys.as_bytes());
    row
}

fn run(table: &Fixture, rows: &[u8], count: usize, capacity: usize) -> (i32, Vec<u8>) {
    let mut out = vec![0xA5; capacity + 1];
    let ret = unsafe {
        aime_hints_batch(
            table.0.as_ptr(),
            table.0.len(),
            rows.as_ptr(),
            rows.len(),
            count,
            0,
            out.as_mut_ptr(),
            capacity,
        )
    };
    let end = ret.max(0) as usize;
    assert!(out[end..].iter().all(|&b| b == 0xA5));
    out.truncate(end);
    (ret, out)
}

#[test]
fn hints_preserve_row_order_and_validate_before_publishing() {
    let table = fixture();
    let mut rows = [row("hao", false), row("ha", true), row("haoo", false)].concat();
    let capacity = 3 * MAX_HINT;
    assert_eq!(
        run(&table, &rows, 3, capacity),
        (9, b"\0\x03hao\x03hao".to_vec())
    );
    assert_eq!(run(&table, &rows, 3, capacity - 1).0, TOO_SMALL);
    assert_eq!(run(&table, &rows, 2, capacity).0, INVALID);
    *rows.last_mut().unwrap() = b'!';
    assert_eq!(run(&table, &rows, 3, capacity).0, INVALID);
    rows.pop();
    assert_eq!(run(&table, &rows, 3, capacity).0, INVALID);
}

#[test]
fn corrupt_table_offsets_and_readings_are_rejected() {
    for (offset, value) in [
        (0, b'X'),
        (8, 3),
        (12, 85),
        (57, 2),
        (58, 0),
        (59, 2),
        (72, b'!'),
        (78, 7),
        (80, 4),
        (82, 0xff),
    ] {
        let mut table = fixture();
        table.0[offset] = value;
        assert_eq!(
            run(&table, &row("ha", true), 1, MAX_HINT).0,
            INVALID,
            "byte {offset}"
        );
    }
    let mut table = fixture();
    table.0[HEADER..56].fill(0xff);
    assert_eq!(run(&table, &row("ha", true), 1, MAX_HINT).0, INVALID);
}
