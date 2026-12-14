"""Static command coverage outside the hand-reviewed catalog. Update time only."""
from collections import Counter
import hashlib
from pathlib import Path
import re
import tarfile
from urllib.request import urlopen

import fig
from fig_static import parse_spec


FIG_ARCHIVE = "44f11c63d150b2f77db35479871b026e0c9882e1049a29d201d0a8ab46c2aaab"
WORD = re.compile(r"[a-zA-Z0-9][a-zA-Z0-9_.+-]{0,95}")
FLAG = re.compile(r"--?[a-zA-Z0-9][a-zA-Z0-9_.-]{0,95}")
GENERIC = {"help", "version", "--help", "--version", "-help", "-version", "-h", "-V"}
HERE = Path(__file__).resolve().parent
# Do not count roots that would be filtered out by the Zsh privacy guard.
PRIVATE = re.compile(r"token|key|pass|credential|secret|auth|header|bearer|cookie|login|logout|[a-z0-9_]{32,}", re.I)
SKIP = set("bw bws vault dotenv-vault security sudo sudoedit nc netcat nmap tcpdump tshark wireshark".split())


def fig_sources(cache, output):
    path = cache / "fig" / "fig.tgz"
    if not path.exists() or hashlib.sha256(path.read_bytes()).hexdigest() != FIG_ARCHIVE:
        url = f"https://codeload.github.com/withfig/autocomplete/tar.gz/{fig.REVISION}"
        with urlopen(url, timeout=90) as response:
            data = response.read(16 * 1024 * 1024)
        if hashlib.sha256(data).hexdigest() != FIG_ARCHIVE:
            raise ValueError("Unexpected Fig archive digest")
        path.parent.mkdir(exist_ok=True, parents=True)
        path.write_bytes(data)
    with tarfile.open(path) as tar:
        base = f"autocomplete-{fig.REVISION}/"
        if tar.extractfile(base + "LICENSE").read() != (output / "Fig-LICENSE.txt").read_bytes():
            raise ValueError("Review the Fig license before updating")
        for entry in tar:
            if not entry.isfile() or entry.size > 2 * 1024 * 1024:
                continue
            if entry.name.startswith(base + "src/") and entry.name.endswith(".ts"):
                name = entry.name[len(base + "src/"):-3]
                if WORD.fullmatch(name):
                    yield name, tar.extractfile(entry).read()


def description(key, original, translations):
    if key in translations:
        return translations[key]
    # Preserve a specific upstream explanation when there is no verified translation.
    text = " ".join(original.split())
    if not text.isprintable() or not text or any(s in text for s in ("$(", "${", "`", "://")):
        return "命令选项" if key.startswith("-") else "子命令"
    return text if len(text) <= 96 else text[:95] + "…"


def normalize(name, spec, translations):
    """Never turn generators, positionals, default values or example text into insertions."""
    result = {}

    def visit(node, path, depth):
        children, options, seen = [], [], set()
        for section in ("flags", "persistentflags"):
            for definition, metadata in node.get(section, {}).items():
                keys = definition.rstrip("!?=*&").split(", ")
                marker = definition[len(", ".join(keys)):]
                text = metadata.get("description", "") if isinstance(metadata, dict) else metadata
                # argparse.SUPPRESS can survive the upstream export as a
                # description. Drop it before any generic label obscures it.
                if "&" in marker or text.strip() == "==SUPPRESS==" or text.lower().startswith("deprecated"):
                    continue
                keys = [key for key in keys if FLAG.fullmatch(key) and key not in seen]
                if not keys:
                    continue
                key = keys[-1]
                flag = {"name": key, "detail": description(key, text, translations)}
                if len(keys) > 1 and len(keys[0]) == 2:
                    flag["short"] = keys[0]
                if section == "persistentflags":
                    flag["persistent"] = True
                if "=" in marker or "?" in marker:
                    flag["values"] = []
                    if "?" in marker:
                        flag["optionalValue"] = True
                options.append(flag)
                seen.update(keys)
        for group in node.get("exclusiveflags", []):
            names = [o["name"] for o in options if o["name"].lstrip("-") in group]
            if len(names) > 1:
                for option in options:
                    if option["name"] in names:
                        option.setdefault("excludes", []).extend(k for k in names if k != option["name"])
        if depth < 6:
            for child in node.get("commands", []):
                token = child.get("name", "").split(" ")[0]
                if not WORD.fullmatch(token) or token in seen or child.get("hidden") == "true":
                    continue
                seen.add(token)
                children.append({"value": token, "detail": description(token, child.get("description", ""), translations)})
                visit(child, path + " " + token, depth + 1)
        if options or children:
            result[path] = {"options": options, "children": children}

    visit(spec, name, 0)
    entries = [item.get("name", item.get("value")) for node in result.values()
               for item in node["options"] + node["children"]]
    # Empty bridges and help-only shells are not useful coverage.
    return result if len(set(entries) - GENERIC) >= 3 else {}


