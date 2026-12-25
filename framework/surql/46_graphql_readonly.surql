-- framework/surql/46_graphql_readonly.surql
-- Read-only GraphQL surface.
--
-- Why views instead of functions:
--   SurrealDB 4.0.0 accepts DEFINE CONFIG GRAPHQL ... FUNCTIONS INCLUDE fn::x but never
--   projects functions into the generated schema (a function-only config fails with
--   "Object Query must define one or more fields"). Tables are projected, and a table
--   defined with AS SELECT is read-only: it gets query / aggregate / cursor fields and no
--   create, update or delete mutations.
--
-- Security model:
--   Base tables stay PERMISSIONS NONE and are never exposed. Only the gql_* views enter the
--   GraphQL schema, and each view carries a row-level PERMISSIONS FOR select rule built on
--   the same helpers the DEFINE API handlers use. Those helpers are DEFINEd functions, so
--   they keep their own execution context and can still walk node / assign / assoc /
--   prohibit / govern while the policy tables stay closed to the client.
--
--   GraphQL has no middleware, so the caller context is rebuilt from $auth and its user:
--   fn::gql::ctx() trusts no header (there is no X-Tenant override here) and refuses
--   disabled accounts, missing NGAC nodes and suspended tenants.
--
-- Runtime requirement:
--   Serving /graphql to RECORD users needs the record group to be allowed to run queries.
--   With `--deny-arbitrary-query record,guest` the route answers 403 "The HTTP route
--   'graphql' is forbidden". Keep that flag for the hardened preset and enable GraphQL only
--   for the read-only preset described in docs/framework.md.

-- ---------------------------------------------------------------------------
-- Caller context derived only from the native RECORD access identity
-- ---------------------------------------------------------------------------
DEFINE FUNCTION OVERWRITE fn::gql::principal() -> option<object> {
  IF $auth = NONE OR $auth = NULL {
    RETURN NONE;
  };
  LET $login_session = SELECT * FROM ONLY $auth;
  IF $login_session = NONE OR $login_session = NULL
      OR $login_session.login_state != "online"
      OR $login_session.expires_at <= time::now() {
    RETURN NONE;
  };
  LET $user = SELECT * FROM ONLY $login_session.user;
  IF $user = NONE OR $user = NULL OR $user.active != true {
    RETURN NONE;
  };
  IF $user.node = NONE OR $user.node = NULL {
    RETURN NONE;
  };
  LET $tenant = IF $user.tenant != NONE { SELECT * FROM ONLY $user.tenant } ELSE { NONE };
  IF $tenant != NONE AND $tenant != NULL AND $tenant.status != "active" {
    RETURN NONE;
  };
  LET $group = IF $tenant != NONE AND $tenant != NULL AND $tenant.group != NONE {
    $tenant.group
  } ELSE {
    $user.group
  };
  LET $resolved = fn::auth::read_ngac($login_session);
  RETURN {
    user_id: $user.id,
    username: $user.username,
    user_node: $user.node,
    home_tenant: $user.tenant,
    tenant_id: IF $tenant != NONE AND $tenant != NULL { $tenant.id } ELSE { NONE },
    group_id: $group,
    user_closure: $resolved.closure,
    authz_at: $resolved.at
  };
};

DEFINE FUNCTION OVERWRITE fn::gql::ctx() -> option<object> {
  LET $principal = fn::gql::principal();
  IF $principal = NONE {
    RETURN NONE;
  };
  RETURN $principal + {
    platform_admin: node:ua_platform_superadmin IN $principal.user_closure
  };
};

-- ---------------------------------------------------------------------------
-- Value normalizers. View columns are projected as strings for GraphQL, so the
-- predicates accept either the record or its string form.
-- ---------------------------------------------------------------------------
DEFINE FUNCTION OVERWRITE fn::gql::as_record($value: any) -> option<record> {
  IF $value = NONE OR $value = NULL {
    RETURN NONE;
  };
  IF type::is_record($value) {
    RETURN $value;
  };
  IF !type::is_string($value) {
    RETURN NONE;
  };
  LET $text = string::trim($value);
  IF $text = "" OR string::contains($text, ":") = false {
    RETURN NONE;
  };
  RETURN type::record($text);
};

-- A view row id is "<view_table>:<source_key>"; the policy node keeps the same key.
DEFINE FUNCTION OVERWRITE fn::gql::node_from_view($view_id: any) -> option<record> {
  IF $view_id = NONE OR $view_id = NULL {
    RETURN NONE;
  };
  LET $key = record::id($view_id);
  IF $key = NONE OR $key = NULL OR string::len(<string>$key) = 0 {
    RETURN NONE;
  };
  RETURN type::record("node", <string>$key);
};

-- ---------------------------------------------------------------------------
-- Row-level read predicates. Each one delegates to the existing Custom API decision
-- helper, so GraphQL and DEFINE API cannot drift into two different answers.
-- ---------------------------------------------------------------------------
DEFINE FUNCTION OVERWRITE fn::gql::can_read_resource($object_node: any) -> bool {
  -- Resource reads need only the authenticated user node. Avoid computing the
  -- platform-admin closure for every row when that flag is never consulted.
  LET $principal = fn::gql::principal();
  IF $principal = NONE {
    RETURN false;
  };
  LET $node = fn::gql::as_record($object_node);
  IF $node = NONE {
    RETURN false;
  };
  RETURN fn::resource::can_read_ctx($principal, $node);
};

