-- framework/surql/41_api_services_ngac.surql
-- NGAC decision / audit / graph inspection and policy-data CRUD services.

-- ---------------------------------------------------------------------------
-- Decision and explanation
-- ---------------------------------------------------------------------------
DEFINE FUNCTION OVERWRITE fn::api::ngac_check($req: object) -> object {
  LET $ctx = $req.context.ctx;
  LET $body = $req.body;
  IF $body = NONE OR !type::is_object($body) {
    RETURN fn::http::error(400, "invalid_body", "JSON object body is required", {});
  };
  LET $op = $body.op;
  IF !type::is_string($op) OR !($op IN $ngac_ops) {
    RETURN fn::http::error(400, "invalid_op", "op must be one of read, write, delete, manage", {});
  };

  LET $user_node = IF $body.user = NONE OR $body.user = NULL {
    $ctx.user_node
  } ELSE {
    fn::user::resolve_node($body.user)
  };
  IF $user_node = NONE {
    RETURN fn::http::error(404, "node_not_found", "User node was not found", { field: "user" });
  };
  IF $user_node != $ctx.user_node {
    LET $u_rec = SELECT * FROM ONLY $user_node;
    IF !fn::authz::can_read_policy_node($ctx, $u_rec) {
      RETURN fn::http::error(403, "forbidden", "Not allowed to evaluate another user", {});
    };
  };

  LET $object_node = fn::node::resolve($body.object);
  IF $object_node = NONE {
    RETURN fn::http::error(404, "node_not_found", "Object node was not found", { field: "object" });
  };

  LET $decision = IF $user_node = $ctx.user_node {
    fn::ngac::check_with_context($ctx, $object_node, $op)
  } ELSE {
    fn::ngac::check($user_node, $object_node, $op)
  };
  RETURN fn::http::ok(200, $decision);
};

DEFINE FUNCTION OVERWRITE fn::api::ngac_explain($req: object) -> object {
  LET $ctx = $req.context.ctx;
  LET $body = $req.body;
  IF $body = NONE OR !type::is_object($body) {
    RETURN fn::http::error(400, "invalid_body", "JSON object body is required", {});
  };
  LET $op = $body.op;
  IF !type::is_string($op) OR !($op IN $ngac_ops) {
    RETURN fn::http::error(400, "invalid_op", "op must be one of read, write, delete, manage", {});
  };

  LET $user_node = IF $body.user = NONE OR $body.user = NULL {
    $ctx.user_node
  } ELSE {
    fn::user::resolve_node($body.user)
  };
  IF $user_node = NONE {
    RETURN fn::http::error(404, "node_not_found", "User node was not found", { field: "user" });
  };
  LET $object_node = fn::node::resolve($body.object);
  IF $object_node = NONE {
    RETURN fn::http::error(404, "node_not_found", "Object node was not found", { field: "object" });
  };
  LET $obj_rec = SELECT * FROM ONLY $object_node;

  -- Explanation exposes policy topology, so it is restricted to administrators who may audit
  -- the object's tenant/group (platform, tenant admin, or owning group admin).
  IF !fn::authz::can_read_policy_node($ctx, $obj_rec) {
    RETURN fn::http::error(403, "forbidden", "Not allowed to audit this policy object", {});
  };

  LET $explanation = fn::ngac::explain($user_node, $object_node, $op);
  RETURN fn::http::ok(200, $explanation);
};

