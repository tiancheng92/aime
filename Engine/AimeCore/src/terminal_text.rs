//! Shared Unicode policy for shell words and selectors. Match the original byte
//! spelling for insertion. Canonical equality is only used to identify entries.
use std::borrow::Cow;
use unicode_general_category::{GeneralCategory as Category, get_general_category};
use unicode_normalization::UnicodeNormalization;
use unicode_segmentation::UnicodeSegmentation;

#[inline]
fn permitted(c: char, all_numbers: bool) -> bool {
    if c.is_ascii() {
        return c.is_ascii_alphanumeric() || "-._/:=+,".contains(c);
    }
    match get_general_category(c) {
        Category::UppercaseLetter
        | Category::LowercaseLetter
        | Category::TitlecaseLetter
        | Category::ModifierLetter
        | Category::OtherLetter
        | Category::SpacingMark
        | Category::EnclosingMark
        | Category::NonspacingMark
        | Category::DecimalNumber => true,
        Category::LetterNumber | Category::OtherNumber => all_numbers,
        _ => false,
    }
}

pub fn safe(bytes: &[u8], line: bool) -> bool {
    if bytes.windows(3).any(|s| s == b"://") {
        return false;
    }
    if bytes.is_ascii() {
        return bytes.iter().all(|&b| {
            b.is_ascii_alphanumeric()
                || (line && b == b' ')
                || matches!(b, b'-' | b'.' | b'_' | b'/' | b':' | b'=' | b'+' | b',')
        });
    }
    let Ok(text) = str::from_utf8(bytes) else {
        return false;
    };
    // A combining mark attached to a space is not a token delimiter.
    if line && text.contains(' ') && text.graphemes(true).any(|g| g.starts_with(' ') && g != " ") {
        return false;
    }
    text.chars()
        .all(|c| (line && c == ' ') || permitted(c, false))
}

pub fn valid_suffix(bytes: &[u8]) -> bool {
    (1..=256).contains(&bytes.len())
        && str::from_utf8(bytes).is_ok_and(|s| s.chars().all(|c| permitted(c, true)))
}

/// An ASCII punctuation followed by a combining mark is a different grapheme.
#[inline]
pub fn starts_dash(bytes: &[u8]) -> bool {
    bytes.first() == Some(&b'-')
        && (bytes.get(1).is_none_or(u8::is_ascii)
            || str::from_utf8(bytes).is_ok_and(|s| s.graphemes(true).next() == Some("-")))
}

pub fn key(bytes: &[u8]) -> Option<Cow<'_, [u8]>> {
    if bytes.is_ascii() {
        return Some(Cow::Borrowed(bytes));
    }
    let text = str::from_utf8(bytes).ok()?;
    if unicode_normalization::is_nfc(text) {
        return Some(Cow::Borrowed(bytes));
    }
    Some(Cow::Owned(text.nfc().collect::<String>().into_bytes()))
}

#[inline]
pub fn equal(left: &[u8], right: &[u8]) -> bool {
    if left == right {
        return true;
    }
    if left.is_ascii() && right.is_ascii() {
        return false;
    }
    match (str::from_utf8(left), str::from_utf8(right)) {
        (Ok(a), Ok(b)) => a.nfc().eq(b.nfc()),
        _ => false,
    }
}
