# 第一部分：主体框架建模与说明

本文档描述基于 **SurrealDB 4.0.0** 的后台权限管理脚手架的整体架构、数据建模、NGAC 决策语义、认证会话方案、Custom API 路由以及关键实现约束。样例场景与实际操作见 [example.md](example.md)。

## 1. 目标与边界

- 所有业务接口都通过 `DEFINE API` 暴露，配合自定义 middleware（`fn::mw::auth`）和 service function（`fn::api::*`）实现。
- 认证同时支持原生 **RECORD access + WITH REFRESH**（JS SDK 前端）和应用级 **opaque access token + refresh token**（旧客户端）；两条路径统一进入相同 NGAC 上下文。
- 授权使用 **NGAC（Next Generation Access Control）** 图模型，统一 `node` 表 + `assign` / `assoc` / `prohibit` 三类关系边。
- 支持永久（`until = NONE`）与有限期（`until = 未来时间`）的授权和禁止。
- 提供决策解释（`/ngac/explain`，定位阻塞点、展示活跃/过期证据）与完整 NGAC 图查询（`/ngac/graph`）。
- 支持平台超管跨租户，以及集团管理员对部分跨租户资源的显式配置。
- 业务表默认 `PERMISSIONS NONE`，客户端不能直接查表；只能经 Custom API 以 definer's rights 访问。`/sql` 只用于运维导入与 bootstrap。

> 范围边界：这是可运行的后台权限管理脚手架，不包含密码找回、用户删除/改密、租户删除/停用、分页、限流、审计日志持久化等生产配套；这些可在现有模型上扩展。

## 2. 总体架构

```text
HTTP Client (X-Access-Token: sat_...)
        │
        ▼
SurrealDB HTTP: /api/ngac/main/<route>
        │
        ▼
DEFINE API route (framework/surql/50_api_routes.surql)
        │  middleware:
        │    api::req::body('json') / api::res::body('json')
        │    fn::mw::auth()  -> 校验 access token、构造受信任 ctx
        ▼
Service function fn::api::* (40/41/42/43)
        │  调用 helpers (30) 与 NGAC 决策引擎 (20)
        ▼
Tables (10): group / tenant / node / resource / app_user / auth_session
             assign / assoc / prohibit（RELATION，SCHEMAFULL）
```

- **路由层**（`50_api_routes.surql`）：声明公共路由（`/health`、`/auth/login`、`/auth/refresh`）与受保护路由；受保护路由统一使用 `api::req::body('json'), api::res::body('json'), fn::mw::auth()` 中间件链。
- **认证中间件**（`fn::mw::auth`）：原生 Bearer JWT 路径读取 `$auth`，opaque 路径校验 `auth_session`；随后统一校验用户状态、计算 `platform_admin`、解析租户作用域并注入 `$request.context.ctx`。
- **服务层**（`fn::api::*`）：参数校验、认证/管理权限检查、NGAC 决策检查、数据读写、统一响应封装。
- **NGAC 引擎**（`20_ngac_core.surql`）：带 visited 集合和深度上限的 BFS 闭包、PReview 风格决策、解释审计。
- **数据层**（`10_schema.surql`）：应用元数据、统一策略图、业务资源、用户、会话。

## 3. 文件布局与导入顺序

```text
framework/surql/
  00_bootstrap.surql          # 创建 namespace `ngac` 与 database `main`（root /sql，无 NS/DB 头）
  10_schema.surql             # 表、字段、索引、RELATION 约束
  20_ngac_core.surql          # 闭包、PC 计算、check、explain
  30_auth_authz.surql         # HTTP/响应辅助、token、middleware、管理权限 helper、解析与校验 helper
  40_api_services_auth.surql  # login / refresh / logout / me
  41_api_services_ngac.surql  # check / explain / graph + node / edge CRUD
  42_api_services_resources.surql # 业务资源 CRUD
  43_api_services_admin.surql # group / tenant / user / session 管理
  50_api_routes.surql         # DEFINE API 路由

example/seed/
  10_org_and_nodes.surql      # Nova 集团、Acme/Globex 租户、节点与 ASSIGN
  20_policy_edges.surql       # ASSOC / PROHIBIT（永久、有限期、已过期证据、跨租户）
  30_users_resources.surql    # 7 个演示账号、6 个样例资源及对应 object 节点
```

