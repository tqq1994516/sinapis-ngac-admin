-- framework/surql/25_tag_core.surql
-- Schema and runtime validation for the typed tag system. Named types are
-- immutable through the API and may only reference already-existing types;
-- recursive/forward references therefore cannot be introduced.

DEFINE FUNCTION OVERWRITE fn::tag::ok() -> object {
  RETURN { ok: true, code: "ok", message: "ok", path: "" };
};

DEFINE FUNCTION OVERWRITE fn::tag::invalid($code: string, $message: string, $path: string) -> object {
  RETURN { ok: false, code: $code, message: $message, path: $path };
};

DEFINE FUNCTION OVERWRITE fn::tag::type_record($value: any) -> any {
  IF type::is_record($value) AND string::starts_with(<string>$value, "tag_type:") {
    RETURN SELECT * FROM ONLY $value;
  };
  IF type::is_string($value) AND string::starts_with($value, "tag_type:") {
    LET $id = type::record("tag_type", string::slice($value, 9));
    RETURN SELECT * FROM ONLY $id;
  };
  RETURN NONE;
};

-- ---------------------------------------------------------------------------
-- Schema validation
-- ---------------------------------------------------------------------------
DEFINE FUNCTION OVERWRITE fn::tag::field_schema_valid($field: any, $depth: int) -> bool {
  IF !type::is_object($field) OR !type::is_string($field.name) {
    RETURN false;
  };
  IF !string::matches($field.name, /^[A-Za-z_][A-Za-z0-9_]{0,63}$/) {
    RETURN false;
  };
  IF "required" IN object::keys($field) AND !type::is_bool($field.required) {
    RETURN false;
  };
  RETURN fn::tag::expr_valid($field.type, $depth + 1);
};

DEFINE FUNCTION OVERWRITE fn::tag::variant_schema_valid($case: any, $depth: int) -> bool {
  IF !type::is_object($case) OR !type::is_string($case.name) {
    RETURN false;
  };
  IF !string::matches($case.name, /^[A-Za-z_][A-Za-z0-9_]{0,63}$/) {
    RETURN false;
  };
  IF "payload" IN object::keys($case) {
    RETURN fn::tag::expr_valid($case.payload, $depth + 1);
  };
  RETURN true;
};

DEFINE FUNCTION OVERWRITE fn::tag::flag_schema_valid($flag: any) -> bool {
  RETURN type::is_object($flag)
    AND type::is_string($flag.name)
    AND string::matches($flag.name, /^[A-Za-z_][A-Za-z0-9_]{0,63}$/)
    AND type::is_int($flag.bit)
    AND $flag.bit >= 1;
};

DEFINE FUNCTION OVERWRITE fn::tag::expr_valid($expr: any, $depth: int) -> bool {
  IF $depth > $max_nesting_depth {
    RETURN false;
  };
  IF type::is_string($expr) {
    -- This is intentionally exhaustive: int/decimal/bytes/result and every
    -- other primitive are outside this tag system. datetime and record
    -- references are supported because they are tagged scalars, not results.
    RETURN $expr IN ["str", "float", "bool", "datetime", "record"]
      OR string::matches(<string>$expr, /^record<[a-z_][a-z0-9_]{0,63}>$/)
      -- range<min,max> is a bounded number: both bounds are JSON numbers,
      -- written without spaces so the expression stays a single token.
      OR string::matches(<string>$expr, /^range<-?[0-9]+(\.[0-9]+)?,-?[0-9]+(\.[0-9]+)?>$/);
  };
  LET $type = fn::tag::type_record($expr);
  IF $type = NONE OR $type.status = "deprecated" {
    RETURN false;
  };
  RETURN fn::tag::definition_valid($type.kind, $type.definition, $depth + 1);
};

