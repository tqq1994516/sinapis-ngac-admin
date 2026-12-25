-- framework/surql/10_schema.surql
-- Core schema: platform/tenant metadata, unified NGAC policy graph, business resources,
-- and application users authenticated by native RECORD access.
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
-- Inline adjacency and incoming record-reference caches. High-degree nodes
-- automatically fall back to indexed adjacency keys when a bucket fills.
-- CHANGEFEED keeps a durable row-level log (with before-images) for forensics;
-- it is readable only by root/owner over /sql, never from a Custom API.
DEFINE TABLE OVERWRITE node SCHEMAFULL CHANGEFEED 90d INCLUDE ORIGINAL
  INLINE EDGES 128 INLINE REFERENCES 64;
DEFINE FIELD IF NOT EXISTS kind ON node TYPE string
  ASSERT $value IN ["user", "ua", "oa", "object", "pc"];
DEFINE FIELD IF NOT EXISTS name ON node TYPE string;
DEFINE FIELD IF NOT EXISTS tenant ON node TYPE option<record<tenant>>;
DEFINE FIELD IF NOT EXISTS group ON node TYPE option<record<group>>;
DEFINE FIELD IF NOT EXISTS sensitive ON node TYPE bool DEFAULT false;
DEFINE FIELD OVERWRITE resource ON node TYPE option<record<resource>> REFERENCE DEFAULT NONE;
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
DEFINE TABLE OVERWRITE resource SCHEMAFULL CHANGEFEED 90d INCLUDE ORIGINAL INLINE REFERENCES 8;
DEFINE FIELD IF NOT EXISTS title ON resource TYPE string;
DEFINE FIELD IF NOT EXISTS content ON resource TYPE string DEFAULT "";
DEFINE FIELD IF NOT EXISTS kind ON resource TYPE string DEFAULT "document";
DEFINE FIELD IF NOT EXISTS tenant ON resource TYPE option<record<tenant>>;
DEFINE FIELD IF NOT EXISTS group ON resource TYPE option<record<group>>;
DEFINE FIELD OVERWRITE oa ON resource TYPE record<node> REFERENCE;
DEFINE FIELD OVERWRITE node ON resource TYPE record<node> REFERENCE;
DEFINE FIELD IF NOT EXISTS owner ON resource TYPE option<record<app_user>>;
DEFINE FIELD IF NOT EXISTS created_at ON resource TYPE datetime DEFAULT time::now();
DEFINE FIELD IF NOT EXISTS updated_at ON resource TYPE datetime DEFAULT time::now();
DEFINE INDEX IF NOT EXISTS resource_tenant ON resource FIELDS tenant;
DEFINE INDEX IF NOT EXISTS resource_group ON resource FIELDS group;
DEFINE INDEX IF NOT EXISTS resource_node ON resource FIELDS node UNIQUE;
DEFINE INDEX IF NOT EXISTS resource_oa ON resource FIELDS oa;