导入顺序严格为：`00` → `10` → `20` → `30` → `40` → `41` → `42` → `43` → `50` → `example/seed/10` → `20` → `30`。本地/CI 均可直接运行 `python scripts/import_surql.py`（加 `--reset` 会先删除 `ngac` namespace 再导入）。

## 4. 数据模型

### 4.1 组织与租户

| 表 | 关键字段 | 说明 |
| --- | --- | --- |
| `group` | `name`, `created_at` | 集团/组织分组，ID 形如 `group:nova` |
| `tenant` | `name`, `status` (`active`/`suspended`), `group`, `created_at` | 租户；`group` 指向所属集团 |

租户是业务隔离单元。节点与资源可以归属于某个 `tenant`，也可以归属于某个 `group`（`tenant = NONE`，例如集团共享资源/集团管理 UA）。

### 4.2 统一 NGAC 节点 `node`

所有策略实体都在一张 `node` 表中，通过 `kind` 区分：

| `kind` | 含义 | 典型 ID 示例 |
| --- | --- | --- |
| `user` | 用户节点 | `node:u_alice` |
| `ua` | User Attribute，用户/角色属性 | `node:ua_acme_member` |
| `oa` | Object Attribute，对象/资源属性 | `node:oa_acme_docs` |
| `object` | 具体受保护对象，与 `resource` 1:1 | `node:obj_acme_handbook` |
| `pc` | Policy Class，策略类，决定覆盖边界 | `node:pc_acme`, `node:pc_acme_restricted` |

字段：

```surql
DEFINE TABLE node SCHEMAFULL;
DEFINE FIELD kind ON node TYPE string ASSERT $value IN ["user","ua","oa","object","pc"];
DEFINE FIELD name ON node TYPE string;
DEFINE FIELD tenant ON node TYPE option<record<tenant>>;
DEFINE FIELD group ON node TYPE option<record<group>>;
DEFINE FIELD sensitive ON node TYPE bool DEFAULT false;
DEFINE FIELD resource ON node TYPE option<record>;
DEFINE FIELD attrs ON node TYPE object FLEXIBLE DEFAULT {};
DEFINE FIELD created_at ON node TYPE datetime DEFAULT time::now();
DEFINE FIELD updated_at ON node TYPE option<datetime>;
```

- `attrs` 使用 `TYPE object FLEXIBLE`，用于扩展自定义属性而不破坏 SCHEMAFULL。
- 索引：`node_kind`、`node_tenant`、`node_group`、`node_resource`。

### 4.3 业务资源 `resource`

每条资源与一个 `object` 节点 1:1 绑定，并归属于一个治理 OA：

| 字段 | 说明 |
| --- | --- |
| `title` / `content` / `kind` | 业务属性，`kind` 默认 `document` |
| `tenant` / `group` | 作用域（租户资源或集团资源） |
| `oa` | 治理该资源的 OA 节点（`record<node>`） |
| `node` | 对应的 object 节点（`record<node>`，`resource_node` 唯一索引） |
| `owner` | 创建者的 `record<app_user>` |
| `created_at` / `updated_at` | 时间戳 |

创建资源时，服务端自动创建 `object` 节点并建立 `object -> assign -> oa` 边；更新资源标题会同步更新 object 节点名称；删除资源会清理其关联的策略边和 object 节点。

### 4.4 应用用户 `app_user`

