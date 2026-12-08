"""Build offline exact-reading indexes for the optional professional dictionaries."""

import csv
from pathlib import Path
import re
import sqlite3
import sys
import tempfile
import unicodedata


# Phrase-specific corrections to THUOCL-pinyin's automatically generated readings.
THUOCL_READINGS = {
    "medical": {
        "多普勒": "duo pu le", "调经": "tiao jing", "肋": "lei", "椎": "zhui",
        "着丝粒": "zhuo si li",
    },
    "finance": {"还款": "huan kuan", "长盛": "chang sheng"},
    "technology": {
        "长连接": "chang lian jie", "长链接": "chang lian jie", "长按": "chang an",
        "变长": "bian chang", "最长链": "zui chang lian", "重载": "chong zai",
    },
}
MISSPELLINGS = {"强联通分量", "双联通分量", "超氧化物岐化酶"}
TECHNOLOGY_SPELLINGS = {word.lower(): word for word in (
    "API ASCII CPU CSS DNS GPU HTML HTTP HTTPS IDE IP JDBC JDK JSON JVM LAN MVC "
    "NFC PDF PHP RAM ROM RPC SDK SQL SSH SSL TCP TLS UDP UI URI URL USB UUID XML "
    "Android C Docker Git GitHub Go Hadoop iOS iPad iPhone Java JavaScript jQuery "
    "Kubernetes Linux Mac macOS MongoDB MySQL Node Oracle PostgreSQL Python Redis Spring "
    "SQLite Swift Tomcat TypeScript Unix Vue Web Windows Xcode"
).split()}
TECHNOLOGY_SPELLINGS["wifi"] = "Wi-Fi"


def sources(directory):
    for manifest in sorted(directory.glob("*.tsv")):
        if manifest.name == "local.tsv":
            continue
        with manifest.open(encoding="utf-8") as stream:
            for number, line in enumerate(stream, 1):
                if not line.strip() or line.startswith("#"):
                    continue
                slug, title, kind, url, digest, attribution = line.rstrip("\r\n").split("\t")
                if not (re.fullmatch("[a-z][a-z0-9_]*", slug) and title and attribution
                        and url.startswith("https://") and re.fullmatch("[0-9a-f]{64}", digest)):
                    raise ValueError(f"Invalid dictionary source in {manifest}:{number}")
                yield slug, title, kind, url, digest


def source_entries(path, kind):
    if kind.startswith("cedict:"):
        from domain_cedict import entries
        yield from entries(path, kind.split(":", 1)[1])
        return
    with path.open(encoding="utf-8-sig", newline="") as data:
        if kind == "thuocl":
            for row in csv.DictReader(data):
                yield row["simp_word"], row["pinyin"], int(row["freq"])
        elif kind in {"rime", "wanxiang_mixed"}:
            for line in data:
                if line.strip() == "...":
                    break
            for line in data:
                if line.startswith("#"):
                    continue
                fields = line.rstrip("\r\n").split("\t")
                if len(fields) >= 2 and fields[1]:
                    weight = fields[2] if len(fields) > 2 else ""
                    term, reading = fields[:2]
                    if kind == "wanxiang_mixed":
                        if not re.search("[a-zA-Z]", term):
                            continue
                        # The source encodes a visible hyphen as literal "-" or spoken "减".
                        # Product names such as Type-C and Wi-Fi are typed as typec and wifi.
                        reading = re.sub(r"([A-Za-z]+)'jiǎn'([A-Za-z]+)", r"\1\2", reading)
                        reading = reading.replace("-", "").replace("'", " ")
                    yield term, reading, int(weight) if weight.isdecimal() else 1
        else:
            raise ValueError(f"Unknown dictionary format: {kind}")


