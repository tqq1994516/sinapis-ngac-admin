#!/usr/bin/env python3
"""Read the native change feed (CHANGEFEED / SHOW CHANGES) as root.

This is an operations tool, not an API: `SHOW CHANGES` cannot appear inside a
DEFINE FUNCTION or a DEFINE API body (4.0.0 parse error), so the feed is only
reachable from a root/owner session over /sql. The API-facing timeline stays in
`change_event`, which also carries the actor, tenant and group the feed cannot
know.

Usage:
    python scripts/show_changes.py [--table resource ...] [--since 0] [--limit 50]
    python scripts/show_changes.py --record resource:res_acme_handbook
    python scripts/show_changes.py --table resource --json

Options:
    --table   Repeatable. Omit to read the whole database feed (SHOW CHANGES FOR DB).
    --since   Versionstamp (>0) or RFC3339 datetime. Default 0 = from the beginning.
    --limit   Maximum change records to read per table/DB. Default 50.
    --record  Only print entries for this record id (client-side filter).
    --json    Emit the raw decoded entries as JSON.

Exit codes: 0 ok, 1 request/parse failure.

Environment overrides: SURREAL_URL, SURREAL_USER, SURREAL_PASS, SURREAL_NS, SURREAL_DB.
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
USER = os.environ.get("SURREAL_USER", "root")
PASSWORD = os.environ.get("SURREAL_PASS", "root")
NS = os.environ.get("SURREAL_NS", "ngac")
DB = os.environ.get("SURREAL_DB", "main")

# Statement keywords the feed reports for DDL; skipped unless --all is implied.
DDL_KEYS = {
    "define_table", "remove_table", "define_field", "remove_field", "define_index",
    "remove_index", "define_event", "remove_event", "define_param", "remove_param",
    "define_analyzer", "remove_analyzer", "define_function", "remove_function",
    "define_user", "remove_user", "define_access", "remove_access",
}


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


def since_literal(value: str) -> str:
    """A versionstamp is a bare integer; a timestamp must be a quoted datetime."""
    text = value.strip()
    if text.isdigit():
        return text
    return f"d'{text}'"


def decode(entry: dict) -> dict:
    """Normalise one change record into {action, record, before, patch}."""
    versionstamp = entry.get("versionstamp")
    for change in entry.get("changes") or []:
        if not isinstance(change, dict):
            continue
        if "delete" in change:
            payload = change["delete"] or {}
            yield_item = {
                "versionstamp": versionstamp,
                "action": "delete",
                "record": payload.get("id"),
                "before": payload.get("original"),
                "patch": None,
            }
            yield yield_item
        elif "update" in change:
            payload = change["update"]
            if isinstance(payload, list):
                current = change.get("current") or {}
                yield {
                    "versionstamp": versionstamp,
                    "action": "update",
                    "record": current.get("id"),
                    "before": current,
                    "patch": payload,
                }
            elif isinstance(payload, dict):
                # INCLUDE ORIGINAL stores the full row for a create; without it,
                # every non-delete change looks the same.
                yield {
                    "versionstamp": versionstamp,
                    "action": "create" if "current" not in change else "update",
                    "record": payload.get("id"),
                    "before": None,
                    "patch": None,
                }
        else:
            kind = next(iter(change.keys()), "unknown")
            if kind in DDL_KEYS:
                name = (change.get(kind) or {}).get("name")
                yield {
                    "versionstamp": versionstamp,
                    "action": kind,
                    "record": name,
                    "before": None,
                    "patch": None,
                }
            else:
                yield {
                    "versionstamp": versionstamp,
                    "action": kind,
                    "record": None,
                    "before": None,
                    "patch": None,
                }


def fmt(item: dict) -> str:
    stamp = item["versionstamp"]
    action = item["action"].ljust(12)
    record = item["record"]
    if item["patch"]:
        detail = ", ".join(
            f"{op.get('path')}={json.dumps(op.get('value'), ensure_ascii=False, default=str)}"
            for op in item["patch"]
            if isinstance(op, dict)
        )
        return f"{stamp:>20}  {action}  {record}  changed: {detail}"
    if item["action"] == "delete" and item["before"] is not None:
        return f"{stamp:>20}  {action}  {record}  before: {json.dumps(item['before'], ensure_ascii=False, default=str)[:200]}"
    return f"{stamp:>20}  {action}  {record}"


def main() -> int:
    parser = argparse.ArgumentParser(description="Read the SurrealDB native change feed.")
    parser.add_argument("--table", action="append", default=[],
                        help="table name, repeatable (omit for the whole database)")
    parser.add_argument("--since", default="0", help="versionstamp or RFC3339 datetime")
    parser.add_argument("--limit", type=int, default=50, help="max change records per target")
    parser.add_argument("--record", default=None, help="only entries for this record id")
    parser.add_argument("--json", action="store_true", help="emit decoded entries as JSON")
    args = parser.parse_args()

    targets = args.table or [None]
    collected: list[dict] = []
    for table in targets:
        scope = f"TABLE {table}" if table else "DB"
        rows = sql(f"SHOW CHANGES FOR {scope} SINCE {since_literal(args.since)} LIMIT {args.limit};")[0] or []
        for entry in rows:
            for item in decode(entry):
                item["table"] = table
                collected.append(item)

    if args.record:
        collected = [item for item in collected if item["record"] == args.record]
    if not args.json:
        collected = [item for item in collected if item["action"] not in DDL_KEYS or args.record is None]

    if args.json:
        print(json.dumps(collected, ensure_ascii=False, indent=2, default=str))
    else:
        if not collected:
            print("no changes matched", file=sys.stderr)
        for item in collected:
            print(fmt(item))
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except Exception as exc:  # surface harness errors as a failure
        print(f"FATAL: {type(exc).__name__}: {exc}", file=sys.stderr)
        sys.exit(1)