- 这是**应用级用户表，同时也是原生 RECORD access 的目标表**。原有自定义 `/auth/login` 继续使用 `auth_session`；JS SDK 则通过 `DEFINE ACCESS app_user` 对同一批记录执行原生 SIGNUP/SIGNIN。
- 字段：`username`（唯一索引）、`name`、`password_hash`（Argon2id，`crypto::argon2::generate` 生成，`crypto::argon2::compare` 校验）、`active`、`tenant`、`group`、`node`（对应 NGAC `user` 节点）。
- 用户可属于多个 UA，成员关系通过 `user -> assign -> ua` 表达（支持有限期 `until`）。

### 4.5 会话 `auth_session`

| 字段 | 说明 |
| --- | --- |
| `user` | `record<app_user>` |
| `access_hash` / `refresh_hash` | 只保存 token 的 SHA-256 哈希（唯一索引），不落明文 |
| `access_expires_at` / `refresh_expires_at` | access 默认 15 分钟；refresh 默认 30 天 |
| `rotated_from` | 轮换来源的旧会话 |
| `revoked_at` / `revoke_reason` | 撤销时间与原因：`rotated` / `logout` / `logout_all` / `refresh_reuse` / `expired` |
| `ip` / `user_agent` | 可选审计信息 |

### 4.6 策略关系表

三张表都是 `TYPE RELATION IN node OUT node ENFORCED SCHEMAFULL`，带有 `until`、`reason`、`created_at`、`created_by`：

| 表 | 方向 | 额外字段 | 语义 |
| --- | --- | --- | --- |
| `assign` | 子节点 → 父节点 | — | 策略层次归属：`user -> ua`、`ua -> ua/pc`、`oa -> oa/pc`、`object -> oa` |
| `assoc` | `ua -> oa` | `ops`（`read/write/delete/manage` 非空子集）、`group` | 允许关联（allow） |
| `prohibit` | `user|ua -> oa|object` | `ops`、`group` | 禁止（deny），只要活跃就覆盖所有允许 |

**有限期 / 无限期规则：**

- `until = NONE`：永久有效。
- `until > now`：在到期前有效。
- `until <= now`：对决策**无效**（过期授权/禁止都不再生效），但记录仍保留用于 `explain` 审计证据。
- API 的 `until` 支持：省略/`null` 表示永久；ISO-8601 字符串（如 `2030-01-01T00:00:00Z`）；相对时长（`+7d`、`+12h`、`+30m`、`+2w`）。过去时间或非法格式返回 400 `invalid_until`。

## 5. NGAC 决策语义

### 5.1 闭包

```text
up(node) = 从 node 出发沿“活跃”的 assign 边向上可达的所有节点（含自身）
```

- 只走 `until = NONE` 或 `until > now` 的 `assign` 边。
- 使用带 `visited` 的 BFS，避免 DAG 多路径指数爆炸；决策深度上限 32，部分管理 helper 使用 64。
- 从闭包中按 `kind` 提取：用户侧 `ua`、`pc`；对象侧 `oa`/`object`、`pc`。

### 5.2 `check` 决策流程（`fn::ngac::check`）

输入：`user_node: record`、`object_node: record`、`op ∈ {read, write, delete, manage}`。

1. 校验 user/object 节点存在；否则 `no_user_node` / `no_object_node`（fail-closed）。
2. 计算双方闭包，提取：
   - `user_attributes`：用户侧可达 UA
   - `object_attributes`：对象侧可达 OA（含 object 自身）
   - `required_pcs`：对象侧可达 PC
3. 若无可达 UA → `no_user_attribute`；若无可达 OA → `no_object_attribute`；若 `required_pcs` 为空 → `object_not_governed`（无 PC 治理则拒绝）。
4. **Deny 优先**：查找 `prohibit`，条件为活跃、`in ∈ user_closure`、`out ∈ object_closure`、`op ∈ ops`。命中即返回 `prohibition`，并带 `blocking` 证据。
5. 查找活跃 `assoc`：`in ∈ user_closure`、`out ∈ object_closure`、`op ∈ ops`。没有则 `no_association`。
6. 计算覆盖 PC：`covered_pcs = ⋃ pcs_of(assoc.out)`（活跃关联头 OA 可达的 PC 集合；只走活跃 assign 边）。
7. 若 `required_pcs` 全部被覆盖 → 允许；否则返回 `pc_not_covered`，`blocking` 中列出缺失 PC。

