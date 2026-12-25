-- framework/surql/45_api_services_tags.surql
-- Custom API services for typed tag schemas, definitions, interfaces, values
-- and permission-filtered selector queries.

DEFINE FUNCTION OVERWRITE fn::api::tag_write_response($result: object) -> object {
  IF $result.ok != true {
    RETURN fn::http::error($result.status, $result.code, $result.message, $result.details);
  };
  RETURN fn::http::ok($result.status, $result.tag);
};

-- ---------------------------------------------------------------------------
-- Type package registry
-- ---------------------------------------------------------------------------
DEFINE FUNCTION OVERWRITE fn::api::tag_type_list($req: object) -> object {
  LET $query = IF type::is_object($req.query) { $req.query } ELSE { {} };
  LET $namespace = IF type::is_string($query.namespace) { string::trim($query.namespace) } ELSE { "" };
  LET $types = IF $namespace = "" {
    SELECT * FROM tag_type ORDER BY namespace, name, version
  } ELSE {
    SELECT * FROM tag_type WHERE namespace = $namespace ORDER BY namespace, name, version
  };
  RETURN fn::http::ok(200, { count: array::len($types), types: $types });
};

DEFINE FUNCTION OVERWRITE fn::api::tag_type_create($req: object) -> object {
  LET $ctx = $req.context.ctx;
  IF !$ctx.platform_admin {
    RETURN fn::http::error(403, "forbidden", "Only a platform administrator can register tag types", {});
  };
  LET $body = $req.body;
  IF !type::is_object($body) {
    RETURN fn::http::error(400, "invalid_body", "JSON object body is required", {});
  };
  LET $namespace = $body.namespace;
  LET $name = $body.name;
  IF !type::is_string($namespace) OR !string::matches($namespace, /^[a-z][a-z0-9_]{1,32}$/) {
    RETURN fn::http::error(400, "invalid_tag_namespace", "namespace must match ^[a-z][a-z0-9_]{1,32}$", {});
  };
  IF !type::is_string($name) OR !string::matches($name, /^[a-z][a-z0-9_]{1,63}$/) {
    RETURN fn::http::error(400, "invalid_tag_name", "name must match ^[a-z][a-z0-9_]{1,63}$", {});
  };
  IF !type::is_int($body.version) OR $body.version < 1 {
    RETURN fn::http::error(400, "invalid_tag_version", "version must be a positive integer", {});
  };
  LET $kind = $body.kind;
  IF !type::is_string($kind) OR $kind NOT IN ["record", "variant", "enum", "flags", "union", "list", "option", "tuple", "map", "alias"] {
    RETURN fn::http::error(400, "unsupported_tag_type", "Supported composite kinds: record/variant/enum/flags/union/list/option/tuple/map/alias; result is not supported", {});
  };
  IF !type::is_object($body.definition) OR !fn::tag::definition_valid($kind, $body.definition, 0) {
    RETURN fn::http::error(400, "invalid_tag_schema", "Type schema is invalid, contains an unsupported/forward type, or uses a primitive other than str/float/bool", {});
  };

  LET $key = $namespace + "_" + $name + "_" + <string>$body.version;
  LET $id = type::record("tag_type", $key);
  IF record::exists($id) {
    RETURN fn::http::error(409, "tag_type_exists", "This immutable type version already exists", {});
  };
  LET $created = CREATE ONLY $id SET
    namespace = $namespace,
    name = $name,
    version = $body.version,
    ref = $namespace + ":" + $name + "@" + <string>$body.version,
    kind = $kind,
    definition = $body.definition,
    created_by = $ctx.user_id;
  RETURN fn::http::ok(201, $created);
};

-- ---------------------------------------------------------------------------
-- Attribute / tag definitions
-- ---------------------------------------------------------------------------
DEFINE FUNCTION OVERWRITE fn::api::tag_def_list($req: object) -> object {
  LET $query = IF type::is_object($req.query) { $req.query } ELSE { {} };
  LET $table = IF type::is_string($query.table) { string::trim($query.table) } ELSE { "" };
  IF $table != "" AND $table NOT IN ["resource", "node", "app_user", "tenant", "group"] {
    RETURN fn::http::error(400, "invalid_entity_table", "Unsupported entity table", {});
  };
  LET $all = SELECT * FROM tag_def ORDER BY key;
  LET $defs = IF $table = "" { $all } ELSE {
    array::filter($all, |$d| "*" IN $d.applies_to OR $table IN $d.applies_to)
  };
  RETURN fn::http::ok(200, { count: array::len($defs), definitions: $defs });
};

