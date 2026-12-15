//! Interpret the signed, read-only terminal catalog. No shell execution,
//! filesystem access or prompt text is retained across calls.

use super::{INTERNAL, INVALID, TOO_SMALL, borrowed, valid_buffer};
use std::{cmp::Ordering, collections::HashSet, mem::MaybeUninit, panic::catch_unwind, slice};

#[path = "terminal_text.rs"]
pub(crate) mod text;

#[cfg(test)]
#[path = "terminal_tests.rs"]
mod tests;

const MAGIC: u32 = 0x3131_5441;
// Magic, byte length, roots offset/count, and Swift's output capacity.
const HEADER: usize = 20;
const REJECT: i32 = -5;
const DIRECTORIES: u32 = 3;
const PATHS: u32 = 4;
const VALUES: u32 = 1;
const SEPARATE: u32 = 2;
const OPTIONAL: u32 = 4;
type Result<T> = std::result::Result<T, i32>;
type Offset = [u8; 4];
type Item = [u8; 8];
type Record = [u8; 40];

#[repr(C)]
#[derive(Clone, Copy, Debug, Default, Eq, PartialEq)]
pub struct AimeTerminalMatch {
    pub prefix_start: u32,
    pub source: u32,
    pub flags: u32,
}

#[repr(C)]
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct AimeTerminalItem {
    pub value: u32,
    pub detail: u32,
}

// Read little-endian words even if Swift's underlying Data starts unaligned.
// Field indices below are constants in the fixed header, node, flag and item layouts.
#[inline]
fn field(bytes: &[u8], index: usize) -> u32 {
    let start = 4 * index;
    u32::from_le_bytes([
        bytes[start],
        bytes[start + 1],
        bytes[start + 2],
        bytes[start + 3],
    ])
}

#[derive(Clone, Copy)]
struct Catalog<'a>(&'a [u8]);

struct Command<'a> {
    source: u32,
    flags_on_blank: bool,
    path_kind: u32,
    children: &'a [Offset],
    first: &'a [Item],
    options: &'a [Record],
}

#[derive(Clone, Copy)]
struct Flag {
    name: u32,
    detail: u32,
    short: u32,
    group: u32,
    bits: u32,
    values: u32,
    value_count: u32,
    excludes: u32,
    exclude_count: u32,
    insert: u32,
}

impl Flag {
    fn read(record: &Record) -> Result<Self> {
        let bits = field(record, 4);
        if bits & !(VALUES | SEPARATE | OPTIONAL) != 0 {
            return Err(INVALID);
        }
        Ok(Self {
            name: field(record, 0),
            detail: field(record, 1),
            short: field(record, 2),
            group: field(record, 3),
            bits,
            values: field(record, 5),
            value_count: field(record, 6),
            excludes: field(record, 7),
            exclude_count: field(record, 8),
            insert: field(record, 9),
        })
    }

    fn takes_value(self) -> bool {
        self.bits & VALUES != 0
    }
    fn allows_equals(self) -> bool {
        self.takes_value() && self.bits & SEPARATE == 0
    }
}

