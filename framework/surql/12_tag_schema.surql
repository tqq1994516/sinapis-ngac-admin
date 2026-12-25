-- framework/surql/12_tag_schema.surql
-- Typed metadata / tag registry. Primitive values are str / float / bool plus
-- datetime and record references (e.g. record<app_user>). Named immutable type
-- definitions provide record, variant, enum, flags, union, list, option, tuple,
-- map and alias semantics. There is no result type and no runtime
-- resource/stream/future/function type.

-- Named types (SurrealDB 4.0 `DEFINE TYPE`) give the stored value column and the
-- kind vocabulary engine-level validation, so junk that is not a tag scalar can
-- never reach the registry validator.
DEFINE TYPE IF NOT EXISTS tag_kind AS
  "str" | "float" | "bool" | "datetime" | "ref" | "range"
  | "array" | "object" | "variant" | "list" | "map" | "none";

DEFINE TYPE IF NOT EXISTS tag_value AS
  string | float | bool | datetime | record
  | array<string | float | bool | datetime | record>
  | object;

DEFINE TABLE IF NOT EXISTS tag_type SCHEMAFULL;
DEFINE FIELD IF NOT EXISTS namespace ON tag_type TYPE string;
DEFINE FIELD IF NOT EXISTS name ON tag_type TYPE string;
DEFINE FIELD IF NOT EXISTS version ON tag_type TYPE int ASSERT $value >= 1;
DEFINE FIELD IF NOT EXISTS ref ON tag_type TYPE string;
DEFINE FIELD IF NOT EXISTS kind ON tag_type TYPE string
  ASSERT $value IN ["record", "variant", "enum", "flags", "union", "list", "option", "tuple", "map", "alias"];
DEFINE FIELD IF NOT EXISTS definition ON tag_type TYPE object FLEXIBLE;
-- Types are immutable but not disposable. Deprecation only closes new writes;
-- the row and any native DEFINE TYPE remain available for old values/history.
DEFINE FIELD IF NOT EXISTS status ON tag_type TYPE "active" | "deprecated" DEFAULT "active";
DEFINE FIELD IF NOT EXISTS deprecated_at ON tag_type TYPE option<datetime> DEFAULT NONE;
DEFINE FIELD IF NOT EXISTS deprecated_by ON tag_type TYPE option<record<app_user>> DEFAULT NONE;
DEFINE FIELD IF NOT EXISTS deprecation_note ON tag_type TYPE string DEFAULT "";
DEFINE FIELD IF NOT EXISTS replaced_by ON tag_type TYPE option<record<tag_type>> DEFAULT NONE;
DEFINE FIELD IF NOT EXISTS created_at ON tag_type TYPE datetime DEFAULT time::now();
DEFINE FIELD IF NOT EXISTS created_by ON tag_type TYPE option<record<app_user>> DEFAULT NONE;
DEFINE INDEX IF NOT EXISTS tag_type_ref_unique ON tag_type FIELDS ref UNIQUE;
DEFINE INDEX IF NOT EXISTS tag_type_version_unique ON tag_type FIELDS namespace, name, version UNIQUE;

DEFINE TABLE IF NOT EXISTS tag_def SCHEMAFULL;
DEFINE FIELD IF NOT EXISTS key ON tag_def TYPE string;
DEFINE FIELD IF NOT EXISTS description ON tag_def TYPE string DEFAULT "";
-- A primitive name (str/float/bool) or a record<tag_type>. Kept as `any` because
-- SurrealDB field types cannot express that record-or-literal union succinctly.
DEFINE FIELD IF NOT EXISTS type_ref ON tag_def TYPE any;
DEFINE FIELD IF NOT EXISTS applies_to ON tag_def TYPE array<string>
  ASSERT array::len($value) > 0 AND array::all($value, |$v| $v IN ["*", "resource", "node", "app_user", "tenant", "group"]);
