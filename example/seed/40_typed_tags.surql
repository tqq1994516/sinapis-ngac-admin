-- example/seed/40_typed_tags.surql
-- Typed tag registry and realistic values for the Nova / Acme / Globex sample.
-- No result type. Primitive expressions are only str / float / bool.

-- ---------------------------------------------------------------------------
-- Immutable named composite types (version 1)
-- ---------------------------------------------------------------------------
CREATE ONLY tag_type:core_deployment_1 SET
  namespace = "core", name = "deployment", version = 1,
  ref = "core:deployment@1", kind = "record",
  definition = {
    fields: [
      { name: "environment", type: "str", required: true },
      { name: "replicas", type: "float", required: true },
      { name: "owner", type: "str", required: false }
    ]
  };

CREATE ONLY tag_type:core_release_1 SET
  namespace = "core", name = "release", version = 1,
  ref = "core:release@1", kind = "variant",
  definition = {
    cases: [
      { name: "stable", payload: "str" },
      { name: "beta", payload: tag_type:core_deployment_1 },
      { name: "retired" }
    ]
  };

CREATE ONLY tag_type:core_region_1 SET
  namespace = "core", name = "region", version = 1,
  ref = "core:region@1", kind = "enum",
  definition = { cases: ["nanjing", "shanghai", "beijing"] };

-- Flags retain stable bit assignments in the schema, while values use unique
-- stable names rather than exposing int as another primitive tag type.
CREATE ONLY tag_type:core_capabilities_1 SET
  namespace = "core", name = "capabilities", version = 1,
  ref = "core:capabilities@1", kind = "flags",
  definition = { flags: [
    { name: "read", bit: 1 },
    { name: "write", bit: 2 },
    { name: "execute", bit: 4 }
  ] };

CREATE ONLY tag_type:core_external_id_1 SET
  namespace = "core", name = "external_id", version = 1,
  ref = "core:external_id@1", kind = "union",
  definition = { cases: ["str", "float"] };

CREATE ONLY tag_type:core_endpoints_1 SET
  namespace = "core", name = "endpoints", version = 1,
  ref = "core:endpoints@1", kind = "list",
  definition = { items: "str" };

CREATE ONLY tag_type:core_nickname_1 SET
  namespace = "core", name = "nickname", version = 1,
  ref = "core:nickname@1", kind = "option",
  definition = { items: "str" };

CREATE ONLY tag_type:core_health_endpoint_1 SET
  namespace = "core", name = "health_endpoint", version = 1,
  ref = "core:health_endpoint@1", kind = "tuple",
  definition = { items: ["str", "float"] };

CREATE ONLY tag_type:core_thresholds_1 SET
  namespace = "core", name = "thresholds", version = 1,
  ref = "core:thresholds@1", kind = "map",
  definition = { keys: "str", values: "float" };

CREATE ONLY tag_type:core_resource_alias_1 SET
  namespace = "core", name = "resource_alias", version = 1,
  ref = "core:resource_alias@1", kind = "alias",
  definition = { type: "str" };

-- ---------------------------------------------------------------------------
-- Global attribute definitions. Registration APIs use the same model.
-- ---------------------------------------------------------------------------
CREATE ONLY tag_def:deployment SET
  key = "deployment", description = "Deployment record",
  type_ref = tag_type:core_deployment_1, applies_to = ["resource"], merge_strategy = "replace";
CREATE ONLY tag_def:release SET
  key = "release", description = "Adjacent-tagged release state",
  type_ref = tag_type:core_release_1, applies_to = ["resource"], merge_strategy = "replace";
CREATE ONLY tag_def:region SET
  key = "region", description = "Primary region",
  type_ref = tag_type:core_region_1, applies_to = ["resource", "node", "app_user", "tenant", "group"];
CREATE ONLY tag_def:capabilities SET
  key = "capabilities", description = "Stable capability flags",
  type_ref = tag_type:core_capabilities_1, applies_to = ["node", "app_user"], merge_strategy = "union";
CREATE ONLY tag_def:external_id SET
  key = "external_id", description = "String or numeric external identifier",
  type_ref = tag_type:core_external_id_1, applies_to = ["resource", "node"];
