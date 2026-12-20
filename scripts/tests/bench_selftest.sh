#!/usr/bin/env bash
# C1 R4: the startup check with the Zig timer fails a slow binary after its one retry (exit 1)
# and a binary that fails at once, with no retry (exit 2).
set -euo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd)
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
printf '#!/bin/sh\nsleep 0.02\n' > "$tmp/slow"
printf '#!/bin/sh\nexit 3\n' > "$tmp/fails"
chmod +x "$tmp/slow" "$tmp/fails"
set +e
CX_BENCH_TIMER=zig "$root/scripts/bench-startup.sh" "$tmp/slow" > "$tmp/slow.out" 2>&1; slow=$?
CX_BENCH_TIMER=zig "$root/scripts/bench-startup.sh" "$tmp/fails" > "$tmp/fails.out" 2>&1; fails=$?
set -e
[ "$slow" -eq 1 ] || { echo "FAIL: a slow binary gave exit $slow, not 1"; cat "$tmp/slow.out"; exit 1; }
grep -q "startup timer: zig" "$tmp/slow.out" || { echo "FAIL: the timer is not named"; cat "$tmp/slow.out"; exit 1; }
grep -q "over budget, retrying once" "$tmp/slow.out" || { echo "FAIL: no retry for a slow binary"; cat "$tmp/slow.out"; exit 1; }
[ "$fails" -eq 2 ] || { echo "FAIL: a failing binary gave exit $fails, not 2"; cat "$tmp/fails.out"; exit 1; }
if grep -q "retrying" "$tmp/fails.out"; then echo "FAIL: a failing binary was retried"; cat "$tmp/fails.out"; exit 1; fi
echo "bench self-test OK"
