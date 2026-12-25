#!/usr/bin/env python3
"""End-to-end verification for SurrealDB 4.0 NGAC + native RECORD access.

Business requests use native Bearer JWTs obtained from SurrealDB /signin. Refresh
rotation, revoke and invalidate are covered separately by frontend/scripts/sdk-smoke.mjs.

Uses only the Python standard library. Run after starting SurrealDB and importing the
framework + example seed files:

    python scripts/e2e_test.py

Environment overrides:
    SURREAL_URL   default http://127.0.0.1:18000
    API_PREFIX    default /api/ngac/main
    WAIT_SECONDS  default 30
"""

from __future__ import annotations

import json
import os
import sys
import time
import urllib.error
import urllib.request
import uuid

BASE = os.environ.get("SURREAL_URL", "http://127.0.0.1:18000").rstrip("/")
NS = os.environ.get("SURREAL_NS", "ngac")
DB = os.environ.get("SURREAL_DB", "main")
ACCESS = os.environ.get("SURREAL_ACCESS", "app_user")
API = os.environ.get("API_PREFIX", f"/api/{NS}/{DB}").rstrip("/")
WAIT_SECONDS = int(os.environ.get("WAIT_SECONDS", "30"))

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
            text = json.dumps(detail, ensure_ascii=False, default=str)
            print(f"        {text[:1000]}")


def section(name: str) -> None:
    print(f"\n== {name} ==")


def request(
    method: str,
    path: str,
    body: object = None,
    token: str | None = None,
    headers: dict[str, str] | None = None,
) -> tuple[int, object]:
    hdr = {"Accept": "application/json"}
    if token is not None:
        hdr["Authorization"] = f"Bearer {token}"
    if headers:
        hdr.update(headers)
    data = None
    if body is not None:
        data = json.dumps(body).encode("utf-8")
        hdr["Content-Type"] = "application/json"
    req = urllib.request.Request(BASE + path, data=data, headers=hdr, method=method)
    try:
        with urllib.request.urlopen(req, timeout=30) as resp:
            raw = resp.read().decode("utf-8")
            try:
                return resp.status, json.loads(raw) if raw else None
            except json.JSONDecodeError:
                return resp.status, raw
    except urllib.error.HTTPError as exc:
        raw = exc.read().decode("utf-8")
        try:
            return exc.code, json.loads(raw) if raw else None
        except json.JSONDecodeError:
            return exc.code, raw


def api(method: str, route: str, body: object = None, token: str | None = None) -> tuple[int, object]:
    return request(method, API + route, body, token)


def raw_sql(query: str, token: str | None = None, as_root: bool = False) -> list:
    """POST SurrealQL text to /sql, as a native Bearer session or as root."""
    hdr = {"Accept": "application/json", "Content-Type": "text/plain; charset=utf-8"}
    if as_root:
        import base64

        user = os.environ.get("SURREAL_USER", "root")
        password = os.environ.get("SURREAL_PASS", "root")
        hdr["Authorization"] = "Basic " + base64.b64encode(f"{user}:{password}".encode("utf-8")).decode("ascii")
    elif token:
        hdr["Authorization"] = f"Bearer {token}"
    hdr["Surreal-NS"] = NS
    hdr["Surreal-DB"] = DB
    req = urllib.request.Request(BASE + "/sql", data=query.encode("utf-8"), headers=hdr, method="POST")
    try:
        with urllib.request.urlopen(req, timeout=30) as resp:
            payload = json.loads(resp.read().decode("utf-8"))
    except urllib.error.HTTPError as exc:
        payload = json.loads(exc.read().decode("utf-8") or "[]")
    return payload if isinstance(payload, list) else [payload]


def error_code(payload: object) -> str | None:
    if isinstance(payload, dict) and isinstance(payload.get("error"), dict):
        return payload["error"].get("code")
    return None


def data_of(payload: object) -> dict:
    if isinstance(payload, dict) and isinstance(payload.get("data"), dict):
        return payload["data"]
    return {}


def login(username: str, password: str) -> tuple[int, object]:
    return request("POST", "/signin", {
        "ns": NS,
        "db": DB,
        "ac": ACCESS,
        "username": username,
        "password": password,
    })


def access_from_signin(payload: object) -> str:
    if not isinstance(payload, dict):
        return ""
    token = payload.get("token")
    if isinstance(token, str):
        return token
    if isinstance(token, dict) and isinstance(token.get("access"), str):
        return token["access"]
    return ""


def token_for(username: str, password: str = "Password#123") -> str:
    status, payload = login(username, password)
    access = access_from_signin(payload)
    if status != 200 or not access:
        raise RuntimeError(f"native signin failed for {username}: {status} {payload}")
    return access


def wait_for_health() -> None:
    deadline = time.time() + WAIT_SECONDS
    last = None
    while time.time() < deadline:
        try:
            status, payload = api("GET", "/health")
            if status == 200 and isinstance(payload, dict) and data_of(payload).get("healthy") is True:
                return
            last = (status, payload)
        except Exception as exc:  # transitory while SurrealDB starts
            last = str(exc)
        time.sleep(0.5)
    raise RuntimeError(f"service did not become healthy within {WAIT_SECONDS}s: {last}")


