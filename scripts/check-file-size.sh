#!/usr/bin/env bash
set -euo pipefail
src=${1:-src}
fail=0
while IFS= read -r f; do
  n=$(wc -l < "$f" | tr -d ' ')
  if (( n > 1500 )); then echo "$f:1: $n lines (max 1500)"; fail=1; fi
done < <(find "$src" -name '*.zig')
exit $fail
