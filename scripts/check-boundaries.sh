#!/usr/bin/env bash
# Cross-module imports must target a front door: src/<m>/<m>.zig.
# Each relative import is resolved against the importing file's directory, so files in
# nested directories (src/gateway/protocols/x.zig importing ../event.zig) are judged by
# the module they actually reach.
set -euo pipefail
exec python3 - "${1:-src}" <<'PY'
import os, re, sys
src = os.path.normpath(sys.argv[1])
pat = re.compile(r'@import\("([^"]+\.zig)"\)')
fail = False
for dirpath, _, files in os.walk(src):
    for name in files:
        if not name.endswith(".zig"):
            continue
        path = os.path.join(dirpath, name)
        rel = os.path.relpath(path, src).split(os.sep)
        own = rel[0] if len(rel) > 1 else None  # None: root files (main.zig, all_tests.zig, ...)
        if own is None:
            continue  # root files wire the build together and may import anything
        with open(path, encoding="utf-8", errors="replace") as fh:
            for lineno, line in enumerate(fh, 1):
                for target in pat.findall(line):
                    resolved = os.path.normpath(os.path.join(dirpath, target))
                    r = os.path.relpath(resolved, src).split(os.sep)
                    if r[0] == ".." or len(r) == 1:
                        continue  # outside src/ or a root file
                    if r[0] == own:
                        continue  # same module
                    if r != [r[0], r[0] + ".zig"]:
                        print(f"{path}:{lineno}: cross-module import '{target}' must target src/{r[0]}/{r[0]}.zig")
                        fail = True
sys.exit(1 if fail else 0)
PY
