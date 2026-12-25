-- framework/surql/30_auth_authz.surql
-- Native RECORD access, response helpers, authentication middleware and
-- policy-management authorization helpers. Every login returns an auth_session;
-- its stable record ID binds access tokens and refresh grants to one device.

-- ---------------------------------------------------------------------------
-- Native RECORD access for browser SDK authentication
--
-- The JS SDK uses this access only for SIGNUP / SIGNIN / refresh / revoke /
-- invalidate. Business data still goes through DEFINE API routes.
-- Existing seed users sign in with app_user.password_hash. Public sample signup
-- provisions an Acme member user node and assignment.
-- ---------------------------------------------------------------------------
DEFINE FUNCTION OVERWRITE fn::auth::signin($username: string, $password: string) {
  LET $user = SELECT * FROM ONLY app_user
    WHERE username = string::trim($username)
      AND active = true
      AND crypto::argon2::compare(password_hash, $password)
    LIMIT 1;
  IF $user = NONE {
    RETURN NONE;
  };
  LET $login_session = CREATE ONLY auth_session SET
    user = $user.id,
    expires_at = time::now() + 30d;
  UPDATE $user.id SET login_state = "online", last_login_at = time::now();
  RETURN SELECT * FROM ONLY $login_session.id;
};

DEFINE ACCESS OVERWRITE app_user ON DATABASE TYPE RECORD
  SIGNUP {
    LET $clean_username = string::trim($username);
    LET $display_name = string::trim($name ?? "");
    IF string::len($clean_username) < 3 OR string::len($password) < 8 THEN {
      THROW "invalid_signup_details";
    }; END;
    LET $user = CREATE ONLY app_user SET
      username = $clean_username,
      name = IF $display_name = "" THEN $clean_username ELSE $display_name END,
      password_hash = crypto::argon2::generate($password),
      active = true,
      tenant = tenant:acme,
      group = group:nova,
      node = NONE;
    LET $user_node = CREATE ONLY node SET
      kind = "user",
      name = $user.name,
      tenant = tenant:acme,
      group = group:nova,
      attrs = { username: $clean_username, source: "native_signup" };
    LET $user = UPDATE ONLY $user.id SET node = $user_node.id;
    RELATE $user_node->assign->node:ua_acme_member SET
      reason = "native signup default membership";
    LET $login_session = CREATE ONLY auth_session SET
      user = $user.id,
      expires_at = time::now() + 30d;
    UPDATE $user.id SET login_state = "online", last_login_at = time::now();
    RETURN $login_session;
  }
  SIGNIN (fn::auth::signin($username, $password))
  WITH REFRESH
  DURATION FOR GRANT 30d, FOR TOKEN 15m, FOR SESSION 30d
  -- AUTHENTICATE runs for signin, refresh and normal bearer authentication. A
  -- new jti is registered on the same session, so refresh never creates a device.
  AUTHENTICATE {
    LET $login_session = SELECT * FROM ONLY $auth;
    IF $login_session = NONE OR $login_session.user = NONE {
      THROW "auth_session_missing";
    };
    IF $login_session.login_state != "online" {
      THROW "auth_session_logged_out";
    };
    IF $login_session.expires_at <= time::now() {
      THROW "auth_session_expired";
    };
    LET $user = SELECT * FROM ONLY $login_session.user;
    IF $user = NONE OR $user.active != true {
      THROW "account_unavailable";
    };
    LET $tokens = array::filter($login_session.auth_tokens ?? [], |$t| $t.exp > time::unix());
    LET $matched = array::first(array::filter($tokens, |$t| $t.jti = $token.jti));
    IF $matched != NONE AND $matched.revoked = true {
      THROW "access_token_revoked";
    };
    IF $matched = NONE {
      LET $now = time::now();
      UPDATE $login_session.id SET
        auth_tokens = array::union($tokens, [{ jti: $token.jti, exp: $token.exp, revoked: false }]),
        last_login_at = $now,
        expires_at = $now + 30d;
      UPDATE $user.id SET login_state = "online", last_login_at = $now;
    };
    RETURN SELECT * FROM ONLY $login_session.id;
  };

-- ---------------------------------------------------------------------------
-- Response / HTTP helpers
-- ---------------------------------------------------------------------------
DEFINE FUNCTION OVERWRITE fn::http::ok($status: int, $data: any) -> object {
  RETURN { status: $status, body: { ok: true, data: $data } };
};

DEFINE FUNCTION OVERWRITE fn::util::one($v: any) -> any {
  IF type::is_array($v) {
    RETURN array::first($v);
  };
  RETURN $v;
};

