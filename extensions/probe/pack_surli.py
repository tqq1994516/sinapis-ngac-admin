"""Pack a staged `surrealism/` tree into a `.surli` archive (zstd-compressed tar).

Mirrors `surrealism/runtime/src/manifest.rs`: `MANIFEST` lists every file except
`MANIFEST` and `SIGNATURE` as `sha256:<hex>  <path>`, sorted by raw path bytes,
one LF-terminated line each; the archive `DIGEST` is `sha256(MANIFEST)`.

Usage
-----
    python extensions/probe/pack_surli.py [--stage DIR] [--out FILE]

Default stage is `extensions/probe/pkg`, default output
`extensions/probe/dist/ngac_ext_probe.surli`. The digest printed at the end is
the value to hand to `DEFINE EXTENSION … DIGEST "…"`.

Building the stage is the part that needs the Rust toolchain and `wasm-tools`:
`cargo build --release --target wasm32-wasip2` writes `mod.wasm`, and the
component-level `init` export has to be dropped from it first (see README).
"""

import argparse
import hashlib
import io
import os
import tarfile

import zstandard

ROOT = os.path.dirname(os.path.abspath(__file__))


def collect(stage):
    files = []
    for dirpath, _dirnames, filenames in os.walk(stage):
        for name in filenames:
            full = os.path.join(dirpath, name)
            rel = os.path.relpath(full, stage).replace(os.sep, "/")
            with open(full, "rb") as fh:
                files.append((rel, fh.read()))
    return files


def build_manifest(files):
    listed = sorted(
        [
            (path, blob)
            for path, blob in files
            if path not in ("surrealism/MANIFEST", "surrealism/SIGNATURE")
        ],
        key=lambda item: item[0].encode(),
    )
    lines = [
        f"sha256:{hashlib.sha256(blob).hexdigest()}  {path}" for path, blob in listed
    ]
    manifest = ("\n".join(lines) + "\n").encode("utf-8")
    return listed, manifest


def write_archive(payload, out):
    buffer = io.BytesIO()
    with tarfile.open(fileobj=buffer, mode="w", format=tarfile.GNU_FORMAT) as tar:
        for path, blob in payload:
            info = tarfile.TarInfo(path)
            info.size = len(blob)
            info.mode = 0o644
            info.mtime = 0
            info.uid = 0
            info.gid = 0
            info.uname = ""
            info.gname = ""
            tar.addfile(info, io.BytesIO(blob))
    archive = zstandard.ZstdCompressor(level=19).compress(buffer.getvalue())
    os.makedirs(os.path.dirname(out), exist_ok=True)
    with open(out, "wb") as fh:
        fh.write(archive)
    return archive


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--stage", default=os.path.join(ROOT, "pkg"))
    parser.add_argument(
        "--out", default=os.path.join(ROOT, "dist", "ngac_ext_probe.surli")
    )
    args = parser.parse_args()

    listed, manifest = build_manifest(collect(args.stage))
    archive = write_archive(listed + [("surrealism/MANIFEST", manifest)], args.out)

    print(f"archive: {args.out} ({len(archive)} bytes)")
    print(f"manifest_bytes: {len(manifest)}")
    print(f"digest: sha256:{hashlib.sha256(manifest).hexdigest()}")
    print("manifest:")
    print(manifest.decode())


if __name__ == "__main__":
    main()
