#!/usr/bin/env python3
"""Every registry target: test name is defined in a file imported by src/fuzz_targets.zig,
and tests/fuzz/corpus/<name>/ holds at least one file. Every corpus folder is registered."""
import json, pathlib, re, sys
root = pathlib.Path(sys.argv[1] if len(sys.argv) > 1 else ".")
reg = json.loads((root / "tests/fuzz/targets.json").read_text())["targets"]
fuzz_root = (root / "src/fuzz_targets.zig").read_text()
imported = [root / "src" / p for p in re.findall(r'@import\("([^"]+\.zig)"\)', fuzz_root)]
sources = "\n".join(p.read_text() for p in imported if p.exists())
fail = False
names = set()
for t in reg:
    names.add(t["name"])
    if f'test "{t["test"]}"' not in sources:
        print(f'{t["name"]}: test "{t["test"]}" is not in any file imported by src/fuzz_targets.zig'); fail = True
    corpus = root / "tests/fuzz/corpus" / t["name"]
    if not corpus.is_dir() or not any(p.is_file() and not p.name.startswith(".") for p in corpus.iterdir()):
        print(f'{t["name"]}: tests/fuzz/corpus/{t["name"]}/ needs at least one seed file'); fail = True
for d in (root / "tests/fuzz/corpus").iterdir():
    if d.is_dir() and d.name not in names:
        print(f"tests/fuzz/corpus/{d.name}: no registry entry"); fail = True
sys.exit(1 if fail else 0)
