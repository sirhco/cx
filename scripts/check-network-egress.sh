#!/usr/bin/env bash
# Only src/shared/net.zig may touch std.http or std.(Io.)net. See spec Global Constraints.
set -euo pipefail
src=${1:-src}
fail=0
while IFS= read -r hit; do
  file=${hit%%:*}
  case "$file" in */shared/net.zig) continue ;; esac
  echo "$hit  <- network API outside src/shared/net.zig"; fail=1
done < <(grep -rnE 'std\.http|std\.Io\.net|std\.net\b' "$src" --include='*.zig' || true)
if grep -rniE '\b(telemetry|analytics|crash.?report)' "$src" --include='*.zig' | grep -v 'no telemetry' ; then
  echo "telemetry/analytics code is forbidden"; fail=1
fi
exit $fail
