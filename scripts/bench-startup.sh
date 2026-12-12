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
# hyperfine 2 (Homebrew) moved the median; hyperfine 1 (Ubuntu) has it on the result.
ms=lambda x: (x["summary"]["time_wall_clock"] if "summary" in x else x)["median"]*1000
bad=[x["command"] for x in r if ms(x)>5.0]
for x in r: print(f"{x['command']}: median {ms(x):.2f} ms")
sys.exit(1 if bad else 0)
EOF
}
check || { echo "over budget, retrying once"; check; }