> 设计要点：PC 覆盖不足用于防止“对象被额外挂在更严格 PC 分支下，却只通过父级 OA 的关联访问”。样例中 `oa_acme_restricted` 同时挂在 `oa_acme_general` 与 `pc_acme_restricted` 下：普通成员关联只到 `oa_acme_general`，覆盖 `pc_acme`，缺少 `pc_acme_restricted`，因此被拒；管理员显式关联 `oa_acme_restricted` 时，其关联头 OA 同时可达两个 PC，才能通过。

### 5.3 `explain` 审计

`POST /ngac/explain` 在 `check` 结果基础上返回：

- `decision` / `allowed` / `reason` / `op` / `evaluated_at`
- `user`: `node`, `closure`, `user_attributes`, `policy_classes`
- `object`: `node`, `closure`, `object_attributes`, `required_pcs`
- `prohibition`: `active` / `expired` / `all_matches`
- `association`: `active`（附带每个关联的 `covered_pcs`）/ `expired` / `all_matches`
- `covered_pcs`, `missing_pcs`
- `blocking_points`：按原因生成：
  - `prohibition`（附带 `id`、`ops`、`until`、`reason`）
  - `policy_class_not_covered`（仅 `reason = pc_not_covered` 时列出缺失 PC）
  - 结构缺口：`no_user_node`、`no_object_node`、`no_user_attribute`、`no_object_attribute`、`object_not_governed`、`no_association`

`explain` 会暴露策略拓扑，因此只有平台超管、对象所属租户管理员或所属集团管理员可以调用；普通用户即使查询自己也会被 403 拒绝。

### 5.4 `graph` 图审计

`GET /ngac/graph[?tenant=<slug>]` 返回 `nodes`、`external_nodes`、`assign`、`assoc`、`prohibit` 及 `counts`/`scope`：

| 调用者 / 参数 | 作用域 |
| --- | --- |
| 平台超管，不传 `tenant` | `scope.type = "all"`：全库所有租户/集团的完整图 |
| 平台超管 / 租户管理员 / 该租户所属集团管理员，传 `tenant=slug` | 该租户内部节点 + 该租户所属集团的集团级节点（`tenant = NONE AND group = tenant.group`）+ 与这些节点相连的跨边界外部节点和边 |
| 集团管理员（非租户管理员），不传 `tenant` | `scope.type = "group"`：该集团拥有的集团级节点 + 与它们相连的跨边界外部节点和边 |
| 租户管理员，不传 `tenant` | 默认按自己的主租户作用域返回 |
| 普通用户 | 403 |

`/ngac/nodes` 与 `/resources` 列表接口同样受作用域与 NGAC 过滤：平台超管默认看全部（`?tenant=` 可限定租户）；租户管理员默认看本租户 + 所属集团共享范围；集团管理员看本集团范围。

## 6. 认证设计

### 6.1 双认证模式

项目保留两套可独立使用的认证路径，最终都生成同一个 NGAC `ctx`：

**A. 原生 RECORD access（当前 JS SDK 前端）**

- `30_auth_authz.surql` 定义 `DEFINE ACCESS app_user ... WITH REFRESH`，access 15 分钟，grant/session 30 天。
- 现有 seed 用户的 `password_hash` 可直接用于原生 SIGNIN；SIGNUP 块使用 Argon2id 哈希密码，并创建 `app_user`、NGAC user node 和默认 `ua_acme_member` ASSIGN。
- JS SDK 调用 `signup()` / `signin()`，通过 `auth` 事件跟踪自动续期后的 token 对；其他数据请求仍只调用 Custom API。
- HTTP 层先验证原生 Bearer JWT，`fn::mw::auth` 再读取 `$auth` 指向的 `app_user`，校验 active/node 并建立上下文。
- 封装 `logout()` 内部通过 SDK `revoke()` 撤销 refresh grant，再 `invalidate()` 清理当前连接。`ACCESS ... SHOW / REVOKE` 不能放进 `DEFINE FUNCTION`、`DEFINE API THEN` 或 `DEFINE EVENT`，因此不把 revoke 包装成 SurQL 自定义接口。
- **限制**：上述登出不等于已签发 access JWT 在所有连接上即时全局失效；若需要该能力，应增加 `AUTHENTICATE + jti` 状态校验。

