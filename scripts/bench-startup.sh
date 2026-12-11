#!/usr/bin/env bash
# Median of `cx --help` and `cx --version` must be <= 5 ms. One retry.
set -euo pipefail
bin=${1:-zig-out/bin/cx}
command -v hyperfine >/dev/null || { echo "hyperfine not installed; skipping startup budget"; exit 0; }
check() {
  hyperfine --warmup 10 --runs 50 -N --export-json /tmp/cx-bench.json "$bin --help" "$bin --version" >/dev/null
  python3 - <<'EOF'
import json,sys
r=json.load(open("/tmp/cx-bench.json"))["results"]
bad=[(x["command"],x["median"]*1000) for x in r if x["median"]*1000>5.0]
for c,m in [(x["command"],x["median"]*1000) for x in r]: print(f"{c}: median {m:.2f} ms")
sys.exit(1 if bad else 0)
EOF
}
check || { echo "over budget, retrying once"; check; }
