#!/usr/bin/env bash
# Plants one violation per check in a temp copy of src/ and asserts each script fails on it.
set -euo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd)
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
cp -R "$root/src" "$tmp/src"
mkdir -p "$tmp/src/alpha" "$tmp/src/beta"
printf 'const x = @import("../beta/inner.zig");\n' > "$tmp/src/alpha/alpha.zig"
printf 'pub const y = 1;\n' > "$tmp/src/beta/beta.zig"
printf 'pub const z = 1;\n' > "$tmp/src/beta/inner.zig"
if "$root/scripts/check-boundaries.sh" "$tmp/src" >/dev/null; then echo "FAIL: boundary violation not caught"; exit 1; fi
# nested directories: same-module and front-door imports pass, a deep cross-module import fails
mkdir -p "$tmp/src/alpha/sub"
printf 'const b = @import("../../beta/beta.zig");\nconst a = @import("../alpha.zig");\n' > "$tmp/src/alpha/sub/ok.zig"
printf 'pub const x = 1;\n' > "$tmp/src/alpha/alpha.zig"
if ! "$root/scripts/check-boundaries.sh" "$tmp/src" >/dev/null; then echo "FAIL: valid nested imports rejected"; exit 1; fi
printf 'const b = @import("../../beta/inner.zig");\n' > "$tmp/src/alpha/sub/bad.zig"
if "$root/scripts/check-boundaries.sh" "$tmp/src" >/dev/null; then echo "FAIL: nested boundary violation not caught"; exit 1; fi
rm -rf "$tmp/src/alpha" "$tmp/src/beta"
python3 -c "print('\n'.join(['// x']*1501))" > "$tmp/src/big.zig"
if "$root/scripts/check-file-size.sh" "$tmp/src" >/dev/null; then echo "FAIL: 1501-line file not caught"; exit 1; fi
rm "$tmp/src/big.zig"
mkdir -p "$tmp/src/tools"
printf 'const c = std.http.Client;\n' > "$tmp/src/tools/leak.zig"
if "$root/scripts/check-network-egress.sh" "$tmp/src" >/dev/null; then echo "FAIL: egress outside shared/net.zig not caught"; exit 1; fi
printf 'const c = std.Io.net.IpAddress;\n' > "$tmp/src/tools/leak.zig"
if "$root/scripts/check-network-egress.sh" "$tmp/src" >/dev/null; then echo "FAIL: std.Io.net outside shared/net.zig not caught"; exit 1; fi
echo "lint self-test OK"