DEFINE FUNCTION OVERWRITE fn::gql::can_read_node($view_id: any) -> bool {
  LET $ctx = fn::gql::ctx();
  IF $ctx = NONE {
    RETURN false;
  };
  LET $node_id = fn::gql::node_from_view($view_id);
  IF $node_id = NONE {
    RETURN false;
  };
  IF $node_id = $ctx.user_node {
    RETURN true;
  };
  LET $node = SELECT * FROM ONLY $node_id;
  IF $node = NONE OR $node = NULL {
    RETURN false;
  };
  RETURN fn::authz::can_read_policy_node($ctx, $node);
};

DEFINE FUNCTION OVERWRITE fn::gql::can_read_entity($entity: any) -> bool {
  LET $ctx = fn::gql::ctx();
  IF $ctx = NONE {
    RETURN false;
  };
  LET $record = fn::gql::as_record($entity);
  IF $record = NONE {
    RETURN false;
  };
  RETURN fn::tag::can_read($ctx, $record);
};

-- ---------------------------------------------------------------------------
-- Read-only views. Record references and timestamps are projected as strings so the
-- generated GraphQL types stay scalar.
-- ---------------------------------------------------------------------------
DEFINE TABLE OVERWRITE gql_resource AS
  SELECT
    id,
    title,
    kind,
    IF tenant = NONE THEN NONE ELSE type::string(tenant) END AS tenant,
    IF group = NONE THEN NONE ELSE type::string(group) END AS group,
    IF owner = NONE THEN NONE ELSE type::string(owner) END AS owner,
    IF node = NONE THEN NONE ELSE type::string(node) END AS node,
    IF created_at = NONE THEN NONE ELSE type::string(created_at) END AS created_at,
    IF updated_at = NONE THEN NONE ELSE type::string(updated_at) END AS updated_at
  FROM resource
  PERMISSIONS FOR select WHERE fn::gql::can_read_resource($this.node);

DEFINE FIELD OVERWRITE id ON gql_resource TYPE string;
DEFINE FIELD OVERWRITE title ON gql_resource TYPE string;
DEFINE FIELD OVERWRITE kind ON gql_resource TYPE string;
DEFINE FIELD OVERWRITE tenant ON gql_resource TYPE option<string>;
DEFINE FIELD OVERWRITE group ON gql_resource TYPE option<string>;
DEFINE FIELD OVERWRITE owner ON gql_resource TYPE option<string>;
DEFINE FIELD OVERWRITE node ON gql_resource TYPE option<string>;
DEFINE FIELD OVERWRITE created_at ON gql_resource TYPE option<string>;
DEFINE FIELD OVERWRITE updated_at ON gql_resource TYPE option<string>;

DEFINE TABLE OVERWRITE gql_node AS
  SELECT
    id,
    kind,
    name,
    IF tenant = NONE THEN NONE ELSE type::string(tenant) END AS tenant,
    IF group = NONE THEN NONE ELSE type::string(group) END AS group,
    sensitive,
    IF created_at = NONE THEN NONE ELSE type::string(created_at) END AS created_at
  FROM node
  PERMISSIONS FOR select WHERE fn::gql::can_read_node($this.id);

DEFINE FIELD OVERWRITE id ON gql_node TYPE string;
DEFINE FIELD OVERWRITE kind ON gql_node TYPE string;
DEFINE FIELD OVERWRITE name ON gql_node TYPE string;
DEFINE FIELD OVERWRITE tenant ON gql_node TYPE option<string>;
DEFINE FIELD OVERWRITE group ON gql_node TYPE option<string>;
DEFINE FIELD OVERWRITE sensitive ON gql_node TYPE bool;
DEFINE FIELD OVERWRITE created_at ON gql_node TYPE option<string>;

DEFINE TABLE OVERWRITE gql_entity_tag AS
  SELECT
    id,
    key,
    IF in = NONE THEN NONE ELSE type::string(in) END AS entity,
    value_kind,
    value_str,
    value_float,
    value_bool,
    variant_case,
    IF updated_at = NONE THEN NONE ELSE type::string(updated_at) END AS updated_at
  FROM entity_tag
  PERMISSIONS FOR select WHERE fn::gql::can_read_entity($this.entity);

DEFINE FIELD OVERWRITE id ON gql_entity_tag TYPE string;
DEFINE FIELD OVERWRITE key ON gql_entity_tag TYPE string;
DEFINE FIELD OVERWRITE entity ON gql_entity_tag TYPE option<string>;
DEFINE FIELD OVERWRITE value_kind ON gql_entity_tag TYPE string;
DEFINE FIELD OVERWRITE value_str ON gql_entity_tag TYPE option<string>;
DEFINE FIELD OVERWRITE value_float ON gql_entity_tag TYPE option<float>;
DEFINE FIELD OVERWRITE value_bool ON gql_entity_tag TYPE option<bool>;
DEFINE FIELD OVERWRITE variant_case ON gql_entity_tag TYPE option<string>;
DEFINE FIELD OVERWRITE updated_at ON gql_entity_tag TYPE option<string>;

-- ---------------------------------------------------------------------------
-- Schema exposure: only the three views, no functions.
-- Session lifecycle, NGAC administration, tag writes and audit stay on DEFINE API.
-- ---------------------------------------------------------------------------
DEFINE CONFIG OVERWRITE GRAPHQL
  TABLES INCLUDE gql_resource, gql_node, gql_entity_tag
  FUNCTIONS NONE;
