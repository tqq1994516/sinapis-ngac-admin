#!/usr/bin/env python3
"""Verify the Surrealism extension chain against an explicitly enabled server.

This is intentionally separate from `ci.yml`: the server must be started with
`--allow-experimental surrealism`, a file-bucket allowlist and `--allow-net` for
the loopback root proxy. Build/copy `ngac_ext_probe.surli` into the bucket first:

    python scripts/verify_extension.py --url http://127.0.0.1:18012 \
        --bucket C:\\Users\\chenxu.tian\\AppData\\Local\\Temp\\surli-buckets

Assertions:
  1. the archive MANIFEST reproduces the DIGEST used by DEFINE EXTENSION;
  2. a pure export returns the expected value;
  3. a transaction export executes DDL for root;
  4. the same transaction export is refused for a RECORD session (no implicit
     privilege escalation);
  5. the explicit root HTTP proxy synchronously creates enum and composite
     types even when its caller is a RECORD session;
  6. statement injection is rejected by the guest before the HTTP request.

The fifth assertion is a security warning, not a recommendation to expose the
extension directly. Production callers must go through a restrictive Custom
API; arbitrary SQL and root credentials must never reach the frontend.

Requires the standard library plus `zstandard` (or pass --digest).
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
import urllib.parse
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
NET_TARGET = urllib.parse.urlsplit(URL).netloc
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
    req = urllib.request.Request(URL + "/sql", data=text.encode(), headers=headers, method="POST")
    try:
        with urllib.request.urlopen(req, timeout=60) as resp:
            return json.loads(resp.read().decode())
    except urllib.error.HTTPError as exc:
        raise RuntimeError(f"HTTP {exc.code}: {exc.read().decode()}") from exc


def post_signup(payload: dict) -> dict:
    # Without Accept, the 4.0 server can return an empty 200 response here.
    req = urllib.request.Request(
        URL + "/signup",
        data=json.dumps(payload).encode(),
        headers={"Content-Type": "application/json", "Accept": "application/json"},
        method="POST",
    )
    with urllib.request.urlopen(req, timeout=60) as resp:
        return json.loads(resp.read().decode())


def one(text: str, **kwargs) -> dict:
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
        raise SystemExit("zstandard not installed (pip install zstandard) or pass --digest") from None
    with open(path, "rb") as fh:
        raw = zstandard.ZstdDecompressor().decompress(fh.read(), max_output_size=64 << 20)
    with tarfile.open(fileobj=io.BytesIO(raw)) as tar:
        member = tar.extractfile("surrealism/MANIFEST")
        if member is None:
            raise RuntimeError("archive has no surrealism/MANIFEST")
        return "sha256:" + hashlib.sha256(member.read()).hexdigest()


def types() -> dict:
    return (one("INFO FOR DB;").get("result") or {}).get("types") or {}


print(f"archive   {ARCHIVE}")
digest = archive_digest(ARCHIVE)
print(f"digest    {digest}")
print(f"endpoint  {URL} (root HTTP proxy target {NET_TARGET})")
bucket_dir = args.bucket.replace("\\", "/")

# Create the sandbox NS/DB first; statements using missing NS/DB headers fail.
post_sql(
    f"DEFINE NAMESPACE IF NOT EXISTS {args.ns};"
    f" USE NS {args.ns}; DEFINE DATABASE IF NOT EXISTS {args.db};",
    root=True,
)

q = json.dumps  # JSON strings are valid SurrealQL string literals too.
setup = f"""
REMOVE EXTENSION IF EXISTS ext::probe;
REMOVE BUCKET IF EXISTS modules;
DEFINE BUCKET modules BACKEND "file://{bucket_dir}";
DEFINE EXTENSION ext::probe FROM f"modules:/{args.file}" DIGEST "{digest}"
  UNSIGNED
  BINDINGS {{
    endpoint: {q(URL)}, ns: {q(args.ns)}, db: {q(args.db)},
    root_user: {q(args.user)}, root_pass: {q(args.password)}
  }}
  CAPABILITIES {{
    queries: true, write: true,
    functions: ["http::post"], net: [{q(NET_TARGET)}]
  }};
"""
setup_errors = [str(r.get("result"))[:300] for r in post_sql(setup) if r.get("status") != "OK"]
check("define ABI 5 extension with bindings, function and net capabilities", not setup_errors, "; ".join(setup_errors))
if setup_errors:
    print("\n1 check failed; extension setup did not complete")
    sys.exit(1)

# Pure computation needs no privilege and must still work with ABI 5 bindings.
r = one("RETURN ext::probe::add(40, 2);")
check("pure export add(40,2) == 42", r.get("result") == 42, str(r))

# Host transaction SQL inherits the caller's authority.
one('RETURN ext::probe::sql("DEFINE TYPE probe_x AS string;");')
check("root can DEFINE TYPE through caller transaction", "probe_x" in types())

access_errors = [
    str(r.get("result"))[:300]
    for r in post_sql(
        """
    REMOVE ACCESS IF EXISTS ext_probe_user ON DATABASE;
    DEFINE ACCESS ext_probe_user ON DATABASE TYPE RECORD
      SIGNUP ( CREATE ext_probe_user SET name = $name )
      SIGNIN ( SELECT * FROM ext_probe_user WHERE name = $name )
      DURATION FOR SESSION 15m;
    """
    )
    if r.get("status") != "OK"
]
check("define record access", not access_errors, "; ".join(access_errors))
try:
    token = post_signup(
        {"ns": args.ns, "db": args.db, "ac": "ext_probe_user", "name": "probe"}
    ).get("token")
except Exception as exc:  # noqa: BLE001
    token = None
    check("record signup", False, str(exc)[:300])

if token:
    r = one('RETURN ext::probe::sql("DEFINE TYPE probe_y AS string;");', token=token, root=False)
    refused = r.get("status") == "ERR" and "IAM error" in str(r.get("result"))
    check("RECORD transaction DDL is refused (no implicit escalation)", refused, str(r)[:300])
    check("refused transaction DDL did not create probe_y", "probe_y" not in types())

    # Explicit root proxy: this deliberately crosses the privilege boundary.
    r = one(
        'RETURN ext::probe::apply_type("t_record_status", "\'new\' | \'done\'");',
        token=token,
        root=False,
    )
    check("RECORD caller reaches only the explicit root type proxy", str(r.get("result", "")).startswith("OK "), str(r)[:300])
    check("root proxy synchronously materialized t_record_status", "t_record_status" in types())

    composite = "{ code: string, stage: \'low\' | \'high\', owner: option<record<ext_probe_user>> }"
    r = one(
        f'RETURN ext::probe::apply_type("t_record_payload", {json.dumps(composite)});',
        token=token,
        root=False,
    )
    check("root proxy accepts the complete composite type grammar", str(r.get("result", "")).startswith("OK "), str(r)[:300])
    check("composite t_record_payload was materialized", "t_record_payload" in types())

    r = one(
        'RETURN ext::probe::apply_type("t_bad", "string; CREATE ext_probe_user SET name = \'hacked\'");',
        token=token,
        root=False,
    )
    rejected = str(r.get("result", "")).startswith("ERR ") and "unsafe type body" in str(r.get("result"))
    check("root proxy rejects statement injection before HTTP", rejected, str(r)[:300])
    check("injected type was not created", "t_bad" not in types())

if failures:
    print(f"\n{len(failures)} check(s) failed")
    sys.exit(1)
print("\nall checks passed")
