-- framework/surql/43_api_services_admin.surql
-- Platform / group / tenant bootstrap and user provisioning APIs.

DEFINE FUNCTION OVERWRITE fn::api::group_create($req: object) -> object {
  LET $ctx = $req.context.ctx;
  IF !$ctx.platform_admin {
    RETURN fn::http::error(403, "forbidden", "Only a platform administrator can create groups", {});
  };
  LET $body = $req.body;
  IF $body = NONE OR !type::is_object($body) {
    RETURN fn::http::error(400, "invalid_body", "JSON object body is required", {});
  };
  LET $slug = $body.slug;
  IF !type::is_string($slug) OR !string::matches(string::trim($slug), /^[a-z0-9_-]{2,48}$/) {
    RETURN fn::http::error(400, "invalid_slug", "slug must match ^[a-z0-9_-]{2,48}$", {});
  };
  LET $slug = string::trim($slug);
  LET $name = IF type::is_string($body.name) AND string::trim($body.name) != "" {
    string::trim($body.name)
  } ELSE {
    $slug
  };
  LET $rec = type::record("group", $slug);
  IF record::exists($rec) {
    RETURN fn::http::error(409, "group_exists", "Group already exists", {});
  };

  LET $grp = CREATE ONLY $rec SET name = $name;
  LET $grp_id = $grp.id;

  LET $pc = type::record("node", "pc_group_" + $slug);
  LET $ua_all = type::record("node", "ua_group_" + $slug + "_all");
  LET $ua_admin = type::record("node", "ua_group_" + $slug + "_admin");
  LET $oa_shared = type::record("node", "oa_group_" + $slug + "_shared");

  CREATE ONLY $pc SET kind = "pc", name = "Group " + $name + " PC", group = $grp_id;
  CREATE ONLY $ua_all SET kind = "ua", name = "Group " + $name + " All", group = $grp_id;
  CREATE ONLY $ua_admin SET kind = "ua", name = "Group " + $name + " Admins", group = $grp_id;
  CREATE ONLY $oa_shared SET kind = "oa", name = "Group " + $name + " Shared", group = $grp_id;

  RELATE $ua_all->assign->$pc SET reason = "group bootstrap", created_by = $ctx.user_id;
  RELATE $ua_admin->assign->$ua_all SET reason = "group bootstrap", created_by = $ctx.user_id;
  RELATE $oa_shared->assign->$pc SET reason = "group bootstrap", created_by = $ctx.user_id;
  RELATE $ua_admin->assoc->$oa_shared SET
    ops = ["read", "write", "delete", "manage"],
    reason = "group bootstrap",
    group = $grp_id,
    created_by = $ctx.user_id;

  RETURN fn::http::ok(201, {
    group: $grp,
    bootstrap_nodes: [$pc, $ua_all, $ua_admin, $oa_shared]
  });
};

DEFINE FUNCTION OVERWRITE fn::api::tenant_create($req: object) -> object {
  LET $ctx = $req.context.ctx;
  IF !$ctx.platform_admin {
    RETURN fn::http::error(403, "forbidden", "Only a platform administrator can create tenants", {});
  };
  LET $body = $req.body;
  IF $body = NONE OR !type::is_object($body) {
    RETURN fn::http::error(400, "invalid_body", "JSON object body is required", {});
  };
  LET $slug = $body.slug;
  IF !type::is_string($slug) OR !string::matches(string::trim($slug), /^[a-z0-9_-]{2,48}$/) {
    RETURN fn::http::error(400, "invalid_slug", "slug must match ^[a-z0-9_-]{2,48}$", {});
  };
  LET $slug = string::trim($slug);
  LET $name = IF type::is_string($body.name) AND string::trim($body.name) != "" {
    string::trim($body.name)
  } ELSE {
    $slug
  };
  LET $group_slug = IF type::is_string($body.group) { string::trim($body.group) } ELSE { "" };
  LET $grp = IF $group_slug != "" { SELECT * FROM ONLY type::record("group", $group_slug) } ELSE { NONE };
  IF $group_slug != "" AND $grp = NONE {
    RETURN fn::http::error(404, "group_not_found", "Group was not found", { group: $group_slug });
  };

  LET $rec = type::record("tenant", $slug);
  IF record::exists($rec) {
    RETURN fn::http::error(409, "tenant_exists", "Tenant already exists", {});
  };

  LET $group_id = IF type::is_object($grp) { $grp.id } ELSE { $grp };
  LET $tenant = CREATE ONLY $rec SET name = $name, group = $group_id, status = "active";
  LET $tenant_id = $tenant.id;

  LET $pc = type::record("node", "pc_" + $slug);
  LET $ua_all = type::record("node", "ua_" + $slug + "_all");
  LET $ua_admin = type::record("node", "ua_" + $slug + "_admin");
  LET $ua_member = type::record("node", "ua_" + $slug + "_member");
  LET $oa_root = type::record("node", "oa_" + $slug + "_root");

  CREATE ONLY $pc SET kind = "pc", name = "Tenant " + $name + " PC", tenant = $tenant_id, group = $group_id;
  CREATE ONLY $ua_all SET kind = "ua", name = "Tenant " + $name + " All", tenant = $tenant_id, group = $group_id;
  CREATE ONLY $ua_admin SET kind = "ua", name = "Tenant " + $name + " Admins", tenant = $tenant_id, group = $group_id;
  CREATE ONLY $ua_member SET kind = "ua", name = "Tenant " + $name + " Members", tenant = $tenant_id, group = $group_id;
  CREATE ONLY $oa_root SET kind = "oa", name = "Tenant " + $name + " Root", tenant = $tenant_id, group = $group_id;

  RELATE $ua_all->assign->$pc SET reason = "tenant bootstrap", created_by = $ctx.user_id;
  RELATE $ua_admin->assign->$ua_all SET reason = "tenant bootstrap", created_by = $ctx.user_id;
  RELATE $ua_member->assign->$ua_all SET reason = "tenant bootstrap", created_by = $ctx.user_id;
  RELATE $oa_root->assign->$pc SET reason = "tenant bootstrap", created_by = $ctx.user_id;
  RELATE $ua_admin->assoc->$oa_root SET
    ops = ["read", "write", "delete", "manage"],
    reason = "tenant bootstrap",
    group = $group_id,
    created_by = $ctx.user_id;

  -- If the platform bootstrap superadmin node exists, grant it explicit access to the new
  -- tenant's root OA (this is the intended cross-tenant superadmin mechanism).
  LET $super = type::record("node", "ua_platform_superadmin");
  IF record::exists($super) {
    RELATE $super->assoc->$oa_root SET
      ops = ["read", "write", "delete", "manage"],
      reason = "platform superadmin tenant bootstrap",
      group = $group_id,
      created_by = $ctx.user_id;
  };

  RETURN fn::http::ok(201, {
    tenant: $tenant,
    bootstrap_nodes: [$pc, $ua_all, $ua_admin, $ua_member, $oa_root]
  });
};