DEFINE FUNCTION OVERWRITE fn::api::tag_def_create($req: object) -> object {
  LET $ctx = $req.context.ctx;
  IF !$ctx.platform_admin {
    RETURN fn::http::error(403, "forbidden", "Only a platform administrator can register tag definitions", {});
  };
  LET $body = $req.body;
  IF !type::is_object($body) {
    RETURN fn::http::error(400, "invalid_body", "JSON object body is required", {});
  };
  LET $key = $body.key;
  IF !type::is_string($key) OR !string::matches($key, /^[a-z][a-z0-9_]{1,63}$/) {
    RETURN fn::http::error(400, "invalid_tag_key", "key must match ^[a-z][a-z0-9_]{1,63}$", {});
  };
  LET $id = type::record("tag_def", $key);
  IF record::exists($id) {
    RETURN fn::http::error(409, "tag_exists", "Tag key already exists", {});
  };
  IF !type::is_array($body.applies_to) OR array::len($body.applies_to) = 0
    OR !array::all($body.applies_to, |$t| type::is_string($t) AND $t IN ["*", "resource", "node", "app_user", "tenant", "group"]) {
    RETURN fn::http::error(400, "invalid_tag_targets", "applies_to must contain supported entity tables or *", {});
  };
  LET $merge = IF $body.merge_strategy = NONE { "replace" } ELSE { $body.merge_strategy };
  IF $merge NOT IN ["replace", "union", "append"] {
    RETURN fn::http::error(400, "invalid_merge_strategy", "merge_strategy must be replace, union or append", {});
  };
  IF "required" IN object::keys($body) AND !type::is_bool($body.required) {
    RETURN fn::http::error(400, "invalid_tag_required", "required must be boolean", {});
  };

  LET $raw_type = $body.type;
  LET $primitive = type::is_string($raw_type)
    AND ($raw_type IN ["str", "float", "bool", "datetime", "record"]
      OR string::matches(<string>$raw_type, /^record<[a-z_][a-z0-9_]{0,63}>$/)
      OR string::matches(<string>$raw_type, /^range<-?[0-9]+(\.[0-9]+)?,-?[0-9]+(\.[0-9]+)?>$/));
  IF type::is_string($raw_type) AND !$primitive AND !string::starts_with($raw_type, "tag_type:") {
    RETURN fn::http::error(400, "unsupported_tag_primitive", "Only str, float, bool, datetime, record and range<min,max> primitives are supported; result is not supported", {});
  };
  LET $named = fn::tag::type_record($raw_type);
  LET $type_ref = IF $primitive { $raw_type }
    ELSE IF $named != NONE { $named.id }
    ELSE { NONE };
  IF $type_ref = NONE {
    RETURN fn::http::error(404, "tag_type_not_found", "Named tag type was not found", {});
  };
  IF fn::tag::expr_deprecated($type_ref, 0) {
    RETURN fn::http::error(409, "tag_type_deprecated", "A new tag definition cannot reference a deprecated type", { type_ref: $type_ref });
  };
  LET $has_default = "default_value" IN object::keys($body);
  IF $has_default {
    LET $check = fn::tag::validate($type_ref, $body.default_value, 0);
    IF !$check.ok {
      RETURN fn::http::error(400, "invalid_tag_default", "Default value does not match the tag schema", $check);
    };
  };
  LET $description = IF type::is_string($body.description) { $body.description } ELSE { "" };
  LET $created = CREATE ONLY $id SET
    key = $key,
    description = $description,
    type_ref = $type_ref,
    applies_to = array::distinct($body.applies_to),
    required = $body.required = true,
    default_value = IF $has_default { $body.default_value } ELSE { NONE },
    has_default = $has_default,
    merge_strategy = $merge,
    active = true,
    created_by = $ctx.user_id;
  RETURN fn::http::ok(201, $created);
};