-- ---------------------------------------------------------------------------
-- Full NGAC graph inspection
--   GET /ngac/graph[?tenant=<slug>]
--   * tenant scoped: includes all tenant nodes, the tenant's group-scoped nodes, all edges
--     touching those nodes, and external nodes referenced by cross-boundary edges.
--   * platform without tenant: entire graph across all tenants/groups.
-- ---------------------------------------------------------------------------
DEFINE FUNCTION OVERWRITE fn::api::ngac_graph($req: object) -> object {
  LET $ctx = $req.context.ctx;
  LET $query = IF type::is_object($req.query) { $req.query } ELSE { {} };
  LET $raw_tenant = $query.tenant;
  LET $slug = IF type::is_string($raw_tenant) { string::trim($raw_tenant) } ELSE { "" };

  LET $tenant = IF $slug != "" {
    SELECT * FROM ONLY type::record("tenant", $slug)
  } ELSE IF $ctx.platform_admin {
    NONE
  } ELSE IF $ctx.tenant_id != NONE {
    SELECT * FROM ONLY $ctx.tenant_id
  } ELSE {
    NONE
  };
  IF $slug != "" AND $tenant = NONE {
    RETURN fn::http::error(404, "tenant_not_found", "Tenant was not found", { tenant: $slug });
  };
  IF $tenant = NONE {
    IF !$ctx.platform_admin {
      IF $ctx.group_id = NONE {
        RETURN fn::http::error(403, "tenant_required", "A tenant or group scope is required for non-platform accounts", {});
      };
      -- Group-scoped audit: all group-owned policy nodes plus edges touching them.
      LET $gid = $ctx.group_id;
      LET $g_nodes = SELECT * FROM node WHERE group = $gid AND tenant = NONE;
      LET $g_ids = array::map($g_nodes, |$n| $n.id);
      LET $g_assigns = SELECT * FROM assign WHERE in IN $g_ids OR out IN $g_ids;
      LET $g_assocs = SELECT * FROM assoc WHERE in IN $g_ids OR out IN $g_ids;
      LET $g_prohibits = SELECT * FROM prohibit WHERE in IN $g_ids OR out IN $g_ids;
      LET $g_governs = SELECT * FROM govern WHERE in IN $g_ids OR out IN $g_ids;
      LET $g_eps = array::union(
        array::union(
          array::union(array::map($g_assigns, |$e| $e.in), array::map($g_assigns, |$e| $e.out)),
          array::union(array::map($g_assocs, |$e| $e.in), array::map($g_assocs, |$e| $e.out))
        ),
        array::union(
          array::union(array::map($g_prohibits, |$e| $e.in), array::map($g_prohibits, |$e| $e.out)),
          array::union(array::map($g_governs, |$e| $e.in), array::map($g_governs, |$e| $e.out))
        )
      );
      LET $g_external_ids = array::complement(array::distinct($g_eps), $g_ids);
      LET $g_external = SELECT * FROM node WHERE id IN $g_external_ids;
      RETURN fn::http::ok(200, {
        scope: { type: "group", tenant: NONE, group: $gid },
        generated_at: time::now(),
        counts: {
          nodes: array::len($g_nodes) + array::len($g_external),
          scope_nodes: array::len($g_nodes),
          external_nodes: array::len($g_external),
          assign: array::len($g_assigns),
          assoc: array::len($g_assocs),
          prohibit: array::len($g_prohibits),
          govern: array::len($g_governs)
        },
        nodes: $g_nodes,
        external_nodes: $g_external,
        assign: $g_assigns,
        assoc: $g_assocs,
        prohibit: $g_prohibits,
        govern: $g_governs
      });
    };
    LET $all_nodes = SELECT * FROM node;
    LET $all_assign = SELECT * FROM assign;
    LET $all_assoc = SELECT * FROM assoc;
    LET $all_prohibit = SELECT * FROM prohibit;
    LET $all_govern = SELECT * FROM govern;
    RETURN fn::http::ok(200, {
      scope: { type: "all", tenant: NONE, group: NONE },
      generated_at: time::now(),
      counts: {
        nodes: array::len($all_nodes),
        scope_nodes: array::len($all_nodes),
        external_nodes: 0,
        assign: array::len($all_assign),
        assoc: array::len($all_assoc),
        prohibit: array::len($all_prohibit),
        govern: array::len($all_govern)
      },
      nodes: $all_nodes,
      external_nodes: [],
      assign: $all_assign,
      assoc: $all_assoc,
      prohibit: $all_prohibit,
      govern: $all_govern
    });
  };

  IF !fn::authz::can_audit_tenant($ctx, $tenant) {
    RETURN fn::http::error(403, "forbidden", "Not allowed to audit this tenant", {});
  };

  LET $scope_nodes = SELECT * FROM node
    WHERE tenant = $tenant.id OR ($tenant.group != NONE AND tenant = NONE AND group = $tenant.group);
  LET $scope_ids = array::map($scope_nodes, |$n| $n.id);

  LET $assigns = SELECT * FROM assign WHERE in IN $scope_ids OR out IN $scope_ids;
  LET $assocs = SELECT * FROM assoc WHERE in IN $scope_ids OR out IN $scope_ids;
  LET $prohibits = SELECT * FROM prohibit WHERE in IN $scope_ids OR out IN $scope_ids;
  LET $governs = SELECT * FROM govern WHERE in IN $scope_ids OR out IN $scope_ids;

  LET $a_in = array::map($assigns, |$e| $e.in);
  LET $a_out = array::map($assigns, |$e| $e.out);
  LET $s_in = array::map($assocs, |$e| $e.in);
  LET $s_out = array::map($assocs, |$e| $e.out);
  LET $p_in = array::map($prohibits, |$e| $e.in);
  LET $p_out = array::map($prohibits, |$e| $e.out);
  LET $g_in = array::map($governs, |$e| $e.in);
  LET $g_out = array::map($governs, |$e| $e.out);
  LET $eps1 = array::union($a_in, $a_out);
  LET $eps2 = array::union($s_in, $s_out);
  LET $eps3 = array::union($p_in, $p_out);
  LET $eps4 = array::union($g_in, $g_out);
  LET $endpoints = array::distinct(array::union(array::union($eps1, $eps2), array::union($eps3, $eps4)));
  LET $external_ids = array::complement($endpoints, $scope_ids);
  LET $external_nodes = SELECT * FROM node WHERE id IN $external_ids;

  RETURN fn::http::ok(200, {
    scope: {
      type: "tenant",
      tenant: $tenant.id,
      tenant_slug: record::id($tenant.id),
      tenant_name: $tenant.name,
      group: $tenant.group
    },
    generated_at: time::now(),
    counts: {
      nodes: array::len($scope_nodes) + array::len($external_nodes),
      scope_nodes: array::len($scope_nodes),
      external_nodes: array::len($external_nodes),
      assign: array::len($assigns),
      assoc: array::len($assocs),
      prohibit: array::len($prohibits),
      govern: array::len($governs)
    },
    nodes: $scope_nodes,
    external_nodes: $external_nodes,
    assign: $assigns,
    assoc: $assocs,
    prohibit: $prohibits,
    govern: $governs
  });
};

