#!/usr/bin/env python3
"""Assert the native-type (DEFINE TYPE) queue is consistent with the database.

Run after scripts/e2e_test.py: approval synchronously invokes the mandatory
ext::ngac_ddl WASM extension. AUTHENTICATE is never an applier and there is no
root fallback script.

    python scripts/validate_types.py

Checks:
  1. every `applied` request has a matching named type in INFO FOR DB,
  2. no request is stuck in `approved` after a completed synchronous approval,
  3. `failed` requests carry an error message,
  4. tag_value / tag_kind named types exist and cover the tag scalars,
  5. only the extension-backed spec/DDL functions exist,
  6. every applied request recorded its statement and `extension` provenance,
  7. every non-tag_type request carries the structured spec it was rendered from,
  8. AUTHENTICATE has no hidden DDL fallback and refresh auth remains enabled.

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
        with urllib.request.urlopen(req, timeout=30) as resp:
            rows = json.loads(resp.read().decode("utf-8"))
    except urllib.error.HTTPError as exc:
        raise RuntimeError(f"HTTP {exc.code}: {exc.read().decode('utf-8', 'replace')[:300]}") from exc
    errors = [row for row in rows if row.get("status") != "OK"]
    if errors:
        raise RuntimeError(str(errors[0].get("result"))[:400])
    return [row.get("result") for row in rows]


def main() -> int:
    print(f"== native type queue consistency ({BASE} {NS}/{DB}) ==")
    types = sql("(INFO FOR DB).types;")[0] or {}
    functions = sql("object::keys((INFO FOR DB).functions);")[0] or []
    rows = sql("SELECT name, status, error, applied_definition, applied_via, source, body, spec FROM type_ddl;")[0] or []

    applied = [row for row in rows if row.get("status") == "applied"]
    approved = [row for row in rows if row.get("status") == "approved"]
    failed = [row for row in rows if row.get("status") == "failed"]

    check(len(approved) == 0, "no request is left in approved state", approved)
    check(all(row["name"] in types for row in applied),
          "every applied request corresponds to a named type", [row["name"] for row in applied])
    check(all((row.get("error") or "") != "" for row in failed),
          "every failed request carries an error message", failed)
    check(len({row["name"] for row in applied}) == len(applied),
          "no type name was applied twice", [row["name"] for row in applied])

    needed = ["ddl::check", "ddl::render", "ddl::apply_one", "ddl::enum_body",
              "ddl::built_statement", "ddl::spec_error", "ddl::render_spec",
              "ddl::spec_statement", "ddl::spec_hint", "ddl::scalars"]
    retired = ["ddl::apply", "ddl::mark_failed", "ddl::auto_apply"]
    missing = [name for name in needed if name not in functions]
    check(not missing, "the in-database spec renderer and sole extension applier exist", missing)
    leftover = [name for name in retired if name in functions]
    check(not leftover, "legacy root/eval/AUTHENTICATE appliers are absent", leftover)

    accesses = sql("(INFO FOR DB).accesses;")[0] or {}
    access_def = str(accesses.get("app_user", ""))
    check("AUTHENTICATE" in access_def and "ddl::auto_apply" not in access_def
          and "eval::surql" not in access_def,
          "AUTHENTICATE validates sessions but never executes DDL", access_def[:240])
    check("WITH REFRESH" in access_def,
          "the record access still issues refresh tokens", access_def[:200])

    import re as _re
    enum_shape = _re.compile(r"^'[A-Za-z_][A-Za-z0-9_]{0,63}'( \| '[A-Za-z_][A-Za-z0-9_]{0,63}')*$")
    bad_shape = [row["name"] for row in applied
                 if row.get("source") == "tag_type"
                 and not enum_shape.match(str(row.get("body") or ""))]
    check(not bad_shape,
          "every auto-applied tag_type request carries a machine-built ordered-enum body", bad_shape)
    drift = [
        row["name"] for row in applied
        if not str(row.get("applied_definition") or "").startswith(
            f"DEFINE TYPE OVERWRITE {row['name']} AS ")
    ]
    check(not drift, "every applied request records the statement it executed", drift)

    manual_rows = [row for row in applied if row.get("source") == "manual"]
    check(all(isinstance(row.get("spec"), dict) for row in manual_rows),
          "every applied manual request carries the typed spec it was rendered from", manual_rows)
    speculative = [
        row["name"] for row in manual_rows
        if str(row.get("applied_definition") or "")
        != f"DEFINE TYPE OVERWRITE {row['name']} AS {row.get('body') or ''};"
    ]
    check(not speculative,
          "the executed statement is exactly the rendered spec body", speculative)
    via = {row.get("applied_via") for row in applied}
    check(via == {"extension"},
          "every applied row identifies the mandatory WASM extension", sorted(str(v) for v in via))

    tag_value = str(types.get("tag_value", ""))
    tag_kind = str(types.get("tag_kind", ""))
    check(tag_value.startswith("DEFINE TYPE tag_value AS")
          and "datetime" in tag_value and "record" in tag_value,
          "tag_value accepts datetime and record scalars", tag_value)
    check(tag_kind.startswith("DEFINE TYPE tag_kind AS")
          and "datetime" in tag_kind and "ref" in tag_kind and "range" in tag_kind,
          "tag_kind covers datetime, ref and range kinds", tag_kind)

    print(f"\n==== TYPES: {PASSED} passed, {FAILED} failed ====")
    return 0 if FAILED == 0 else 1


if __name__ == "__main__":
    try:
        sys.exit(main())
    except Exception as exc:  # surface harness errors as a failure
        print(f"FATAL: {type(exc).__name__}: {exc}", file=sys.stderr)
        sys.exit(2)
