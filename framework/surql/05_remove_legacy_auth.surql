-- framework/surql/05_remove_legacy_auth.surql
-- One-way cleanup for installations that previously used application-level opaque tokens.
-- All statements are idempotent. Reimporting intentionally removes the legacy session
-- table and public auth routes; native RECORD access grants are managed by SurrealDB.

REMOVE API IF EXISTS '/auth/login';
REMOVE API IF EXISTS '/auth/refresh';
REMOVE API IF EXISTS '/auth/logout';
REMOVE API IF EXISTS '/admin/sessions/purge';

REMOVE FUNCTION IF EXISTS fn::api::auth_login;
REMOVE FUNCTION IF EXISTS fn::api::auth_refresh;
REMOVE FUNCTION IF EXISTS fn::api::auth_logout;
REMOVE FUNCTION IF EXISTS fn::api::session_purge;
REMOVE FUNCTION IF EXISTS fn::http::bearer;
REMOVE FUNCTION IF EXISTS fn::token::access;
REMOVE FUNCTION IF EXISTS fn::token::refresh;
REMOVE FUNCTION IF EXISTS fn::token::hash;

REMOVE TABLE IF EXISTS auth_session;
