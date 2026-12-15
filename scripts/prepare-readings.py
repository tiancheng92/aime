"""Compile the signed Wanxiang readings into the mmap layout used by hints_batch.rs."""
import hashlib
import itertools
from pathlib import Path
import sqlite3
import struct
import sys
import unicodedata


def strip_tones(text: str) -> str:
    text = unicodedata.normalize("NFD", text.lower()).replace("u\u0308", "v")
    return "".join(c for c in text if not unicodedata.combining(c))


def packed(width, code, weight):
    parts = code.split()
    if len(parts) != width:
        raise ValueError(f"Wrong syllable count: {code}")
    row = bytearray(struct.pack("<q", weight))
    for part in parts:
        if not (part.isascii() and part.isalpha() and part.islower() and 1 <= len(part) <= 6):
            raise ValueError(f"Invalid syllable: {part}")
        row.extend(struct.pack("<6sBx", part.encode(), len(part)))
    return row


def groups(db):
    # The original WITHOUT ROWID tables break weight ties by reading code.
    for table, key in (("char_readings", "ch"), ("word_readings", "term")):
        rows = db.execute(f"SELECT {key},code,toned,weight FROM {table} WHERE length({key}) <= 8 "
                          f"ORDER BY {key},weight DESC,code")
        for term, readings in itertools.groupby(rows, lambda row: row[0]):
            yield term, list(readings), False
    # Explicit standard readings take priority. The remaining wrong-code
    # entries are only used for mismatch hints, never for segmentation.
    rows = db.execute("""SELECT term,wrong_code,toned,0 FROM cuoyin_hints c
                         WHERE length(term) <= 8 AND NOT EXISTS
                         (SELECT 1 FROM word_readings w WHERE w.term = c.term)
                         ORDER BY term,wrong_code""")
    for term, readings in itertools.groupby(rows, lambda row: row[0]):
        yield term, list(readings), True


def compile_table(db, version):
    # Each distinct key gets one record. Use a power-of-two probing table
    # with load <= 1/2; collisions always compare the original UTF-8 bytes.
    n = sum(db.execute(f"SELECT count(DISTINCT {key}) FROM {table} WHERE length({key}) <= 8").fetchone()[0]
            for table, key in (("char_readings", "ch"), ("word_readings", "term"), ("cuoyin_hints", "term")))
    if not n:
        raise ValueError("No readings")
    slots = 1 << (2 * n - 1).bit_length()
    data = bytearray(struct.pack("<8sII32s", b"AIMEHNT1", slots, 0, version))
    data.extend(bytes(slots * 4))
    for term, readings, wrong in groups(db):
        key = term.encode()
        h = 2166136261
        for byte in key:
            h = ((h ^ byte) * 16777619) & 0xffff_ffff
        slot = h & (slots - 1)
        while struct.unpack_from("<I", data, 48 + 4 * slot)[0]:
            slot = (slot + 1) & (slots - 1)
        struct.pack_into("<I", data, 48 + 4 * slot, len(data))
        width = len(term)
        data.extend(struct.pack("<BBBB", len(key), width, len(readings), wrong))
        data.extend(key)
        data.extend(bytes(-len(data) % 8))
        # Match the existing Rust Segment format. A cuoyin-only record
        # stores all correct rows followed by their paired incorrect rows.
        for incorrect in range(1 + int(wrong)):
            for _, code, toned, weight in readings:
                value = strip_tones(toned) if wrong and not incorrect else code
                data.extend(packed(width, value, weight))
        for _, _, toned, _ in readings:
            text = toned.encode()
            if not 0 < len(text) <= width * 15:
                raise ValueError(f"Invalid toned reading: {toned}")
            data.append(len(text))
            data.extend(text)
    struct.pack_into("<I", data, 12, len(data))
    return data


def build(root: Path):
    source = root / "pinyin-readings.sqlite3"
    output = root / "pinyin-readings.bin"
    digest = hashlib.sha256(Path(__file__).read_bytes())
    with source.open("rb") as stream:
        for chunk in iter(lambda: stream.read(256 * 1024), b""):
            digest.update(chunk)
    version = digest.digest()
    # Regenerate on either a dictionary or layout change, including builds
    # reusing an older signed engine. Never modify the input database.
    if output.is_file():
        with output.open("rb") as f:
            header = f.read(48)
        if (header[:8] == b"AIMEHNT1" and header[16:] == version
                and int.from_bytes(header[12:16], "little") == output.stat().st_size):
            return
    db = sqlite3.connect(source.resolve().as_uri() + "?mode=ro&immutable=1", uri=True)
    try:
        output.write_bytes(compile_table(db, version))
    finally:
        db.close()


if __name__ == "__main__":
    build(Path(sys.argv[1]))
