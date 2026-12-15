"""Run one module in isolated processes, checking outputs across runs."""
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

out, resources = map(Path, sys.argv[1:3])
suite, rounds = out.name, int(sys.argv[3])
if rounds < 1:
    raise SystemExit("rounds must be positive")
run = Path(tempfile.mkdtemp(prefix="run-", dir=out))
print(run, flush=True)
shutil.copyfile(out / "manifest.sha256", run / "manifest.sha256")
reference = {}
trace = run / "beam.plist"


def execute(name, *args, label=None):
    with tempfile.TemporaryDirectory(prefix="aime-probe-") as home, (run / f"{label or name}.log").open("wb") as log:
        env = dict(PATH="/usr/bin:/bin", HOME=home, CFFIXED_USER_HOME=home, TMPDIR=home + "/",
                   LC_ALL="en_US.UTF-8", SWIFT_BACKTRACE="enable=no")
        return subprocess.check_output([out / "bin" / name, *args], cwd=home, env=env, stderr=log, timeout=240)


def measure(name, *args, scene=""):
    key = name + ("-" + scene if scene else "")
    label = f"{key}-{iteration}"
    obj = json.loads(execute(name, *args, label=label))
    checks = obj.pop("checks", None)
    if suite == "spelling":
        checks = [row["checksum"] for row in obj["metrics"]]
    if not checks or not obj.get("metrics"):
        raise SystemExit("Missing output for " + label)
    if key not in reference:
        (run / f"{key}-reference.json").write_text(json.dumps(checks, ensure_ascii=False))
    evidence = checks, obj.get("digest")
    if reference.setdefault(key, evidence) != evidence:
        (run / f"{label}.diff").write_text(json.dumps(checks, ensure_ascii=False))
        raise SystemExit("Output mismatch in " + label)
    obj["checks_sha256"] = hashlib.sha256(json.dumps(checks, sort_keys=True).encode()).hexdigest()
    (run / f"{label}.json").write_text(json.dumps(obj, allow_nan=False))
    print(label, len(checks), "checks passed", flush=True)


if suite in ("spelling", "shuangpin", "tokenizer", "ngram", "hints", "rerank", "beam"):
    args = [resources, trace] if suite == "beam" else [resources]
    audit = execute("audit", *args)
    (run / "audit.txt").write_bytes(audit)
    if suite == "beam":
        reference["probe"] = json.loads(audit)["checks"][1:], None

for iteration in range(rounds):
    if suite == "personal":
        sizes = ["0", "1000", "10000", "50001", "100000"]
        if os.getenv("AIME_LARGE_PERSONAL") == "1":
            sizes.append("500000")
        for size in sizes:
            measure("probe", size, scene=size)
    elif suite == "shuangpin":
        for layout in ("flypy", "mspy", "sogou"):
            measure("probe", resources, layout, scene=layout)
            measure("typing", resources, layout, scene=layout)
    elif suite == "terminal":
        for root in ("git", "bat"):
            measure("probe", root, scene=root)
    elif suite == "completion":
        measure("probe")
    else:
        if suite == "beam":
            measure("probe", resources, trace)
        else:
            measure("probe", resources)
        if suite in ("hints", "rerank"):
            for layout in ("quanpin", "flypy"):
                measure("typing", resources, layout, scene=layout)
        elif suite in ("tokenizer", "ngram", "beam"):
            measure("scoring", resources)
        elif suite == "typo":
            measure("typing", resources)
