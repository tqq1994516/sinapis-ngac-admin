-- framework/surql/47_type_ddl.surql
-- Native-type (DEFINE TYPE) request queue.
--
-- Why a queue and not a direct call: SurrealDB runs DDL at the session's auth
-- level. A RECORD access user cannot execute DEFINE TYPE from a Custom API body,
-- from inside a DEFINE FUNCTION body, or from an EVENT body -- all three fail
-- with "IAM error: Not enough permissions to perform this action" (verified on
-- 4.0.0). DEFINE TYPE is only executable by root / namespace / database owners
-- and editors.
--
-- So runtime type materialization is split in three steps:
--   1) tenant or group administrators file a request (this file, data only),
--   2) the platform superadmin approves or rejects it (this file),
--   3) a root-level applier executes DEFINE TYPE (scripts/apply_types.py).
-- The EVENT below auto-files a request for every newly registered enum tag type,
-- which is the only part of "trigger delegation" that can actually run.

DEFINE TABLE IF NOT EXISTS type_ddl SCHEMAFULL;
DEFINE FIELD IF NOT EXISTS name ON type_ddl TYPE string
  ASSERT string::matches($value, /^[a-z][a-z0-9_]{1,63}$/);
DEFINE FIELD IF NOT EXISTS body ON type_ddl TYPE string;
DEFINE FIELD IF NOT EXISTS status ON type_ddl TYPE "pending" | "approved" | "rejected" | "applied" | "failed" DEFAULT "pending";
DEFINE FIELD IF NOT EXISTS source ON type_ddl TYPE "tag_type" | "manual" DEFAULT "manual";
DEFINE FIELD IF NOT EXISTS tag_type ON type_ddl TYPE option<record<tag_type>> DEFAULT NONE;
DEFINE FIELD IF NOT EXISTS reason ON type_ddl TYPE string DEFAULT "";
DEFINE FIELD IF NOT EXISTS decision_note ON type_ddl TYPE string DEFAULT "";
DEFINE FIELD IF NOT EXISTS error ON type_ddl TYPE string DEFAULT "";
DEFINE FIELD IF NOT EXISTS requested_by ON type_ddl TYPE option<record<app_user>> DEFAULT NONE;
DEFINE FIELD IF NOT EXISTS requested_tenant ON type_ddl TYPE option<record<tenant>> DEFAULT NONE;
DEFINE FIELD IF NOT EXISTS requested_group ON type_ddl TYPE option<record<group>> DEFAULT NONE;
DEFINE FIELD IF NOT EXISTS approved_by ON type_ddl TYPE option<record<app_user>> DEFAULT NONE;
DEFINE FIELD IF NOT EXISTS approved_at ON type_ddl TYPE option<datetime> DEFAULT NONE;
DEFINE FIELD IF NOT EXISTS applied_at ON type_ddl TYPE option<datetime> DEFAULT NONE;
DEFINE FIELD IF NOT EXISTS created_at ON type_ddl TYPE datetime DEFAULT time::now();
DEFINE FIELD IF NOT EXISTS updated_at ON type_ddl TYPE option<datetime> DEFAULT NONE;
DEFINE INDEX IF NOT EXISTS type_ddl_status ON type_ddl FIELDS status;
DEFINE INDEX IF NOT EXISTS type_ddl_name ON type_ddl FIELDS name;

-- ---------------------------------------------------------------------------
-- Authorization: who may file, who may see, who may decide
-- ---------------------------------------------------------------------------
DEFINE FUNCTION OVERWRITE fn::ddl::can_request($ctx: object) -> bool {
  IF $ctx.platform_admin = true {
    RETURN true;
  };
  IF $ctx.tenant_id != NONE AND fn::authz::is_tenant_admin($ctx, $ctx.tenant_id) {
    RETURN true;
  };
  IF $ctx.group_id != NONE AND fn::authz::is_group_admin($ctx, $ctx.group_id) {
    RETURN true;
  };
  RETURN false;
};

DEFINE FUNCTION OVERWRITE fn::ddl::visible($ctx: object, $row: object) -> bool {
  IF $ctx.platform_admin = true {
    RETURN true;
  };
  IF $row.requested_tenant != NONE AND $ctx.tenant_id != NONE AND $row.requested_tenant = $ctx.tenant_id {
    RETURN true;
  };
  IF $row.requested_group != NONE AND $ctx.group_id != NONE AND $row.requested_group = $ctx.group_id {
    RETURN true;
  };
  RETURN $row.requested_by != NONE AND $row.requested_by = $ctx.user_id;
};