DEFINE FUNCTION OVERWRITE fn::tag::definition_valid($kind: string, $definition: any, $depth: int) -> bool {
  IF $depth > $max_nesting_depth OR !type::is_object($definition) {
    RETURN false;
  };
  IF $kind = "record" {
    LET $fields = $definition.fields;
    IF !type::is_array($fields) OR array::len($fields) = 0 {
      RETURN false;
    };
    LET $names = array::map($fields, |$f| $f.name);
    RETURN array::all($fields, |$f| fn::tag::field_schema_valid($f, $depth))
      AND array::len(array::distinct($names)) = array::len($names);
  };
  IF $kind = "variant" {
    LET $cases = $definition.cases;
    IF !type::is_array($cases) OR array::len($cases) = 0 {
      RETURN false;
    };
    LET $names = array::map($cases, |$c| $c.name);
    RETURN array::all($cases, |$c| fn::tag::variant_schema_valid($c, $depth))
      AND array::len(array::distinct($names)) = array::len($names);
  };
  IF $kind = "enum" {
    LET $cases = $definition.cases;
    RETURN type::is_array($cases) AND array::len($cases) > 0
      AND array::all($cases, |$c| type::is_string($c) AND string::matches($c, /^[A-Za-z_][A-Za-z0-9_]{0,63}$/))
      AND array::len(array::distinct($cases)) = array::len($cases);
  };
  IF $kind = "flags" {
    LET $flags = $definition.flags;
    IF !type::is_array($flags) OR array::len($flags) = 0 {
      RETURN false;
    };
    LET $names = array::map($flags, |$f| $f.name);
    LET $bits = array::map($flags, |$f| $f.bit);
    RETURN array::all($flags, |$f| fn::tag::flag_schema_valid($f))
      AND array::len(array::distinct($names)) = array::len($names)
      AND array::len(array::distinct($bits)) = array::len($bits);
  };
  IF $kind = "union" {
    LET $cases = $definition.cases;
    RETURN type::is_array($cases) AND array::len($cases) >= 2
      AND array::all($cases, |$t| fn::tag::expr_valid($t, $depth + 1));
  };
  IF $kind IN ["list", "option"] {
    RETURN fn::tag::expr_valid($definition.items, $depth + 1);
  };
  IF $kind = "tuple" {
    LET $items = $definition.items;
    RETURN type::is_array($items) AND array::len($items) > 0
      AND array::all($items, |$t| fn::tag::expr_valid($t, $depth + 1));
  };
  IF $kind = "map" {
    LET $key_ok = "keys" NOT IN object::keys($definition) OR $definition.keys = "str";
    RETURN $key_ok AND fn::tag::expr_valid($definition.values, $depth + 1);
  };
  IF $kind = "alias" {
    RETURN fn::tag::expr_valid($definition.type, $depth + 1);
  };
  RETURN false;
};

-- Lifecycle checks are separate from value validation: an old value must still
-- validate against its immutable source schema after that schema is deprecated.
-- New schemas and new writes use this recursive check to close indirect uses too.
DEFINE FUNCTION OVERWRITE fn::tag::expr_deprecated($expr: any, $depth: int) -> bool {
  IF $depth > $max_nesting_depth OR type::is_string($expr) {
    RETURN false;
  };
  LET $type = fn::tag::type_record($expr);
  IF $type = NONE {
    RETURN false;
  };
  IF $type.status = "deprecated" {
    RETURN true;
  };
  RETURN fn::tag::definition_deprecated($type.kind, $type.definition, $depth + 1);
};

DEFINE FUNCTION OVERWRITE fn::tag::definition_deprecated($kind: string, $definition: any, $depth: int) -> bool {
  IF $depth > $max_nesting_depth OR !type::is_object($definition) {
    RETURN true;
  };
  IF $kind = "record" {
    RETURN array::len(array::filter($definition.fields, |$f| fn::tag::expr_deprecated($f.type, $depth + 1))) > 0;
  };
  IF $kind = "variant" {
    RETURN array::len(array::filter($definition.cases, |$c|
      "payload" IN object::keys($c) AND fn::tag::expr_deprecated($c.payload, $depth + 1)
    )) > 0;
  };
  IF $kind = "union" {
    RETURN array::len(array::filter($definition.cases, |$t| fn::tag::expr_deprecated($t, $depth + 1))) > 0;
  };
  IF $kind IN ["list", "option"] {
    RETURN fn::tag::expr_deprecated($definition.items, $depth + 1);
  };
  IF $kind = "tuple" {
    RETURN array::len(array::filter($definition.items, |$t| fn::tag::expr_deprecated($t, $depth + 1))) > 0;
  };
  IF $kind = "map" {
    RETURN fn::tag::expr_deprecated($definition.values, $depth + 1);
  };
  IF $kind = "alias" {
    RETURN fn::tag::expr_deprecated($definition.type, $depth + 1);
  };
  RETURN false;
};

