-- framework/surql/47_type_ddl.surql
-- Native-type (DEFINE TYPE) requests, materialized at runtime with no root step.
--
-- Why a queue at all: SurrealDB runs DDL at the session's auth level. A RECORD
-- access user cannot execute DEFINE TYPE from a Custom API body, from inside a
-- DEFINE FUNCTION body, or from an EVENT body -- all three fail (verified on
-- 4.0.0: "Function 'eval::surql' is not allowed to be executed" for a record
-- caller, IAM errors for a plain DEFINE). DEFINE TYPE is only executable by
-- root / namespace / database owners and editors.
--
-- The one place that runs with system privileges is the RECORD access
-- AUTHENTICATE clause: it is evaluated by the server, not in the caller's
-- context, on every signin and every refresh grant (verified on 4.0.0, with
-- "--deny-arbitrary-query record,guest" in force). So type materialization is:
--   1) tenant, group or platform administrators file a request (data only),
--   2) the platform superadmin approves or rejects it (data only),
--   3) fn::ddl::auto_apply(), called from AUTHENTICATE, renders and executes
--      the approved requests. No root session, no script, no out-of-database
--      templating is involved.
--
-- Why requests carry a structured spec instead of free-text SurrealQL:
-- a body that reaches eval::surql() and fails to parse aborts the statement,
-- and inside AUTHENTICATE that surfaces as "There was a problem with
-- authentication" (401) on every subsequent authentication -- a fail-closed
-- lockout (verified on 4.0.0, twice). Free text can never be proven parseable.
-- A spec, by contrast, is rendered by fn::ddl::render_spec() from a closed set
-- of shapes (scalar / enum / record / array / option / set / union / object),
-- with every identifier and case checked against a regex, so the generated
-- statement is structurally guaranteed to parse. Anything that does not fit the
-- closed set is refused at request time with a 400, not at apply time.
--
-- eval::surql() runs the string with the *caller's* privileges, so the root
-- path stays root-only: a RECORD session calling fn::ddl::apply_one() directly
-- gets "IAM error: Not enough permissions to perform this action" (verified).
-- fn::ddl::apply_one() / fn::ddl::apply() remain as an operator escape hatch
-- but are no longer part of any normal flow.
--
-- The EVENT below auto-files a request for every newly registered enum tag type.
-- That is the one part of "trigger delegation" that can actually run: the trigger
-- writes data, and AUTHENTICATE does the DDL.

DEFINE TABLE IF NOT EXISTS type_ddl SCHEMAFULL;
DEFINE FIELD IF NOT EXISTS name ON type_ddl TYPE string
  ASSERT string::matches($value, /^[a-z][a-z0-9_]{1,63}$/);
-- body is derived, never supplied: fn::ddl::render_spec() writes it, and it is
-- what the applier executes (audit trail: applied_definition keeps a copy).
DEFINE FIELD IF NOT EXISTS body ON type_ddl TYPE string DEFAULT "";
-- spec is the only accepted input for a manual request. FLEXIBLE is required:
-- the nested spec tree is validated by fn::ddl::spec_error() rather than by the
-- schema, so the stored object must be allowed to carry arbitrary paths.
DEFINE FIELD IF NOT EXISTS spec ON type_ddl TYPE option<object> FLEXIBLE DEFAULT NONE;
DEFINE FIELD IF NOT EXISTS status ON type_ddl TYPE "pending" | "approved" | "rejected" | "applied" | "failed" DEFAULT "pending";
DEFINE FIELD IF NOT EXISTS source ON type_ddl TYPE "tag_type" | "manual" DEFAULT "manual";
DEFINE FIELD IF NOT EXISTS tag_type ON type_ddl TYPE option<record<tag_type>> DEFAULT NONE;
DEFINE FIELD IF NOT EXISTS reason ON type_ddl TYPE string DEFAULT "";
DEFINE FIELD IF NOT EXISTS decision_note ON type_ddl TYPE string DEFAULT "";
DEFINE FIELD IF NOT EXISTS error ON type_ddl TYPE string DEFAULT "";
DEFINE FIELD IF NOT EXISTS applied_definition ON type_ddl TYPE option<string> DEFAULT NONE;
DEFINE FIELD IF NOT EXISTS applied_via ON type_ddl TYPE option<"authenticate" | "root"> DEFAULT NONE;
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
-- Spec vocabulary: the closed set of shapes a request may describe
-- ---------------------------------------------------------------------------
--   { kind: "scalar",  name: "string" }                 string | int | float | ...
--   { kind: "enum",    cases: ["draft", "live"] }        'draft' | 'live'
--   { kind: "record",  table: "resource" }               record<resource>
--   { kind: "array",   item: <spec> }                    array<T>
--   { kind: "option",  item: <spec> }                    option<T>
--   { kind: "set",     item: <spec> }                    set<T>
--   { kind: "union",   items: [<spec>, <spec>] }          T | U | V
--   { kind: "object",  fields: { a: <spec>, b: <spec> } }  { a: T, b: U }
-- Nothing else is accepted, and nothing in a spec is copied verbatim: names,
-- tables and cases must match an identifier regex before they are rendered.