DEFINE FUNCTION OVERWRITE fn::http::error($status: int, $code: string, $message: string, $details: any) -> object {
  RETURN {
    status: $status,
    body: { ok: false, error: { code: $code, message: $message, details: $details } }
  };
};

-- ---------------------------------------------------------------------------
-- Authentication middleware
-- SurrealDB validates Authorization: Bearer <native JWT> before the custom API
-- runs. $auth identifies the session; only its linked app_user enters the NGAC
-- context. Client-supplied device identifiers are never trusted.
-- ---------------------------------------------------------------------------
DEFINE FUNCTION OVERWRITE fn::mw::auth($req: object, $next: function) -> object {
  IF $auth = NONE {
    RETURN fn::http::error(401, "unauthorized", "A valid native RECORD access Bearer JWT is required", {});
  };

  LET $login_session = SELECT * FROM ONLY $auth;
  IF $login_session = NONE OR $login_session.login_state != "online"
      OR $login_session.expires_at <= time::now() {
    RETURN fn::http::error(401, "session_unavailable", "Login session is offline, expired or missing", {});
  };
  LET $user = SELECT * FROM ONLY $login_session.user;
  IF $user = NONE OR $user.active != true {
    RETURN fn::http::error(401, "account_unavailable", "Account is disabled or missing", {});
  };
  IF $user.node = NONE OR !record::exists($user.node) {
    RETURN fn::http::error(403, "account_not_provisioned", "Account has no NGAC user node", {});
  };

  LET $raw_tenant = $req.headers["x-tenant"];
  LET $tenant_slug = IF type::is_string($raw_tenant) { string::trim($raw_tenant) } ELSE { "" };
  LET $tenant_slug = IF $tenant_slug = "" AND $user.tenant != NONE { record::id($user.tenant) } ELSE { $tenant_slug };

  LET $tenant = IF $tenant_slug = "" { NONE } ELSE { SELECT * FROM ONLY type::record("tenant", $tenant_slug) };
  IF $tenant_slug != "" AND $tenant = NONE {
    RETURN fn::http::error(403, "tenant_unavailable", "Tenant does not exist or is not available", {});
  };
  IF $tenant != NONE AND $tenant.status != "active" {
    RETURN fn::http::error(403, "tenant_suspended", "Tenant is suspended", {});
  };

  LET $group = IF $tenant != NONE AND $tenant.group != NONE { $tenant.group } ELSE { $user.group };
  LET $platform = fn::ngac::is_member($user.node, type::record("node", "ua_platform_superadmin"));

  LET $ctx = {
    session_id: $login_session.id,
    user_id: $user.id,
    username: $user.username,
    name: $user.name,
    user_node: $user.node,
    home_tenant: $user.tenant,
    tenant_id: IF $tenant != NONE { $tenant.id } ELSE { NONE },
    tenant_slug: IF $tenant != NONE { record::id($tenant.id) } ELSE { NONE },
    tenant_name: IF $tenant != NONE { $tenant.name } ELSE { NONE },
    group_id: $group,
    platform_admin: $platform
  };

  RETURN $next($req + { context: { ctx: $ctx } });
};

-- ---------------------------------------------------------------------------
-- Policy-management authorization helpers
-- These use the same NGAC graph for administrative roles instead of a separate RBAC table.
-- ---------------------------------------------------------------------------
DEFINE FUNCTION OVERWRITE fn::authz::is_tenant_admin($ctx: object, $tenant: any) -> bool {
  LET $tid = IF type::is_object($tenant) { $tenant.id } ELSE { $tenant };
  IF $tid = NONE OR $tid = NULL {
    RETURN false;
  };
  LET $ua = type::record("node", "ua_" + record::id($tid) + "_admin");
  IF !record::exists($ua) {
    RETURN false;
  };
  RETURN fn::ngac::is_member($ctx.user_node, $ua);
};

DEFINE FUNCTION OVERWRITE fn::authz::is_group_admin($ctx: object, $group: any) -> bool {
  LET $gid = IF type::is_object($group) { $group.id } ELSE { $group };
  IF $gid = NONE OR $gid = NULL {
    RETURN false;
  };
  LET $ua = type::record("node", "ua_group_" + record::id($gid) + "_admin");
  IF !record::exists($ua) {
    RETURN false;
  };
  RETURN fn::ngac::is_member($ctx.user_node, $ua);
};

DEFINE FUNCTION OVERWRITE fn::authz::can_manage_tenant($ctx: object, $tenant: any) -> bool {
  IF $ctx.platform_admin = true {
    RETURN true;
  };
  RETURN fn::authz::is_tenant_admin($ctx, $tenant);
};