def main() -> int:
    run = uuid.uuid4().hex[:6]
    wait_for_health()

    # ------------------------------------------------------------------ public/native auth
    section("Public health and native RECORD access")
    status, payload = api("GET", "/health")
    check(status == 200 and data_of(payload).get("healthy") is True, "GET /health is public and healthy", payload)

    status, payload = login("alice", "wrong")
    check(status in (401, 404) and not access_from_signin(payload),
          "native signin rejects a wrong password", payload)
    status, payload = login("nobody", "Password#123")
    check(status in (401, 404) and not access_from_signin(payload),
          "native signin rejects an unknown user", payload)

    status, payload = login("alice", "Password#123")
    a1 = access_from_signin(payload)
    check(status == 200 and a1.count(".") == 2,
          "native signin returns an access JWT for alice", payload)

    status, payload = api("GET", "/auth/me")
    check(status == 401 and error_code(payload) == "unauthorized", "protected route rejects missing token", payload)
    status, payload = api("GET", "/auth/me", token=a1)
    ctx = data_of(payload).get("context", {})
    check(status == 200 and ctx.get("username") == "alice" and ctx.get("tenant_slug") == "acme"
          and ctx.get("user_node") == "node:u_alice" and ctx.get("platform_admin") is False,
          "native Bearer JWT resolves alice's context through $auth", payload)

    alice = token_for("alice")
    bob = token_for("bob")
    carol = token_for("carol")
    grace = token_for("grace")
    dave = token_for("dave")
    eve = token_for("eve")
    superadmin = token_for("superadmin", "SuperAdmin#123")

    # ------------------------------------------------------------------ NGAC checks
    section("NGAC decisions (allow, prohibition, PC coverage, isolation)")

    def ngac_check(token: str, obj: str, op: str = "read", user: str | None = None) -> tuple[int, object]:
        body: dict[str, object] = {"op": op, "object": obj}
        if user is not None:
            body["user"] = user
        return api("POST", "/ngac/check", body, token)

    cases = [
        ("alice reads Acme handbook", alice, "node:obj_acme_handbook", "read", True, "allowed"),
        ("alice cannot delete Acme handbook", alice, "node:obj_acme_handbook", "delete", False, "no_association"),
        ("alice is blocked by missing restricted PC", alice, "node:obj_acme_restricted", "read", False, "pc_not_covered"),
        ("alice (finance) reads Acme salary", alice, "node:obj_acme_salary", "read", True, "allowed"),
        ("alice (finance) writes Acme salary", alice, "node:obj_acme_salary", "write", True, "allowed"),
        ("alice is isolated from Globex runbook", alice, "node:obj_globex_runbook", "read", False, "no_association"),
        ("alice reads group shared resource", alice, "node:obj_nova_shared", "read", True, "allowed"),
        ("bob read is blocked by permanent prohibition", bob, "node:obj_acme_handbook", "read", False, "prohibition"),
        ("bob write is blocked by finite prohibition", bob, "node:obj_acme_handbook", "write", False, "prohibition"),
        ("bob's expired salary association is not effective", bob, "node:obj_acme_salary", "read", False, "no_association"),
        ("carol (tenant admin) reads restricted branch", carol, "node:obj_acme_restricted", "read", True, "allowed"),
        ("carol is isolated from Globex", carol, "node:obj_globex_runbook", "read", False, "no_association"),
        ("grace (group admin) reads Acme salary cross-tenant", grace, "node:obj_acme_salary", "read", True, "allowed"),
        ("grace has read-only on Acme salary", grace, "node:obj_acme_salary", "write", False, "no_association"),
        ("grace reads Globex salary cross-tenant", grace, "node:obj_globex_salary", "read", True, "allowed"),
        ("grace has no access to Acme restricted", grace, "node:obj_acme_restricted", "read", False, "no_association"),
        ("superadmin reads Acme handbook cross-tenant", superadmin, "node:obj_acme_handbook", "read", True, "allowed"),
        ("superadmin reads Globex salary cross-tenant", superadmin, "node:obj_globex_salary", "read", True, "allowed"),
        ("superadmin deletes Globex salary cross-tenant", superadmin, "node:obj_globex_salary", "delete", True, "allowed"),
        ("dave (Globex) reads Globex runbook", dave, "node:obj_globex_runbook", "read", True, "allowed"),
        ("dave is isolated from Acme handbook", dave, "node:obj_acme_handbook", "read", False, "no_association"),
        ("dave reads group shared resource", dave, "node:obj_nova_shared", "read", True, "allowed"),
        ("eve (Globex admin) reads Globex salary", eve, "node:obj_globex_salary", "read", True, "allowed"),
    ]
    for label, tok, obj, op, want_allowed, want_reason in cases:
        status, payload = ngac_check(tok, obj, op)
        data = data_of(payload)
        check(status == 200 and data.get("allowed") is want_allowed and data.get("reason") == want_reason,
              label, payload)

    status, payload = ngac_check(alice, "node:obj_acme_handbook", "destroy")
    check(status == 400 and error_code(payload) == "invalid_op", "check rejects unknown op with 400", payload)
    status, payload = ngac_check(alice, "node:does_not_exist")
    check(status == 404 and error_code(payload) == "node_not_found", "check returns 404 for unknown object", payload)
    status, payload = ngac_check(alice, "node:obj_acme_handbook", "read", user="bob")
    check(status == 403, "non-admin cannot evaluate another user", payload)
    status, payload = ngac_check(carol, "node:obj_acme_restricted", "read", user="alice")
    check(status == 200 and data_of(payload).get("allowed") is False
          and data_of(payload).get("reason") == "pc_not_covered",
          "tenant admin can evaluate another user in own tenant", payload)

    # ------------------------------------------------------------------ explain/audit
    section("NGAC explain and graph audit")

    def explain(token: str, obj: str, op: str = "read", user: str | None = None) -> tuple[int, object]:
        body: dict[str, object] = {"op": op, "object": obj}
        if user is not None:
            body["user"] = user
        return api("POST", "/ngac/explain", body, token)

    status, payload = explain(carol, "node:obj_acme_restricted", "read", "alice")
    data = data_of(payload)
    blocking = data.get("blocking_points", [])
    check(status == 200 and data.get("allowed") is False and data.get("reason") == "pc_not_covered"
          and "node:pc_acme_restricted" in data.get("missing_pcs", [])
          and any(b.get("type") == "policy_class_not_covered" and b.get("pc") == "node:pc_acme_restricted" for b in blocking),
          "explain pinpoints the uncovered restricted PC as blocking point", payload)

    status, payload = explain(carol, "node:obj_acme_handbook", "read", "bob")
    data = data_of(payload)
    check(status == 200 and data.get("reason") == "prohibition"
          and any(b.get("type") == "prohibition" for b in data.get("blocking_points", []))
          and len(data.get("prohibition", {}).get("active", [])) >= 1,
          "explain identifies active prohibition blocking point for bob", payload)

    status, payload = explain(carol, "node:obj_acme_handbook", "write", "bob")
    data = data_of(payload)
    active_prohib = data.get("prohibition", {}).get("active", [])
    check(status == 200 and data.get("reason") == "prohibition"
          and any(p.get("until") is not None and "write" in p.get("ops", []) for p in active_prohib),
          "explain exposes finite prohibition evidence with expiry", payload)

    status, payload = explain(carol, "node:obj_acme_salary", "read", "bob")
    data = data_of(payload)
    expired = data.get("association", {}).get("expired", [])
    check(status == 200 and data.get("allowed") is False and data.get("reason") == "no_association"
          and len(expired) >= 1
          and any(b.get("type") == "no_association" for b in data.get("blocking_points", [])),
          "explain shows expired association evidence but no active allow", payload)

    status, payload = explain(carol, "node:obj_acme_handbook", "read", "alice")
    data = data_of(payload)
    check(status == 200 and data.get("allowed") is True and data.get("reason") == "allowed"
          and data.get("blocking_points") == [] and len(data.get("association", {}).get("active", [])) >= 1,
          "explain returns allow with active association evidence and no blockers", payload)

    status, payload = explain(grace, "node:obj_acme_salary", "read", "alice")
    check(status == 200 and data_of(payload).get("allowed") is True, "group admin can audit tenant decisions", payload)
    status, payload = explain(alice, "node:obj_acme_handbook", "read")
    check(status == 403 and error_code(payload) == "forbidden", "regular user cannot call explain", payload)

    # Full graph retrieval with different scopes.
    status, payload = api("GET", "/ngac/graph?tenant=acme", token=carol)
    data = data_of(payload)
    check(status == 200 and data.get("scope", {}).get("type") == "tenant"
          and data.get("scope", {}).get("tenant_slug") == "acme"
          and data.get("counts", {}).get("nodes", 0) >= 20
          and len(data.get("assign", [])) > 0 and len(data.get("assoc", [])) > 0 and len(data.get("prohibit", [])) > 0
          and any(e.get("in") == "node:obj_acme_handbook" and e.get("out") == "node:oa_acme_docs"
                  for e in data.get("govern", [])),
          "tenant admin retrieves full Acme NGAC graph including lightweight governance", payload)
    status, payload = api("GET", "/ngac/graph?tenant=globex", token=grace)
    check(status == 200 and data_of(payload).get("scope", {}).get("tenant_slug") == "globex",
          "group admin retrieves tenant-scoped Globex graph", payload)
    status, payload = api("GET", "/ngac/graph", token=grace)
    check(status == 200 and data_of(payload).get("scope", {}).get("type") == "group"
          and data_of(payload).get("scope", {}).get("group") == "group:nova"
          and data_of(payload).get("counts", {}).get("scope_nodes", 0) >= 4,
          "group admin without tenant gets group-scoped graph", payload)
    status, payload = api("GET", "/ngac/graph", token=superadmin)
    data = data_of(payload)
    node_ids = {n.get("id") for n in data.get("nodes", [])}
    check(status == 200 and data.get("scope", {}).get("type") == "all"
          and "node:obj_acme_handbook" in node_ids and "node:obj_globex_salary" in node_ids
          and data.get("counts", {}).get("nodes", 0) >= 24,
          "platform superadmin gets entire cross-tenant NGAC graph", payload)
    status, payload = api("GET", "/ngac/graph", token=alice)
    check(status == 403, "regular user cannot retrieve NGAC graph", payload)
    status, payload = api("GET", "/ngac/graph?tenant=globex", token=carol)
    check(status == 403, "Acme tenant admin cannot audit Globex graph", payload)
    status, payload = api("GET", "/ngac/graph?tenant=missing", token=superadmin)
    check(status == 404 and error_code(payload) == "tenant_not_found", "unknown tenant graph returns 404", payload)

    # ------------------------------------------------------------------ node CRUD
    section("NGAC node CRUD")
    node_key = f"ua_e2e_{run}"
    status, payload = api("POST", "/ngac/nodes", {"kind": "ua", "id": node_key, "name": "E2E UA", "attrs": {"run": run}}, carol)
    data = data_of(payload)
    check(status == 201 and data.get("id") == f"node:{node_key}" and data.get("tenant") == "tenant:acme"
          and data.get("group") == "group:nova" and data.get("attrs", {}).get("run") == run,
          "tenant admin creates a UA node (stacked under tenant)", payload)
    status, payload = api("GET", f"/ngac/nodes/{node_key}", token=carol)
    check(status == 200 and data_of(payload).get("name") == "E2E UA", "tenant admin reads node", payload)
    status, payload = api("GET", f"/ngac/nodes/{node_key}", token=alice)
    check(status == 403, "regular user cannot read policy node directly", payload)
    status, payload = api("PATCH", f"/ngac/nodes/{node_key}", {"name": "E2E UA v2", "attrs": {"updated": True}}, carol)
    data = data_of(payload)
    check(status == 200 and data.get("name") == "E2E UA v2" and data.get("attrs", {}).get("updated") is True,
          "tenant admin patches node name/attrs", payload)
    status, payload = api("POST", "/ngac/nodes", {"kind": "ua", "id": node_key}, carol)
    check(status == 409 and error_code(payload) == "node_exists", "duplicate node returns 409", payload)
    status, payload = api("POST", "/ngac/nodes", {"kind": "bogus", "id": f"x_{run}"}, carol)
    check(status == 400 and error_code(payload) == "invalid_kind", "invalid node kind returns 400", payload)
    status, payload = api("POST", "/ngac/nodes", {"kind": "ua", "id": f"ua_denied_{run}"}, alice)
    check(status == 403, "regular member cannot create policy nodes", payload)
    status, payload = api("GET", "/ngac/nodes/does_not_exist", token=carol)
    check(status == 404 and error_code(payload) == "node_not_found", "unknown node returns 404", payload)
    status, payload = api("DELETE", "/ngac/nodes/ua_platform_superadmin", token=superadmin)
    check(status == 409 and error_code(payload) == "protected_node", "platform bootstrap node is protected from delete", payload)

    # ------------------------------------------------------------------ edge CRUD
    section("NGAC ASSIGN / ASSOC / PROHIBIT CRUD (indefinite + finite)")

    status, payload = api("POST", "/ngac/assign", {"in": f"node:{node_key}", "out": "node:pc_acme", "reason": "e2e"}, carol)
    assign_id = data_of(payload).get("id")
    check(status == 201 and isinstance(assign_id, str) and data_of(payload).get("until") is None,
          "tenant admin creates permanent ASSIGN edge", payload)
    status, payload = api("POST", "/ngac/assign", {"in": f"node:{node_key}", "out": "node:pc_acme"}, carol)
    check(status == 409 and error_code(payload) == "edge_exists", "duplicate ASSIGN edge returns 409", payload)
    status, payload = api("POST", "/ngac/assign", {"in": f"node:{node_key}", "out": "node:pc_acme", "until": "2020-01-01T00:00:00Z"}, carol)
    check(status == 400 and error_code(payload) == "invalid_until", "past until is rejected with 400", payload)
    status, payload = api("POST", "/ngac/assign", {"in": "node:u_alice", "out": "node:pc_acme"}, carol)
    check(status == 400 and error_code(payload) == "invalid_assign_pair", "invalid ASSIGN pair is rejected", payload)
    status, payload = api("DELETE", f"/ngac/assign/{assign_id.split(':')[1]}", token=carol)
    check(status == 200 and data_of(payload).get("deleted") is True, "tenant admin deletes ASSIGN edge", payload)
    status, payload = api("GET", f"/history/assign/{assign_id.split(':', 1)[1]}", token=carol)
    history = data_of(payload)
    revisions = history.get("revisions", [])
    check(status == 200 and [r.get("action") for r in revisions] == ["CREATE", "DELETE"]
          and history.get("current") is None,
          "deleted ASSIGN retains its event timeline", payload)
    if revisions:
        at = urllib.parse.quote(revisions[0]["snapshot_at"], safe="")
        status, payload = api("GET", f"/history/assign/{assign_id.split(':', 1)[1]}?at={at}", token=carol)
        check(status == 200 and data_of(payload).get("snapshot", {}).get("id") == assign_id,
              "VERSION reads the ASSIGN state before deletion", payload)
    status, payload = api("DELETE", f"/ngac/assign/{assign_id.split(':')[1]}", token=carol)
    check(status == 404 and error_code(payload) == "edge_not_found", "deleting missing ASSIGN edge returns 404", payload)

    status, payload = api("POST", "/ngac/assoc", {"in": f"node:{node_key}", "out": "node:oa_acme_docs", "ops": ["read"], "until": "+1d", "reason": "e2e finite"}, carol)
    assoc_id = data_of(payload).get("id")
    check(status == 201 and isinstance(assoc_id, str) and data_of(payload).get("until") is not None
          and data_of(payload).get("ops") == ["read"],
          "tenant admin creates finite ASSOC edge (+1d)", payload)
    status, payload = api("POST", "/ngac/assoc", {"in": f"node:{node_key}", "out": "node:oa_acme_docs", "ops": ["write"]}, carol)
    check(status == 409 and error_code(payload) == "edge_exists", "duplicate ASSOC edge returns 409", payload)
    status, payload = api("POST", "/ngac/assoc", {"in": f"node:{node_key}", "out": "node:obj_acme_handbook", "ops": ["read"]}, carol)
    check(status == 400 and error_code(payload) == "invalid_assoc_pair", "ASSOC UA->object is rejected", payload)
    status, payload = api("POST", "/ngac/assoc", {"in": f"node:{node_key}", "out": "node:oa_acme_docs", "ops": ["read"], "until": "not-a-date"}, carol)
    check(status == 400 and error_code(payload) == "invalid_until", "invalid until format is rejected with 400", payload)
    status, payload = api("DELETE", f"/ngac/assoc/{assoc_id.split(':')[1]}", token=carol)
    check(status == 200 and data_of(payload).get("deleted") is True, "tenant admin deletes ASSOC edge", payload)

    status, payload = api("POST", "/ngac/assoc", {"in": f"node:{node_key}", "out": "node:oa_acme_docs", "ops": ["read"]}, carol)
    assoc_perm_id = data_of(payload).get("id")
    check(status == 201 and data_of(payload).get("until") is None, "tenant admin creates indefinite ASSOC edge", payload)
    if isinstance(assoc_perm_id, str):
        api("DELETE", f"/ngac/assoc/{assoc_perm_id.split(':')[1]}", token=carol)

    status, payload = api("POST", "/ngac/prohibit", {"in": f"node:{node_key}", "out": "node:obj_acme_handbook", "ops": ["write"], "reason": "e2e permanent"}, carol)
    prohibit_id = data_of(payload).get("id")
    check(status == 201 and isinstance(prohibit_id, str) and data_of(payload).get("until") is None,
          "tenant admin creates indefinite PROHIBIT edge", payload)
    status, payload = api("POST", "/ngac/prohibit", {"in": f"node:{node_key}", "out": "node:obj_acme_handbook", "ops": ["write"]}, carol)
    check(status == 409 and error_code(payload) == "edge_exists", "duplicate PROHIBIT edge returns 409", payload)
    status, payload = api("DELETE", f"/ngac/prohibit/{prohibit_id.split(':')[1]}", token=carol)
    check(status == 200 and data_of(payload).get("deleted") is True, "tenant admin deletes PROHIBIT edge", payload)

    status, payload = api("POST", "/ngac/prohibit", {"in": f"node:{node_key}", "out": "node:oa_acme_docs", "ops": ["read"], "until": "+2h"}, carol)
    prohibit_fin_id = data_of(payload).get("id")
    check(status == 201 and data_of(payload).get("until") is not None, "tenant admin creates finite PROHIBIT edge (+2h)", payload)
    if isinstance(prohibit_fin_id, str):
        api("DELETE", f"/ngac/prohibit/{prohibit_fin_id.split(':')[1]}", token=carol)

    # Node with edges cannot be deleted; after cleanup it can.
    status, payload = api("POST", "/ngac/assign", {"in": f"node:{node_key}", "out": "node:pc_acme"}, carol)
    temp_assign = data_of(payload).get("id")
    status, payload = api("DELETE", f"/ngac/nodes/{node_key}", token=carol)
    check(status == 409 and error_code(payload) == "node_in_use", "node referenced by edges cannot be deleted", payload)
    if isinstance(temp_assign, str):
        api("DELETE", f"/ngac/assign/{temp_assign.split(':')[1]}", token=carol)
    status, payload = api("DELETE", f"/ngac/nodes/{node_key}", token=carol)
    check(status == 200 and data_of(payload).get("deleted") is True, "node can be deleted after edges are removed", payload)
    status, payload = api("GET", f"/ngac/nodes/{node_key}", token=carol)
    check(status == 404, "deleted node is gone", payload)

    # Cross-tenant edge configuration boundaries.
    status, payload = api("POST", "/ngac/assign", {"in": "node:ua_acme_temp", "out": "node:pc_globex"}, carol)
    check(status == 403 and error_code(payload) == "forbidden", "tenant admin cannot create cross-tenant edges", payload)

    group_node = f"ua_group_e2e_{run}"
    status, payload = api("POST", "/ngac/nodes", {"kind": "ua", "id": group_node, "name": "Group E2E UA", "group": "nova"}, grace)
    check(status == 201 and data_of(payload).get("tenant") is None and data_of(payload).get("group") == "group:nova",
          "group admin creates group-scoped UA node", payload)
    status, payload = api("POST", "/ngac/assoc", {"in": f"node:{group_node}", "out": "node:oa_acme_salary", "ops": ["read"], "reason": "group partial cross-tenant"}, grace)
    group_assoc = data_of(payload).get("id")
    check(status == 201 and isinstance(group_assoc, str) and data_of(payload).get("group") == "group:nova",
          "group admin configures partial cross-tenant ASSOC", payload)
    if isinstance(group_assoc, str):
        status, payload = api("DELETE", f"/ngac/assoc/{group_assoc.split(':')[1]}", token=grace)
        check(status == 200, "group admin removes cross-tenant ASSOC", payload)
    status, payload = api("DELETE", f"/ngac/nodes/{group_node}", token=grace)
    check(status == 200, "group admin deletes unused group-scoped node", payload)

    # ------------------------------------------------------------------ resources
    section("Business resource CRUD + NGAC enforcement")

    status, payload = api("POST", "/resources", {"title": f"E2E Doc {run}", "content": "v1", "oa": "node:oa_acme_docs", "tenant": "acme"}, carol)
    data = data_of(payload)
    res_id = data.get("resource", {}).get("id")
    res_node = data.get("resource", {}).get("node")
    res_key = res_id.split(":", 1)[1] if isinstance(res_id, str) else "missing"
    check(status == 201 and isinstance(res_id, str) and isinstance(res_node, str)
          and res_node.startswith("node:obj_") and "`" not in res_node
          and data.get("node", {}).get("kind") == "object",
          "tenant admin creates resource with paired object node (clean id)", payload)
    status, payload = api("GET", f"/resources/{res_id}", token=carol)
    check(status == 200 and data_of(payload).get("title") == f"E2E Doc {run}", "tenant admin reads created resource", payload)
    status, payload = api("GET", f"/resources/{res_id}", token=alice)
    check(status == 200, "alice (member) can read resource under docs OA", payload)
    status, payload = api("GET", f"/resources/{res_id}", token=bob)
    check(status == 403 and error_code(payload) == "forbidden"
          and isinstance(payload, dict) and payload.get("error", {}).get("details", {}).get("reason") == "prohibition",
          "bob is denied resource read with prohibition reason", payload)
    status, payload = api("PATCH", f"/resources/{res_id}", {"title": f"E2E Doc {run} v2", "content": "v2"}, carol)
    check(status == 200 and data_of(payload).get("title", "").endswith("v2") and data_of(payload).get("content") == "v2",
          "tenant admin updates resource", payload)
    status, payload = api("GET", f"/ngac/nodes/{res_node.split(':')[1]}", token=carol)
    check(status == 200 and data_of(payload).get("name") == f"E2E Doc {run} v2"
          and data_of(payload).get("attrs", {}).get("resource_kind") == "document",
          "resource update event synchronizes its object node", payload)

    status, payload = api("GET", f"/history/resource/{res_key}", token=carol)
    history = data_of(payload)
    revisions = history.get("revisions", [])
    create_revision = next((r for r in revisions if r.get("action") == "CREATE"), {})
    update_revision = next((r for r in reversed(revisions) if r.get("action") == "UPDATE"), {})
    check(status == 200 and [r.get("action") for r in revisions] == ["CREATE", "UPDATE"]
          and history.get("snapshot", {}).get("content") == "v2",
          "resource history exposes CREATE/UPDATE and the latest VERSION snapshot", payload)
    if create_revision:
        at = urllib.parse.quote(create_revision["snapshot_at"], safe="")
        status, payload = api("GET", f"/history/resource/{res_key}?at={at}", token=carol)
        check(status == 200 and data_of(payload).get("snapshot", {}).get("content") == "v1"
              and data_of(payload).get("snapshot", {}).get("title") == f"E2E Doc {run}",
              "VERSION returns the pre-update resource snapshot", payload)
    if update_revision:
        at = urllib.parse.quote(update_revision["snapshot_at"], safe="")
        status, payload = api("GET", f"/history/resource/{res_key}?at={at}", token=carol)
        check(status == 200 and data_of(payload).get("snapshot", {}).get("content") == "v2",
              "VERSION returns the post-update resource snapshot", payload)
    status, payload = api("GET", f"/history/node/{res_node.split(':')[1]}", token=carol)
    node_revisions = data_of(payload).get("revisions", [])
    check(status == 200 and [r.get("action") for r in node_revisions] == ["CREATE", "UPDATE"]
          and data_of(payload).get("snapshot", {}).get("name") == f"E2E Doc {run} v2",
          "event-generated object node has its own versioned timeline", payload)
    status, payload = api("GET", f"/history/resource/{res_key}", token=alice)
    check(status == 403 and error_code(payload) == "forbidden", "regular member cannot read audit history", payload)
    status, payload = api("GET", "/history/resource/res_globex_runbook", token=carol)
    check(status == 403 and error_code(payload) == "forbidden", "tenant admin cannot read another tenant's history", payload)
    status, payload = api("GET", f"/history/resource/{res_key}?at=not-a-date", token=carol)
    check(status == 400 and error_code(payload) == "invalid_timestamp", "history rejects an invalid VERSION timestamp", payload)
    status, payload = api("GET", f"/history/govern/{res_node.split(':')[1]}", token=carol)
    check(status == 400 and error_code(payload) == "invalid_history_table", "history rejects unsupported lightweight relation table", payload)

    status, payload = api("PATCH", f"/resources/{res_id}", {"content": "bob was here"}, bob)
    check(status == 403 and isinstance(payload, dict) and payload.get("error", {}).get("details", {}).get("reason") == "prohibition",
          "bob is denied resource write by prohibition", payload)
    status, payload = api("DELETE", f"/resources/{res_id}", token=alice)
    check(status == 403 and isinstance(payload, dict) and payload.get("error", {}).get("details", {}).get("reason") == "no_association",
          "alice (member) has no delete permission on resource", payload)
    status, payload = api("GET", "/resources", token=carol)
    ids = [r.get("id") for r in data_of(payload).get("resources", [])]
    check(status == 200 and res_id in ids, "resource appears in tenant admin list", payload)
    status, payload = api("GET", "/resources", token=alice)
    ids = [r.get("id") for r in data_of(payload).get("resources", [])]
    check(status == 200 and res_id in ids and "resource:res_acme_handbook" in ids
          and "resource:res_acme_restricted" not in ids and "resource:res_globex_salary" not in ids,
          "alice's resource list is NGAC-filtered", payload)
    status, payload = api("DELETE", f"/resources/{res_id}", token=carol)
    check(status == 200 and data_of(payload).get("deleted") is True, "tenant admin deletes resource", payload)
    status, payload = api("GET", f"/resources/{res_id}", token=carol)
    check(status == 404 and error_code(payload) == "resource_not_found", "deleted resource returns 404", payload)
    status, payload = api("GET", f"/ngac/nodes/{res_node.split(':')[1]}", token=carol)
    check(status == 404, "resource delete also removes paired object node", payload)
    status, payload = api("GET", f"/history/resource/{res_key}", token=carol)
    deleted_history = data_of(payload)
    deleted_revisions = deleted_history.get("revisions", [])
    check(status == 200 and bool(deleted_revisions) and deleted_revisions[-1].get("action") == "DELETE"
          and deleted_history.get("current") is None and deleted_history.get("snapshot") is None,
          "deleted resource retains history while current and latest snapshot are empty", payload)
    predelete_revision = next((r for r in reversed(deleted_revisions) if r.get("action") == "UPDATE"), {})
    if predelete_revision:
        at = urllib.parse.quote(predelete_revision["snapshot_at"], safe="")
        status, payload = api("GET", f"/history/resource/{res_key}?at={at}", token=carol)
        check(status == 200 and data_of(payload).get("snapshot", {}).get("content") == "v2",
              "VERSION still reads the pre-deletion resource state", payload)
    status, payload = api("GET", "/ngac/graph?tenant=acme", token=carol)
    check(status == 200 and not any(e.get("in") == res_node or e.get("out") == res_node
                                    for e in data_of(payload).get("govern", [])),
          "resource cleanup event removes its lightweight governance edge", payload)

    status, payload = api("POST", "/resources", {"title": "bad oa", "oa": "node:obj_acme_handbook"}, carol)
    check(status == 400 and error_code(payload) == "oa_required", "resource creation requires an OA node", payload)
    status, payload = api("POST", "/resources", {"title": "missing oa"}, carol)
    check(status == 404 and error_code(payload) == "node_not_found", "resource creation rejects unknown OA", payload)

    # Member with write on docs can create; object delete permission still absent.
    status, payload = api("POST", "/resources", {"title": f"Alice Doc {run}", "oa": "node:oa_acme_docs"}, alice)
    alice_res = data_of(payload).get("resource", {}).get("id")
    check(status == 201 and isinstance(alice_res, str), "alice can create resource in OA where she has write", payload)
    if isinstance(alice_res, str):
        check(api("DELETE", f"/resources/{alice_res}", token=alice)[0] == 403, "alice still cannot delete her resource")
        status, payload = api("DELETE", f"/resources/{alice_res}", token=carol)
        check(status == 200, "tenant admin can clean up alice's resource", payload)

    status, payload = api("POST", "/resources", {"title": f"Globex E2E {run}", "oa": "node:oa_globex_general"}, eve)
    globex_res = data_of(payload).get("resource", {}).get("id")
    check(status == 201 and isinstance(globex_res, str), "Globex admin creates resource in own tenant", payload)
    if isinstance(globex_res, str):
        check(api("GET", f"/resources/{globex_res}", token=dave)[0] == 200, "Globex member reads Globex general resource")
        check(api("GET", f"/resources/{globex_res}", token=carol)[0] == 403, "Acme tenant admin cannot read Globex resource")
        status, payload = api("GET", "/resources", token=carol)
        ids = [r.get("id") for r in data_of(payload).get("resources", [])]
        check(globex_res not in ids, "Globex resource does not leak into Acme list")
        check(api("DELETE", f"/resources/{globex_res}", token=eve)[0] == 200, "Globex admin cleans up resource")

    # Shared group resource and list scoping.
    check(api("GET", "/resources/res_nova_shared", token=alice)[0] == 200, "Acme user reads group shared resource")
    check(api("GET", "/resources/res_nova_shared", token=dave)[0] == 200, "Globex user reads group shared resource")
    check(api("GET", "/resources/res_nova_shared", token=grace)[0] == 200, "group admin reads group shared resource")
    status, payload = api("GET", "/resources", token=grace)
    ids = [r.get("id") for r in data_of(payload).get("resources", [])]
    check(status == 200 and "resource:res_nova_shared" in ids
          and "resource:res_acme_handbook" not in ids and "resource:res_globex_salary" not in ids,
          "group admin resource list is scoped to group-owned resources", payload)
    status, payload = api("GET", "/resources", token=superadmin)
    ids = [r.get("id") for r in data_of(payload).get("resources", [])]
    check(status == 200 and {"resource:res_acme_handbook", "resource:res_acme_restricted",
                             "resource:res_globex_salary", "resource:res_nova_shared"}.issubset(set(ids)),
          "platform superadmin resource list spans all tenants", payload)

    # ------------------------------------------------------------------ search
    section("Full-text search over scoped resources")

    status, payload = api("GET", "/search?q=handbook", token=alice)
    hits = data_of(payload).get("results", [])
    check(status == 200 and any(h.get("id") == "resource:res_acme_handbook" for h in hits)
          and all(isinstance(h.get("score"), (int, float)) for h in hits),
          "member finds a scoped document by full-text with a BM25 score", payload)

    status, payload = api("GET", "/search?q=" + urllib.parse.quote("产品手册"), token=alice)
    hits = data_of(payload).get("results", [])
    check(status == 200 and any(h.get("id") == "resource:res_acme_handbook" for h in hits),
          "CJK substring matches through the ngram analyzer", payload)

    status, payload = api("GET", "/search?q=salary", token=carol)
    ids = {h.get("id") for h in data_of(payload).get("results", [])}
    check(status == 200 and ids == {"resource:res_acme_salary"},
          "tenant admin search is scoped to the own tenant", payload)

    status, payload = api("GET", "/search?q=salary", token=superadmin)
    ids = {h.get("id") for h in data_of(payload).get("results", [])}
    check(status == 200 and {"resource:res_acme_salary", "resource:res_globex_salary"} <= ids,
          "platform superadmin search spans tenants", payload)

    status, payload = api("GET", "/search?q=runbook", token=carol)
    check(status == 200 and data_of(payload).get("count") == 0,
          "search never leaks another tenant's document", payload)

    status, payload = api("GET", "/search?q=handbook", token=bob)
    check(status == 200 and data_of(payload).get("count") == 0,
          "NGAC prohibition removes a full-text hit the caller may not read", payload)

    status, payload = api("GET", "/search?q=a", token=alice)
    check(status == 400 and error_code(payload) == "invalid_search_query", "search rejects a one-character query", payload)
    status, payload = api("GET", "/search?q=handbook&limit=99", token=alice)
    check(status == 400 and error_code(payload) == "invalid_search_limit", "search rejects an out-of-range limit", payload)
    status, payload = api("GET", "/search?q=handbook&tenant=globex", token=alice)
    check(status == 200 and data_of(payload).get("count") == 0,
          "explicit tenant scope overrides the caller's own tenant", payload)
    status, payload = api("GET", "/search?q=handbook&tenant=nope", token=alice)
    check(status == 404 and error_code(payload) == "tenant_not_found", "search rejects an unknown tenant", payload)
    status, payload = api("GET", "/search?q=handbook&tenant=acme", token=carol)
    check(status == 200 and data_of(payload).get("count") >= 1, "search accepts an explicit own-tenant scope", payload)

    # Search must follow writes without a reindex step.
    status, payload = api("POST", "/resources",
                          {"title": f"Searchable {run}", "content": "zebra quarterly 预算说明", "oa": "node:oa_acme_docs", "tenant": "acme"},
                          carol)
    search_res = data_of(payload).get("resource", {}).get("id")
    check(status == 201 and isinstance(search_res, str), "resource created for the search round-trip", payload)
    status, payload = api("GET", "/search?q=zebra", token=carol)
    check(status == 200 and any(h.get("id") == search_res for h in data_of(payload).get("results", [])),
          "a freshly written resource is searchable immediately", payload)
    if isinstance(search_res, str):
        status, payload = api("PATCH", f"/resources/{search_res}", {"content": "giraffe revised"}, carol)
        check(status == 200, "search fixture resource is updated", payload)
        status_old, payload_old = api("GET", "/search?q=zebra", token=carol)
        status_new, payload_new = api("GET", "/search?q=giraffe", token=carol)
        check(status_old == 200 and status_new == 200
              and data_of(payload_old).get("count") == 0
              and any(h.get("id") == search_res for h in data_of(payload_new).get("results", [])),
              "search_text follows content updates", {"before": payload_old, "after": payload_new})
        check(api("DELETE", f"/resources/{search_res}", token=carol)[0] == 200, "search fixture resource is deleted")
        status, payload = api("GET", "/search?q=giraffe", token=carol)
        check(status == 200 and data_of(payload).get("count") == 0,
              "deleted resources drop out of the index", payload)

    # ------------------------------------------------------------------ typed tags
    section("Typed tag registry, recursive validation, interfaces and selectors")

    def put_tag(token: str, table: str, entity_id: str, key: str, value: object = None,
                include_value: bool = True) -> tuple[int, object]:
        body = {"value": value} if include_value else {}
        return api("PUT", f"/tags/entity/{table}/{entity_id}/{key}", body, token)

    status, payload = api("GET", "/tags/types", token=alice)
    types = data_of(payload).get("types", [])
    check(status == 200 and len(types) == 10
          and {t.get("kind") for t in types} == {"record", "variant", "enum", "flags", "union", "list", "option", "tuple", "map", "alias"},
          "authenticated user can read all ten immutable named tag types", payload)
    check(all(t.get("kind") != "result" for t in types), "tag type registry contains no result type", types)
    status, payload = api("GET", "/tags/definitions?table=resource", token=alice)
    defs = data_of(payload).get("definitions", [])
    check(status == 200 and any(d.get("key") == "environment" for d in defs)
          and all(d.get("key") != "capabilities" for d in defs),
          "tag definition list filters by target and includes wildcard definitions", payload)
    status, payload = api("GET", "/tags/entity/resource/res_acme_handbook", token=alice)
    handbook_tags = data_of(payload).get("tags", [])
    check(status == 200 and len(handbook_tags) == 11
          and len(data_of(payload).get("interfaces", [])) == 1,
          "resource reader sees its typed tags and attached interface", payload)
    status, payload = api("GET", "/tags/entity/resource/res_globex_runbook", token=carol)
    check(status == 403, "Acme admin cannot read Globex resource tags", payload)
    status, payload = api("GET", "/tags/entity/node/u_alice", token=alice)
    check(status == 200 and {t.get("key") for t in data_of(payload).get("tags", [])} == {"capabilities", "nickname"},
          "user can read tags on their own NGAC user node", payload)

    # Registry writes are platform-only; unsupported types are rejected before storage.
    status, payload = api("POST", "/tags/types", {
        "namespace": "e2e", "name": f"bad_{run}", "version": 1, "kind": "result", "definition": {},
    }, superadmin)
    check(status == 400 and error_code(payload) == "unsupported_tag_type", "result type is rejected", payload)
    status, payload = api("POST", "/tags/types", {
        "namespace": "e2e", "name": f"bad_{run}", "version": 1, "kind": "record",
        "definition": {"fields": [{"name": "nested", "type": "result", "required": True}]},
    }, superadmin)
    check(status == 400 and error_code(payload) == "invalid_tag_schema", "nested result type reference is rejected", payload)
    status, payload = api("POST", "/tags/definitions", {
        "key": f"e2e_int_{run}", "type": "int", "applies_to": ["resource"],
    }, superadmin)
    check(status == 400 and error_code(payload) == "unsupported_tag_primitive", "int is not an allowed primitive", payload)
    status, payload = api("POST", "/tags/definitions", {
        "key": f"e2e_denied_{run}", "type": "str", "applies_to": ["resource"],
    }, carol)
    check(status == 403, "tenant admin cannot register global tag definitions", payload)

    type_name = f"payload_{run}"
    type_id = f"tag_type:e2e_{type_name}_1"
    tag_key = f"e2e_tag_{run}"
    record_body = {
        "namespace": "e2e", "name": type_name, "version": 1, "kind": "record",
        "definition": {"fields": [
            {"name": "environment", "type": "str", "required": True},
            {"name": "replicas", "type": "float", "required": True},
            {"name": "owner", "type": "str", "required": False},
        ]},
    }
    status, payload = api("POST", "/tags/types", record_body, superadmin)
    check(status == 201 and data_of(payload).get("id") == type_id
          and data_of(payload).get("ref") == f"e2e:{type_name}@1",
          "platform admin registers an immutable record type", payload)
    status, payload = api("POST", "/tags/types", record_body, superadmin)
    check(status == 409 and error_code(payload) == "tag_type_exists", "duplicate immutable type version returns 409", payload)
    status, payload = api("POST", "/tags/definitions", {
        "key": tag_key, "type": type_id, "applies_to": ["resource"], "description": "E2E typed record",
    }, superadmin)
    check(status == 201 and data_of(payload).get("type_ref") == type_id,
          "platform admin registers a tag bound to the named type", payload)

    status, payload = put_tag(carol, "resource", "res_acme_handbook", tag_key,
                              {"environment": "prod", "replicas": 2, "owner": "qa"})
    check(status == 201 and data_of(payload).get("type_version") == 1
          and data_of(payload).get("value", {}).get("replicas") == 2,
          "tenant admin binds a valid record and pins its type version", payload)
    status, payload = put_tag(carol, "resource", "res_acme_handbook", tag_key,
                              {"environment": "prod", "replicas": 3})
    check(status == 200 and "owner" not in data_of(payload).get("value", {}),
          "record update accepts an omitted optional field", payload)
    status, payload = put_tag(carol, "resource", "res_acme_handbook", tag_key,
                              {"environment": "prod", "replicas": "three"})
    check(status == 400 and error_code(payload) == "tag_type_mismatch"
          and payload.get("error", {}).get("details", {}).get("path") == "replicas",
          "record validator reports the nested float mismatch path", payload)
    status, payload = put_tag(carol, "resource", "res_acme_handbook", tag_key,
                              {"environment": "prod", "replicas": 2, "unknown": True})
    check(status == 400 and payload.get("error", {}).get("details", {}).get("code") == "unknown_record_field",
          "record validator rejects undeclared fields", payload)
    status, payload = put_tag(carol, "resource", "res_acme_handbook", tag_key, {"replicas": 2})
    check(status == 400 and payload.get("error", {}).get("details", {}).get("code") == "required_field",
          "record validator rejects a missing required field", payload)
    status, payload = put_tag(alice, "resource", "res_acme_handbook", tag_key,
                              {"environment": "prod", "replicas": 2})
    check(status == 403, "regular member cannot modify resource tags", payload)

    # Primitive values: str / float / bool only. JSON integers are valid floats.
    status, payload = put_tag(carol, "resource", "res_acme_handbook", "weight", 2)
    check(status == 200 and data_of(payload).get("value_float") == 2.0
          and data_of(payload).get("value_kind") == "float",
          "float tag accepts a JSON integer and stores a float projection", payload)
    status, payload = put_tag(carol, "resource", "res_acme_handbook", "active_flag", "true")
    check(status == 400 and payload.get("error", {}).get("details", {}).get("code") == "expected_bool",
          "bool tag rejects a string", payload)
    status, payload = put_tag(carol, "resource", "res_acme_handbook", "active_flag", False)
    check(status == 200 and data_of(payload).get("value_bool") is False, "bool tag stores false without dropping it", payload)
    status, payload = put_tag(carol, "resource", "res_acme_handbook", "environment", None, include_value=False)
    check(status == 200 and data_of(payload).get("value") == "dev",
          "omitted primitive value uses the tag-definition default", payload)
    put_tag(carol, "resource", "res_acme_handbook", "environment", "prod")

    # Enum, adjacent-tagged variant, flags, list, option, tuple, map, union and alias.
    status, payload = put_tag(carol, "resource", "res_acme_handbook", "region", "hangzhou")
    check(status == 400 and payload.get("error", {}).get("details", {}).get("code") == "invalid_enum_case",
          "enum rejects an undeclared case", payload)
    status, payload = put_tag(carol, "resource", "res_acme_handbook", "release",
                              {"case": "beta", "value": {"environment": "beta", "replicas": 1}})
    check(status == 200 and data_of(payload).get("variant_case") == "beta",
          "variant validates a nested named-record payload", payload)
    status, payload = put_tag(carol, "resource", "res_acme_handbook", "release",
                              {"case": "retired", "value": "unexpected"})
    check(status == 400 and payload.get("error", {}).get("details", {}).get("code") == "unexpected_variant_payload",
          "variant rejects a payload for a payload-less case", payload)
    put_tag(carol, "resource", "res_acme_handbook", "release", {"case": "stable", "value": "2026.12"})

    flags_key = f"e2e_flags_{run}"
    status, payload = api("POST", "/tags/definitions", {
        "key": flags_key, "type": "tag_type:core_capabilities_1",
        "applies_to": ["node"], "merge_strategy": "replace",
    }, superadmin)
    check(status == 201, "platform admin registers a replace-strategy flags definition", payload)
    status, payload = put_tag(carol, "node", "u_alice", flags_key, ["read", "read"])
    check(status == 400 and payload.get("error", {}).get("details", {}).get("code") == "invalid_flags",
          "flags replace validation rejects duplicate names before merging", payload)
    status, payload = put_tag(carol, "node", "u_alice", "capabilities", ["execute"])
    check(status == 200 and set(data_of(payload).get("value", [])) == {"read", "write", "execute"},
          "flags union merge preserves existing names and adds execute", payload)
    status, payload = put_tag(carol, "resource", "res_acme_handbook", "endpoints", ["https://status.acme.example"])
    check(status == 200 and len(data_of(payload).get("value", [])) == 2,
          "list append merge adds a new endpoint", payload)
    status, payload = put_tag(carol, "resource", "res_acme_handbook", "endpoints", ["https://bad.example", 4])
    check(status == 400 and payload.get("error", {}).get("details", {}).get("code") == "expected_str",
          "list validates every item", payload)
    status, payload = put_tag(carol, "node", "u_alice", "nickname", None)
    check(status == 200 and data_of(payload).get("value") is None
          and data_of(payload).get("value_kind") == "none",
          "option<str> distinguishes explicit null from an omitted value", payload)
    status, payload = put_tag(carol, "resource", "res_acme_handbook", "health_endpoint", ["/ready"])
    check(status == 400 and payload.get("error", {}).get("details", {}).get("code") == "invalid_tuple",
          "tuple rejects the wrong arity", payload)
    status, payload = put_tag(carol, "resource", "res_acme_handbook", "health_endpoint", ["/ready", 201])
    check(status == 200 and data_of(payload).get("value") == ["/ready", 201],
          "tuple accepts str/float items in declared positions", payload)
    status, payload = put_tag(carol, "resource", "res_acme_handbook", "thresholds", {"latency_ms": "fast"})
    check(status == 400 and payload.get("error", {}).get("details", {}).get("path") == "latency_ms",
          "map validator reports the failing string key", payload)
    status, payload = put_tag(carol, "resource", "res_acme_handbook", "thresholds", {"latency_ms": 250})
    check(status == 200 and data_of(payload).get("value", {}).get("latency_ms") == 250,
          "map accepts numeric values for arbitrary string keys", payload)
    status, payload = put_tag(carol, "resource", "res_acme_handbook", "external_id", True)
    check(status == 400 and payload.get("error", {}).get("details", {}).get("code") == "no_union_match",
          "untagged union rejects a value matching no case", payload)
    status, payload = put_tag(carol, "resource", "res_acme_handbook", "external_id", 42)
    check(status == 200 and data_of(payload).get("value") == 42,
          "untagged union accepts its float case for a JSON number", payload)
    status, payload = put_tag(carol, "resource", "res_acme_handbook", "resource_alias", 42)
    check(status == 400 and payload.get("error", {}).get("details", {}).get("code") == "expected_str",
          "alias delegates validation to str", payload)

    # Permission-filtered selectors (before later interface tests add more env values).
    status, payload = api("POST", "/tags/query", {"key": "environment", "value": "prod", "table": "resource"}, carol)
    carol_env = {m.get("entity") for m in data_of(payload).get("matches", [])}
    check(status == 200 and carol_env == {"resource:res_acme_handbook", "resource:res_nova_shared"},
          "tenant selector returns only resources readable by that tenant admin", payload)
    status, payload = api("POST", "/tags/query", {"key": "environment", "value": "prod", "table": "resource"}, superadmin)
    super_env = {m.get("entity") for m in data_of(payload).get("matches", [])}
    check(status == 200 and "resource:res_globex_runbook" in super_env and len(super_env) == 3,
          "platform selector spans tenants", payload)
    status, payload = api("POST", "/tags/query", {"key": "environment", "value": "prod", "table": "resource"}, alice)
    alice_env = {m.get("entity") for m in data_of(payload).get("matches", [])}
    check(status == 200 and alice_env == carol_env,
          "regular member selector applies NGAC resource readability", payload)
    status, payload = api("POST", "/tags/query", {"key": "capabilities", "op": "contains", "value": "execute", "table": "node"}, alice)
    check(status == 200 and {m.get("entity") for m in data_of(payload).get("matches", [])} == {"node:u_alice"},
          "contains selector works with stable flag names", payload)
    status, payload = api("POST", "/tags/query", {"key": "release", "case": "stable", "op": "exists"}, alice)
    check(status == 200 and data_of(payload).get("count") == 1,
          "variant case selector uses the projected variant_case field", payload)
    status, payload = api("POST", "/tags/query", {"key": "weight", "op": "gte", "value": 2}, alice)
    check(status == 200 and data_of(payload).get("count") == 1, "numeric selector supports gte", payload)
    status, payload = api("POST", "/tags/query", {"key": "weight", "op": "unknown", "value": 2}, alice)
    check(status == 400 and error_code(payload) == "invalid_tag_operator", "selector rejects unknown operators", payload)

    # Interface preflight, default materialization, duplicate/detach semantics.
    status, payload = api("POST", "/tags/entity/resource/res_acme_restricted/interface",
                          {"interface": "tag_interface:core_managed_resource_1"}, carol)
    check(status == 422 and error_code(payload) == "interface_incomplete"
          and payload.get("error", {}).get("details", {}).get("missing") == ["region"],
          "interface attach reports required tags missing after defaults", payload)
    status, payload = api("GET", "/tags/entity/resource/res_acme_restricted", token=carol)
    check(status == 200 and data_of(payload).get("tags") == [],
          "failed interface preflight does not partially materialize defaults", payload)
    put_tag(carol, "resource", "res_acme_restricted", "region", "beijing")
    status, payload = api("POST", "/tags/entity/resource/res_acme_restricted/interface",
                          {"interface": "tag_interface:core_managed_resource_1"}, carol)
    attached_tags = {t.get("key"): t.get("value") for t in data_of(payload).get("tags", [])}
    check(status == 201 and attached_tags.get("environment") == "prod" and attached_tags.get("region") == "beijing",
          "interface attach fills defaults while preserving explicit tags", payload)
    status, payload = api("POST", "/tags/entity/resource/res_acme_restricted/interface",
                          {"interface": "tag_interface:core_managed_resource_1"}, carol)
    check(status == 409 and error_code(payload) == "entity_interface_exists", "duplicate interface attachment returns 409", payload)
    status, payload = api("DELETE", "/tags/entity/resource/res_acme_restricted/interface/core_managed_resource_1", token=carol)
    check(status == 200 and data_of(payload).get("deleted") is True, "interface detach succeeds", payload)
    status, payload = api("GET", "/tags/entity/resource/res_acme_restricted", token=carol)
    check(status == 200 and data_of(payload).get("interfaces") == [] and len(data_of(payload).get("tags", [])) == 2,
          "detach preserves the entity's tag values", payload)

    # Exercise interface registration through the API as well as seed interfaces.
    interface_id = f"e2e_interface_{run}_1"
    status, payload = api("POST", "/tags/interfaces", {
        "namespace": "e2e", "name": f"interface_{run}", "version": 1, "applies_to": ["resource"],
        "requires": [
            {"key": tag_key, "required": True,
             "default_value": {"environment": "interface", "replicas": 1}},
            {"key": "environment", "required": True, "default_value": "staging"},
        ],
    }, superadmin)
    check(status == 201 and data_of(payload).get("id") == f"tag_interface:{interface_id}",
          "platform admin registers an interface with typed defaults", payload)
    status, payload = api("POST", "/tags/entity/resource/res_acme_salary/interface",
                          {"interface": interface_id}, carol)
    salary_tags = {t.get("key"): t.get("value") for t in data_of(payload).get("tags", [])}
    check(status == 201 and salary_tags.get("environment") == "staging"
          and salary_tags.get(tag_key, {}).get("environment") == "interface",
          "runtime interface materializes both record and primitive defaults", payload)
    if status == 201:
        api("DELETE", f"/tags/entity/resource/res_acme_salary/interface/{interface_id}", token=carol)
        api("DELETE", f"/tags/entity/resource/res_acme_salary/{tag_key}", token=carol)

    status, payload = api("DELETE", f"/tags/entity/resource/res_acme_handbook/{tag_key}", token=carol)
    check(status == 200 and data_of(payload).get("deleted") is True, "tenant admin deletes an entity tag value", payload)
    status, payload = api("DELETE", f"/tags/entity/resource/res_acme_handbook/{tag_key}", token=carol)
    check(status == 404 and error_code(payload) == "entity_tag_not_found", "deleting a missing entity tag returns 404", payload)

    # ------------------------------------------------------------------ admin provisioning
    section("Administration, tenant/group provisioning and admin boundaries")

    group_slug = f"e2e_grp_{run}"
    status, payload = api("POST", "/admin/groups", {"slug": group_slug, "name": "E2E Group"}, superadmin)
    bnodes = data_of(payload).get("bootstrap_nodes", [])
    check(status == 201 and data_of(payload).get("group", {}).get("id") == f"group:{group_slug}"
          and f"node:pc_group_{group_slug}" in bnodes and f"node:ua_group_{group_slug}_admin" in bnodes,
          "platform superadmin creates a group with bootstrap NGAC nodes", payload)
    status, payload = api("POST", "/admin/groups", {"slug": group_slug}, superadmin)
    check(status == 409 and error_code(payload) == "group_exists", "duplicate group returns 409", payload)
    status, payload = api("POST", "/admin/groups", {"slug": f"bad_{run}"}, carol)
    check(status == 403, "tenant admin cannot create groups", payload)
    status, payload = api("POST", "/admin/groups", {"slug": "Bad Slug!"}, superadmin)
    check(status == 400 and error_code(payload) == "invalid_slug", "invalid group slug returns 400", payload)

    tenant_slug = f"e2e_ten_{run}"
    status, payload = api("POST", "/admin/tenants", {"slug": tenant_slug, "name": "E2E Tenant", "group": group_slug}, superadmin)
    data = data_of(payload)
    bnodes = data.get("bootstrap_nodes", [])
    check(status == 201 and data.get("tenant", {}).get("group") == f"group:{group_slug}"
          and f"node:ua_{tenant_slug}_admin" in bnodes and f"node:oa_{tenant_slug}_root" in bnodes,
          "platform superadmin creates a tenant with bootstrap policy nodes", payload)
    status, payload = api("POST", "/admin/tenants", {"slug": tenant_slug}, superadmin)
    check(status == 409 and error_code(payload) == "tenant_exists", "duplicate tenant returns 409", payload)
    status, payload = api("POST", "/admin/tenants", {"slug": f"e2e_deny_{run}"}, carol)
    check(status == 403, "tenant admin cannot create tenants", payload)

    status, payload = api("GET", "/admin/tenants", token=superadmin)
    tids = [t.get("id") for t in data_of(payload).get("tenants", [])]
    check(status == 200 and {f"tenant:{tenant_slug}", "tenant:acme", "tenant:globex"}.issubset(set(tids)),
          "superadmin lists tenants across all groups", payload)
    status, payload = api("GET", "/admin/tenants", token=carol)
    tids = [t.get("id") for t in data_of(payload).get("tenants", [])]
    check(status == 200 and tids == ["tenant:acme"], "tenant admin lists only own tenant", payload)
    status, payload = api("GET", "/admin/tenants", token=eve)
    tids = [t.get("id") for t in data_of(payload).get("tenants", [])]
    check(status == 200 and tids == ["tenant:globex"], "Globex admin lists only own tenant", payload)
    status, payload = api("GET", "/admin/tenants", token=grace)
    tids = [t.get("id") for t in data_of(payload).get("tenants", [])]
    check(status == 200 and "tenant:acme" in tids and "tenant:globex" in tids and f"tenant:{tenant_slug}" not in tids,
          "group admin lists tenants of own group only", payload)

    new_user = f"e2e_user_{run}"
    status, payload = api("POST", "/admin/users", {
        "username": new_user, "password": "E2eUser#123", "name": "E2E Admin",
        "tenant": tenant_slug, "uas": [f"node:ua_{tenant_slug}_admin"],
    }, superadmin)
    data = data_of(payload)
    check(status == 201 and data.get("username") == new_user and data.get("tenant") == f"tenant:{tenant_slug}"
          and data.get("node") == f"node:u_{new_user}" and data.get("uas") == [f"node:ua_{tenant_slug}_admin"],
          "superadmin provisions tenant admin user with UA assignment", payload)
    status, payload = api("POST", "/admin/users", {
        "username": new_user, "password": "E2eUser#123", "tenant": tenant_slug, "uas": [f"node:ua_{tenant_slug}_admin"],
    }, superadmin)
    check(status == 409 and error_code(payload) == "username_exists", "duplicate username returns 409", payload)

    status, payload = login(new_user, "E2eUser#123")
    new_user_token = access_from_signin(payload)
    check(status == 200 and isinstance(new_user_token, str) and new_user_token.count(".") == 2,
          "provisioned tenant admin can use native signin", payload)
    status, payload = api("GET", "/auth/me", token=new_user_token)
    ctx = data_of(payload).get("context", {})
    check(status == 200 and ctx.get("tenant_slug") == tenant_slug and ctx.get("platform_admin") is False,
          "provisioned user context is bound to new tenant", payload)

    status, payload = api("POST", "/resources", {"title": "New Tenant Root Doc", "oa": f"node:oa_{tenant_slug}_root"}, new_user_token)
    new_res = data_of(payload).get("resource", {}).get("id")
    check(status == 201 and isinstance(new_res, str), "new tenant admin can create resource in own root OA", payload)
    if isinstance(new_res, str):
        check(api("GET", f"/resources/{new_res}", token=new_user_token)[0] == 200, "new tenant admin can read own resource")
        check(api("GET", f"/resources/{new_res}", token=superadmin)[0] == 200
              and api("GET", f"/resources/{new_res}", token=carol)[0] == 403,
              "superadmin reads new tenant resource while Acme admin is denied")
        check(api("DELETE", f"/resources/{new_res}", token=new_user_token)[0] == 200, "new tenant admin deletes own resource")

    # Tenant admin may provision own users; cross-tenant provisioning is forbidden.
    own_user = f"e2e_member_{run}"
    status, payload = api("POST", "/admin/users", {
        "username": own_user, "password": "E2eUser#123", "name": "E2E Member",
        "tenant": tenant_slug, "uas": [f"node:ua_{tenant_slug}_member"],
    }, new_user_token)
    check(status == 201 and data_of(payload).get("tenant") == f"tenant:{tenant_slug}",
          "tenant admin can provision a member in own tenant", payload)
    status, payload = api("POST", "/admin/users", {
        "username": f"e2e_bad_{run}", "password": "E2eUser#123", "tenant": "globex",
        "uas": ["node:ua_globex_member"],
    }, carol)
    check(status == 403, "tenant admin cannot provision users into another tenant", payload)
    status, payload = api("POST", "/admin/users", {
        "username": f"e2e_bad2_{run}", "password": "E2eUser#123", "tenant": "acme",
        "uas": ["node:ua_missing"],
    }, carol)
    check(status == 404 and error_code(payload) == "node_not_found", "user provisioning validates UA targets", payload)

    # Superadmin cross-tenant resource/node management.
    status, payload = api("POST", "/ngac/nodes", {"kind": "ua", "id": f"ua_super_{run}", "tenant": "globex", "name": "Super Created"}, superadmin)
    super_node = f"node:ua_super_{run}"
    check(status == 201 and data_of(payload).get("tenant") == "tenant:globex", "superadmin can create nodes in any tenant", payload)
    if status == 201:
        check(api("DELETE", f"/ngac/nodes/ua_super_{run}", token=superadmin)[0] == 200, "superadmin can delete cross-tenant node")

    # ------------------------------------------------------- datetime / record
    section("Tag scalars: datetime and record references")

    def written_tag(payload: object) -> dict:
        """Write endpoints return the saved tag either at data.tag or at data."""
        data = data_of(payload)
        tag = data.get("tag") if isinstance(data, dict) else None
        return tag if isinstance(tag, dict) else (data if isinstance(data, dict) else {})

    def failure_detail(payload: object) -> dict:
        error = payload.get("error") if isinstance(payload, dict) else None
        details = error.get("details") if isinstance(error, dict) else None
        return details if isinstance(details, dict) else {}

    dt_key = f"e2e_dt_{run}"
    status, payload = api("POST", "/tags/definitions", {
        "key": dt_key, "type": "datetime", "applies_to": ["resource"],
    }, superadmin)
    check(status == 201, "platform admin can register a datetime tag definition", payload)

    status, payload = put_tag(carol, "resource", "res_acme_handbook", dt_key, "2026-03-01T08:30:00Z")
    dt_tag = written_tag(payload)
    check(status in (200, 201) and dt_tag.get("value_kind") == "datetime"
          and str(dt_tag.get("value_time", "")).startswith("2026-03-01"),
          "datetime tag stores a scalar datetime and projects value_time", payload)

    status, payload = put_tag(carol, "resource", "res_acme_handbook", dt_key, "not-a-date")
    check(status == 400 and error_code(payload) == "tag_type_mismatch"
          and failure_detail(payload).get("code") == "expected_datetime",
          "datetime tag rejects a non-RFC3339 string", payload)

    status, payload = api("POST", "/tags/query", {
        "key": dt_key, "op": "gte", "value": "2026-01-01T00:00:00Z",
    }, carol)
    check(status == 200 and data_of(payload).get("count") == 1,
          "datetime tags take part in range selectors", payload)

    ref_key = f"e2e_ref_{run}"
    status, payload = api("POST", "/tags/definitions", {
        "key": ref_key, "type": "record<app_user>", "applies_to": ["resource"],
    }, superadmin)
    check(status == 201, "platform admin can register a record<app_user> tag definition", payload)

    status, payload = put_tag(carol, "resource", "res_acme_handbook", ref_key, "app_user:alice")
    ref_tag = written_tag(payload)
    check(status in (200, 201) and ref_tag.get("value_kind") == "ref"
          and ref_tag.get("value_ref") == "app_user:alice",
          "record tag stores the reference and projects value_ref", payload)

    status, payload = put_tag(carol, "resource", "res_acme_handbook", ref_key, "resource:res_acme_salary")
    check(status == 400 and error_code(payload) == "tag_type_mismatch"
          and failure_detail(payload).get("code") == "record_table_mismatch",
          "record<app_user> rejects a reference to another table", payload)

    # JSON can only carry a reference the server can resolve; a dangling key stays a
    # plain string and is refused, so no tag can point at a missing row by accident.
    status, payload = put_tag(carol, "resource", "res_acme_handbook", ref_key, "app_user:not-there")
    check(status == 400 and failure_detail(payload).get("code") == "expected_record_ref",
          "record tag refuses a reference that does not resolve to a record", payload)

    status, payload = api("POST", "/tags/definitions", {
        "key": f"e2e_badref_{run}", "type": "record<NotAtable>", "applies_to": ["resource"],
    }, superadmin)
    check(status == 400 and error_code(payload) == "unsupported_tag_primitive",
          "record<...> requires a lowercase table name", payload)

    # ------------------------------------------------------------ bounded range
    section("Tag scalars: bounded range<min,max>")

    range_key = f"e2e_range_{run}"
    status, payload = api("POST", "/tags/definitions", {
        "key": range_key, "type": "range<0,1>", "applies_to": ["resource"],
    }, superadmin)
    check(status == 201, "platform admin can register a bounded range tag definition", payload)

    status, payload = put_tag(carol, "resource", "res_acme_handbook", range_key, 0.42)
    range_tag = written_tag(payload)
    check(status in (200, 201) and range_tag.get("value_kind") == "range"
          and abs(float(range_tag.get("value_float", -1)) - 0.42) < 1e-9,
          "range tag stores a bounded number, kind range, and projects value_float", payload)

    status, payload = put_tag(carol, "resource", "res_acme_handbook", range_key, 1)
    check(status in (200, 201) and float(written_tag(payload).get("value_float", -1)) == 1.0,
          "range bounds are inclusive at the maximum", payload)

    status, payload = put_tag(carol, "resource", "res_acme_handbook", range_key, 1.2)
    check(status == 400 and failure_detail(payload).get("code") == "range_above_maximum",
          "range tag rejects a number above the maximum", payload)

    status, payload = put_tag(carol, "resource", "res_acme_handbook", range_key, -0.1)
    check(status == 400 and failure_detail(payload).get("code") == "range_below_minimum",
          "range tag rejects a number below the minimum", payload)

    status, payload = put_tag(carol, "resource", "res_acme_handbook", range_key, "0.5")
    check(status == 400 and failure_detail(payload).get("code") == "expected_range",
          "range tag rejects a non-numeric value", payload)

    # Restore the in-bounds value; the rejected writes above left the last good one.
    put_tag(carol, "resource", "res_acme_handbook", range_key, 0.42)
    status, payload = api("POST", "/tags/query", {
        "key": range_key, "op": "lte", "value": 0.5,
    }, carol)
    check(status == 200 and data_of(payload).get("count") == 1,
          "range tags take part in value_float selectors", payload)

    status, payload = api("POST", "/tags/definitions", {
        "key": f"e2e_badrange_{run}", "type": "range<0,1,2>", "applies_to": ["resource"],
    }, superadmin)
    check(status == 400 and error_code(payload) == "unsupported_tag_primitive",
          "range<...> accepts exactly two numeric bounds", payload)

    # ------------------------------------------------ tag type lifecycle
    section("Tag type lifecycle: deprecate, preserve and migrate")

    lifecycle_name = f"lifecycle_{run}"
    lifecycle_v1 = f"tag_type:e2e_{lifecycle_name}_1"
    lifecycle_v2 = f"tag_type:e2e_{lifecycle_name}_2"
    lifecycle_key = f"e2e_lifecycle_{run}"
    for version, cases in ((1, ["draft", "active", "retired"]), (2, ["draft", "live", "retired"])):
        status, payload = api("POST", "/tags/types", {
            "namespace": "e2e", "name": lifecycle_name, "version": version,
            "kind": "enum", "definition": {"cases": cases},
        }, superadmin)
        check(status == 201 and data_of(payload).get("status") == "active",
              f"register active lifecycle enum v{version}", payload)
    lifecycle_alias = f"tag_type:e2e_{lifecycle_name}_alias_1"
    status, payload = api("POST", "/tags/types", {
        "namespace": "e2e", "name": f"{lifecycle_name}_alias", "version": 1,
        "kind": "alias", "definition": {"type": lifecycle_v1},
    }, superadmin)
    check(status == 201, "register an active package that depends on lifecycle v1", payload)
    status, payload = api("POST", "/tags/definitions", {
        "key": lifecycle_key, "type": lifecycle_v1, "applies_to": ["resource"],
        "default_value": "draft",
    }, superadmin)
    check(status == 201, "register a definition with a legacy-type default", payload)
    status, payload = put_tag(carol, "resource", "res_acme_handbook", lifecycle_key, "active")
    check(status == 201 and data_of(payload).get("type_ref") == lifecycle_v1,
          "write an old value before deprecation", payload)

    type_path = lifecycle_v1.split(":", 1)[1]
    status, payload = api("DELETE", f"/tags/types/{type_path}", token=superadmin)
    check(status == 405 and error_code(payload) == "tag_type_delete_forbidden",
          "physical type deletion is refused and points to deprecation", payload)
    status, payload = api("POST", f"/tags/types/{type_path}/deprecate", {"reason": "tenant attempt"}, carol)
    check(status == 403, "tenant admin cannot deprecate a global tag type", payload)
    status, payload = api("POST", f"/tags/types/{type_path}/deprecate", {"reason": "has dependent"}, superadmin)
    check(status == 409 and error_code(payload) == "tag_type_has_dependents",
          "deprecation refuses to strand an active named-type dependent", payload)
    alias_path = lifecycle_alias.split(":", 1)[1]
    status, payload = api("POST", f"/tags/types/{alias_path}/deprecate", {"reason": "superseded"}, superadmin)
    check(status == 200 and data_of(payload).get("type", {}).get("status") == "deprecated",
          "dependent package can be deprecated without deleting its schema", payload)
    status, payload = api("POST", f"/tags/types/{type_path}/deprecate", {
        "reason": "active renamed to live", "replacement": lifecycle_v2,
    }, superadmin)
    check(status == 200 and data_of(payload).get("type", {}).get("replaced_by") == lifecycle_v2,
          "deprecate v1 and declare active v2 as replacement", payload)

    status, payload = api("POST", "/tags/definitions", {
        "key": f"{lifecycle_key}_new", "type": lifecycle_v1, "applies_to": ["resource"],
    }, superadmin)
    check(status == 409 and error_code(payload) == "tag_type_deprecated",
          "new definitions cannot bind a deprecated type", payload)
    status, payload = api("POST", "/tags/types", {
        "namespace": "e2e", "name": f"{lifecycle_name}_bad_alias", "version": 1,
        "kind": "alias", "definition": {"type": lifecycle_v1},
    }, superadmin)
    check(status == 400 and error_code(payload) == "invalid_tag_schema",
          "new named schemas cannot reference a deprecated type", payload)
    status, payload = put_tag(carol, "resource", "res_acme_handbook", lifecycle_key, "retired")
    check(status == 409 and error_code(payload) == "tag_type_deprecated",
          "ordinary writes cannot update an old value through a deprecated definition", payload)
    status, payload = api("GET", "/tags/entity/resource/res_acme_handbook", token=alice)
    old_tag = next((t for t in data_of(payload).get("tags", []) if t.get("key") == lifecycle_key), {})
    check(status == 200 and old_tag.get("value") == "active" and old_tag.get("type_ref") == lifecycle_v1,
          "deprecated type and old value remain readable without revalidation", payload)

    status, payload = api("POST", f"/tags/types/{type_path}/migrate", {
        "target": lifecycle_v2, "value_map": {"active": "live"},
    }, carol)
    check(status == 403, "tenant admin cannot execute a global tag type migration", payload)
    status, payload = api("POST", f"/tags/types/{type_path}/migrate", {
        "target": lifecycle_v2, "value_map": {"active": "live"}, "dry_run": True,
    }, superadmin)
    check(status == 200 and data_of(payload).get("ready") is True
          and data_of(payload).get("values") == 1 and data_of(payload).get("changed") is False,
          "dry-run validates the whole migration without changing data", payload)
    status, payload = api("GET", "/tags/entity/resource/res_acme_handbook", token=alice)
    old_tag = next((t for t in data_of(payload).get("tags", []) if t.get("key") == lifecycle_key), {})
    check(old_tag.get("value") == "active" and old_tag.get("type_ref") == lifecycle_v1,
          "dry-run leaves the legacy relation untouched", payload)
    status, payload = api("POST", f"/tags/types/{type_path}/migrate", {
        "target": lifecycle_v2, "value_map": {"active": "live"},
    }, superadmin)
    check(status == 200 and data_of(payload).get("changed") is True
          and data_of(payload).get("migration", {}).get("status") == "completed",
          "execute an all-or-nothing enum rename migration", payload)
    status, payload = api("GET", "/tags/entity/resource/res_acme_handbook", token=alice)
    migrated_tag = next((t for t in data_of(payload).get("tags", []) if t.get("key") == lifecycle_key), {})
    check(status == 200 and migrated_tag.get("value") == "live"
          and migrated_tag.get("type_ref") == lifecycle_v2
          and migrated_tag.get("type_version") == 2
          and migrated_tag.get("migrated_from") == lifecycle_v1,
          "old relation now uses v2 and retains migration provenance", payload)
    status, payload = api("GET", "/tags/definitions", token=superadmin)
    migrated_def = next((d for d in data_of(payload).get("definitions", []) if d.get("key") == lifecycle_key), {})
    check(migrated_def.get("type_ref") == lifecycle_v2 and migrated_def.get("default_value") == "draft",
          "migration atomically rebinds the shared definition and preserves its valid default", payload)
    status, payload = put_tag(carol, "resource", "res_acme_handbook", lifecycle_key, "live")
    check(status == 200 and data_of(payload).get("value") == "live",
          "ordinary writes reopen after the definition migrates", payload)
    status, payload = put_tag(carol, "resource", "res_acme_handbook", lifecycle_key, "active")
    check(status == 400 and failure_detail(payload).get("code") == "invalid_enum_case",
          "the retired enum spelling is rejected after migration", payload)
    status, payload = api("GET", f"/tags/types/{type_path}/migrate", token=superadmin)
    check(status == 200 and data_of(payload).get("count") == 1
          and data_of(payload).get("migrations", [])[0].get("status") == "completed",
          "migration receipt is queryable for audit", payload)

    # Incompatible targets fail before any old row or definition is changed.
    incompatible_name = f"incompatible_{run}"
    incompatible_v1 = f"tag_type:e2e_{incompatible_name}_1"
    incompatible_v2 = f"tag_type:e2e_{incompatible_name}_2"
    for version, cases in ((1, ["old"]), (2, ["new"])):
        api("POST", "/tags/types", {
            "namespace": "e2e", "name": incompatible_name, "version": version,
            "kind": "enum", "definition": {"cases": cases},
        }, superadmin)
    incompatible_key = f"e2e_incompatible_{run}"
    api("POST", "/tags/definitions", {"key": incompatible_key, "type": incompatible_v1, "applies_to": ["resource"]}, superadmin)
    put_tag(carol, "resource", "res_acme_handbook", incompatible_key, "old")
    incompatible_path = incompatible_v1.split(":", 1)[1]
    api("POST", f"/tags/types/{incompatible_path}/deprecate", {"replacement": incompatible_v2}, superadmin)
    status, payload = api("POST", f"/tags/types/{incompatible_path}/migrate", {"target": incompatible_v2}, superadmin)
    check(status == 422 and error_code(payload) == "tag_migration_validation_failed",
          "an incompatible target aborts migration with actionable errors", payload)
    status, payload = api("GET", "/tags/entity/resource/res_acme_handbook", token=alice)
    incompatible_tag = next((t for t in data_of(payload).get("tags", []) if t.get("key") == incompatible_key), {})
    check(incompatible_tag.get("value") == "old" and incompatible_tag.get("type_ref") == incompatible_v1,
          "failed migration leaves every legacy value unchanged", payload)

    # --------------------------------------- DEFINE TYPE requests are typed specs
    section("Native type (DEFINE TYPE) requests carry structured specs")

    ddl_name = f"t_e2e_enum_{run}"
    ddl_body = "{ code: string, stage: 'low' | 'high' }"
    ddl_spec = {
        "kind": "object",
        "fields": {
            "code": {"kind": "scalar", "name": "string"},
            "stage": {"kind": "enum", "cases": ["low", "high"]},
        },
    }
    status, payload = api("POST", "/admin/types/requests", {
        "name": ddl_name, "spec": ddl_spec, "reason": "e2e structured spec",
    }, carol)
    request_row = data_of(payload).get("request", {})
    request_id = str(request_row.get("id", "")).split(":", 1)[-1]
    check(status == 201 and request_row.get("status") == "pending"
          and request_row.get("requested_tenant") == "tenant:acme"
          and request_row.get("body") == ddl_body
          and (request_row.get("spec") or {}).get("kind") == "object",
          "tenant admin files a spec request and the body is rendered in-database", payload)

    status, payload = api("POST", "/admin/types/requests", {
        "name": ddl_name, "spec": ddl_spec,
    }, carol)
    check(status == 409 and error_code(payload) == "ddl_request_duplicate",
          "a pending request for the same type name is refused", payload)

    status, payload = api("POST", "/admin/types/requests", {
        "name": f"t_bad_{run}", "body": "'a' | 'b'; REMOVE TABLE node",
    }, carol)
    check(status == 400 and error_code(payload) == "invalid_type_spec",
          "free-text SurrealQL is refused, so no statement can be smuggled in", payload)

    status, payload = api("POST", "/admin/types/requests", {
        "name": f"t_badkind_{run}", "spec": {"kind": "nope"},
    }, carol)
    check(status == 400 and error_code(payload) == "spec_unknown_kind",
          "an unknown spec kind is refused at request time", payload)

    status, payload = api("POST", "/admin/types/requests", {
        "name": f"t_badcase_{run}", "spec": {"kind": "enum", "cases": ["ok", "not ok"]},
    }, carol)
    check(status == 400 and error_code(payload) == "spec_bad_enum_case",
          "an enum case that is not an identifier is refused", payload)

    deep = {"kind": "scalar", "name": "string"}
    for _ in range(9):
        deep = {"kind": "array", "item": deep}
    status, payload = api("POST", "/admin/types/requests", {
        "name": f"t_deep_{run}", "spec": deep,
    }, carol)
    check(status == 400 and error_code(payload) == "spec_too_deep",
          "spec nesting is bounded, so rendering cost is bounded", payload)

    status, payload = api("POST", "/admin/types/requests", {
        "name": f"t_e2e_member_{run}", "spec": {"kind": "enum", "cases": ["a", "b"]},
    }, alice)
    check(status == 403, "a plain tenant member cannot file a native type request", payload)

    status, payload = api("GET", f"/admin/types/requests?status=pending", token=carol)
    own = data_of(payload).get("requests", [])
    check(status == 200 and all(r.get("requested_tenant") in (None, "tenant:acme") for r in own)
          and any(r.get("name") == ddl_name for r in own),
          "tenant admin only lists requests inside its own tenant", payload)

    status, payload = api("GET", "/admin/types/requests?status=pending", token=superadmin)
    every = data_of(payload).get("requests", [])
    check(status == 200
          and any(r.get("requested_tenant") == "tenant:acme" for r in every)
          and any(r.get("source") == "tag_type" and r.get("tag_type") for r in every),
          "platform admin lists every tenant plus auto-filed enum requests", payload)

    status, payload = api("POST", f"/admin/types/requests/{request_id}/approve", {"note": "ok"}, carol)
    check(status == 403, "tenant admin cannot approve its own native type request", payload)

    section("The mandatory WASM extension synchronously materializes an approved spec")
    status, payload = api("POST", f"/admin/types/requests/{request_id}/approve", {"note": "e2e"}, superadmin)
    approved = data_of(payload).get("request", {})
    check(status == 200 and approved.get("status") == "applied"
          and approved.get("approved_by") == "app_user:superadmin"
          and approved.get("applied_via") == "extension"
          and approved.get("applied_definition") == f"DEFINE TYPE OVERWRITE {ddl_name} AS {ddl_body};",
          "approval synchronously applies the spec through ext::ngac_ddl", payload)

    type_now = raw_sql(f"RETURN (INFO FOR DB).types.{ddl_name};", as_root=True)[0].get("result")
    check(isinstance(type_now, str) and "'low' | 'high'" in type_now and "code: string" in type_now,
          "the native composite type exists with the rendered members", type_now)

    forbidden = raw_sql(
        f"RETURN fn::ddl::apply_one({{ platform_admin: false }}, 'type_ddl:{request_id}');",
        as_root=True,
    )[0].get("result") or {}
    check(forbidden.get("status") == "forbidden",
          "the sole applier independently requires platform-admin context", forbidden)

    injection = raw_sql(
        "RETURN ext::ngac_ddl::apply_type('t_e2e_injection', 'string; REMOVE TABLE node');",
        as_root=True,
    )[0].get("result") or ""
    check(str(injection).startswith("ERR ") and "unsafe type body" in injection,
          "WASM rejects a second statement before the database EDITOR HTTP request", injection)
    type_keys = raw_sql("RETURN object::keys((INFO FOR DB).types);", as_root=True)[0].get("result") or []
    check("t_e2e_injection" not in type_keys, "injected type was not created", type_keys)

    status, payload = api("POST", f"/admin/types/requests/{request_id}/approve", {}, superadmin)
    check(status == 409 and error_code(payload) == "ddl_request_not_pending",
          "an applied request cannot be decided twice", payload)

    status, payload = api("POST", "/admin/types/requests", {
        "name": f"t_e2e_reject_{run}", "spec": {"kind": "enum", "cases": ["a", "b"]},
    }, superadmin)
    reject_id = str(data_of(payload).get("request", {}).get("id", "")).split(":", 1)[-1]
    status, payload = api("POST", f"/admin/types/requests/{reject_id}/reject", {"note": "no"}, superadmin)
    check(status == 200 and data_of(payload).get("request", {}).get("status") == "rejected",
          "platform admin can reject a request", payload)

    rejected = raw_sql(
        f"RETURN (SELECT status, applied_definition FROM type_ddl "
        f"WHERE id = type::record('type_ddl', '{reject_id}'));",
        as_root=True)[0].get("result") or []
    check(bool(rejected) and rejected[0].get("status") == "rejected"
          and not rejected[0].get("applied_definition"),
          "a rejected request never reaches the extension", rejected)

    # ------------------------- data-driven route / row / field permissions
    section("Route, row and field policies are configured as data and enforced in-database")

    status, payload = api("GET", "/auth/routes", token=alice)
    anon_alice = {r.get("key") for r in (data_of(payload).get("ui") or [])}
    check(status == 200 and "ui:identity" in anon_alice and "ui:policy-admin" not in anon_alice,
          "a member's manifest lists the member screens only", payload)

    status, payload = api("GET", "/auth/routes", token=superadmin)
    super_ui = {r.get("key") for r in (data_of(payload).get("ui") or [])}
    super_api = set(data_of(payload).get("api") or [])
    check(status == 200 and "ui:policy-admin" in super_ui
          and "api:get:/admin/routes" in super_api,
          "the platform admin sees the configuration screens and endpoints", payload)

    status, payload = api("GET", "/auth/routes", token=carol)
    carol_ui = {r.get("key") for r in (data_of(payload).get("ui") or [])}
    check(status == 200 and "ui:ngac-graph" in carol_ui and "ui:ngac-graph" not in anon_alice,
          "an NGAC-mode screen follows the graph, not the role name",
          {"carol": sorted(carol_ui), "alice": sorted(anon_alice)})

    status, payload = api("GET", "/auth/routes")
    check(status == 401, "an unauthenticated manifest call is 401, not a confusing 403", payload)

    status, _ = api("GET", "/admin/routes", token=alice)
    check(status == 403, "a member is blocked by the route permission hook before the handler runs", status)
    status, payload = api("GET", "/admin/routes", token=superadmin)
    check(status == 200 and data_of(payload).get("total", 0) >= 10,
          "the platform admin can read the route policy table", payload)

    # A screen can be switched off without a redeploy, and switched back on.
    status, payload = api("POST", "/admin/routes", {"key": "ui:ngac-check", "mode": "never"}, superadmin)
    check(status == 200, "the route policy endpoint accepts an upsert", payload)
    status, payload = api("GET", "/auth/routes", token=alice)
    check(status == 200 and "ui:ngac-check" not in {r.get("key") for r in data_of(payload).get("ui") or []},
          "disabling a route removes it from the manifest", payload)
    api("POST", "/admin/routes",
        {"key": "ui:ngac-check", "kind": "ui", "label": "NGAC 权限诊断", "mode": "authenticated", "sort": 30},
        superadmin)
    status, payload = api("GET", "/auth/routes", token=alice)
    check(status == 200 and "ui:ngac-check" in {r.get("key") for r in data_of(payload).get("ui") or []},
          "re-enabling the route brings it back", payload)

    # Field masking: the same column is masked for a member and readable for the
    # tenant admin, and the toggle is a single row.
    status, payload = api("POST", "/admin/fields", {
        "table_name": "resource", "field": "content",
        "read_role": "tenant_admin", "read_action": "mask", "mask": "[restricted]",
    }, superadmin)
    check(status == 200, "the field policy endpoint accepts an upsert", payload)

    status, payload = api("GET", "/resources", token=alice)
    alice_rows = data_of(payload).get("resources") or []
    check(status == 200 and bool(alice_rows) and all(r.get("content") == "[restricted]" for r in alice_rows),
          "a member receives the masked value for a protected column", alice_rows[:2])

    status, payload = api("GET", "/resources", token=carol)
    carol_rows = data_of(payload).get("resources") or []
    check(status == 200 and any(r.get("content") not in (None, "[restricted]") for r in carol_rows),
          "a tenant admin still reads the real value", carol_rows[:2])

    api("POST", "/admin/fields", {"table_name": "resource", "field": "content", "enabled": False}, superadmin)
    status, payload = api("GET", "/resources", token=alice)
    check(status == 200 and any(r.get("content") != "[restricted]" for r in data_of(payload).get("resources") or []),
          "disabling the policy restores the plain column", payload)
    api("POST", "/admin/fields", {"table_name": "resource", "field": "content", "enabled": False}, superadmin)

    # Write guard: a column the caller may not write is refused, not silently dropped.
    api("POST", "/admin/fields", {
        "table_name": "resource", "field": "title",
        "read_role": "public", "write_role": "none", "mask": "***",
    }, superadmin)
    status, payload = api("PATCH", "/resources/res_acme_handbook", {"title": "hijacked"}, carol)
    check(status == 403 and error_code(payload) == "field_forbidden",
          "a write to a forbidden column is rejected with field_forbidden", payload)
    api("POST", "/admin/fields", {"table_name": "resource", "field": "title", "enabled": False}, superadmin)
    status, payload = api("GET", "/resources/res_acme_handbook", token=alice)
    check(status == 200 and data_of(payload).get("title") == "Acme Product Handbook",
          "the rejected write never touched the row", payload)

    # Row scope: a switch, not a code change.
    status, payload = api("POST", "/admin/scopes", {"table_name": "resource", "strategy": "none"}, superadmin)
    check(status == 200, "the row scope endpoint accepts a strategy", payload)
    status, payload = api("GET", "/resources", token=alice)
    check(status == 200 and data_of(payload).get("count") == 0,
          "strategy=none hides every row for the member", payload)
    status, payload = api("POST", "/admin/scopes", {"table_name": "resource", "strategy": "ngac"}, superadmin)
    status, payload = api("GET", "/resources", token=alice)
    check(status == 200 and data_of(payload).get("count", 0) > 0,
          "strategy=ngac restores the per-row graph check", payload)

    section("Auto-filed enum requests and retries use the same mandatory extension")

    enum_ns, enum_name = f"e2ens{run}", "stage"
    auto_name = f"tag_{enum_ns}_{enum_name}_v1"
    raw_sql(
        f"CREATE ONLY tag_type:{enum_ns}_{enum_name}_1 SET "
        f"namespace = '{enum_ns}', name = '{enum_name}', version = 1, "
        f"ref = '{enum_ns}:{enum_name}@1', kind = 'enum', "
        "definition = { cases: ['draft', 'live'] };",
        as_root=True,
    )

    status, payload = api("GET", "/admin/types/requests?status=pending", token=superadmin)
    filed = [r for r in data_of(payload).get("requests", []) if r.get("name") == auto_name]
    check(status == 200 and bool(filed)
          and filed[0].get("source") == "tag_type"
          and filed[0].get("body") == "'draft' | 'live'",
          "an enum tag type auto-files its ordered-enum candidate", payload)

    auto_id = str(filed[0]["id"]).split(":", 1)[-1] if filed else ""
    status, payload = api("POST", f"/admin/types/requests/{auto_id}/approve", {"note": "auto"}, superadmin)
    auto_applied = data_of(payload).get("request", {})
    check(status == 200 and auto_applied.get("status") == "applied"
          and auto_applied.get("applied_via") == "extension"
          and auto_applied.get("applied_definition")
          == f"DEFINE TYPE OVERWRITE {auto_name} AS 'draft' | 'live';",
          "the same approval endpoint synchronously applies an auto-filed enum", payload)
    types_now = raw_sql("RETURN object::keys((INFO FOR DB).types);", as_root=True)[0].get("result") or []
    check(auto_name in types_now, "the native ordered-enum type now exists", auto_name)

    # Malformed approved rows produce persistent extension failure receipts.
    raw_sql("CREATE type_ddl:e2e_unsafe SET name = 't_e2e_unsafe_type', body = 'CONCAT(', "
            "status = 'approved', source = 'tag_type';", as_root=True)
    status, payload = api("POST", "/admin/types/requests/e2e_unsafe/approve", {}, superadmin)
    check(status == 502 and error_code(payload) == "ddl_extension_apply_failed",
          "the sole applier reports a WASM grammar rejection", payload)
    unsafe = raw_sql("RETURN (SELECT status, error FROM type_ddl WHERE name = 't_e2e_unsafe_type');",
                     as_root=True)[0].get("result") or []
    check(bool(unsafe) and unsafe[0].get("status") == "failed"
          and unsafe[0].get("error") == "extension_unsafe_body",
          "a rejected body leaves a persistent failed receipt and no injected DDL", unsafe)

    raw_sql("CREATE type_ddl:e2e_manual_auto SET name = 't_e2e_manual_auto_type', body = \"'x' | 'y'\", "
            "status = 'approved', source = 'manual';", as_root=True)
    status, payload = api("POST", "/admin/types/requests/e2e_manual_auto/approve", {}, superadmin)
    check(status == 502 and error_code(payload) == "ddl_extension_apply_failed",
          "the sole applier fails closed for a missing structured spec", payload)
    manual_failed = raw_sql("RETURN (SELECT status, error FROM type_ddl WHERE name = 't_e2e_manual_auto_type');",
                            as_root=True)[0].get("result") or []
    check(bool(manual_failed) and manual_failed[0].get("status") == "failed"
          and manual_failed[0].get("error") == "extension_missing_spec",
          "missing spec is recorded without invoking the extension", manual_failed)

    # ------------------------------------------------------------------ NGAC closure cache
    section("NGAC session closure cache is reusable, bounded and immediately invalidated")
    from datetime import datetime, timedelta, timezone

    status, payload = login("alice", "Password#123")
    cache_alice = access_from_signin(payload)
    cache_sessions = raw_sql(
        "SELECT id, cache_closure, cache_generation, cache_built_at, cache_valid_until "
        "FROM auth_session WHERE user = app_user:alice ORDER BY created_at DESC LIMIT 1;",
        as_root=True,
    )[0].get("result") or []
    cache_session = cache_sessions[0] if cache_sessions else {}
    cache_session_id = str(cache_session.get("id", ""))
    cache_session_key = cache_session_id.split(":", 1)[-1]
    check(status == 200 and bool(cache_alice) and bool(cache_session.get("cache_built_at"))
          and cache_session.get("cache_closure", [None])[0] == "node:u_alice",
          "native signin creates the device session and its initial user closure", cache_session)

    def session_cache() -> dict:
        rows = raw_sql(
            "SELECT id, login_state, cache_user_node, cache_closure, cache_generation, "
            "cache_built_at, cache_valid_until FROM auth_session "
            f"WHERE id = type::record('auth_session', '{cache_session_key}') LIMIT 1;",
            as_root=True,
        )[0].get("result") or []
        return rows[0] if rows else {}

    def cache_generation() -> int:
        value = raw_sql(
            "RETURN (SELECT generation FROM ONLY authz_cache_state:global).generation;",
            as_root=True,
        )[0].get("result")
        return value if isinstance(value, int) else -1

    def cache_time(value: str) -> datetime:
        return datetime.fromisoformat(value.replace("Z", "+00:00"))

    status, payload = api("GET", "/auth/me", token=cache_alice)
    public_context = data_of(payload).get("context", {})
    public_session = data_of(payload).get("session", {})
    internal_fields = {"user_closure", "authz_at", "cache_closure", "cache_generation",
                       "cache_built_at", "cache_valid_until", "cache_user_node"}
    check(status == 200 and public_context.get("session_id") == cache_session_id
          and not (internal_fields & set(public_context))
          and not (internal_fields & set(public_session)),
          "identity and session DTOs expose no internal graph cache", payload)

    first_cache = session_cache()
    status, _ = api("GET", "/auth/me", token=cache_alice)
    second_cache = session_cache()
    check(status == 200 and first_cache.get("cache_built_at")
          and first_cache.get("cache_built_at") == second_cache.get("cache_built_at")
          and first_cache.get("cache_closure") == second_cache.get("cache_closure"),
          "a valid cross-request hit is read-only and does not rebuild the closure",
          {"first": first_cache, "second": second_cache})
    check(second_cache.get("cache_generation") == cache_generation()
          and second_cache.get("cache_user_node") == "node:u_alice",
          "a cached closure is pinned to the user node and current generation", second_cache)

    # The pre-middleware route hook uses the same session cache without writes.
    cache_super = superadmin
    me_status, payload = api("GET", "/auth/me", token=cache_super)
    super_session_id = data_of(payload).get("context", {}).get("session_id", "")
    super_key = str(super_session_id).split(":", 1)[-1]

    def super_cache() -> dict:
        rows = raw_sql(
            "SELECT cache_built_at, cache_closure FROM auth_session "
            f"WHERE id = type::record('auth_session', '{super_key}') LIMIT 1;",
            as_root=True,
        )[0].get("result") or []
        return rows[0] if rows else {}

    super_before = super_cache()
    route_status, _ = api("GET", "/admin/routes", token=cache_super)
    super_after = super_cache()
    check(me_status == 200 and route_status == 200
          and super_before.get("cache_built_at") == super_after.get("cache_built_at"),
          "the pre-middleware platform route hook reuses the pure-read session cache",
          {"before": super_before, "after": super_after})

    # ASSIGN topology invalidates all sessions synchronously through generation.
    cache_node = f"ua_cache_now_{run}"
    status, payload = api("POST", "/ngac/nodes", {"kind": "ua", "id": cache_node, "name": "Cache now"}, carol)
    generation_before = cache_generation()
    status, payload = api("POST", "/ngac/assign", {
        "in": "node:u_alice", "out": f"node:{cache_node}", "reason": "cache invalidation",
    }, carol)
    cache_assign = data_of(payload).get("id")
    generation_after = cache_generation()
    check(status == 201 and generation_after > generation_before,
          "ASSIGN creation synchronously advances the global cache generation",
          {"before": generation_before, "after": generation_after, "response": payload})
    api("GET", "/auth/me", token=cache_alice)
    invalidated = session_cache()
    check(invalidated.get("cache_generation") == generation_after
          and f"node:{cache_node}" in invalidated.get("cache_closure", [])
          and invalidated.get("cache_built_at") != first_cache.get("cache_built_at"),
          "the next authenticated request rebuilds with the new ASSIGN membership", invalidated)

    # PROHIBIT is a live decision input: no generation bump or closure rebuild is needed.
    live_built_at = invalidated.get("cache_built_at")
    live_generation = cache_generation()
    status, payload = api("POST", "/ngac/prohibit", {
        "in": "node:ua_acme_finance", "out": "node:oa_acme_salary", "ops": ["read"],
        "reason": "live cache decision test",
    }, carol)
    live_prohibit = data_of(payload).get("id")
    check(status == 201 and cache_generation() == live_generation,
          "PROHIBIT changes do not invalidate unrelated user-closure snapshots", payload)
    status, payload = api("POST", "/ngac/check", {"object": "node:obj_acme_salary", "op": "read"}, cache_alice)
    check(status == 200 and data_of(payload).get("allowed") is False
          and data_of(payload).get("reason") == "prohibition"
          and session_cache().get("cache_built_at") == live_built_at,
          "a new prohibition denies immediately even while the user closure stays cached", payload)
    if isinstance(live_prohibit, str):
        api("DELETE", f"/ngac/prohibit/{live_prohibit.split(':', 1)[1]}", token=carol)
    status, payload = api("POST", "/ngac/check", {"object": "node:obj_acme_salary", "op": "read"}, cache_alice)
    check(status == 200 and data_of(payload).get("allowed") is True
          and session_cache().get("cache_built_at") == live_built_at,
          "removing the prohibition restores access without waiting for a cache TTL", payload)

    if isinstance(cache_assign, str):
        generation_before = cache_generation()
        api("DELETE", f"/ngac/assign/{cache_assign.split(':', 1)[1]}", token=carol)
        generation_after = cache_generation()
        api("GET", "/auth/me", token=cache_alice)
        removed = session_cache()
        check(generation_after > generation_before
              and removed.get("cache_generation") == generation_after
              and f"node:{cache_node}" not in removed.get("cache_closure", []),
              "ASSIGN deletion removes the membership on the very next request", removed)
    generation_before = cache_generation()
    status, payload = api("DELETE", f"/ngac/nodes/{cache_node}", token=carol)
    check(status == 200 and cache_generation() > generation_before,
          "deleting a structural UA also invalidates cached closures", payload)

    # A finite ASSIGN bounds validity even without another edge event.
    expiry_node = f"ua_cache_exp_{run}"
    api("POST", "/ngac/nodes", {"kind": "ua", "id": expiry_node, "name": "Cache expiry"}, carol)
    until_dt = datetime.now(timezone.utc) + timedelta(seconds=6)
    until_text = until_dt.isoformat().replace("+00:00", "Z")
    status, payload = api("POST", "/ngac/assign", {
        "in": "node:u_alice", "out": f"node:{expiry_node}", "until": until_text,
    }, carol)
    expiry_assign = data_of(payload).get("id")
    api("GET", "/auth/me", token=cache_alice)
    bounded = session_cache()
    check(status == 201 and bounded.get("cache_valid_until")
          and cache_time(bounded["cache_valid_until"]) <= until_dt
          and f"node:{expiry_node}" in bounded.get("cache_closure", []),
          "the nearest finite ASSIGN expiration bounds cache validity", bounded)
    time.sleep(max(0.0, (until_dt - datetime.now(timezone.utc)).total_seconds()) + 0.4)
    api("GET", "/auth/me", token=cache_alice)
    expired = session_cache()
    check(f"node:{expiry_node}" not in expired.get("cache_closure", [])
          and expired.get("cache_built_at") != bounded.get("cache_built_at"),
          "a finite membership disappears at expiry without a cleanup worker", expired)
    if isinstance(expiry_assign, str):
        api("DELETE", f"/ngac/assign/{expiry_assign.split(':', 1)[1]}", token=carol)
    api("DELETE", f"/ngac/nodes/{expiry_node}", token=carol)

    # Logout both rejects the token and releases the cached graph snapshot.
    api("GET", "/auth/me", token=cache_alice)
    status, payload = api("POST", "/auth/logout", {}, cache_alice)
    logged_out = session_cache()
    check(status == 200 and logged_out.get("login_state") == "offline"
          and logged_out.get("cache_closure") == []
          and logged_out.get("cache_generation") is None
          and logged_out.get("cache_valid_until") is None,
          "current-device logout clears the session cache", logged_out)
    status, payload = api("GET", "/auth/me", token=cache_alice)
    check(status == 401, "an offline session cannot reuse its former cached authorization", payload)

    # ------------------------------------------------------------------ summary
    print(f"\n==== RESULT: {PASSED} passed, {FAILED} failed ====")
    return 0 if FAILED == 0 else 1


if __name__ == "__main__":
    try:
        sys.exit(main())
    except Exception as exc:  # surface unexpected harness errors as failures
        print(f"\nFATAL: {type(exc).__name__}: {exc}", file=sys.stderr)
        sys.exit(2)