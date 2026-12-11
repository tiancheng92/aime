"""Index common Wanxiang words (2-6 Chinese characters) by term for ranking next-word predictions."""

from pathlib import Path
import sqlite3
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


if __name__ == "__main__":
    prepare(Path(sys.argv[1]), Path(sys.argv[2]))
