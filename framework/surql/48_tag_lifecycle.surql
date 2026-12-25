-- framework/surql/48_tag_lifecycle.surql
-- Immutable tag-type lifecycle: deprecate, never delete; migrate every direct
-- definition/value/default to an already-registered active replacement.

DEFINE FUNCTION OVERWRITE fn::tag::type_by_id($raw: any) -> any {
  IF type::is_record($raw) {
    RETURN fn::tag::type_record($raw);
  };
  IF !type::is_string($raw) OR string::trim($raw) = "" {
    RETURN NONE;
  };
  LET $id = string::trim($raw);
  IF string::starts_with($id, "tag_type:") {
    RETURN fn::tag::type_record($id);
  };
  IF !string::matches($id, /^[a-z][a-z0-9_]{1,160}$/) {
    RETURN NONE;
  };
  RETURN SELECT * FROM ONLY type::record("tag_type", $id);
};

-- Detect active named packages that would indirectly become unusable if this
-- type were deprecated. They must be versioned/migrated before their dependency.
DEFINE FUNCTION OVERWRITE fn::tag::expr_references($expr: any, $target: record, $depth: int) -> bool {
  IF $depth > $max_nesting_depth OR type::is_string($expr) {
    RETURN false;
  };
  LET $type = fn::tag::type_record($expr);
  IF $type = NONE {
    RETURN false;
  };
  IF $type.id = $target {
    RETURN true;
  };
  RETURN fn::tag::definition_references($type.kind, $type.definition, $target, $depth + 1);
};

DEFINE FUNCTION OVERWRITE fn::tag::definition_references($kind: string, $definition: any, $target: record, $depth: int) -> bool {
  IF $depth > $max_nesting_depth OR !type::is_object($definition) {
    RETURN false;
  };
  IF $kind = "record" {
    RETURN array::len(array::filter($definition.fields, |$f| fn::tag::expr_references($f.type, $target, $depth + 1))) > 0;
  };
  IF $kind = "variant" {
    RETURN array::len(array::filter($definition.cases, |$c|
      "payload" IN object::keys($c) AND fn::tag::expr_references($c.payload, $target, $depth + 1)
    )) > 0;
  };
  IF $kind = "union" {
    RETURN array::len(array::filter($definition.cases, |$t| fn::tag::expr_references($t, $target, $depth + 1))) > 0;
  };
  IF $kind IN ["list", "option"] {
    RETURN fn::tag::expr_references($definition.items, $target, $depth + 1);
  };
  IF $kind = "tuple" {
    RETURN array::len(array::filter($definition.items, |$t| fn::tag::expr_references($t, $target, $depth + 1))) > 0;
  };
  IF $kind = "map" {
    RETURN fn::tag::expr_references($definition.values, $target, $depth + 1);
  };
  IF $kind = "alias" {
    RETURN fn::tag::expr_references($definition.type, $target, $depth + 1);
  };
  RETURN false;
};

-- Explicit, deterministic value changes. The map is global to this migration
-- and affects enum names, flag names and variant case names. Payloads and all
-- other values are preserved, then checked against the complete target schema.
DEFINE FUNCTION OVERWRITE fn::tag::migration_value($source: object, $value: any, $value_map: object) -> any {
  IF $source.kind = "enum" AND type::is_string($value) AND $value IN object::keys($value_map) {
    RETURN $value_map[$value];
  };
  IF $source.kind = "flags" AND type::is_array($value) {
    RETURN array::map($value, |$v|
      IF type::is_string($v) AND $v IN object::keys($value_map) { $value_map[$v] } ELSE { $v }
    );
  };
  IF $source.kind = "variant" AND type::is_object($value) AND type::is_string($value.case)
    AND $value.case IN object::keys($value_map) {
    RETURN $value + { case: $value_map[$value.case] };
  };
  RETURN $value;
};

