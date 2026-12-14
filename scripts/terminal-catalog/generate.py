# /// script
# requires-python = ">=3.11,<3.15"
# dependencies = ["PyYAML==6.0.3", "tree-sitter==0.25.2", "tree-sitter-typescript==0.23.2"]
# ///
"""Refresh the reviewed offline catalog on Apple silicon. Normal builds never call this."""
import argparse
from concurrent.futures import ThreadPoolExecutor
import hashlib
import json
from pathlib import Path
import re
import subprocess
import tarfile
import tempfile
from urllib.request import urlopen

import yaml

import fig
from extended import additional_rules

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
CACHE = ROOT / ".build/catalog-lab"
OUTPUT = ROOT / "Resources/TerminalCatalog"
VERSION = "1.8.6"
ARCHIVE_SHA = "25e1cb99e6e7474afa768969a4185f2cc16e5a44f8823d7e9ac0559a2fa0d380"
# Keep the original Swift providers available even if the bundle is damaged.
BUILTIN = set("git kubectl docker yarn cd ls tail head grep tar".split())
WORD = re.compile(r"[a-zA-Z0-9][a-zA-Z0-9_.+-]*")
FLAG = re.compile(r"--?[a-zA-Z0-9][a-zA-Z0-9_.-]*")

# Labels here are for literal argument values, never shell snippets.
VALUES = {
    "--color": {"auto": "自动判断是否着色", "always": "始终使用颜色", "never": "禁用颜色", "ansi": "使用 ANSI 颜色"},
    "--engine": {"default": "默认正则引擎", "pcre2": "使用 PCRE2 引擎", "auto": "按表达式自动选择"},
    "--request": {"GET": "获取资源", "HEAD": "仅请求响应头", "POST": "提交数据", "PUT": "写入完整资源",
                  "DELETE": "删除资源", "CONNECT": "建立隧道", "OPTIONS": "查询支持的操作",
                  "TRACE": "请求回显", "PATCH": "局部更新资源"},
    "--progress": {"auto": "自动选择进度样式", "plain": "逐行输出进度", "tty": "交互式进度显示"},
    "--sort": {"name": "按名称排序", "Name": "按名称区分大小写", "extension": "按扩展名排序",
               "Extension": "按扩展名区分大小写", "size": "按大小排序", "inode": "按索引节点排序",
               "type": "按文件类型排序", "none": "保留原顺序", "date": "按日期排序", "age": "按时间排序"},
    "--dry-run": {"none": "执行实际变更", "client": "仅在客户端预演", "server": "在服务端预演"},
    "--type": {"json": "使用 JSON 补丁", "merge": "合并补丁", "strategic": "按资源策略合并"},
    "--restart": {"Always": "总是重启", "OnFailure": "失败时重启", "Never": "不自动重启"},
}
VALUES["--time"] = {"modified": "修改时间", "changed": "元数据变更时间", "accessed": "访问时间", "created": "创建时间"}
VALUES["--sort"].update(VALUES["--time"])


def export(roots):
    """Run only 'spec' with a private home, empty working directory and no user configuration."""
    archive = CACHE / "archive.tar.gz"
    CACHE.mkdir(parents=True, exist_ok=True)
    if not archive.exists() or hashlib.sha256(archive.read_bytes()).hexdigest() != ARCHIVE_SHA:
        url = f"https://github.com/carapace-sh/carapace-bin/releases/download/v{VERSION}/carapace-bin_{VERSION}_darwin_arm64.tar.gz"
        with urlopen(url, timeout=90) as response:
            data = response.read(40 * 1024 * 1024)
        if hashlib.sha256(data).hexdigest() != ARCHIVE_SHA:
            raise ValueError("Carapace archive checksum mismatch")
        archive.write_bytes(data)
    with tempfile.TemporaryDirectory(dir=CACHE) as private:
        tool = Path(private) / "carapace"
        with tarfile.open(archive) as tar:
            tool.write_bytes(tar.extractfile("carapace").read())
            if tar.extractfile("LICENSE").read() != (OUTPUT / "Carapace-LICENSE.txt").read_bytes():
                raise ValueError("Review the new Carapace license before updating")
        tool.chmod(0o700)
        def run(*args):
            return subprocess.check_output([tool, *args], cwd=private, timeout=8,
                                           env={"HOME": private, "PATH": "/usr/bin:/bin", "LANG": "en_US.UTF-8"})

        def read_spec(root):
            data = run(root, "spec")
            spec = yaml.load(data, Loader=yaml.CBaseLoader)
            if spec and spec.get("name", "").split(" ")[0] == root:
                return root, spec
            if root in roots:
                raise ValueError(f"Unexpected spec for {root}")
            return root, {}

        # Bridge-only definitions delegate to an installed CLI. Never invoke them.
        available = json.loads(run("--list"))
        names = {key for key, definitions in available.items()
                 if WORD.fullmatch(key) and definitions[0]["group"] != "bridge"}
        with ThreadPoolExecutor(max_workers=4) as workers:
            yield from workers.map(read_spec, sorted(roots | names))


