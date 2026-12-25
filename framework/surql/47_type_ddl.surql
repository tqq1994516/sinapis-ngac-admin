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
--   3) the materialization runs:
--      a) automatically, from the RECORD access AUTHENTICATE clause. AUTHENTICATE
--         is evaluated with system privileges on every authenticated request, so
--         fn::ddl::auto_apply() below can run eval::surql() without any root
--         session (verified on 4.0.0, including under
--         "--deny-arbitrary-query record,guest"). It only ever applies
--         source = "tag_type" rows, whose body is machine-built as 'a' | 'b' from
--         enum cases that are already constrained to ^[A-Za-z_][A-Za-z0-9_]{0,63}$
--         (25_tag_core.surql), so the generated statement cannot be malformed;
--      b) manually, for source = "manual" rows: a root session calls
--         fn::ddl::apply() / fn::ddl::apply_one(), which renders
--         "DEFINE TYPE OVERWRITE <name> AS <body>" from the approved row and
--         executes it with eval::surql(). No templating happens outside the
--         database: the server only needs "--allow-eval-query '*'" so that
--         eval::surql is permitted at all (it is denied to everyone by default,
--         root included).
--
-- eval::surql() runs the string with the *caller's* privileges, so the manual
-- path stays root-only: a RECORD session calling fn::ddl::apply() directly gets
-- "IAM error: Not enough permissions to perform this action" (verified on 4.0.0),
-- and under the hardened preset it is already stopped one layer earlier because
-- "--deny-arbitrary-query record,guest" also gates eval::surql. AUTHENTICATE is
-- the exception because it is not evaluated in the caller's context.
--
-- Availability note: a body that reaches eval::surql() and fails to parse aborts
-- the statement, and inside AUTHENTICATE that surfaces as
-- "There was a problem with authentication" (401) on *every* authenticated
-- request -- a fail-closed lockout, never a privilege bypass. auto_apply() only
-- admits machine-built bodies plus a strict shape regex to keep that impossible;
-- if a hand-inserted row ever locks the deployment out, a root session can
-- always recover with UPDATE type_ddl:<id> SET status = "rejected".
--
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
DEFINE FIELD IF NOT EXISTS applied_definition ON type_ddl TYPE option<string> DEFAULT NONE;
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
  -- The applier builds "DEFINE TYPE OVERWRITE <name> AS <body>;" and hands it to
  -- eval::surql(). A semicolon would let a requester append a second statement, so
  -- it is refused here and again by fn::ddl::check() right before execution.
  IF fn::ddl::check($name, $body) != NONE {
    RETURN fn::http::error(400, "invalid_type_body", "Type body must be a non-empty string of at most 4000 characters without semicolons or control characters", {});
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
  LET $row = array::first(SELECT * FROM type_ddl WHERE id = fn::ddl::normalize_id($id) LIMIT 1);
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
-- Materialization: render + execute DEFINE TYPE inside the database
-- ---------------------------------------------------------------------------
-- fn::ddl::check() is the single source of truth for what may reach eval::surql().
DEFINE FUNCTION OVERWRITE fn::ddl::check($name: string, $body: string) -> option<string> {
  IF !string::matches($name, /^[a-z][a-z0-9_]{1,63}$/) {
    RETURN "invalid_type_name";
  };
  IF $name IN ["string", "int", "float", "bool", "datetime", "duration", "record", "object", "array", "any", "none", "number", "decimal", "bytes", "uuid", "geometry", "set", "range", "file", "regex", "function", "literal", "option", "result", "references"] {
    RETURN "reserved_type_name";
  };
  IF $body = "" OR string::len($body) > 4000 {
    RETURN "invalid_type_body";
  };
  IF string::matches($body, /[;]/) OR string::matches($body, /[\u0000-\u001f]/) {
    RETURN "invalid_type_body";
  };
  RETURN NONE;
};

DEFINE FUNCTION OVERWRITE fn::ddl::render($name: string, $body: string) -> string {
  RETURN "DEFINE TYPE OVERWRITE " + $name + " AS " + $body + ";";
};

DEFINE FUNCTION OVERWRITE fn::ddl::normalize_id($id: string) -> record<type_ddl> {
  RETURN type::record("type_ddl", string::replace($id, "type_ddl:", ""));
};

-- Approved requests with the exact statement the applier will run.
DEFINE FUNCTION OVERWRITE fn::ddl::pending($limit: any) -> array {
  LET $n = IF type::int($limit) = NONE { 20 } ELSE { type::int($limit) };
  LET $rows = SELECT * FROM type_ddl WHERE status = "approved" ORDER BY created_at ASC LIMIT $n;
  RETURN array::map($rows, |$r| {
    id: $r.id,
    name: $r.name,
    body: $r.body,
    statement: fn::ddl::render($r.name, $r.body)
  });
};

-- Apply a single approved request. The whole body is one statement, so a bad
-- request cannot append a second statement; an eval::surql() failure aborts this
-- statement (nothing is written, the row stays "approved") and the caller reports
-- it through fn::ddl::mark_failed().
DEFINE FUNCTION OVERWRITE fn::ddl::apply_one($id: string, $dry_run: bool) -> object {
  LET $rid = fn::ddl::normalize_id($id);
  LET $row = array::first(SELECT * FROM type_ddl WHERE id = $rid LIMIT 1);
  IF $row = NONE {
    RETURN { id: $rid, name: "", status: "missing", statement: "", error: "ddl_request_not_found" };
  };
  IF $row.status != "approved" {
    RETURN { id: $row.id, name: $row.name, status: $row.status, statement: "", error: "ddl_request_not_approved" };
  };

  LET $problem = fn::ddl::check($row.name, $row.body);
  IF $problem != NONE {
    UPDATE $row.id SET status = "failed", error = $problem, updated_at = time::now();
    RETURN { id: $row.id, name: $row.name, status: "failed", statement: "", error: $problem };
  };

  LET $statement = fn::ddl::render($row.name, $row.body);
  IF $dry_run {
    RETURN { id: $row.id, name: $row.name, status: "dry-run", statement: $statement, error: "" };
  };

  -- eval::surql() runs the string with the caller's privileges; a non-root caller
  -- aborts here with "IAM error: Not enough permissions to perform this action".
  -- Its return value is NONE inside a function body, so the audit trail records the
  -- statement that was executed (validate_types.py then proves the type exists).
  LET $applied = eval::surql($statement);
  UPDATE $row.id SET
    status = "applied",
    error = "",
    applied_at = time::now(),
    updated_at = time::now(),
    applied_definition = $statement;
  RETURN { id: $row.id, name: $row.name, status: "applied", statement: $statement, error: "" };
};

-- Bookkeeping for a failure the caller observed (eval::surql() aborted the
-- statement, so the applier itself could not write it).
DEFINE FUNCTION OVERWRITE fn::ddl::mark_failed($id: string, $reason: string) -> object {
  LET $rid = fn::ddl::normalize_id($id);
  LET $row = array::first(SELECT * FROM type_ddl WHERE id = $rid LIMIT 1);
  IF $row = NONE {
    RETURN { id: $rid, status: "missing" };
  };
  LET $updated = UPDATE $rid SET
    status = "failed",
    error = string::slice($reason, 0, 800),
    updated_at = time::now();
  RETURN { id: $rid, status: "failed", updated: $updated.id };
};

-- Drain approved requests in one call. All-or-nothing: one bad request aborts the
-- statement and nothing is applied, so use fn::ddl::apply_one() per row when you
-- want per-request isolation.
DEFINE FUNCTION OVERWRITE fn::ddl::apply($limit: any, $dry_run: bool) -> object {
  LET $batch = fn::ddl::pending($limit);
  LET $results = array::map($batch, |$r| fn::ddl::apply_one(<string>$r.id, $dry_run));
  LET $applied = array::filter($results, |$r| $r.status IN ["applied", "dry-run"]);
  LET $failed = array::filter($results, |$r| $r.status = "failed");
  RETURN { applied: array::len($applied), failed: array::len($failed), results: $results };
};

-- ---------------------------------------------------------------------------
-- Automatic materialization: the AUTHENTICATE hook applies machine-built rows
-- ---------------------------------------------------------------------------
-- Ordered-enum bodies only: 'a' | 'b' | 'c'. This is exactly what the EVENT
-- generates from enum cases, and it is a shape that can never fail to parse, so
-- the hook that runs it on every request cannot lock the deployment out.
DEFINE FUNCTION OVERWRITE fn::ddl::enum_body($body: string) -> bool {
  RETURN string::matches($body, /^'[A-Za-z_][A-Za-z0-9_]{0,63}'( \| '[A-Za-z_][A-Za-z0-9_]{0,63}')*$/);
};

-- Called from the app_user access AUTHENTICATE clause, i.e. with system
-- privileges, on every authenticated request. Applies at most two rows per
-- request (bounded cost), skips anything it cannot prove safe by marking it
-- failed instead of handing it to eval::surql(), and never touches manual rows.
DEFINE FUNCTION OVERWRITE fn::ddl::auto_apply() -> int {
  LET $rows = SELECT * FROM type_ddl
    WHERE status = "approved" AND source = "tag_type"
    ORDER BY created_at ASC LIMIT 2;
  IF array::len($rows) = 0 {
    RETURN 0;
  };
  LET $done = array::map($rows, |$r| {
    IF fn::ddl::check($r.name, $r.body) != NONE OR !fn::ddl::enum_body($r.body) {
      UPDATE $r.id SET
        status = "failed",
        error = "auto_apply_unsafe_body",
        updated_at = time::now();
      RETURN 0;
    };
    LET $statement = fn::ddl::render($r.name, $r.body);
    LET $applied = eval::surql($statement);
    UPDATE $r.id SET
      status = "applied",
      error = "",
      applied_at = time::now(),
      updated_at = time::now(),
      applied_definition = $statement;
    RETURN 1;
  });
  RETURN array::len(array::filter($done, |$v| $v = 1));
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