DEFINE FUNCTION OVERWRITE fn::api::tag_type_get($req: object) -> object {
  LET $type = fn::tag::type_by_id($req.params.id);
  IF $type = NONE {
    RETURN fn::http::error(404, "tag_type_not_found", "Named tag type was not found", {});
  };
  LET $definitions = SELECT * FROM tag_def WHERE type_ref = $type.id ORDER BY key;
  LET $values = SELECT * FROM entity_tag WHERE type_ref = $type.id;
  LET $all_types = SELECT * FROM tag_type WHERE id != $type.id;
  LET $dependents = array::filter($all_types, |$candidate|
    $candidate.status != "deprecated"
    AND fn::tag::definition_references($candidate.kind, $candidate.definition, $type.id, 0)
  );
  RETURN fn::http::ok(200, {
    type: $type,
    usage: { definitions: array::len($definitions), values: array::len($values), active_type_dependents: array::len($dependents) },
    definitions: $definitions,
    active_type_dependents: array::map($dependents, |$d| $d.id)
  });
};

DEFINE FUNCTION OVERWRITE fn::api::tag_type_delete($req: object) -> object {
  RETURN fn::http::error(405, "tag_type_delete_forbidden", "Tag types are immutable and cannot be deleted; deprecate and migrate instead", {
    replacement: "POST /tags/types/:id/deprecate"
  });
};

DEFINE FUNCTION OVERWRITE fn::api::tag_type_deprecate($req: object) -> object {
  LET $ctx = $req.context.ctx;
  IF $ctx.platform_admin != true {
    RETURN fn::http::error(403, "forbidden", "Only a platform administrator can deprecate tag types", {});
  };
  LET $source = fn::tag::type_by_id($req.params.id);
  IF $source = NONE {
    RETURN fn::http::error(404, "tag_type_not_found", "Named tag type was not found", {});
  };
  IF $source.status = "deprecated" {
    RETURN fn::http::error(409, "tag_type_already_deprecated", "Tag type is already deprecated", { replaced_by: $source.replaced_by });
  };
  LET $body = IF type::is_object($req.body) { $req.body } ELSE { {} };
  LET $all_types = SELECT * FROM tag_type WHERE id != $source.id;
  LET $dependents = array::filter($all_types, |$candidate|
    $candidate.status != "deprecated"
    AND fn::tag::definition_references($candidate.kind, $candidate.definition, $source.id, 0)
  );
  IF array::len($dependents) > 0 {
    RETURN fn::http::error(409, "tag_type_has_dependents", "Active named types still reference this type; version or deprecate those packages first", {
      dependents: array::map($dependents, |$d| $d.id)
    });
  };

  LET $has_replacement = "replacement" IN object::keys($body) AND $body.replacement != NONE AND $body.replacement != NULL;
  LET $replacement = IF $has_replacement { fn::tag::type_by_id($body.replacement) } ELSE { NONE };
  IF $has_replacement AND $replacement = NONE {
    RETURN fn::http::error(404, "replacement_type_not_found", "Replacement tag type was not found", {});
  };
  IF $replacement != NONE AND ($replacement.id = $source.id OR fn::tag::expr_deprecated($replacement.id, 0)) {
    RETURN fn::http::error(409, "replacement_type_not_active", "Replacement must be a different active type with no deprecated dependencies", {});
  };
  LET $note = IF type::is_string($body.reason) { string::trim($body.reason) } ELSE { "" };
  LET $updated = UPDATE ONLY $source.id SET
    status = "deprecated",
    deprecated_at = time::now(),
    deprecated_by = $ctx.user_id,
    deprecation_note = $note,
    replaced_by = IF $replacement != NONE { $replacement.id } ELSE { NONE };
  RETURN fn::http::ok(200, {
    type: $updated,
    old_values_preserved: true,
    next: IF $replacement != NONE { "POST /tags/types/" + $req.params.id + "/migrate" } ELSE { "Register an active replacement, then migrate with an explicit target" }
  });
};