-- ---------------------------------------------------------------------------
-- Interface = reusable group of required/optional tag definitions + defaults
-- ---------------------------------------------------------------------------
DEFINE FUNCTION OVERWRITE fn::tag::normalize_requirement($raw: any, $targets: array) -> object {
  IF !type::is_object($raw) OR !type::is_string($raw.key) {
    RETURN { ok: false, code: "invalid_interface_requirement", message: "Each requirement needs a tag key", details: {} };
  };
  LET $def = fn::tag::definition($raw.key);
  IF $def = NONE {
    RETURN { ok: false, code: "tag_not_found", message: "Interface references an unknown tag", details: { key: $raw.key } };
  };
  IF "required" IN object::keys($raw) AND !type::is_bool($raw.required) {
    RETURN { ok: false, code: "invalid_interface_requirement", message: "required must be boolean", details: { key: $raw.key } };
  };
  IF !array::all($targets, |$t| "*" IN $def.applies_to OR $t IN $def.applies_to) {
    RETURN { ok: false, code: "interface_target_mismatch", message: "A required tag does not support every interface target", details: { key: $raw.key } };
  };
  LET $has_default = "default_value" IN object::keys($raw);
  IF $has_default {
    LET $check = fn::tag::validate($def.type_ref, $raw.default_value, 0);
    IF !$check.ok {
      RETURN { ok: false, code: "invalid_interface_default", message: "Interface default does not match the tag schema", details: $check };
    };
  };
  RETURN { ok: true, value: {
    key: $raw.key,
    required: IF "required" IN object::keys($raw) { $raw.required } ELSE { true },
    has_default: $has_default,
    default_value: IF $has_default { $raw.default_value } ELSE { NONE }
  } };
};

DEFINE FUNCTION OVERWRITE fn::api::tag_interface_list($req: object) -> object {
  LET $interfaces = SELECT * FROM tag_interface ORDER BY namespace, name, version;
  RETURN fn::http::ok(200, { count: array::len($interfaces), interfaces: $interfaces });
};

DEFINE FUNCTION OVERWRITE fn::api::tag_interface_create($req: object) -> object {
  LET $ctx = $req.context.ctx;
  IF !$ctx.platform_admin {
    RETURN fn::http::error(403, "forbidden", "Only a platform administrator can register tag interfaces", {});
  };
  LET $body = $req.body;
  IF !type::is_object($body) {
    RETURN fn::http::error(400, "invalid_body", "JSON object body is required", {});
  };
  IF !type::is_string($body.namespace) OR !string::matches($body.namespace, /^[a-z][a-z0-9_]{1,32}$/)
    OR !type::is_string($body.name) OR !string::matches($body.name, /^[a-z][a-z0-9_]{1,63}$/) {
    RETURN fn::http::error(400, "invalid_interface_name", "Invalid interface namespace or name", {});
  };
  IF !type::is_int($body.version) OR $body.version < 1 {
    RETURN fn::http::error(400, "invalid_tag_version", "version must be a positive integer", {});
  };
  IF !type::is_array($body.applies_to) OR array::len($body.applies_to) = 0
    OR !array::all($body.applies_to, |$t| type::is_string($t) AND $t IN ["resource", "node", "app_user", "tenant", "group"]) {
    RETURN fn::http::error(400, "invalid_tag_targets", "applies_to must contain supported entity tables", {});
  };
  IF !type::is_array($body.requires) OR array::len($body.requires) = 0 {
    RETURN fn::http::error(400, "invalid_interface_requirements", "requires must be a non-empty array", {});
  };
  LET $keys = array::map($body.requires, |$r| $r.key);
  IF array::len(array::distinct($keys)) != array::len($keys) {
    RETURN fn::http::error(400, "duplicate_interface_requirement", "Interface requirement keys must be unique", {});
  };
  LET $normalized = array::map($body.requires, |$r| fn::tag::normalize_requirement($r, $body.applies_to));
  LET $errors = array::filter($normalized, |$r| !$r.ok);
  IF array::len($errors) > 0 {
    LET $error = array::first($errors);
    RETURN fn::http::error(400, $error.code, $error.message, $error.details);
  };
  LET $requirements = array::map($normalized, |$r| $r.value);
  LET $key = $body.namespace + "_" + $body.name + "_" + <string>$body.version;
  LET $id = type::record("tag_interface", $key);
  IF record::exists($id) {
    RETURN fn::http::error(409, "tag_interface_exists", "This interface version already exists", {});
  };
  LET $created = CREATE ONLY $id SET
    namespace = $body.namespace,
    name = $body.name,
    version = $body.version,
    ref = $body.namespace + ":" + $body.name + "@" + <string>$body.version,
    applies_to = array::distinct($body.applies_to),
    requires = $requirements,
    created_by = $ctx.user_id;
  RETURN fn::http::ok(201, $created);
};

-- ---------------------------------------------------------------------------
-- Entity tags and interface attachment
-- ---------------------------------------------------------------------------
DEFINE FUNCTION OVERWRITE fn::api::tag_entity_get($req: object) -> object {
  LET $ctx = $req.context.ctx;
  LET $entity = fn::tag::entity($req.params.table, $req.params.id);
  IF $entity = NONE {
    RETURN fn::http::error(404, "entity_not_found", "Supported entity was not found", {});
  };
  IF !fn::tag::can_read($ctx, $entity) {
    RETURN fn::http::error(403, "forbidden", "You cannot read tags for this entity", {});
  };
  LET $tags = SELECT * FROM entity_tag WHERE in = $entity ORDER BY key;
  LET $interfaces = SELECT * FROM entity_interface WHERE in = $entity;
  RETURN fn::http::ok(200, {
    entity: $entity,
    scope: fn::tag::scope($entity),
    count: array::len($tags),
    tags: $tags,
    interfaces: $interfaces
  });
};

