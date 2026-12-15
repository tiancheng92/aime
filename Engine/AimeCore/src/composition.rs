//! One preedit per focused client. Only ASCII keys have offsets. Converted text
//! is opaque UTF-8 and can contain arbitrary graphemes, including joined emoji.
use super::{INTERNAL, INVALID, borrowed, valid_buffer};
use std::{
    ffi::c_void,
    panic::{AssertUnwindSafe, catch_unwind},
    ptr, str,
};

#[cfg(test)]
#[path = "composition_tests.rs"]
mod tests;

#[derive(Default)]
struct Composition {
    keys: String,
    head: usize,  // first key not yet converted
    caret: usize, // relative to head
    prefix: bool,
    converted: String,
    // The two byte lengths before each confirmation. Undo never needs the
    // dictionary, a reverse transliteration, or a second copy of the keys.
    segments: Vec<(usize, usize)>,
}

enum Change {
    None = 0,
    Edit = 1,
    Move = 2,
    Commit = 3,
}

impl Composition {
    fn reset(&mut self) -> Change {
        // Keep ordinary input buffers warm, but don't retain an unusually
        // large reconversion for the lifetime of the focused client.
        if self.keys.capacity() > 256
            || self.converted.capacity() > 1024
            || self.segments.capacity() > 64
        {
            *self = Self::default();
        } else {
            self.keys.clear();
            self.converted.clear();
            self.segments.clear();
            self.head = 0;
            self.caret = 0;
            self.prefix = false;
        }
        Change::Edit
    }

    fn spelling(&self) -> &str {
        &self.keys[self.head..]
    }

    fn query(&self) -> &str {
        let text = self.spelling();
        if self.prefix {
            text[..self.caret].trim_end_matches('\'')
        } else {
            text
        }
    }

    fn undo(&mut self) -> Change {
        let Some((start, bytes)) = self.segments.pop() else {
            return Change::None;
        };
        self.caret = self.head - start;
        self.head = start;
        self.converted.truncate(bytes);
        self.prefix = false;
        Change::Edit
    }

    fn insert_key(&mut self, key: u8) -> Change {
        if key == b';' && !self.semicolon_allowed() {
            return Change::None;
        }
        let at = self.head + self.caret;
        if at == self.keys.len() {
            self.keys.push(char::from(key));
        } else {
            self.keys.insert(at, char::from(key));
        }
        self.caret += 1;
        self.prefix = false;
        Change::Edit
    }

    fn insert(&mut self, keys: &str) -> Change {
        self.keys.insert_str(self.head + self.caret, keys);
        self.caret += keys.len();
        self.prefix = false;
        Change::Edit
    }

    fn delete(&mut self, back: bool) -> Change {
        if back && self.caret == 0 {
            return self.undo();
        }
        if !back && self.caret == self.spelling().len() {
            return Change::None;
        }
        self.caret -= usize::from(back);
        self.keys.remove(self.head + self.caret);
        self.prefix = false;
        if self.spelling().is_empty() && self.head != 0 {
            return self.undo();
        }
        Change::Edit
    }

    // A syllable boundary comes from the current dictionary's navigation
    // session. Option-arrow always advances by one unconverted key.
    fn navigate(&mut self, left: bool, boundary: Option<usize>) -> Change {
        if left && self.caret == 0 {
            return self.undo();
        }
        let end = self.spelling().len();
        let pos = boundary.unwrap_or_else(|| {
            if left {
                self.caret - 1
            } else {
                (self.caret + 1).min(end)
            }
        });
        if pos > end || pos == self.caret || left != (pos < self.caret) {
            return Change::None;
        }
        self.caret = pos;
        self.prefix = boundary.is_some() && pos > 0 && pos < end;
        Change::Move
    }

    // Rime reports a suffix of the query, which may stop at the caret.
    // Consume any intervening separators with the confirmed segment.
    fn consumed(&self, suffix: &str) -> Option<usize> {
        let length = self.query().strip_suffix(suffix)?.len();
        if !self.prefix {
            return Some(length);
        }
        let text = self.spelling();
        Some(text.len() - text[length..].trim_start_matches('\'').len())
    }

    fn choose(&mut self, text: &str, suffix: &str) -> Change {
        let Some(taken) = self.consumed(suffix) else {
            return Change::None;
        };
        if taken == 0 {
            return Change::None;
        }
        if taken == self.spelling().len() {
            // Keep the original input available for learning until the host
            // has captured the insertion range and explicitly resets us.
            return Change::Commit;
        }
        self.segments.push((self.head, self.converted.len()));
        self.converted.push_str(text);
        self.head += taken;
        self.caret = self.spelling().len();
        self.prefix = false;
        Change::Edit
    }

