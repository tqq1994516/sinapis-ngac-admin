#!/usr/bin/env python3
"""Assert the native change feed is configured and behaves as the audit layer.

Run after scripts/e2e_test.py (the feed only has interesting content once the
sample and test writes have happened):

    python scripts/validate_changes.py

Checks:
  1. the audit-critical tables declare `CHANGEFEED 90d INCLUDE ORIGINAL`,
  2. writes made by the seed really land in the feed (create carries the row),
  3. `INCLUDE ORIGINAL` semantics hold on a throwaway table: update records the
     previous value as a JSON-patch op, delete keeps the removed row,
  4. versionstamps strictly increase,
  5. `SHOW CHANGES FOR DB` reads across tables.

Why a throwaway table: the update/delete shapes are proven deterministically,
without depending on which mutations the e2e run happened to perform last.

Environment overrides: SURREAL_URL, SURREAL_USER, SURREAL_PASS, SURREAL_NS, SURREAL_DB.
"""

from __future__ import annotations

import base64
import json
import os
import sys
import urllib.error
import urllib.request

BASE = os.environ.get("SURREAL_URL", "http://127.0.0.1:18000").rstrip("/")
USER = os.environ.get("SURREAL_USER", "root")
PASSWORD = os.environ.get("SURREAL_PASS", "root")
NS = os.environ.get("SURREAL_NS", "ngac")
DB = os.environ.get("SURREAL_DB", "main")

AUDITED_TABLES = ["resource", "node", "assign", "assoc", "prohibit", "app_user", "entity_tag"]
PROBE_TABLE = "cf_probe"

PASSED = 0
FAILED = 0


def check(condition: bool, label: str, detail: object = None) -> None:
    global PASSED, FAILED
    if condition:
        PASSED += 1
        print(f"  PASS  {label}")
    else:
        FAILED += 1
        print(f"  FAIL  {label}")
        if detail is not None:
            print(f"        {json.dumps(detail, ensure_ascii=False, default=str)[:800]}")


def sql(query: str) -> list[object]:
    auth = base64.b64encode(f"{USER}:{PASSWORD}".encode("utf-8")).decode("ascii")
    req = urllib.request.Request(
        f"{BASE}/sql",
        data=query.encode("utf-8"),
        headers={
            "Authorization": f"Basic {auth}",
            "Accept": "application/json",
            "Content-Type": "text/plain",
            "Surreal-NS": NS,
            "Surreal-DB": DB,
        },
        method="POST",
    )
    try:
        with urllib.request.urlopen(req, timeout=60) as resp:
            rows = json.loads(resp.read().decode("utf-8"))
    except urllib.error.HTTPError as exc:
        raise RuntimeError(f"HTTP {exc.code}: {exc.read().decode('utf-8', 'replace')[:300]}") from exc
    errors = [row for row in rows if row.get("status") != "OK"]
    if errors:
        raise RuntimeError(str(errors[0].get("result"))[:400])
    return [row.get("result") for row in rows]


def probe_semantics() -> None:
    sql(f"REMOVE TABLE IF EXISTS {PROBE_TABLE};")
    sql(
        f"DEFINE TABLE {PROBE_TABLE} SCHEMAFULL CHANGEFEED 1d INCLUDE ORIGINAL;\n"
        f"DEFINE FIELD name ON {PROBE_TABLE} TYPE string;\n"
        f"DEFINE FIELD n ON {PROBE_TABLE} TYPE int;\n"
        f"CREATE {PROBE_TABLE}:v SET name = 'v', n = 1;\n"
        f"UPDATE {PROBE_TABLE}:v SET n = 2;\n"
        f"DELETE {PROBE_TABLE}:v;"
    )
    entries = sql(f"SHOW CHANGES FOR TABLE {PROBE_TABLE} SINCE 0 LIMIT 100;")[0] or []

    created = None
    updated = None
    deleted = None
    for entry in entries:
        for change in entry.get("changes") or []:
            if "update" in change:
                payload = change["update"]
                if isinstance(payload, dict) and created is None:
                    created = payload
                elif isinstance(payload, list) and updated is None:
                    updated = change
            elif "delete" in change and deleted is None:
                deleted = change["delete"]

    check(created is not None and created.get("n") == 1 and created.get("name") == "v",
          "create records the full row", created)
    patch = (updated or {}).get("update") or []
    check(any(op.get("path") == "/n" and op.get("value") == 1 for op in patch if isinstance(op, dict)),
          "update records the previous value as a JSON-patch op", patch)
    check((updated or {}).get("current", {}).get("n") == 2,
          "update carries the post-change row in current", (updated or {}).get("current"))
    check((deleted or {}).get("original", {}).get("n") == 2,
          "delete keeps the removed row in original", deleted)

    sql(f"REMOVE TABLE {PROBE_TABLE};")


def main() -> int:
    print(f"== native change feed ({BASE} {NS}/{DB}) ==")
    tables = sql("RETURN (INFO FOR DB).tables;")[0] or {}

    missing = []
    for name in AUDITED_TABLES:
        definition = str(tables.get(name, ""))
        if "CHANGEFEED" not in definition or "INCLUDE ORIGINAL" not in definition:
            missing.append(name)
    check(not missing, "audit-critical tables declare CHANGEFEED ... INCLUDE ORIGINAL", missing)

    no_expiry = [name for name in AUDITED_TABLES if "12w6d" not in str(tables.get(name, ""))]
    check(not no_expiry, "change feed expiry matches the 90-day retention", no_expiry)

    seed_entries = sql("SHOW CHANGES FOR TABLE resource SINCE 0 LIMIT 200;")[0] or []
    handbook = [
        change["update"]
        for entry in seed_entries
        for change in entry.get("changes") or []
        if isinstance(change.get("update"), dict)
        and change["update"].get("id") == "resource:res_acme_handbook"
    ]
    check(any(row.get("title") == "Acme Product Handbook" for row in handbook),
          "seed resource writes are captured with their field values", handbook[:2])

    stamps = [entry.get("versionstamp") for entry in seed_entries if entry.get("versionstamp") is not None]
    check(stamps == sorted(stamps) and len(stamps) == len(set(stamps)),
          "resource versionstamps are unique and increasing", stamps[:5])

    db_entries = sql("SHOW CHANGES FOR DB SINCE 0 LIMIT 20;")[0] or []
    db_names = {
        next(iter(change.keys()))
        for entry in db_entries
        for change in entry.get("changes") or []
    }
    check(len(db_names) > 1 and "define_table" in db_names,
          "database-wide feed spans several tables and DDL", sorted(db_names))

    probe_semantics()

    print(f"\n==== CHANGES: {PASSED} passed, {FAILED} failed ====")
    return 0 if FAILED == 0 else 1


if __name__ == "__main__":
    try:
        sys.exit(main())
    except Exception as exc:  # surface harness errors as a failure
        print(f"FATAL: {type(exc).__name__}: {exc}", file=sys.stderr)
        sys.exit(2)
