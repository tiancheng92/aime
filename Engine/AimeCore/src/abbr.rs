//! Personal-word abbreviation matching. No terms, frequencies or live sessions
//! cross this boundary. The caller supplies eligible tail starts in key order.

const MAX_UNITS: usize = 12;
const MAX_UNIT_KEYS: usize = 6;
const MAX_KEYS: usize = MAX_UNITS * MAX_UNIT_KEYS;
const SEMICOLON: u8 = 27;
const NOT_A_SYLLABLE: u32 = u32::MAX;

// The C representation has the first digit at the top. In the snapshot it
// occupies the low five bits so matching can consume digits left to right.
fn reverse(mut packed: u32) -> Option<u32> {
    if packed >> 30 != 0 {
        return None;
    }
    let mut result = 0;
    while packed != 0 {
        let digit = packed & 31;
        if !(1..=27).contains(&digit) {
            return None;
        }
        result = (result << 5) | digit;
        packed >>= 5;
    }
    Some(result)
}

// Temporary syllable trie used only during construction. Slot 0 is the
// terminal mapping (including unsupported key 0); 1..27 are child indices.
struct Syllables(Vec<[u32; 28]>);

impl Syllables {
    fn new(syllables: &[u32], keys: &[u32]) -> Option<Self> {
        let mut blank = [0; 28];
        blank[0] = NOT_A_SYLLABLE;
        let mut nodes = vec![blank];
        for (&syllable, &key) in syllables.iter().zip(keys) {
            let mut path = reverse(syllable)?;
            if path == 0 {
                return None;
            }
            let mut node = 0;
            while path != 0 {
                let digit = (path & 31) as usize;
                if nodes[node][digit] == 0 {
                    nodes[node][digit] = u32::try_from(nodes.len()).ok()?;
                    nodes.push(blank);
                }
                node = nodes[node][digit] as usize;
                path >>= 5;
            }
            let mapping = reverse(key)?;
            if nodes[node][0] != NOT_A_SYLLABLE && nodes[node][0] != mapping {
                return None;
            }
            nodes[node][0] = mapping;
        }
        Some(Self(nodes))
    }

    // Match Swift's longest-first split into exactly N syllables. A missing
    // shuangpin mapping is checked only *after* choosing the winning split.
    fn split(&self, code: &[u8], units: &mut [u32], failed: &mut [u128; MAX_UNITS]) -> bool {
        let n = units.len();
        if n == 0 {
            return code.is_empty();
        }
        if code.len() < n || code.len() > n * MAX_UNIT_KEYS {
            return false;
        }
        let state = 1u128 << code.len();
        if failed[n - 1] & state != 0 {
            return false;
        }
        let mut node = 0;
        let mut choices = [NOT_A_SYLLABLE; MAX_UNIT_KEYS];
        let mut end = 0;
        for &letter in code.iter().take((code.len() - n + 1).min(MAX_UNIT_KEYS)) {
            node = self.0[node][usize::from(letter - b'a' + 1)] as usize;
            if node == 0 {
                break;
            }
            choices[end] = self.0[node][0];
            end += 1;
        }
        for len in (1..=end).rev() {
            let key = choices[len - 1];
            if key != NOT_A_SYLLABLE && self.split(&code[len..], &mut units[1..], failed) {
                units[0] = key;
                return true;
            }
        }
        failed[n - 1] |= state;
        false
    }
}

struct Entry {
    id: u32,
    offset: u32,
    letters: u32,
    initials: u32,
    count: u8,
    length: u8,
}

pub struct Index {
    buckets: [Vec<Entry>; 27],
    units: Vec<u32>,
}

