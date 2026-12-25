-- framework/surql/42_api_services_resources.surql
-- Business resource CRUD. Every resource is paired 1:1 with an NGAC object node that is
-- assigned under a governing OA. Reads/writes/deletes are decided by fn::ngac::check.

DEFINE FUNCTION OVERWRITE fn::resource::resolve($value: any) -> option<record> {
  IF type::is_record($value) {
    IF string::starts_with(<string>$value, "resource:") AND record::exists($value) {
      RETURN $value;
    };
    RETURN NONE;
  };
  IF !type::is_string($value) OR string::trim($value) = "" {
    RETURN NONE;
  };
  LET $raw = string::trim($value);
  LET $id = IF string::starts_with($raw, "resource:") {
    string::slice($raw, 9)
  } ELSE {
    $raw
  };
  LET $rec = type::record("resource", $id);
  IF !record::exists($rec) {
    RETURN NONE;
  };
  RETURN $rec;
};

-- Context-aware helpers reuse the middleware/GraphQL principal's user closure.
-- The standalone variants compute it once and share it between the operation and
-- its manage fallback, rather than traversing the same user graph twice.
DEFINE FUNCTION OVERWRITE fn::resource::can_read_ctx($ctx: object, $obj_node: record) -> bool {
  LET $d = fn::ngac::check_with_context($ctx, $obj_node, "read");
  IF $d.allowed = true {
    RETURN true;
  };
  LET $m = fn::ngac::check_with_context($ctx, $obj_node, "manage");
  RETURN $m.allowed = true;
};

DEFINE FUNCTION OVERWRITE fn::resource::can_write_ctx($ctx: object, $obj_node: record) -> bool {
  LET $d = fn::ngac::check_with_context($ctx, $obj_node, "write");
  IF $d.allowed = true {
    RETURN true;
  };
  LET $m = fn::ngac::check_with_context($ctx, $obj_node, "manage");
  RETURN $m.allowed = true;
};

DEFINE FUNCTION OVERWRITE fn::resource::can_delete_ctx($ctx: object, $obj_node: record) -> bool {
  LET $d = fn::ngac::check_with_context($ctx, $obj_node, "delete");
  IF $d.allowed = true {
    RETURN true;
  };
  LET $m = fn::ngac::check_with_context($ctx, $obj_node, "manage");
  RETURN $m.allowed = true;
};

DEFINE FUNCTION OVERWRITE fn::resource::can_read($user_node: record, $obj_node: record) -> bool {
  LET $now = time::now();
  LET $ctx = { user_node: $user_node, user_closure: fn::ngac::up_user_at($user_node, 32, $now), authz_at: $now };
  RETURN fn::resource::can_read_ctx($ctx, $obj_node);
};

DEFINE FUNCTION OVERWRITE fn::resource::can_write($user_node: record, $obj_node: record) -> bool {
  LET $now = time::now();
  LET $ctx = { user_node: $user_node, user_closure: fn::ngac::up_user_at($user_node, 32, $now), authz_at: $now };
  RETURN fn::resource::can_write_ctx($ctx, $obj_node);
};

DEFINE FUNCTION OVERWRITE fn::resource::can_delete($user_node: record, $obj_node: record) -> bool {
  LET $now = time::now();
  LET $ctx = { user_node: $user_node, user_closure: fn::ngac::up_user_at($user_node, 32, $now), authz_at: $now };
  RETURN fn::resource::can_delete_ctx($ctx, $obj_node);
};