DEFINE FUNCTION OVERWRITE fn::ddl::scalars() -> array {
  RETURN ["string", "int", "float", "bool", "datetime", "duration", "decimal", "bytes", "uuid", "number", "object", "any", "geometry", "set", "range", "file", "regex", "literal"];
};

-- Returns the first problem found in a spec, or NONE when it renders safely.
DEFINE FUNCTION OVERWRITE fn::ddl::spec_error($spec: any, $depth: int) -> option<string> {
  IF $depth > 8 {
    RETURN "spec_too_deep";
  };
  IF !type::is_object($spec) {
    RETURN "spec_not_object";
  };
  LET $kind = $spec.kind;
  IF $kind = "scalar" {
    IF !type::is_string($spec.name) OR !($spec.name IN fn::ddl::scalars()) {
      RETURN "spec_unknown_scalar";
    };
    RETURN NONE;
  };
  IF $kind = "enum" {
    IF !type::is_array($spec.cases) {
      RETURN "spec_bad_enum";
    };
    IF array::len($spec.cases) = 0 OR array::len($spec.cases) > 64 {
      RETURN "spec_bad_enum";
    };
    LET $bad = array::filter($spec.cases, |$c| !type::is_string($c) OR !string::matches($c, /^[A-Za-z_][A-Za-z0-9_]{0,63}$/));
    IF array::len($bad) > 0 {
      RETURN "spec_bad_enum_case";
    };
    RETURN NONE;
  };
  IF $kind = "record" {
    IF !type::is_string($spec.table) OR !string::matches($spec.table, /^[a-z][a-z0-9_]{0,63}$/) {
      RETURN "spec_bad_table";
    };
    RETURN NONE;
  };
  IF $kind IN ["array", "option", "set"] {
    IF !type::is_object($spec.item) {
      RETURN "spec_missing_item";
    };
    RETURN fn::ddl::spec_error($spec.item, $depth + 1);
  };
  IF $kind = "union" {
    IF !type::is_array($spec.items) OR array::len($spec.items) < 2 OR array::len($spec.items) > 16 {
      RETURN "spec_bad_union";
    };
    LET $errs = array::filter(array::map($spec.items, |$i| fn::ddl::spec_error($i, $depth + 1)), |$e| $e != NONE);
    RETURN IF array::len($errs) = 0 { NONE } ELSE { array::first($errs) };
  };
  IF $kind = "object" {
    IF !type::is_object($spec.fields) {
      RETURN "spec_bad_fields";
    };
    LET $keys = object::keys($spec.fields);
    IF array::len($keys) = 0 OR array::len($keys) > 32 {
      RETURN "spec_bad_fields";
    };
    LET $badkeys = array::filter($keys, |$k| !string::matches($k, /^[a-z][a-z0-9_]{0,63}$/));
    IF array::len($badkeys) > 0 {
      RETURN "spec_bad_field_name";
    };
    LET $errs = array::filter(array::map($keys, |$k| fn::ddl::spec_error($spec.fields[$k], $depth + 1)), |$e| $e != NONE);
    RETURN IF array::len($errs) = 0 { NONE } ELSE { array::first($errs) };
  };
  RETURN "spec_unknown_kind";
};

-- Deterministic renderer: the same spec always produces the same expression.
-- Only validated identifiers, cases and scalar names reach the output.
DEFINE FUNCTION OVERWRITE fn::ddl::render_spec($spec: object, $depth: int) -> string {
  LET $kind = $spec.kind;
  IF $kind = "scalar" {
    RETURN <string>$spec.name;
  };
  IF $kind = "enum" {
    RETURN "'" + array::join($spec.cases, "' | '") + "'";
  };
  IF $kind = "record" {
    RETURN "record<" + <string>$spec.table + ">";
  };
  IF $kind = "array" {
    RETURN "array<" + fn::ddl::render_spec($spec.item, $depth + 1) + ">";
  };
  IF $kind = "option" {
    RETURN "option<" + fn::ddl::render_spec($spec.item, $depth + 1) + ">";
  };
  IF $kind = "set" {
    RETURN "set<" + fn::ddl::render_spec($spec.item, $depth + 1) + ">";
  };
  IF $kind = "union" {
    RETURN array::join(array::map($spec.items, |$i| fn::ddl::render_spec($i, $depth + 1)), " | ");
  };
  IF $kind = "object" {
    LET $parts = array::map(array::sort(object::keys($spec.fields)), |$k| $k + ": " + fn::ddl::render_spec($spec.fields[$k], $depth + 1));
    RETURN "{ " + array::join($parts, ", ") + " }";
  };
  RETURN "";
};

