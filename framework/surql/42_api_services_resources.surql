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

DEFINE FUNCTION OVERWRITE fn::resource::can_read($user_node: record, $obj_node: record) -> bool {
  LET $d = fn::ngac::check($user_node, $obj_node, "read");
  IF $d.allowed = true {
    RETURN true;
  };
  LET $m = fn::ngac::check($user_node, $obj_node, "manage");
  IF $m.allowed = true {
    RETURN true;
  };
  RETURN false;
};

DEFINE FUNCTION OVERWRITE fn::resource::can_write($user_node: record, $obj_node: record) -> bool {
  LET $d = fn::ngac::check($user_node, $obj_node, "write");
  IF $d.allowed = true {
    RETURN true;
  };
  LET $m = fn::ngac::check($user_node, $obj_node, "manage");
  IF $m.allowed = true {
    RETURN true;
  };
  RETURN false;
};

DEFINE FUNCTION OVERWRITE fn::resource::can_delete($user_node: record, $obj_node: record) -> bool {
  LET $d = fn::ngac::check($user_node, $obj_node, "delete");
  IF $d.allowed = true {
    RETURN true;
  };
  LET $m = fn::ngac::check($user_node, $obj_node, "manage");
  IF $m.allowed = true {
    RETURN true;
  };
  RETURN false;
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
  LET $can_write = fn::resource::can_write($ctx.user_node, $oa_node);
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
  CREATE ONLY $obj_node SET
    kind = "object",
    name = string::trim($title),
    tenant = $tenant_id,
    group = $group_id,
    sensitive = $oa_rec.sensitive,
    resource = $res.id,
    attrs = { resource_kind: $rkind };
  RELATE $obj_node->assign->$oa_node SET
    reason = "resource governance",
    created_by = $ctx.user_id;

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

  LET $visible = array::filter($candidates, |$r| fn::resource::can_read($ctx.user_node, $r.node));
  LET $filtered = IF $kind = "" { $visible } ELSE { array::filter($visible, |$r| $r.kind = $kind) };
  RETURN fn::http::ok(200, { count: array::len($filtered), resources: $filtered });
};

DEFINE FUNCTION OVERWRITE fn::api::resource_get($req: object) -> object {
  LET $ctx = $req.context.ctx;
  LET $res_id = fn::resource::resolve($req.params.id);
  IF $res_id = NONE {
    RETURN fn::http::error(404, "resource_not_found", "Resource was not found", {});
  };
  LET $res = SELECT * FROM ONLY $res_id;
  IF !fn::resource::can_read($ctx.user_node, $res.node) {
    LET $d = fn::ngac::check($ctx.user_node, $res.node, "read");
    RETURN fn::http::error(403, "forbidden", "You do not have read access to this resource", {
      reason: $d.reason
    });
  };
  RETURN fn::http::ok(200, $res);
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
  IF !fn::resource::can_write($ctx.user_node, $res.node) {
    LET $d = fn::ngac::check($ctx.user_node, $res.node, "write");
    RETURN fn::http::error(403, "forbidden", "You do not have write access to this resource", {
      reason: $d.reason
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
  UPDATE $res.node SET name = $title, updated_at = time::now();
  RETURN fn::http::ok(200, fn::util::one($updated));
};

DEFINE FUNCTION OVERWRITE fn::api::resource_delete($req: object) -> object {
  LET $ctx = $req.context.ctx;
  LET $res_id = fn::resource::resolve($req.params.id);
  IF $res_id = NONE {
    RETURN fn::http::error(404, "resource_not_found", "Resource was not found", {});
  };
  LET $res = SELECT * FROM ONLY $res_id;
  IF !fn::resource::can_delete($ctx.user_node, $res.node) {
    LET $d = fn::ngac::check($ctx.user_node, $res.node, "delete");
    RETURN fn::http::error(403, "forbidden", "You do not have delete access to this resource", {
      reason: $d.reason
    });
  };
  DELETE assign WHERE in = $res.node OR out = $res.node;
  DELETE assoc WHERE in = $res.node OR out = $res.node;
  DELETE prohibit WHERE in = $res.node OR out = $res.node;
  DELETE $res.node;
  DELETE $res_id;
  RETURN fn::http::ok(200, { deleted: true, id: $res_id, node: $res.node });
};