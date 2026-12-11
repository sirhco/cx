#!/usr/bin/env bash
# Fails above 5 MiB. Warns when growth since scripts/size-baseline.txt is >= 50 KiB.
set -euo pipefail
bin=${1:-zig-out/bin/cx}
size=$(wc -c < "$bin" | tr -d ' ')
limit=$((5 * 1024 * 1024))
echo "cx binary: $size bytes (limit $limit)"
(( size <= limit )) || { echo "FAIL: binary over 5 MiB"; exit 1; }
base=$(cat "$(dirname "$0")/size-baseline.txt" 2>/dev/null || echo "$size")
if (( size - base >= 51200 )); then echo "::warning::binary grew $((size - base)) bytes since baseline"; fi