DEFINE FUNCTION OVERWRITE fn::api::tag_type_migration_list($req: object) -> object {
  LET $ctx = $req.context.ctx;
  IF $ctx.platform_admin != true {
    RETURN fn::http::error(403, "forbidden", "Only a platform administrator can inspect tag migrations", {});
  };
  LET $source = fn::tag::type_by_id($req.params.id);
  IF $source = NONE {
    RETURN fn::http::error(404, "tag_type_not_found", "Named tag type was not found", {});
  };
  LET $migrations = SELECT * FROM tag_type_migration WHERE source = $source.id ORDER BY created_at DESC;
  RETURN fn::http::ok(200, { count: array::len($migrations), migrations: $migrations });
};

DEFINE FUNCTION OVERWRITE fn::api::tag_type_migrate($req: object) -> object {
  LET $ctx = $req.context.ctx;
  IF $ctx.platform_admin != true {
    RETURN fn::http::error(403, "forbidden", "Only a platform administrator can migrate tag types", {});
  };
  LET $source = fn::tag::type_by_id($req.params.id);
  IF $source = NONE {
    RETURN fn::http::error(404, "tag_type_not_found", "Named tag type was not found", {});
  };
  IF $source.status != "deprecated" {
    RETURN fn::http::error(409, "tag_type_not_deprecated", "Deprecate the source type before migrating its values", {});
  };
  LET $body = IF type::is_object($req.body) { $req.body } ELSE { {} };
  LET $has_target = "target" IN object::keys($body) AND $body.target != NONE AND $body.target != NULL;
  LET $target = IF $has_target { fn::tag::type_by_id($body.target) } ELSE { fn::tag::type_by_id($source.replaced_by) };
  IF $target = NONE {
    RETURN fn::http::error(404, "replacement_type_not_found", "An existing target is required in body.target or the deprecation replacement", {});
  };
  IF $target.id = $source.id OR fn::tag::expr_deprecated($target.id, 0) {
    RETURN fn::http::error(409, "replacement_type_not_active", "Migration target must be a different active type with no deprecated dependencies", {});
  };
  LET $value_map = IF type::is_object($body.value_map) { $body.value_map } ELSE { {} };
  IF !array::all(object::keys($value_map), |$k| type::is_string($value_map[$k])) {
    RETURN fn::http::error(400, "invalid_tag_value_map", "value_map keys and values must be strings", {});
  };
  LET $dry_run = $body.dry_run = true;

  LET $definitions = SELECT * FROM tag_def WHERE type_ref = $source.id ORDER BY key;
  LET $rows = SELECT * FROM entity_tag WHERE type_ref = $source.id ORDER BY id;
  LET $keys = array::map($definitions, |$d| $d.key);
  LET $all_interfaces = SELECT * FROM tag_interface;
  LET $interfaces = array::filter($all_interfaces, |$interface|
    array::len(array::filter($interface.requires, |$r| $r.key IN $keys AND $r.has_default = true)) > 0
  );

  -- Build the complete plan before the first write. Any incompatible old value,
  -- definition default or interface default aborts the whole migration.
  LET $row_plans = array::map($rows, |$row| {
    LET $next = fn::tag::migration_value($source, $row.value, $value_map);
    RETURN {
      row: $row,
      value: $next,
      check: fn::tag::validate($target.id, $next, 0),
      projection: fn::tag::projection($target.id, $next)
    };
  });
  LET $definition_plans = array::map($definitions, |$definition| {
    LET $next = IF $definition.has_default = true {
      fn::tag::migration_value($source, $definition.default_value, $value_map)
    } ELSE { NONE };
    RETURN {
      definition: $definition,
      default_value: $next,
      check: IF $definition.has_default = true { fn::tag::validate($target.id, $next, 0) } ELSE { fn::tag::ok() }
    };
  });
  LET $interface_plans = array::map($interfaces, |$interface| {
    requirements: array::map($interface.requires, |$requirement|
      IF $requirement.key IN $keys AND $requirement.has_default = true {
        $requirement + { default_value: fn::tag::migration_value($source, $requirement.default_value, $value_map) }
      } ELSE { $requirement }
    ),
    interface: $interface
  });
  LET $interface_checks = array::flatten(array::map($interface_plans, |$plan|
    array::map(array::filter($plan.requirements, |$r| $r.key IN $keys AND $r.has_default = true), |$r| {
      interface: $plan.interface.id,
      key: $r.key,
      check: fn::tag::validate($target.id, $r.default_value, 0)
    })
  ));

  LET $row_errors = array::map(array::filter($row_plans, |$p| !$p.check.ok), |$p| {
    scope: "entity_tag", id: $p.row.id, old_value: $p.row.value, candidate: $p.value, error: $p.check
  });
  LET $definition_errors = array::map(array::filter($definition_plans, |$p| !$p.check.ok), |$p| {
    scope: "tag_def", id: $p.definition.id, candidate: $p.default_value, error: $p.check
  });
  LET $interface_errors = array::map(array::filter($interface_checks, |$p| !$p.check.ok), |$p| {
    scope: "tag_interface", id: $p.interface, key: $p.key, error: $p.check
  });
  LET $errors = array::concat(array::concat($row_errors, $definition_errors), $interface_errors);
  LET $summary = {
    source: $source.id,
    target: $target.id,
    dry_run: $dry_run,
    definitions: array::len($definition_plans),
    values: array::len($row_plans),
    interfaces: array::len($interface_plans),
    value_map: $value_map,
    sample: array::map(array::slice($row_plans, 0, 20), |$p| { id: $p.row.id, before: $p.row.value, after: $p.value })
  };
  IF array::len($errors) > 0 {
    IF !$dry_run {
      CREATE tag_type_migration SET
        source = $source.id, target = $target.id, status = "failed",
        definitions = array::len($definition_plans), values = array::len($row_plans),
        interfaces = array::len($interface_plans), value_map = $value_map,
        errors = $errors, completed_at = time::now(), created_by = $ctx.user_id;
    };
    RETURN fn::http::error(422, "tag_migration_validation_failed", "No value or definition was changed; fix value_map or choose a compatible target", {
      summary: $summary,
      errors: $errors
    });
  };
  IF $dry_run {
    RETURN fn::http::ok(200, $summary + { ready: true, changed: false });
  };

  LET $migration = CREATE ONLY tag_type_migration SET
    source = $source.id,
    target = $target.id,
    status = "completed",
    definitions = array::len($definition_plans),
    values = array::len($row_plans),
    interfaces = array::len($interface_plans),
    value_map = $value_map,
    completed_at = time::now(),
    created_by = $ctx.user_id;

  FOR $plan IN $row_plans {
    UPDATE $plan.row.id SET
      type_ref = $target.id,
      type_version = $plan.projection.type_version,
      value = $plan.value,
      value_kind = $plan.projection.value_kind,
      value_str = $plan.projection.value_str,
      value_float = $plan.projection.value_float,
      value_bool = $plan.projection.value_bool,
      value_time = $plan.projection.value_time,
      value_ref = $plan.projection.value_ref,
      variant_case = $plan.projection.variant_case,
      migrated_from = $source.id,
      migrated_at = time::now(),
      migrated_by = $ctx.user_id,
      migration = $migration.id,
      updated_at = time::now(),
      updated_by = $ctx.user_id;
  };
  FOR $plan IN $definition_plans {
    UPDATE $plan.definition.id SET
      type_ref = $target.id,
      default_value = IF $plan.definition.has_default = true { $plan.default_value } ELSE { NONE };
  };
  FOR $plan IN $interface_plans {
    UPDATE $plan.interface.id SET requires = $plan.requirements;
  };
  UPDATE $source.id SET replaced_by = $target.id;
  RETURN fn::http::ok(200, $summary + {
    dry_run: false,
    ready: true,
    changed: true,
    migration: $migration,
    ordinary_writes_reopened: array::len($definition_plans) > 0
  });
};