DEFINE FUNCTION OVERWRITE fn::authz::can_manage_group($ctx: object, $group: any) -> bool {
  IF $ctx.platform_admin = true {
    RETURN true;
  };
  RETURN fn::authz::is_group_admin($ctx, $group);
};

DEFINE FUNCTION OVERWRITE fn::authz::can_audit_tenant($ctx: object, $tenant: any) -> bool {
  IF $ctx.platform_admin = true {
    RETURN true;
  };
  LET $trec = IF type::is_object($tenant) { $tenant } ELSE { SELECT * FROM ONLY $tenant };
  IF $trec = NONE OR $trec = NULL {
    RETURN false;
  };
  IF fn::authz::is_tenant_admin($ctx, $trec) {
    RETURN true;
  };
  IF $trec.group != NONE AND fn::authz::is_group_admin($ctx, $trec.group) {
    RETURN true;
  };
  RETURN false;
};

DEFINE FUNCTION OVERWRITE fn::authz::can_manage_node($ctx: object, $node: object) -> bool {
  IF $node = NONE OR $node = NULL {
    RETURN false;
  };
  IF $ctx.platform_admin = true {
    RETURN true;
  };
  IF $node.tenant != NONE {
    RETURN fn::authz::is_tenant_admin($ctx, $node.tenant);
  };
  IF $node.group != NONE {
    RETURN fn::authz::is_group_admin($ctx, $node.group);
  };
  RETURN false;
};

-- Decide whether $ctx may create/delete an edge between two nodes.
-- Rules:
--   * platform superadmin: anything
--   * tenant-internal edge (both endpoints in same tenant): tenant admin of that tenant
--   * cross-tenant edge, or an edge touching a group-scoped node: group admin of that group,
--     provided every tenant endpoint belongs to that group and every group-owned endpoint
--     belongs to the same group. Tenant admins can never create cross-tenant edges.
DEFINE FUNCTION OVERWRITE fn::authz::can_manage_edge($ctx: object, $in_node: object, $out_node: object) -> bool {
  IF $in_node = NONE OR $out_node = NONE OR $in_node = NULL OR $out_node = NULL {
    RETURN false;
  };
  IF $ctx.platform_admin = true {
    RETURN true;
  };
  LET $tin = $in_node.tenant;
  LET $tout = $out_node.tenant;
  IF $tin != NONE AND $tout != NONE {
    IF $tin != $tout {
      RETURN false;
    };
    RETURN fn::authz::is_tenant_admin($ctx, $tin);
  };

  -- At least one endpoint is group-scoped (tenant = NONE).
  LET $group = IF $in_node.group != NONE { $in_node.group } ELSE { $out_node.group };
  IF $group = NONE {
    RETURN false;
  };
  IF $in_node.group != NONE AND $in_node.group != $group {
    RETURN false;
  };
  IF $out_node.group != NONE AND $out_node.group != $group {
    RETURN false;
  };
  IF !fn::authz::is_group_admin($ctx, $group) {
    RETURN false;
  };
  IF $tin != NONE {
    LET $tin_rec = SELECT * FROM ONLY $tin;
    IF $tin_rec = NONE OR $tin_rec.group != $group {
      RETURN false;
    };
  };
  IF $tout != NONE {
    LET $tout_rec = SELECT * FROM ONLY $tout;
    IF $tout_rec = NONE OR $tout_rec.group != $group {
      RETURN false;
    };
  };
  RETURN true;
};

-- ---------------------------------------------------------------------------
-- Validation helpers
-- ---------------------------------------------------------------------------
DEFINE FUNCTION OVERWRITE fn::node::resolve($value: any) -> option<record> {
  -- API JSON bodies may deliver record-looking strings already coerced to record values,
  -- so accept both record and string forms.
  IF type::is_record($value) {
    IF string::starts_with(<string>$value, "node:") AND record::exists($value) {
      RETURN $value;
    };
    RETURN NONE;
  };
  IF !type::is_string($value) {
    RETURN NONE;
  };
  LET $raw = string::trim($value);
  IF $raw = "" {
    RETURN NONE;
  };
  LET $id = IF string::starts_with($raw, "node:") { string::slice($raw, 5) } ELSE { $raw };
  IF $id = "" {
    RETURN NONE;
  };
  LET $rec = type::record("node", $id);
  IF !record::exists($rec) {
    RETURN NONE;
  };
  RETURN $rec;
};

