"""Regression tests with fresh per-process homes. All input and expected output are synthetic."""
import hashlib
import json
import os
from pathlib import Path
import shutil
import statistics
import subprocess
import sys
import tempfile
import time

drivers, app = map(Path, sys.argv[1:3])
soak = sys.argv[3] == "--soak"
rounds = int(os.getenv("AIME_BENCH_ROUNDS", "10"))
if rounds <= 0:
    raise SystemExit("Expected positive rounds")
baseline = os.getenv("AIME_BENCH_REFERENCE")
run = Path(tempfile.mkdtemp(dir=drivers.parent, prefix="soak-" if soak else "run-"))
shutil.copyfile(drivers / "manifest.sha256", run / "manifest.sha256")
shutil.copyfile(__file__, run / "compare_integration.py")
print(run, flush=True)
refs = {}
rows = {}


def environment(home):
    return dict(PATH="/usr/bin:/bin", HOME=home, CFFIXED_USER_HOME=home, TMPDIR=home + "/",
               LC_ALL="en_US.UTF-8", SWIFT_BACKTRACE="enable=no")


def save(path, value):
    path.write_text(json.dumps(value, sort_keys=True, separators=(",", ":"), allow_nan=False))


def soak_test():
    res = app / "Contents/Resources/Rime"
    active = int(os.getenv("AIME_SOAK_SECONDS", "1800"))
    idle = int(os.getenv("AIME_IDLE_SECONDS", "600"))
    with tempfile.TemporaryDirectory(prefix="aime-soak-") as home, (run / "soak.log").open("wb") as log, \
            (run / "soak.jsonl").open("wb") as out:
        subprocess.run([drivers / "soak", res, str(active), str(idle)], check=True, cwd=home,
                       env=environment(home), stdout=out, stderr=log, timeout=active + idle + 180)
    data = [json.loads(line) for line in (run / "soak.jsonl").read_text().splitlines()]
    end = next(row for row in data if row["stage"] == "end")
    if end["elapsed"] < active or (idle and data[-1]["stage"] != "idle_end"):
        raise SystemExit("Incomplete soak")
    return end


def invoke(job, iteration):
    base = run / f"{job}-{iteration}"
    with tempfile.TemporaryDirectory(prefix="aime-integrated-") as home, base.with_suffix(".log").open("wb") as err:
        env = environment(home)
        if job == "mcp":
            command = [app / "Contents/MacOS/AIME", "--mcp", "--db", Path(home) / "mcp.sqlite3"]
            data = json.dumps({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {
                "protocolVersion": "2025-06-18", "capabilities": {}, "clientInfo": {"name": "test", "version": "1"}}})
            start = time.monotonic_ns()
            reply = json.loads(subprocess.check_output(command, input=(data + "\n").encode(), env=env, cwd=home,
                                                       stderr=err, timeout=15))
            elapsed = time.monotonic_ns() - start
            if reply["result"]["serverInfo"]["name"] != "aime":
                raise SystemExit("MCP handshake failed")
            obj = {"checks": [reply], "metrics": [{"scene": "mcp", "samples_ns": [elapsed]}]}
        else:
            command = [drivers / job, app / "Contents/Resources/Rime"]
            if job == "rank":
                command.append("quanpin")
            obj = json.loads(subprocess.check_output(command, env=env, cwd=home, stderr=err, timeout=150))
    checks = obj.pop("checks")
    # Model readiness may differ between runs. A displayed cold menu must stay unchanged.
    if job == "rank":
        cold = obj["cold"]
        if not cold["preserved"] or cold.pop("before") != cold.pop("after"):
            raise SystemExit("A displayed cold menu changed")
        cold.pop("first")
    if baseline and job not in refs:
        refs[job] = json.loads((Path(baseline) / (job + "-reference.json")).read_text())
    if not checks or refs.setdefault(job, checks) != checks:
        save(base.with_suffix(".diff"), checks)
        raise SystemExit("Output mismatch in " + str(base))
    if not (run / (job + "-reference.json")).exists():
        save(run / (job + "-reference.json"), checks)
    if job == "warm":
        # CoreWarm captures the host state after each timed key. Its empty
        # client is reset between words, so one marked UTF-16 unit is a start.
        durations = next(m["samples_ns"] for m in obj["metrics"] if m["scene"] == "warm")
        states = [s for s in checks if "marked" in s]
        if len(states) != len(durations) or any(s["marked"][1] <= 0 for s in states):
            raise SystemExit("Missing marked range in timed host samples")
        for first, scene in [(True, "warm_first"), (False, "warm_continuation")]:
            times = [t for t, s in zip(durations, states) if (s["marked"][1] == 1) == first]
            obj["metrics"].append(dict(scene=scene, samples_ns=times))
    obj["sha256"] = hashlib.sha256(json.dumps(checks, sort_keys=True).encode()).hexdigest()
    obj["verified"] = len(checks)
    save(base.with_suffix(".json"), obj)
    for metric in obj["metrics"] + ([dict(scene="rank_start", **obj["cold"])] if job == "rank" else []):
        group = rows.setdefault(metric["scene"], [])
        sample = {k: v for k, v in metric.items() if k.endswith(("_bytes", "_us"))}
        if "cpu_ns" in metric:
            sample["cpu_us"] = metric["cpu_ns"] / 1000
        if "samples_ns" in metric:
            t = sorted(metric["samples_ns"])
            if not t or len(t) != metric.get("n", len(t)):
                raise SystemExit("Wrong sample count")
            sample.update(n=len(t), max_us=t[-1]/1000, over50=sum(n > 50_000_000 for n in t),
                          over100=sum(n > 100_000_000 for n in t))
            for p in (50, 95, 99):
                sample[f"p{p}_us"] = t[(len(t)*p-1)//100]/1000
        group.append(sample)


def summarize():
    report = {}
    for name, samples in rows.items():
        result = report.setdefault(name, {})
        for key in samples[0]:
            op = sum if key in ("n", "over50", "over100") else max if key == "max_us" else statistics.median
            result[key] = op([x[key] for x in samples])
    save(run / "summary.json", report)


if soak:
    end = soak_test()
    print("Soak passed", end["cycles"], end["keys"], end["predictions"])
else:
    for i in range(rounds):
        for job in ("typing", "warm", "rank", "decoder", "mcp"):
            invoke(job, i)
            print(i, job, "passed", time.strftime("%H:%M:%S"), flush=True)
    summarize()