DEFINE FUNCTION OVERWRITE fn::api::resource_create($req: object) -> object {
  LET $ctx = $req.context.ctx;
  LET $body = $req.body;
  IF $body = NONE OR !type::is_object($body) {
    RETURN fn::http::error(400, "invalid_body", "JSON object body is required", {});
  };
  LET $title = $body.title;
  IF !type::is_string($title) OR string::trim($title) = "" {
    RETURN fn::http::error(400, "invalid_title", "title must be a non-empty string", {});
  };
  IF $body.content != NONE AND !type::is_string($body.content) {
    RETURN fn::http::error(400, "invalid_content", "content must be a string", {});
  };
  LET $rkind = IF type::is_string($body.kind) AND string::trim($body.kind) != "" {
    string::trim($body.kind)
  } ELSE {
    "document"
  };

  LET $forbidden_fields = fn::field::guard_write($ctx, "resource", $body);
  IF array::len($forbidden_fields) > 0 {
    RETURN fn::http::error(403, "field_forbidden", "Fields you may not write were rejected", {
      fields: $forbidden_fields
    });
  };

  LET $oa_node = fn::node::resolve($body.oa);
  IF $oa_node = NONE {
    RETURN fn::http::error(404, "node_not_found", "Governing OA node was not found", { field: "oa" });
  };
  LET $oa_rec = SELECT * FROM ONLY $oa_node;
  IF $oa_rec.kind != "oa" {
    RETURN fn::http::error(400, "oa_required", "oa must reference a node of kind oa", {});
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
  IF $tenant = NONE AND $group_id = NONE {
    RETURN fn::http::error(400, "scope_required", "A tenant or group scope is required", {});
  };

  IF $tenant != NONE {
    IF $oa_rec.tenant != $tenant_id {
      RETURN fn::http::error(400, "oa_scope_mismatch", "OA does not belong to the resource tenant", {});
    };
  } ELSE {
    IF $oa_rec.tenant != NONE OR $oa_rec.group != $group_id {
      RETURN fn::http::error(400, "oa_scope_mismatch", "OA must be a group-scoped node in the same group", {});
    };
  };

  LET $can_manage_oa = fn::authz::can_manage_node($ctx, $oa_rec);
  LET $can_write = fn::resource::can_write_ctx($ctx,$oa_node);
  IF !$can_manage_oa AND !$can_write {
    RETURN fn::http::error(403, "forbidden", "You cannot create resources under this OA", { oa: $oa_node });
  };

  LET $obj_key = "obj_" + string::replace(<string>rand::uuid::v7(), "-", "");
  LET $obj_node = type::record("node", $obj_key);
  LET $content = IF type::is_string($body.content) { $body.content } ELSE { "" };
  LET $res = CREATE ONLY resource SET
    title = string::trim($title),
    content = $content,
    kind = $rkind,
    tenant = $tenant_id,
    group = $group_id,
    oa = $oa_node,
    node = $obj_node,
    owner = $ctx.user_id;

  -- resource_bootstrap synchronously creates the paired object and GOVERN edge.
  RETURN fn::http::ok(201, {
    resource: $res,
    node: SELECT * FROM ONLY $obj_node
  });
};

DEFINE FUNCTION OVERWRITE fn::api::resource_list($req: object) -> object {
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

  LET $candidates = IF $tenant != NONE {
    SELECT * FROM resource
      WHERE tenant = $tenant.id OR ($tenant.group != NONE AND tenant = NONE AND group = $tenant.group)
  } ELSE IF $ctx.platform_admin {
    SELECT * FROM resource
  } ELSE IF $ctx.group_id != NONE {
    SELECT * FROM resource WHERE tenant = NONE AND group = $ctx.group_id
  } ELSE {
    RETURN fn::http::error(403, "forbidden", "No tenant or group scope is available", {});
  };

  LET $visible = fn::row::filter($ctx, "resource", $candidates);
  LET $filtered = IF $kind = "" { $visible } ELSE { array::filter($visible, |$r| $r.kind = $kind) };
  RETURN fn::http::ok(200, {
    count: array::len($filtered),
    resources: fn::field::project_all($ctx, "resource", $filtered)
  });
};

-- Full-text search over resource title/content (BM25 through the ngac_text
-- analyzer). Scope is resolved exactly like resource_list; the NGAC read check
-- runs per hit so search never leaks a document the caller cannot open.
--
-- 4.0.0 quirk that shapes this split: the MATCHES operand must be the function
-- parameter itself. `@@ $q` works, but aliasing it first (`LET $q2 = $q`) fails
-- IR lowering with "stale IR id: ir_lower::expr: value", `@1@ <string>$q` drops
-- the MATCHES clause entirely ("no MATCHES clause found"), and reaching into an
-- object (`$req.query.q`) fails too. Hence one thin function that owns the
-- predicate, and one service function that validates and formats.
DEFINE FUNCTION OVERWRITE fn::search::hits(
  $q: string, $tenant: any, $group: option<record>, $platform: bool, $limit: int
) -> array {
  LET $hits = IF $tenant != NONE {
    SELECT id, title, content, kind, tenant, group, node, owner, updated_at,
           search::score(1) AS score
      FROM resource
      WHERE search_text @@ $q
        AND (tenant = $tenant.id OR ($tenant.group != NONE AND tenant = NONE AND group = $tenant.group))
      ORDER BY score DESC LIMIT $limit
  } ELSE IF $platform {
    SELECT id, title, content, kind, tenant, group, node, owner, updated_at,
           search::score(1) AS score
      FROM resource
      WHERE search_text @@ $q
      ORDER BY score DESC LIMIT $limit
  } ELSE IF $group != NONE {
    SELECT id, title, content, kind, tenant, group, node, owner, updated_at,
           search::score(1) AS score
      FROM resource
      WHERE search_text @@ $q
        AND tenant = NONE AND group = $group
      ORDER BY score DESC LIMIT $limit
  } ELSE {
    []
  };
  RETURN $hits;
};

DEFINE FUNCTION OVERWRITE fn::api::search($req: object) -> object {
  LET $ctx = $req.context.ctx;
  LET $query = IF type::is_object($req.query) { $req.query } ELSE { {} };
  LET $raw_q = IF type::is_string($query.q) { string::trim($query.q) } ELSE { "" };
  IF string::len($raw_q) < 2 {
    RETURN fn::http::error(400, "invalid_search_query", "q must contain at least 2 characters", {});
  };
  -- Query-string values always arrive as strings, so limit needs an explicit
  -- int coercion; type::int returns NONE for anything that is not numeric.
  LET $raw_limit = $query.limit;
  LET $limit = IF type::is_int($raw_limit) {
    $raw_limit
  } ELSE IF type::is_string($raw_limit) {
    type::int($raw_limit)
  } ELSE {
    20
  };
  IF $limit = NONE OR $limit < 1 OR $limit > 50 {
    RETURN fn::http::error(400, "invalid_search_limit", "limit must be between 1 and 50", {});
  };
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

  IF $tenant = NONE AND !$ctx.platform_admin AND $ctx.group_id = NONE {
    RETURN fn::http::error(403, "forbidden", "No tenant or group scope is available", {});
  };

  -- The full-text predicate must stay inside the scoped WHERE clause: filtering
  -- afterwards in SurrealQL would score every document in the database.
  LET $hits = fn::search::hits($raw_q, $tenant, $ctx.group_id, $ctx.platform_admin, $limit);

  LET $visible = fn::row::filter($ctx, "resource", $hits);
  LET $rows = array::map($visible, |$r| {
    id: $r.id,
    title: $r.title,
    kind: $r.kind,
    tenant: $r.tenant,
    group: $r.group,
    node: $r.node,
    score: $r.score,
    content: $r.content
  });
  LET $results = fn::field::project_all($ctx, "resource", $rows);
  RETURN fn::http::ok(200, { query: $raw_q, count: array::len($results), results: $results });
};

DEFINE FUNCTION OVERWRITE fn::api::resource_get($req: object) -> object {
  LET $ctx = $req.context.ctx;
  LET $res_id = fn::resource::resolve($req.params.id);
  IF $res_id = NONE {
    RETURN fn::http::error(404, "resource_not_found", "Resource was not found", {});
  };
  LET $res = SELECT * FROM ONLY $res_id;
  IF !fn::row::visible($ctx, "resource", $res) {
    LET $d = fn::ngac::check_with_context($ctx, $res.node, "read");
    RETURN fn::http::error(403, "forbidden", "You do not have read access to this resource", {
      reason: $d.reason
    });
  };
  RETURN fn::http::ok(200, fn::field::project($ctx, "resource", $res));
};

DEFINE FUNCTION OVERWRITE fn::api::resource_update($req: object) -> object {
  LET $ctx = $req.context.ctx;
  LET $body = $req.body;
  IF $body = NONE OR !type::is_object($body) {
    RETURN fn::http::error(400, "invalid_body", "JSON object body is required", {});
  };
  LET $res_id = fn::resource::resolve($req.params.id);
  IF $res_id = NONE {
    RETURN fn::http::error(404, "resource_not_found", "Resource was not found", {});
  };
  LET $res = SELECT * FROM ONLY $res_id;
  IF !fn::resource::can_write_ctx($ctx,$res.node) {
    LET $d = fn::ngac::check_with_context($ctx, $res.node, "write");
    RETURN fn::http::error(403, "forbidden", "You do not have write access to this resource", {
      reason: $d.reason
    });
  };
  LET $forbidden_fields = fn::field::guard_write($ctx, "resource", $body);
  IF array::len($forbidden_fields) > 0 {
    RETURN fn::http::error(403, "field_forbidden", "Fields you may not write were rejected", {
      fields: $forbidden_fields
    });
  };
  IF $body.title != NONE AND (!type::is_string($body.title) OR string::trim($body.title) = "") {
    RETURN fn::http::error(400, "invalid_title", "title must be a non-empty string", {});
  };
  IF $body.content != NONE AND !type::is_string($body.content) {
    RETURN fn::http::error(400, "invalid_content", "content must be a string", {});
  };
  IF $body.kind != NONE AND !type::is_string($body.kind) {
    RETURN fn::http::error(400, "invalid_kind", "kind must be a string", {});
  };
  LET $title = IF type::is_string($body.title) { string::trim($body.title) } ELSE { $res.title };
  LET $content = IF type::is_string($body.content) { $body.content } ELSE { $res.content };
  LET $rkind = IF type::is_string($body.kind) { string::trim($body.kind) } ELSE { $res.kind };
  LET $updated = UPDATE $res_id SET
    title = $title,
    content = $content,
    kind = $rkind,
    updated_at = time::now();
  -- resource_sync_node updates the object-node projection automatically.
  RETURN fn::http::ok(200, fn::field::project($ctx, "resource", fn::util::one($updated)));
};

DEFINE FUNCTION OVERWRITE fn::api::resource_delete($req: object) -> object {
  LET $ctx = $req.context.ctx;
  LET $res_id = fn::resource::resolve($req.params.id);
  IF $res_id = NONE {
    RETURN fn::http::error(404, "resource_not_found", "Resource was not found", {});
  };
  LET $res = SELECT * FROM ONLY $res_id;
  IF !fn::resource::can_delete_ctx($ctx, $res.node) {
    LET $d = fn::ngac::check_with_context($ctx, $res.node, "delete");
    RETURN fn::http::error(403, "forbidden", "You do not have delete access to this resource", {
      reason: $d.reason
    });
  };
  -- resource_cleanup removes policy incidents, GOVERN and the object node.
  DELETE $res_id;
  RETURN fn::http::ok(200, { deleted: true, id: $res_id, node: $res.node });
};