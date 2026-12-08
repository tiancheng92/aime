"""Extract CC-CEDICT readings by exact subject label or selected simplified headword."""
from collections import defaultdict
from functools import lru_cache
import re


@lru_cache(maxsize=1)
def _index(path):
    by_selector = defaultdict(list)
    with path.open(encoding="utf-8") as source:
        for line in source:
            match = re.fullmatch(r"\S+ ([\u3400-\u9fff]{2,}) \[([A-Za-z0-9: ]+)\] /(.*)/", line.rstrip())
            if not match:
                continue
            word, reading, senses = match.groups()
            syllables = reading.lower().replace("u:", "v").split()
            if not all(re.fullmatch(r"[a-z]+[1-5]", syllable) for syllable in syllables):
                continue
            code = " ".join(syllable[:-1] for syllable in syllables)
            entry = (word, code, 1)
            by_selector[word].append(entry)
            # English selectors match a whole parenthesized label in a definition.
            for tag in set(re.findall(r"\(([^()]+)\)", senses.lower())):
                by_selector[tag].append(entry)
    return by_selector


def entries(path, selector):
    indexed = _index(path)
    for key in selector.split("|"):
        yield from indexed.get(key, ())