DEFINE FUNCTION OVERWRITE fn::api::tenant_list($req: object) -> object {
  LET $ctx = $req.context.ctx;
  IF $ctx.platform_admin {
    LET $tenants = SELECT * FROM tenant;
    RETURN fn::http::ok(200, { count: array::len($tenants), tenants: $tenants });
  };
  -- Group administrators (even if they impersonate / belong to a tenant) see their group's tenants.
  IF $ctx.group_id != NONE AND fn::authz::is_group_admin($ctx, $ctx.group_id) {
    LET $tenants = SELECT * FROM tenant WHERE group = $ctx.group_id;
    RETURN fn::http::ok(200, { count: array::len($tenants), tenants: $tenants });
  };
  IF $ctx.tenant_id != NONE {
    LET $tenants = SELECT * FROM tenant WHERE id = $ctx.tenant_id;
    RETURN fn::http::ok(200, { count: array::len($tenants), tenants: $tenants });
  };
  RETURN fn::http::error(403, "forbidden", "No tenant or group scope is available", {});
};

DEFINE FUNCTION OVERWRITE fn::api::user_create($req: object) -> object {
  LET $ctx = $req.context.ctx;
  LET $body = $req.body;
  IF $body = NONE OR !type::is_object($body) {
    RETURN fn::http::error(400, "invalid_body", "JSON object body is required", {});
  };

  LET $username = $body.username;
  IF !type::is_string($username) OR !string::matches(string::trim($username), /^[A-Za-z0-9_-]{3,64}$/) {
    RETURN fn::http::error(400, "invalid_username", "username must match ^[A-Za-z0-9_-]{3,64}$", {});
  };
  LET $username = string::trim($username);
  LET $password = $body.password;
  IF !type::is_string($password) OR string::len($password) < 6 {
    RETURN fn::http::error(400, "invalid_password", "password must be at least 6 characters", {});
  };
  IF !type::is_array($body.uas) OR array::len($body.uas) = 0 {
    RETURN fn::http::error(400, "invalid_uas", "uas must be a non-empty array of UA node ids", {});
  };

  LET $existing = array::first(SELECT * FROM app_user WHERE username = $username LIMIT 1);
  IF $existing != NONE {
    RETURN fn::http::error(409, "username_exists", "Username already exists", {});
  };

  LET $tenant_slug = IF type::is_string($body.tenant) { string::trim($body.tenant) } ELSE { "" };
  LET $group_slug = IF type::is_string($body.group) { string::trim($body.group) } ELSE { "" };
  LET $tenant = IF $tenant_slug != "" {
    SELECT * FROM ONLY type::record("tenant", $tenant_slug)
  } ELSE IF $group_slug != "" {
    NONE
  } ELSE {
    $ctx.tenant_id
  };
  IF $tenant_slug != "" AND $tenant = NONE {
    RETURN fn::http::error(404, "tenant_not_found", "Tenant was not found", { tenant: $tenant_slug });
  };
  LET $group = IF $group_slug != "" {
    SELECT * FROM ONLY type::record("group", $group_slug)
  } ELSE IF $tenant != NONE {
    $tenant.group
  } ELSE {
    $ctx.group_id
  };
  IF $group_slug != "" AND $group = NONE {
    RETURN fn::http::error(404, "group_not_found", "Group was not found", { group: $group_slug });
  };
  LET $tenant_id = IF type::is_object($tenant) { $tenant.id } ELSE { $tenant };
  LET $group_id = IF type::is_object($group) { $group.id } ELSE { $group };
  IF $tenant != NONE AND $group_id != $tenant.group {
    RETURN fn::http::error(400, "scope_mismatch", "Group does not match the tenant's owning group", {});
  };

  -- Caller provisioning permission.
  IF !$ctx.platform_admin {
    IF $tenant != NONE {
      IF !fn::authz::is_tenant_admin($ctx, $tenant) {
        RETURN fn::http::error(403, "forbidden", "Not allowed to create users in this tenant", {});
      };
    } ELSE IF $group != NONE {
      IF !fn::authz::is_group_admin($ctx, $group) {
        RETURN fn::http::error(403, "forbidden", "Not allowed to create users in this group", {});
      };
    } ELSE {
      RETURN fn::http::error(403, "forbidden", "Only a platform administrator can create global users", {});
    };
  };

  -- Validate all requested UA assignment targets.
  LET $raw_uas = array::distinct($body.uas);
  LET $ua_nodes = array::map($raw_uas, |$u| fn::node::resolve($u));
  IF !array::all($ua_nodes, |$u| $u != NONE) {
    RETURN fn::http::error(404, "node_not_found", "One or more UA nodes were not found", {});
  };
  LET $ua_recs = SELECT * FROM node WHERE id IN $ua_nodes;
  IF array::len($ua_recs) != array::len($ua_nodes) {
    RETURN fn::http::error(404, "node_not_found", "One or more UA nodes were not found", {});
  };
  IF !array::all($ua_recs, |$u| $u.kind = "ua") {
    RETURN fn::http::error(400, "invalid_ua", "All uas entries must reference UA nodes", {});
  };
  IF !$ctx.platform_admin {
    IF $tenant != NONE {
      IF !array::all($ua_recs, |$u| $u.tenant = $tenant_id) {
        RETURN fn::http::error(403, "forbidden", "A tenant admin may only assign users to UAs of the same tenant", {});
      };
    } ELSE IF $group != NONE {
      IF !array::all($ua_recs, |$u| $u.tenant = NONE AND $u.group = $group_id) {
        RETURN fn::http::error(403, "forbidden", "A group admin may only assign users to UAs of the same group", {});
      };
    };
  };

  LET $raw_node_id = $body.node_id;
  LET $node_key = IF type::is_string($raw_node_id) AND string::trim($raw_node_id) != "" {
    string::trim($raw_node_id)
  } ELSE {
    "u_" + $username
  };
  IF !string::matches($node_key, /^[A-Za-z0-9_-]{2,80}$/) {
    RETURN fn::http::error(400, "invalid_node_id", "node_id must match ^[A-Za-z0-9_-]{2,80}$", {});
  };
  LET $user_node = type::record("node", $node_key);
  IF record::exists($user_node) {
    RETURN fn::http::error(409, "node_exists", "User node already exists", {});
  };
  LET $name = IF type::is_string($body.name) AND string::trim($body.name) != "" {
    string::trim($body.name)
  } ELSE {
    $username
  };

  LET $created_node = CREATE ONLY $user_node SET
    kind = "user",
    name = $name,
    tenant = $tenant_id,
    group = $group_id,
    attrs = { username: $username };
  LET $created_user = CREATE ONLY app_user SET
    username = $username,
    name = $name,
    password_hash = crypto::argon2::generate($password),
    active = true,
    tenant = $tenant_id,
    group = $group_id,
    node = $user_node;

  -- Assign the user to all requested UAs using the canonical NGAC edge.
  FOR $ua IN $ua_nodes {
    RELATE $user_node->assign->$ua SET reason = "user provisioning", created_by = $ctx.user_id;
  };
  RETURN fn::http::ok(201, {
    id: $created_user.id,
    username: $created_user.username,
    name: $created_user.name,
    active: $created_user.active,
    tenant: $created_user.tenant,
    group: $created_user.group,
    node: $created_user.node,
    uas: $ua_nodes
  });
};

DEFINE FUNCTION OVERWRITE fn::api::session_purge($req: object) -> object {
  LET $ctx = $req.context.ctx;
  IF !$ctx.platform_admin {
    RETURN fn::http::error(403, "forbidden", "Only a platform administrator can purge sessions", {});
  };
  LET $deleted = DELETE auth_session WHERE revoked_at != NONE OR refresh_expires_at < time::now();
  RETURN fn::http::ok(200, { deleted: array::len($deleted) });
};