**B. 应用级 opaque token（原有 API 客户端与测试）**

- Token 格式：`sat_` + 两段 UUID v7（access），`srt_` + 两段 UUID v7（refresh）。
- 数据库只保存 `crypto::sha256(token)`；access TTL 15 分钟，refresh TTL 30 天。
- 登录：校验 `active` 用户与 Argon2id 密码，创建 `auth_session`，返回 token 对与过期时间。
- 续期 `/auth/refresh`：按 `refresh_hash` 查找会话；若会话已 `revoked` 且 `revoke_reason = "rotated"`，判定为旧 refresh 重放，撤销该用户全部活跃会话（`reason = "refresh_reuse"`）并返回 401 `refresh_token_reuse`；否则创建新会话（`rotated_from` 指向旧会话），旧会话置 `revoked_at=now`、`revoke_reason="rotated"`。
- access 校验中间件：要求 `access_hash` 匹配、`revoked_at = NONE`、`access_expires_at > now`、用户 `active = true`、`user.node` 存在；否则 401/403。
- 登出 `/auth/logout`：默认撤销当前会话（`logout`），传 `{"all": true}` 撤销该用户全部活跃会话（`logout_all`）。这条表驱动路径撤销后 access 立即失效，对应 refresh 也无法再换新 token。

### 6.2 传输方式：区分原生 JWT 与 opaque token

**原生路径**：Custom API 请求使用 `Authorization: Bearer <原生JWT>`。SurrealDB HTTP 层会先完成认证，middleware 使用 `$auth`，不要把原生 JWT 当 opaque token 哈希查询。

**Opaque 路径**：HTTP 层同样会拦截 `Authorization: Bearer sat_...` 并把它当原生 JWT，导致请求在进入 Custom API 前返回 401。因此旧客户端约定：

- **首选**：`X-Access-Token: sat_...` 请求头。
- **兼容**：`Authorization: Token sat_...`（SurrealDB 不会拦截 `Token` 方案）。
- 自定义登录响应中的 `token_type: "Bearer"` 仅表示语义，opaque token 调用 Custom API 时不要放入 `Authorization: Bearer`。

### 6.3 受信任上下文 `ctx`

`fn::mw::auth` 注入到 `$request.context.ctx` 的字段：

```json
{
  "user_id": "app_user:alice",
  "username": "alice",
  "name": "Alice",
  "user_node": "node:u_alice",
  "home_tenant": "tenant:acme",
  "tenant_id": "tenant:acme",
  "tenant_slug": "acme",
  "tenant_name": "Acme Corp",
  "group_id": "group:nova",
  "platform_admin": false,
  "auth_mode": "native",
  "session_id": null,
  "access_expires_at": null
}
```

- 原生路径 `auth_mode = "native"`，`session_id/access_expires_at` 为 `NONE`，`/auth/me` 的 `session` 也为 `null`；opaque 路径仍返回对应 `auth_session` 信息。
- `platform_admin` 每次都从 NGAC 图实时计算：`user_node` 是否通过活跃 assign 边可达 `node:ua_platform_superadmin`，不依赖可伪造的 token claim。
- `X-Tenant` 请求头可切换当前租户作用域（默认使用用户 `home_tenant`）；租户不存在/被停用会在中间件直接 403；但具体数据访问仍会经过各接口的 NGAC/管理权限检查，不能仅靠切换 header 越权。

## 7. 管理权限：同样由 NGAC 图派生

框架没有另建 RBAC 表，管理员身份通过 NGAC 成员关系判定：