-- ---------------------------------------------------------------------------
-- Runtime value validation
-- ---------------------------------------------------------------------------
DEFINE FUNCTION OVERWRITE fn::tag::validate_record_field($field: object, $value: object, $depth: int) -> object {
  IF $field.name NOT IN object::keys($value) {
    IF $field.required = true {
      RETURN fn::tag::invalid("required_field", "Required record field is missing", $field.name);
    };
    RETURN fn::tag::ok();
  };
  LET $check = fn::tag::validate($field.type, $value[$field.name], $depth + 1);
  IF !$check.ok {
    RETURN $check + { path: $field.name + IF $check.path = "" THEN "" ELSE "." + $check.path END };
  };
  RETURN fn::tag::ok();
};

DEFINE FUNCTION OVERWRITE fn::tag::validate_map_value($type: any, $value: object, $key: string, $depth: int) -> object {
  LET $check = fn::tag::validate($type, $value[$key], $depth + 1);
  IF !$check.ok {
    RETURN $check + { path: $key + IF $check.path = "" THEN "" ELSE "." + $check.path END };
  };
  RETURN fn::tag::ok();
};

DEFINE FUNCTION OVERWRITE fn::tag::validate_tuple_items($types: array, $values: array, $index: int, $depth: int) -> object {
  IF $index >= array::len($types) {
    RETURN fn::tag::ok();
  };
  LET $check = fn::tag::validate($types[$index], $values[$index], $depth + 1);
  IF !$check.ok {
    RETURN $check + { path: <string>$index };
  };
  RETURN fn::tag::validate_tuple_items($types, $values, $index + 1, $depth);
};

