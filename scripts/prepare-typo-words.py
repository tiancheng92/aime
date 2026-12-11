"""Keep the most frequent Wanxiang word for each full-pinyin spelling."""

from pathlib import Path
import sys


def prepare(source: Path, destination: Path) -> None:
    words = {}
    with source.open(encoding="utf-8") as stream:
        for line in stream:
            fields = line.rstrip("\n").split("\t")
            if len(fields) != 3 or not fields[2].isdigit():
                continue
            term, reading, raw = fields
            weight = int(raw)
            if weight < 2000 or not 2 <= len(term) <= 6:
                continue
            code = reading.replace(" ", "")
            if not (code.isascii() and code.isalpha() and code.islower() and len(code) <= 20):
                continue
            if code not in words or weight > words[code][0]:
                words[code] = (weight, term)
    if not words:
        raise ValueError(f"No frequent pinyin entries in {source}")
    with destination.open("w", encoding="utf-8") as stream:
        for code, (weight, term) in sorted(words.items()):
            stream.write(f"{code}\t{term}\t{weight}\n")


if __name__ == "__main__":
    prepare(Path(sys.argv[1]), Path(sys.argv[2]))
