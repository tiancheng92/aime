"""Import only reviewed literal values from a pinned Fig snapshot, never JavaScript."""

import hashlib
import json
import re
from pathlib import Path
from urllib.request import urlopen


REVISION = "aef52acff84c45edde61ae610cc2c964802b9a38"
CATALOG_CACHE = Path.home() / "Library/Caches/AIME/terminal-catalog" / REVISION
SHA256 = {
    "cargo": "141f574fd1613a8608d2c841672d0c281badc3681a2568953e1a1b554b8405b8",
    "curl": "2d8541c325dcaccce3e466bad07f62137750eae994698a28d5d18737b9bda069",
    "docker": "3529f00f9775ed9005d30750713eb7ff3cf3d65a987d88fb92fad5158c5856b0",
    "eza": "9df52cb5387e891d1a10868c3468bd1715f59b1c4675b771be505b4b7b949f94",
    "kubectl": "ba4c4efdf8725b6e5857f7d4b6b865f1e5904c1ae0089d5e9831e3fce643343b",
    "rg": "9819666d4bfda5f5402f35dc67c1609d171e8e0bb00eb0db3b1dbeeabbfe628f",
}

# Each entry points to the suggestions: line in src/<command>.ts. Review the
# surrounding option and its applicability when updating the snapshot.
SUGGESTIONS = {
    "cargo build": {"--color": 900},
    "curl": {"--request": 177},
    # Use buildx build's equivalent static list. build uses a .map() callback.
    "docker build": {"--progress": 4058},
    "eza": {"--color": 76, "--sort": 199, "--time": 297},
    "kubectl apply": {"--dry-run": 263},  # sharedOpts.dryRun
    "kubectl patch": {"--type": 2980},
    "kubectl run": {"--restart": 3423},
    "rg": {"--color": 77, "--engine": 172},
}


def source(cache: Path, name: str) -> str:
    digest = SHA256[name]
    path = cache / "src" / (name + ".ts")
    if path.is_file():
        data = path.read_bytes()
    else:
        url = f"https://raw.githubusercontent.com/withfig/autocomplete/{REVISION}/src/{name}.ts"
        with urlopen(url, timeout=30) as response:
            data = response.read(1024 * 1024)
    if hashlib.sha256(data).hexdigest() != digest:
        raise ValueError(f"Unexpected Fig source digest for {path}")
    if not path.exists():
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(data)
    return data.decode("utf-8")


# Only these literals occur in the reviewed lists. Reject computed expressions,
# arbitrary properties, and the entire list if it has a nonliteral item.
_WORD = r'"[a-zA-Z0-9_.+-]+"'
_ITEM = re.compile(
    rf'\s*(?:({_WORD})|\{{\s*name:\s*({_WORD}|\[{_WORD}(?:,\s*{_WORD})*\])'
    r'(?:,\s*description:\s*"(?:[^"\\]|\\.)*")?,?\s*\})\s*(?:,|(?=\]))'
)


def literal_values(text: str) -> list[str]:
    if not text.startswith("suggestions: ["):
        raise ValueError("Expected Fig suggestions array")
    pos = len("suggestions: [")
    values = []
    while match := _ITEM.match(text, pos):
        value = json.loads(match[1] or match[2])
        # Multiple names describe aliases for one value. Prefer the first.
        values.append(value[0] if isinstance(value, list) else value)
        pos = match.end()
    if not values or not re.match(r"\s*\],", text[pos:]):
        raise ValueError("Unsupported Fig expression")
    return values


def load_fig(cache: Path) -> dict[str, dict[str, list[str]]]:
    sources = {name: source(cache, name).splitlines() for name in SHA256}
    result = {}
    for command, options in SUGGESTIONS.items():
        lines = sources[command.split()[0]]
        result[command] = {}
        for option, line in options.items():
            if f'"{option}"' not in "\n".join(lines[line - 10:line - 1]):
                raise ValueError(f"Missing Fig option {command} {option} near line {line}")
            result[command][option] = literal_values("\n".join(lines[line - 1:line + 64]).lstrip())
    return result


if __name__ == "__main__":
    print(json.dumps(load_fig(CATALOG_CACHE / "fig"), indent=2))
