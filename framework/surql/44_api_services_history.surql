-- framework/surql/44_api_services_history.surql
-- GET /history/:table/:id[?at=<RFC3339 datetime>]
-- Supported tables: resource, node, assign, assoc, prohibit.
-- History is an audit operation: platform, owning tenant, or owning group admin.

DEFINE FUNCTION OVERWRITE fn::api::history($req: object) -> object {
  LET $ctx = $req.context.ctx;
  LET $table = IF type::is_string($req.params.table) { $req.params.table } ELSE { "" };
  IF !($table IN ["resource", "node", "assign", "assoc", "prohibit"]) {
    RETURN fn::http::error(400, "invalid_history_table", "Unsupported history table", {
      supported: ["resource", "node", "assign", "assoc", "prohibit"]
    });
  };
  LET $key = IF type::is_string($req.params.id) { string::trim($req.params.id) } ELSE { "" };
  IF $key = "" {
    RETURN fn::http::error(400, "invalid_record_id", "A record key is required", {});
  };
  LET $target = type::record($table, $key);
  LET $events = SELECT id, target, table_name, action, at, actor, tenant, group
    FROM change_event WHERE target = $target ORDER BY at ASC;
  IF array::len($events) = 0 {
    RETURN fn::http::error(404, "history_not_found", "No change events exist for this record", {
      target: $target
    });
  };

  LET $count = array::len($events);
  LET $latest = $events[$count - 1];
  LET $allowed = IF $ctx.platform_admin {
    true
  } ELSE IF $latest.tenant != NONE {
    fn::authz::can_audit_tenant($ctx, SELECT * FROM ONLY $latest.tenant)
  } ELSE IF $latest.group != NONE {
    fn::authz::is_group_admin($ctx, $latest.group)
  } ELSE {
    false
  };
  IF !$allowed {
    RETURN fn::http::error(403, "forbidden", "Not allowed to audit this record history", {});
  };

  LET $listed_at = time::now();
  -- An event is observed before its transaction commits. Therefore the state
  -- produced by revision N is read just before revision N+1 (or at listing time
  -- for the latest revision), not by guessing a fixed post-event offset.
  LET $revisions = array::map($events, |$e, $i| {
    id: $e.id,
    action: $e.action,
    at: $e.at,
    actor: $e.actor,
    snapshot_at: (IF $i + 1 < $count { $events[$i + 1].at } ELSE { $listed_at })
  });

  LET $query = IF type::is_object($req.query) { $req.query } ELSE { {} };
  LET $raw_at = IF type::is_string($query.at) { string::trim($query.at) } ELSE { "" };
  IF $raw_at != "" AND !string::matches($raw_at, /^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d+)?(Z|[+-]\d{2}:\d{2})$/) {
    RETURN fn::http::error(400, "invalid_timestamp", "at must be an RFC3339 datetime", { at: $raw_at });
  };
  LET $snapshot_at = IF $raw_at = "" { $listed_at } ELSE { <datetime>$raw_at };
  LET $snapshot = SELECT * FROM $target VERSION $snapshot_at;

  RETURN fn::http::ok(200, {
    target: $target,
    current: (SELECT * FROM ONLY $target),
    revisions: $revisions,
    snapshot_at: $snapshot_at,
    snapshot: fn::util::one($snapshot),
    semantics: "VERSION returns the state visible at snapshot_at; use each revision.snapshot_at for its post-commit state"
  });
};