DEFINE FUNCTION OVERWRITE fn::edge::resolve($table: string, $value: any) -> option<record> {
  IF type::is_record($value) {
    IF string::starts_with(<string>$value, $table + ":") AND record::exists($value) {
      RETURN $value;
    };
    RETURN NONE;
  };
  IF !type::is_string($value) OR string::trim($value) = "" {
    RETURN NONE;
  };
  LET $raw = string::trim($value);
  LET $prefix = $table + ":";
  LET $id = IF string::starts_with($raw, $prefix) {
    string::slice($raw, string::len($prefix))
  } ELSE {
    $raw
  };
  LET $rec = type::record($table, $id);
  IF !record::exists($rec) {
    RETURN NONE;
  };
  RETURN $rec;
};

DEFINE FUNCTION OVERWRITE fn::user::resolve_node($value: any) -> option<record> {
  -- Resolve a user reference to its NGAC user node. Accepts a user node id/string,
  -- or a username / app_user id.
  LET $as_node = fn::node::resolve($value);
  IF $as_node != NONE {
    LET $n = SELECT * FROM ONLY $as_node;
    IF $n != NONE AND $n.kind = "user" {
      RETURN $as_node;
    };
  };
  IF type::is_string($value) {
    LET $raw = string::trim($value);
    IF $raw = "" {
      RETURN NONE;
    };
    LET $username = IF string::starts_with($raw, "app_user:") {
      string::slice($raw, 9)
    } ELSE {
      $raw
    };
    LET $u = SELECT * FROM app_user WHERE username = $username LIMIT 1;
    IF array::len($u) = 1 AND $u[0].node != NONE {
      RETURN $u[0].node;
    };
  } ELSE IF type::is_record($value) AND string::starts_with(<string>$value, "app_user:") {
    LET $u = SELECT * FROM ONLY $value;
    IF $u != NONE AND $u.node != NONE {
      RETURN $u.node;
    };
  };
  RETURN NONE;
};

DEFINE FUNCTION OVERWRITE fn::authz::can_read_policy_node($ctx: object, $node: object) -> bool {
  IF $node = NONE OR $node = NULL {
    RETURN false;
  };
  IF $ctx.platform_admin = true {
    RETURN true;
  };
  IF $node.tenant != NONE {
    RETURN fn::authz::can_audit_tenant($ctx, $node.tenant);
  };
  IF $node.group != NONE {
    RETURN fn::authz::is_group_admin($ctx, $node.group);
  };
  RETURN false;
};

DEFINE FUNCTION OVERWRITE fn::ops::valid($ops: any) -> bool {
  IF !type::is_array($ops) OR array::len($ops) = 0 {
    RETURN false;
  };
  RETURN array::all($ops, |$op| type::is_string($op) AND $op IN $ngac_ops);
};

-- Returns { ok, value: option<datetime>, message }. `NONE`/null = indefinite (permanent).
DEFINE FUNCTION OVERWRITE fn::time::parse_until($raw: any) -> object {
  IF $raw = NONE OR $raw = NULL {
    RETURN { ok: true, value: NONE, message: "indefinite" };
  };
  IF type::is_datetime($raw) {
    IF $raw <= time::now() {
      RETURN { ok: false, value: NONE, message: "until must be in the future" };
    };
    RETURN { ok: true, value: $raw, message: "ok" };
  };
  IF !type::is_string($raw) {
    RETURN { ok: false, value: NONE, message: "until must be an ISO-8601 datetime string or null" };
  };
  LET $txt = string::trim($raw);
  -- Convenience: relative durations such as "+7d", "+12h", "+30m", "+2w".
  IF string::matches($txt, /^\+\d+[mhdw]$/) {
    LET $dur = <duration> string::slice($txt, 1);
    LET $dt_rel = time::now() + $dur;
    IF $dt_rel <= time::now() {
      RETURN { ok: false, value: NONE, message: "until must be in the future" };
    };
    RETURN { ok: true, value: $dt_rel, message: "ok" };
  };
  IF !string::matches($txt, /^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d+)?(Z|[+-]\d{2}:\d{2})$/) {
    RETURN { ok: false, value: NONE, message: "until must be an ISO-8601 datetime string or a relative duration like +7d" };
  };
  LET $dt = <datetime> $txt;
  IF $dt <= time::now() {
    RETURN { ok: false, value: NONE, message: "until must be in the future" };
  };
  RETURN { ok: true, value: $dt, message: "ok" };
};

-- Business scope of a resource / node for tenant filters.
DEFINE FUNCTION OVERWRITE fn::scope::resource_visible($tenant: option<record<tenant>>, $group: option<record<group>>, $ctx_tenant: option<record<tenant>>, $ctx_group: option<record<group>>) -> bool {
  IF $tenant != NONE AND $tenant = $ctx_tenant {
    RETURN true;
  };
  IF $tenant = NONE AND $group != NONE AND $group = $ctx_group {
    RETURN true;
  };
  RETURN false;
};