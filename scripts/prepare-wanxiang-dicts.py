"""Extract and normalize Wanxiang Base Chinese dictionaries into toneless ASCII Rime tables."""

from pathlib import Path
import re
import sys
import unicodedata
import zipfile

TABLES = ("zi", "jichu", "cuoyin", "duoyin", "diming", "mingren", "yiren")
ASCII_WORD = re.compile(r"^[a-z]+$")
HAS_VOWEL = re.compile(r"[aeiouv]")


def normalize_syllable(raw: str) -> str:
    text = unicodedata.normalize("NFD", raw.lower()).replace("u\u0308", "v")
    text = "".join(ch for ch in text if not unicodedata.combining(ch))
    if text == "n":
        return "en"
    if text == "m":
        return "me"
    return text


def expand_readings(syllables: list[str], allow_ng_as_en: bool) -> list[str]:
    if not allow_ng_as_en or "ng" not in syllables:
        return [" ".join("eng" if s == "ng" else s for s in syllables)]
    primary = " ".join("eng" if s == "ng" else s for s in syllables)
    # Standard Mandarin pinyin users type `en` for `嗯` phrases (e.g. `enen` -> `嗯嗯`).
    alias = " ".join("en" if s == "ng" else s for s in syllables)
    return [primary] if primary == alias else [primary, alias]


def process_table(archive: zipfile.ZipFile, name: str, output_path: Path, syllables_out: set[str]) -> None:
    member = f"dicts/{name}.dict.yaml"
    raw_lines = archive.read(member).decode("utf-8-sig").splitlines()
    in_body = False
    merged: dict[tuple[str, str], int | None] = {}
    allow_ng_as_en = name != "zi"

    for line in raw_lines:
        if not in_body:
            if line.strip() == "...":
                in_body = True
            continue
        if not line or line.startswith("#"):
            continue
        fields = line.split("\t")
        if len(fields) < 2:
            continue
        term = fields[0].strip()
        raw_code = fields[1].strip()
        if not term or not raw_code:
            continue
        weight_text = fields[2].strip() if len(fields) >= 3 else ""
        weight = int(weight_text) if weight_text.isdecimal() else None

        norm = [normalize_syllable(s) for s in raw_code.split()]
        if not norm or not all(ASCII_WORD.match(s) for s in norm):
            continue

        for reading in expand_readings(norm, allow_ng_as_en=allow_ng_as_en):
            if name == "zi" and HAS_VOWEL.search(reading):
                syllables_out.add(reading)
            key = (term, reading)
            previous = merged.get(key)
            if key not in merged:
                merged[key] = weight
            elif weight is not None:
                merged[key] = (previous or 0) + weight

    if not merged:
        raise ValueError(f"Empty Wanxiang dictionary table: {member}")

    lines = [
        "# Rime dictionary",
        "# encoding: utf-8",
        "---",
        f"name: {name}",
        'version: "v18.2.4"',
        "sort: by_weight",
        "...",
    ]
    for (term, reading), weight in merged.items():
        if weight is None:
            lines.append(f"{term}\t{reading}")
        else:
            lines.append(f"{term}\t{reading}\t{weight}")
    output_path.write_text("\n".join(lines) + "\n", encoding="utf-8")


def main() -> None:
    if len(sys.argv) != 4:
        raise SystemExit("Usage: prepare-wanxiang-dicts.py <zip> <cn_dicts_dir> <syllables.txt>")
    zip_path = Path(sys.argv[1])
    out_dir = Path(sys.argv[2])
    syllables_path = Path(sys.argv[3])
    out_dir.mkdir(parents=True, exist_ok=True)
    syllables: set[str] = set()
    with zipfile.ZipFile(zip_path) as archive:
        for table in TABLES:
            process_table(archive, table, out_dir / f"{table}.dict.yaml", syllables)
    if len(syllables) < 400:
        raise ValueError(f"Unexpectedly few syllables extracted: {len(syllables)}")
    syllables_path.write_text("\n".join(sorted(syllables)) + "\n", encoding="utf-8")


if __name__ == "__main__":
    main()
