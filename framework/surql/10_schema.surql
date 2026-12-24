-- framework/surql/10_schema.surql
-- Core schema: platform/tenant metadata, unified NGAC policy graph, business resources,
-- application users and opaque auth sessions.
-- Target: SurrealDB 4.0.0 (namespace `ngac`, database `main`).
-- All tables default to PERMISSIONS NONE. Clients never query tables directly; access
-- goes through DEFINE API handlers (definer's rights) after explicit auth + NGAC checks.

-- ---------------------------------------------------------------------------
-- Organization scope
-- ---------------------------------------------------------------------------
DEFINE TABLE IF NOT EXISTS group SCHEMAFULL;
DEFINE FIELD IF NOT EXISTS name ON group TYPE string;
DEFINE FIELD IF NOT EXISTS created_at ON group TYPE datetime DEFAULT time::now();

DEFINE TABLE IF NOT EXISTS tenant SCHEMAFULL;
DEFINE FIELD IF NOT EXISTS name ON tenant TYPE string;
DEFINE FIELD IF NOT EXISTS status ON tenant TYPE string DEFAULT "active"
  ASSERT $value IN ["active", "suspended"];
DEFINE FIELD IF NOT EXISTS group ON tenant TYPE option<record<group>>;
DEFINE FIELD IF NOT EXISTS created_at ON tenant TYPE datetime DEFAULT time::now();
DEFINE INDEX IF NOT EXISTS tenant_group ON tenant FIELDS group;

-- ---------------------------------------------------------------------------
-- NGAC unified node table
-- kind: user | ua | oa | object | pc
-- ---------------------------------------------------------------------------
DEFINE TABLE IF NOT EXISTS node SCHEMAFULL;
DEFINE FIELD IF NOT EXISTS kind ON node TYPE string
  ASSERT $value IN ["user", "ua", "oa", "object", "pc"];
DEFINE FIELD IF NOT EXISTS name ON node TYPE string;
DEFINE FIELD IF NOT EXISTS tenant ON node TYPE option<record<tenant>>;
DEFINE FIELD IF NOT EXISTS group ON node TYPE option<record<group>>;
DEFINE FIELD IF NOT EXISTS sensitive ON node TYPE bool DEFAULT false;
DEFINE FIELD IF NOT EXISTS resource ON node TYPE option<record>;
DEFINE FIELD IF NOT EXISTS attrs ON node TYPE object FLEXIBLE DEFAULT {};
DEFINE FIELD IF NOT EXISTS created_at ON node TYPE datetime DEFAULT time::now();
DEFINE FIELD IF NOT EXISTS updated_at ON node TYPE option<datetime>;
DEFINE INDEX IF NOT EXISTS node_kind ON node FIELDS kind;
DEFINE INDEX IF NOT EXISTS node_tenant ON node FIELDS tenant;
DEFINE INDEX IF NOT EXISTS node_group ON node FIELDS group;
DEFINE INDEX IF NOT EXISTS node_resource ON node FIELDS resource;

-- ---------------------------------------------------------------------------
-- Business resource protected by an NGAC object node
-- ---------------------------------------------------------------------------
DEFINE TABLE IF NOT EXISTS resource SCHEMAFULL;
DEFINE FIELD IF NOT EXISTS title ON resource TYPE string;
DEFINE FIELD IF NOT EXISTS content ON resource TYPE string DEFAULT "";
DEFINE FIELD IF NOT EXISTS kind ON resource TYPE string DEFAULT "document";
DEFINE FIELD IF NOT EXISTS tenant ON resource TYPE option<record<tenant>>;
DEFINE FIELD IF NOT EXISTS group ON resource TYPE option<record<group>>;
DEFINE FIELD IF NOT EXISTS oa ON resource TYPE record<node>;
DEFINE FIELD IF NOT EXISTS node ON resource TYPE record<node>;
DEFINE FIELD IF NOT EXISTS owner ON resource TYPE option<record<app_user>>;
DEFINE FIELD IF NOT EXISTS created_at ON resource TYPE datetime DEFAULT time::now();
DEFINE FIELD IF NOT EXISTS updated_at ON resource TYPE datetime DEFAULT time::now();
DEFINE INDEX IF NOT EXISTS resource_tenant ON resource FIELDS tenant;
DEFINE INDEX IF NOT EXISTS resource_group ON resource FIELDS group;
DEFINE INDEX IF NOT EXISTS resource_node ON resource FIELDS node UNIQUE;
DEFINE INDEX IF NOT EXISTS resource_oa ON resource FIELDS oa;

-- ---------------------------------------------------------------------------
-- Application user shared by native RECORD access and the legacy custom API login.
-- ---------------------------------------------------------------------------
DEFINE TABLE IF NOT EXISTS app_user SCHEMAFULL;
DEFINE FIELD IF NOT EXISTS username ON app_user TYPE string
  ASSERT string::len($value) >= 3;
DEFINE FIELD IF NOT EXISTS name ON app_user TYPE string DEFAULT "";
DEFINE FIELD IF NOT EXISTS password_hash ON app_user TYPE string;
DEFINE FIELD IF NOT EXISTS active ON app_user TYPE bool DEFAULT true;
DEFINE FIELD IF NOT EXISTS tenant ON app_user TYPE option<record<tenant>>;
DEFINE FIELD IF NOT EXISTS group ON app_user TYPE option<record<group>>;
DEFINE FIELD IF NOT EXISTS node ON app_user TYPE option<record<node>>;
DEFINE FIELD IF NOT EXISTS created_at ON app_user TYPE datetime DEFAULT time::now();
DEFINE INDEX IF NOT EXISTS app_user_username ON app_user FIELDS username UNIQUE;
DEFINE INDEX IF NOT EXISTS app_user_tenant ON app_user FIELDS tenant;
DEFINE INDEX IF NOT EXISTS app_user_node ON app_user FIELDS node;

-- ---------------------------------------------------------------------------
-- Opaque token sessions (custom access token + refresh token)
-- ---------------------------------------------------------------------------
DEFINE TABLE IF NOT EXISTS auth_session SCHEMAFULL;
DEFINE FIELD IF NOT EXISTS user ON auth_session TYPE record<app_user>;
DEFINE FIELD IF NOT EXISTS access_hash ON auth_session TYPE string;
DEFINE FIELD IF NOT EXISTS refresh_hash ON auth_session TYPE string;
DEFINE FIELD IF NOT EXISTS access_expires_at ON auth_session TYPE datetime;
DEFINE FIELD IF NOT EXISTS refresh_expires_at ON auth_session TYPE datetime;
DEFINE FIELD IF NOT EXISTS created_at ON auth_session TYPE datetime DEFAULT time::now();
DEFINE FIELD IF NOT EXISTS rotated_from ON auth_session TYPE option<record<auth_session>>;
DEFINE FIELD IF NOT EXISTS revoked_at ON auth_session TYPE option<datetime>;
DEFINE FIELD IF NOT EXISTS revoke_reason ON auth_session TYPE option<string>;
DEFINE FIELD IF NOT EXISTS ip ON auth_session TYPE option<string>;
DEFINE FIELD IF NOT EXISTS user_agent ON auth_session TYPE option<string>;
DEFINE INDEX IF NOT EXISTS auth_session_access_hash ON auth_session FIELDS access_hash UNIQUE;
DEFINE INDEX IF NOT EXISTS auth_session_refresh_hash ON auth_session FIELDS refresh_hash UNIQUE;
DEFINE INDEX IF NOT EXISTS auth_session_user ON auth_session FIELDS user;
DEFINE INDEX IF NOT EXISTS auth_session_refresh_exp ON auth_session FIELDS refresh_expires_at;

-- ---------------------------------------------------------------------------
-- NGAC relation tables
--   assign:   in(child node)  -> out(parent attribute / pc)
--   assoc:    in(ua)          -> out(oa), carries ops
--   prohibit: in(user|ua)     -> out(oa|object), carries ops; deny overrides allow
-- `until = NONE` means permanent; otherwise the edge is active only while until > now.
-- ---------------------------------------------------------------------------
DEFINE TABLE IF NOT EXISTS assign TYPE RELATION IN node OUT node ENFORCED SCHEMAFULL;
DEFINE FIELD IF NOT EXISTS until ON assign TYPE option<datetime> DEFAULT NONE;
DEFINE FIELD IF NOT EXISTS reason ON assign TYPE option<string>;
DEFINE FIELD IF NOT EXISTS created_at ON assign TYPE datetime DEFAULT time::now();
DEFINE FIELD IF NOT EXISTS created_by ON assign TYPE option<record<app_user>>;
DEFINE INDEX IF NOT EXISTS assign_in ON assign FIELDS in;
DEFINE INDEX IF NOT EXISTS assign_out ON assign FIELDS out;
DEFINE INDEX IF NOT EXISTS assign_until ON assign FIELDS until;

DEFINE TABLE IF NOT EXISTS assoc TYPE RELATION IN node OUT node ENFORCED SCHEMAFULL;
DEFINE FIELD IF NOT EXISTS ops ON assoc TYPE array<string>
  ASSERT array::len($value) > 0;
DEFINE FIELD IF NOT EXISTS until ON assoc TYPE option<datetime> DEFAULT NONE;
DEFINE FIELD IF NOT EXISTS reason ON assoc TYPE option<string>;
DEFINE FIELD IF NOT EXISTS group ON assoc TYPE option<record<group>>;
DEFINE FIELD IF NOT EXISTS created_at ON assoc TYPE datetime DEFAULT time::now();
DEFINE FIELD IF NOT EXISTS created_by ON assoc TYPE option<record<app_user>>;
DEFINE INDEX IF NOT EXISTS assoc_in ON assoc FIELDS in;
DEFINE INDEX IF NOT EXISTS assoc_out ON assoc FIELDS out;
DEFINE INDEX IF NOT EXISTS assoc_until ON assoc FIELDS until;

DEFINE TABLE IF NOT EXISTS prohibit TYPE RELATION IN node OUT node ENFORCED SCHEMAFULL;
DEFINE FIELD IF NOT EXISTS ops ON prohibit TYPE array<string>
  ASSERT array::len($value) > 0;
DEFINE FIELD IF NOT EXISTS until ON prohibit TYPE option<datetime> DEFAULT NONE;
DEFINE FIELD IF NOT EXISTS reason ON prohibit TYPE option<string>;
DEFINE FIELD IF NOT EXISTS group ON prohibit TYPE option<record<group>>;
DEFINE FIELD IF NOT EXISTS created_at ON prohibit TYPE datetime DEFAULT time::now();
DEFINE FIELD IF NOT EXISTS created_by ON prohibit TYPE option<record<app_user>>;
DEFINE INDEX IF NOT EXISTS prohibit_in ON prohibit FIELDS in;
DEFINE INDEX IF NOT EXISTS prohibit_out ON prohibit FIELDS out;
DEFINE INDEX IF NOT EXISTS prohibit_until ON prohibit FIELDS until;