| 角色 | 判定方式 |
| --- | --- |
| 平台超管 | `user_node` 可达 `node:ua_platform_superadmin` |
| 租户管理员 | `user_node` 可达 `node:ua_<tenant_id>_admin` |
| 集团管理员 | `user_node` 可达 `node:ua_group_<group_id>_admin` |

`30_auth_authz.surql` 中的 helper（均支持接收 record 或完整对象并归一化）：

| helper | 作用 |
| --- | --- |
| `fn::authz::is_tenant_admin($ctx, $tenant)` | 是否指定租户管理员 |
| `fn::authz::is_group_admin($ctx, $group)` | 是否指定集团管理员 |
| `fn::authz::can_manage_tenant` / `can_manage_group` | 平台超管或对应管理员 |
| `fn::authz::can_audit_tenant($ctx, $tenant)` | 平台超管、租户管理员，或该租户所属集团管理员 |
| `fn::authz::can_manage_node($ctx, $node)` | 平台超管；节点有 tenant 时为该租户管理员；否则为所属集团管理员 |
| `fn::authz::can_manage_edge($ctx, $in_node, $out_node)` | 平台超管任意；同租户内部边由该租户管理员；跨租户边或触及集团级节点的边，必须由该集团管理员操作，且所有端点必须属于同一集团且租户归属匹配；租户管理员永远不能创建跨租户边 |
| `fn::authz::can_read_policy_node($ctx, $node)` | 平台超管、节点所属租户管理员或所属集团管理员（用于读节点/explain） |

### 跨租户能力

- **平台超管**：`platform_admin = true` 可管理所有租户/集团、读取全部图；样例 seed 中 `ua_platform_superadmin` 显式关联各租户 root/salary/restricted 与集团共享 OA；`/admin/tenants` 创建新租户时会自动为其 root OA 追加一条平台超管 assoc。
- **集团管理员的“部分跨租户”**：`ua_group_nova_admin` 只被显式授予对 `oa_acme_salary`、`oa_globex_salary` 的 `read` 关联（无 write/delete/manage），以及对 group shared OA 的完整管理。集团管理员可创建/删除跨租户的集团级边（`can_manage_edge` 校验所有端点属于本集团），从而配置部分跨租户访问；但租户管理员不能创建跨租户边，也不能把用户配置到别家租户。

## 8. Custom API 路由与服务

### 8.1 路由清单（22 条 `DEFINE API`）

前缀：`/api/ngac/main`。

**公开**

| 方法与路径 | 说明 |
| --- | --- |
| `GET /health` | 健康检查 |
| `POST /auth/login` | 账号密码登录，返回 access/refresh token |
| `POST /auth/refresh` | refresh 轮换续期（含重用检测） |

**需要 `X-Access-Token`**