    fn semicolon_allowed(&self) -> bool {
        let pending = self.spelling()[..self.caret]
            .rsplit('\'')
            .next()
            .unwrap_or_default();
        pending.len() % 2 == 1 && pending.bytes().all(|b| b.is_ascii_lowercase() || b == b';')
    }

    fn apply(
        &mut self,
        operation: i32,
        position: usize,
        text: &[u8],
        suffix: &[u8],
    ) -> Option<Change> {
        // Graphic ASCII keys are valid UTF-8 by construction. Still check any
        // supplied suffix before mutating the session, even for an insert.
        let suffix = input_str(suffix)?;
        if operation == 1 {
            let [key] = text else { return None };
            return key.is_ascii_graphic().then(|| self.insert_key(*key));
        }
        let text = input_str(text)?;
        Some(match operation {
            0 => self.reset(),
            2 if !text.is_empty()
                && self.keys.is_empty()
                && text.bytes().all(|c| c.is_ascii_graphic()) =>
            {
                self.insert(text)
            }
            3 | 4 => self.delete(operation == 3),
            5 | 6 => self.navigate(operation == 5, None),
            7 | 8 => self.navigate(operation == 7, Some(position)),
            9 if !text.is_empty() => self.choose(text, suffix),
            10 if !self.spelling().is_empty() && self.head == 0 => self.insert_key(b' '),
            _ => return None,
        })
    }

    fn view(&self) -> AimePreedit {
        AimePreedit {
            keys: self.keys.as_ptr(),
            len: self.keys.len(),
            head: self.head,
            caret: self.caret,
            query_len: self.query().len(),
            converted: self.converted.as_ptr(),
            converted_len: self.converted.len(),
        }
    }
}

#[repr(C)]
pub struct AimePreedit {
    keys: *const u8,
    len: usize,
    head: usize,
    caret: usize,
    query_len: usize,
    converted: *const u8,
    converted_len: usize,
}

#[unsafe(no_mangle)]
pub extern "C" fn aime_composition_create() -> *mut c_void {
    catch_unwind(|| Box::into_raw(Box::<Composition>::default()).cast()).unwrap_or(ptr::null_mut())
}

/// # Safety
/// Release once, after the final borrow of a handle returned by create.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn aime_composition_free(handle: *mut c_void) {
    let _ = catch_unwind(|| {
        let session = handle.cast::<Composition>();
        if valid_buffer(session, 1) {
            // SAFETY: create transferred ownership of this allocation.
            drop(unsafe { Box::from_raw(session) });
        }
    });
}

fn input_str(bytes: &[u8]) -> Option<&str> {
    if bytes.is_empty() {
        Some("")
    } else {
        str::from_utf8(bytes).ok()
    }
}

/// # Safety
/// The handle is exclusively borrowed. Both UTF-8 inputs and the writable
/// result are disjoint from each other and from the session's storage. The
/// output borrows the session only until the next mutation or free.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn aime_composition_apply(
    handle: *mut c_void,
    operation: i32,
    position: usize,
    text: *const u8,
    len: usize,
    suffix: *const u8,
    remaining: usize,
    out: *mut AimePreedit,
) -> i32 {
    catch_unwind(AssertUnwindSafe(|| {
        let session = handle.cast::<Composition>();
        if !valid_buffer(session, 1) || !valid_buffer(out, 1) {
            return INVALID;
        }
        // SAFETY: Caller guarantees readable, nonaliasing inputs for this call.
        let (Some(text), Some(suffix)) =
            (unsafe { (borrowed(text, len), borrowed(suffix, remaining)) })
        else {
            return INVALID;
        };
        // SAFETY: Caller holds the sole live handle.
        let state = unsafe { &mut *session };
        let Some(change) = state.apply(operation, position, text, suffix) else {
            return INVALID;
        };
        // SAFETY: Single checked writable view, no stores through borrowed pointers.
        unsafe { out.write(state.view()) };
        change as i32
    }))
    .unwrap_or(INTERNAL)
}

/// # Safety
/// Read-only borrow of a live composition and the suffix of its current query.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn aime_composition_consumed(
    handle: *const c_void,
    suffix: *const u8,
    len: usize,
) -> isize {
    catch_unwind(|| {
        let session = handle.cast::<Composition>();
        if !valid_buffer(session, 1) {
            return -1;
        }
        // SAFETY: Both borrowed ranges are valid until returning.
        let Some(bytes) = (unsafe { borrowed(suffix, len) }) else {
            return -1;
        };
        let state = unsafe { &*session };
        str::from_utf8(bytes)
            .ok()
            .and_then(|s| state.consumed(s))
            .map_or(-1, |n| n as isize)
    })
    .unwrap_or(-1)
}