-- ---------------------------------------------------------------------------
-- Node CRUD
-- ---------------------------------------------------------------------------
DEFINE FUNCTION OVERWRITE fn::api::node_list($req: object) -> object {
  LET $ctx = $req.context.ctx;
  LET $query = IF type::is_object($req.query) { $req.query } ELSE { {} };
  LET $raw_tenant = $query.tenant;
  LET $slug = IF type::is_string($raw_tenant) { string::trim($raw_tenant) } ELSE { "" };
  LET $kind = IF type::is_string($query.kind) { string::trim($query.kind) } ELSE { "" };

  LET $tenant = IF $slug != "" {
    SELECT * FROM ONLY type::record("tenant", $slug)
  } ELSE IF $ctx.platform_admin {
    NONE
  } ELSE IF $ctx.tenant_id != NONE {
    SELECT * FROM ONLY $ctx.tenant_id
  } ELSE {
    NONE
  };
  IF $slug != "" AND $tenant = NONE {
    RETURN fn::http::error(404, "tenant_not_found", "Tenant was not found", { tenant: $slug });
  };

  LET $scoped = IF $tenant != NONE {
    IF !fn::authz::can_audit_tenant($ctx, $tenant) {
      RETURN fn::http::error(403, "forbidden", "Not allowed to read this tenant's policy graph", {});
    };
    SELECT * FROM node WHERE tenant = $tenant.id OR ($tenant.group != NONE AND tenant = NONE AND group = $tenant.group)
  } ELSE {
    IF $ctx.platform_admin {
      SELECT * FROM node
    } ELSE IF $ctx.group_id != NONE {
      LET $tenants = SELECT * FROM tenant WHERE group = $ctx.group_id;
      LET $tids = array::map($tenants, |$t| $t.id);
      SELECT * FROM node WHERE group = $ctx.group_id OR tenant IN $tids
    } ELSE {
      RETURN fn::http::error(403, "forbidden", "No tenant or group scope is available", {});
    }
  };

  IF $kind != "" AND !($kind IN ["user", "ua", "oa", "object", "pc"]) {
    RETURN fn::http::error(400, "invalid_kind", "kind must be user, ua, oa, object or pc", {});
  };
  LET $filtered = IF $kind = "" { $scoped } ELSE { array::filter($scoped, |$n| $n.kind = $kind) };
  RETURN fn::http::ok(200, { count: array::len($filtered), nodes: $filtered });
};