| 方法与路径 | 权限/说明 |
| --- | --- |
| `POST /auth/logout` | 撤销当前会话；body `{"all": true}` 撤销全部会话 |
| `GET /auth/me` | 返回当前 `context`、`user`、`session` |
| `POST /ngac/check` | NGAC 决策；`{op, object, user?}`；`user` 可传 username / `u_xxx` / `node:u_xxx` |
| `POST /ngac/explain` | 审计解释与阻塞点；需对对象有审计权限 |
| `GET /ngac/graph[?tenant=slug]` | NGAC 图查询；按角色/参数返回 all/group/tenant 作用域 |
| `GET /ngac/nodes[?tenant=slug&kind=ua]` | 节点列表（作用域内，需审计权限） |
| `POST /ngac/nodes` | 创建节点 `{kind, id?, name?, tenant?, group?, sensitive?, attrs?}` |
| `GET /ngac/nodes/:id` | 读单个节点（策略管理员） |
| `PATCH /ngac/nodes/:id` | 更新 `name` / `sensitive` / `attrs` |
| `DELETE /ngac/nodes/:id` | 删除节点；被边/资源/用户引用返回 409 `node_in_use`；平台 bootstrap 节点保护 |
| `POST /ngac/assign` | 创建 ASSIGN `{in, out, until?, reason?}` |
| `DELETE /ngac/assign/:id` | 删除 ASSIGN |
| `POST /ngac/assoc` | 创建 ASSOC `{in(UA), out(OA), ops, until?, reason?, group?}` |
| `DELETE /ngac/assoc/:id` | 删除 ASSOC |
| `POST /ngac/prohibit` | 创建 PROHIBIT `{in(user|UA), out(OA|object), ops, until?, reason?, group?}` |
| `DELETE /ngac/prohibit/:id` | 删除 PROHIBIT |
| `GET /resources[?tenant=slug&kind=string]` | 资源列表：先按租户/集团作用域取候选，再逐条经 NGAC 读权限过滤 |
| `POST /resources` | 创建资源 `{title, content?, kind?, oa, tenant?, group?}`，同时创建 object 节点和 `object->oa` ASSIGN；要求对 OA 有 manage 权限或对 OA 有 write 权限 |
| `GET /resources/:id` | 读资源；需 `read` 或 `manage` |
| `PATCH /resources/:id` | 改资源；需 `write` 或 `manage` |
| `DELETE /resources/:id` | 删资源并清理 object 节点/相关边；需 `delete` 或 `manage` |
| `POST /admin/groups` | 平台超管创建集团及 bootstrap 节点（PC/UA all/UA admin/OA shared + 初始 ASSIGN/ASSOC） |
| `GET /admin/tenants` | 按调用者角色返回全部/集团/本租户列表 |
| `POST /admin/tenants` | 平台超管创建租户及 bootstrap 节点（PC/UA all/UA admin/UA member/OA root + 初始边 + 超管 assoc） |
| `POST /admin/users` | 平台超管 / 租户管理员 / 集团管理员在权限范围内创建应用用户，分配 UA（支持 `uas` 数组） |
| `POST /admin/sessions/purge` | 平台超管清理已撤销或已过期的会话记录 |

### 8.2 统一响应与错误码

成功：

```json
{ "ok": true, "data": { "...": "..." } }
```

失败：

```json
{ "ok": false, "error": { "code": "pc_not_covered", "message": "...", "details": { ... } } }
```

常见 HTTP 状态：200（OK）、201（创建）、400（参数/格式/策略对非法）、401（认证失败/过期/撤销/重放）、403（认证通过但无权限/作用域不允许）、404（节点/边/资源/租户不存在）、409（重复、节点被引用、受保护节点）、500（未预期异常）。

常见错误码包括：`unauthorized`、`invalid_token`、`invalid_credentials`、`missing_credentials`、`missing_refresh_token`、`invalid_refresh_token`、`refresh_token_expired`、`refresh_token_reuse`、`account_unavailable`、`account_not_provisioned`、`tenant_unavailable`、`tenant_suspended`、`invalid_body`、`invalid_op`、`invalid_kind`、`invalid_node_id`、`node_not_found`、`node_exists`、`node_in_use`、`protected_node`、`invalid_assign_pair`、`invalid_assoc_pair`、`invalid_prohibit_pair`、`invalid_ops`、`invalid_until`、`edge_exists`、`edge_not_found`、`would_cycle`、`resource_not_found`、`invalid_title`、`oa_required`、`oa_scope_mismatch`、`scope_required`、`scope_mismatch`、`forbidden`、`invalid_slug`、`group_exists`、`tenant_exists`、`username_exists`、`invalid_username`、`invalid_password`、`invalid_uas`、`invalid_ua`。

### 8.3 资源创建与权限

- 资源必须指定一个 `kind = "oa"` 的治理 OA 节点。
- 租户资源：OA 必须属于同一租户；集团资源（`tenant = NONE`）：OA 必须是同一集团的集团级 OA（`tenant = NONE AND group = 目标集团`）。
- 创建权限：`can_manage_node(ctx, oa_node)`（平台超管/对应租户或集团管理员）**或** NGAC `fn::resource::can_write(ctx.user_node, oa_node)`（对 OA 的 write/manage 允许）。因此普通成员若对 OA 有 write 权限也可以创建资源，但不能删除（除非有 delete/manage）。
- 列表不返回未授权资源：`resource_list` 先按作用域取候选，再对每条资源调用 `fn::resource::can_read`（`read` 或 `manage`）。

