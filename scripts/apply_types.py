#!/usr/bin/env python3
"""Apply approved native-type (DEFINE TYPE) requests with root credentials.

SurrealDB executes DDL at the session's auth level. A RECORD access user cannot run
DEFINE TYPE from a Custom API body, a DEFINE FUNCTION body or an EVENT body -- all
three fail with "IAM error: Not enough permissions to perform this action" on 4.0.0.
This script is therefore the only place where runtime DDL happens:

    1. tenant / group administrators file a request        POST /admin/types/requests
    2. the platform superadmin approves it                 POST /admin/types/requests/:id/approve
    3. a root session drains approved requests             python scripts/apply_types.py

Usage:
    python scripts/apply_types.py [--dry-run] [--limit 20]

Environment overrides:
    SURREAL_URL       default http://127.0.0.1:18000
    SURREAL_NS        default ngac
    SURREAL_DB        default main
    SURREAL_USER      default root
    SURREAL_PASSWORD  default root

Exit codes: 0 all approved requests applied (or nothing to do), 1 at least one failed.
"""

from __future__ import annotations

import argparse
import base64
import json
import os
import re
import sys
import urllib.error
import urllib.request

BASE = os.environ.get("SURREAL_URL", "http://127.0.0.1:18000").rstrip("/")
NS = os.environ.get("SURREAL_NS", "ngac")
DB = os.environ.get("SURREAL_DB", "main")
USER = os.environ.get("SURREAL_USER", "root")
PASSWORD = os.environ.get("SURREAL_PASSWORD", "root")

NAME_RE = re.compile(r"^[a-z][a-z0-9_]{1,63}$")
RESERVED = {
    "string", "int", "float", "bool", "datetime", "duration", "record", "object",
    "array", "any", "none", "number", "decimal", "bytes", "uuid", "geometry", "set",
    "range", "file", "regex", "function", "literal", "option", "result", "references",
}


def sql(statement: str) -> list[object]:
    """Run one statement as root over the /sql endpoint."""
    auth = base64.b64encode(f"{USER}:{PASSWORD}".encode("utf-8")).decode("ascii")
    req = urllib.request.Request(
        f"{BASE}/sql",
        data=statement.encode("utf-8"),
        headers={
            "Content-Type": "text/plain",
            "Accept": "application/json",
            "Authorization": f"Basic {auth}",
            "Surreal-NS": NS,
            "Surreal-DB": DB,
        },
        method="POST",
    )
    try:
        with urllib.request.urlopen(req, timeout=60) as resp:
            rows = json.loads(resp.read().decode("utf-8"))
    except urllib.error.HTTPError as exc:
        raise RuntimeError(f"HTTP {exc.code}: {exc.read().decode('utf-8', 'replace')[:400]}") from exc

    errors = [row for row in rows if row.get("status") != "OK"]
    if errors:
        raise RuntimeError(str(errors[0].get("result"))[:800])
    return [row.get("result") for row in rows]


def pending_rows(limit: int) -> list[dict]:
    result = sql(
        "SELECT id, name, body, status, source, requested_by, requested_tenant, "
        "requested_group FROM type_ddl WHERE status = 'approved' "
        f"ORDER BY created_at ASC LIMIT {int(limit)};"
    )[0]
    return [row for row in (result or []) if isinstance(row, dict)]


def validate(row: dict) -> str | None:
    name = str(row.get("name") or "")
    body = str(row.get("body") or "")
    if not NAME_RE.match(name):
        return "invalid_type_name"
    if name in RESERVED:
        return "reserved_type_name"
    if not body or len(body) > 4000:
        return "invalid_type_body"
    if ";" in body or any(ord(ch) < 32 for ch in body):
        return "invalid_type_body"
    return None


def apply_one(row: dict, dry_run: bool) -> tuple[bool, str]:
    name = str(row["name"])
    body = str(row["body"])
    statement = f"DEFINE TYPE OVERWRITE {name} AS {body};"
    if dry_run:
        print(f"  [dry-run] {statement}")
        return True, "dry-run"
    try:
        # A single statement, so a crafted body cannot append a second one.
        sql(statement)
    except RuntimeError as exc:
        message = str(exc)[:800]
        sql(
            f"UPDATE type_ddl SET status = 'failed', error = {json.dumps(message)}, "
            f"updated_at = time::now() WHERE id = {row['id']};"
        )
        return False, message
    sql(
        f"UPDATE type_ddl SET status = 'applied', error = '', applied_at = time::now(), "
        f"updated_at = time::now() WHERE id = {row['id']};"
    )
    return True, statement


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--dry-run", action="store_true", help="print the DDL without executing it")
    parser.add_argument("--limit", type=int, default=20, help="maximum requests to drain in one run")
    args = parser.parse_args()

    print(f"== apply approved DEFINE TYPE requests ({BASE} {NS}/{DB}) ==")
    rows = pending_rows(args.limit)
    if not rows:
        print("  nothing to apply")
        return 0

    ok = 0
    failed = 0
    for row in rows:
        problem = validate(row)
        if problem:
            sql(
                f"UPDATE type_ddl SET status = 'failed', error = {json.dumps(problem)}, "
                f"updated_at = time::now() WHERE id = {row['id']};"
            )
            print(f"  FAIL  {row['name']}: {problem}")
            failed += 1
            continue
        success, detail = apply_one(row, args.dry_run)
        if success:
            ok += 1
            print(f"  OK    {row['name']}: {detail}")
        else:
            failed += 1
            print(f"  FAIL  {row['name']}: {detail}")

    print(f"\n==== applied {ok}, failed {failed} ====")
    return 0 if failed == 0 else 1


if __name__ == "__main__":
    sys.exit(main())