-- ---------------------------------------------------------------------------
-- Full-text search over business content (BM25).
--   4.0.0 accepts only single-column FULLTEXT indexes ("Expected one column,
--   found 2"), so title and content are projected into one derived column and
--   indexed once. A stored VALUE expression keeps it synchronized in the same
--   resource write for both the Custom API and seed/admin SQL. Unlike a second
--   EVENT UPDATE, this adds no extra change-feed or version-history entry.
--   The `class` tokenizer keeps a CJK run as one token, so CJK substrings only
--   match through the bigram filter; ngram(2,2) is the cheapest setting that
--   makes 财务 match 财务手册 while keeping latin recall.
-- ---------------------------------------------------------------------------
DEFINE FIELD OVERWRITE search_text ON resource TYPE string VALUE title + ' ' + content;
DEFINE ANALYZER IF NOT EXISTS ngac_text
  TOKENIZERS class, camel
  FILTERS lowercase, ngram(2, 2);
DEFINE INDEX IF NOT EXISTS resource_search_ft ON resource FIELDS search_text
  FULLTEXT ANALYZER ngac_text BM25(1.2, 0.75);

-- ---------------------------------------------------------------------------
-- Application accounts and independent native login sessions.
-- app_user.login_state is the account-level projection: online while at least
-- one auth_session is online. Each session owns its access-token jti metadata;
-- raw access/refresh tokens never enter the database.
-- ---------------------------------------------------------------------------
DEFINE TABLE IF NOT EXISTS app_user SCHEMAFULL CHANGEFEED 90d INCLUDE ORIGINAL;
DEFINE FIELD IF NOT EXISTS username ON app_user TYPE string
  ASSERT string::len($value) >= 3;
DEFINE FIELD IF NOT EXISTS name ON app_user TYPE string DEFAULT "";
DEFINE FIELD IF NOT EXISTS password_hash ON app_user TYPE string;
DEFINE FIELD IF NOT EXISTS active ON app_user TYPE bool DEFAULT true;
DEFINE FIELD IF NOT EXISTS login_state ON app_user TYPE "online" | "offline" DEFAULT "offline";
DEFINE FIELD IF NOT EXISTS last_login_at ON app_user TYPE option<datetime> DEFAULT NONE;
DEFINE FIELD IF NOT EXISTS tenant ON app_user TYPE option<record<tenant>>;
DEFINE FIELD IF NOT EXISTS group ON app_user TYPE option<record<group>>;
DEFINE FIELD OVERWRITE node ON app_user TYPE option<record<node>> REFERENCE DEFAULT NONE;
DEFINE FIELD IF NOT EXISTS created_at ON app_user TYPE datetime DEFAULT time::now();
DEFINE INDEX IF NOT EXISTS app_user_username ON app_user FIELDS username UNIQUE;
DEFINE INDEX IF NOT EXISTS app_user_tenant ON app_user FIELDS tenant;
DEFINE INDEX IF NOT EXISTS app_user_node ON app_user FIELDS node;

-- RECORD access returns this row, so both the access JWT ID and the refresh
-- grant subject identify one stable session across native token rotation.
DEFINE TABLE IF NOT EXISTS auth_session SCHEMAFULL PERMISSIONS NONE;
DEFINE FIELD IF NOT EXISTS user ON auth_session TYPE record<app_user>;
DEFINE FIELD IF NOT EXISTS login_state ON auth_session TYPE "online" | "offline" DEFAULT "online";
DEFINE FIELD IF NOT EXISTS last_login_at ON auth_session TYPE datetime DEFAULT time::now();
DEFINE FIELD IF NOT EXISTS expires_at ON auth_session TYPE datetime;
DEFINE FIELD IF NOT EXISTS logout_at ON auth_session TYPE option<datetime> DEFAULT NONE;
DEFINE FIELD IF NOT EXISTS auth_tokens ON auth_session TYPE array<object> FLEXIBLE DEFAULT [];
-- Cross-request cache of the user's upward ASSIGN closure. It is valid only for
-- one user node, one global generation and the bounded validity interval. Cache
-- hits are read-only; these fields are never exposed through Custom API DTOs.
DEFINE FIELD IF NOT EXISTS cache_user_node ON auth_session TYPE option<record<node>> DEFAULT NONE;
DEFINE FIELD IF NOT EXISTS cache_closure ON auth_session TYPE array<record<node>> DEFAULT [];
DEFINE FIELD IF NOT EXISTS cache_generation ON auth_session TYPE option<int> DEFAULT NONE;
DEFINE FIELD IF NOT EXISTS cache_built_at ON auth_session TYPE option<datetime> DEFAULT NONE;
DEFINE FIELD IF NOT EXISTS cache_valid_until ON auth_session TYPE option<datetime> DEFAULT NONE;
DEFINE FIELD IF NOT EXISTS created_at ON auth_session TYPE datetime DEFAULT time::now();
DEFINE INDEX IF NOT EXISTS auth_session_user ON auth_session FIELDS user;

-- A single generation row invalidates every cached user closure synchronously.
-- Finite ASSIGN expirations additionally bound cache_valid_until, so time alone
-- can never leave an expired membership in a cached closure.
DEFINE TABLE IF NOT EXISTS authz_cache_state SCHEMAFULL PERMISSIONS NONE;
DEFINE FIELD IF NOT EXISTS generation ON authz_cache_state TYPE int DEFAULT 0;
DEFINE FIELD IF NOT EXISTS updated_at ON authz_cache_state TYPE datetime DEFAULT time::now();
UPSERT authz_cache_state:global SET
  generation = generation ?? 0,
  updated_at = updated_at ?? time::now();

-- ---------------------------------------------------------------------------
-- NGAC relation tables
--   assign:   in(child node)  -> out(parent attribute / pc)
--   assoc:    in(ua)          -> out(oa), carries ops
--   prohibit: in(user|ua)     -> out(oa|object), carries ops; deny overrides allow
-- `until = NONE` means permanent; otherwise the edge is active only while until > now.
-- ---------------------------------------------------------------------------
DEFINE TABLE IF NOT EXISTS assign TYPE RELATION IN node OUT node ENFORCED SCHEMAFULL CHANGEFEED 90d INCLUDE ORIGINAL;
DEFINE FIELD IF NOT EXISTS until ON assign TYPE option<datetime> DEFAULT NONE;
DEFINE FIELD IF NOT EXISTS reason ON assign TYPE option<string>;
DEFINE FIELD IF NOT EXISTS created_at ON assign TYPE datetime DEFAULT time::now();
DEFINE FIELD IF NOT EXISTS created_by ON assign TYPE option<record<app_user>>;
DEFINE INDEX IF NOT EXISTS assign_in ON assign FIELDS in;
DEFINE INDEX IF NOT EXISTS assign_out ON assign FIELDS out;
DEFINE INDEX IF NOT EXISTS assign_until ON assign FIELDS until;

DEFINE TABLE IF NOT EXISTS assoc TYPE RELATION IN node OUT node ENFORCED SCHEMAFULL CHANGEFEED 90d INCLUDE ORIGINAL;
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

DEFINE TABLE IF NOT EXISTS prohibit TYPE RELATION IN node OUT node ENFORCED SCHEMAFULL CHANGEFEED 90d INCLUDE ORIGINAL;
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

-- ---------------------------------------------------------------------------
-- Lightweight resource governance: object -> OA. No properties, events or fields
-- by design; finite/described policy remains on the three classic relations.
-- Its canonical [in, out] ID makes a governance pair idempotent.
-- ---------------------------------------------------------------------------
DEFINE TABLE IF NOT EXISTS govern TYPE RELATION IN node OUT node LIGHTWEIGHT;

-- ---------------------------------------------------------------------------
-- Change timeline written by synchronous events. VERSION reads the snapshots;
-- this table is an index of event times, not a second copy of every revision.
-- ---------------------------------------------------------------------------
DEFINE TABLE IF NOT EXISTS change_event SCHEMAFULL;
DEFINE FIELD IF NOT EXISTS target ON change_event TYPE record;
DEFINE FIELD IF NOT EXISTS table_name ON change_event TYPE string
  ASSERT $value IN ["resource", "node", "assign", "assoc", "prohibit"];
DEFINE FIELD IF NOT EXISTS action ON change_event TYPE string
  ASSERT $value IN ["CREATE", "UPDATE", "DELETE"];
DEFINE FIELD IF NOT EXISTS at ON change_event TYPE datetime DEFAULT time::now();
DEFINE FIELD IF NOT EXISTS actor ON change_event TYPE option<record> DEFAULT NONE;
DEFINE FIELD IF NOT EXISTS tenant ON change_event TYPE option<record<tenant>> DEFAULT NONE;
DEFINE FIELD IF NOT EXISTS group ON change_event TYPE option<record<group>> DEFAULT NONE;
DEFINE INDEX IF NOT EXISTS change_event_target_at ON change_event FIELDS target, at;
DEFINE INDEX IF NOT EXISTS change_event_tenant ON change_event FIELDS tenant;
DEFINE INDEX IF NOT EXISTS change_event_group ON change_event FIELDS group;