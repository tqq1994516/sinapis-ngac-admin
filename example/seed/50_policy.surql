-- example/seed/50_policy.surql
-- Demo policies: the console's menus, the admin-only configuration screens and a
-- couple of field rules. Everything here is data — the running database reads it
-- through fn::route::allow() / fn::row::visible() / fn::field::project().
--
-- Keys:
--   api:<method>:<route>   enforced by PERMISSIONS WHERE fn::route::allow(key)
--   ui:<screen>            returned by /auth/routes for the browser router

-- ---------------------------------------------------------------------------
-- UI screens (kind = ui)
-- ---------------------------------------------------------------------------
CREATE ONLY route_policy:ui_identity SET
  key = "ui:identity", kind = "ui", label = "原生账号认证", sort = 10,
  description = "注册 / 登录 / 续期 / 登出都由原生 RECORD access 完成",
  mode = "authenticated";

CREATE ONLY route_policy:ui_resources SET
  key = "ui:resources", kind = "ui", label = "资源中心", sort = 20,
  description = "资源列表与检索，行范围由 NGAC 图逐行判定",
  mode = "authenticated";

CREATE ONLY route_policy:ui_ngac_check SET
  key = "ui:ngac-check", kind = "ui", label = "NGAC 权限诊断", sort = 30,
  description = "对单个用户与对象做 read/write/delete/manage 判定",
  mode = "authenticated";

-- A screen gated by the graph itself: only callers whose user node reaches
-- oa_acme_root may open the full-graph audit.
CREATE ONLY route_policy:ui_ngac_graph SET
  key = "ui:ngac-graph", kind = "ui", label = "NGAC 全图审计", sort = 40,
  description = "跨租户全图视图，仅对能 read oa_acme_root 的账号开放",
  mode = "ngac", node = node:oa_acme_root, op = "read";

CREATE ONLY route_policy:ui_policy_admin SET
  key = "ui:policy-admin", kind = "ui", label = "策略配置", sort = 90,
  description = "路由 / 行 / 字段策略的可视化配置入口",
  mode = "platform";

-- ---------------------------------------------------------------------------
-- Configuration endpoints are platform-only, on top of the per-function checks
-- ---------------------------------------------------------------------------
CREATE ONLY route_policy:api_get_admin_routes SET
  key = "api:get:/admin/routes", kind = "api", mode = "platform";
CREATE ONLY route_policy:api_post_admin_routes SET
  key = "api:post:/admin/routes", kind = "api", mode = "platform";
CREATE ONLY route_policy:api_get_admin_scopes SET
  key = "api:get:/admin/scopes", kind = "api", mode = "platform";
CREATE ONLY route_policy:api_post_admin_scopes SET
  key = "api:post:/admin/scopes", kind = "api", mode = "platform";
CREATE ONLY route_policy:api_get_admin_fields SET
  key = "api:get:/admin/fields", kind = "api", mode = "platform";
CREATE ONLY route_policy:api_post_admin_fields SET
  key = "api:post:/admin/fields", kind = "api", mode = "platform";

-- ---------------------------------------------------------------------------
-- Row scope: resource keeps the NGAC strategy (the default), stated explicitly so
-- the knob is discoverable. Switch a table to "tenant" / "all" / "none" to make
-- the row rule purely scope-based.
-- ---------------------------------------------------------------------------
CREATE ONLY row_scope:resource SET
  table_name = "resource", strategy = "ngac", enabled = true,
  note = "每个 resource 自带对象节点，逐行走 fn::resource::can_read";

-- ---------------------------------------------------------------------------
-- Field rules: policy secrets are masked for everyone but the platform admin and
-- can never be written through the API.
-- ---------------------------------------------------------------------------
CREATE ONLY field_policy:app_user_password SET
  table_name = "app_user", field = "password_hash",
  read_role = "platform", read_action = "hide",
  write_role = "none", mask = "***",
  note = "credential material never leaves the platform admin scope";

-- Field rules are meant to be changed at runtime, not only seeded:
--   POST /admin/fields {"table_name":"resource","field":"content",
--                       "read_role":"tenant_admin","read_action":"mask",
--                       "mask":"[restricted]"}
-- turns `content` into a masked column for everybody below tenant admin, and the
-- next /resources call reflects it without touching code. scripts/e2e_test.py
-- exercises exactly that toggle and reverts it.
