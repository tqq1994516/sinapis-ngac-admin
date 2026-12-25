#!/usr/bin/env python3
"""Import the framework and example seed .surql files into a running SurrealDB 4.0.

Order:
  1. framework/surql/00_bootstrap.surql  (root /sql, no NS/DB headers)
  2. framework/surql/10..50_*.surql      (schema, tags, events, auth, APIs)
  3. example/seed/*.surql sorted by name (NS=ngac, DB=main)

Every statement response is checked; the script exits non-zero on the first file with errors.
Uses only the Python standard library.

Usage:
    python scripts/import_surql.py [--reset]

Options:
    --reset   Run REMOVE NAMESPACE IF EXISTS ngac before bootstrap (local dev only).

Environment overrides:
    SURREAL_URL, SURREAL_USER, SURREAL_PASS, SURREAL_NS, SURREAL_DB
"""

from __future__ import annotations

import base64
import json
import os
import sys
import urllib.error
import urllib.request
from pathlib import Path

BASE = os.environ.get("SURREAL_URL", "http://127.0.0.1:18000").rstrip("/")
USER = os.environ.get("SURREAL_USER", "root")
PASSWORD = os.environ.get("SURREAL_PASS", "root")
NS = os.environ.get("SURREAL_NS", "ngac")
DB = os.environ.get("SURREAL_DB", "main")

ROOT = Path(__file__).resolve().parent.parent
FRAMEWORK_FILES = [
    "10_schema.surql",
    "12_tag_schema.surql",
    "15_events.surql",
    "20_ngac_core.surql",
    "25_tag_core.surql",
    "30_auth_authz.surql",
    "34_policy.surql",
    "40_api_services_auth.surql",
    "41_api_services_ngac.surql",
    "42_api_services_resources.surql",
    "43_api_services_admin.surql",
    "44_api_services_history.surql",
    "45_api_services_tags.surql",
    "46_graphql_readonly.surql",
    "47_type_ddl.surql",
    "48_tag_lifecycle.surql",
    "50_api_routes.surql",
    "51_api_policy_routes.surql",
]


def post_sql(text: str, use_db: bool) -> list[dict]:
    auth = base64.b64encode(f"{USER}:{PASSWORD}".encode("utf-8")).decode("ascii")
    headers = {
        "Authorization": f"Basic {auth}",
        "Accept": "application/json",
        "Content-Type": "text/plain; charset=utf-8",
    }
    if use_db:
        headers["Surreal-NS"] = NS
        headers["Surreal-DB"] = DB
    req = urllib.request.Request(
        BASE + "/sql",
        data=text.encode("utf-8"),
        headers=headers,
        method="POST",
    )
    try:
        with urllib.request.urlopen(req, timeout=60) as resp:
            raw = resp.read().decode("utf-8")
    except urllib.error.HTTPError as exc:
        raise RuntimeError(f"HTTP {exc.code} from /sql: {exc.read().decode('utf-8')}") from exc
    rows = json.loads(raw)
    if not isinstance(rows, list):
        raise RuntimeError(f"Unexpected /sql response: {rows}")
    return rows


def import_file(rel_path: str, use_db: bool = True) -> None:
    path = ROOT / rel_path
    if not path.exists():
        raise RuntimeError(f"missing import file: {path}")
    rows = post_sql(path.read_text(encoding="utf-8"), use_db=use_db)
    bad = [r for r in rows if r.get("status") != "OK"]
    print(f"  {rel_path}: {len(rows)} statements, {len(bad)} errors")
    if bad:
        for row in bad[:5]:
            print("    ERR:", json.dumps(row, ensure_ascii=False, default=str)[:1000])
        raise RuntimeError(f"{rel_path} failed with {len(bad)} statement error(s)")


def main() -> int:
    reset = "--reset" in sys.argv[1:]
    try:
        if reset:
            rows = post_sql("REMOVE NAMESPACE IF EXISTS ngac;", use_db=False)
            if any(r.get("status") != "OK" for r in rows):
                raise RuntimeError(f"reset failed: {rows}")
            print("  reset: namespace ngac removed")

        print(f"Importing into {BASE} (ns={NS}, db={DB})")
        import_file("framework/surql/00_bootstrap.surql", use_db=False)
        for name in FRAMEWORK_FILES:
            import_file(f"framework/surql/{name}", use_db=True)

        seed_files = sorted((ROOT / "example" / "seed").glob("*.surql"))
        if not seed_files:
            raise RuntimeError("no example seed files found in example/seed")
        for path in seed_files:
            import_file(str(path.relative_to(ROOT)), use_db=True)

        print("Import completed successfully.")
        return 0
    except Exception as exc:
        print(f"FATAL: {exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())