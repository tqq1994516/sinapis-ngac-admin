#!/usr/bin/env python3
"""Validate imported framework + example seed data in SurrealDB 4.0.

Connects as the root SQL user and checks structural integrity and expected demo seed
invariants. Uses only the Python standard library.

Environment overrides:
    SURREAL_URL     default http://127.0.0.1:18000
    SURREAL_USER    default root
    SURREAL_PASS    default root
    SURREAL_NS      default ngac
    SURREAL_DB      default main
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
            print(f"        {json.dumps(detail, ensure_ascii=False, default=str)[:1000]}")


def sql(query: str) -> list[object]:
    auth = base64.b64encode(f"{USER}:{PASSWORD}".encode("utf-8")).decode("ascii")
    req = urllib.request.Request(
        BASE + "/sql",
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
            raw = resp.read().decode("utf-8")
    except urllib.error.HTTPError as exc:
        raise RuntimeError(f"SQL request failed HTTP {exc.code}: {exc.read().decode('utf-8')}") from exc
    rows = json.loads(raw)
    errors = [r for r in rows if r.get("status") != "OK"]
    if errors:
        raise RuntimeError(f"SQL returned errors: {errors[:3]}")
    return [r.get("result") for r in rows]


def main() -> int:
    try:
        nodes = sql("SELECT * FROM node;")[0]
        resources = sql("SELECT * FROM resource;")[0]
        users = sql("SELECT * FROM app_user;")[0]
        tenants = sql("SELECT * FROM tenant;")[0]
        groups = sql("SELECT * FROM group;")[0]
        assigns = sql("SELECT * FROM assign;")[0]
        assocs = sql("SELECT * FROM assoc;")[0]
        prohibits = sql("SELECT * FROM prohibit;")[0]
        active_finite_assoc = sql("SELECT VALUE id FROM assoc WHERE until != NONE AND until > time::now();")[0]
        expired_assoc = sql("SELECT VALUE id FROM assoc WHERE until != NONE AND until <= time::now();")[0]
        finite_assign = sql("SELECT VALUE id FROM assign WHERE until != NONE AND until > time::now();")[0]
        db_info = sql("INFO FOR DB;")[0]
    except Exception as exc:
        print(f"FATAL: {exc}", file=sys.stderr)
        return 2

    print("== Imported data summary ==")
    print(f"  groups={len(groups)} tenants={len(tenants)} app_users={len(users)} nodes={len(nodes)}")
    print(f"  resources={len(resources)} assign={len(assigns)} assoc={len(assocs)} prohibit={len(prohibits)}")

    node_ids = {n["id"] for n in nodes}
    node_by_id = {n["id"]: n for n in nodes}
    resource_ids = {r["id"] for r in resources}
    usernames = {u["username"] for u in users}

    # --- native authentication boundary --------------------------------------
    check("auth_session" not in db_info.get("tables", {}),
          "legacy auth_session table is absent")
    access_definitions = db_info.get("accesses", {})
    app_user_access = access_definitions.get("app_user", "")
    check("WITH REFRESH" in app_user_access,
          "app_user RECORD access is defined WITH REFRESH", access_definitions)

    # --- sample organization ---------------------------------------------------
    check({"group:nova"} <= {g["id"] for g in groups}, "group:nova exists")
    check({"tenant:acme", "tenant:globex"} <= {t["id"] for t in tenants}, "sample tenants acme and globex exist")
    check({"superadmin", "alice", "bob", "carol", "grace", "dave", "eve"} <= usernames,
          "all seven demo accounts are provisioned")

    # --- nodes & roles ---------------------------------------------------------
    expected_nodes = {
        "node:ua_platform_superadmin", "node:u_superadmin",
        "node:pc_group_nova", "node:ua_group_nova_all", "node:ua_group_nova_admin", "node:oa_group_nova_shared",
        "node:pc_acme", "node:pc_acme_restricted", "node:ua_acme_all", "node:ua_acme_admin",
        "node:ua_acme_member", "node:ua_acme_finance", "node:ua_acme_temp",
        "node:oa_acme_root", "node:oa_acme_general", "node:oa_acme_docs", "node:oa_acme_salary",
        "node:oa_acme_restricted", "node:u_alice", "node:u_bob", "node:u_carol", "node:u_grace",
        "node:pc_globex", "node:ua_globex_all", "node:ua_globex_admin", "node:ua_globex_member",
        "node:oa_globex_root", "node:oa_globex_general", "node:oa_globex_salary", "node:u_dave", "node:u_eve",
        "node:obj_acme_handbook", "node:obj_acme_salary", "node:obj_acme_restricted",
        "node:obj_globex_runbook", "node:obj_globex_salary", "node:obj_nova_shared",
    }
    missing_nodes = sorted(expected_nodes - node_ids)
    check(not missing_nodes, f"all {len(expected_nodes)} baseline NGAC nodes exist", missing_nodes)
    check(all(n.get("kind") in {"user", "ua", "oa", "object", "pc"} for n in nodes),
          "every node has a valid NGAC kind")

    # --- resources + paired nodes ---------------------------------------------
    expected_resources = {
        "resource:res_acme_handbook", "resource:res_acme_salary", "resource:res_acme_restricted",
        "resource:res_globex_runbook", "resource:res_globex_salary", "resource:res_nova_shared",
    }
    check(expected_resources <= resource_ids, "all six sample resources exist",
          sorted(expected_resources - resource_ids))
    paired_errors = []
    for res in resources:
        if res.get("node") not in node_ids:
            paired_errors.append(f"{res.get('id')}: missing object node {res.get('node')}")
            continue
        obj = node_by_id[res["node"]]
        if obj.get("kind") != "object":
            paired_errors.append(f"{res.get('id')}: paired node kind is {obj.get('kind')}")
        if obj.get("resource") != res.get("id"):
            paired_errors.append(f"{res.get('id')}: object node back-reference mismatch")
        if res.get("oa") not in node_ids or node_by_id[res["oa"]].get("kind") != "oa":
            paired_errors.append(f"{res.get('id')}: invalid OA {res.get('oa')}")
        if not any(e.get("in") == res.get("node") and e.get("out") == res.get("oa") for e in assigns):
            paired_errors.append(f"{res.get('id')}: object node not assigned to its OA")
    check(not paired_errors, "every resource has a live object node governed by its OA", paired_errors)

    # --- users have NGAC nodes and memberships --------------------------------
    user_errors = []
    for u in users:
        if u.get("node") not in node_ids or node_by_id[u["node"]].get("kind") != "user":
            user_errors.append(f"{u.get('username')}: bad or missing user node")
            continue
        if not any(e.get("in") == u["node"] and e.get("out") in node_ids for e in assigns):
            user_errors.append(f"{u.get('username')}: user node has no assign membership")
    check(not user_errors, "every app_user has a user node with at least one assign membership", user_errors)

    # --- edge endpoint integrity ----------------------------------------------
    edge_errors = []
    for table, edges in (("assign", assigns), ("assoc", assocs), ("prohibit", prohibits)):
        for e in edges:
            if e.get("in") not in node_ids or e.get("out") not in node_ids:
                edge_errors.append(f"{table}:{e.get('id')} dangling endpoint")
    check(not edge_errors, "all policy edges reference existing nodes", edge_errors)
    unscoped = [n.get("id") for n in nodes
                if n.get("tenant") is None and n.get("group") is None
                and n.get("id") not in {"node:ua_platform_superadmin", "node:u_superadmin"}]
    check(not unscoped, "every node is scoped to a tenant or a group (except platform superadmin bootstrap nodes)", unscoped)

    # --- semantic seed invariants ---------------------------------------------
    check(len(active_finite_assoc) >= 1, "at least one finite ASSOC is currently active", active_finite_assoc)
    check(len(expired_assoc) >= 1, "at least one expired ASSOC is retained as audit evidence", expired_assoc)
    check(len(finite_assign) >= 1, "at least one finite ASSIGN is currently active", finite_assign)

    bob_prohibits = [p for p in prohibits if p.get("in") == "node:u_bob" and p.get("out") == "node:oa_acme_docs"]
    check(len(bob_prohibits) >= 2, "bob has both read and write prohibitions on Acme docs", bob_prohibits)
    check(any(p.get("until") is None and "read" in p.get("ops", []) for p in bob_prohibits),
          "bob's read prohibition is indefinite")
    check(any(p.get("until") is not None and "write" in p.get("ops", []) for p in bob_prohibits),
          "bob's write prohibition is finite")

    salary_oa = node_by_id.get("node:oa_acme_salary", {})
    check(salary_oa.get("sensitive") is True, "Acme salary OA is marked sensitive")
    restricted_oa = node_by_id.get("node:oa_acme_restricted", {})
    check(restricted_oa.get("sensitive") is True, "Acme restricted OA is marked sensitive")
    check(any(e.get("in") == "node:oa_acme_restricted" and e.get("out") == "node:pc_acme_restricted" for e in assigns),
          "restricted OA is assigned to the additional restricted PC")
    check(any(e.get("in") == "node:ua_platform_superadmin" and e.get("out") == "node:oa_globex_root" for e in assocs),
          "platform superadmin has explicit cross-tenant association")
    check(any(e.get("in") == "node:ua_group_nova_admin" and e.get("out") == "node:oa_acme_salary"
              and e.get("ops") == ["read"] for e in assocs),
          "group admin has explicit read-only partial cross-tenant association")

    print(f"\n==== VALIDATION: {PASSED} passed, {FAILED} failed ====")
    return 0 if FAILED == 0 else 1


if __name__ == "__main__":
    sys.exit(main())