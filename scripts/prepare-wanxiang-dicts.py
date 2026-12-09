"""Extract and normalize Wanxiang Base Chinese dictionaries into toneless ASCII Rime tables
and an optional lossless tone-marked pinyin correction database."""

from pathlib import Path
import re
import sqlite3
import sys
import unicodedata
import zipfile

TABLES = ("zi", "jichu", "cuoyin", "duoyin", "diming", "mingren", "yiren")
CORRECT_PHRASE_TABLES = ("jichu", "duoyin", "diming", "mingren", "yiren")
ASCII_WORD = re.compile(r"^[a-z]+$")
HAS_VOWEL = re.compile(r"[aeiouv]")
TONED_SYLLABLE = re.compile(r"^[a-zāáǎàēéěèīíǐìōóǒòūúǔùǖǘǚǜü]+$")
INLINE_CORRECTION = re.compile(r"([\u4e00-\u9fff])\(([a-zāáǎàēéěèīíǐìōóǒòūúǔùǖǘǚǜü]+)\)")


def normalize_syllable(raw: str) -> str:
    text = unicodedata.normalize("NFD", raw.lower()).replace("u\u0308", "v")
    text = "".join(ch for ch in text if not unicodedata.combining(ch))
    if text == "n":
        return "en"
    if text == "m":
        return "me"
    return text


def clean_toned(raw: str) -> str:
    return unicodedata.normalize("NFC", raw.strip().lower())


def expand_readings(syllables: list[str], allow_ng_as_en: bool) -> list[str]:
    if not allow_ng_as_en or "ng" not in syllables:
        return [" ".join("eng" if s == "ng" else s for s in syllables)]
    primary = " ".join("eng" if s == "ng" else s for s in syllables)
    # Standard Mandarin pinyin users type `en` for `嗯` phrases (e.g. `enen` -> `嗯嗯`).
    alias = " ".join("en" if s == "ng" else s for s in syllables)
    return [primary] if primary == alias else [primary, alias]


def iter_table_rows(archive: zipfile.ZipFile, name: str):
    member = f"dicts/{name}.dict.yaml"
    raw_lines = archive.read(member).decode("utf-8-sig").splitlines()
    in_body = False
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
        comment = fields[3].strip() if len(fields) >= 4 else ""
        yield term, raw_code, weight, comment


def process_table(archive: zipfile.ZipFile, name: str, output_path: Path, syllables_out: set[str]) -> None:
    merged: dict[tuple[str, str], int | None] = {}
    allow_ng_as_en = name != "zi"

    for term, raw_code, weight, _ in iter_table_rows(archive, name):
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
        raise ValueError(f"Empty Wanxiang dictionary table: dicts/{name}.dict.yaml")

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


def resolve_cuoyin_toned(term: str, raw_code: str, comment: str,
                         phrase_readings: dict[str, dict[str, tuple[str, int]]]) -> str | None:
    wrong_syls = raw_code.split()
    if len(wrong_syls) != len(term):
        return None
    wrong_code = " ".join("eng" if s == "ng" else s for s in (normalize_syllable(x) for x in wrong_syls))

    # 1. Authoritative reading from the standard Wanxiang phrase dictionaries.
    if term in phrase_readings:
        candidates = [(code, toned, w) for code, (toned, w) in phrase_readings[term].items() if code != wrong_code]
        if candidates:
            candidates.sort(key=lambda item: item[2], reverse=True)
            return candidates[0][1]

    # 2. Pure tone-marked pinyin in comment column (e.g. `chèn zhí`).
    cleaned_comment = clean_toned(comment)
    comment_parts = cleaned_comment.split()
    if len(comment_parts) == len(term) and all(TONED_SYLLABLE.match(p) for p in comment_parts):
        corrected_code = " ".join("eng" if s == "ng" else s for s in (normalize_syllable(x) for x in comment_parts))
        if corrected_code != wrong_code:
            return " ".join(comment_parts)

    # 3. Inline parenthesized character correction (e.g. `毛坯(pī)房`, `不着(zhuó)痕迹`).
    replacements = dict(INLINE_CORRECTION.findall(comment))
    if replacements:
        updated = [clean_toned(s) for s in wrong_syls]
        changed = False
        for idx, ch in enumerate(term):
            if ch in replacements:
                replacement = clean_toned(replacements[ch])
                if normalize_syllable(replacement) != normalize_syllable(updated[idx]):
                    updated[idx] = replacement
                    changed = True
        if changed:
            return " ".join(updated)
    return None


