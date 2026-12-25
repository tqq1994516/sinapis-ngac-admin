-- framework/surql/34_policy.surql
-- Configurable route / row / field policies, stored as data and evaluated with
-- NGAC by functions that run inside the database.
--
-- Why this file exists: the goal is to keep the whole management console
-- backend-free. Anything that usually lives in a Node service (route guards, row
-- filters, field masking) is expressed here as SurQL + policy rows, so changing
-- who may open which screen or read which column is an UPDATE, not a redeploy.
--
-- Enforcement points, all database-native:
--   * route  -> `PERMISSIONS WHERE fn::route::allow('<key>')` on each DEFINE API
--               method block (the permission expression is evaluated by the
--               server, in definer context, before MIDDLEWARE runs)
--   * row    -> fn::row::visible() called by the list/search services
--   * field  -> fn::field::project() / fn::field::guard_write() around responses
--               and writes
--
-- Two behaviours matter and are asserted in scripts/e2e_test.py:
--   * `fn::route::allow()` returns TRUE when `$auth` is NONE, so the canonical
--     401 still comes from fn::mw::auth() instead of a confusing 403;
--   * a missing policy row means "no extra restriction" (authenticated only),
--     so adding this file does not change existing routes until rows appear.

-- ---------------------------------------------------------------------------
-- Route policy
-- ---------------------------------------------------------------------------
DEFINE TABLE IF NOT EXISTS route_policy SCHEMAFULL PERMISSIONS NONE;
DEFINE FIELD IF NOT EXISTS key ON route_policy TYPE string
  ASSERT string::len($value) > 0;
DEFINE FIELD IF NOT EXISTS kind ON route_policy TYPE "api" | "ui" DEFAULT "api";
DEFINE FIELD IF NOT EXISTS label ON route_policy TYPE string DEFAULT "";
DEFINE FIELD IF NOT EXISTS description ON route_policy TYPE string DEFAULT "";
DEFINE FIELD IF NOT EXISTS parent ON route_policy TYPE option<string> DEFAULT NONE;
DEFINE FIELD IF NOT EXISTS sort ON route_policy TYPE int DEFAULT 100;
-- authenticated | platform | tenant_admin | group_admin | ngac | never
DEFINE FIELD IF NOT EXISTS mode ON route_policy TYPE "authenticated" | "platform" | "tenant_admin" | "group_admin" | "ngac" | "never" DEFAULT "authenticated";
DEFINE FIELD IF NOT EXISTS node ON route_policy TYPE option<record<node>> DEFAULT NONE;
DEFINE FIELD IF NOT EXISTS op ON route_policy TYPE option<string> DEFAULT NONE;
DEFINE FIELD IF NOT EXISTS enabled ON route_policy TYPE bool DEFAULT true;
DEFINE FIELD IF NOT EXISTS updated_at ON route_policy TYPE datetime DEFAULT time::now();
DEFINE INDEX IF NOT EXISTS route_policy_key ON route_policy FIELDS key UNIQUE;
DEFINE INDEX IF NOT EXISTS route_policy_kind ON route_policy FIELDS kind;

DEFINE FUNCTION OVERWRITE fn::route::policy($key: string) -> option<object> {
  RETURN array::first(SELECT * FROM route_policy WHERE key = $key LIMIT 1);
};

-- Role ladder shared by route policies and field policies. The complete internal
-- context is passed so every role check in a response reuses one user closure.
DEFINE FUNCTION OVERWRITE fn::policy::role_ok($ctx: object, $mode: string) -> bool {
  IF $mode = "authenticated" OR $mode = "public" OR $mode = "" {
    RETURN true;
  };
  IF $mode = "never" OR $mode = "none" {
    RETURN false;
  };
  IF $ctx.user_node = NONE OR !type::is_record($ctx.user_node) OR !record::exists($ctx.user_node) {
    RETURN false;
  };
  IF $mode = "platform" {
    IF type::is_array($ctx.user_closure) {
      RETURN node:ua_platform_superadmin IN $ctx.user_closure;
    };
    RETURN fn::ngac::is_member($ctx.user_node, node:ua_platform_superadmin);
  };
  IF $mode = "tenant_admin" {
    IF $ctx.tenant_id = NONE {
      RETURN false;
    };
    RETURN fn::authz::is_tenant_admin($ctx, $ctx.tenant_id);
  };
  IF $mode = "group_admin" {
    IF $ctx.group_id = NONE {
      RETURN false;
    };
    RETURN fn::authz::is_group_admin($ctx, $ctx.group_id);
  };
  RETURN false;
};