def apply_overrides(entries):
    # Apply reviewed labels against the original tokens, before macOS corrections.
    for row in (HERE / "priority.tsv").read_text().splitlines():
        path, name, label = row.split("\t")
        node = entries[path.split()[0]][path]
        matches = [item for item in node["options"] + node["children"]
                   if item.get("name", item.get("value")) == name]
        if len(matches) != 1 or not re.search("[一-鿿]", label):
            raise ValueError(f"Invalid localized entry: {row}")
        matches[0]["detail"] = label

    # macOS command-line tools often lack the GNU long spellings in the export.
    for name in ("defaults", "hdiutil", "open", "say", "diskutil", "xcode-select"):
        for path, node in entries.get(name, {}).items():
            if path == "diskutil":
                node["options"] = []
                continue
            for option in node["options"]:
                if name in ("defaults", "hdiutil"):
                    option["name"] = "-" + option["name"].lstrip("-")
                if path == "hdiutil create" and option["name"] == "-filesystem":
                    option["name"] = "-fs"
                if path == "hdiutil convert" and option["name"] == "-output":
                    option["name"] = option.pop("short", "-o")
                if name == "open" and "short" in option:
                    option["name"] = option.pop("short")
                if name == "say" and option["name"] in ("--input", "--output"):
                    option["name"] += "-file"
                if "values" in option:
                    option["separate"] = True


def additional_rules(specs, reviewed, cache, output):
    translations = {}
    for row in (HERE / "common.tsv").read_text().splitlines():
        name, detail = row.split("\t")
        if name in translations or not re.search("[一-鿿]", detail):
            raise ValueError(f"Invalid translation: {row}")
        translations[name] = detail
    def skip(name):
        return name in reviewed or name in SKIP or PRIVATE.search(name)

    entries, counts = {}, Counter()
    for name, spec in specs.items():
        # This release models Xcode actions as double-dash flags. Use the Fig definition.
        if skip(name) or name == "xcodebuild":
            continue
        if rules := normalize(name, spec, translations):
            entries[name] = rules
            counts["Carapace"] += 1
    path_kinds = {}
    for name, source in fig_sources(cache, output):
        spec = parse_spec(name, source)
        if kind := spec.get("pathKind"):
            path_kinds[name] = kind
        if skip(name) or name in entries:
            continue
        if rules := normalize(name, spec, translations):
            entries[name] = rules
            counts["Fig"] += 1
    apply_overrides(entries)
    # Some Fig folder templates are suggestions for arguments which also
    # accept files. Verify the old classification when updating the snapshot.
    for row in (HERE / "path-overrides.tsv").read_text().splitlines():
        name, upstream, corrected = row.split("\t")
        if path_kinds.get(name) != upstream or corrected not in {"files", "directories"}:
            raise ValueError(f"Review path argument correction: {row}")
        path_kinds[name] = corrected
    print("Static additions:", dict(counts))
    return entries, path_kinds