def build_readings_db(archive: zipfile.ZipFile, db_path: Path) -> None:
    char_map: dict[tuple[str, str], tuple[str, int]] = {}
    char_top: dict[str, tuple[str, str, int]] = {}

    for term, raw_code, weight, _ in iter_table_rows(archive, "zi"):
        if len(term) != 1:
            continue
        code = normalize_syllable(raw_code)
        if code == "ng":
            code = "eng"
        if not ASCII_WORD.match(code):
            continue
        toned = clean_toned(raw_code)
        w = weight or 0
        prev = char_map.get((term, code))
        if prev is None or w > prev[1]:
            char_map[(term, code)] = (toned, w)
        top = char_top.get(term)
        if top is None or w > top[2]:
            char_top[term] = (code, toned, w)

    phrase_readings: dict[str, dict[str, tuple[str, int]]] = {}
    for tname in CORRECT_PHRASE_TABLES:
        for term, raw_code, weight, _ in iter_table_rows(archive, tname):
            if len(term) < 2:
                continue
            syls = raw_code.split()
            if len(syls) != len(term):
                continue
            codes = ["eng" if s == "ng" else s for s in (normalize_syllable(x) for x in syls)]
            if not all(ASCII_WORD.match(c) for c in codes):
                continue
            code = " ".join(codes)
            toned = " ".join(clean_toned(s) for s in syls)
            w = weight or 0
            entries = phrase_readings.setdefault(term, {})
            prev = entries.get(code)
            if prev is None or w > prev[1]:
                entries[code] = (toned, w)

    cuoyin_rows: dict[tuple[str, str], str] = {}
    cuoyin_terms: set[str] = set()
    for term, raw_code, _, comment in iter_table_rows(archive, "cuoyin"):
        if len(term) < 2:
            continue
        syls = raw_code.split()
        if len(syls) != len(term):
            continue
        codes = ["eng" if s == "ng" else s for s in (normalize_syllable(x) for x in syls)]
        if not all(ASCII_WORD.match(c) for c in codes):
            continue
        wrong_code = " ".join(codes)
        corrected = resolve_cuoyin_toned(term, raw_code, comment, phrase_readings)
        if corrected:
            cuoyin_rows[(term, wrong_code)] = corrected
            cuoyin_terms.add(term)

    if db_path.exists():
        db_path.unlink()
    db_path.parent.mkdir(parents=True, exist_ok=True)
    conn = sqlite3.connect(db_path)
    try:
        conn.execute("PRAGMA journal_mode = OFF")
        conn.execute("PRAGMA synchronous = OFF")
        conn.execute("PRAGMA page_size = 4096")
        conn.execute("BEGIN")
        conn.execute(
            "CREATE TABLE char_readings ("
            "ch TEXT NOT NULL, code TEXT NOT NULL, toned TEXT NOT NULL, weight INTEGER NOT NULL, "
            "PRIMARY KEY (ch, code)) WITHOUT ROWID"
        )
        conn.execute(
            "CREATE TABLE word_readings ("
            "term TEXT NOT NULL, code TEXT NOT NULL, toned TEXT NOT NULL, weight INTEGER NOT NULL, "
            "PRIMARY KEY (term, code)) WITHOUT ROWID"
        )
        conn.execute(
            "CREATE TABLE cuoyin_hints ("
            "term TEXT NOT NULL, wrong_code TEXT NOT NULL, toned TEXT NOT NULL, "
            "PRIMARY KEY (term, wrong_code)) WITHOUT ROWID"
        )
        conn.executemany(
            "INSERT INTO char_readings VALUES (?, ?, ?, ?)",
            ((ch, code, toned, w) for (ch, code), (toned, w) in char_map.items()),
        )
        word_batch = []
        for term, entries in phrase_readings.items():
            keep_all = len(entries) > 1 or term in cuoyin_terms
            if not keep_all:
                (code, (toned, _)) = next(iter(entries.items()))
                if all(ch in char_top for ch in term):
                    default_code = " ".join(char_top[ch][0] for ch in term)
                    default_toned = " ".join(char_top[ch][1] for ch in term)
                    if default_code == code and default_toned == toned:
                        continue
            for code, (toned, w) in entries.items():
                word_batch.append((term, code, toned, w))
        conn.executemany("INSERT INTO word_readings VALUES (?, ?, ?, ?)", word_batch)
        conn.executemany(
            "INSERT INTO cuoyin_hints VALUES (?, ?, ?)",
            ((term, wrong_code, toned) for (term, wrong_code), toned in cuoyin_rows.items()),
        )
        conn.execute("COMMIT")
        conn.execute("VACUUM")
    finally:
        conn.close()


def main() -> None:
    if len(sys.argv) not in (4, 5):
        raise SystemExit("Usage: prepare-wanxiang-dicts.py <zip> <cn_dicts_dir> <syllables.txt> [pinyin-readings.sqlite3]")
    zip_path = Path(sys.argv[1])
    out_dir = Path(sys.argv[2])
    syllables_path = Path(sys.argv[3])
    readings_db = Path(sys.argv[4]) if len(sys.argv) == 5 else None
    out_dir.mkdir(parents=True, exist_ok=True)
    syllables: set[str] = set()
    with zipfile.ZipFile(zip_path) as archive:
        for table in TABLES:
            process_table(archive, table, out_dir / f"{table}.dict.yaml", syllables)
        if readings_db is not None:
            build_readings_db(archive, readings_db)
    if len(syllables) < 400:
        raise ValueError(f"Unexpectedly few syllables extracted: {len(syllables)}")
    syllables_path.write_text("\n".join(sorted(syllables)) + "\n", encoding="utf-8")


if __name__ == "__main__":
    main()