impl<'a> Catalog<'a> {
    #[inline]
    fn tail(self, offset: u32) -> Result<&'a [u8]> {
        if offset < HEADER as u32 || offset & 3 != 0 {
            return Err(INVALID);
        }
        self.0.get(offset as usize..).ok_or(INVALID)
    }

    #[inline]
    fn array<const N: usize>(self, offset: u32, count: u32) -> Result<&'a [[u8; N]]> {
        if count == 0 {
            return if offset == 0 { Ok(&[]) } else { Err(INVALID) };
        }
        self.tail(offset)?
            .as_chunks::<N>()
            .0
            .get(..count as usize)
            .ok_or(INVALID)
    }

    #[inline]
    fn text(self, offset: u32) -> Result<&'a [u8]> {
        let (size, bytes) = self.tail(offset)?.split_first_chunk::<4>().ok_or(INVALID)?;
        bytes
            .get(..u32::from_le_bytes(*size) as usize)
            .ok_or(INVALID)
    }

    #[inline]
    fn node(self, reference: &Offset) -> Result<&'a Record> {
        self.tail(u32::from_le_bytes(*reference))?
            .first_chunk::<40>()
            .ok_or(INVALID)
    }

    fn command(self, node: &Record) -> Result<Command<'a>> {
        let source = field(node, 2);
        let flags = field(node, 3);
        if source > PATHS || flags >> 1 > 2 {
            return Err(INVALID);
        }
        Ok(Command {
            source,
            flags_on_blank: flags & 1 != 0,
            // 1 passes the shell's fallback through, 2 files, 3 directories.
            path_kind: (flags >> 1) + 1,
            children: self.array(field(node, 4), field(node, 5))?,
            first: self.array(field(node, 6), field(node, 7))?,
            options: self.array(field(node, 8), field(node, 9))?,
        })
    }

    fn root(self, name: &[u8]) -> Result<Command<'a>> {
        let data = self.0;
        if data.len() < HEADER
            || data.len() & 3 != 0
            || field(data, 0) != MAGIC
            || field(data, 1) as usize != data.len()
        {
            return Err(INVALID);
        }
        let roots: &[Offset] = self.array(field(data, 2), field(data, 3))?;
        let (mut low, mut high) = (0, roots.len());
        while low < high {
            let mid = low + (high - low) / 2;
            let node = self.node(&roots[mid])?;
            match self.text(field(node, 0))?.cmp(name) {
                Ordering::Less => low = mid + 1,
                Ordering::Greater => high = mid,
                Ordering::Equal => return self.command(node),
            }
        }
        Err(REJECT)
    }

    fn child(self, command: &Command<'_>, word: &[u8]) -> Result<Command<'a>> {
        for reference in command.children {
            let child = self.node(reference)?;
            if text::equal(self.text(field(child, 0))?, word) {
                return self.command(child);
            }
        }
        Err(REJECT)
    }

    fn option(self, command: &Command<'_>, word: &[u8]) -> Result<Option<Flag>> {
        for record in command.options {
            let alias = field(record, 2);
            if text::equal(self.text(field(record, 0))?, word)
                || (alias != 0 && text::equal(self.text(alias)?, word))
            {
                return Flag::read(record).map(Some);
            }
        }
        Ok(None)
    }

    fn group(self, flag: Flag) -> Result<u32> {
        // Swift compares a missing group as "". Empty named groups would
        // collide with every ungrouped option, so the packer rejects them.
        // Zero alone represents nil and is never inserted into the group set.
        if flag.group != 0 && self.text(flag.group)?.is_empty() {
            return Err(INVALID);
        }
        Ok(flag.group)
    }
}

// Names and groups are globally interned by the packer. A small inline set
// covers common invocations. Larger combined switches have no artificial cap.
#[derive(Default)]
struct Names {
    first: [u32; 8],
    len: usize,
    more: Option<HashSet<u32>>,
}

impl Names {
    fn add(&mut self, name: u32) {
        if self.len < self.first.len() {
            self.first[self.len] = name;
            self.len += 1;
        } else {
            self.more.get_or_insert_with(HashSet::new).insert(name);
        }
    }

    fn contains(&self, name: u32) -> bool {
        self.first[..self.len].contains(&name)
            || self.more.as_ref().is_some_and(|set| set.contains(&name))
    }
}

#[derive(Default)]
struct Consumed {
    names: Names,
    groups: Names,
    changed_directory: bool,
}

impl Consumed {
    fn apply(&mut self, catalog: Catalog<'_>, flag: Flag) -> Result<()> {
        self.changed_directory |= catalog.text(flag.name)? == b"-C";
        self.names.add(flag.name);
        for raw in catalog.array::<4>(flag.excludes, flag.exclude_count)? {
            let name = u32::from_le_bytes(*raw);
            catalog.text(name)?;
            self.names.add(name);
        }
        let group = catalog.group(flag)?;
        if group != 0 {
            self.groups.add(group)
        }
        Ok(())
    }
}

struct Output<'a> {
    slots: &'a mut [MaybeUninit<AimeTerminalItem>],
    len: usize,
}

