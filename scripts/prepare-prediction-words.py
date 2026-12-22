"""Index common Wanxiang words (2-6 Chinese characters) by term for ranking next-word predictions."""

from pathlib import Path
from hashlib import sha256
import sqlite3
import struct
import sys

MIN_WEIGHT = 300


def chinese(term: str) -> bool:
    return 2 <= len(term) <= 6 and all("一" <= c <= "鿿" for c in term)


def prepare(source: Path, destination: Path) -> None:
    words = {}
    with source.open(encoding="utf-8") as stream:
        for line in stream:
            fields = line.rstrip("\n").split("\t")
            if len(fields) != 3 or not fields[2].isdigit() or not chinese(fields[0]):
                continue
            weight = int(fields[2])
            if weight >= MIN_WEIGHT and weight > words.get(fields[0], 0):
                words[fields[0]] = weight
    if len(words) < 10_000:
        raise ValueError(f"Too few common words in {source}: {len(words)}")
    temporary = destination.with_suffix(".tmp")
    temporary.unlink(missing_ok=True)
    db = sqlite3.connect(temporary)
    db.execute("CREATE TABLE words(term TEXT PRIMARY KEY, weight INTEGER NOT NULL) WITHOUT ROWID")
    db.executemany("INSERT INTO words VALUES(?,?)", sorted(words.items()))
    db.commit()
    db.execute("VACUUM")
    db.close()
    temporary.replace(destination)


def pack(root: Path) -> None:
    """Group by first character. Big-endian suffixes sort in dictionary order."""
    path = (root / "prediction-words.sqlite3").resolve()
    output = root / "prediction-words.bin"
    if not path.exists():
        # An engine reused from a signed bundle only has the runtime table.
        data = output.read_bytes()
        if not data.startswith(b"AIMEPRD1") or sha256(data[:-32]).digest() != data[-32:]:
            raise ValueError("Invalid packed prediction words")
        return
    offsets = [0] * (0xa000 - 0x4e00 + 1)
    rows = bytearray()
    db = sqlite3.connect(path.as_uri() + "?mode=ro&immutable=1", uri=True)
    try:
        for term, weight in db.execute("SELECT term,weight FROM words ORDER BY term COLLATE BINARY"):
            if not chinese(term) or not MIN_WEIGHT <= weight <= 0xffffffff:
                raise ValueError(f"Invalid prediction entry: {term}")
            offsets[ord(term[0]) - 0x4e00 + 1] += 1
            rows += struct.pack("<10sI", term[1:].encode("utf-16-be"), weight)
    finally:
        db.close()
    for i in range(1, len(offsets)):
        offsets[i] += offsets[i - 1]
    if offsets[-1] < 10_000:
        raise ValueError("Incomplete prediction word database")
    data = b"AIMEPRD1" + struct.pack(f"<{len(offsets)}I", *offsets) + rows
    output.write_bytes(data + sha256(data).digest())


if __name__ == "__main__":
    if sys.argv[1] == "--pack":
        pack(Path(sys.argv[2]))
    else:
        prepare(Path(sys.argv[1]), Path(sys.argv[2]))