-- ---------------------------------------------------------------------------
-- Request filing
-- ---------------------------------------------------------------------------
DEFINE FUNCTION OVERWRITE fn::ddl::request($ctx: object, $input: object) -> object {
  IF !fn::ddl::can_request($ctx) {
    RETURN fn::http::error(403, "forbidden", "Only platform, tenant or group administrators may request a native type", {});
  };

  LET $name = IF type::is_string($input.name) { string::trim($input.name) } ELSE { "" };
  IF !string::matches($name, /^[a-z][a-z0-9_]{1,63}$/) {
    RETURN fn::http::error(400, "invalid_type_name", "Type name must match ^[a-z][a-z0-9_]{1,63}$", {});
  };
  IF $name IN ["string", "int", "float", "bool", "datetime", "duration", "record", "object", "array", "any", "none", "number", "decimal", "bytes", "uuid", "geometry", "set", "range", "file", "regex", "function", "literal", "option", "result", "references"] {
    RETURN fn::http::error(400, "reserved_type_name", "Type name collides with a built-in SurrealDB type", { name: $name });
  };

  LET $body = IF type::is_string($input.body) { string::trim($input.body) } ELSE { "" };
  IF $body = "" OR string::len($body) > 4000 {
    RETURN fn::http::error(400, "invalid_type_body", "Type body must be a non-empty string of at most 4000 characters", {});
  };
  -- The applier builds "DEFINE TYPE <name> AS <body>;". A semicolon would let a
  -- requester append a second statement, so it is refused here and again in the
  -- applier.
  IF string::matches($body, /[;]/) OR string::matches($body, /[\u0000-\u001f]/) {
    RETURN fn::http::error(400, "invalid_type_body", "Type body must be a single statement fragment without semicolons or control characters", {});
  };

  LET $pending = array::first(SELECT * FROM type_ddl WHERE name = $name AND status IN ["pending", "approved"] LIMIT 1);
  IF $pending != NONE {
    RETURN fn::http::error(409, "ddl_request_duplicate", "A pending or approved request already exists for this type name", { id: $pending.id, status: $pending.status });
  };

  LET $reason = IF type::is_string($input.reason) { string::trim($input.reason) } ELSE { "" };
  LET $source = IF $input.source = "tag_type" { "tag_type" } ELSE { "manual" };
  LET $tag_type = IF type::is_string($input.tag_type) AND record::exists(type::record("tag_type", $input.tag_type)) {
    type::record("tag_type", $input.tag_type)
  } ELSE {
    NONE
  };

  LET $row = CREATE type_ddl SET
    name = $name,
    body = $body,
    status = "pending",
    source = $source,
    tag_type = $tag_type,
    reason = $reason,
    requested_by = $ctx.user_id,
    requested_tenant = $ctx.tenant_id,
    requested_group = $ctx.group_id;

  RETURN fn::http::ok(201, { request: fn::util::one($row) });
};

-- ---------------------------------------------------------------------------
-- Listing (platform admin: all; tenant/group admin: own scope; requester: own)
-- ---------------------------------------------------------------------------
DEFINE FUNCTION OVERWRITE fn::ddl::list($ctx: object, $status: string) -> object {
  IF !fn::ddl::can_request($ctx) {
    RETURN fn::http::error(403, "forbidden", "Only platform, tenant or group administrators may inspect native type requests", {});
  };
  LET $all = SELECT * FROM type_ddl ORDER BY created_at DESC LIMIT 200;
  LET $scoped = array::filter($all, |$r| fn::ddl::visible($ctx, $r));
  LET $rows = IF $status = "" { $scoped } ELSE { array::filter($scoped, |$r| $r.status = $status) };
  RETURN fn::http::ok(200, { total: array::len($rows), requests: $rows });
};

-- ---------------------------------------------------------------------------
-- Decision (platform superadmin only)
-- ---------------------------------------------------------------------------
DEFINE FUNCTION OVERWRITE fn::ddl::decide($ctx: object, $id: string, $decision: string, $note: any) -> object {
  IF $ctx.platform_admin != true {
    RETURN fn::http::error(403, "forbidden", "Only a platform administrator can approve or reject a native type request", {});
  };
  IF $decision NOT IN ["approve", "reject"] {
    RETURN fn::http::error(400, "invalid_decision", "decision must be approve or reject", {});
  };
  LET $row = array::first(SELECT * FROM type_ddl WHERE id = type::record("type_ddl", $id) LIMIT 1);
  IF $row = NONE {
    RETURN fn::http::error(404, "ddl_request_not_found", "Native type request was not found", { id: $id });
  };
  IF $row.status != "pending" {
    RETURN fn::http::error(409, "ddl_request_not_pending", "Only a pending request can be decided", { status: $row.status });
  };
  LET $status = IF $decision = "approve" { "approved" } ELSE { "rejected" };
  LET $updated = UPDATE $row.id SET
    status = $status,
    decision_note = IF type::is_string($note) { string::trim($note) } ELSE { "" },
    approved_by = $ctx.user_id,
    approved_at = time::now(),
    updated_at = time::now();
  RETURN fn::http::ok(200, { request: fn::util::one($updated) });
};

-- ---------------------------------------------------------------------------
-- Trigger: an enum tag type auto-files its native ordered-enum candidate
-- ---------------------------------------------------------------------------
DEFINE EVENT OVERWRITE type_ddl_from_tag_type ON TABLE tag_type
WHEN $event = "CREATE" AND $after.kind = "enum"
THEN {
  LET $raw = "tag_" + $after.namespace + "_" + $after.name + "_v" + <string>$after.version;
  LET $name = string::slice($raw, 0, 63);
  LET $existing = array::first(SELECT * FROM type_ddl WHERE name = $name AND status IN ["pending", "approved", "applied"] LIMIT 1);
  IF $existing = NONE {
    LET $body = "'" + array::join($after.definition.cases, "' | '") + "'";
    CREATE type_ddl SET
      name = $name,
      body = $body,
      status = "pending",
      source = "tag_type",
      tag_type = $after.id,
      reason = "Auto-filed from enum tag type " + $after.ref;
  };
};