impl Output<'_> {
    fn push(&mut self, catalog: Catalog<'_>, value: u32, detail: u32) -> Result<()> {
        catalog.text(value)?;
        catalog.text(detail)?;
        self.slots
            .get_mut(self.len)
            .ok_or(TOO_SMALL)?
            .write(AimeTerminalItem { value, detail });
        self.len += 1;
        Ok(())
    }

    fn items(&mut self, catalog: Catalog<'_>, items: &[Item]) -> Result<()> {
        for item in items {
            self.push(catalog, field(item, 0), field(item, 1))?;
        }
        Ok(())
    }
}

fn words(line: &[u8]) -> impl Iterator<Item = &[u8]> + Clone {
    line.split(|&b| b == b' ').filter(|w| !w.is_empty())
}

fn split_value(word: &[u8]) -> (&[u8], Option<&[u8]>) {
    // "=" with an attached combining mark belongs to the word itself.
    let index = if word.is_ascii() {
        word.iter().position(|&b| b == b'=')
    } else {
        use unicode_segmentation::UnicodeSegmentation;
        str::from_utf8(word).ok().and_then(|text| {
            text.grapheme_indices(true)
                .find_map(|(i, g)| (g == "=").then_some(i))
        })
    };
    index.map_or((word, None), |i| (&word[..i], Some(&word[i + 1..])))
}

fn parse(
    catalog: Catalog<'_>,
    before: &[u8],
    after: &[u8],
    out: &mut Output<'_>,
) -> Result<AimeTerminalMatch> {
    let boundary = before.iter().rposition(|&b| b == b' ').ok_or(REJECT)?;
    if !text::safe(before, true) || !text::safe(after, true) {
        return Err(REJECT);
    }
    let mut left = words(&before[..boundary]);
    let right = words(after);
    let prefix = &before[boundary + 1..];
    if left.clone().count() + right.clone().count() > 96 {
        return Err(REJECT);
    }
    let root = text::key(left.next().ok_or(REJECT)?).ok_or(REJECT)?;
    let mut command = catalog.root(&root)?;
    let root_path = command.path_kind;
    let mut consumed = Consumed::default();
    let mut waiting = None;
    let mut end_options = false;
    let mut positional = false;
    for word in left {
        if waiting.take().is_some() {
            if text::starts_dash(word) || word.contains(&b'=') {
                return Err(REJECT);
            }
        } else if !end_options && word == b"--" {
            end_options = true;
        } else if !end_options && text::starts_dash(word) {
            let (name, value) = split_value(word);
            let Some(flag) = catalog.option(&command, name)? else {
                if value.is_some() || word.starts_with(b"--") || word.len() <= 2 {
                    return Err(REJECT);
                }
                for &letter in &word[1..] {
                    let member = catalog.option(&command, &[b'-', letter])?.ok_or(REJECT)?;
                    if member.takes_value() {
                        return Err(REJECT);
                    }
                    consumed.apply(catalog, member)?;
                }
                continue;
            };
            consumed.apply(catalog, flag)?;
            if let Some(value) = value {
                if !flag.allows_equals() || value.is_empty() {
                    return Err(REJECT);
                }
            } else if flag.takes_value() && flag.bits & OPTIONAL == 0 {
                waiting = Some(flag);
            }
        } else if !command.children.is_empty() {
            if end_options {
                return Err(REJECT);
            }
            command = catalog.child(&command, word)?;
        } else {
            if word.contains(&b'=') {
                return Err(REJECT);
            }
            positional = true;
        }
    }

    // The first right-hand word is part of the current token unless a space
    // separates it from the cursor. Only complete flags affect exclusions.
    for word in right.skip(usize::from(!after.starts_with(b" "))) {
        if word == b"--" {
            break;
        }
        if text::starts_dash(word) {
            let flag = catalog
                .option(&command, split_value(word).0)?
                .ok_or(REJECT)?;
            consumed.apply(catalog, flag)?;
        }
    }
    let mut result = AimeTerminalMatch {
        prefix_start: (boundary + 1) as u32,
        ..Default::default()
    };
    let value_flag = if let Some(flag) = waiting {
        Some(flag)
    } else if let (name, Some(value)) = split_value(prefix) {
        if end_options {
            return Err(REJECT);
        }
        let flag = catalog.option(&command, name)?.ok_or(REJECT)?;
        if !flag.allows_equals() {
            return Err(REJECT);
        }
        result.prefix_start = (before.len() - value.len()) as u32;
        Some(flag)
    } else {
        None
    };
    if let Some(flag) = value_flag {
        out.items(catalog, catalog.array(flag.values, flag.value_count)?)?;
        return Ok(result);
    }

    let dash = text::starts_dash(prefix);
    result.flags = u32::from(end_options);
    if end_options || !dash {
        if !consumed.changed_directory
            && command.children.is_empty()
            && command.first.is_empty()
            && (command.source != DIRECTORIES || !positional)
        {
            result.flags |= 2;
        }
        if !positional && !end_options {
            for reference in command.children {
                let child = catalog.node(reference)?;
                out.push(catalog, field(child, 0), field(child, 1))?;
            }
            out.items(catalog, command.first)?;
        }
        if !consumed.changed_directory && (!positional || command.source == PATHS) {
            result.source = command.source;
        }
    }
    if !end_options
        && (dash
            || (command.flags_on_blank && prefix.is_empty() && out.len == 0 && result.source == 0))
    {
        for record in command.options {
            let flag = Flag::read(record)?;
            if consumed.names.contains(flag.name) || consumed.groups.contains(catalog.group(flag)?)
            {
                continue;
            }
            // The packer has already chosen the insertion spelling (including
            // Terraform's single-dash options followed by an equals sign).
            out.push(catalog, flag.insert, flag.detail)?;
            if prefix == b"-" && flag.short != 0 {
                out.push(catalog, flag.short, flag.detail)?;
            }
        }
    }
    if result.flags & 2 != 0 {
        let path_kind = match result.source {
            0 => root_path,
            DIRECTORIES => 3,
            PATHS => 2,
            _ => 0, // Branches and scripts never trigger a path offer.
        };
        result.flags |= path_kind << 2;
    }
    Ok(result)
}