DEFINE FUNCTION OVERWRITE fn::tag::validate($expr: any, $value: any, $depth: int) -> object {
  IF $depth > $max_nesting_depth {
    RETURN fn::tag::invalid("type_depth_exceeded", "Type nesting exceeds 16 levels", "");
  };
  IF type::is_string($expr) {
    IF $expr = "str" {
      RETURN IF type::is_string($value) THEN fn::tag::ok() ELSE fn::tag::invalid("expected_str", "Expected a string", "") END;
    };
    IF $expr = "float" {
      -- JSON has one number syntax. Accept integer-looking JSON numbers too;
      -- root-level float projections are explicitly cast before storage.
      RETURN IF type::is_float($value) OR type::is_int($value) THEN fn::tag::ok() ELSE fn::tag::invalid("expected_float", "Expected a JSON number", "") END;
    };
    IF $expr = "bool" {
      RETURN IF type::is_bool($value) THEN fn::tag::ok() ELSE fn::tag::invalid("expected_bool", "Expected a boolean", "") END;
    };
    IF $expr = "datetime" {
      RETURN IF type::is_datetime($value) THEN fn::tag::ok() ELSE fn::tag::invalid("expected_datetime", "Expected an RFC 3339 datetime", "") END;
    };
    IF $expr = "record" {
      RETURN IF type::is_record($value) THEN fn::tag::ok() ELSE fn::tag::invalid("expected_record_ref", "Expected a record reference", "") END;
    };
    IF string::matches(<string>$expr, /^range<-?[0-9]+(\.[0-9]+)?,-?[0-9]+(\.[0-9]+)?>$/) {
      -- range<min,max> stores a plain number that must sit inside the closed
      -- interval. The value column is value_float, so range queries and the
      -- (key, value_float) index keep working without a second projection.
      LET $parts = string::split(string::replace(string::replace(<string>$expr, "range<", ""), ">", ""), ",");
      LET $min = <float>$parts[0];
      LET $max = <float>$parts[1];
      IF $min > $max {
        RETURN fn::tag::invalid("invalid_range_bounds", "Range minimum is greater than its maximum", "");
      };
      IF !(type::is_int($value) OR type::is_float($value)) {
        RETURN fn::tag::invalid("expected_range", "Expected a number inside the declared range", "");
      };
      LET $number = <float>$value;
      IF $number < $min {
        RETURN fn::tag::invalid("range_below_minimum", "Value is below the range minimum", "");
      };
      IF $number > $max {
        RETURN fn::tag::invalid("range_above_maximum", "Value is above the range maximum", "");
      };
      RETURN fn::tag::ok();
    };
    IF string::matches(<string>$expr, /^record<[a-z_][a-z0-9_]{0,63}>$/) {
      -- record<table> pins the referenced table; the tag stores the reference,
      -- never the referenced record itself.
      LET $table = string::replace(string::replace(<string>$expr, "record<", ""), ">", "");
      IF !type::is_record($value) {
        RETURN fn::tag::invalid("expected_record_ref", "Expected a record reference", "");
      };
      IF string::split(<string>$value, ":")[0] != $table {
        RETURN fn::tag::invalid("record_table_mismatch", "Record reference points at an unexpected table", "");
      };
      RETURN fn::tag::ok();
    };
    RETURN fn::tag::invalid("unsupported_tag_primitive", "Only str, float, bool, datetime, record and range<min,max> primitives are supported; result is not supported", "");
  };

  LET $type = fn::tag::type_record($expr);
  IF $type = NONE {
    RETURN fn::tag::invalid("tag_type_not_found", "Named tag type was not found", "");
  };
  LET $kind = $type.kind;
  LET $definition = $type.definition;

  IF $kind = "alias" {
    RETURN fn::tag::validate($definition.type, $value, $depth + 1);
  };
  IF $kind = "option" {
    IF $value = NONE OR $value = NULL {
      RETURN fn::tag::ok();
    };
    RETURN fn::tag::validate($definition.items, $value, $depth + 1);
  };
  IF $kind = "enum" {
    IF type::is_string($value) AND $value IN $definition.cases {
      RETURN fn::tag::ok();
    };
    RETURN fn::tag::invalid("invalid_enum_case", "Value is not a declared enum case", "");
  };
  IF $kind = "flags" {
    IF !type::is_array($value) OR array::len(array::distinct($value)) != array::len($value) {
      RETURN fn::tag::invalid("invalid_flags", "Flags must be an array of unique stable names", "");
    };
    LET $allowed = array::map($definition.flags, |$f| $f.name);
    IF array::all($value, |$v| type::is_string($v) AND $v IN $allowed) {
      RETURN fn::tag::ok();
    };
    RETURN fn::tag::invalid("invalid_flag", "Flags contain an undeclared name", "");
  };
  IF $kind = "record" {
    IF !type::is_object($value) {
      RETURN fn::tag::invalid("expected_record", "Expected an object for record type", "");
    };
    LET $names = array::map($definition.fields, |$f| $f.name);
    IF !array::all(object::keys($value), |$k| $k IN $names) {
      RETURN fn::tag::invalid("unknown_record_field", "Record contains an undeclared field", "");
    };
    LET $checks = array::map($definition.fields, |$f| fn::tag::validate_record_field($f, $value, $depth));
    LET $errors = array::filter($checks, |$c| !$c.ok);
    IF array::len($errors) > 0 {
      RETURN array::first($errors);
    };
    RETURN fn::tag::ok();
  };
  IF $kind = "variant" {
    IF !type::is_object($value) OR !type::is_string($value.case) {
      RETURN fn::tag::invalid("expected_variant", "Variant must be an adjacent-tagged object: {case, value?}", "");
    };
    IF !array::all(object::keys($value), |$k| $k IN ["case", "value"]) {
      RETURN fn::tag::invalid("invalid_variant_shape", "Variant accepts only case and value properties", "");
    };
    LET $selected = array::filter($definition.cases, |$c| $c.name = $value.case);
    IF array::len($selected) != 1 {
      RETURN fn::tag::invalid("invalid_variant_case", "Variant case is not declared", "case");
    };
    LET $case = array::first($selected);
    LET $has_payload = "payload" IN object::keys($case);
    LET $has_value = "value" IN object::keys($value);
    IF $has_payload AND !$has_value {
      RETURN fn::tag::invalid("missing_variant_payload", "Variant case requires a payload", "value");
    };
    IF !$has_payload AND $has_value AND $value.value != NONE AND $value.value != NULL {
      RETURN fn::tag::invalid("unexpected_variant_payload", "This variant case has no payload", "value");
    };
    IF $has_payload {
      RETURN fn::tag::validate($case.payload, $value.value, $depth + 1);
    };
    RETURN fn::tag::ok();
  };
  IF $kind = "union" {
    LET $checks = array::map($definition.cases, |$t| fn::tag::validate($t, $value, $depth + 1));
    LET $matches = array::filter($checks, |$c| $c.ok);
    IF array::len($matches) = 1 {
      RETURN fn::tag::ok();
    };
    IF array::len($matches) > 1 {
      RETURN fn::tag::invalid("ambiguous_union", "Untagged union value matches more than one case", "");
    };
    RETURN fn::tag::invalid("no_union_match", "Untagged union value matches no declared case", "");
  };
  IF $kind = "list" {
    IF !type::is_array($value) {
      RETURN fn::tag::invalid("expected_list", "Expected an array", "");
    };
    LET $checks = array::map($value, |$v| fn::tag::validate($definition.items, $v, $depth + 1));
    LET $errors = array::filter($checks, |$c| !$c.ok);
    IF array::len($errors) > 0 {
      RETURN array::first($errors);
    };
    RETURN fn::tag::ok();
  };
  IF $kind = "tuple" {
    IF !type::is_array($value) OR array::len($value) != array::len($definition.items) {
      RETURN fn::tag::invalid("invalid_tuple", "Tuple length does not match its schema", "");
    };
    RETURN fn::tag::validate_tuple_items($definition.items, $value, 0, $depth);
  };
  IF $kind = "map" {
    IF !type::is_object($value) {
      RETURN fn::tag::invalid("expected_map", "Expected an object with string keys", "");
    };
    LET $checks = array::map(object::keys($value), |$k| fn::tag::validate_map_value($definition.values, $value, $k, $depth));
    LET $errors = array::filter($checks, |$c| !$c.ok);
    IF array::len($errors) > 0 {
      RETURN array::first($errors);
    };
    RETURN fn::tag::ok();
  };
  RETURN fn::tag::invalid("unsupported_tag_type", "Unsupported tag type; result is not supported", "");
};

