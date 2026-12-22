"""Build a reproducible, read-only index beside Rime/typo-words.tsv."""
import hashlib
from itertools import product
from pathlib import Path
import struct
import sys


def fnv(code: bytes) -> int:
    key = 2166136261
    for letter in code:
        key = ((key ^ letter) * 16777619) & 0xffffffff
    return key


def build(root: Path) -> None:
    source = (root / "typo-words.tsv").read_bytes()
    syllables = set((root / "syllables.txt").read_bytes().splitlines())

    def split(code, count):
        if not count:
            return [] if not code else None
        for end in range(min(6, len(code) - count + 1), 0, -1):
            if code[:end] in syllables:
                rest = split(code[end:], count - 1)
                if rest is not None:
                    return [code[:end], *rest]

    rows = {}
    offset = 0
    for line in source.splitlines(keepends=True):
        code, word, weight = line.rstrip(b"\n").split(b"\t")
        frequency = int(weight)
        term = word.decode("utf-8")
        if not (1 <= len(code) <= 22 and code.isalpha() and code.islower()
                and term and 0 < frequency <= 0xffffffff):
            raise ValueError(f"Invalid typo dictionary row at byte {offset}")
        rows[code] = (offset + 1, len(term))  # zero is the empty slot
        offset += len(line)
    if not rows:
        raise ValueError("Empty typo dictionary")

    # FNV-1a and linear probing, load factor <= 1/2. The final section can
    # be passed directly to the native index constructor without repacking.
    slots = 1 << (2 * len(rows) - 1).bit_length()
    table = bytearray(slots * 8)
    for code, (offset, count) in rows.items():
        slot = fnv(code) & (slots - 1)
        while struct.unpack_from("<I", table, slot * 4)[0]:
            slot = (slot + 1) & (slots - 1)
        struct.pack_into("<I", table, slot * 4, offset)

        # Frequencies are already in the TSV. Reuse the second half for a Bloom filter.
        units = split(code, count) if 2 <= count <= 6 else None
        if not units:
            continue
        for parts in product(*[(unit, unit[:1]) for unit in units]):
            mixed = b"".join(parts)
            if mixed == code:
                continue
            key = fnv(mixed)
            step = (key >> 16) | 1
            for i in range(5):
                bit = (key + i * step) & (slots * 32 - 1)
                table[slots * 4 + bit // 8] |= 1 << (bit % 8)

    payload = struct.pack("<I", slots) + table + b"\n".join(rows) + b"\n"
    digest = hashlib.sha256(source)
    digest.update(payload)
    (root / "typo-words.bin").write_bytes(b"AIMETYP2" + digest.digest() + payload)


if __name__ == "__main__":
    build(Path(sys.argv[1]))
