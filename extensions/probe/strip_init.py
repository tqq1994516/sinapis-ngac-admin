#!/usr/bin/env python3
"""Drop the component-level `init` export from a Surrealism guest component.

`surreal ext build` runs `init` once, snapshots the resulting memory back into
the module, and removes the export. Without that CLI we do the export removal by
hand: the 4.0 host refuses any component that still exports `init`
(`surrealism/runtime/src/runtime.rs`).

A component built from Rust source has three `init` occurrences:

    (export "init" (func $init))                                  ; core module — keep
    (alias core export $main "init" (core func $init))             ; alias — keep
    (export $"#funcNN init" (@name "init") ... )                   ; component export — drop

Deleting the first one leaves the alias dangling and `wasm-tools validate` fails
with `core instance N has no export named 'init'`, so only the third is touched.

Usage:
    python extensions/probe/strip_init.py --wat mod.wat --wasm mod_stripped.wasm
"""

import argparse
import pathlib
import re
import shutil
import subprocess
import sys

COMPONENT_INIT = re.compile(r'^[ \t]*\(export \$"#func\d+ init" \(@name "init"\).*\n', re.M)


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--wat", required=True)
    ap.add_argument("--wasm", required=True)
    ap.add_argument("--wasm-tools", default="wasm-tools")
    args = ap.parse_args()

    wat = pathlib.Path(args.wat)
    text = wat.read_text(encoding="utf-8")
    stripped, count = COMPONENT_INIT.subn("", text)
    if count != 1:
        print(
            f"expected exactly one component-level init export, found {count}",
            file=sys.stderr,
        )
        return 1
    wat.write_text(stripped, encoding="utf-8")

    tool = shutil.which(args.wasm_tools) or args.wasm_tools
    for cmd in (
        [tool, "parse", str(wat), "-o", args.wasm],
        [tool, "validate", args.wasm],
    ):
        result = subprocess.run(cmd, capture_output=True, text=True)
        if result.returncode != 0:
            print(result.stderr or result.stdout, file=sys.stderr)
            return result.returncode
    print(f"stripped init export -> {args.wasm}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
