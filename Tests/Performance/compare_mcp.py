"""Signed app process launch, MCP handshake and clean exit, with a fresh temporary database."""
import json
import os
from pathlib import Path
import statistics
import subprocess
import sys
import tempfile
import time

executables = [Path(p).resolve() / "Contents/MacOS/AIME" for p in sys.argv[1:]]
if len(executables) != 2 or not all(p.is_file() for p in executables):
    raise SystemExit("Usage: compare_mcp.py /path/to/before.app /path/to/after.app")
request = json.dumps({"jsonrpc": "2.0", "method": "initialize", "id": 1, "params": {
    "protocolVersion": "2025-06-18", "capabilities": {}, "clientInfo": {"name": "test", "version": "1"}
}}).encode() + b"\n"
variants = {"before": executables[0], "after": executables[1]}
samples = {key: [] for key in variants}
reference = None
for i in range(30):
    for label in (reversed(list(variants)) if i % 2 else variants):
        with tempfile.TemporaryDirectory(prefix="aime-mcp-") as root:
            env = dict(os.environ, HOME=root, CFFIXED_USER_HOME=root, TMPDIR=root + "/")
            command = [variants[label], "--mcp", "--db", Path(root) / "mcp.sqlite3"]
            start = time.monotonic_ns()
            result = subprocess.run(command, cwd=root, env=env, input=request, stdout=subprocess.PIPE,
                                    timeout=15, check=True)
            samples[label].append((time.monotonic_ns() - start) / 1e6)
            reply = json.loads(result.stdout)
            if reference is None:
                reference = reply
            if reply != reference or reply["result"]["serverInfo"]["name"] != "aime":
                raise SystemExit(f"Unexpected MCP handshake: {label} iteration {i}")
print(json.dumps({key: {"ms": times, "median_ms": statistics.median(times),
                        "p95_ms": sorted(times)[28], "binary_bytes": variants[key].stat().st_size}
                  for key, times in samples.items()}, indent=2))