-- ---------------------------------------------------------------------------
-- Entity resolution, tenant/group scope and read/write authorization
-- ---------------------------------------------------------------------------
DEFINE FUNCTION OVERWRITE fn::tag::entity($table: string, $id: string) -> any {
  IF $table NOT IN ["resource", "node", "app_user", "tenant", "group"] OR string::trim($id) = "" {
    RETURN NONE;
  };
  LET $entity = type::record($table, string::trim($id));
  IF !record::exists($entity) {
    RETURN NONE;
  };
  RETURN $entity;
};

DEFINE FUNCTION OVERWRITE fn::tag::scope($entity: record) -> object {
  LET $entity_value = SELECT * FROM ONLY $entity;
  LET $name = <string>$entity;
  IF string::starts_with($name, "tenant:") {
    RETURN { tenant: $entity_value.id, group: $entity_value.group };
  };
  IF string::starts_with($name, "group:") {
    RETURN { tenant: NONE, group: $entity_value.id };
  };
  RETURN { tenant: $entity_value.tenant, group: $entity_value.group };
};

DEFINE FUNCTION OVERWRITE fn::tag::can_manage($ctx: object, $entity: record) -> bool {
  IF $ctx.platform_admin = true {
    RETURN true;
  };
  LET $scope = fn::tag::scope($entity);
  IF $scope.tenant != NONE {
    RETURN fn::authz::can_manage_tenant($ctx, $scope.tenant);
  };
  IF $scope.group != NONE {
    RETURN fn::authz::can_manage_group($ctx, $scope.group);
  };
  RETURN false;
};

DEFINE FUNCTION OVERWRITE fn::tag::can_read($ctx: object, $entity: record) -> bool {
  IF $ctx.platform_admin = true {
    RETURN true;
  };
  LET $name = <string>$entity;
  LET $scope = fn::tag::scope($entity);
  IF string::starts_with($name, "resource:") {
    LET $resource = SELECT * FROM ONLY $entity;
    IF fn::resource::can_read($ctx.user_node, $resource.node) {
      RETURN true;
    };
  };
  IF string::starts_with($name, "node:") AND $entity = $ctx.user_node {
    RETURN true;
  };
  IF string::starts_with($name, "app_user:") AND $entity = $ctx.user_id {
    RETURN true;
  };
  IF string::starts_with($name, "node:") {
    RETURN fn::authz::can_read_policy_node($ctx, SELECT * FROM ONLY $entity);
  };
  IF $scope.tenant != NONE {
    RETURN fn::authz::can_audit_tenant($ctx, $scope.tenant);
  };
  IF $scope.group != NONE {
    RETURN fn::authz::is_group_admin($ctx, $scope.group);
  };
  RETURN false;
};