DEFINE FUNCTION OVERWRITE fn::api::node_get($req: object) -> object {
  LET $ctx = $req.context.ctx;
  LET $node_id = fn::node::resolve($req.params.id);
  IF $node_id = NONE {
    RETURN fn::http::error(404, "node_not_found", "Node was not found", {});
  };
  LET $rec = SELECT * FROM ONLY $node_id;
  IF !fn::authz::can_read_policy_node($ctx, $rec) {
    RETURN fn::http::error(403, "forbidden", "Not allowed to read this policy node", {});
  };
  RETURN fn::http::ok(200, $rec);
};

DEFINE FUNCTION OVERWRITE fn::api::node_create($req: object) -> object {
  LET $ctx = $req.context.ctx;
  LET $body = $req.body;
  IF $body = NONE OR !type::is_object($body) {
    RETURN fn::http::error(400, "invalid_body", "JSON object body is required", {});
  };
  LET $kind = $body.kind;
  IF !type::is_string($kind) OR !($kind IN ["user", "ua", "oa", "object", "pc"]) {
    RETURN fn::http::error(400, "invalid_kind", "kind must be user, ua, oa, object or pc", {});
  };
  IF $body.sensitive != NONE AND !type::is_bool($body.sensitive) {
    RETURN fn::http::error(400, "invalid_sensitive", "sensitive must be a boolean", {});
  };
  IF $body.attrs != NONE AND !type::is_object($body.attrs) {
    RETURN fn::http::error(400, "invalid_attrs", "attrs must be an object", {});
  };

  LET $raw_id = $body.id;
  LET $key = IF type::is_string($raw_id) AND string::trim($raw_id) != "" {
    string::trim($raw_id)
  } ELSE {
    $kind + "_" + string::replace(<string>rand::uuid::v7(), "-", "")
  };
  IF !string::matches($key, /^[A-Za-z0-9_-]{2,80}$/) {
    RETURN fn::http::error(400, "invalid_node_id", "id must match ^[A-Za-z0-9_-]{2,80}$", {});
  };
  LET $rec = type::record("node", $key);
  IF record::exists($rec) {
    RETURN fn::http::error(409, "node_exists", "Node already exists", { id: $rec });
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

  IF !$ctx.platform_admin {
    IF $tenant != NONE {
      IF !fn::authz::is_tenant_admin($ctx, $tenant) {
        RETURN fn::http::error(403, "forbidden", "Not allowed to create nodes in this tenant", {});
      };
    } ELSE IF $group != NONE {
      IF !fn::authz::is_group_admin($ctx, $group) {
        RETURN fn::http::error(403, "forbidden", "Not allowed to create nodes in this group", {});
      };
    } ELSE {
      RETURN fn::http::error(403, "forbidden", "Global nodes require a platform administrator", {});
    };
  };

  LET $name = IF type::is_string($body.name) AND string::trim($body.name) != "" {
    string::trim($body.name)
  } ELSE {
    $key
  };
  LET $sensitive = IF type::is_bool($body.sensitive) { $body.sensitive } ELSE { false };
  LET $attrs = IF type::is_object($body.attrs) { $body.attrs } ELSE { {} };
  LET $created = CREATE ONLY $rec SET
    kind = $kind,
    name = $name,
    tenant = $tenant_id,
    group = $group_id,
    sensitive = $sensitive,
    attrs = $attrs;
  RETURN fn::http::ok(201, $created);
};

DEFINE FUNCTION OVERWRITE fn::api::node_update($req: object) -> object {
  LET $ctx = $req.context.ctx;
  LET $body = $req.body;
  IF $body = NONE OR !type::is_object($body) {
    RETURN fn::http::error(400, "invalid_body", "JSON object body is required", {});
  };
  LET $node_id = fn::node::resolve($req.params.id);
  IF $node_id = NONE {
    RETURN fn::http::error(404, "node_not_found", "Node was not found", {});
  };
  LET $rec = SELECT * FROM ONLY $node_id;
  IF !fn::authz::can_manage_node($ctx, $rec) {
    RETURN fn::http::error(403, "forbidden", "Not allowed to modify this policy node", {});
  };
  IF $body.name != NONE AND (!type::is_string($body.name) OR string::trim($body.name) = "") {
    RETURN fn::http::error(400, "invalid_name", "name must be a non-empty string", {});
  };
  IF $body.sensitive != NONE AND !type::is_bool($body.sensitive) {
    RETURN fn::http::error(400, "invalid_sensitive", "sensitive must be a boolean", {});
  };
  IF $body.attrs != NONE AND !type::is_object($body.attrs) {
    RETURN fn::http::error(400, "invalid_attrs", "attrs must be an object", {});
  };
  LET $name = IF type::is_string($body.name) { string::trim($body.name) } ELSE { $rec.name };
  LET $sensitive = IF type::is_bool($body.sensitive) { $body.sensitive } ELSE { $rec.sensitive };
  LET $attrs = IF type::is_object($body.attrs) { $body.attrs } ELSE { $rec.attrs };
  LET $updated = UPDATE $node_id SET
    name = $name,
    sensitive = $sensitive,
    attrs = $attrs,
    updated_at = time::now();
  RETURN fn::http::ok(200, fn::util::one($updated));
};

DEFINE FUNCTION OVERWRITE fn::api::node_delete($req: object) -> object {
  LET $ctx = $req.context.ctx;
  LET $node_id = fn::node::resolve($req.params.id);
  IF $node_id = NONE {
    RETURN fn::http::error(404, "node_not_found", "Node was not found", {});
  };
  LET $rec = SELECT * FROM ONLY $node_id;
  IF !fn::authz::can_manage_node($ctx, $rec) {
    RETURN fn::http::error(403, "forbidden", "Not allowed to delete this policy node", {});
  };
  IF $node_id = type::record("node", "ua_platform_superadmin") {
    RETURN fn::http::error(409, "protected_node", "Platform bootstrap node cannot be deleted", {});
  };
  LET $asg = SELECT * FROM assign WHERE in = $node_id OR out = $node_id;
  LET $asc = SELECT * FROM assoc WHERE in = $node_id OR out = $node_id;
  LET $pro = SELECT * FROM prohibit WHERE in = $node_id OR out = $node_id;
  LET $gov = SELECT * FROM govern WHERE in = $node_id OR out = $node_id;
  -- REFERENCE fields + INLINE REFERENCES feed these <~ backlink lookups.
  LET $res = SELECT * FROM $node_id<~resource;
  LET $usr = SELECT * FROM $node_id<~app_user;
  LET $refs = {
    assign: array::len($asg),
    assoc: array::len($asc),
    prohibit: array::len($pro),
    govern: array::len($gov),
    resource: array::len($res),
    app_user: array::len($usr)
  };
  LET $total = $refs.assign + $refs.assoc + $refs.prohibit + $refs.govern + $refs.resource + $refs.app_user;
  IF $total > 0 {
    RETURN fn::http::error(409, "node_in_use", "Node is still referenced by graph edges or records", $refs);
  };
  DELETE $node_id;
  RETURN fn::http::ok(200, { deleted: true, id: $node_id });
};

-- ---------------------------------------------------------------------------
-- ASSIGN edge CRUD (child -> parent)
-- ---------------------------------------------------------------------------
DEFINE FUNCTION OVERWRITE fn::api::assign_create($req: object) -> object {
  LET $ctx = $req.context.ctx;
  LET $body = $req.body;
  IF $body = NONE OR !type::is_object($body) {
    RETURN fn::http::error(400, "invalid_body", "JSON object body is required", {});
  };
  LET $in_node = fn::node::resolve($body.in);
  IF $in_node = NONE {
    RETURN fn::http::error(404, "node_not_found", "in node was not found", { field: "in" });
  };
  LET $out_node = fn::node::resolve($body.out);
  IF $out_node = NONE {
    RETURN fn::http::error(404, "node_not_found", "out node was not found", { field: "out" });
  };
  LET $in_rec = SELECT * FROM ONLY $in_node;
  LET $out_rec = SELECT * FROM ONLY $out_node;

  LET $pair_ok =
    (($in_rec.kind = "user" AND $out_rec.kind = "ua")
     OR ($in_rec.kind = "ua" AND $out_rec.kind IN ["ua", "pc"])
     OR ($in_rec.kind = "oa" AND $out_rec.kind IN ["oa", "pc"])
     OR ($in_rec.kind = "object" AND $out_rec.kind = "oa"));
  IF !$pair_ok {
    RETURN fn::http::error(400, "invalid_assign_pair", "Unsupported ASSIGN pair", {
      in_kind: $in_rec.kind, out_kind: $out_rec.kind
    });
  };
  IF !fn::authz::can_manage_edge($ctx, $in_rec, $out_rec) {
    RETURN fn::http::error(403, "forbidden", "Not allowed to modify this edge", {});
  };
  LET $ancestors = fn::ngac::up($out_node, 64);
  IF $in_node IN $ancestors {
    RETURN fn::http::error(409, "would_cycle", "ASSIGN edge would introduce a cycle", {});
  };
  LET $until_parsed = fn::time::parse_until($body.until);
  IF $until_parsed.ok != true {
    RETURN fn::http::error(400, "invalid_until", $until_parsed.message, {});
  };
  LET $existing = SELECT * FROM assign WHERE in = $in_node AND out = $out_node LIMIT 1;
  IF array::len($existing) > 0 {
    RETURN fn::http::error(409, "edge_exists", "ASSIGN edge already exists", {});
  };
  LET $reason = IF type::is_string($body.reason) { $body.reason } ELSE { NONE };
  LET $created = RELATE $in_node->assign->$out_node SET
    until = $until_parsed.value,
    reason = $reason,
    created_by = $ctx.user_id;
  RETURN fn::http::ok(201, fn::util::one($created));
};

DEFINE FUNCTION OVERWRITE fn::api::assign_delete($req: object) -> object {
  LET $ctx = $req.context.ctx;
  LET $edge = fn::edge::resolve("assign", $req.params.id);
  IF $edge = NONE {
    RETURN fn::http::error(404, "edge_not_found", "ASSIGN edge was not found", {});
  };
  LET $rec = SELECT * FROM ONLY $edge;
  LET $in_rec = SELECT * FROM ONLY $rec.in;
  LET $out_rec = SELECT * FROM ONLY $rec.out;
  IF !fn::authz::can_manage_edge($ctx, $in_rec, $out_rec) {
    RETURN fn::http::error(403, "forbidden", "Not allowed to delete this edge", {});
  };
  DELETE $edge;
  RETURN fn::http::ok(200, { deleted: true, id: $edge });
};

-- ---------------------------------------------------------------------------
-- ASSOC edge CRUD (UA -> OA with ops)
-- ---------------------------------------------------------------------------
DEFINE FUNCTION OVERWRITE fn::api::assoc_create($req: object) -> object {
  LET $ctx = $req.context.ctx;
  LET $body = $req.body;
  IF $body = NONE OR !type::is_object($body) {
    RETURN fn::http::error(400, "invalid_body", "JSON object body is required", {});
  };
  LET $in_node = fn::node::resolve($body.in);
  IF $in_node = NONE {
    RETURN fn::http::error(404, "node_not_found", "in node was not found", { field: "in" });
  };
  LET $out_node = fn::node::resolve($body.out);
  IF $out_node = NONE {
    RETURN fn::http::error(404, "node_not_found", "out node was not found", { field: "out" });
  };
  LET $in_rec = SELECT * FROM ONLY $in_node;
  LET $out_rec = SELECT * FROM ONLY $out_node;
  IF $in_rec.kind != "ua" OR $out_rec.kind != "oa" {
    RETURN fn::http::error(400, "invalid_assoc_pair", "ASSOC must connect UA -> OA", {
      in_kind: $in_rec.kind, out_kind: $out_rec.kind
    });
  };
  IF !fn::ops::valid($body.ops) {
    RETURN fn::http::error(400, "invalid_ops", "ops must be a non-empty subset of read, write, delete, manage", {});
  };
  IF !fn::authz::can_manage_edge($ctx, $in_rec, $out_rec) {
    RETURN fn::http::error(403, "forbidden", "Not allowed to modify this edge", {});
  };
  LET $until_parsed = fn::time::parse_until($body.until);
  IF $until_parsed.ok != true {
    RETURN fn::http::error(400, "invalid_until", $until_parsed.message, {});
  };
  LET $group_slug = IF type::is_string($body.group) { string::trim($body.group) } ELSE { "" };
  LET $explicit_group = IF $group_slug != "" { SELECT * FROM ONLY type::record("group", $group_slug) } ELSE { NONE };
  IF $group_slug != "" AND $explicit_group = NONE {
    RETURN fn::http::error(404, "group_not_found", "Group was not found", { group: $group_slug });
  };
  LET $group_id = IF $explicit_group != NONE {
    $explicit_group.id
  } ELSE IF $in_rec.group != NONE {
    $in_rec.group
  } ELSE IF $out_rec.group != NONE {
    $out_rec.group
  } ELSE {
    NONE
  };
  LET $existing = SELECT * FROM assoc WHERE in = $in_node AND out = $out_node LIMIT 1;
  IF array::len($existing) > 0 {
    RETURN fn::http::error(409, "edge_exists", "ASSOC edge already exists", {});
  };
  LET $reason = IF type::is_string($body.reason) { $body.reason } ELSE { NONE };
  LET $created = RELATE $in_node->assoc->$out_node SET
    ops = $body.ops,
    until = $until_parsed.value,
    reason = $reason,
    group = $group_id,
    created_by = $ctx.user_id;
  RETURN fn::http::ok(201, fn::util::one($created));
};

DEFINE FUNCTION OVERWRITE fn::api::assoc_delete($req: object) -> object {
  LET $ctx = $req.context.ctx;
  LET $edge = fn::edge::resolve("assoc", $req.params.id);
  IF $edge = NONE {
    RETURN fn::http::error(404, "edge_not_found", "ASSOC edge was not found", {});
  };
  LET $rec = SELECT * FROM ONLY $edge;
  LET $in_rec = SELECT * FROM ONLY $rec.in;
  LET $out_rec = SELECT * FROM ONLY $rec.out;
  IF !fn::authz::can_manage_edge($ctx, $in_rec, $out_rec) {
    RETURN fn::http::error(403, "forbidden", "Not allowed to delete this edge", {});
  };
  DELETE $edge;
  RETURN fn::http::ok(200, { deleted: true, id: $edge });
};

-- ---------------------------------------------------------------------------
-- PROHIBIT edge CRUD (user|UA -> OA|object with ops)
-- ---------------------------------------------------------------------------
DEFINE FUNCTION OVERWRITE fn::api::prohibit_create($req: object) -> object {
  LET $ctx = $req.context.ctx;
  LET $body = $req.body;
  IF $body = NONE OR !type::is_object($body) {
    RETURN fn::http::error(400, "invalid_body", "JSON object body is required", {});
  };
  LET $in_node = fn::node::resolve($body.in);
  IF $in_node = NONE {
    RETURN fn::http::error(404, "node_not_found", "in node was not found", { field: "in" });
  };
  LET $out_node = fn::node::resolve($body.out);
  IF $out_node = NONE {
    RETURN fn::http::error(404, "node_not_found", "out node was not found", { field: "out" });
  };
  LET $in_rec = SELECT * FROM ONLY $in_node;
  LET $out_rec = SELECT * FROM ONLY $out_node;
  IF !($in_rec.kind IN ["user", "ua"]) OR !($out_rec.kind IN ["oa", "object"]) {
    RETURN fn::http::error(400, "invalid_prohibit_pair", "PROHIBIT must connect user|UA -> OA|object", {
      in_kind: $in_rec.kind, out_kind: $out_rec.kind
    });
  };
  IF !fn::ops::valid($body.ops) {
    RETURN fn::http::error(400, "invalid_ops", "ops must be a non-empty subset of read, write, delete, manage", {});
  };
  IF !fn::authz::can_manage_edge($ctx, $in_rec, $out_rec) {
    RETURN fn::http::error(403, "forbidden", "Not allowed to modify this edge", {});
  };
  LET $until_parsed = fn::time::parse_until($body.until);
  IF $until_parsed.ok != true {
    RETURN fn::http::error(400, "invalid_until", $until_parsed.message, {});
  };
  LET $group_slug = IF type::is_string($body.group) { string::trim($body.group) } ELSE { "" };
  LET $explicit_group = IF $group_slug != "" { SELECT * FROM ONLY type::record("group", $group_slug) } ELSE { NONE };
  IF $group_slug != "" AND $explicit_group = NONE {
    RETURN fn::http::error(404, "group_not_found", "Group was not found", { group: $group_slug });
  };
  LET $group_id = IF $explicit_group != NONE {
    $explicit_group.id
  } ELSE IF $in_rec.group != NONE {
    $in_rec.group
  } ELSE IF $out_rec.group != NONE {
    $out_rec.group
  } ELSE {
    NONE
  };
  LET $existing = SELECT * FROM prohibit WHERE in = $in_node AND out = $out_node LIMIT 1;
  IF array::len($existing) > 0 {
    RETURN fn::http::error(409, "edge_exists", "PROHIBIT edge already exists", {});
  };
  LET $reason = IF type::is_string($body.reason) { $body.reason } ELSE { NONE };
  LET $created = RELATE $in_node->prohibit->$out_node SET
    ops = $body.ops,
    until = $until_parsed.value,
    reason = $reason,
    group = $group_id,
    created_by = $ctx.user_id;
  RETURN fn::http::ok(201, fn::util::one($created));
};

DEFINE FUNCTION OVERWRITE fn::api::prohibit_delete($req: object) -> object {
  LET $ctx = $req.context.ctx;
  LET $edge = fn::edge::resolve("prohibit", $req.params.id);
  IF $edge = NONE {
    RETURN fn::http::error(404, "edge_not_found", "PROHIBIT edge was not found", {});
  };
  LET $rec = SELECT * FROM ONLY $edge;
  LET $in_rec = SELECT * FROM ONLY $rec.in;
  LET $out_rec = SELECT * FROM ONLY $rec.out;
  IF !fn::authz::can_manage_edge($ctx, $in_rec, $out_rec) {
    RETURN fn::http::error(403, "forbidden", "Not allowed to delete this edge", {});
  };
  DELETE $edge;
  RETURN fn::http::ok(200, { deleted: true, id: $edge });
};