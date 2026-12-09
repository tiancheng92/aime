"""Generate AIME shuangpin schemas and decoding tables from Wanxiang's own spelling algebra.

Usage: prepare-shuangpin.py rime-wanxiang-base.zip syllables.txt output-dir

For each supported layout this writes, next to the other Rime data:
  ai_shuangpin_<id>.schema.yaml  Rime schema sharing ai_pinyin_wanxiang's dictionary and user dictionary
  shuangpin-<id>.algebra         the speller algebra, one rule per line (fuzzy schemas prepend their rules)
  shuangpin-<id>.tsv             code, syllable, kind ("std" or "swap") for AIME's own decoding

Wanxiang's rules target toned codes; AIME's dictionary is toneless, so the toned spellings the
rules emit are erased after their toneless forms are derived. Key-order slips (typing the final
before the initial) become extra spellings only when the swapped pair is not already a valid code.
"""

from pathlib import Path
import re
import sys
import zipfile

LAYOUTS = (("flypy", "小鹤双拼"), ("mspy", "微软双拼"), ("sogou", "搜狗双拼"))
BASE_ALPHABET = "zyxwvutsrqponmlkjihgfedcba"


def algebra_block(text: str, name: str) -> list[str]:
    """Return the rule list of base/<name>/__append without a YAML dependency."""
    lines = text.splitlines()
    try:
        start = lines.index("base:")
    except ValueError:
        raise SystemExit("wanxiang_algebra.yaml 缺少 base 段落")
    rules: list[str] = []
    inside = False
    for line in lines[start + 1:]:
        if line and not line.startswith(" "):
            break  # next top-level section
        if line.startswith("  ") and not line.startswith("   "):
            inside = line.strip() == f"{name}:"
            continue
        if inside:
            stripped = line.strip()
            if stripped.startswith("- "):
                rule = stripped[2:]
                # Rules contain no " #"; comments are separated by whitespace.
                rule = re.split(r"\s+#", rule, maxsplit=1)[0].strip()
                if rule:
                    rules.append(rule)
    if not rules:
        raise SystemExit(f"wanxiang_algebra.yaml 未找到 {name} 规则")
    return rules


def python_replacement(template: str) -> str:
    return re.sub(r"\$(\d)", r"\\g<\1>", template)


def apply_rules(syllables: list[str], rules: list[str]) -> dict[str, set[str]]:
    """Mirror librime's spelling algebra: spelling -> originating syllables."""
    script: dict[str, set[str]] = {s: {s} for s in syllables}
    for rule in rules:
        op, _, rest = rule.partition("/")
        parts = rest.split("/")
        if op == "xlit":
            source, target = parts[0], parts[1]
            if len(source) != len(target):
                raise SystemExit(f"无法解析 xlit 规则：{rule}")
            table = str.maketrans(source, target)
            updated: dict[str, set[str]] = {}
            for spelling, origins in script.items():
                updated.setdefault(spelling.translate(table), set()).update(origins)
            script = updated
        elif op == "erase":
            pattern = re.compile(parts[0])
            script = {s: o for s, o in script.items() if not pattern.fullmatch(s)}
        elif op in ("xform", "derive", "abbrev", "fuzz"):
            pattern = re.compile(parts[0])
            replacement = python_replacement(parts[1])
            updated = {} if op == "xform" else {s: set(o) for s, o in script.items()}
            for spelling, origins in script.items():
                result = pattern.sub(replacement, spelling)
                if op == "xform":
                    if result:
                        updated.setdefault(result, set()).update(origins)
                elif result != spelling and result:
                    updated.setdefault(result, set()).update(origins)
            script = updated
        else:
            raise SystemExit(f"不支持的拼写运算：{rule}")
    return script


def yaml_quote(value: str) -> str:
    return "'" + value.replace("'", "''") + "'"


def main() -> None:
    if len(sys.argv) != 4:
        raise SystemExit("Usage: prepare-shuangpin.py rime-wanxiang-base.zip syllables.txt output-dir")
    archive, syllables_path, out_dir = Path(sys.argv[1]), Path(sys.argv[2]), Path(sys.argv[3])
    with zipfile.ZipFile(archive) as zf:
        algebra_text = zf.read("wanxiang_algebra.yaml").decode("utf-8-sig")
    syllables = sorted({line.strip() for line in syllables_path.read_text("utf-8").splitlines() if line.strip()})
    out_dir.mkdir(parents=True, exist_ok=True)

    for layout, name in LAYOUTS:
        rules = algebra_block(algebra_text, name) + [r"erase/^.*\d.*$/"]
        script = apply_rules(syllables, rules)
        codes = {code: origins for code, origins in script.items()}
        alphabet = BASE_ALPHABET + (";" if any(";" in code for code in codes) else "")
        bad = [code for code in codes if len(code) != 2 or any(ch not in alphabet for ch in code)]
        if bad:
            raise SystemExit(f"{name} 生成了非双键编码：{bad[:8]}")
        covered = set().union(*codes.values())
        missing = sorted(set(syllables) - covered)
        if len(missing) > len(syllables) // 20:
            raise SystemExit(f"{name} 有过多音节没有编码：{missing[:12]}")

        swaps = []
        for code in sorted(codes):
            swapped = code[::-1]
            if code[0] != code[1] and swapped not in codes:
                swaps.append((code, swapped))
        all_rules = rules + [f"derive/^{re.escape(a)}$/{b}/" for a, b in swaps]

        (out_dir / f"shuangpin-{layout}.algebra").write_text("\n".join(all_rules) + "\n", "utf-8")
        rows = []
        for code in sorted(codes):
            for syllable in sorted(codes[code]):
                rows.append(f"{code}\t{syllable}\tstd")
        for code, swapped in swaps:
            for syllable in sorted(codes[code]):
                rows.append(f"{swapped}\t{syllable}\tswap")
        (out_dir / f"shuangpin-{layout}.tsv").write_text("\n".join(rows) + "\n", "utf-8")

        schema_id = f"ai_shuangpin_{layout}"
        algebra_yaml = "\n".join(f"    - {yaml_quote(rule)}" for rule in all_rules)
        (out_dir / f"{schema_id}.schema.yaml").write_text(f"""# Rime schema (generated by scripts/prepare-shuangpin.py from Wanxiang's {name} algebra)
# encoding: utf-8
__include: ai_pinyin_wanxiang.schema:/
schema:
  schema_id: {schema_id}
  name: {name}
  version: "1"
translator:
  prism: {schema_id}
  preedit_format: []
speller:
  alphabet: {yaml_quote(alphabet)}
  algebra:
{algebra_yaml}
""", "utf-8")
        print(f"{name}: {len(codes)} 个编码，{len(swaps)} 条键序纠错，未覆盖 {missing}", file=sys.stderr)


if __name__ == "__main__":
    main()
