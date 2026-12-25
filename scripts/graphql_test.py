#!/usr/bin/env python3
"""GraphQL read-only surface verification for SurrealDB 4.0.

The GraphQL layer exposes only the three read-only views defined in
framework/surql/46_graphql_readonly.surql. This suite proves three things:

  1. The generated schema contains the views and no table write mutations.
  2. Row visibility through GraphQL matches the DEFINE API answer for the same user.
  3. Filters, aggregates and cursor pagination work on the views.

It must run against an instance started with the read-only preset, i.e. RECORD users are
allowed to execute queries. The hardened preset (--deny-arbitrary-query record,guest)
answers 403 "The HTTP route 'graphql' is forbidden" by design; this script reports that
as a single skipped check instead of a failure when it detects it.

Uses only the Python standard library.

    python scripts/graphql_test.py

Environment overrides:
    SURREAL_URL   default http://127.0.0.1:18000
    SURREAL_NS    default ngac
    SURREAL_DB    default main
    SURREAL_ACCESS default app_user
"""

from __future__ import annotations

import base64
import json
import os
import sys
import urllib.error
import urllib.request

BASE = os.environ.get("SURREAL_URL", "http://127.0.0.1:18000").rstrip("/")
NS = os.environ.get("SURREAL_NS", "ngac")
DB = os.environ.get("SURREAL_DB", "main")
ACCESS = os.environ.get("SURREAL_ACCESS", "app_user")
API = os.environ.get("API_PREFIX", f"/api/{NS}/{DB}").rstrip("/")

PASSED = 0
FAILED = 0
SKIPPED = 0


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
            print(f"        {text[:1200]}")


def skip(label: str) -> None:
    global SKIPPED
    SKIPPED += 1
    print(f"  SKIP  {label}")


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


def graphql(query: str, token: str | None = None) -> tuple[int, object]:
    return request(
        "POST",
        "/graphql",
        {"query": query},
        token,
        {"Surreal-NS": NS, "Surreal-DB": DB},
    )


def sql(query: str, token: str | None = None, as_root: bool = False) -> list:
    hdr = {
        "Accept": "application/json",
        "Content-Type": "text/plain; charset=utf-8",
        "Surreal-NS": NS,
        "Surreal-DB": DB,
    }
    if as_root:
        user = os.environ.get("SURREAL_USER", "root")
        password = os.environ.get("SURREAL_PASS", "root")
        hdr["Authorization"] = "Basic " + base64.b64encode(f"{user}:{password}".encode()).decode()
    elif token:
        hdr["Authorization"] = f"Bearer {token}"
    req = urllib.request.Request(BASE + "/sql", data=query.encode(), headers=hdr, method="POST")
    try:
        with urllib.request.urlopen(req, timeout=30) as resp:
            payload = json.loads(resp.read().decode())
    except urllib.error.HTTPError as exc:
        payload = json.loads(exc.read().decode() or "[]")
    return payload if isinstance(payload, list) else [payload]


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
    status, payload = request("POST", "/signin", {
        "ns": NS, "db": DB, "ac": ACCESS, "username": username, "password": password,
    })
    access = access_from_signin(payload)
    if status != 200 or not access:
        raise RuntimeError(f"native signin failed for {username}: {status} {payload}")
    return access


def gql_data(payload: object) -> dict:
    if isinstance(payload, dict) and isinstance(payload.get("data"), dict):
        return payload["data"]
    return {}


def gql_errors(payload: object) -> list:
    if isinstance(payload, dict) and isinstance(payload.get("errors"), list):
        return payload["errors"]
    return []


def api_resource_ids(token: str) -> list[str]:
    status, payload = request("GET", API + "/resources", None, token)
    if status != 200 or not isinstance(payload, dict):
        return []
    items = payload.get("data", {}).get("resources", [])
    return sorted(item.get("id", "") for item in items if isinstance(item, dict))


