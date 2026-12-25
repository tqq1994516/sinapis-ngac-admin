-- framework/surql/51_api_policy_routes.surql
-- Configuration + manifest endpoints for the route / row / field policies.
--
-- /auth/routes is what the browser router reads after sign-in: the database
-- decides which screens exist for this caller, the frontend only renders them.
-- The /admin/* endpoints are the console for those policies; they are gated by
-- the same route hook plus a platform-admin check inside the service function.

-- ---------------------------------------------------------------------------
-- Manifest for the client router
-- ---------------------------------------------------------------------------
DEFINE FUNCTION OVERWRITE fn::api::auth_routes($req: object) -> object {
  LET $ctx = $req.context.ctx;
  RETURN fn::http::ok(200, fn::route::manifest($ctx));
};

DEFINE API OVERWRITE '/auth/routes'
  FOR any
  PERMISSIONS FULL
  FOR get
    MIDDLEWARE api::res::body('json'), fn::mw::auth()
    PERMISSIONS WHERE fn::route::allow('api:get:/auth/routes')
    THEN { fn::api::auth_routes($request) };

-- ---------------------------------------------------------------------------
-- Route policies
-- ---------------------------------------------------------------------------
DEFINE FUNCTION OVERWRITE fn::api::route_list($req: object) -> object {
  LET $ctx = $req.context.ctx;
  IF $ctx.platform_admin != true {
    RETURN fn::http::error(403, "forbidden", "Only a platform administrator can inspect route policies", {});
  };
  LET $rows = SELECT * FROM route_policy ORDER BY kind ASC, sort ASC, key ASC;
  RETURN fn::http::ok(200, { total: array::len($rows), policies: $rows });
};

DEFINE FUNCTION OVERWRITE fn::route::upsert($ctx: object, $input: object) -> object {
  IF $ctx.platform_admin != true {
    RETURN fn::http::error(403, "forbidden", "Only a platform administrator can change route policies", {});
  };
  LET $key = IF type::is_string($input.key) { string::trim($input.key) } ELSE { "" };
  IF $key = "" {
    RETURN fn::http::error(400, "invalid_key", "key is required, e.g. api:get:/ngac/nodes or ui:resources", {});
  };
  LET $mode = IF type::is_string($input.mode) { $input.mode } ELSE { "authenticated" };
  IF $mode NOT IN ["authenticated", "platform", "tenant_admin", "group_admin", "ngac", "never"] {
    RETURN fn::http::error(400, "invalid_mode", "mode must be authenticated, platform, tenant_admin, group_admin, ngac or never", {});
  };
  LET $node = IF $mode = "ngac" { fn::node::resolve($input.node) } ELSE { NONE };
  IF $mode = "ngac" AND $node = NONE {
    RETURN fn::http::error(400, "invalid_node", "mode=ngac requires node to reference an existing node record", {});
  };
  LET $op = IF type::is_string($input.op) { string::trim($input.op) } ELSE { "" };
  IF $mode = "ngac" AND $op NOT IN ["read", "write", "delete", "manage"] {
    RETURN fn::http::error(400, "invalid_op", "mode=ngac requires op to be read, write, delete or manage", {});
  };

  LET $existing = fn::route::policy($key);
  LET $kind = IF type::is_string($input.kind) { $input.kind } ELSE IF $existing != NONE { $existing.kind } ELSE { "api" };
  LET $row = IF $existing = NONE {
    CREATE route_policy SET
      key = $key,
      kind = $kind,
      label = IF type::is_string($input.label) { $input.label } ELSE { "" },
      description = IF type::is_string($input.description) { $input.description } ELSE { "" },
      parent = IF type::is_string($input.parent) { $input.parent } ELSE { NONE },
      sort = IF type::is_int($input.sort) { $input.sort } ELSE { 100 },
      mode = $mode,
      node = $node,
      op = IF $mode = "ngac" { $op } ELSE { NONE },
      enabled = IF type::is_bool($input.enabled) { $input.enabled } ELSE { true }
  } ELSE {
    UPDATE $existing.id SET
      kind = $kind,
      label = IF type::is_string($input.label) { $input.label } ELSE { $existing.label },
      description = IF type::is_string($input.description) { $input.description } ELSE { $existing.description },
      parent = IF type::is_string($input.parent) { $input.parent } ELSE { $existing.parent },
      sort = IF type::is_int($input.sort) { $input.sort } ELSE { $existing.sort },
      mode = $mode,
      node = $node,
      op = IF $mode = "ngac" { $op } ELSE { NONE },
      enabled = IF type::is_bool($input.enabled) { $input.enabled } ELSE { $existing.enabled },
      updated_at = time::now()
  };
  RETURN fn::http::ok(200, { policy: fn::util::one($row) });
};

DEFINE FUNCTION OVERWRITE fn::api::route_upsert($req: object) -> object {
  RETURN fn::route::upsert($req.context.ctx, $req.body);
};

DEFINE API OVERWRITE '/admin/routes'
  FOR any
  PERMISSIONS FULL
  FOR get
    MIDDLEWARE api::res::body('json'), fn::mw::auth()
    PERMISSIONS WHERE fn::route::allow('api:get:/admin/routes')
    THEN { fn::api::route_list($request) }
  FOR post
    MIDDLEWARE api::req::body('json'), api::res::body('json'), fn::mw::auth()
    PERMISSIONS WHERE fn::route::allow('api:post:/admin/routes')
    THEN { fn::api::route_upsert($request) };

-- ---------------------------------------------------------------------------
-- Row scope
-- ---------------------------------------------------------------------------
DEFINE FUNCTION OVERWRITE fn::api::scope_list($req: object) -> object {
  LET $ctx = $req.context.ctx;
  IF $ctx.platform_admin != true {
    RETURN fn::http::error(403, "forbidden", "Only a platform administrator can inspect row scopes", {});
  };
  LET $rows = SELECT * FROM row_scope ORDER BY table_name ASC;
  RETURN fn::http::ok(200, { total: array::len($rows), scopes: $rows });
};

DEFINE FUNCTION OVERWRITE fn::row::upsert($ctx: object, $input: object) -> object {
  IF $ctx.platform_admin != true {
    RETURN fn::http::error(403, "forbidden", "Only a platform administrator can change row scopes", {});
  };
  LET $table = IF type::is_string($input.table_name) { string::trim($input.table_name) } ELSE { "" };
  IF $table = "" {
    RETURN fn::http::error(400, "invalid_table", "table_name is required", {});
  };
  LET $strategy = IF type::is_string($input.strategy) { $input.strategy } ELSE { "ngac" };
  IF $strategy NOT IN ["ngac", "tenant", "all", "none"] {
    RETURN fn::http::error(400, "invalid_strategy", "strategy must be ngac, tenant, all or none", {});
  };
  LET $existing = array::first(SELECT * FROM row_scope WHERE table_name = $table LIMIT 1);
  LET $row = IF $existing = NONE {
    CREATE row_scope SET
      table_name = $table,
      strategy = $strategy,
      enabled = IF type::is_bool($input.enabled) { $input.enabled } ELSE { true },
      note = IF type::is_string($input.note) { $input.note } ELSE { "" }
  } ELSE {
    UPDATE $existing.id SET
      strategy = $strategy,
      enabled = IF type::is_bool($input.enabled) { $input.enabled } ELSE { $existing.enabled },
      note = IF type::is_string($input.note) { $input.note } ELSE { $existing.note },
      updated_at = time::now()
  };
  RETURN fn::http::ok(200, { scope: fn::util::one($row) });
};

DEFINE FUNCTION OVERWRITE fn::api::scope_upsert($req: object) -> object {
  RETURN fn::row::upsert($req.context.ctx, $req.body);
};

DEFINE API OVERWRITE '/admin/scopes'
  FOR any
  PERMISSIONS FULL
  FOR get
    MIDDLEWARE api::res::body('json'), fn::mw::auth()
    PERMISSIONS WHERE fn::route::allow('api:get:/admin/scopes')
    THEN { fn::api::scope_list($request) }
  FOR post
    MIDDLEWARE api::req::body('json'), api::res::body('json'), fn::mw::auth()
    PERMISSIONS WHERE fn::route::allow('api:post:/admin/scopes')
    THEN { fn::api::scope_upsert($request) };

-- ---------------------------------------------------------------------------
-- Field policies
-- ---------------------------------------------------------------------------
DEFINE FUNCTION OVERWRITE fn::api::field_list($req: object) -> object {
  LET $ctx = $req.context.ctx;
  IF $ctx.platform_admin != true {
    RETURN fn::http::error(403, "forbidden", "Only a platform administrator can inspect field policies", {});
  };
  LET $table = IF type::is_string($req.query.table_name) { string::trim($req.query.table_name) } ELSE { "" };
  LET $rows = IF $table = "" {
    SELECT * FROM field_policy ORDER BY table_name ASC, field ASC
  } ELSE {
    SELECT * FROM field_policy WHERE table_name = $table ORDER BY field ASC
  };
  RETURN fn::http::ok(200, { total: array::len($rows), policies: $rows });
};

DEFINE FUNCTION OVERWRITE fn::field::upsert($ctx: object, $input: object) -> object {
  IF $ctx.platform_admin != true {
    RETURN fn::http::error(403, "forbidden", "Only a platform administrator can change field policies", {});
  };
  LET $table = IF type::is_string($input.table_name) { string::trim($input.table_name) } ELSE { "" };
  LET $field = IF type::is_string($input.field) { string::trim($input.field) } ELSE { "" };
  IF $table = "" OR $field = "" {
    RETURN fn::http::error(400, "invalid_target", "table_name and field are required", {});
  };
  LET $existing = array::first(SELECT * FROM field_policy WHERE table_name = $table AND field = $field LIMIT 1);
  LET $row = IF $existing = NONE {
    CREATE field_policy SET
      table_name = $table,
      field = $field,
      read_role = IF type::is_string($input.read_role) { $input.read_role } ELSE { "public" },
      read_action = IF type::is_string($input.read_action) { $input.read_action } ELSE { "mask" },
      write_role = IF type::is_string($input.write_role) { $input.write_role } ELSE { "public" },
      mask = IF type::is_string($input.mask) { $input.mask } ELSE { "***" },
      enabled = IF type::is_bool($input.enabled) { $input.enabled } ELSE { true },
      note = IF type::is_string($input.note) { $input.note } ELSE { "" }
  } ELSE {
    UPDATE $existing.id SET
      read_role = IF type::is_string($input.read_role) { $input.read_role } ELSE { $existing.read_role },
      read_action = IF type::is_string($input.read_action) { $input.read_action } ELSE { $existing.read_action },
      write_role = IF type::is_string($input.write_role) { $input.write_role } ELSE { $existing.write_role },
      mask = IF type::is_string($input.mask) { $input.mask } ELSE { $existing.mask },
      enabled = IF type::is_bool($input.enabled) { $input.enabled } ELSE { $existing.enabled },
      note = IF type::is_string($input.note) { $input.note } ELSE { $existing.note },
      updated_at = time::now()
  };
  RETURN fn::http::ok(200, { policy: fn::util::one($row) });
};

DEFINE FUNCTION OVERWRITE fn::api::field_upsert($req: object) -> object {
  RETURN fn::field::upsert($req.context.ctx, $req.body);
};

DEFINE API OVERWRITE '/admin/fields'
  FOR any
  PERMISSIONS FULL
  FOR get
    MIDDLEWARE api::res::body('json'), fn::mw::auth()
    PERMISSIONS WHERE fn::route::allow('api:get:/admin/fields')
    THEN { fn::api::field_list($request) }
  FOR post
    MIDDLEWARE api::req::body('json'), api::res::body('json'), fn::mw::auth()
    PERMISSIONS WHERE fn::route::allow('api:post:/admin/fields')
    THEN { fn::api::field_upsert($request) };