CREATE ONLY tag_def:endpoints SET
  key = "endpoints", description = "Related endpoint list",
  type_ref = tag_type:core_endpoints_1, applies_to = ["resource"], merge_strategy = "append";
CREATE ONLY tag_def:nickname SET
  key = "nickname", description = "Optional display nickname",
  type_ref = tag_type:core_nickname_1, applies_to = ["node", "app_user"];
CREATE ONLY tag_def:health_endpoint SET
  key = "health_endpoint", description = "Path and expected status tuple",
  type_ref = tag_type:core_health_endpoint_1, applies_to = ["resource"];
CREATE ONLY tag_def:thresholds SET
  key = "thresholds", description = "Named numeric thresholds",
  type_ref = tag_type:core_thresholds_1, applies_to = ["resource"];
CREATE ONLY tag_def:resource_alias SET
  key = "resource_alias", description = "Alias to the str primitive",
  type_ref = tag_type:core_resource_alias_1, applies_to = ["resource"];

-- The only primitive type expressions accepted by the registry and validator.
CREATE ONLY tag_def:environment SET
  key = "environment", description = "Deployment environment",
  type_ref = "str", applies_to = ["*"], required = true,
  default_value = "dev", has_default = true;
CREATE ONLY tag_def:weight SET
  key = "weight", description = "Numeric resource weight",
  type_ref = "float", applies_to = ["resource", "node"],
  default_value = 1.0f, has_default = true;
CREATE ONLY tag_def:active_flag SET
  key = "active_flag", description = "Boolean activation marker",
  type_ref = "bool", applies_to = ["resource", "node"];

CREATE ONLY tag_interface:core_managed_resource_1 SET
  namespace = "core", name = "managed_resource", version = 1,
  ref = "core:managed_resource@1", applies_to = ["resource"],
  requires = [
    { key: "environment", required: true, has_default: true, default_value: "prod" },
    { key: "region", required: true, has_default: false, default_value: NONE },
    { key: "deployment", required: false, has_default: false, default_value: NONE }
  ];

-- ---------------------------------------------------------------------------
-- Values are written through the production validator/writer. The synthetic
-- platform context is seed-only; runtime requests always use fn::mw::auth ctx.
-- ---------------------------------------------------------------------------
LET $tag_ctx = { platform_admin: true, user_id: app_user:superadmin };

fn::tag::write($tag_ctx, resource:res_acme_handbook, "environment", "prod", true);
fn::tag::write($tag_ctx, resource:res_acme_handbook, "region", "nanjing", true);
fn::tag::write($tag_ctx, resource:res_acme_handbook, "deployment", {
  environment: "prod", replicas: 3.0f, owner: "data-platform"
}, true);
fn::tag::write($tag_ctx, resource:res_acme_handbook, "release", {
  case: "stable", value: "2026.12"
}, true);
fn::tag::write($tag_ctx, resource:res_acme_handbook, "external_id", "handbook", true);
fn::tag::write($tag_ctx, resource:res_acme_handbook, "endpoints", ["https://docs.acme.example"], true);
fn::tag::write($tag_ctx, resource:res_acme_handbook, "health_endpoint", ["/health", 200.0f], true);
fn::tag::write($tag_ctx, resource:res_acme_handbook, "thresholds", {
  latency_ms: 200.0f, error_rate: 0.05f
}, true);
fn::tag::write($tag_ctx, resource:res_acme_handbook, "weight", 1.0f, true);
fn::tag::write($tag_ctx, resource:res_acme_handbook, "active_flag", true, true);
fn::tag::write($tag_ctx, resource:res_acme_handbook, "resource_alias", "product-handbook", true);

fn::tag::write($tag_ctx, resource:res_globex_runbook, "environment", "prod", true);
fn::tag::write($tag_ctx, resource:res_globex_runbook, "region", "shanghai", true);
fn::tag::write($tag_ctx, resource:res_nova_shared, "environment", "prod", true);
fn::tag::write($tag_ctx, resource:res_acme_salary, "region", "nanjing", true);
fn::tag::write($tag_ctx, node:u_alice, "capabilities", ["read", "write"], true);
fn::tag::write($tag_ctx, node:u_alice, "nickname", "alice", true);

RELATE resource:res_acme_handbook->entity_interface->tag_interface:core_managed_resource_1
  SET created_by = app_user:superadmin;