def main() -> int:
    alice = token_for("alice")
    dave = token_for("dave")
    superadmin = token_for("superadmin", "SuperAdmin#123")

    # ------------------------------------------------------------------ schema shape
    section("Generated schema is read-only and limited to the exposed views")
    status, payload = graphql("{ __schema { queryType { fields { name } } mutationType { fields { name } } } }", alice)
    if status == 403:
        skip("record group is denied /graphql (hardened preset); run the read-only preset to exercise GraphQL")
        print(f"\n==== RESULT: {PASSED} passed, {FAILED} failed, {SKIPPED} skipped ====")
        return 0 if FAILED == 0 else 1

    check(status == 200 and payload is not None, "record user can reach the /graphql endpoint", payload)
    schema = gql_data(payload).get("__schema", {})
    fields = {f.get("name") for f in schema.get("queryType", {}).get("fields", []) if isinstance(f, dict)}
    check({"gqlResources", "gqlNodes", "gqlEntityTags"}.issubset(fields),
          "query fields expose the three read-only views", sorted(fields))
    mutations = {f.get("name") for f in (schema.get("mutationType") or {}).get("fields", []) if isinstance(f, dict)}
    check(mutations.issubset({"signIn", "signUp"}),
          "only native signIn/signUp mutations are generated; no table writes", sorted(mutations))
    check(not any(name.startswith(("create", "update", "upsert", "delete")) for name in mutations),
          "no create/update/delete mutation exists on the views", sorted(mutations))

    status, payload = graphql("{ resources { id } }", alice)
    check(bool(gql_errors(payload)), "base table `resource` is not exposed under its own name", payload)

    # ------------------------------------------------------------------ row parity with the API
    section("Row visibility matches the DEFINE API answer")
    status, payload = graphql("{ gqlResources { id title tenant owner node } }", alice)
    gql_ids = sorted(item.get("id", "").replace("gql_resource:", "resource:", 1)
                     for item in gql_data(payload).get("gqlResources", []) if isinstance(item, dict))
    api_ids = api_resource_ids(alice)
    check(status == 200 and gql_ids == api_ids and len(api_ids) > 0,
          "alice sees through GraphQL exactly the resources the API returns", {"gql": gql_ids, "api": api_ids})

    title_by_id = {item.get("id", ""): item.get("title") for item in gql_data(payload).get("gqlResources", [])
                   if isinstance(item, dict)}
    check(title_by_id.get("gql_resource:res_acme_handbook") == "Acme Product Handbook"
          and title_by_id.get("gql_resource:res_globex_runbook") is None,
          "alice sees own tenant resource and no globex resource", title_by_id)

    status, payload = graphql("{ gqlResources { id } }", dave)
    dave_ids = {item.get("id") for item in gql_data(payload).get("gqlResources", []) if isinstance(item, dict)}
    check("gql_resource:res_globex_runbook" in dave_ids and "gql_resource:res_acme_handbook" not in dave_ids,
          "dave sees globex but not acme resources", sorted(dave_ids))

    status, payload = graphql("{ gqlResources { id } }", superadmin)
    super_ids = {item.get("id") for item in gql_data(payload).get("gqlResources", []) if isinstance(item, dict)}
    check(len(super_ids) >= 6 and "gql_resource:res_acme_salary" in super_ids
          and "gql_resource:res_globex_salary" in super_ids,
          "platform superadmin reads across tenants", sorted(super_ids))

    # ------------------------------------------------------------------ node view
    section("Policy node view respects the NGAC read rule")
    status, payload = graphql("{ gqlNodes(limit: 50) { id kind name } }", alice)
    alice_nodes = {item.get("id") for item in gql_data(payload).get("gqlNodes", []) if isinstance(item, dict)}
    check(alice_nodes == {"gql_node:u_alice"},
          "plain member only sees own NGAC user node", sorted(alice_nodes))

    status, payload = graphql("{ gqlNodes_aggregate { count } }", superadmin)
    rows = gql_data(payload).get("gqlNodes_aggregate") or []
    count = rows[0].get("count") if rows and isinstance(rows[0], dict) else 0
    check(isinstance(count, int) and count > 10,
          "platform superadmin sees the whole policy graph", count)

    # ------------------------------------------------------------------ tag view
    section("Entity tag view reuses the tag read rule")
    status, payload = graphql("{ gqlEntityTags(limit: 100) { key entity value_kind value_str } }", alice)
    tags = gql_data(payload).get("gqlEntityTags", [])
    entities = {item.get("entity") for item in tags if isinstance(item, dict)}
    check(status == 200 and "resource:res_acme_handbook" in entities,
          "alice reads tags of a resource she can read", sorted(entities)[:6])
    check("resource:res_globex_runbook" not in entities,
          "alice cannot read tags of a cross-tenant resource", sorted(entities)[:6])
    handbook_weight = [item for item in tags
                       if isinstance(item, dict)
                       and item.get("entity") == "resource:res_acme_handbook"
                       and item.get("key") == "weight"]
    check(handbook_weight and handbook_weight[0].get("value_kind") == "float"
          and handbook_weight[0].get("value_str") is None,
          "typed tag projection keeps the scalar column for its kind", handbook_weight)

    # ------------------------------------------------------------------ query features
    section("Filter, aggregate and cursor pagination")
    status, payload = graphql('{ gqlResources(where: { kind: { eq: "salary" } }) { id kind } }', alice)
    salary_ids = [item.get("id") for item in gql_data(payload).get("gqlResources", []) if isinstance(item, dict)]
    check(salary_ids == ["gql_resource:res_acme_salary"],
          "where filter narrows the view to salary rows", salary_ids)

    status, payload = graphql('{ gqlResources_aggregate(groupBy: [kind]) { kind count } }', superadmin)
    rows = gql_data(payload).get("gqlResources_aggregate") or []
    kinds = {row.get("kind") for row in rows if isinstance(row, dict)}
    check({"document", "salary"}.issubset(kinds), "groupBy aggregate works on the view", rows)

    status, payload = graphql("{ gqlResourcesConnection(first: 1) { edges { cursor node { id } } pageInfo { hasNextPage } } }", superadmin)
    conn = gql_data(payload).get("gqlResourcesConnection") or {}
    edges = conn.get("edges") or []
    check(len(edges) == 1 and (conn.get("pageInfo") or {}).get("hasNextPage") is True,
          "cursor pagination returns one page and reports more", conn)

    # ------------------------------------------------------------------ token hygiene
    section("Identity sources")
    status, payload = graphql("{ gqlResources { id } }")
    check(status == 403, "anonymous access to /graphql is refused", payload)

    status, payload = request("POST", "/graphql", {"query": "{ gqlResources { id } }"},
                              None, {"Surreal-NS": NS, "Surreal-DB": DB, "X-Tenant": "globex"})
    check(status == 403, "an X-Tenant header alone cannot widen GraphQL scope", payload)

    # ------------------------------------------------------------------ cache subject binding
    section("Closure cache resolvers are bound to the current RECORD session")
    alice_rows = sql("SELECT id FROM auth_session WHERE user = app_user:alice LIMIT 1;", as_root=True)[0].get("result") or []
    super_rows = sql("SELECT id, cache_built_at, cache_closure FROM auth_session WHERE user = app_user:superadmin LIMIT 1;", as_root=True)[0].get("result") or []
    alice_session = str(alice_rows[0].get("id", "")) if alice_rows else ""
    super_session = super_rows[0] if super_rows else {}
    super_key = str(super_session.get("id", "")).split(":", 1)[-1]
    own = sql(
        "RETURN fn::auth::read_ngac("
        f"type::record('auth_session', '{alice_session.split(':', 1)[-1]}'));", token=alice,
    )[0].get("result") or {}
    check(own.get("session_id") is None and own.get("closure") == [],
          "direct RECORD SQL cannot bypass the closed auth_session table through the resolver", own)
    other = sql(
        f"RETURN fn::auth::read_ngac(type::record('auth_session', '{super_key}'));", token=alice,
    )[0].get("result") or {}
    check(other.get("session_id") is None and other.get("closure") == [],
          "a RECORD user cannot read another session's cached graph", other)
    forged = sql(
        f"RETURN fn::auth::resolve_ngac(type::record('auth_session', '{super_key}'));", token=alice,
    )[0].get("result") or {}
    super_after = sql(
        f"SELECT cache_built_at, cache_closure FROM ONLY type::record('auth_session', '{super_key}');",
        as_root=True,
    )[0].get("result") or {}
    check(forged.get("session_id") is None and forged.get("closure") == []
          and super_after.get("cache_built_at") == super_session.get("cache_built_at")
          and super_after.get("cache_closure") == super_session.get("cache_closure"),
          "a RECORD user cannot rebuild or write another session's cache",
          {"forged": forged, "before": super_session, "after": super_after})

    print(f"\n==== RESULT: {PASSED} passed, {FAILED} failed, {SKIPPED} skipped ====")
    return 0 if FAILED == 0 else 1


if __name__ == "__main__":
    try:
        sys.exit(main())
    except Exception as exc:
        print(f"\nFATAL: {type(exc).__name__}: {exc}", file=sys.stderr)
        sys.exit(2)
