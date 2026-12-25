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

SUPPORTED_TAG_PRIMITIVES = {"str", "float", "bool", "datetime", "record", "range"}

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


def plan_operators(value: object, out: list[str] | None = None) -> list[str]:
    """Flatten an EXPLAIN plan into `Operator:index` strings."""
    found: list[str] = [] if out is None else out
    if isinstance(value, dict):
        if "operator" in value:
            index = value.get("attributes", {}).get("index", "")
            found.append(f"{value['operator']}:{index}")
        for key, item in value.items():
            if key != "operator":
                plan_operators(item, found)
    elif isinstance(value, list):
        for item in value:
            plan_operators(item, found)
    return found


def cache_hits(value: object) -> int:
    """Sum cache_hits metrics anywhere in an EXPLAIN FULL plan."""
    if isinstance(value, dict):
        return (int(value.get("cache_hits", 0))
                + sum(cache_hits(item) for key, item in value.items() if key != "cache_hits"))
    if isinstance(value, list):
        return sum(cache_hits(item) for item in value)
    return 0


def main() -> int:
    try:
        nodes = sql("SELECT * FROM node;")[0]
        resources = sql("SELECT * FROM resource;")[0]
        users = sql("SELECT * FROM app_user;")[0]
        sessions = sql("SELECT * FROM auth_session;")[0]
        tenants = sql("SELECT * FROM tenant;")[0]
        groups = sql("SELECT * FROM group;")[0]
        assigns = sql("SELECT * FROM assign;")[0]
        assocs = sql("SELECT * FROM assoc;")[0]
        prohibits = sql("SELECT * FROM prohibit;")[0]
        governs = sql("SELECT * FROM govern;")[0]
        change_events = sql("SELECT * FROM change_event;")[0]
        tag_types = sql("SELECT * FROM tag_type ORDER BY id;")[0]
        tag_definitions = sql("SELECT * FROM tag_def ORDER BY key;")[0]
        entity_tags = sql("SELECT * FROM entity_tag ORDER BY key;")[0]
        entity_interfaces = sql("SELECT * FROM entity_interface;")[0]
        active_finite_assoc = sql("SELECT VALUE id FROM assoc WHERE until != NONE AND until > time::now();")[0]
        expired_assoc = sql("SELECT VALUE id FROM assoc WHERE until != NONE AND until <= time::now();")[0]
        finite_assign = sql("SELECT VALUE id FROM assign WHERE until != NONE AND until > time::now();")[0]
        db_info = sql("INFO FOR DB;")[0]
        govern_plan = sql("SELECT ->govern->node FROM node:obj_acme_handbook EXPLAIN FULL;")[0]
        reference_plan = sql("SELECT * FROM node:obj_acme_handbook<~resource EXPLAIN FULL;")[0]
        precreate_snapshot = sql("""
            LET $created = array::first(SELECT VALUE at FROM change_event
              WHERE target = resource:res_acme_handbook AND action = 'CREATE');
            SELECT * FROM resource:res_acme_handbook VERSION $created;
        """)[-1]
        current_snapshot = sql(
            "SELECT * FROM resource:res_acme_handbook VERSION time::now();"
        )[0]
    except Exception as exc:
        print(f"FATAL: {exc}", file=sys.stderr)
        return 2

    print("== Imported data summary ==")
    print(f"  groups={len(groups)} tenants={len(tenants)} app_users={len(users)} auth_sessions={len(sessions)} nodes={len(nodes)}")
    print(f"  resources={len(resources)} assign={len(assigns)} assoc={len(assocs)} prohibit={len(prohibits)}")
    print(f"  govern={len(governs)} change_events={len(change_events)}")
    print(f"  tag_types={len(tag_types)} tag_definitions={len(tag_definitions)} "
          f"entity_tags={len(entity_tags)} entity_interfaces={len(entity_interfaces)}")

    node_ids = {n["id"] for n in nodes}
    node_by_id = {n["id"]: n for n in nodes}
    resource_ids = {r["id"] for r in resources}
    usernames = {u["username"] for u in users}

    # --- native authentication boundary --------------------------------------
    access_definitions = db_info.get("accesses", {})
    app_user_access = access_definitions.get("app_user", "")
    check("WITH REFRESH" in app_user_access,
          "app_user RECORD access is defined WITH REFRESH", access_definitions)

    # --- versioned storage and graph execution capabilities -------------------
    table_definitions = db_info.get("tables", {})
    session_fields = sql("(INFO FOR TABLE auth_session).fields;")[0] or {}
    account_fields = sql("(INFO FOR TABLE app_user).fields;")[0] or {}
    check("auth_session" in table_definitions
          and {"user", "login_state", "last_login_at", "expires_at", "logout_at", "auth_tokens", "created_at",
               "cache_user_node", "cache_closure", "cache_generation", "cache_built_at", "cache_valid_until"} <= set(session_fields)
          and "auth_tokens" not in account_fields and "auth_session" in app_user_access
          and "PERMISSIONS NONE" in table_definitions.get("auth_session", "")
          and "CHANGEFEED" not in table_definitions.get("auth_session", ""),
          "native access returns closed auth_session rows without token-history retention",
          {"session_fields": sorted(session_fields), "account_fields": sorted(account_fields),
           "session_table": table_definitions.get("auth_session")})
    cache_states = sql("SELECT * FROM authz_cache_state;")[0] or []
    check(len(cache_states) == 1 and cache_states[0].get("id") == "authz_cache_state:global"
          and isinstance(cache_states[0].get("generation"), int)
          and "PERMISSIONS NONE" in table_definitions.get("authz_cache_state", "")
          and "CHANGEFEED" not in table_definitions.get("authz_cache_state", ""),
          "one closed generation row coordinates cross-request closure invalidation", cache_states)
    functions = db_info.get("functions", {})
    read_resolver = functions.get("auth::read_ngac", "")
    check(not any(word in read_resolver.upper() for word in ("UPDATE", "DELETE", "CREATE", "RELATE", "UPSERT"))
          and "fn::auth::resolve_ngac" not in read_resolver
          and "$auth != NONE AND $login_session.id != $auth" in read_resolver
          and "fn::auth::read_ngac($auth)" in functions.get("route::allow", "")
          and "fn::auth::read_ngac($login_session)" in functions.get("gql::principal", "")
          and "fn::auth::read_ngac($login_session)" in functions.get("mw::auth", "")
          and "fn::auth::resolve_ngac($login_session)" not in functions.get("mw::auth", "")
          and "fn::auth::resolve_ngac($current_session)" in app_user_access,
          "AUTHENTICATE owns cache writes while route, middleware and GraphQL stay pure-read",
          {"route": functions.get("route::allow"), "middleware": functions.get("mw::auth"),
           "graphql": functions.get("gql::principal")})
    check("INLINE EDGES 128" in table_definitions.get("node", "")
          and "INLINE REFERENCES 64" in table_definitions.get("node", ""),
          "node enables inline edge and reference caches", table_definitions.get("node"))
    check("INLINE REFERENCES 8" in table_definitions.get("resource", ""),
          "resource enables inline incoming-reference caches", table_definitions.get("resource"))
    check("LIGHTWEIGHT" in table_definitions.get("govern", ""),
          "resource governance uses a LIGHTWEIGHT relation", table_definitions.get("govern"))
    check(cache_hits(govern_plan) >= 1, "govern graph traversal hits INLINE EDGES cache", govern_plan)
    check(cache_hits(reference_plan) >= 1, "<~ resource lookup hits INLINE REFERENCES cache", reference_plan)

    # --- planner uses the declared indexes on the hot permission queries -------
    for label, query, index in (
        ("assign by out node", "SELECT * FROM assign WHERE out = node:ua_acme_all", "assign_out"),
        ("assoc by in node", "SELECT * FROM assoc WHERE in = node:ua_acme_all", "assoc_in"),
        ("prohibit by out node", "SELECT * FROM prohibit WHERE out = node:oa_acme_root", "prohibit_out"),
        ("resource by tenant", "SELECT * FROM resource WHERE tenant = tenant:acme", "resource_tenant"),
        ("node by kind", 'SELECT * FROM node WHERE kind = "ua"', "node_kind"),
        ("entity_tag by key", 'SELECT * FROM entity_tag WHERE key = "department"', "entity_tag_key"),
        ("auth_session by user", "SELECT * FROM auth_session WHERE user = app_user:alice", "auth_session_user"),
    ):
        operators = plan_operators(sql(query + " EXPLAIN;")[0])
        check(f"IndexScan:{index}" in operators and not any(o.startswith("TableScan") for o in operators),
              f"{label} uses the {index} index instead of a table scan", operators)
    check(precreate_snapshot == [], "VERSION before resource creation returns no record", precreate_snapshot)
    check(len(current_snapshot) == 1 and current_snapshot[0].get("id") == "resource:res_acme_handbook",
          "VERSION at now reads the current resource on versioned SurrealKV", current_snapshot)

    # --- typed tag registry and sample values ----------------------------------
    expected_tag_kinds = {"record", "variant", "enum", "flags", "union", "list", "option", "tuple", "map", "alias"}
    check(len(tag_types) == 10 and {t.get("kind") for t in tag_types} == expected_tag_kinds
          and all(t.get("version") == 1 and t.get("kind") != "result" for t in tag_types),
          "ten immutable versioned tag types cover composites but exclude result", tag_types)
    check(all(t.get("status") == "active" and t.get("deprecated_at") is None for t in tag_types),
          "newly registered tag types start active and have no deprecation timestamp", tag_types)
    primitive_refs = {str(d.get("type_ref")) for d in tag_definitions
                      if not str(d.get("type_ref", "")).startswith("tag_type:")}
    check(len(tag_definitions) == 13
          and primitive_refs == {"str", "float", "bool"}
          and all(r in SUPPORTED_TAG_PRIMITIVES or r.startswith("record<") for r in primitive_refs),
          "tag definitions use named types or only supported tag primitives", primitive_refs)
    apis = db_info.get("apis", {})
    check(len(apis) == 41 and {
        "/auth/logout", "/auth/logout-all", "/auth/sessions", "/auth/routes",
        "/admin/routes", "/admin/scopes", "/admin/fields",
        "/tags/types/:id", "/tags/types/:id/deprecate", "/tags/types/:id/migrate",
    } <= set(apis),
          "all 41 Custom API routes including session management and tag lifecycle endpoints are registered",
          sorted(apis))
    check(all("fn::route::allow(" in str(definition) for definition in apis.values()),
          "every Custom API route is gated by a fn::route::allow() permission hook",
          [path for path, definition in apis.items() if "fn::route::allow(" not in str(definition)])

    # --- full-text search projection and change feed ---------------------------
    resource_definition = str(db_info.get("tables", {}).get("resource", ""))
    check("CHANGEFEED" in resource_definition and "INCLUDE ORIGINAL" in resource_definition,
          "resource declares CHANGEFEED with before-images for ops forensics", resource_definition)
    analyzers = db_info.get("analyzers", {})
    indexes = sql("RETURN (INFO FOR TABLE resource).indexes;")[0] or {}
    resource_fields = sql("RETURN (INFO FOR TABLE resource).fields;")[0] or {}
    check("VALUE title + ' ' + content" in str(resource_fields.get("search_text", "")),
          "search_text is maintained by a native stored VALUE expression", resource_fields.get("search_text"))
    check("ngac_text" in analyzers and "resource_search_ft" in indexes,
          "the BM25 analyzer and the search_text index are registered",
          {"analyzers": sorted(analyzers), "indexes": sorted(indexes)})
    drifted = [r.get("id") for r in resources
               if r.get("search_text") != f"{r.get('title', '')} {r.get('content', '')}"]
    check(not drifted, "every resource keeps search_text equal to title + content", drifted)

    # --- named types for tag values and the DEFINE TYPE request queue ----------
    type_definitions = db_info.get("types", {})
    tag_value_type = type_definitions.get("tag_value", "")
    check(tag_value_type.startswith("DEFINE TYPE tag_value AS")
          and "datetime" in tag_value_type and "record" in tag_value_type,
          "tag_value is a named type that accepts datetime and record scalars", tag_value_type)
    check("DEFINE TYPE tag_kind AS" in type_definitions.get("tag_kind", ""),
          "tag_kind is a named enum used by entity_tag.value_kind",
          type_definitions.get("tag_kind"))
    check("range" in type_definitions.get("tag_kind", "")
          and "range" in SUPPORTED_TAG_PRIMITIVES,
          "tag_kind and the service whitelist both know the bounded range scalar",
          {"tag_kind": type_definitions.get("tag_kind"), "primitives": sorted(SUPPORTED_TAG_PRIMITIVES)})
    entity_tag_def = table_definitions.get("entity_tag", "")
    entity_tag_fields = sql("(INFO FOR TABLE entity_tag).fields;")[0] or {}
    check("SCHEMAFULL" in entity_tag_def
          and "tag_value" in str(entity_tag_fields.get("value", ""))
          and "value_time" in entity_tag_fields and "value_ref" in entity_tag_fields,
          "entity_tag stores tag_value with datetime/record scalar projections",
          {"table": entity_tag_def, "fields": sorted(entity_tag_fields)})
    type_ddl_def = table_definitions.get("type_ddl", "")
    tag_type_fields = sql("(INFO FOR TABLE tag_type).fields;")[0] or {}
    check({"status", "deprecated_at", "deprecated_by", "replaced_by"} <= set(tag_type_fields)
          and "tag_type_migration" in table_definitions
          and "CHANGEFEED" in table_definitions.get("tag_type_migration", "")
          and "INCLUDE ORIGINAL" in table_definitions.get("tag_type_migration", ""),
          "tag lifecycle schema preserves deprecation provenance and 90-day migration receipts",
          {"fields": sorted(tag_type_fields), "migration": table_definitions.get("tag_type_migration")})
    check("migrated_from" in entity_tag_fields and "migration" in entity_tag_fields,
          "migrated entity tags retain source type and migration receipt links", entity_tag_fields)
    flag_mapping = sql('RETURN fn::tag::migration_value((SELECT * FROM ONLY tag_type:core_capabilities_1), ["read", "write"], { write: "admin" });')[0]
    variant_mapping = sql('RETURN fn::tag::migration_value((SELECT * FROM ONLY tag_type:core_release_1), { case: "stable", value: "2026.12" }, { stable: "lts" });')[0]
    check(flag_mapping == ["read", "admin"]
          and variant_mapping == {"case": "lts", "value": "2026.12"},
          "migration mapping renames flags and variant cases without touching payloads",
          {"flags": flag_mapping, "variant": variant_mapping})
    type_ddl_events = sql("(INFO FOR TABLE tag_type).events;")[0] or {}
    check("SCHEMAFULL" in type_ddl_def and "type_ddl_from_tag_type" in type_ddl_events,
          "native type requests use a queued table fed by an enum tag_type event",
          {"table": type_ddl_def, "events": sorted(type_ddl_events)})

    # --- GraphQL read-only surface ---------------------------------------------
    graphql_config = db_info.get("configs", {}).get("GraphQL", "")
    check("TABLES INCLUDE gql_resource, gql_node, gql_entity_tag" in graphql_config
          and "FUNCTIONS NONE" in graphql_config,
          "GraphQL exposes only the three read-only views and no functions", graphql_config)
    gql_tables = {name: definition for name, definition in table_definitions.items()
                  if name.startswith("gql_")}
    check(set(gql_tables) == {"gql_resource", "gql_node", "gql_entity_tag"},
          "exactly the three gql_ views exist", sorted(gql_tables))
    check(all("AS SELECT" in definition and "FOR create, update, delete NONE" in definition
              for definition in gql_tables.values()),
          "every gql_ view is read-only: AS SELECT with create/update/delete NONE", gql_tables)
    check(all("PERMISSIONS NONE" in table_definitions.get(name, "")
              for name in ("resource", "node", "entity_tag", "assign", "assoc", "prohibit", "app_user", "auth_session")),
          "base tables stay PERMISSIONS NONE behind the views",
          {name: table_definitions.get(name) for name in ("resource", "node", "entity_tag")})
    check(len(entity_tags) == 17 and len(entity_interfaces) == 1,
          "typed tag seed contains 17 validated values and one attached interface")
    handbook_tags = [t for t in entity_tags if t.get("in") == "resource:res_acme_handbook"]
    check(len(handbook_tags) == 11
          and all(t.get("type_version") == 1 for t in handbook_tags
                  if str(t.get("type_ref", "")).startswith("tag_type:"))
          and all(t.get("type_version") is None for t in handbook_tags
                  if t.get("type_ref") in {"str", "float", "bool"}),
          "entity tags pin named type versions and leave primitive versions empty", handbook_tags)
    deployment = next((t for t in handbook_tags if t.get("key") == "deployment"), {})
    check(deployment.get("value", {}).get("environment") == "prod"
          and deployment.get("value", {}).get("replicas") == 3.0
          and deployment.get("value", {}).get("owner") == "data-platform",
          "deployment record preserves required and optional typed fields", deployment)
    weight = next((t for t in handbook_tags if t.get("key") == "weight"), {})
    active_flag = next((t for t in handbook_tags if t.get("key") == "active_flag"), {})
    check(weight.get("type_ref") == "float" and weight.get("value_float") == 1.0
          and active_flag.get("type_ref") == "bool" and active_flag.get("value_bool") is True,
          "primitive float and bool projections retain their scalar types", {"weight": weight, "active": active_flag})
    capabilities_type = next((t for t in tag_types if t.get("id") == "tag_type:core_capabilities_1"), {})
    check(capabilities_type.get("definition", {}).get("flags") == [
        {"name": "read", "bit": 1}, {"name": "write", "bit": 2}, {"name": "execute", "bit": 4},
    ], "flags schema preserves stable names and bit assignments without an int primitive", capabilities_type)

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
        if not any(e.get("in") == res.get("node") and e.get("out") == res.get("oa") for e in governs):
            paired_errors.append(f"{res.get('id')}: object node has no lightweight governance edge to its OA")
    check(not paired_errors, "every resource has a live object node governed by its OA", paired_errors)
    check(len(governs) == len(resources), "each resource has exactly one lightweight governance edge")
    check(all(str(e.get("id", "")).startswith("govern:[") for e in governs),
          "lightweight governance edges use canonical idempotent [in, out] IDs", governs)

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
    for table, edges in (("assign", assigns), ("assoc", assocs), ("prohibit", prohibits), ("govern", governs)):
        for e in edges:
            if e.get("in") not in node_ids or e.get("out") not in node_ids:
                edge_errors.append(f"{table}:{e.get('id')} dangling endpoint")
    check(not edge_errors, "all policy edges reference existing nodes", edge_errors)
    unscoped = [n.get("id") for n in nodes
                if n.get("tenant") is None and n.get("group") is None
                and n.get("id") not in {"node:ua_platform_superadmin", "node:u_superadmin"}]
    check(not unscoped, "every node is scoped to a tenant or a group (except platform superadmin bootstrap nodes)", unscoped)

    resource_create_targets = {
        e.get("target") for e in change_events
        if e.get("table_name") == "resource" and e.get("action") == "CREATE"
    }
    check(expected_resources <= resource_create_targets,
          "synchronous events index the creation of every sample resource",
          sorted(expected_resources - resource_create_targets))
    check(all(e.get("table_name") in {"resource", "node", "assign", "assoc", "prohibit"}
              and e.get("action") in {"CREATE", "UPDATE", "DELETE"}
              and e.get("at") for e in change_events),
          "every change event has a supported target, action and timestamp")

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