DEFINE FUNCTION OVERWRITE fn::tag::definition($key: string) -> any {
  RETURN array::first(SELECT * FROM tag_def WHERE key = $key LIMIT 1);
};

DEFINE FUNCTION OVERWRITE fn::tag::interface($value: any) -> any {
  IF type::is_record($value) AND string::starts_with(<string>$value, "tag_interface:") {
    RETURN SELECT * FROM ONLY $value;
  };
  IF !type::is_string($value) OR string::trim($value) = "" {
    RETURN NONE;
  };
  LET $raw = string::trim($value);
  LET $id = IF string::starts_with($raw, "tag_interface:") THEN string::slice($raw, 14) ELSE $raw END;
  RETURN SELECT * FROM ONLY type::record("tag_interface", $id);
};

-- Shared projection used by normal writes and lifecycle migrations. Keeping the
-- kind/type_version/index columns in one function prevents migrated rows from
-- having a different shape from rows written through the public API.
DEFINE FUNCTION OVERWRITE fn::tag::projection($type_ref: any, $candidate: any) -> object {
  LET $type = fn::tag::type_record($type_ref);
  LET $kind = IF $type_ref = "str" { "str" }
    ELSE IF $type_ref = "float" { "float" }
    ELSE IF $type_ref = "bool" { "bool" }
    ELSE IF $type_ref = "datetime" { "datetime" }
    ELSE IF $type_ref = "record" OR string::matches(<string>$type_ref, /^record<[a-z_][a-z0-9_]{0,63}>$/) { "ref" }
    ELSE IF string::matches(<string>$type_ref, /^range<-?[0-9]+(\.[0-9]+)?,-?[0-9]+(\.[0-9]+)?>$/) { "range" }
    ELSE IF $type != NONE AND $type.kind = "variant" { "variant" }
    ELSE IF $candidate = NONE OR $candidate = NULL { "none" }
    ELSE IF type::is_array($candidate) { "array" }
    ELSE IF type::is_object($candidate) { "object" }
    ELSE IF type::is_bool($candidate) { "bool" }
    ELSE IF type::is_datetime($candidate) { "datetime" }
    ELSE IF type::is_record($candidate) { "ref" }
    ELSE IF type::is_int($candidate) OR type::is_float($candidate) { "float" }
    ELSE { "str" };
  RETURN {
    type_version: IF $type != NONE { $type.version } ELSE { NONE },
    value_kind: $kind,
    value_str: IF $kind = "str" { $candidate } ELSE { NONE },
    value_float: IF $type_ref = "float"
        OR string::matches(<string>$type_ref, /^range<-?[0-9]+(\.[0-9]+)?,-?[0-9]+(\.[0-9]+)?>$/)
      { <float>$candidate } ELSE { NONE },
    value_bool: IF $kind = "bool" AND type::is_bool($candidate) { $candidate } ELSE { NONE },
    value_time: IF type::is_datetime($candidate) { $candidate } ELSE { NONE },
    value_ref: IF type::is_record($candidate) { <record>$candidate } ELSE { NONE },
    variant_case: IF $kind = "variant" { $candidate.case } ELSE { NONE }
  };
};

