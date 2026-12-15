//! Read-only membership and one-edit enumeration. The caller owns ranking,
//! fuzzy-pinyin exclusions, and the distinction between a chunk and the suffix.

use std::collections::HashSet;

pub const SEGMENT: std::ops::RangeInclusive<usize> = 4..=21;
pub const CODE_SIZE: usize = 22;
// Per key: one deletion, at most six neighbors and three exchanges.
// Insertion also visits the boundary after the last key.
pub const MAX_HITS: usize = 21 * (1 + 6 + 3) + 22 * 26;

// Indexed by a..z. Each list is in keyboard traversal order, including
// the stagger between rows. The tests derive it independently from geometry.
const NEIGHBORS: [&[u8]; 26] = [
    b"qwsz",   // a
    b"ghvn",   // b
    b"dfxv",   // c
    b"ersfxc", // d
    b"wrsd",   // e
    b"rtdgcv", // f
    b"tyfhvb", // g
    b"yugjbn", // h
    b"uojk",   // i
    b"uihknm", // j
    b"iojlm",  // k
    b"opk",    // l
    b"jkn",    // m
    b"hjbm",   // n
    b"ipkl",   // o
    b"ol",     // p
    b"wa",     // q
    b"etdf",   // r
    b"weadzx", // s
    b"ryfg",   // t
    b"yihj",   // u
    b"fgcb",   // v
    b"qeas",   // w
    b"sdzc",   // x
    b"tugh",   // y
    b"asx",    // z
];

// First letter in the low five bits. Digits 1..26 make the length unambiguous,
// and every 22-letter insertion fits in 110 bits. Input is already lowercase.
fn pack(bytes: &[u8]) -> u128 {
    bytes
        .iter()
        .rev()
        .fold(0, |word, &key| (word << 5) | u128::from(key - b'a' + 1))
}

pub fn unpack(mut word: u128) -> ([u8; CODE_SIZE], u8) {
    let mut bytes = [0; CODE_SIZE];
    let mut len = 0;
    while word != 0 {
        bytes[len] = b'a' - 1 + (word & 31) as u8;
        len += 1;
        word >>= 5;
    }
    (bytes, len as u8)
}

pub struct Index {
    codes: HashSet<u128>,
    occupied: Box<[u64]>,
}

impl Index {
    const MAX_WORDS: usize = 8192;

    // Almost all one-edit variants miss. A compact bitmap lets us skip hashing
    // and probing the full set for those misses. Always verify positive bits
    // against the original packed word, including when the two halves collide.
    #[inline]
    fn bit(&self, word: u128) -> (usize, u64) {
        let mixed = (word as u64) ^ (word >> 64) as u64;
        let hash = mixed.wrapping_mul(0x9e37_79b9_7f4a_7c15);
        // Use the high six bits to select a bit, then up to 13 for the slot.
        let slot = ((hash >> (58 - Self::MAX_WORDS.ilog2())) as usize) & (self.occupied.len() - 1);
        (slot, 1 << (hash >> 58))
    }

    pub fn parse(bytes: &[u8]) -> Option<Self> {
        let rows = bytes.strip_suffix(b"\n").unwrap_or(bytes);
        let count = rows.iter().filter(|&&c| c == b'\n').count() + 1;
        // Roughly 16 bits per spelling, capped at 64 KiB for a large table.
        let words = count.div_ceil(4).min(Self::MAX_WORDS).next_power_of_two();
        let mut index = Self {
            codes: HashSet::new(),
            occupied: vec![0; words].into_boxed_slice(),
        };
        index.codes.try_reserve(count).ok()?;
        for row in rows.split(|&c| c == b'\n') {
            if !(1..=CODE_SIZE).contains(&row.len()) || !row.iter().all(u8::is_ascii_lowercase) {
                return None;
            }
            let word = pack(row);
            let (slot, bit) = index.bit(word);
            index.occupied[slot] |= bit;
            index.codes.insert(word);
        }
        Some(index)
    }

    /// Visit every hit, including repeated codes with different weights.
    /// Shift the original packed word rather than allocating each variant.
    pub fn probe(&self, input: &[u8], valid: bool, mut emit: impl FnMut(u128, u8)) {
        let word = pack(input);
        let mut consider = |variant, multiplier| {
            let (slot, bit) = self.bit(variant);
            if self.occupied[slot] & bit != 0 && self.codes.contains(&variant) {
                emit(variant, multiplier);
            }
        };

        for (i, &key) in input.iter().enumerate() {
            let shift = i * 5;
            let before = (1u128 << shift) - 1;
            let deleted = (word & before) | ((word >> 5) & !before);
            consider(deleted, if input.get(i + 1) == Some(&key) { 4 } else { 1 });

            let replaced = word & !(31 << shift);
            for &neighbor in NEIGHBORS[usize::from(key - b'a')] {
                consider(replaced | (u128::from(neighbor - b'a' + 1) << shift), 1);
            }
            // A complete spelling allows only adjacent transpositions.
            for distance in 1..=if valid { 1 } else { 3 } {
                let Some(&other) = input.get(i + distance) else {
                    break;
                };
                if other != key {
                    let diff = u128::from((key - b'a' + 1) ^ (other - b'a' + 1));
                    consider(
                        word ^ (diff << shift) ^ (diff << ((i + distance) * 5)),
                        if distance == 1 { 3 } else { 1 },
                    );
                }
            }
        }

        for i in 0..=input.len() {
            let shift = i * 5;
            let before = (1u128 << shift) - 1;
            let inserted = (word & before) | ((word & !before) << 5);
            for digit in 1u128..=26 {
                consider(inserted | (digit << shift), 1);
            }
        }
    }
}