DEFINE FIELD IF NOT EXISTS required ON tag_def TYPE bool DEFAULT false;
DEFINE FIELD IF NOT EXISTS default_value ON tag_def TYPE any DEFAULT NONE;
DEFINE FIELD IF NOT EXISTS has_default ON tag_def TYPE bool DEFAULT false;
DEFINE FIELD IF NOT EXISTS merge_strategy ON tag_def TYPE string DEFAULT "replace"
  ASSERT $value IN ["replace", "union", "append"];
DEFINE FIELD IF NOT EXISTS active ON tag_def TYPE bool DEFAULT true;
DEFINE FIELD IF NOT EXISTS created_at ON tag_def TYPE datetime DEFAULT time::now();
DEFINE FIELD IF NOT EXISTS created_by ON tag_def TYPE option<record<app_user>> DEFAULT NONE;
DEFINE INDEX IF NOT EXISTS tag_def_key_unique ON tag_def FIELDS key UNIQUE;

DEFINE TABLE IF NOT EXISTS tag_interface SCHEMAFULL;
DEFINE FIELD IF NOT EXISTS namespace ON tag_interface TYPE string;
DEFINE FIELD IF NOT EXISTS name ON tag_interface TYPE string;
DEFINE FIELD IF NOT EXISTS version ON tag_interface TYPE int ASSERT $value >= 1;
DEFINE FIELD IF NOT EXISTS ref ON tag_interface TYPE string;
DEFINE FIELD IF NOT EXISTS applies_to ON tag_interface TYPE array<string>
  ASSERT array::len($value) > 0 AND array::all($value, |$v| $v IN ["resource", "node", "app_user", "tenant", "group"]);
DEFINE FIELD IF NOT EXISTS requires ON tag_interface TYPE array<any>;
DEFINE FIELD IF NOT EXISTS created_at ON tag_interface TYPE datetime DEFAULT time::now();
DEFINE FIELD IF NOT EXISTS created_by ON tag_interface TYPE option<record<app_user>> DEFAULT NONE;
DEFINE INDEX IF NOT EXISTS tag_interface_ref_unique ON tag_interface FIELDS ref UNIQUE;
DEFINE INDEX IF NOT EXISTS tag_interface_version_unique ON tag_interface FIELDS namespace, name, version UNIQUE;

-- Generic entity -> tag definition edge. OUT is constrained to the registry;
-- IN is resolved and authorized by fn::tag::entity / fn::tag::can_* helpers.
DEFINE TABLE IF NOT EXISTS entity_tag TYPE RELATION OUT tag_def ENFORCED SCHEMAFULL CHANGEFEED 90d INCLUDE ORIGINAL;
DEFINE FIELD IF NOT EXISTS key ON entity_tag TYPE string;
DEFINE FIELD IF NOT EXISTS type_ref ON entity_tag TYPE any;
DEFINE FIELD IF NOT EXISTS type_version ON entity_tag TYPE option<int> DEFAULT NONE;
-- `| null` is explicit: option<T> accepts NONE but not a written NULL, and the
-- tag API distinguishes an omitted value from an explicit null for option<T>.
DEFINE FIELD OVERWRITE value ON entity_tag TYPE option<tag_value> | null DEFAULT NONE;
DEFINE FIELD OVERWRITE value_kind ON entity_tag TYPE tag_kind;
DEFINE FIELD IF NOT EXISTS value_str ON entity_tag TYPE option<string> DEFAULT NONE;
DEFINE FIELD IF NOT EXISTS value_float ON entity_tag TYPE option<float> DEFAULT NONE;
DEFINE FIELD IF NOT EXISTS value_bool ON entity_tag TYPE option<bool> DEFAULT NONE;
DEFINE FIELD IF NOT EXISTS value_time ON entity_tag TYPE option<datetime> DEFAULT NONE;
DEFINE FIELD IF NOT EXISTS value_ref ON entity_tag TYPE option<record> DEFAULT NONE;
DEFINE FIELD IF NOT EXISTS variant_case ON entity_tag TYPE option<string> DEFAULT NONE;
DEFINE FIELD IF NOT EXISTS created_at ON entity_tag TYPE datetime DEFAULT time::now();
DEFINE FIELD IF NOT EXISTS updated_at ON entity_tag TYPE option<datetime> DEFAULT NONE;
DEFINE FIELD IF NOT EXISTS created_by ON entity_tag TYPE option<record<app_user>> DEFAULT NONE;
DEFINE FIELD IF NOT EXISTS updated_by ON entity_tag TYPE option<record<app_user>> DEFAULT NONE;
DEFINE INDEX IF NOT EXISTS entity_tag_unique ON entity_tag FIELDS in, out UNIQUE;
DEFINE INDEX IF NOT EXISTS entity_tag_key ON entity_tag FIELDS key;
DEFINE INDEX IF NOT EXISTS entity_tag_value_str ON entity_tag FIELDS key, value_str;
DEFINE INDEX IF NOT EXISTS entity_tag_value_float ON entity_tag FIELDS key, value_float;
DEFINE INDEX IF NOT EXISTS entity_tag_value_bool ON entity_tag FIELDS key, value_bool;
DEFINE INDEX IF NOT EXISTS entity_tag_value_time ON entity_tag FIELDS key, value_time;
DEFINE INDEX IF NOT EXISTS entity_tag_value_ref ON entity_tag FIELDS key, value_ref;
DEFINE INDEX IF NOT EXISTS entity_tag_variant_case ON entity_tag FIELDS key, variant_case;
-- A migrated relation keeps its identity and original created_at. These fields
-- link it to the lifecycle audit without discarding the pre-migration value.
DEFINE FIELD IF NOT EXISTS migrated_from ON entity_tag TYPE option<record<tag_type>> DEFAULT NONE;
DEFINE FIELD IF NOT EXISTS migrated_at ON entity_tag TYPE option<datetime> DEFAULT NONE;
DEFINE FIELD IF NOT EXISTS migrated_by ON entity_tag TYPE option<record<app_user>> DEFAULT NONE;
DEFINE FIELD IF NOT EXISTS migration ON entity_tag TYPE option<record<tag_type_migration>> DEFAULT NONE;