def labels():
    seen = set()
    for source in sorted(HERE.glob("*.zh.tsv")):
        for i, line in enumerate(source.read_text().splitlines(), 1):
            path, name, detail = line.split("\t")
            if (not all(WORD.fullmatch(p) for p in path.split(" ")) or
                    not (WORD.fullmatch(name) or FLAG.fullmatch(name)) or
                    not re.search("[一-鿿]", detail) or (path, name) in seen):
                raise ValueError(f"Invalid or duplicate label: {source}:{i} {line}")
            seen.add((path, name))
            yield path, name, detail


def child(node, name):
    return next((sub for sub in node.get("commands", []) if sub["name"].split()[0] == name), None)


def flag_info(node, name):
    for section in ("flags", "persistentflags"):
        for definition in node.get(section, {}):
            keys = definition.rstrip("!?=*&").split(", ")
            if name in keys:
                short = keys[0] if name != keys[0] and FLAG.fullmatch(keys[0]) else None
                return short, definition[len(", ".join(keys)):], section == "persistentflags"
    return None


def generate(rows, specs):
    enums = fig.load_fig(CACHE / "fig")
    # Keep the non-mutating preview first in the menu.
    preview = sorted(enums["kubectl apply"]["--dry-run"], key=["client", "server", "none"].index)
    # Cargo defines this option globally. Fig supplies its possible values on build.
    enums["cargo"] = enums.pop("cargo build")
    catalog = {}
    errors = []
    aliases = {"docker build": "docker builder build", "docker run": "docker container run"}
    for path, name, detail in rows:
        root, *parts = aliases.get(path, path).split()
        node = specs[root]
        for part in parts:
            node = child(node, part) or {}
        dest = catalog.setdefault(path, {"children": [], "options": []})
        if not name.startswith("-"):
            if not child(node, name) and (path, name) != ("docker", "run"):
                errors.append(f"unknown subcommand {path} {name}")
            dest["children"].append({"value": name, "detail": detail})
            continue
        info = flag_info(node, name)
        if (path, name) == ("docker build", "--progress"):
            info = (None, "=", False)  # BuildKit option from Fig
        if not info:
            errors.append(f"unknown flag {path} {name}")
            continue
        short, suffix, persistent = info
        flag = {"name": name, "detail": detail}
        if short:
            flag["short"] = short
        if persistent:
            flag["persistent"] = True
        excludes = {other for group in node.get("exclusiveflags", []) if name.lstrip("-") in group
                    for other in group if other != name.lstrip("-")}
        if excludes:
            conflicts = sorted(key for parent, key, _ in rows
                               if parent == path and key.startswith("-") and key.lstrip("-") in excludes)
            if conflicts:
                flag["excludes"] = conflicts
        if "=" in suffix or "?" in suffix:
            values = enums.get(path, {}).pop(name, [])
            if root == "kubectl" and name == "--dry-run":
                values = preview
            flag["values"] = [{"value": v, "detail": VALUES[name][v]} for v in values]
            # Apple's curl 8.7 rejects --request=GET. Use the portable space form.
            if root in {"curl", "xcrun", "python", "jq", "find"}:
                flag["separate"] = True
            if "?" in suffix:
                flag["optionalValue"] = True
        dest["options"].append(flag)
    for path, options in enums.items():
        if options:
            errors.append(f"Fig values without a reviewed flag: {path} {list(options)}")
    if errors:
        raise ValueError("\n".join(errors))
    catalog["docker"]["children"].append({"value": "compose", "detail": "管理多容器应用"})
    catalog["docker container"] = {"children": [{"value": "run", "detail": "创建并运行容器"}], "options": []}
    for alias, source in {"python3": "python", "pip3": "pip", "docker compose": "docker-compose",
                          "docker container run": "docker run"}.items():
        for path, node in list(catalog.items()):
            if path == source or path.startswith(source + " "):
                catalog[alias + path[len(source):]] = node
    for path, node in catalog.items():
        if " " in path:
            parent, _, name = path.rpartition(" ")
            if name not in [c["value"] for c in catalog[parent]["children"]] and path != "docker container":
                raise ValueError(f"Missing parent entry for {path}")
        names = [f[key] for f in node["options"] for key in ("name", "short") if key in f]
        if len(set(names)) != len(names):
            raise ValueError(f"Ambiguous flags in {path}")
    return catalog


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--check", action="store_true", help="regenerate in memory and compare with bundled data")
    args = parser.parse_args()
    rows = list(labels())
    specs = dict(export({path.split()[0] for path, _, _ in rows}))
    catalog = generate(rows, specs)
    reviewed = BUILTIN | {path for path in catalog if " " not in path}
    extended, path_kinds = additional_rules(specs, reviewed, CACHE, OUTPUT)
    roots = sorted(reviewed | extended.keys())
    path_commands = [f"{root}\t{path_kinds[root]}" for root in roots if root in path_kinds
                     and not (catalog.get(root) or extended.get(root, {}).get(root, {})).get("children")]
    if len(roots) < 1000:
        raise ValueError(f"Only {len(roots)} usable command names")
    # Only command paths are eligible as literal alias prefixes. No alias
    # definitions, user files, argument values or executable snippets are stored.
    paths = {path + " " + item["value"] for group in [catalog, *extended.values()]
             for path, node in group.items() for item in node["children"]}
    def add_paths(path, node):
        for child_node in node.get("commands", []):
            word = child_node["name"].split(" ")[0]
            if WORD.fullmatch(word) and child_node.get("hidden") != "true":
                full = path + " " + word
                paths.add(full)
                add_paths(full, child_node)
    for root in BUILTIN:
        add_paths(root, specs.get(root, {}))
    # A flat byte index lets Swift read just the active command's definition.
    index, blocks, offset = {}, [], 0
    for root, node in sorted(extended.items()):
        block = json.dumps(node, ensure_ascii=False, separators=(",", ":"))
        size = len(block.encode())
        blocks.append(block)
        index[root] = [offset, size]
        offset += size + 1
    # One record per line keeps changes to different commands independent in code review.
    records = [json.dumps(k) + ": " + json.dumps(v, ensure_ascii=False, separators=(",", ":"))
               for k, v in sorted(catalog.items())]
    for filename, content in [("rules.json", "{\n" + ",\n".join(records) + "\n}\n"),
                              ("extended.jsonl", "\n".join(blocks) + "\n"),
                              ("index.json", json.dumps(index, indent=None, separators=(", ", ":")) + "\n"),
                              ("alias-paths.txt", "\n".join(sorted(paths)) + "\n"),
                              ("path-commands.txt", "\n".join(path_commands) + "\n"),
                              ("commands.txt", "\n".join(roots) + "\n")]:
        path = OUTPUT / filename
        if args.check:
            if content.encode() != path.read_bytes():
                raise ValueError(f"Regenerate {path}")
        else:
            path.write_bytes(content.encode())
    print(f"{len(roots)} commands including Swift built-ins, {len(extended)} additional commands")


if __name__ == "__main__":
    main()