/// # Safety
/// The caller keeps all three input regions readable for the indicated lengths.
/// Empty input strings may use null pointers. The result and capacity writable
/// item slots are disjoint from all input regions and from each other. Partial
/// items on failure must be ignored. Only success publishes the match.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn aime_terminal_match(
    data: *const u8,
    len: usize,
    before: *const u8,
    before_len: usize,
    after: *const u8,
    after_len: usize,
    result: *mut AimeTerminalMatch,
    out: *mut AimeTerminalItem,
    capacity: usize,
) -> i32 {
    catch_unwind(|| {
        if !(HEADER..=u32::MAX as usize).contains(&len)
            || !valid_buffer(result, 1)
            || (capacity != 0 && !valid_buffer(out, capacity))
        {
            return INVALID;
        }
        if before_len > 2048 || after_len > 2048 {
            return REJECT;
        }
        // SAFETY: Caller supplies the regions; borrowed validates sizes and nullability.
        let (Some(data), Some(before), Some(after)) = (unsafe {
            (
                borrowed(data, len),
                borrowed(before, before_len),
                borrowed(after, after_len),
            )
        }) else {
            return INVALID;
        };
        let slots = if capacity == 0 {
            &mut [][..]
        } else {
            // SAFETY: The caller supplies disjoint writable slots. No initial
            // value is required and the checked allocation has capacity items.
            unsafe {
                slice::from_raw_parts_mut(out.cast::<MaybeUninit<AimeTerminalItem>>(), capacity)
            }
        };
        let mut output = Output { slots, len: 0 };
        match parse(Catalog(data), before, after, &mut output) {
            Ok(value) => {
                // SAFETY: The result pointer is writable and checked above.
                unsafe { result.write(value) };
                output.len as i32
            }
            Err(status) => status,
        }
    })
    .unwrap_or(INTERNAL)
}
