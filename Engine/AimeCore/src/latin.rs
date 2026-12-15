//! Locate known Latin names between complete pinyin syllables. Reuse the
//! packed personal dictionary format for both sets of lowercase names.
use super::{Index, bucket};
use crate::{INTERNAL, INVALID, TOO_SMALL, edges, valid_buffer};
use std::{ffi::c_void, panic::catch_unwind, slice};

const MAX: usize = 192;

#[repr(C)]
#[derive(Clone, Copy, Default, Debug, PartialEq)]
pub struct AimeLatinHit {
    start: u8,
    end: u8,
    domain: u8,
    id: u32,
}

impl Index {
    fn names(&self, suffix: &[u8], mut hit: impl FnMut(usize, u32)) {
        if suffix.len() < 3 {
            return;
        }
        let b = bucket(suffix);
        let mut lo = self.buckets[b] as usize;
        let hi = self.buckets[b + 1] as usize;
        for n in 3..=suffix.len().min(32) {
            let key = &suffix[..n];
            lo = self.lower(lo..hi, key);
            if lo == hi || !self.at(lo).starts_with(key) {
                break;
            }
            if self.at(lo) == key {
                hit(n, self.ids[lo]);
            }
        }
    }
}

#[derive(Default, Clone, Copy)]
struct Step {
    score: usize,
    end: usize,
    name: Option<AimeLatinHit>,
}

fn segment(
    table: &edges::Index,
    dictionaries: [Option<&Index>; 2],
    input: &[u8],
    digit: bool,
    hits: &mut [AimeLatinHit],
) -> usize {
    // Score zero denotes an unreachable boundary. Only complete paths may
    // contribute a spelling hint, even when a substring matches exactly.
    let mut steps = [Step::default(); MAX + 1];
    steps[0].score = 1;
    let len = input.len();
    let mut possible_digit = false;
    for i in 0..len {
        let score = steps[i].score;
        if score == 0 {
            continue;
        }
        let suffix = &input[i..];
        if suffix[0] == b'\'' {
            if i > 0 && input[i - 1] != b'\'' {
                steps[i + 1] = Step {
                    score,
                    end: i,
                    name: None,
                };
            }
            continue;
        }
        if !suffix[0].is_ascii_lowercase() {
            continue;
        }
        let mut syllable = 0;
        table.visit(suffix, |n| {
            syllable |= 1 << n;
            if steps[i + n].score < score {
                steps[i + n] = Step {
                    score,
                    end: i,
                    name: None,
                };
            }
            false
        });
        for (domain, dict) in dictionaries.iter().enumerate() {
            let Some(dict) = dict else { continue };
            if digit
                && i > 0
                && (2..=32).contains(&suffix.len())
                && !dict.lookup(suffix, 1).first.is_empty()
            {
                possible_digit = true;
            }
            dict.names(suffix, |n, id| {
                if n <= 6 && syllable & (1 << n) != 0 {
                    return;
                }
                let next = &mut steps[i + n];
                // Longer names win equally covered paths. The personal
                // dictionary is visited first and wins identical spans.
                if score + n > next.score {
                    let name = AimeLatinHit {
                        start: i as u8,
                        end: (i + n) as u8,
                        domain: domain as u8,
                        id,
                    };
                    *next = Step {
                        score: score + n,
                        end: i,
                        name: Some(name),
                    };
                }
            });
        }
    }
    if digit {
        // A complete spelling already has a selectable candidate. Leave
        // its number keys alone even if a dictionary happens to contain it.
        return usize::from(possible_digit && steps[len - 1].score == 0);
    }
    let mut n = 0;
    let mut at = len;
    while at > 0 && steps[at].score > 1 {
        let step = steps[at];
        if let Some(name) = step.name {
            hits[n] = name;
            n += 1;
        }
        at = step.end;
    }
    hits[..n].reverse();
    n
}

/// # Safety
/// The caller keeps all non-null handles alive during this call. Input and
/// output must cover their declared bounds and be disjoint.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn aime_latin_matches(
    syllables: *const c_void,
    personal: *const c_void,
    domains: *const c_void,
    input: *const u8,
    len: usize,
    digit: u8,
    out: *mut AimeLatinHit,
    capacity: usize,
) -> i32 {
    catch_unwind(|| {
        let syllables = syllables.cast::<edges::Index>();
        let dictionaries = [personal.cast::<Index>(), domains.cast::<Index>()];
        if !valid_buffer(syllables, 1)
            || dictionaries
                .iter()
                .any(|p| !p.is_null() && !valid_buffer(*p, 1))
            || !(3..=MAX).contains(&len)
            || !valid_buffer(input, len)
            || digit > 1
            || (capacity > 0 && !valid_buffer(out, capacity))
        {
            return INVALID;
        }
        // SAFETY: All non-null handles and the input slice are live by contract.
        let (table, dictionaries, input) = unsafe {
            (
                &*syllables,
                dictionaries.map(|p| p.as_ref()),
                slice::from_raw_parts(input, len),
            )
        };
        if !input
            .iter()
            .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || *b == b'\'')
            || (digit == 1 && !input[len - 1].is_ascii_digit())
        {
            return INVALID;
        }
        let mut hits = [AimeLatinHit::default(); MAX / 3];
        let n = segment(table, dictionaries, input, digit != 0, &mut hits);
        if digit == 0 && n > 0 {
            if n > capacity {
                return TOO_SMALL;
            }
            // SAFETY: Output capacity was validated before copying.
            unsafe { std::ptr::copy_nonoverlapping(hits.as_ptr(), out, n) }
        }
        n as i32
    })
    .unwrap_or(INTERNAL)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn names_require_complete_syllables_and_numeric_keys_keep_selection() {
        let rows = b"jian\ncha\nji\nqun\nai\nme\nshi";
        let dict = Index::create(b"k8saimeshijian8", &[0, 3, 7, 10, 15]).unwrap();
        let domains = Index::create(b"k8saime", &[0, 3, 7]).unwrap();
        let mut result = [AimeLatinHit::default(); 2];
        let mut query = |key: &[u8], digit: u8, capacity: usize| {
            // SAFETY: Both dictionaries, spelling and output are live, disjoint
            // allocations. The trie is returned once at the end of the query.
            unsafe {
                let table = edges::aime_edges_create(rows.as_ptr(), rows.len());
                let n = aime_latin_matches(
                    table,
                    (&raw const dict).cast(),
                    (&raw const domains).cast(),
                    key.as_ptr(),
                    key.len(),
                    digit,
                    result.as_mut_ptr(),
                    capacity,
                );
                edges::aime_edges_free(table);
                (n, result)
            }
        };
        let (n, hits) = query(b"jianchak8saimejiqun", 0, 2);
        assert_eq!(n, 2);
        assert_eq!((hits[0].start, hits[0].end, hits[0].domain), (7, 10, 0));
        assert_eq!((hits[1].start, hits[1].end, hits[1].id), (10, 14, 1));
        assert_eq!(query(b"jianchak8saimejiqun", 0, 1), (TOO_SMALL, hits));
        for spelling in ["shi", "a'ime", "k8szz", "zzzk8s", "jian''k8s"] {
            assert_eq!(query(spelling.as_bytes(), 0, 2).0, 0);
        }
        assert_eq!(query(b"jianchak8", 1, 0).0, 1);
        assert_eq!(query(b"chajian8", 1, 0).0, 0);
        assert_eq!(query(b"k8s", 1, 0).0, INVALID);
        assert_eq!(query(b"jiancha/", 0, 0).0, INVALID);
    }
}