-- Human-readable explanation for a spec error code (surfaced to the console).
DEFINE FUNCTION OVERWRITE fn::ddl::spec_hint($code: string) -> string {
  IF $code = "spec_too_deep" {
    RETURN "Spec nesting is limited to 8 levels";
  };
  IF $code = "spec_not_object" {
    RETURN "Every spec node must be an object with a kind field";
  };
  IF $code = "spec_unknown_kind" {
    RETURN "kind must be one of scalar, enum, record, array, option, set, union, object";
  };
  IF $code = "spec_unknown_scalar" {
    RETURN "scalar needs a name from the supported scalar list";
  };
  IF $code = "spec_bad_enum" {
    RETURN "enum needs a cases array of 1 to 64 strings";
  };
  IF $code = "spec_bad_enum_case" {
    RETURN "enum cases must match ^[A-Za-z_][A-Za-z0-9_]{0,63}$";
  };
  IF $code = "spec_bad_table" {
    RETURN "record needs a table name matching ^[a-z][a-z0-9_]{0,63}$";
  };
  IF $code = "spec_missing_item" {
    RETURN "array, option and set need an item spec";
  };
  IF $code = "spec_bad_union" {
    RETURN "union needs between 2 and 16 item specs";
  };
  IF $code = "spec_bad_fields" {
    RETURN "object needs 1 to 32 fields";
  };
  IF $code = "spec_bad_field_name" {
    RETURN "object field names must match ^[a-z][a-z0-9_]{0,63}$";
  };
  RETURN "The type spec was rejected";
};