-- All-or-nothing lifecycle migration receipt. dry_run plans are returned by the
-- API but are not persisted; an executed migration gets one stable record id.
DEFINE TABLE IF NOT EXISTS tag_type_migration SCHEMAFULL CHANGEFEED 90d INCLUDE ORIGINAL;
DEFINE FIELD IF NOT EXISTS source ON tag_type_migration TYPE record<tag_type>;
DEFINE FIELD IF NOT EXISTS target ON tag_type_migration TYPE record<tag_type>;
DEFINE FIELD IF NOT EXISTS status ON tag_type_migration TYPE "completed" | "failed";
DEFINE FIELD IF NOT EXISTS definitions ON tag_type_migration TYPE int DEFAULT 0;
DEFINE FIELD IF NOT EXISTS values ON tag_type_migration TYPE int DEFAULT 0;
DEFINE FIELD IF NOT EXISTS interfaces ON tag_type_migration TYPE int DEFAULT 0;
DEFINE FIELD IF NOT EXISTS value_map ON tag_type_migration TYPE object FLEXIBLE DEFAULT {};
DEFINE FIELD IF NOT EXISTS errors ON tag_type_migration TYPE array<any> DEFAULT [];
DEFINE FIELD IF NOT EXISTS created_at ON tag_type_migration TYPE datetime DEFAULT time::now();
DEFINE FIELD IF NOT EXISTS completed_at ON tag_type_migration TYPE option<datetime> DEFAULT NONE;
DEFINE FIELD IF NOT EXISTS created_by ON tag_type_migration TYPE option<record<app_user>> DEFAULT NONE;
DEFINE INDEX IF NOT EXISTS tag_type_migration_source ON tag_type_migration FIELDS source, created_at;

DEFINE TABLE IF NOT EXISTS entity_interface TYPE RELATION OUT tag_interface ENFORCED SCHEMAFULL;
DEFINE FIELD IF NOT EXISTS created_at ON entity_interface TYPE datetime DEFAULT time::now();
DEFINE FIELD IF NOT EXISTS created_by ON entity_interface TYPE option<record<app_user>> DEFAULT NONE;
DEFINE INDEX IF NOT EXISTS entity_interface_unique ON entity_interface FIELDS in, out UNIQUE;