## 9. SurrealDB 4.0.0 实现注意事项（已落到代码）

1. **`FLEXIBLE` 字段语法**：`DEFINE FIELD attrs ON node TYPE object FLEXIBLE DEFAULT {};`（`FLEXIBLE` 必须在 `TYPE object` 之后）。
2. **保留变量名**：`$token`、`$session` 是 SurrealDB 保护变量，不能用作函数参数或 `LET` 变量；代码使用 `$tok`、`$sess_info`。
3. **data-dependent DDL 报错**：4.0.0 在函数里同时使用 `fn::token::access()`/`fn::token::refresh()` 与自定义 `fn::token::hash()`，并包含 `CREATE ONLY auth_session` 时可能触发 `The engine cannot run this statement: data-dependent DDL`；因此登录/刷新直接使用内建 `crypto::sha256(...)`，`fn::token::hash` 仅保留为辅助定义。
4. **`Authorization: Bearer` 被 HTTP 层截获**：自定义 opaque token 不能走 Bearer，统一使用 `X-Access-Token`（兼容 `Authorization: Token`）。
5. **JSON body 中的 record 样式字符串会被自动转成 record 值**：Custom API `api::req::body('json')` 会把形如 `"node:obj_x"` 的 JSON 字符串解析成 record 类型；因此 `fn::node::resolve` / `fn::edge::resolve` / `fn::resource::resolve` 同时接受 record 与 string，并显式校验表名前缀与存在性。
6. **`type::table()` 返回 `table` 类型而非字符串**：不能用 `type::table($v) = "node"` 做等值判断；代码用 `<string>$v` 前缀（如 `node:` / `app_user:` / `resource:`）判断。
7. **自动生成 record key 不含连字符**：`rand::uuid::v7()` 的连字符会触发 SurrealDB record ID 反引号转义（如 `node:\`obj_...\``），因此资源 object 节点和默认节点 key 使用去掉 `-` 的 UUID。
8. **多方法路由块语法**：`DEFINE API OVERWRITE '/path' FOR any PERMISSIONS FULL FOR get ... MIDDLEWARE ... PERMISSIONS FULL THEN { ... } FOR post ...;`。
9. **服务端启动建议**：`surreal start memory --bind 127.0.0.1:18000 --user root --pass root --log warn --deny-arbitrary-query record,guest`（`--deny-arbitrary-query` 用于降低误用任意查询的风险；业务表权限本身为 `NONE`）。

## 10. 扩展指南

- **新增业务资源域**：沿用 `resource` + `object` 节点 + `object -> oa` 的 1:1 模式；或新增独立业务表并在服务函数中调用 `fn::ngac::check`/`fn::resource::can_*` 判定权限。
- **新增接口**：在 `41/42/43` 中定义 `fn::api::xxx($req: object) -> object`（接收 `$req.context.ctx`），在 `50_api_routes.surql` 中用 `DEFINE API OVERWRITE` 挂载，受保护路由 middleware 链保持 `api::req::body('json'), api::res::body('json'), fn::mw::auth()`。
- **新增操作类型**：目前 `ops` 支持 `read/write/delete/manage`；如新增 `approve`，需同步扩展 `20` 中 `$op IN [...]` 校验、`30` `fn::ops::valid`、以及服务层的 op 校验。
- **调整 TTL**：access/refresh 过期时间与 `expires_in: 900` 定义在 `40_api_services_auth.surql`，修改时保持两者一致。
- **接入真实组织**：用 `/admin/groups`、`/admin/tenants`、`/admin/users` 创建租户与账号后，再通过节点/边接口按真实部门（UA）、文档域（OA）、资源目录（object）和策略类（PC）录入策略即可。