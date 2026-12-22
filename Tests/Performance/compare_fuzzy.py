"""Compare two FuzzyStartup binaries and resource sets. Every cold run gets an empty home."""
import argparse
import hashlib
import json
import os
from pathlib import Path
from statistics import median
import subprocess
import tempfile

parser = argparse.ArgumentParser()
for name in ("old", "old_resources", "new", "new_resources", "out"):
    parser.add_argument(name, type=lambda arg: Path(arg).resolve(strict=True))
parser.add_argument("--verify", action="store_true")
parser.add_argument("--rounds", type=int, default=10)
args = parser.parse_args()
if args.rounds < 1:
    parser.error("rounds must be positive")

run = Path(tempfile.mkdtemp(prefix="verify-" if args.verify else "timing-", dir=args.out))
print(run, flush=True)
variants = {"old": (args.old, args.old_resources), "new": (args.new, args.new_resources)}
summary = {}
manifest = {name: {"binary": str(exe), "sha256": hashlib.sha256(exe.read_bytes()).hexdigest(),
                   "resources": str(root), "version": (root / "fuzzy-version-wanxiang").read_text().strip()}
            for name, (exe, root) in variants.items()}
same_version = manifest["old"]["version"] == manifest["new"]["version"]
if not same_version:
    # Legacy IDs included the prism build timestamp. Only compare across
    # fingerprints if the underlying dictionaries and rules are identical.
    files = ["build/ai_pinyin_wanxiang.table.bin", "wanxiang-lts-zh-hans.gram", "ai_pinyin_wanxiang.schema.yaml",
             "default.yaml", "default.custom.yaml", "key_bindings.yaml", "punctuation.yaml", "symbols.yaml"]
    for layout in ("flypy", "sogou", "mspy"):
        files.extend([f"ai_shuangpin_{layout}.schema.yaml", f"shuangpin-{layout}.algebra"])
    def digest(path):
        h = hashlib.sha256()
        with path.open("rb") as f:
            for part in iter(lambda: f.read(1024 * 1024), b""):
                h.update(part)
        return h.digest()
    for filename in files:
        if digest(args.old_resources / filename) != digest(args.new_resources / filename):
            parser.error(f"Cannot compare different resource versions: {filename}")
(run / "manifest.json").write_text(json.dumps(manifest, indent=2))


def once(exe, root, home, scheme, mask, mode, log, reused=False):
    env = dict(os.environ, HOME=str(home), CFFIXED_USER_HOME=str(home), TMPDIR=str(home)+"/",
               SWIFT_BACKTRACE="enable=no")
    with log.with_suffix(".log").open("wb") as err:
        proc = subprocess.run([exe, root, home, scheme, str(mask), mode], cwd=home, env=env,
                              stdout=subprocess.PIPE, stderr=err, timeout=40)
    if proc.returncode:
        raise SystemExit(f"Driver failed: {log}.log")
    record = json.loads(proc.stdout)
    assert (record["scheme"], record["mask"], record["reused"]) == (scheme, mask, reused)
    staging = home / "Rime/build"
    markers = list(staging.glob("ai_fuzzy_*.ready"))
    schema_id = record["schema_id"]
    if record["direct"]:
        assert not list(staging.glob("ai_fuzzy_*")), log
        assert not list((home / "Rime").glob("ai_fuzzy_*")), log
        record["ready_ns"] = None
        staging = root / "build"
    else:
        assert len(markers) == 1 and markers[0].stem == schema_id, log
        record["ready_ns"] = markers[0].stat().st_mtime_ns
    assert (staging / (schema_id + ".schema.yaml")).stat().st_size > 0
    assert (staging / (schema_id + ".prism.bin")).stat().st_size > 0
    legacy = (root / "Fuzzy" / (schema_id + ".plist")).is_file()
    block = root / "Fuzzy" / f"wanxiang-{scheme}-{(mask - 1) // 32}.lzfse"
    assert record["packaged"] == (legacy or record["direct"] or block.is_file()), log
    log.with_suffix(".json").write_text(json.dumps(record, ensure_ascii=False))
    return record


def compare(scheme, mask, mode, rounds):
    label = f"{scheme}-{mask}-{mode}"
    results = {}
    reference = None
    for i in range(rounds):
        for name in (variants if i % 2 == 0 else reversed(variants)):
            exe, root = variants[name]
            with tempfile.TemporaryDirectory(prefix="aime-fuzzy-") as folder:
                cold = None
                for cache in (["cold"] if mode == "verify" else ["cold", "disk"]):
                    log = run / f"{label}-{i}-{name}-{cache}"
                    data = once(exe, root, Path(folder), scheme, mask, mode, log, cache == "disk")
                    if name == "new":
                        assert data["packaged"], log
                        if bin(mask).count("1") <= 2 or mask == 2047:
                            assert data["direct"], log
                        elif mode == "verify" and mask == 7 and not data["direct"]:
                            cached = Path(folder) / "Rime/build" / (data["schema_id"] + ".schema.yaml")
                            with cached.open("ab") as stream:
                                stream.write(b"\n# stale cache\n")
                            repaired = once(exe, root, Path(folder), scheme, mask, mode, run / (label + "-repair"), True)
                            assert repaired["packaged"] and repaired["checks"] == data["checks"], log
                    if cold:
                        assert data["ready_ns"] == cold["ready_ns"], log
                    else:
                        cold = data
                    checks = (data["schema_id"] if same_version else None, data["checks"])
                    if reference is None:
                        reference = checks
                    if reference != checks:
                        raise SystemExit(f"Schema or candidate mismatch: {log}.json")
                    for m in data["metrics"]:
                        for key in ("wall_us", "cpu_us", "p95_us", "p99_us", "max_us"):
                            k = f"{cache}.{m['scene']}.{key}"
                            results.setdefault(k, {}).setdefault(name, []).append(m[key])
    rows = {}
    for key, values in results.items():
        a, b = values["old"], values["new"]
        rows[key] = dict(old=median(a), new=median(b), worst_new=max(b),
                         gain_pct=median(100 * (x-y)/x for x, y in zip(a, b)) if min(a) > 0 else None)
    summary[label] = rows
    (run / "summary.json").write_text(json.dumps(summary, indent=2))
    print(label, "passed", rows["cold."+("prepare" if mode == "prepare" else "first")+".wall_us"], flush=True)


if args.verify:
    for layout in ["quanpin", "flypy", "mspy", "sogou"]:
        for bits in [1 << i for i in range(11)] + [2047, 264, 7, 33, 63, 96, 1025, 2046]:
            compare(layout, bits, "verify", 1)
else:
    for bits, mode in [(256, "prepare"), (264, "prepare"), (7, "prepare"), (256, "first"), (264, "first"), (7, "first")]:
        compare("quanpin", bits, mode, args.rounds)