-- Called from the PERMISSIONS clause of every API method block.
DEFINE FUNCTION OVERWRITE fn::route::allow($key: string) -> bool {
  -- No session yet: let fn::mw::auth() answer 401 instead of 403.
  IF $auth = NONE {
    RETURN true;
  };
  LET $p = fn::route::policy($key);
  IF $p = NONE {
    RETURN true;
  };
  IF $p.enabled != true {
    RETURN false;
  };
  LET $user = SELECT * FROM ONLY $auth.user;
  IF $user = NONE OR $user.node = NONE {
    RETURN false;
  };
  LET $resolved = fn::auth::read_ngac($auth);
  LET $role_ctx = {
    user_node: $user.node,
    tenant_id: $user.tenant,
    group_id: $user.group,
    user_closure: $resolved.closure,
    authz_at: $resolved.at
  };
  IF $p.mode = "ngac" {
    IF $p.node = NONE OR $p.op = NONE {
      RETURN false;
    };
    RETURN fn::ngac::check_with_context($role_ctx, $p.node, $p.op).allowed = true;
  };
  RETURN fn::policy::role_ok($role_ctx, $p.mode);
};

-- Evaluate an already-fetched policy for the manifest. This avoids repeating the
-- policy lookup and session-to-account query for every row; PERMISSIONS still uses allow().
DEFINE FUNCTION OVERWRITE fn::route::manifest_allow($ctx: object, $p: object) -> bool {
  IF $p.mode = "ngac" {
    IF $p.node = NONE OR $p.op = NONE OR $ctx.user_node = NONE {
      RETURN false;
    };
    RETURN fn::ngac::check_with_context($ctx, $p.node, $p.op).allowed = true;
  };
  RETURN fn::policy::role_ok($ctx, $p.mode);
};

-- The manifest the browser router consumes: only the keys this caller may use.
DEFINE FUNCTION OVERWRITE fn::route::manifest($ctx: object) -> object {
  LET $rows = SELECT key, kind, label, description, parent, sort, mode, node, op
    FROM route_policy WHERE enabled = true ORDER BY sort ASC, key ASC;
  LET $allowed = array::filter($rows, |$r| fn::route::manifest_allow($ctx, $r));
  LET $ui = array::filter($allowed, |$r| $r.kind = "ui");
  LET $api = array::filter($allowed, |$r| $r.kind = "api");
  RETURN {
    ui: array::map($ui, |$r| {
      key: $r.key, label: $r.label, description: $r.description,
      parent: $r.parent, sort: $r.sort
    }),
    api: array::map($api, |$r| $r.key),
    generated_at: time::now()
  };
};

-- ---------------------------------------------------------------------------
-- Row scope
-- ---------------------------------------------------------------------------
DEFINE TABLE IF NOT EXISTS row_scope SCHEMAFULL PERMISSIONS NONE;
DEFINE FIELD IF NOT EXISTS table_name ON row_scope TYPE string;
DEFINE FIELD IF NOT EXISTS strategy ON row_scope TYPE "ngac" | "tenant" | "all" | "none" DEFAULT "ngac";
DEFINE FIELD IF NOT EXISTS enabled ON row_scope TYPE bool DEFAULT true;
DEFINE FIELD IF NOT EXISTS note ON row_scope TYPE string DEFAULT "";
DEFINE FIELD IF NOT EXISTS updated_at ON row_scope TYPE datetime DEFAULT time::now();
DEFINE INDEX IF NOT EXISTS row_scope_table ON row_scope FIELDS table_name UNIQUE;

DEFINE FUNCTION OVERWRITE fn::row::strategy($table: string) -> string {
  LET $row = array::first(SELECT * FROM row_scope WHERE table_name = $table AND enabled = true LIMIT 1);
  IF $row = NONE {
    RETURN "ngac";
  };
  RETURN $row.strategy;
};

DEFINE FUNCTION OVERWRITE fn::row::scope_match($ctx: object, $row: object) -> bool {
  IF $row.tenant != NONE AND $row.tenant = $ctx.tenant_id {
    RETURN true;
  };
  IF $row.tenant = NONE AND $row.group != NONE AND $row.group = $ctx.group_id {
    RETURN true;
  };
  RETURN false;
};

-- Evaluate a row with an already-resolved strategy.
DEFINE FUNCTION OVERWRITE fn::row::visible_with_strategy($ctx: object, $strategy: string, $row: object) -> bool {
  IF $row = NONE OR $row = NULL {
    RETURN false;
  };
  IF $strategy = "all" {
    RETURN true;
  };
  IF $strategy = "none" {
    RETURN false;
  };
  IF $strategy = "tenant" {
    RETURN fn::row::scope_match($ctx, $row);
  };
  IF $row.node != NONE AND type::is_record($row.node) AND record::exists($row.node) {
    RETURN fn::resource::can_read_ctx($ctx, $row.node);
  };
  RETURN fn::row::scope_match($ctx, $row);
};

-- Row visibility for one already-fetched record.
DEFINE FUNCTION OVERWRITE fn::row::visible($ctx: object, $table: string, $row: object) -> bool {
  RETURN fn::row::visible_with_strategy($ctx, fn::row::strategy($table), $row);
};

