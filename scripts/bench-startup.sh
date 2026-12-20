#!/usr/bin/env bash
# Median of `cx --help` and `cx --version` must be <= 5 ms. hyperfine when it is on PATH;
# without it, or with CX_BENCH_TIMER=zig, the Zig timer scripts/bench_startup.zig (C1 R4).
# One retry when a median is over the budget (exit 1); a run that fails (exit 2) is final.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
bin=${1:-zig-out/bin/cx}
timer=hyperfine
if [ "${CX_BENCH_TIMER:-}" = zig ] || ! command -v hyperfine >/dev/null; then timer=zig; fi
echo "startup timer: $timer"
json=$(mktemp); trap 'rm -f "$json"' EXIT
if [ "$timer" = zig ]; then
  # Only builds and installs the timer; it is run directly below, so its exit code is kept
  # (`zig build` turns every non-zero exit of a run step into 1).
  (cd "$root" && zig build bench-startup)
fi
check() {
  if [ "$timer" = zig ]; then
    "$root/zig-out/bin/cx-bench-startup" "$bin"
    return
  fi
  hyperfine --warmup 10 --runs 50 -N --export-json "$json" "$bin --help" "$bin --version" >/dev/null || return 2
  python3 - "$json" <<'PY'
import json,sys
r=json.load(open(sys.argv[1]))["results"]
# hyperfine 2 (Homebrew) moved the median; hyperfine 1 (Ubuntu) has it on the result.
ms=lambda x: (x["summary"]["time_wall_clock"] if "summary" in x else x)["median"]*1000
bad=[x["command"] for x in r if ms(x)>5.0]
for x in r: print(f"{x['command']}: median {ms(x):.2f} ms")
sys.exit(1 if bad else 0)
PY
}
set +e
check; code=$?
if [ "$code" -eq 1 ]; then echo "over budget, retrying once"; check; code=$?; fi
exit "$code"