-- The single place that turns name + spec into an executable statement.
DEFINE FUNCTION OVERWRITE fn::ddl::spec_statement($name: string, $spec: any) -> object {
  IF fn::ddl::check($name, "scalar") != NONE {
    RETURN { error: "invalid_type_name", body: "", statement: "" };
  };
  LET $problem = fn::ddl::spec_error($spec, 0);
  IF $problem != NONE {
    RETURN { error: $problem, body: "", statement: "" };
  };
  LET $body = fn::ddl::render_spec($spec, 0);
  IF fn::ddl::check($name, $body) != NONE {
    RETURN { error: "invalid_type_body", body: "", statement: "" };
  };
  RETURN { error: "", body: $body, statement: fn::ddl::render($name, $body) };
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

  LET $spec = IF type::is_object($input.spec) { $input.spec } ELSE { NONE };
  IF $spec = NONE {
    RETURN fn::http::error(400, "invalid_type_spec",
      "A native type request needs a structured spec object: scalar, enum, record, array, option, set, union or object", {});
  };
  LET $built = fn::ddl::spec_statement($name, $spec);
  IF $built.error != "" {
    RETURN fn::http::error(400, $built.error, fn::ddl::spec_hint($built.error), {});
  };

  LET $pending = array::first(SELECT * FROM type_ddl WHERE name = $name AND status IN ["pending", "approved"] LIMIT 1);
  IF $pending != NONE {
    RETURN fn::http::error(409, "ddl_request_duplicate", "A pending or approved request already exists for this type name", { id: $pending.id, status: $pending.status });
  };

  LET $reason = IF type::is_string($input.reason) { string::trim($input.reason) } ELSE { "" };

  LET $row = CREATE type_ddl SET
    name = $name,
    spec = $spec,
    body = $built.body,
    status = "pending",
    source = "manual",
    tag_type = NONE,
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
-- fn::ddl::check() is the last gate before eval::surql(), for every path.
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

-- Ordered-enum bodies only: 'a' | 'b' | 'c'. This is exactly what the EVENT
-- generates from enum cases, and it is a shape that can never fail to parse.
DEFINE FUNCTION OVERWRITE fn::ddl::enum_body($body: string) -> bool {
  RETURN string::matches($body, /^'[A-Za-z_][A-Za-z0-9_]{0,63}'( \| '[A-Za-z_][A-Za-z0-9_]{0,63}')*$/);
};

-- The statement a queued row would run, plus why it may not run. tag_type rows
-- come from the EVENT (machine-built enum body, no spec); everything else must
-- carry a spec, so a hand-inserted free-text row can only ever fail closed.
DEFINE FUNCTION OVERWRITE fn::ddl::built_statement($row: object) -> object {
  IF $row.source = "tag_type" {
    IF fn::ddl::check($row.name, $row.body) != NONE OR !fn::ddl::enum_body($row.body) {
      RETURN { error: "auto_apply_unsafe_body", body: $row.body, statement: "" };
    };
    RETURN { error: "", body: $row.body, statement: fn::ddl::render($row.name, $row.body) };
  };
  IF $row.spec = NONE {
    RETURN { error: "auto_apply_missing_spec", body: $row.body, statement: "" };
  };
  RETURN fn::ddl::spec_statement($row.name, $row.spec);
};

-- Approved requests with the exact statement the applier would run.
DEFINE FUNCTION OVERWRITE fn::ddl::pending($limit: any) -> array {
  LET $n = IF type::int($limit) = NONE { 20 } ELSE { type::int($limit) };
  LET $rows = SELECT * FROM type_ddl WHERE status = "approved" ORDER BY created_at ASC LIMIT $n;
  RETURN array::map($rows, |$r| {
    id: $r.id,
    name: $r.name,
    source: $r.source,
    spec: $r.spec,
    body: $r.body,
    statement: fn::ddl::built_statement($r).statement,
    error: fn::ddl::built_statement($r).error
  });
};

-- Apply a single approved request. Root-only (documented escape hatch): a record
-- session aborts with an IAM error before anything is written.
DEFINE FUNCTION OVERWRITE fn::ddl::apply_one($id: string, $dry_run: bool) -> object {
  LET $rid = fn::ddl::normalize_id($id);
  LET $row = array::first(SELECT * FROM type_ddl WHERE id = $rid LIMIT 1);
  IF $row = NONE {
    RETURN { id: $rid, name: "", status: "missing", statement: "", error: "ddl_request_not_found" };
  };
  IF $row.status != "approved" {
    RETURN { id: $row.id, name: $row.name, status: $row.status, statement: "", error: "ddl_request_not_approved" };
  };

  LET $built = fn::ddl::built_statement($row);
  IF $built.error != "" {
    UPDATE $row.id SET status = "failed", error = $built.error, updated_at = time::now();
    RETURN { id: $row.id, name: $row.name, status: "failed", statement: "", error: $built.error };
  };
  IF $dry_run {
    RETURN { id: $row.id, name: $row.name, status: "dry-run", statement: $built.statement, error: "" };
  };

  LET $applied = eval::surql($built.statement);
  UPDATE $row.id SET
    status = "applied",
    error = "",
    applied_at = time::now(),
    updated_at = time::now(),
    applied_via = "root",
    applied_definition = $built.statement;
  RETURN { id: $row.id, name: $row.name, status: "applied", statement: $built.statement, error: "" };
};

-- Bookkeeping for a failure the caller observed.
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

-- Drain approved requests in one call (operator escape hatch).
DEFINE FUNCTION OVERWRITE fn::ddl::apply($limit: any, $dry_run: bool) -> object {
  LET $batch = fn::ddl::pending($limit);
  LET $results = array::map($batch, |$r| fn::ddl::apply_one(<string>$r.id, $dry_run));
  LET $applied = array::filter($results, |$r| $r.status IN ["applied", "dry-run"]);
  LET $failed = array::filter($results, |$r| $r.status = "failed");
  RETURN { applied: array::len($applied), failed: array::len($failed), results: $results };
};

-- ---------------------------------------------------------------------------
-- Automatic materialization: the AUTHENTICATE hook applies approved rows
-- ---------------------------------------------------------------------------
-- Called from the app_user access AUTHENTICATE clause, i.e. with system
-- privileges, on every signin and every refresh grant. Applies at most two rows
-- per authentication (bounded cost), and marks a row failed instead of handing
-- anything unprovable to eval::surql(), so the hook can never lock the
-- deployment out.
DEFINE FUNCTION OVERWRITE fn::ddl::auto_apply() -> int {
  LET $rows = SELECT * FROM type_ddl
    WHERE status = "approved"
    ORDER BY created_at ASC LIMIT 2;
  IF array::len($rows) = 0 {
    RETURN 0;
  };
  LET $done = array::map($rows, |$r| {
    LET $built = fn::ddl::built_statement($r);
    IF $built.error != "" {
      UPDATE $r.id SET
        status = "failed",
        error = $built.error,
        updated_at = time::now();
      RETURN 0;
    };
    LET $statement = $built.statement;
    LET $applied = eval::surql($statement);
    UPDATE $r.id SET
      status = "applied",
      error = "",
      applied_at = time::now(),
      updated_at = time::now(),
      applied_via = "authenticate",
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