DEFINE FUNCTION OVERWRITE fn::api::tag_entity_put($req: object) -> object {
  LET $ctx = $req.context.ctx;
  LET $entity = fn::tag::entity($req.params.table, $req.params.id);
  IF $entity = NONE {
    RETURN fn::http::error(404, "entity_not_found", "Supported entity was not found", {});
  };
  IF !type::is_object($req.body) {
    RETURN fn::http::error(400, "invalid_body", "JSON object body is required", {});
  };
  LET $has_value = "value" IN object::keys($req.body);
  LET $result = fn::tag::write($ctx, $entity, $req.params.key, $req.body.value, $has_value);
  RETURN fn::api::tag_write_response($result);
};

DEFINE FUNCTION OVERWRITE fn::api::tag_entity_delete($req: object) -> object {
  LET $ctx = $req.context.ctx;
  LET $entity = fn::tag::entity($req.params.table, $req.params.id);
  IF $entity = NONE {
    RETURN fn::http::error(404, "entity_not_found", "Supported entity was not found", {});
  };
  IF !fn::tag::can_manage($ctx, $entity) {
    RETURN fn::http::error(403, "forbidden", "You cannot modify tags in this entity scope", {});
  };
  LET $def = fn::tag::definition($req.params.key);
  IF $def = NONE {
    RETURN fn::http::error(404, "tag_not_found", "Tag definition was not found", {});
  };
  LET $existing = array::first(SELECT * FROM entity_tag WHERE in = $entity AND out = $def.id LIMIT 1);
  IF $existing = NONE {
    RETURN fn::http::error(404, "entity_tag_not_found", "Entity does not have this tag", {});
  };
  DELETE $existing.id;
  RETURN fn::http::ok(200, { deleted: true, entity: $entity, key: $def.key });
};

DEFINE FUNCTION OVERWRITE fn::api::tag_interface_attach($req: object) -> object {
  LET $ctx = $req.context.ctx;
  LET $entity = fn::tag::entity($req.params.table, $req.params.id);
  IF $entity = NONE {
    RETURN fn::http::error(404, "entity_not_found", "Supported entity was not found", {});
  };
  IF !type::is_object($req.body) {
    RETURN fn::http::error(400, "invalid_body", "JSON object body is required", {});
  };
  LET $interface = fn::tag::interface($req.body.interface);
  IF $interface = NONE {
    RETURN fn::http::error(404, "tag_interface_not_found", "Tag interface was not found", {});
  };
  IF !fn::tag::can_manage($ctx, $entity) {
    RETURN fn::http::error(403, "forbidden", "You cannot attach interfaces in this entity scope", {});
  };
  LET $table = string::split(<string>$entity, ":")[0];
  IF $table NOT IN $interface.applies_to {
    RETURN fn::http::error(400, "interface_target_mismatch", "Interface does not apply to this entity table", {});
  };
  LET $interface_id = $interface.id;
  LET $already = array::first(SELECT * FROM entity_interface WHERE in = $entity AND out = $interface_id LIMIT 1);
  IF $already != NONE {
    RETURN fn::http::error(409, "entity_interface_exists", "Interface is already attached to this entity", {});
  };

  LET $states = array::map($interface.requires, |$r| {
    requirement: $r,
    definition: fn::tag::definition($r.key),
    existing: array::first(SELECT * FROM entity_tag WHERE in = $entity AND out = type::record("tag_def", $r.key) LIMIT 1)
  });
  LET $missing_states = array::filter($states, |$s|
    $s.requirement.required = true AND $s.existing = NONE
    AND $s.requirement.has_default != true AND $s.definition.has_default != true
  );
  IF array::len($missing_states) > 0 {
    LET $missing = array::map($missing_states, |$s| $s.requirement.key);
    RETURN fn::http::error(422, "interface_incomplete", "Required tags are missing and have no defaults", { missing: $missing });
  };

  -- Fill absent defaults only after every required value is known to be
  -- satisfiable. Explicit interface defaults override tag-definition defaults.
  FOR $state IN $states {
    IF $state.existing = NONE AND ($state.requirement.has_default = true OR $state.definition.has_default = true) {
      LET $use_interface_default = $state.requirement.has_default = true;
      LET $default = IF $use_interface_default { $state.requirement.default_value } ELSE { $state.definition.default_value };
      LET $written = fn::tag::write($ctx, $entity, $state.requirement.key, $default, true);
      IF $written.ok != true {
        RETURN fn::api::tag_write_response($written);
      };
    };
  };
  RELATE $entity->entity_interface->$interface_id SET created_by = $ctx.user_id;
  LET $attached = array::first(SELECT * FROM entity_interface WHERE in = $entity AND out = $interface_id LIMIT 1);
  LET $tags = SELECT * FROM entity_tag WHERE in = $entity ORDER BY key;
  RETURN fn::http::ok(201, { attached: $attached, interface: $interface, tags: $tags });
};

