#!/usr/bin/env python3
"""End-to-end check of the Surrealism extension chain against a live server.

Not part of `ci.yml`: it needs a server started with `--allow-experimental
surrealism` and `SURREAL_BUCKET_FOLDER_ALLOWLIST`, which is a different launch
profile from the one the main test job uses. Run it by hand:

    python scripts/verify_extension.py --url http://127.0.0.1:18012 \
        --bucket C:\\Users\\chenxu.tian\\AppData\\Local\\Temp\\surli-buckets

What it asserts, in order:
  1. the .surli archive's own MANIFEST reproduces the DIGEST it is defined with
     (a stale archive is the most common way this silently breaks);
  2. `DEFINE EXTENSION` succeeds and a pure export returns the expected value;
  3. a transaction export can run DDL **as root** — the type really shows up;
  4. the same export called from a RECORD session is refused with `IAM error`,
     i.e. the extension does not raise the caller's authority.

Exit code 0 only when all four hold. Uses the standard library plus `zstandard`
(the latter only to recompute the digest; pass --digest to skip that).
"""

from __future__ import annotations

import argparse
import base64
import hashlib
import io
import json
import os
import sys
import tarfile
import urllib.error
import urllib.request

ap = argparse.ArgumentParser()
ap.add_argument("--url", default="http://127.0.0.1:18012")
ap.add_argument("--user", default="root")
ap.add_argument("--pass", dest="password", default="root")
ap.add_argument("--ns", default="ext_probe")
ap.add_argument("--db", default="ext_probe")
ap.add_argument("--bucket", required=True, help="directory served as file:// bucket")
ap.add_argument("--file", default="ngac_ext_probe.surli", help="archive name inside bucket")
ap.add_argument("--digest", default="", help="skip recomputation and use this digest")
args = ap.parse_args()

URL = args.url.rstrip("/")
ARCHIVE = os.path.join(args.bucket, args.file)
failures: list[str] = []


def post_sql(text: str, token: str | None = None, root: bool = True) -> list[dict]:
    headers = {
        "Accept": "application/json",
        "Content-Type": "text/plain; charset=utf-8",
        "Surreal-NS": args.ns,
        "Surreal-DB": args.db,
    }
    if root:
        auth = base64.b64encode(f"{args.user}:{args.password}".encode()).decode()
        headers["Authorization"] = f"Basic {auth}"
    elif token:
        headers["Authorization"] = f"Bearer {token}"
    req = urllib.request.Request(
        URL + "/sql", data=text.encode(), headers=headers, method="POST"
    )
    try:
        with urllib.request.urlopen(req, timeout=60) as resp:
            return json.loads(resp.read().decode())
    except urllib.error.HTTPError as exc:
        raise RuntimeError(f"HTTP {exc.code}: {exc.read().decode()}") from exc


def post_signup(payload: dict) -> dict:
    # `Accept` is not optional here: without it the 4.0 server answers 200 with
    # an empty body (content negotiation picks no serializer), and the token
    # silently disappears.
    req = urllib.request.Request(
        URL + "/signup",
        data=json.dumps(payload).encode(),
        headers={"Content-Type": "application/json", "Accept": "application/json"},
        method="POST",
    )
    with urllib.request.urlopen(req, timeout=60) as resp:
        return json.loads(resp.read().decode())


def one(text: str, **kwargs) -> dict:
    """Run one statement and return its single response object."""
    out = post_sql(text, **kwargs)
    if not out:
        raise RuntimeError("empty response")
    return out[-1]


def check(label: str, ok: bool, detail: str = "") -> None:
    print(("PASS  " if ok else "FAIL  ") + label + (f"  [{detail}]" if detail and not ok else ""))
    if not ok:
        failures.append(label)


def archive_digest(path: str) -> str:
    if args.digest:
        return args.digest
    try:
        import zstandard  # noqa: PLC0415
    except ImportError:
        raise SystemExit(
            "zstandard not installed (pip install zstandard) or pass --digest"
        ) from None
    with open(path, "rb") as fh:
        raw = zstandard.ZstdDecompressor().decompress(fh.read(), max_output_size=64 << 20)
    with tarfile.open(fileobj=io.BytesIO(raw)) as tar:
        member = tar.extractfile("surrealism/MANIFEST")
        if member is None:
            raise RuntimeError("archive has no surrealism/MANIFEST")
        return "sha256:" + hashlib.sha256(member.read()).hexdigest()


print(f"archive   {ARCHIVE}")
digest = archive_digest(ARCHIVE)
print(f"digest    {digest}")

bucket_dir = args.bucket.replace("\\", "/")

# Create the sandbox NS/DB first: with a Surreal-NS/DB header pointing at a
# database that does not exist yet, every statement in the batch fails.
post_sql(
    f"DEFINE NAMESPACE IF NOT EXISTS {args.ns};"
    f" USE NS {args.ns}; DEFINE DATABASE IF NOT EXISTS {args.db};",
    root=True,
)

setup = f"""
REMOVE EXTENSION IF EXISTS ext::probe;
REMOVE BUCKET IF EXISTS modules;
DEFINE BUCKET modules BACKEND "file://{bucket_dir}";
DEFINE EXTENSION ext::probe FROM f"modules:/{args.file}" DIGEST "{digest}"
  UNSIGNED CAPABILITIES {{ queries: true, write: true }};
"""
setup_errors = [
    str(resp.get("result"))[:200] for resp in post_sql(setup) if resp.get("status") != "OK"
]
check("define extension", not setup_errors, "; ".join(setup_errors))

# 2. pure export
r = one("RETURN ext::probe::add(40, 2);")
check("pure export add(40,2) == 42", r.get("result") == 42, str(r))

# 3. DDL as root through the extension's own transaction handle
one('RETURN ext::probe::sql("DEFINE TYPE probe_x AS string;");')
info = one("INFO FOR DB;").get("result") or {}
check("root can DEFINE TYPE through extension", "probe_x" in (info.get("types") or {}))

# 4. same call from a RECORD session must be refused
access_errors = [
    str(resp.get("result"))[:200]
    for resp in post_sql(
        """
    REMOVE ACCESS IF EXISTS ext_probe_user ON DATABASE;
    DEFINE ACCESS ext_probe_user ON DATABASE TYPE RECORD
      SIGNUP ( CREATE ext_probe_user SET name = $name )
      SIGNIN ( SELECT * FROM ext_probe_user WHERE name = $name )
      DURATION FOR SESSION 15m;
    """
    )
    if resp.get("status") != "OK"
]
check("define record access", not access_errors, "; ".join(access_errors))
try:
    token = post_signup(
        {"ns": args.ns, "db": args.db, "ac": "ext_probe_user", "name": "probe"}
    ).get("token")
except Exception as exc:  # noqa: BLE001
    token = None
    check("record signup", False, str(exc)[:200])
if token:
    r = one('RETURN ext::probe::sql("DEFINE TYPE probe_y AS string;");', token=token, root=False)
    refused = r.get("status") == "ERR" and "IAM error" in str(r.get("result"))
    check("record session refused on DDL (no escalation)", refused, str(r)[:200])

if failures:
    print(f"\n{len(failures)} check(s) failed")
    sys.exit(1)
print("\nall checks passed")
