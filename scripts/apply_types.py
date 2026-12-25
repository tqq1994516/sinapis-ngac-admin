#!/usr/bin/env python3
"""Drive the in-database native-type applier with root credentials.

SurrealDB executes DDL at the session's auth level, so a RECORD access user cannot
run DEFINE TYPE (Custom API body, DEFINE FUNCTION body and EVENT body all fail with
"IAM error: Not enough permissions to perform this action" on 4.0.0). Root still has
to be the caller for free-form requests -- but nothing about the DDL lives in this
file any more:

    fn::ddl::check()      validates name/body
    fn::ddl::render()     builds "DEFINE TYPE OVERWRITE <name> AS <body>;"
    fn::ddl::apply_one()  executes it with eval::surql() and books the result
    fn::ddl::apply()      same, for every approved request in one call
    fn::ddl::mark_failed() records a failure that aborted the eval statement

This CLI only serves the `manual` channel. Requests auto-filed from an enum tag type
(source = "tag_type") are materialized by fn::ddl::auto_apply(), which runs inside
the app_user access AUTHENTICATE clause -- an elevated database-side hook, so no
root session is involved and no CLI step is needed for them.

So this CLI is a generic driver: it lists approved ids and calls one function per
row (default, isolated failures) or a single draining call (--batch, all-or-nothing).

Requires the server to run with --allow-eval-query '*' (eval::surql is denied to
everyone, root included, unless that capability is granted; the AUTHENTICATE hook
depends on the same capability).

Usage:
    python scripts/apply_types.py [--dry-run] [--limit 20] [--batch]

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
import sys
import urllib.error
import urllib.request

BASE = os.environ.get("SURREAL_URL", "http://127.0.0.1:18000").rstrip("/")
NS = os.environ.get("SURREAL_NS", "ngac")
DB = os.environ.get("SURREAL_DB", "main")
USER = os.environ.get("SURREAL_USER", "root")
PASSWORD = os.environ.get("SURREAL_PASSWORD", os.environ.get("SURREAL_PASS", "root"))


def sql(statement: str) -> object:
    """Run one statement as root and return its result, raising on an ERR row."""
    auth = base64.b64encode(f"{USER}:{PASSWORD}".encode("utf-8")).decode("ascii")
    req = urllib.request.Request(
        f"{BASE}/sql",
        data=statement.encode("utf-8"),
        headers={
            "Content-Type": "text/plain; charset=utf-8",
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

    if not isinstance(rows, list) or not rows:
        raise RuntimeError(f"unexpected /sql response: {rows}")
    first = rows[0]
    if first.get("status") != "OK":
        raise RuntimeError(str(first.get("result"))[:800])
    return first.get("result")


def pending_ids(limit: int) -> list[str]:
    rows = sql(
        "SELECT VALUE <string>id FROM type_ddl WHERE status = 'approved' "
        f"ORDER BY created_at ASC LIMIT {int(limit)};"
    )
    return [str(row) for row in (rows or [])]


def quote(value: str) -> str:
    """Render a SurrealQL string literal (only used for ids and error text)."""
    return json.dumps(value, ensure_ascii=False)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--dry-run", action="store_true", help="render the DDL without executing it")
    parser.add_argument("--limit", type=int, default=20, help="maximum requests to drain in one run")
    parser.add_argument("--batch", action="store_true",
                        help="drain all approved requests in one call (all-or-nothing) instead of per row")
    args = parser.parse_args()

    dry = "true" if args.dry_run else "false"
    print(f"== apply approved DEFINE TYPE requests ({BASE} {NS}/{DB}) ==")

    if args.batch:
        result = sql(f"RETURN fn::ddl::apply({int(args.limit)}, {dry});") or {}
        for row in result.get("results", []):
            label = "OK  " if row.get("status") in ("applied", "dry-run") else "FAIL"
            print(f"  {label}  {row.get('name')}: {row.get('statement') or row.get('error')}")
        print(f"\n==== applied {result.get('applied', 0)}, failed {result.get('failed', 0)} ====")
        return 0 if not result.get("failed") else 1

    ids = pending_ids(args.limit)
    if not ids:
        print("  nothing to apply")
        return 0

    ok = 0
    failed = 0
    for rid in ids:
        try:
            row = sql(f"RETURN fn::ddl::apply_one({quote(rid)}, {dry});") or {}
        except RuntimeError as exc:
            # eval::surql() aborted the statement, so the applier could not book it.
            message = str(exc)[:800]
            try:
                sql(f"RETURN fn::ddl::mark_failed({quote(rid)}, {quote(message)});")
            except RuntimeError:
                pass
            print(f"  FAIL  {rid}: {message.splitlines()[0]}")
            failed += 1
            continue

        status = row.get("status")
        if status in ("applied", "dry-run"):
            ok += 1
            print(f"  OK    {row.get('name')}: {row.get('statement')}")
        else:
            failed += 1
            print(f"  FAIL  {row.get('name')}: {row.get('error')}")

    print(f"\n==== applied {ok}, failed {failed} ====")
    return 0 if failed == 0 else 1


if __name__ == "__main__":
    sys.exit(main())