-- Internal single-tag writer. `has_value` distinguishes an explicit null from
-- an omitted value, which is required for option<T> and nullable defaults.
DEFINE FUNCTION OVERWRITE fn::tag::write($ctx: object, $entity: record, $key: string, $input: any, $has_value: bool) -> object {
  LET $def = fn::tag::definition($key);
  IF $def = NONE OR $def.active != true {
    RETURN { ok: false, status: 404, code: "tag_not_found", message: "Active tag definition was not found", details: { key: $key } };
  };
  LET $table = string::split(<string>$entity, ":")[0];
  IF "*" NOT IN $def.applies_to AND $table NOT IN $def.applies_to {
    RETURN { ok: false, status: 400, code: "tag_target_mismatch", message: "Tag definition does not apply to this entity table", details: { table: $table, applies_to: $def.applies_to } };
  };
  IF !fn::tag::can_manage($ctx, $entity) {
    RETURN { ok: false, status: 403, code: "forbidden", message: "You cannot modify tags in this entity scope", details: {} };
  };
  -- Existing values remain readable and removable, but an ordinary create or
  -- update may not produce a new value against a deprecated type. Only the
  -- lifecycle migration API may rewrite such a relation to an active target.
  IF fn::tag::expr_deprecated($def.type_ref, 0) {
    RETURN { ok: false, status: 409, code: "tag_type_deprecated", message: "The tag type is deprecated; migrate the tag definition before writing new values", details: { key: $key, type_ref: $def.type_ref } };
  };
  IF !$has_value AND $def.has_default != true {
    RETURN { ok: false, status: 400, code: "tag_value_required", message: "A value is required because this tag has no default", details: { key: $key } };
  };
  LET $base = IF $has_value THEN $input ELSE $def.default_value END;
  LET $existing = array::first(SELECT * FROM entity_tag WHERE in = $entity AND out = $def.id LIMIT 1);
  IF $def.merge_strategy IN ["union", "append"] AND !type::is_array($base) {
    RETURN { ok: false, status: 400, code: "invalid_merge_value", message: "union/append merge requires an array value", details: {} };
  };
  LET $candidate = IF $existing != NONE AND $def.merge_strategy = "union" {
    IF type::is_array($existing.value) THEN array::distinct(array::concat($existing.value, $base)) ELSE $base END
  } ELSE IF $existing != NONE AND $def.merge_strategy = "append" {
    IF type::is_array($existing.value) THEN array::concat($existing.value, $base) ELSE $base END
  } ELSE {
    $base
  };
  LET $check = fn::tag::validate($def.type_ref, $candidate, 0);
  IF !$check.ok {
    RETURN { ok: false, status: 400, code: "tag_type_mismatch", message: "Tag value does not match its registered schema", details: $check };
  };

  LET $projection = fn::tag::projection($def.type_ref, $candidate);
  LET $type_version = $projection.type_version;
  LET $status = IF $existing = NONE { 201 } ELSE { 200 };
  LET $definition_id = $def.id;

  IF $existing = NONE {
    RELATE $entity->entity_tag->$definition_id SET
      key = $def.key,
      type_ref = $def.type_ref,
      type_version = $type_version,
      value = $candidate,
      value_kind = $projection.value_kind,
      value_str = $projection.value_str,
      value_float = $projection.value_float,
      value_bool = $projection.value_bool,
      value_time = $projection.value_time,
      value_ref = $projection.value_ref,
      variant_case = $projection.variant_case,
      created_by = $ctx.user_id,
      updated_by = $ctx.user_id;
  } ELSE {
    UPDATE $existing.id SET
      type_ref = $def.type_ref,
      type_version = $type_version,
      value = $candidate,
      value_kind = $projection.value_kind,
      value_str = $projection.value_str,
      value_float = $projection.value_float,
      value_bool = $projection.value_bool,
      value_time = $projection.value_time,
      value_ref = $projection.value_ref,
      variant_case = $projection.variant_case,
      updated_at = time::now(),
      updated_by = $ctx.user_id;
  };
  LET $saved = array::first(SELECT * FROM entity_tag WHERE in = $entity AND out = $def.id LIMIT 1);
  RETURN { ok: true, status: $status, tag: $saved };
};

DEFINE FUNCTION OVERWRITE fn::tag::matches($tag: object, $op: string, $expected: any, $case: string) -> bool {
  IF $case != "" AND $tag.variant_case != $case {
    RETURN false;
  };
  IF $op = "exists" {
    RETURN true;
  };
  IF $op = "eq" {
    RETURN $tag.value = $expected;
  };
  IF $op = "contains" {
    IF type::is_array($tag.value) {
      RETURN $expected IN $tag.value;
    };
    IF type::is_string($tag.value) AND type::is_string($expected) {
      RETURN string::contains($tag.value, $expected);
    };
    RETURN false;
  };
  IF $op = "gt" { RETURN $tag.value > $expected; };
  IF $op = "gte" { RETURN $tag.value >= $expected; };
  IF $op = "lt" { RETURN $tag.value < $expected; };
  IF $op = "lte" { RETURN $tag.value <= $expected; };
  RETURN false;
};
