#!/usr/bin/env python3
"""Install the mandatory Surrealism DDL executor from its tracked .surli archive.

The server must already run with surrealism, the archive parent in
SURREAL_BUCKET_FOLDER_ALLOWLIST, and --allow-net for this URL's host:port.
"""

from __future__ import annotations

import argparse
import base64
import hashlib
import io
import json
import os
import secrets
import tarfile
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
ap = argparse.ArgumentParser()
ap.add_argument("--url", default=os.environ.get("SURREAL_URL", "http://127.0.0.1:18000"))
ap.add_argument("--user", default=os.environ.get("SURREAL_USER", "root"))
ap.add_argument("--pass", dest="password", default=os.environ.get("SURREAL_PASS", "root"))
ap.add_argument("--ns", default=os.environ.get("SURREAL_NS", "ngac"))
ap.add_argument("--db", default=os.environ.get("SURREAL_DB", "main"))
ap.add_argument("--archive", default=str(ROOT / "extensions" / "probe" / "dist" / "ngac_ext_probe.surli"))
args = ap.parse_args()

URL = args.url.rstrip("/")
TARGET = urllib.parse.urlsplit(URL).netloc
ARCHIVE = Path(args.archive).resolve()
BUCKET = ARCHIVE.parent.as_posix()


def sql(text: str) -> list[dict]:
    auth = base64.b64encode(f"{args.user}:{args.password}".encode()).decode()
    req = urllib.request.Request(
        URL + "/sql",
        data=text.encode(),
        headers={
            "Accept": "application/json",
            "Content-Type": "text/plain; charset=utf-8",
            "Surreal-NS": args.ns,
            "Surreal-DB": args.db,
            "Authorization": f"Basic {auth}",
        },
        method="POST",
    )
    try:
        with urllib.request.urlopen(req, timeout=60) as response:
            return json.loads(response.read().decode())
    except urllib.error.HTTPError as exc:
        raise SystemExit(f"extension installation HTTP {exc.code}: {exc.read().decode()}") from exc


try:
    import zstandard
except ImportError:
    raise SystemExit("zstandard is required: python -m pip install zstandard") from None

bootstrap = sql(
    f"DEFINE NAMESPACE IF NOT EXISTS {args.ns};"
    f" USE NS {args.ns}; DEFINE DATABASE IF NOT EXISTS {args.db};"
)
bootstrap_errors = [str(r.get("result")) for r in bootstrap if r.get("status") != "OK"]
if bootstrap_errors:
    raise SystemExit("namespace/database setup failed: " + "; ".join(bootstrap_errors))

raw = zstandard.ZstdDecompressor().decompress(ARCHIVE.read_bytes(), max_output_size=64 << 20)
with tarfile.open(fileobj=io.BytesIO(raw)) as tar:
    manifest = tar.extractfile("surrealism/MANIFEST")
    if manifest is None:
        raise SystemExit("archive has no surrealism/MANIFEST")
    digest = "sha256:" + hashlib.sha256(manifest.read()).hexdigest()

q = json.dumps
ddl_user = "ngac_ddl_editor"
ddl_password = secrets.token_urlsafe(48)

# Rotate a database-scoped EDITOR on every installation. It can maintain schema
# in this database but cannot manage users, IAM, other databases or root resources.
# The password lives only in a PERMISSIONS NONE record; BINDINGS store SELECT
# expressions rather than literals, so INFO FOR DB never expands the secret.
security_setup = f"""
DEFINE TABLE IF NOT EXISTS extension_secret TYPE ANY SCHEMAFULL PERMISSIONS NONE;
DEFINE FIELD IF NOT EXISTS username ON extension_secret TYPE string;
DEFINE FIELD IF NOT EXISTS password ON extension_secret TYPE string;
DEFINE USER OVERWRITE {ddl_user} ON DATABASE PASSWORD {q(ddl_password)} ROLES EDITOR
  DURATION FOR TOKEN 5m, FOR SESSION 15m;
UPSERT extension_secret:ngac_ddl SET username = {q(ddl_user)}, password = {q(ddl_password)};
"""
security_errors = [str(r.get("result")) for r in sql(security_setup) if r.get("status") != "OK"]
if security_errors:
    raise SystemExit("database-scoped DDL identity setup failed: " + "; ".join(security_errors))

definition = f"""
REMOVE EXTENSION IF EXISTS ext::ngac_ddl;
REMOVE BUCKET IF EXISTS ngac_modules;
DEFINE BUCKET ngac_modules BACKEND "file://{BUCKET}";
DEFINE EXTENSION ext::ngac_ddl FROM f"ngac_modules:/{ARCHIVE.name}" DIGEST "{digest}"
  UNSIGNED
  BINDINGS {{
    endpoint: {q(URL)}, ns: {q(args.ns)}, db: {q(args.db)},
    ddl_user: (SELECT VALUE username FROM ONLY extension_secret:ngac_ddl),
    ddl_pass: (SELECT VALUE password FROM ONLY extension_secret:ngac_ddl)
  }}
  CAPABILITIES {{
    write: true, functions: ["http::post"], net: [{q(TARGET)}],
    memory: 16777216, timeout: 10s
  }};
RETURN ext::ngac_ddl::add(40, 2);
"""
responses = sql(definition)
errors = [str(r.get("result")) for r in responses if r.get("status") != "OK"]
if errors or not responses or responses[-1].get("result") != 42:
    raise SystemExit("extension installation failed: " + "; ".join(errors or [str(responses)]))

info_text = json.dumps(sql("INFO FOR DB;"), ensure_ascii=False)
if ddl_password in info_text:
    raise SystemExit("extension definition unexpectedly exposed the generated DDL password")

print(f"installed ext::ngac_ddl from {ARCHIVE}")
print(f"digest: {digest}")
print(f"database EDITOR proxy target: {TARGET}; database: {args.ns}/{args.db}")