def normalized_entries(slug, path, kind):
    spellings = {}
    for term, phonetic, weight in source_entries(path, kind):
        if term in MISSPELLINGS:
            continue
        if kind == "thuocl":
            if slug == "technology" and re.search("[a-zA-Z]", term):
                term = re.sub("[A-Za-z]+", lambda m: TECHNOLOGY_SPELLINGS.get(m[0].lower(), m[0]), term)
                term = term.replace("Mac地址", "MAC地址")
                # The source orders variants by descending document frequency.
                term = spellings.setdefault((term.casefold(), phonetic.lower()), term)
            syllables = phonetic.split()
            if len(term) == len(syllables):
                for phrase, replacement in THUOCL_READINGS.get(slug, {}).items():
                    for occurrence in re.finditer(phrase, term):
                        syllables[occurrence.start():occurrence.end()] = replacement.split()
                phonetic = " ".join(syllables)
        # Preserve written abbreviations in mixed terms such as IP地址.
        if not re.search(r"[\u3400-\u9fff\U00020000-\U000323af]", term):
            continue
        # Strip Mandarin tones while retaining the diaeresis distinction in lü and nü.
        reading = unicodedata.normalize("NFD", phonetic.lower()).replace("u\u0308", "v").replace("u:", "v")
        reading = "".join(c for c in reading if not unicodedata.combining(c))
        if kind == "rime":
            reading = re.sub(r"(?<=[a-z])[1-5](?=\s|$)", "", reading)
        reading = " ".join(reading.split())
        if re.fullmatch("[a-z]+(?: [a-z]+)*", reading):
            yield reading.replace(" ", ""), slug, term, reading, max(0, weight)


def index_rows(registry, cache, local, titles):
    def register(slug, title):
        if titles.setdefault(slug, title) != title:
            raise ValueError(f"Inconsistent titles for {slug}")

    for slug, title, kind, _, digest in registry:
        register(slug, title)
        yield from normalized_entries(slug, cache / ("domain-" + digest), kind)
    if local.exists():
        with local.open(encoding="utf-8") as data:
            for number, line in enumerate(data, 1):
                if not line.strip() or line.startswith("#"):
                    continue
                fields = line.rstrip("\r\n").split("\t")
                if len(fields) != 4:
                    raise ValueError(f"Expected four tab-separated fields at {local}:{number}")
                slug, title, term, reading = fields
                if not (re.fullmatch("[a-z][a-z0-9_]*", slug) and title and term.strip()
                        and re.fullmatch("[a-z]+(?: [a-z]+)*", reading)):
                    raise ValueError(f"Invalid local dictionary entry at {local}:{number}")
                register(slug, title)
                yield reading.replace(" ", ""), slug, term, reading, 1


def build(registry, cache, local, target):
    titles = {}
    with tempfile.NamedTemporaryFile(dir=target.parent, delete=False) as temporary:
        scratch = Path(temporary.name)
    try:
        db = sqlite3.connect(scratch)
        try:
            db.executescript("""
                CREATE TABLE domains(
                    slug TEXT PRIMARY KEY, title TEXT NOT NULL, entries INTEGER NOT NULL
                );
                CREATE TABLE terms(
                    code TEXT NOT NULL, domain TEXT NOT NULL, term TEXT NOT NULL,
                    reading TEXT NOT NULL, weight INTEGER NOT NULL,
                    PRIMARY KEY(code, domain, term, reading)
                ) WITHOUT ROWID;
            """)
            db.executemany("""
                INSERT INTO terms VALUES (?,?,?,?,?)
                ON CONFLICT(code,domain,term,reading) DO UPDATE SET weight=max(weight,excluded.weight)
            """, index_rows(registry, cache, local, titles))
            db.execute("""CREATE INDEX mixed_terms_by_code ON terms(code,domain,weight DESC)
                          WHERE term GLOB '*[A-Za-z]*'""")
            counts = dict(db.execute("SELECT domain, count(*) FROM terms GROUP BY domain"))
            first = ["medical", "finance", "technology"]
            order = [slug for slug in first if slug in titles]
            order.extend(sorted(titles.keys() - set(first), key=titles.get))
            for slug in order:
                if slug not in counts:
                    raise ValueError(f"Empty dictionary: {slug}")
                db.execute("INSERT INTO domains VALUES (?,?,?)", (slug, titles[slug], counts[slug]))
            db.commit()
            if not titles or db.execute("PRAGMA quick_check").fetchone() != ("ok",):
                raise ValueError("Incomplete professional dictionary database")
        finally:
            db.close()
        scratch.chmod(0o644)
        scratch.replace(target)
    finally:
        scratch.unlink(missing_ok=True)


if __name__ == "__main__":
    directory = Path(sys.argv[1])
    registry = list(sources(directory))
    if sys.argv[2] == "--downloads":
        for url, digest in dict.fromkeys((url, digest) for _, _, _, url, digest in registry):
            print(digest, url, sep="\t")
    else:
        build(registry, Path(sys.argv[2]), directory / "local.tsv", Path(sys.argv[3]))
