"""Build a reproducible, read-only index beside Rime/typo-words.tsv."""
import hashlib
from pathlib import Path
import struct
import sys


def build(root: Path) -> None:
    source = (root / "typo-words.tsv").read_bytes()
    rows = {}
    offset = 0
    for line in source.splitlines(keepends=True):
        code, word, weight = line.rstrip(b"\n").split(b"\t")
        frequency = int(weight)
        if not (1 <= len(code) <= 22 and code.isalpha() and code.islower()
                and word.decode("utf-8") and 0 < frequency <= 0xffffffff):
            raise ValueError(f"Invalid typo dictionary row at byte {offset}")
        rows[code] = (offset + 1, frequency)  # zero is the empty slot
        offset += len(line)
    if not rows:
        raise ValueError("Empty typo dictionary")

    # FNV-1a and linear probing, load factor <= 1/2. The final section can
    # be passed directly to the native index constructor without repacking.
    slots = 1 << (2 * len(rows) - 1).bit_length()
    table = bytearray(slots * 8)
    for code, record in rows.items():
        key = 2166136261
        for letter in code:
            key = ((key ^ letter) * 16777619) & 0xffffffff
        slot = key & (slots - 1)
        while struct.unpack_from("<I", table, slot * 8)[0]:
            slot = (slot + 1) & (slots - 1)
        struct.pack_into("<II", table, slot * 8, *record)

    payload = struct.pack("<I", slots) + table + b"\n".join(rows) + b"\n"
    digest = hashlib.sha256(source)
    digest.update(payload)
    (root / "typo-words.bin").write_bytes(b"AIMETYP1" + digest.digest() + payload)


if __name__ == "__main__":
    build(Path(sys.argv[1]))