-- Batch visibility reads the strategy once instead of performing the same
-- row_scope lookup for every candidate in list/search responses.
DEFINE FUNCTION OVERWRITE fn::row::filter($ctx: object, $table: string, $rows: array) -> array {
  LET $strategy = fn::row::strategy($table);
  IF $strategy = "all" {
    RETURN $rows;
  };
  IF $strategy = "none" {
    RETURN [];
  };
  RETURN array::filter($rows, |$row| fn::row::visible_with_strategy($ctx, $strategy, $row));
};

-- ---------------------------------------------------------------------------
-- Field policy
-- ---------------------------------------------------------------------------
DEFINE TABLE IF NOT EXISTS field_policy SCHEMAFULL PERMISSIONS NONE;
DEFINE FIELD IF NOT EXISTS table_name ON field_policy TYPE string;
DEFINE FIELD IF NOT EXISTS field ON field_policy TYPE string;
-- public | platform | tenant_admin | group_admin  (write also accepts none)
DEFINE FIELD IF NOT EXISTS read_role ON field_policy TYPE "public" | "platform" | "tenant_admin" | "group_admin" DEFAULT "public";
DEFINE FIELD IF NOT EXISTS read_action ON field_policy TYPE "mask" | "hide" DEFAULT "mask";
DEFINE FIELD IF NOT EXISTS write_role ON field_policy TYPE "public" | "platform" | "tenant_admin" | "group_admin" | "none" DEFAULT "public";
DEFINE FIELD IF NOT EXISTS mask ON field_policy TYPE string DEFAULT "***";
DEFINE FIELD IF NOT EXISTS enabled ON field_policy TYPE bool DEFAULT true;
DEFINE FIELD IF NOT EXISTS note ON field_policy TYPE string DEFAULT "";
DEFINE FIELD IF NOT EXISTS updated_at ON field_policy TYPE datetime DEFAULT time::now();
DEFINE INDEX IF NOT EXISTS field_policy_target ON field_policy FIELDS table_name, field UNIQUE;

DEFINE FUNCTION OVERWRITE fn::field::role_ok($ctx: object, $role: string) -> bool {
  RETURN fn::policy::role_ok($ctx, $role);
};

-- Apply an already-evaluated set of blocked fields to one response object.
DEFINE FUNCTION OVERWRITE fn::field::apply($row: any, $blocked: array) -> any {
  IF $row = NONE OR $row = NULL OR !type::is_object($row) OR array::len($blocked) = 0 {
    RETURN $row;
  };
  LET $hidden = array::map(array::filter($blocked, |$p| $p.read_action = "hide"), |$p| $p.field);
  LET $masked = array::filter($blocked, |$p| $p.read_action != "hide");
  LET $kept = IF array::len($hidden) = 0 { $row } ELSE { object::remove($row, $hidden) };
  IF array::len($masked) = 0 {
    RETURN $kept;
  };
  LET $pairs = array::map(object::entries($kept), |$e| {
    LET $hit = array::first(array::filter($masked, |$p| $p.field = $e[0]));
    IF $hit = NONE {
      RETURN $e;
    };
    RETURN [$e[0], $hit.mask];
  });
  RETURN object::from_entries($pairs);
};

-- Mask or drop fields after the row filter, so `node` remains available to NGAC.
DEFINE FUNCTION OVERWRITE fn::field::project($ctx: object, $table: string, $row: any) -> any {
  IF $row = NONE OR $row = NULL OR !type::is_object($row) {
    RETURN $row;
  };
  LET $policies = SELECT field, read_role, read_action, mask
    FROM field_policy WHERE table_name = $table AND enabled = true;
  LET $blocked = array::filter($policies, |$p| !fn::field::role_ok($ctx, $p.read_role));
  RETURN fn::field::apply($row, $blocked);
};

-- A response shares one caller and one policy set. Fetch policies and evaluate
-- role membership once, then apply the same mask to every row.
DEFINE FUNCTION OVERWRITE fn::field::project_all($ctx: object, $table: string, $rows: array) -> array {
  IF array::len($rows) = 0 {
    RETURN $rows;
  };
  LET $policies = SELECT field, read_role, read_action, mask
    FROM field_policy WHERE table_name = $table AND enabled = true;
  IF array::len($policies) = 0 {
    RETURN $rows;
  };
  LET $blocked = array::filter($policies, |$p| !fn::field::role_ok($ctx, $p.read_role));
  RETURN array::map($rows, |$r| fn::field::apply($r, $blocked));
};

-- Field names in $input this caller may not write (empty array = allowed).
DEFINE FUNCTION OVERWRITE fn::field::guard_write($ctx: object, $table: string, $input: any) -> array {
  IF $input = NONE OR !type::is_object($input) {
    RETURN [];
  };
  LET $policies = SELECT field, write_role
    FROM field_policy WHERE table_name = $table AND enabled = true AND write_role != "public";
  IF array::len($policies) = 0 {
    RETURN [];
  };
  LET $keys = object::keys($input);
  LET $hit = array::filter($policies, |$p| $p.field IN $keys AND !fn::field::role_ok($ctx, $p.write_role));
  RETURN array::map($hit, |$p| $p.field);
};