DEFINE FUNCTION OVERWRITE fn::api::tag_interface_detach($req: object) -> object {
  LET $ctx = $req.context.ctx;
  LET $entity = fn::tag::entity($req.params.table, $req.params.id);
  IF $entity = NONE {
    RETURN fn::http::error(404, "entity_not_found", "Supported entity was not found", {});
  };
  IF !fn::tag::can_manage($ctx, $entity) {
    RETURN fn::http::error(403, "forbidden", "You cannot detach interfaces in this entity scope", {});
  };
  LET $interface = fn::tag::interface($req.params.interface);
  IF $interface = NONE {
    RETURN fn::http::error(404, "tag_interface_not_found", "Tag interface was not found", {});
  };
  LET $interface_id = $interface.id;
  LET $existing = array::first(SELECT * FROM entity_interface WHERE in = $entity AND out = $interface_id LIMIT 1);
  IF $existing = NONE {
    RETURN fn::http::error(404, "entity_interface_not_found", "Interface is not attached to this entity", {});
  };
  DELETE $existing.id;
  RETURN fn::http::ok(200, { deleted: true, entity: $entity, interface: $interface_id, note: "Attached tag values are preserved" });
};

-- ---------------------------------------------------------------------------
-- Selector query. Candidate lookup uses the key index; every result is then
-- filtered by the caller's actual entity read permission, never only by tenant.
-- ---------------------------------------------------------------------------
DEFINE FUNCTION OVERWRITE fn::api::tag_query($req: object) -> object {
  LET $ctx = $req.context.ctx;
  LET $body = $req.body;
  IF !type::is_object($body) OR !type::is_string($body.key) OR string::trim($body.key) = "" {
    RETURN fn::http::error(400, "invalid_tag_selector", "A non-empty tag key is required", {});
  };
  LET $op = IF type::is_string($body.op) { $body.op } ELSE { "eq" };
  IF $op NOT IN ["eq", "exists", "contains", "gt", "gte", "lt", "lte"] {
    RETURN fn::http::error(400, "invalid_tag_operator", "Supported operators: eq/exists/contains/gt/gte/lt/lte", {});
  };
  IF $op != "exists" AND "value" NOT IN object::keys($body) {
    RETURN fn::http::error(400, "invalid_tag_selector", "value is required for this operator", {});
  };
  LET $table = IF type::is_string($body.table) { $body.table } ELSE { "" };
  IF $table != "" AND $table NOT IN ["resource", "node", "app_user", "tenant", "group"] {
    RETURN fn::http::error(400, "invalid_entity_table", "Unsupported entity table", {});
  };
  LET $case = IF type::is_string($body.case) { $body.case } ELSE { "" };
  LET $limit = IF type::is_int($body.limit) { $body.limit } ELSE { 50 };
  IF $limit < 1 OR $limit > 200 {
    RETURN fn::http::error(400, "invalid_tag_limit", "limit must be between 1 and 200", {});
  };
  LET $key = string::trim($body.key);
  LET $candidates = SELECT * FROM entity_tag WHERE key = $key;
  LET $table_matches = IF $table = "" { $candidates } ELSE {
    array::filter($candidates, |$t| string::starts_with(<string>$t.in, $table + ":"))
  };
  LET $value_matches = array::filter($table_matches, |$t| fn::tag::matches($t, $op, $body.value, $case));
  LET $visible = array::filter($value_matches, |$t| fn::tag::can_read($ctx, $t.in));
  LET $page = array::slice($visible, 0, $limit);
  LET $matches = array::map($page, |$t| {
    entity: $t.in,
    key: $t.key,
    type_ref: $t.type_ref,
    type_version: $t.type_version,
    value: $t.value,
    value_kind: $t.value_kind,
    variant_case: $t.variant_case
  });
  RETURN fn::http::ok(200, { count: array::len($visible), returned: array::len($matches), matches: $matches });
};