impl Index {
    pub fn create(
        bytes: &[u8],
        offsets: &[u32],
        counts: &[u8],
        syllables: &[u32],
        keys: &[u32],
    ) -> Option<Self> {
        if offsets.len() != counts.len() + 1
            || offsets[0] != 0
            || offsets[counts.len()] as usize != bytes.len()
            || offsets.windows(2).any(|pair| pair[0] > pair[1])
            || syllables.len() != keys.len()
        {
            return None;
        }
        let trie = Syllables::new(syllables, keys)?;
        let mut buckets: [Vec<Entry>; 27] = std::array::from_fn(|_| Vec::new());
        let mut units = Vec::new();
        for (id, &count) in counts.iter().enumerate() {
            let n = usize::from(count);
            if !(2..=MAX_UNITS).contains(&n) {
                continue;
            }
            let code = &bytes[offsets[id] as usize..offsets[id + 1] as usize];
            let mut reading = [0; MAX_UNITS];
            let reading = &mut reading[..n];
            if code.len() < n
                || code.len() > n * MAX_UNIT_KEYS
                || !code.iter().all(u8::is_ascii_lowercase)
                || !trie.split(code, reading, &mut [0; MAX_UNITS])
                || reading.contains(&0)
            {
                continue;
            }
            let mut letters = 0;
            let mut initials = 0;
            let mut length = 0;
            for &unit in reading.iter() {
                initials |= 1 << (unit & 31);
                let mut digits = unit;
                while digits != 0 {
                    letters |= 1 << (digits & 31);
                    digits >>= 5;
                    length += 1;
                }
            }
            let first = (reading[0] & 31) as usize;
            buckets[first - 1].push(Entry {
                id: id as u32,
                offset: units.len() as u32,
                letters,
                initials,
                count,
                length,
            });
            units.extend_from_slice(reading);
        }
        for bucket in &mut buckets {
            bucket.shrink_to_fit();
        }
        units.shrink_to_fit();
        Some(Self { buckets, units })
    }

    pub fn lookup(&self, input: &[u8], starts: &[u32], capacity: usize, all: bool) -> Matches {
        let mut hits = Matches::default();
        if !all && capacity == 0 {
            return hits;
        }
        // Suffix masks share one pass even for a long sequence of allowed starts.
        let mut masks = [0u32; MAX_KEYS];
        let mut digits = [0; MAX_KEYS];
        let mut mask = 0;
        for (i, &key) in input.iter().rev().take(MAX_KEYS).enumerate() {
            let digit = if key == b';' {
                SEMICOLON
            } else {
                key - b'a' + 1
            };
            mask |= 1 << digit;
            digits[MAX_KEYS - 1 - i] = digit;
            masks[MAX_KEYS - 1 - i] = mask;
        }
        for &start in starts {
            let len = input.len() - start as usize;
            if len < 3 {
                break;
            }
            // Fully typed readings are exact matches, never abbreviations.
            if len >= MAX_KEYS {
                continue;
            }
            let keys = &digits[MAX_KEYS - len..];
            let typed = masks[MAX_KEYS - len];
            for row in &self.buckets[usize::from(keys[0] - 1)] {
                if usize::from(row.count) > len
                    || len >= usize::from(row.length)
                    || typed & !row.letters != 0
                    || row.initials & !typed != 0
                {
                    continue;
                }
                let from = row.offset as usize;
                if !abbreviates(keys, &self.units[from..from + usize::from(row.count)]) {
                    continue;
                }
                hits.push(row.id, capacity);
                if !all && hits.count == capacity {
                    break;
                }
            }
            if hits.count != 0 {
                hits.start = start;
                break;
            }
        }
        hits
    }
}

// Each bit marks a reachable input position. Consume at least one matching
// digit per unit. Overlapping prefixes share states rather than backtracking.
fn abbreviates(keys: &[u8], units: &[u32]) -> bool {
    let mut positions = 1u128;
    for &unit in units {
        let mut next = 0;
        while positions != 0 {
            let start = positions.trailing_zeros() as usize;
            positions &= positions - 1;
            let mut digits = unit;
            for (i, &key) in keys[start..].iter().enumerate() {
                if u32::from(key) != digits & 31 {
                    break;
                }
                next |= 1 << (start + i + 1);
                digits >>= 5;
            }
        }
        if next == 0 {
            return false;
        }
        positions = next;
    }
    positions & (1 << keys.len()) != 0
}

// First-page probes fit on the stack. In all-results mode count beyond the
// supplied capacity without materializing the rest.
#[derive(Default)]
pub struct Matches {
    pub start: u32,
    pub count: usize,
    first: [u32; 8],
    extra: Vec<u32>,
}

impl Matches {
    fn push(&mut self, id: u32, capacity: usize) {
        if self.count < capacity {
            if self.count < self.first.len() {
                self.first[self.count] = id;
            } else {
                self.extra.push(id);
            }
        }
        self.count += 1;
    }

    pub fn groups(&self) -> [&[u32]; 2] {
        [&self.first[..self.count.min(self.first.len())], &self.extra]
    }
}
