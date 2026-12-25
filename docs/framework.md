# 第一部分：主体框架建模与说明

本文档描述基于 **SurrealDB 4.0.0 + versioned SurrealKV（90 天 retention）** 的后台权限管理脚手架，包括整体架构、NGAC 决策、原生认证、类型化标签、同步事件、图缓存、`VERSION` 历史与 Custom API。样例场景与实际操作见 [example.md](example.md)。

## 1. 目标与边界

- 所有业务接口都通过 `DEFINE API` 暴露，配合自定义 middleware（`fn::mw::auth`）和 service function（`fn::api::*`）实现。
- 注册、登录和 refresh 使用原生 **RECORD access + WITH REFRESH**（JS SDK 前端）。每次登录创建一条 `auth_session`，原生 token 身份稳定对应该会话；Custom API 接受原生 Bearer JWT，通过 `$auth.user` 建立账号与 NGAC 上下文。`POST /auth/logout` 退出当前设备，`POST /auth/logout-all` 退出全部设备；原始 token 不进入业务表。
- 授权使用 **NGAC（Next Generation Access Control）** 图模型：`node` + `assign` / `assoc` / `prohibit` 三类带属性策略边，另以无属性轻量 `govern` 表达资源 object 到 OA 的固定治理关系。
- 用户向上 ASSIGN 闭包采用请求上下文 + 设备会话两级缓存；generation 和有限期到期提供同步失效，最终 ASSOC/PROHIBIT 权限决策仍实时计算。
- 提供数据驱动的类型化标签：不可变命名类型、全局标签定义、接口默认值、递归运行时校验和权限过滤 selector；不支持 `result`，基础标量是 `str / float / bool / datetime / record / range<min,max>`。
- 支持永久（`until = NONE`）与有限期（`until = 未来时间`）的授权和禁止。
- 提供决策解释（`/ngac/explain`）、完整 NGAC 图查询（`/ngac/graph`）和版本历史（`/history/:table/:id`）。
- 使用同步 `EVENT` 自动完成资源与图模型联动，并将资源、节点和策略边变更写入 `change_event` 时间线索引。
- 支持平台超管跨租户，以及集团管理员对部分跨租户资源的显式配置。
- 业务表默认 `PERMISSIONS NONE`，客户端不能直接查表；只能经 Custom API 以 definer's rights 访问。`/sql` 只用于运维导入与 bootstrap。

> 范围边界：这是可运行的后台权限管理脚手架，不包含密码找回、用户删除/改密、租户删除/停用、分页、限流、登录/IP/User-Agent 审计等生产配套；`change_event` 只覆盖策略和资源记录，不等同于完整安全审计平台。

## 2. 总体架构

```text
JS SDK: signup / signin / WITH REFRESH / revoke / invalidate
        │             Custom API: sessions / logout / logout-all
        │  Authorization: Bearer <原生 access JWT>
        ▼
原生 AUTHENTICATE: 校验会话/jti + 校验或重建会话级用户闭包
        │  $auth 指向 auth_session
        ▼
DEFINE API route (framework/surql/50_api_routes.surql)
        │  方法级 PERMISSIONS: fn::route::allow() 纯读缓存 resolver
        │  middleware:
        │    api::req::body('json') / api::res::body('json')
        │    fn::mw::auth() -> 经 $auth.user 构造 ctx，复用用户闭包
        ▼
Service function fn::api::* (40/41/42/43/44/45)
        │  helpers + 实时对象/ASSOC/PROHIBIT/PC 决策 + 标签校验
        ▼
Tables: group / tenant / node / resource / app_user / auth_session
        authz_cache_state（闭包 generation）
        assign / assoc / prohibit（带属性的经典 RELATION）
        govern（LIGHTWEIGHT）/ change_event（时间线索引）
        tag_type / tag_def / tag_interface / entity_tag / entity_interface
Synchronous EVENTs (15): 资源联动 + 变更时间线 + 缓存失效
        │
        ▼
Versioned SurrealKV: SELECT ... VERSION + retention=90d
```

- **原生认证阶段**（`DEFINE ACCESS ... AUTHENTICATE`）：先校验 online 会话、到期时间、账号/租户状态及 access jti，再调用 `fn::auth::resolve_ngac`。缓存有效时不写库；miss、generation 过期或有限期到期时才重建当前会话的内部闭包。
- **路由层**（`50_api_routes.surql`）：只声明公开 `/health` 和受保护业务路由；方法级 `PERMISSIONS` 先于 middleware 调用纯读 `fn::auth::read_ngac`，受保护路由统一使用 `api::req::body('json'), api::res::body('json'), fn::mw::auth()` 中间件链。原生 `/signup`、`/signin` 和 SDK RPC 不属于 Custom API。
- **认证中间件**（`fn::mw::auth`）：只读取 HTTP 层验证后的 `$auth`，要求它指向 `auth_session`；校验会话 online/未过期，再通过 `$auth.user` 校验账号 active、NGAC node 与租户状态。它纯读 resolver 并把 `user_closure`、统一评估时间 `authz_at` 和公开账号字段注入 `$request.context.ctx`；进入 middleware 后的路由清单、管理角色、行字段策略与资源判定不再重复执行用户 BFS。
- **服务层**（`fn::api::*`）：参数校验、认证/管理权限检查、基于请求闭包的实时 NGAC 决策、数据读写、统一响应封装。
- **NGAC 引擎**（`20_ngac_core.surql`）：ASSIGN-only 用户闭包、对象 ASSIGN/GOVERN 闭包、带 visited 集合和深度上限的 BFS、PReview 风格实时决策、解释审计。
- **数据层**（`10_schema.surql`）：应用元数据、统一策略图、业务资源和用户。
- **标签层**（`12_tag_schema.surql` + `25_tag_core.surql`）：不可变命名类型、标签定义/接口、实体标签关系、递归值校验、默认值/合并策略与 selector 权限过滤。
- **事件层**（`15_events.surql`）：8 个默认同步事件在同一事务内维护 object/govern、资源投影、删除清理和 `change_event`；成功响应不依赖后续异步任务。
- **历史服务**（`44_api_services_history.surql`）：以 `change_event` 定位版本边界，通过 `SELECT ... VERSION` 读取真实记录快照。
- **GraphQL 只读层**（`46_graphql_readonly.surql`）：三个 `AS SELECT` 视图 + 行级 `PERMISSIONS`，复用同一套 NGAC 判定；写与会话仍走 Custom API。

## 3. 文件布局与导入顺序

```text
framework/surql/
  00_bootstrap.surql          # 创建 namespace `ngac` 与 database `main`
  10_schema.surql             # 表、字段、索引、INLINE 配置与会话闭包缓存
  12_tag_schema.surql         # 类型、标签定义、接口和实体标签关系
  15_events.surql             # 同步资源事件、change_event 与缓存 generation 失效
  20_ngac_core.surql          # 用户/对象闭包、上下文决策、实时 check 与 explain
  25_tag_core.surql           # 标签 Schema/值校验、写入、权限与 selector
  30_auth_authz.surql         # RECORD access、缓存 resolver、AUTHENTICATE 与 middleware
  34_policy.surql             # 路由 / 行 / 字段三层策略表与库内校验函数
  40_api_services_auth.surql  # 身份、会话列表、当前设备与全设备登出
  41_api_services_ngac.surql  # check / explain / graph + node / edge CRUD
  42_api_services_resources.surql # 业务资源 CRUD
  43_api_services_admin.surql # group / tenant / user 开通
  44_api_services_history.surql # change_event + VERSION 历史服务
  45_api_services_tags.surql  # 标签注册、实体值、接口和 selector 服务
  46_graphql_readonly.surql   # GraphQL 只读视图、$auth 上下文与 Schema 白名单
  47_type_ddl.surql           # 原生类型（DEFINE TYPE）请求队列
  48_tag_lifecycle.surql      # 类型废弃、全量预检、迁移与审计
  50_api_routes.surql         # 41 条 DEFINE API 路由（方法级 PERMISSIONS 钩子）
  51_api_policy_routes.surql  # /auth/routes 清单与 /admin/routes|scopes|fields 配置接口

example/seed/
  10_org_and_nodes.surql      # Nova 集团、Acme/Globex 租户、节点与 ASSIGN
  20_policy_edges.surql       # ASSOC / PROHIBIT（永久、有限期、已过期证据、跨租户）
  30_users_resources.surql    # 7 个演示账号、6 个样例资源及对应 object 节点
  40_typed_tags.surql         # 10 个命名类型、13 个标签定义与 17 条标签值
  50_policy.surql             # 5 个 UI 策略、6 个管理端点、行范围与字段策略
```

导入顺序严格为：`00` → `10` → `12` → `15` → `20` → `25` → `30` → `34` → `40` → `41` → `42` → `43` → `44` → `45` → `46` → `47` → `50` → `51` → `example/seed/10` → `20` → `30` → `40` → `50`。本地/CI 均可直接运行 `python scripts/import_surql.py`（加 `--reset` 会先删除 `ngac` namespace 再导入）。各文件均为可重复执行的当前定义；`15` 必须先于业务服务和 seed 导入；`34` 必须先于 `40/41/42/50/51`，因为方法级 `PERMISSIONS` 钩子引用 `fn::route::allow`；`12/25/45` 必须先于标签样例，使 `40_typed_tags.surql` 通过正式 `fn::tag::write` 校验路径写值；`46` 必须晚于 `42/45`，因为视图权限表达式引用资源与标签读判定函数；`47` 必须晚于 `30`，其队列函数复用管理权限 helper。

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
DEFINE TABLE node SCHEMAFULL INLINE EDGES 128 INLINE REFERENCES 64;
DEFINE FIELD kind ON node TYPE string ASSERT $value IN ["user","ua","oa","object","pc"];
DEFINE FIELD name ON node TYPE string;
DEFINE FIELD tenant ON node TYPE option<record<tenant>>;
DEFINE FIELD group ON node TYPE option<record<group>>;
DEFINE FIELD sensitive ON node TYPE bool DEFAULT false;
DEFINE FIELD resource ON node TYPE option<record<resource>> REFERENCE DEFAULT NONE;
DEFINE FIELD attrs ON node TYPE object FLEXIBLE DEFAULT {};
DEFINE FIELD created_at ON node TYPE datetime DEFAULT time::now();
DEFINE FIELD updated_at ON node TYPE option<datetime>;
```

- `attrs` 使用 `TYPE object FLEXIBLE`，用于扩展自定义属性而不破坏 SCHEMAFULL。
- `INLINE EDGES 128` 缓存邻接边，`INLINE REFERENCES 64` 缓存传入的 `REFERENCE` 引用；容量是内联桶阈值而非节点度数硬上限，高程度节点会自动回退索引存储。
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

资源表配置 `INLINE REFERENCES 8`，`oa` 与 `node` 都是 `REFERENCE` 字段。创建资源时 service 只写 resource 和预分配 object ID；同步 `resource_bootstrap` 事件自动创建 object 节点与 `object -> govern -> oa`。标题/类型变化由 `resource_sync_node` 同步节点投影；删除由 `resource_cleanup` 清理策略边、轻量治理边和 object 节点。轻量边 `govern` 由事件直接创建。

### 4.4 应用用户 `app_user` 与设备会话 `auth_session`

`app_user` 是应用账号资料表，`auth_session` 是原生 RECORD access 实际返回的记录表。ACCESS 名称仍为 `app_user`，但 SIGNUP/SIGNIN 最后返回一条 `auth_session`，因此原生 access JWT 的 `ID`、SDK `$auth` 和 refresh grant subject 都稳定指向同一个会话记录。

`app_user` 字段：

- `username`（唯一索引）、`name`、`password_hash`（Argon2id，`crypto::argon2::generate` 生成，`crypto::argon2::compare` 校验）。
- `active`、`tenant`、`group`、`node`（对应 NGAC `user` 节点）。
- `login_state` 与 `last_login_at` 是账号级投影：任一会话在线则账号在线，时间为最近一次登录或 refresh。它们不代替设备级状态。
- 用户可属于多个 UA，成员关系通过 `user -> assign -> ua` 表达（支持有限期 `until`）。

`auth_session` 字段：

| 字段 | 说明 |
| --- | --- |
| `user` | `record<app_user>`，稳定的业务账号关联；`auth_session_user` 索引支撑会话列表和全设备登出 |
| `login_state` | `online/offline`，只控制当前设备会话 |
| `last_login_at` / `created_at` | 当前会话最近一次登录或 refresh 时间 / 创建时间 |
| `expires_at` | 会话到期时间，与原生 30 天 session 配置一致；refresh 时延长 |
| `logout_at` | 当前会话退出时间，未退出为 `NONE` |
| `auth_tokens` | 当前会话未过期 access token 的 `{jti, exp, revoked}` 摘要，不保存原始 access/refresh token |
| `cache_user_node` / `cache_closure` | 当前设备对应的 NGAC user 节点及其向上 ASSIGN 闭包；不包含对象闭包或最终决策 |
| `cache_generation` | 构建闭包时读取的全局结构 generation |
| `cache_built_at` / `cache_valid_until` | 构建时间与有效期；取闭包内有限 ASSIGN 的最早到期和设备会话到期的较早者 |

两张表均为 `PERMISSIONS NONE`。密码哈希、jti 摘要和内部闭包缓存不进入 `/auth/me`、`/auth/sessions`、管理员 DTO 或 GraphQL 公共字段；会话表不开启 CHANGEFEED，避免额外保留 token 元数据历史。RECORD 用户直接通过任意 SQL 调用 resolver 也受会话表权限约束，不能读取或改写其他设备的缓存。

`authz_cache_state:global` 只保存单调递增的 `generation`。它同样是 `PERMISSIONS NONE`，由同步 EVENT 在 ASSIGN 或关键结构节点变化时推进；不需要 CHANGEFEED，也不承担定时清理。缓存只含 record ID、generation 与时间，不含原始 token。

### 4.5 原生 grant 与会话关联

原生 grant 仍由 SurrealDB 管理。因为 SIGNIN/SIGNUP 返回 `auth_session`，grant subject 与 access `ID` 天然使用同一个稳定会话 ID；refresh 轮换 grant/token 时不创建新业务会话。该关联不依赖解析不透明 refresh，也不信任浏览器提交的 device ID。

JS SDK 使用 `WITH REFRESH` 获取和轮换 token 对；管理端的 grant 清理/撤销使用 `ACCESS ... PURGE` / `ACCESS ... REVOKE` 运维语句，不能通过 SurQL function 或 Custom API 间接暴露。数据库会话 offline 是即时失效判定点，当前 SDK 的 `revoke()` 负责进一步清理当前 grant。

### 4.6 策略关系表

三张表都是 `TYPE RELATION IN node OUT node ENFORCED SCHEMAFULL`，带有 `until`、`reason`、`created_at`、`created_by`：

| 表 | 方向 | 额外字段 | 语义 |
| --- | --- | --- | --- |
| `assign` | 子节点 → 父节点 | — | 策略层次归属：`user -> ua`、`ua -> ua/pc`、`oa -> oa/pc` |
| `assoc` | `ua -> oa` | `ops`（`read/write/delete/manage` 非空子集）、`group` | 允许关联（allow） |
| `prohibit` | `user|ua -> oa|object` | `ops`、`group` | 禁止（deny），只要活跃就覆盖所有允许 |

另有一张 `govern TYPE RELATION IN node OUT node LIGHTWEIGHT`，只表达固定的 `object -> oa` 资源治理关系。轻量边不带记录值，不能声明字段或事件，规范 ID 为 `[in,out]`，重复 RELATE 同一对端点幂等。需要 `until/reason/ops/created_by` 的策略关系仍保留在三张经典关系表中，不能为了轻量化丢失语义。

**有限期 / 无限期规则：**

- `until = NONE`：永久有效。
- `until > now`：在到期前有效。
- `until <= now`：对决策**无效**（过期授权/禁止都不再生效），但记录仍保留用于 `explain` 审计证据。
- API 的 `until` 支持：省略/`null` 表示永久；ISO-8601 字符串（如 `2030-01-01T00:00:00Z`）；相对时长（`+7d`、`+12h`、`+30m`、`+2w`）。过去时间或非法格式返回 400 `invalid_until`。

### 4.7 类型化标签

标签不是无约束的 `attrs` 扩展，而是数据库内的数据驱动类型系统：

| 表 | 作用 |
| --- | --- |
| `tag_type` | 不可变命名类型，`namespace + name + version` 唯一；`active / deprecated` 生命周期、replacement 和废弃审计；标签值保存 `type_ref` 和 `type_version` |
| `tag_type_migration` | 一次执行迁移的审计回执：source/target、影响行数、值映射、错误或完成状态，保留 `CHANGEFEED 90d` |
| `tag_def` | 全局标签定义，声明类型、目标表、默认值与 `replace / union / append` 合并策略 |
| `tag_interface` | 一组必需/可选标签及接口级默认值，可整体附加到实体 |
| `entity_tag` | 实体到 `tag_def` 的关系，保存校验后的值、查询投影和创建/修改人 |
| `entity_interface` | 实体到接口的关系；分离接口不会删除已经写入的标签值 |

**类型边界：**基础标量接受 `str / float / bool / datetime / record / range<min,max>`，不支持 `result`，也不开放 `int / decimal / bytes` 等其他标量；`record<app_user>` 形式会额外校验引用表名，且只接受能被服务端解析成 record 的引用。复合类型支持 `record / variant / enum / flags / union / list / option / tuple / map / alias`。命名类型只能引用已经注册的类型，注册 API 不提供类型更新，因此没有前向引用和递归类型；运行时校验深度上限为 16。

- `record` 校验必填、可选和未知字段；`variant` 使用 `{case, value?}`；`union` 必须恰好匹配一个分支。
- `option` 通过请求是否包含 `value` 区分显式 `null/NONE` 与未传值；`map` 使用字符串键。
- `float` 接受 JSON 数字（包括整数形式），根级浮点投影保存为 `value_float`。
- `datetime` 只接受 RFC 3339 时间，投影保存为 `value_time`（可建索引、可做范围 selector）；`record` / `record<table>` 保存引用本身，投影保存为 `value_ref`，不会解引用目标行。
- `range<min,max>` 是带闭区间的数值标量：两个边界都是 JSON 数字（整数或小数），写成不带空格的一个 token。取值必须是数字且落在 `[min, max]` 内，`value_kind` 记为 `range`，值投影到 `value_float`，复用 `(key, value_float)` 索引和 `gt/gte/lt/lte` selector。错误码：`expected_range`（不是数字）、`range_below_minimum`、`range_above_maximum`、`invalid_range_bounds`（min > max，在写值时才暴露）。
- 值列使用命名类型约束：`DEFINE TYPE tag_value AS string | float | bool | datetime | record | array<...> | object`，字段声明为 `TYPE option<tag_value> | null`；`value_kind` 使用枚举类型 `tag_kind`（`str / float / bool / datetime / ref / array / object / variant / none`）。这样非标签标量（`bytes`、`uuid`、`geometry` 等）在进入校验器之前就被引擎挡住，同时保留显式 `null` 与未传值的区别。
- 投影列（`value_str / value_float / value_bool / value_time / value_ref`）仍然是手写赋值，因为 4.0 的 `COMPUTED` 字段不能建索引；`value` 是唯一事实来源，投影只是可索引的影子列。
- `flags` 的 Schema 保留稳定名称和 bit 分配，值使用唯一稳定名称数组，不因此开放整数基础类型。
- 接口附加先预检所有必需项，再填默认值，避免部分写入；实体标签写入按平台/租户/集团作用域管理。
- selector 支持 `eq / exists / contains / gt / gte / lt / lte`，候选结果逐条经过实体读权限检查；资源还会调用 `fn::resource::can_read`，不是仅按 tenant 过滤。
- 标签表当前没有接入 `change_event` 或 `/history` 白名单；命名类型不可变，标签值历史不等同于 NGAC 版本历史。

**类型生命周期与迁移：**

- 类型记录永不通过 API 物理删除：`DELETE /tags/types/:id` 固定返回 405。`POST .../deprecate` 只把不可变版本标成 `deprecated`，记录操作者、时间、原因和可选 `replaced_by`；旧 `tag_type`、旧值、原生 `DEFINE TYPE` 和版本历史都保留。
- 废弃后，新的 `tag_type` 嵌套引用、新的 `tag_def` 以及普通 `fn::tag::write` 都拒绝该类型，错误为 `tag_type_deprecated`。读取实体标签和 selector 不重新检查生命周期，所以老数据不受影响；删除不再需要的实体标签仍允许。
- 若还有其他 active 命名类型递归引用待废弃类型，先返回 `tag_type_has_dependents`。必须先给依赖包建新版本或先废弃依赖包，避免迁移直接定义后留下永远不可写的复合包。
- `POST .../migrate` 支持 `dry_run` 和 `value_map`。映射仅作用于 `enum` 值、`flags` 名称、`variant.case`，payload 与其他值保持原样；目标类型必须 active 且自身没有废弃依赖。
- 执行前一次性预检所有直接引用该 source 的 `entity_tag`、`tag_def` 默认值和 `tag_interface` 默认值。任何值不满足目标 schema 都返回 422 `tag_migration_validation_failed`，不改业务数据，并记录 failed 回执。
- 预检全通过才写：同一迁移更新值与全部索引投影、重绑 `tag_def.type_ref`、更新接口默认值，并在 `entity_tag` 留下 `migrated_from / migration / migrated_at / migrated_by`。`GET .../migrate` 查询审计回执。迁移不创建新的实体标签关系，也不删除旧类型。

### 4.8 访问策略表（路由 / 行 / 字段）

NGAC 回答「这个用户对这个对象能做这个操作吗」，但后台管理系统还需要回答三个更靠近 HTTP 的问题：这个 URL 能不能进、这次查询能返回哪些行、这些列能不能读能不能写。三张策略表把这三层也做成数据（详见 §8.10）：

| 表 | 作用 |
| --- | --- |
| `route_policy` | 一条记录 = 一个 API 方法或一个前端页面；`mode` 决定放行条件，`ngac` 模式下按 `node` + `op` 走图 |
| `row_scope` | 一张表一条记录：`ngac`（逐行过图）/ `tenant` / `all` / `none` |
| `field_policy` | 一列一条记录：读角色不足时 `mask` 或 `hide`，写角色为 `none` 时写入直接 `field_forbidden` |

三张表都是 `SCHEMAFULL PERMISSIONS NONE`，只在 definer 上下文的钩子与服务函数中被读取。

## 5. NGAC 决策语义

### 5.1 闭包

```text
up_user(user) = 从 user 出发沿活跃 ASSIGN 向上可达的所有节点（含自身）
up_object(object) = 从 object 出发沿活跃 ASSIGN 与轻量 GOVERN 向上可达的所有节点（含自身）
```

- 用户闭包只跟随 `until = NONE` 或 `until > now` 的 ASSIGN；GOVERN 是资源结构治理关系，不会被当作用户权限继承。
- 对象闭包的两支图遍历合并去重；两类闭包都用带 `visited` 的 BFS 避免 DAG 多路径指数爆炸。决策深度上限 32，部分管理 helper 使用 64。
- 从闭包中按 `kind` 提取：用户侧 `ua`、`pc`；对象侧 `oa`/`object`、`pc`。
- `fn::ngac::check_with_context(ctx, object, op)` 接收请求内闭包；`fn::ngac::check_cached(subject, user, object, op)` 接收纯读 resolver 的会话闭包。两者只省去用户 BFS，后续判定与 `fn::ngac::check(user, object, op)` 完全相同。

### 5.2 两级用户闭包缓存与失效

| 层级 | 保存位置 | 生命周期与使用方 |
| --- | --- | --- |
| 请求内 | `$request.context.ctx.user_closure` + `authz_at` | `fn::mw::auth` 建立一次；管理角色、manifest、字段策略、资源列表、read/manage 回退和标签读取复用，请求结束即消失 |
| 跨请求 | 当前 `auth_session.cache_*` | 登录、refresh 和普通 Bearer 认证均可使用；路由权限钩子与 GraphQL 也可纯读命中 |

**写入与纯读路径：**

1. `fn::auth::resolve_ngac` 是唯一 writer，只由原生 `AUTHENTICATE` 在会话和 token 校验通过后调用。缓存命中只读；miss 才 BFS 并 UPDATE 当前会话。它的返回值用于认证，不会自动注入 `$request.context`。
2. `fn::auth::read_ngac` 不执行任何写操作。方法级路由 `PERMISSIONS`、middleware 和 GraphQL 分别调用它；miss 时仍计算正确的实时闭包，只是不持久化，因此权限调用链没有副作用，不经过 middleware 的 GraphQL 也不会沿用失效闭包。
3. 请求级 L1 从 middleware 才开始：它根据自己的纯读 resolver 结果显式构造 `ctx.user_closure/authz_at`，服务函数随后复用。路由先于 middleware，不能读取这个尚未建立的 ctx；正常请求中两者复用 AUTHENTICATE 已维护的 L2，因而都不再做用户 BFS。若图在认证后发生竞态变化，各自 miss 时会现场重算，权限正确性不依赖上下文传递或 middleware 写缓存。
4. resolver 要求 RECORD 调用主体与 `$auth` 会话一致；`auth_session` 的 `PERMISSIONS NONE` 继续阻止任意 SQL 读取或改写会话。`/auth/me` 与 `/auth/sessions` 只返回显式安全投影，不返回 `cache_*` 或内部 `ctx`。

**命中条件与失效：**

- 缓存用户节点必须等于 `$auth.user.node`，generation 必须等于 `authz_cache_state:global.generation`，`cache_valid_until > now`，闭包非空且首元素是当前 user 节点。
- ASSIGN 的 CREATE/UPDATE/DELETE 会同步递增全局 generation；user/UA/PC 节点删除或 kind 改变也会失效。资源清理事件间接删除 ASSIGN 同样经过这条同步路径。
- 对缓存闭包内涉及的活跃有限 ASSIGN（边的 `in/out` 均在闭包内）取最早 `until`，用它缩短 `cache_valid_until`；没有更早到期边时以设备 `expires_at` 为界。这是保守边界：即使存在其他永久路径，也只会提前重建，不会延后失效。有限成员关系到期的下一次请求自然 miss，不依赖 TTL worker。
- 当前设备登出与全设备登出会清空对应会话的全部 `cache_*`。offline 会话即使保留旧原生 grant，也不能复用旧闭包。
- 当前采用保守的全局 generation：任意 ASSIGN 或关键结构变化都会使所有设备闭包失效。它优先保证正确性，命中率和更细粒度失效不作为权限正确性的前提。

**缓存边界：**只复用用户向上 ASSIGN 闭包。账号/会话/租户状态、路由/行/字段策略、对象 ASSIGN/GOVERN 闭包、活跃 PROHIBIT、活跃 ASSOC、PC 覆盖和最终 allow/deny 都在当前请求实时读取。新增或删除禁止不需要重建用户闭包，也会在下一次决策立即生效。

### 5.3 `check` 决策流程（`fn::ngac::check`）

输入：`user_node: record`、`object_node: record`、`op ∈ {read, write, delete, manage}`。

1. 校验 user/object 节点存在；否则 `no_user_node` / `no_object_node`（fail-closed）。
2. 获取已验证的用户闭包（缓存命中或现场计算），并实时计算对象闭包，提取：
   - `user_attributes`：用户侧可达 UA
   - `object_attributes`：对象侧可达 OA（含 object 自身）
   - `required_pcs`：对象侧可达 PC
3. 若无可达 UA → `no_user_attribute`；若无可达 OA → `no_object_attribute`；若 `required_pcs` 为空 → `object_not_governed`（无 PC 治理则拒绝）。
4. **Deny 优先**：查找 `prohibit`，条件为活跃、`in ∈ user_closure`、`out ∈ object_closure`、`op ∈ ops`。命中即返回 `prohibition`；完整阻塞证据由 `explain()` 计算。
5. 查找活跃 `assoc`：`in ∈ user_closure`、`out ∈ object_closure`、`op ∈ ops`。没有则 `no_association`。
6. 计算覆盖 PC：`covered_pcs = ⋃ pcs_of(assoc.out)`。实现把所有活跃关联头 OA 作为起点执行一次多源 BFS，共享 visited 与同一个 `evaluated_at`，保留最短深度语义，不再为每个 OA 分别递归求闭包。
7. 若 `required_pcs` 全部被覆盖 → 允许；否则返回 `pc_not_covered`，`blocking` 中列出缺失 PC。

普通 `fn::ngac::check()` 只返回 `allowed / reason / op / user_node / object_node / evaluated_at`；完整闭包、过期证据和阻塞点只在 `fn::ngac::explain()` 中计算。递归函数显式传递同一个时间戳，避免多层读取时间和到期边界漂移。

> 设计要点：PC 覆盖不足用于防止“对象被额外挂在更严格 PC 分支下，却只通过父级 OA 的关联访问”。样例中 `oa_acme_restricted` 同时挂在 `oa_acme_general` 与 `pc_acme_restricted` 下：普通成员关联只到 `oa_acme_general`，覆盖 `pc_acme`，缺少 `pc_acme_restricted`，因此被拒；管理员显式关联 `oa_acme_restricted` 时，其关联头 OA 同时可达两个 PC，才能通过。

### 5.4 `explain` 审计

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

### 5.5 `graph` 图审计

`GET /ngac/graph[?tenant=<slug>]` 返回 `nodes`、`external_nodes`、`assign`、`assoc`、`prohibit`、`govern` 及 `counts`/`scope`：

| 调用者 / 参数 | 作用域 |
| --- | --- |
| 平台超管，不传 `tenant` | `scope.type = "all"`：全库所有租户/集团的完整图 |
| 平台超管 / 租户管理员 / 该租户所属集团管理员，传 `tenant=slug` | 该租户内部节点 + 该租户所属集团的集团级节点（`tenant = NONE AND group = tenant.group`）+ 与这些节点相连的跨边界外部节点和边 |
| 集团管理员（非租户管理员），不传 `tenant` | `scope.type = "group"`：该集团拥有的集团级节点 + 与它们相连的跨边界外部节点和边 |
| 租户管理员，不传 `tenant` | 默认按自己的主租户作用域返回 |
| 普通用户 | 403 |

`/ngac/nodes` 与 `/resources` 列表接口同样受作用域与 NGAC 过滤：平台超管默认看全部（`?tenant=` 可限定租户）；租户管理员默认看本租户 + 所属集团共享范围；集团管理员看本集团范围。

### 5.6 版本历史与审计边界

`GET /history/:table/:id[?at=<RFC3339>]` 支持 `resource`、`node`、`assign`、`assoc`、`prohibit`。返回：

- `revisions`：来自 `change_event` 的 CREATE/UPDATE/DELETE 时间线，每项含事件时间和建议读取边界 `snapshot_at`。
- `current`：当前记录；已删除时为 `NONE`。
- `snapshot`：指定 `at` 时通过 `SELECT ... VERSION` 读取的历史状态；不传 `at` 时读取历史列表生成时的最新版本。
- `revisions[].at` 与 `snapshot_at`：各次事件时间和实际用于版本读取的时间，避免把“事件时间”误当成“提交后的版本边界”。

事件发生在事务提交之前，因此实现不使用固定的 `+1ms/+1ns` 猜测偏移：第 N 次变更后的状态在第 N+1 次事件时间读取，最新变更在历史列表生成时间读取。删除前的 ASSIGN 等边也可用相同方式追溯。历史接口按记录 tenant/group 实施审计权限，普通成员和跨租户管理员均不能借版本读取越权。轻量 `govern` 不支持字段与事件，其生命周期由 resource/node 时间线覆盖，因此不在历史表白名单内。

## 6. 认证设计

### 6.1 原生 RECORD access + WITH REFRESH

- `30_auth_authz.surql` 定义 `DEFINE ACCESS app_user ... WITH REFRESH`，access 15 分钟，grant/session 30 天；SIGNUP/SIGNIN 返回 `auth_session`，所以 `$auth` 是稳定会话而非账号资料行。
- 现有 seed 用户的 `password_hash` 可直接用于原生 SIGNIN；SIGNUP 块使用 Argon2id 哈希密码，先创建 `app_user`、NGAC user node 和默认 `ua_acme_member` ASSIGN，再创建第一条会话。每次 SIGNIN 校验密码后创建独立会话。
- JS SDK 调用 `signup()` / `signin()`，通过 `auth` 事件跟踪自动续期后的 token 对；业务数据、会话查询和数据库登出调用 Custom API。refresh 只轮换 token/grant，不新增 `auth_session`。
- HTTP 层先验证原生 Bearer JWT，`AUTHENTICATE` 再校验会话 online/未过期、账号 active 与 access `jti`。首次见到的 jti 表示原生登录或 refresh 刚签发了 token：追加 `{jti, exp, revoked:false}`、清理过期摘要，并更新会话和账号投影的 `last_login_at`。普通 API 请求不重复更新时间，但会通过 `resolve_ngac` 校验缓存并在失效时重建。
- `POST /auth/logout` 只把 `$auth` 对应的会话置为 `offline`，撤销其未过期 jti、清空闭包缓存，并按其他会话状态重算账号级在线投影。当前设备的 access 与 refresh 立即失效，其他在线设备不受影响。
- `POST /auth/logout-all` 把 `$auth.user` 下全部会话置为 offline、撤销各自 jti 并清空闭包缓存。其他设备的原生 grant 即使未由当前 SDK 显式 revoke，也会因 AUTHENTICATE 拒绝 offline 会话而不能 refresh。
- 两种前端封装都在数据库状态变更后调用原生 `revoke()` 撤销当前 refresh grant，再 `invalidate()` 清理 SDK 连接。重新登录创建新会话，不会复活旧会话或旧 jti；原始 access/refresh token 永不入库。

### 6.2 Bearer 传输与 grant 运维

Custom API 请求只使用 `Authorization: Bearer <原生JWT>`。SurrealDB HTTP 层先完成认证，`AUTHENTICATE` 和 middleware 再使用 `$auth` 对应的 `auth_session` 及其 `$auth.user` 账号，不会把原始 token 当业务数据保存。

- `GET /auth/me` 返回公开 `context`、安全投影后的 `user`、当前 `session` 与 `routes`；账号和会话投影只包含必要字段，不暴露 `auth_tokens`、密码哈希、`cache_*`、`user_closure` 或 `authz_at`。
- `GET /auth/sessions` 只查询 `$auth.user` 的会话，按创建时间倒序返回脱敏 DTO，并标记 `current` 与 `active`，不能跨账号枚举。
- 原生 grant 的清理和撤销通过 SurrealDB `ACCESS ... PURGE` / `ACCESS ... REVOKE` 运维语句处理；前端只调用 SDK `revoke()`，不接触这些管理语句。
- `fn::mw::auth` 校验会话、账号 active/node/tenant 并建立 NGAC 上下文；`AUTHENTICATE` 负责会话 online/offline、会话过期和 jti 撤销，职责互不替代。

### 6.3 受信任上下文 `ctx`

`fn::mw::auth` 注入到 `$request.context.ctx` 的字段：

```json
{
  "session_id": "auth_session:⟨本次登录的会话ID⟩",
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
  "user_closure": ["node:u_alice", "node:ua_acme_member", "..."],
  "authz_at": "2026-12-26T00:00:00Z"
}
```

- 上述 JSON 是 middleware 的内部请求上下文。`/auth/me` 对 `context` 使用显式公开投影，只返回账号、租户和角色等安全字段；`user_closure` 与 `authz_at` 仅供数据库内部服务函数使用。
- `platform_admin` 从当前有效的 `user_closure` 判断是否可达 `node:ua_platform_superadmin`；generation/到期失效规则见 §5.2，不依赖可伪造的 token claim。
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

### 8.1 路由清单（41 条 `DEFINE API`）

前缀：`/api/ngac/main`。**每个方法级块都带 `PERMISSIONS WHERE fn::route::allow('<key>')`**，路由身份（`api:<method>:<path>`）在定义处写死——因为 `$request` 里没有 path/uri，全局 middleware 看不到路由身份。

**公开**

| 方法与路径 | 说明 |
| --- | --- |
| `GET /health` | 健康检查 |

**需要 `Authorization: Bearer <原生JWT>`**

| 方法与路径 | 权限/说明 |
| --- | --- |
| `GET /auth/me` | 返回 `context`、安全账号投影、当前会话投影与 `routes` 清单 |
| `GET /auth/sessions` | 返回本账号的脱敏会话列表，标记 `current/active` |
| `POST /auth/logout` | 当前会话置为 offline 并撤销其未过期 access jti；前端再执行原生 refresh grant 撤销与连接清理 |
| `POST /auth/logout-all` | 本账号全部会话置为 offline 并撤销各自 access jti；其他设备的 access/refresh 也立即失效 |
| `GET /auth/routes` | 当前调用者的 UI / API 清单（`route_policy` + NGAC 图裁剪结果），前端路由据此渲染 |
| `GET /admin/routes`、`POST /admin/routes` | 路由策略列表 / upsert，仅平台超管 |
| `GET /admin/scopes`、`POST /admin/scopes` | 行范围策略列表 / upsert，仅平台超管 |
| `GET /admin/fields`、`POST /admin/fields` | 字段策略列表 / upsert，仅平台超管 |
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
| `POST /resources` | 创建资源 `{title, content?, kind?, oa, tenant?, group?}`，由同步事件创建 object 节点和 `object->oa` GOVERN；要求对 OA 有 manage 权限或对 OA 有 write 权限 |
| `GET /resources/:id` | 读资源；需 `read` 或 `manage` |
| `PATCH /resources/:id` | 改资源；需 `write` 或 `manage` |
| `DELETE /resources/:id` | 删资源并由同步事件清理 object 节点/相关边；需 `delete` 或 `manage` |
| `GET /search?q=&tenant=&limit=` | `q` ≥ 2 字符，`limit` 1–50；先按作用域跑 BM25 检索，再对每条命中执行 NGAC 读权限过滤 |
| `GET /history/:table/:id[?at=RFC3339]` | 资源、节点或策略边的 `change_event` 时间线和 `VERSION` 快照；按记录作用域要求审计权限 |
| `GET /tags/types`、`POST /tags/types` | 已认证用户可读类型；平台超管注册不可变类型版本 |
| `GET /tags/definitions`、`POST /tags/definitions` | 标签定义读取 / 平台注册；定义可按 `table` 过滤 |
| `GET /tags/interfaces`、`POST /tags/interfaces` | 接口读取 / 平台注册必需项、可选级默认值 |
| `GET /tags/entity/:table/:id` | 读取单个实体的标签和接口，先检查实际实体可读性 |
| `PUT /tags/entity/:table/:id/:key` | 递归校验并写入标签；支持定义级合并策略和显式 `null`；`union` 合并会先去重再校验 |
| `DELETE /tags/entity/:table/:id/:key` | 删除单个标签值，不删除全局定义 |
| `POST /tags/entity/:table/:id/interface` | 必需项预检后附加接口并物化默认值 |
| `DELETE /tags/entity/:table/:id/interface/:interface` | 分离接口，保留已有标签值 |
| `POST /tags/query` | `{key, op, value?, table?, case?, limit?}` selector；逐条做实体读权限过滤 |
| `POST /admin/groups` | 平台超管创建集团及 bootstrap 节点（PC/UA all/UA admin/OA shared + 初始 ASSIGN/ASSOC） |
| `GET /admin/tenants` | 按调用者角色返回全部/集团/本租户列表 |
| `POST /admin/tenants` | 平台超管创建租户及 bootstrap 节点（PC/UA all/UA admin/UA member/OA root + 初始边 + 超管 assoc） |
| `POST /admin/users` | 平台超管 / 租户管理员 / 集团管理员在权限范围内创建应用用户，分配 UA（支持 `uas` 数组） |
| `GET /admin/types/requests` | 原生类型请求列表：超管全量，租户/集团管理员仅本作用域，普通成员 403 |
| `POST /admin/types/requests` | 提交 `DEFINE TYPE` 请求：body 为结构化 spec（`scalar`/`enum`/`record`/`array`/`option`/`set`/`union`/`object`，≤8 层），由库内 `fn::ddl::render_spec()` 渲染；拒收自由文本，重复 pending 返回 409 |
| `POST /admin/types/requests/:id/approve`、`.../reject` | 仅平台超管可决策，记录审批人与备注 |

### 8.2 统一响应与错误码

成功：

```json
{ "ok": true, "data": { "...": "..." } }
```

失败：

```json
{ "ok": false, "error": { "code": "pc_not_covered", "message": "...", "details": { ... } } }
```

常见 HTTP 状态：200（OK）、201（创建）、400（参数/格式/策略对非法）、401（原生认证失败/过期）、403（认证通过但无权限/作用域不允许）、404（节点/边/资源/租户或路由不存在）、409（重复、节点被引用、受保护节点）、500（未预期异常）。

常见错误码包括：`unauthorized`、`account_unavailable`、`account_not_provisioned`、`tenant_unavailable`、`tenant_suspended`、`invalid_body`、`invalid_op`、`invalid_kind`、`invalid_node_id`、`node_not_found`、`node_exists`、`node_in_use`、`protected_node`、`invalid_assign_pair`、`invalid_assoc_pair`、`invalid_prohibit_pair`、`invalid_ops`、`invalid_until`、`edge_exists`、`edge_not_found`、`would_cycle`、`resource_not_found`、`invalid_title`、`oa_required`、`oa_scope_mismatch`、`scope_required`、`scope_mismatch`、`forbidden`、`invalid_history_table`、`invalid_record_id`、`invalid_timestamp`、`history_not_found`、`invalid_slug`、`group_exists`、`tenant_exists`、`username_exists`、`invalid_username`、`invalid_password`、`invalid_uas`、`invalid_ua`。

### 8.3 资源创建与权限

- 资源必须指定一个 `kind = "oa"` 的治理 OA 节点。
- 租户资源：OA 必须属于同一租户；集团资源（`tenant = NONE`）：OA 必须是同一集团的集团级 OA（`tenant = NONE AND group = 目标集团`）。
- 创建权限：`can_manage_node(ctx, oa_node)`（平台超管/对应租户或集团管理员）**或** NGAC `fn::resource::can_write_ctx(ctx, oa_node)`（对 OA 的 write/manage 允许）。因此普通成员若对 OA 有 write 权限也可以创建资源，但不能删除（除非有 delete/manage）。
- 列表不返回未授权资源：`resource_list` 先按作用域取候选，再对每条资源调用 `fn::resource::can_read_ctx`（`read` 或 `manage`）；同一资源的 read 与 manage 回退共享请求闭包，对象和策略边仍实时读取。

### 8.4 同步事件、缓存与版本存储

`15_events.surql` 包含历史捕获、缓存 generation 递增两个函数和 8 个同步事件：

| 事件 | 职责 |
| --- | --- |
| `resource_bootstrap` | CREATE resource 后创建 object 与 `object -> govern -> oa` |
| `resource_sync_node` | 标题/类型变化同步 object 投影 |
| `resource_cleanup` | 删除资源的三类策略边、govern 和 object |
| `node_change_event` | 捕获 node CREATE/UPDATE/DELETE；user/UA/PC 删除或 kind 变化同步失效用户闭包 |
| `resource_change_event` | 捕获 resource CREATE/UPDATE/DELETE |
| `assign_change_event` | 捕获 ASSIGN 变更，并在 CREATE/UPDATE/DELETE 后同步推进全局 generation |
| `assoc_change_event` / `prohibit_change_event` | 捕获允许/禁止变更；不推进用户闭包 generation，因为最终决策实时读取这些边 |

所有授权关键事件均保持默认同步语义，没有使用 `ASYNC`；API 成功即表示图联动、时间线和需要的缓存失效已在同一事务中完成。缓存没有固定短 TTL，也不依赖后台清理保证权限正确。版本历史必须启动 `surrealkv://...?versioned=true&retention=90d`；SurrealDB 4.0.0 的 memory/SurrealMX 不提供本实现所需的 `VERSION` 读取。`retention=90d` 让 SurrealKV 在 compaction 时回收超过 90 天的历史版本，`0` 表示永久保留；它不是普通表 TTL，也不会自动删除 `change_event` 行。内联配置只优化常见低/中度节点的局部访问，超桶自动回退，不保证每次查询都命中缓存，也不等于全局性能基准。

### 8.5 GraphQL 只读层

Custom API 适合写操作和需要 middleware 的受信任上下文；查询侧若只做"按条件取列表 / 聚合 / 分页"，GraphQL 能省掉一批路由和服务函数。`46_graphql_readonly.surql` 因此只增加只读能力，不改变写路径。

**为什么用视图而不是函数白名单**：4.0.0 接受 `DEFINE CONFIG GRAPHQL ... FUNCTIONS INCLUDE fn::x`，但不会把 `fn::*` 投影成字段；只声明函数时 Schema 生成直接报 `Object Query must define one or more fields`。表会被投影，而 `AS SELECT` 建的表只生成查询字段（`gqlResources`、`gqlResource(id:)`、`gqlResources_aggregate`、`gqlResourcesConnection`），写入恒为 `FOR create, update, delete NONE`。

| 项目 | 实现 |
| --- | --- |
| Schema 白名单 | `DEFINE CONFIG OVERWRITE GRAPHQL TABLES INCLUDE gql_resource, gql_node, gql_entity_tag FUNCTIONS NONE` |
| 调用者上下文 | `fn::gql::principal()` / `fn::gql::ctx()` 只从 `$auth` 重建账号与租户字段，并通过纯读 `fn::auth::read_ngac` 携带 `user_closure / authz_at`；拒绝 disabled 账号、无 NGAC node 账号和 suspended 租户 |
| 资源行 | `fn::gql::can_read_resource` → `fn::resource::can_read_ctx`（read 或 manage），复用 principal 闭包 |
| 策略节点行 | 自身 node 直通；其余 `fn::authz::can_read_policy_node`（平台超管 / 租户管理员审计范围 / 集团管理员） |
| 标签行 | `fn::gql::can_read_entity` → `fn::tag::can_read_ctx`，复用 principal 闭包 |
| 投影形态 | record 引用与时间戳在视图中转成字符串，GraphQL 类型保持标量，客户端无需解析 record |

两条实现细节：

1. **视图权限里的函数仍按定义者上下文执行**。基础表保持 `PERMISSIONS NONE`，但权限表达式调用的 `fn::*` 属于已定义函数，能继续遍历 `node / assign / assoc / prohibit / govern`；客户端直接 `SELECT * FROM node` 得到空集。这是把 NGAC 判定放进行级权限的前提。权限调用链必须无副作用，所以这里只调用 `read_ngac`，缓存 UPDATE 由原生 `AUTHENTICATE` 完成；RECORD 用户直接经任意 `/sql` 调用 resolver 仍会失败关闭，不能借此读写 `auth_session`。`scripts/graphql_test.py` 会同时验证"能看到该看的"、"看不到不该看的"以及跨会话缓存隔离。
2. **视图行 id 是 `<view_table>:<source_key>`**，因此不能拿 `$this.id` 直接当源记录；`fn::gql::node_from_view` 用 `record::id()` 取回 key 再重建 `node:<key>`，`$this.node` / `$this.entity` 这类投影字段则直接归一化为 record。

**运行时前提**：4.0 把 `/graphql` 计入 record 用户的可执行查询能力。`--deny-arbitrary-query record,guest`（加固预设）下 record 用户访问 `/graphql` 返回 `403 The HTTP route 'graphql' is forbidden`；要开放只读查询需改成 `--deny-arbitrary-query guest`（只读查询预设）。基础表的 `PERMISSIONS NONE` 始终拦住直接读表。由于高权限 `ext::ngac_ddl` 不应与 RECORD 任意 `/sql` 共存，GraphQL 只读验证实例不安装该扩展，也不承担 DDL 管理；但导入包含 `ext::` 函数体的框架仍需 `--allow-experimental surrealism` 打开解析能力，无需 bucket、BINDINGS 或 `--allow-net`。CI 用独立的 `graphql` 作业在 18003 验证查询，加固作业仍验证"客户端只能走 Custom API"的边界。

**成本**：行级谓词按行求值。`gql_resource` 与 `gql_entity_tag` 使用 `fn::gql::principal()`，`gql_node` 使用完整 `fn::gql::ctx()`；三者都复用会话级用户闭包，避免每行重复用户 BFS，但仍需读取 principal 并实时判断对象和策略边。视图查询应配合 `where` / `limit` / 游标分页，不建议无过滤全量拉取。缓存减少图遍历，不消除行级权限求值成本。

### 8.6 原生类型（`DEFINE TYPE`）与唯一 WASM 执行通道

`47_type_ddl.surql` 把运行时建类型做成申请、超管审批、同步执行三段式。实际 DDL 只能经 `ext::ngac_ddl::apply_type()`，由数据库级 `EDITOR` 身份回连本实例 `/sql` 完成；没有第二执行器或手工审批通道。

队列的三个阶段是：

1. **登记**：`POST /admin/types/requests`（平台超管、租户管理员、集团管理员）。名称必须匹配 `^(t_|g_|tag_)[a-z0-9_]{1,60}$`；请求体是结构化 spec，不是 SurrealQL 文本。

   | spec 形态 | 请求片段 | 渲染出的类型表达式 |
   | --- | --- | --- |
   | `scalar` | `{kind:"scalar", name:"string"}` | `string` |
   | `enum` | `{kind:"enum", cases:["low","high"]}` | `'low' \| 'high'` |
   | `record` | `{kind:"record", table:"resource"}` | `record<resource>` |
   | `array` / `option` / `set` | `{kind:"array", item:{…}}` | `array<T>` / `option<T>` / `set<T>` |
   | `union` | `{kind:"union", items:[{…},{…}]}` | `T \| U` |
   | `object` | `{kind:"object", fields:{code:{…}, stage:{…}}}` | `{ code: string, stage: 'low' \| 'high' }` |

   `fn::ddl::spec_error()` 递归校验嵌套、标识符、字段数量、union/case 数量和深度，`fn::ddl::render_spec()` 稳定渲染（object 键按字典序）。
2. **审批**：`POST /admin/types/requests/:id/approve|reject` 只允许 `platform_admin`。批准先记录 `approved_by / approved_at / decision_note`，驳回只写 `rejected`，不会执行扩展。
3. **同步落库**：批准立即调用 `fn::ddl::apply_one(ctx, id)` → `ext::ngac_ddl::apply_type(name, body)`。WASM 再次完整解析类型文法，然后以数据库级 `ngac_ddl_editor` 的 Basic Auth 回连同一实例 `/sql`，只执行一条 `DEFINE TYPE OVERWRITE`。成功返回 `applied`；失败返回 `502 ddl_extension_apply_failed` 并持久化 `failed / error`。手工 spec 与事件自动登记的 `tag_type` 枚举请求共用这一条通道。

#### 数据库级最小权限代理

执行链路由以下边界共同约束：

1. 安装器生成随机密码的数据库级 `ngac_ddl_editor`，角色为 `EDITOR`。它能执行本数据库类型 DDL，但不能管理 IAM 用户，也不能跨数据库。
2. 随机凭据保存在 `PERMISSIONS NONE` 的 `extension_secret:ngac_ddl`。ABI 5 BINDINGS 只保存从该记录读取用户名和密码的 SELECT 表达式，`INFO FOR DB` 不展开密码字面量。
3. 服务端允许 `--allow-experimental surrealism`、受控 bucket 目录和唯一 loopback target；扩展 definition 再开放 `http::post` 与同一个 target。
4. WASM 递归下降解析 name/body，覆盖 renderer 的 scalar、enum、record、array、option、set、union、object 全部词汇。出现多余 token、第二条语句、非法空格、坏泛型或未知类型时返回 `ERR`，不发 HTTP。
5. 校验通过后才经宿主 `http::post` 发起数据库 EDITOR `/sql` 请求，并递归检查所有响应 `status` 都为 `OK`。返回值统一为 `OK <statement>` 或 `ERR <reason>`，使 SurQL 能同步写回成功/失败状态。
6. 扩展只导出安装健康检查 `add()` 和业务函数 `apply_type()`；不导出任意 SQL 或查询能力。`CAPABILITIES` 只保留 `write/http::post/net`，并设置 16 MiB 内存和 10 秒超时。

**一致性边界**：扩展 `/sql` 是独立 HTTP 事务，DDL 已提交后，调用者后续失败不能回滚它。若回执没有完成、请求停在 `approved`，可对同一个 approve API 重试；重试仍调用 `apply_type`，并通过 `DEFINE TYPE OVERWRITE` 保证幂等。

落库链路的 SurQL 与扩展函数分工如下：

| 函数 | 作用 |
| --- | --- |
| `fn::ddl::scalars()` | spec 标量白名单 |
| `fn::ddl::spec_error(spec, depth)` | 递归校验形态、深度、标识符、字段名和枚举 case |
| `fn::ddl::render_spec(spec, depth)` | 稳定渲染类型表达式 |
| `fn::ddl::spec_statement(name, spec)` | 名称 + spec → `{ error, body, statement }` |
| `fn::ddl::request / list / decide` | 申请、作用域列表、超管审批与同步执行 |
| `fn::ddl::check(name, body)` | 名称、长度、控制字符与语句分隔符初检 |
| `fn::ddl::render(name, body)` | 生成唯一的 `DEFINE TYPE OVERWRITE ...` 语句 |
| `fn::ddl::enum_body(body)` | 自动枚举请求的机器文法校验 |
| `fn::ddl::built_statement(row)` | spec 重新渲染或机器枚举校验，生成执行输入 |
| `fn::ddl::pending(limit)` | 预览尚未完成的 `approved` 请求，不执行它们 |
| `fn::ddl::apply_one(ctx, id)` | 再次验证平台超管，调用扩展并写 `applied/failed`、`applied_definition`、`applied_via=extension` |
| `ext::ngac_ddl::apply_type(name, body)` | WASM 完整文法校验 + 数据库 EDITOR `/sql` 代理；唯一实际 DDL 执行器 |

`scripts/install_extension.py` 负责部署数据库 EDITOR、受保护凭据、扩展、bucket、表达式 BINDINGS 和最小能力。扩展缺失或执行失败时，审批返回 `502 ddl_extension_apply_failed` 并保存 `failed` 回执。

`scripts/e2e_test.py` 验证审批同步落库、复合类型、注入拒绝、失败回执、自动枚举和重试边界；`scripts/verify_extension.py` 在独立 probe 实例验证数据库 EDITOR 的 IAM/跨库负例、INFO 秘密保护、无任意 SQL 导出和完整类型文法。`scripts/validate_types.py` 校验 spec renderer、扩展执行函数、原生会话配置和成功回执的 `applied_via=extension`。

`type_ddl_from_tag_type` 事件在注册 `kind = "enum"` 的命名类型时只登记一条候选，不直接建类型。平台超管审批后仍由同一个扩展同步落库，随后可通过 `enum::values(name)` 读取顺序枚举。

扩展运行构件的落地顺序是：

1. 服务端带 `--allow-experimental surrealism` 启动，并用 `SURREAL_BUCKET_FOLDER_ALLOWLIST=<目录>` 放行 file bucket；回连目标同时由服务端 `--allow-net` 和 extension `CAPABILITIES.net` 授权。安装器按实际 URL 生成单一网络授权。
2. 用 `wasm32-wasip2` 构建 guest。`extensions/probe/build.ps1` 完成编译、组件层 `init` 导出剥离、validate 和 `.surli` 打包；`target/`、`pkg/`、`dist/` 均为忽略的本地产物。CI 与 Pages 使用 `Cargo.lock`、Rust stable 和固定版本 wasm-tools 从源码现场构建，不依赖开发者机器上的归档。
3. `scripts/install_extension.py` 重算 `sha256(MANIFEST)`，以 `UNSIGNED` 开发模式定义 `ext::ngac_ddl`，并注入 ABI 5 表达式 BINDINGS。生产应使用签名归档、受控 secret 管理和供应链审查。
4. 业务实例必须保持 `--deny-arbitrary-query record,guest`。GraphQL 只读验证实例不安装 DDL 扩展。

数据库 EDITOR 参数、受保护凭据和扩展管理接口都不暴露给前端。路由/行/字段策略由 `fn::route::allow()` / `fn::row::visible()` / `fn::field::project*()` 在库内执裁，扩展只承担受限 DDL 执行。

授权使用 NGAC：`fn::ddl::can_request` 复用 `fn::authz::is_tenant_admin` / `is_group_admin` 与 `ctx.platform_admin`；`fn::ddl::visible` 决定列表可见范围，审批直接复用同一套 NGAC 管理判定。

### 8.7 全局 API middleware 与库级常量

`50_api_routes.surql` 顶部有一条 `DEFINE CONFIG OVERWRITE API`，给全部 41 条路由统一挂了 `api::timeout(15s)` 和 CORS 响应头（`Access-Control-Allow-Origin / -Headers / -Methods`）。端点自己的 `MIDDLEWARE` 会在这条全局配置之上叠加，因此 `fn::mw::auth()` 仍然逐路由执行；`/health` 与浏览器预检（`OPTIONS`）落在各路由的 `FOR any PERMISSIONS FULL` 上，不受登录门槛影响。

`20_ngac_core.surql` 顶部用 `DEFINE PARAM` 定义库级常量：`$ngac_ops`（`read/write/delete/manage`）和 `$max_nesting_depth`（16）。op 词表与嵌套深度集中在一处定义，NGAC 校验函数统一引用这些参数。

`scripts/validate_data.py` 除了原有的一致性断言，还对 6 条热点查询跑 `EXPLAIN` 并要求命中声明索引（`assign_out`、`assoc_in`、`prohibit_out`、`resource_tenant`、`node_kind`、`entity_tag_key`），且计划中不得出现 `TableScan`。这是权限系统里最容易悄悄退化的部分：少一个索引，CI 立刻红。

### 8.8 变更流：`CHANGEFEED` 与 `SHOW CHANGES`

七张审计相关表声明了 `CHANGEFEED 90d INCLUDE ORIGINAL`：`resource`、`node`、`assign`、`assoc`、`prohibit`、`app_user`、`entity_tag`。保留期与 `retention=90d` 对齐，`INCLUDE ORIGINAL` 才让 4.0.0 记录**旧值**：

| 动作 | 变更记录形状（4.0.0 实测） |
| --- | --- |
| 创建 | `{update: {整行}}` |
| 更新 | `{current: {改后整行}, update: [{op:"replace", path:"/n", value:<旧值>}, ...]}` |
| 删除 | `{delete: {id, original: {删前整行}}}` |
| DDL | `{define_table: {...}}`、`{define_field: ...}` 等 |

**它替代不了 `change_event`，也不该替代**，三条硬约束都是实测结论：

1. `SHOW CHANGES` 不能出现在 `DEFINE FUNCTION` 体内（`Parse error: Unexpected token CHANGES`），也不能出现在 `DEFINE API ... THEN` 块里（`Unexpected token FOR`）。它只能在 root/owner 的 `/sql` 顶层执行，因此**无法挂到受 NGAC 保护的接口后面**。
2. 变更记录里没有 actor、tenant、group。`/history` 的授权判定依赖这三者（“租户管理员才能看本租户记录的审计”），而变更流只知道“这一行变了”。
3. 变更流按表/库顺序追加，按记录 id 检索要全表扫；`change_event` 有 `(target, at)` 索引，正好补这个位置。

所以分工是：`change_event` 是**接口可见的业务时间线**（谁、哪个作用域、什么动作，供 `/history` 授权与展示），`CHANGEFEED` 是**只有运维能读的取证层**（字段级旧值、删除前整行、单调 versionstamp，可回放）。`scripts/validate_changes.py` 把这两层的关系钉在 CI 里：表定义必须带 `CHANGEFEED ... INCLUDE ORIGINAL`、样例写入必须真的进流、并用一次性探针表验证「更新记旧值、删除留整行」。日常读取用 `scripts/show_changes.py --table resource --limit 20`，支持 `--since <versionstamp|RFC3339>` 与 `--record`。

### 8.9 全文检索：单列投影 + BM25

`GET /search?q=` 建在 `resource.search_text` 上，一个 `DEFINE ANALYZER ngac_text`（`TOKENIZERS class, camel` + `FILTERS lowercase, ngram(2,2)`）配一个 `FULLTEXT ... BM25(1.2,0.75)` 索引。三个实现约束：

- **4.0.0 只接受单列 `FULLTEXT` 索引**（多列报 `Expected one column, found 2`），所以标题与正文通过原生存储型 `VALUE title + ' ' + content` 投影进 `search_text`。创建和更新由引擎同步维护，服务函数不重复赋值，也不需要 EVENT UPDATE 制造第二条变更时间线；`validate_data.py` 同时断言字段定义和实际值。
- **CJK 需要 ngram**：`class` 分词器把连续中文当一个 token（`财务手册` 是一个词），查询 `财务` 根本不匹配；`ngram(2,2)` 让二字子串可命中，同时保持英文召回。代价是分词量约为词数的 2 倍。
- **MATCHES 运算符只能吃函数参数**：`@@ $q` 可行；`LET $q2 = $q` 后再用会报 `stale IR id: ir_lower::expr: value`，`@1@ <string>$q` 会丢掉 MATCHES 子句（`no MATCHES clause found`），`$req.query.q` 也不行。因此拆成 `fn::search::hits($q, $tenant, $group, $platform, $limit)`（只做检索，`$q` 是形参）和 `fn::api::search($req)`（校验、作用域、NGAC 过滤、投影）。

检索顺序固定为「作用域过滤 → 全文匹配 → NGAC 读权限」：全文谓词必须待在 `WHERE` 里，命中后由 `fn::row::filter()` 批量读取一次行策略，再逐行执行 NGAC 判定；响应由 `fn::field::project_all()` 共享一次字段策略与角色计算。跨租户文档和 PROHIBIT 掉的文档都不会出现在结果里（e2e 有对应用例）。`limit` 来自查询串，永远是字符串，需要 `type::int()` 显式转换，非数字返回 `invalid_search_limit`。

### 8.10 数据驱动的三层策略：路由 / 行 / 字段

目标：把「哪些页面能打开、哪些行能看见、哪些列能读能写」从代码搬到表里，全部在库内裁决，前端只渲染数据库给出的结果。三张策略表都在 `34_policy.surql`，配置接口在 `51_api_policy_routes.surql`。

| 表 | 关键字段 | 作用点 |
| --- | --- | --- |
| `route_policy` | `key`(unique) / `kind`(api\|ui) / `mode` / `node` + `op` / `enabled` / `sort` | 每个 API 方法的 `PERMISSIONS WHERE fn::route::allow('<key>')`，以及 `/auth/routes` 清单 |
| `row_scope` | `table_name`(unique) / `strategy`(ngac\|tenant\|all\|none) / `enabled` | 服务函数内 `fn::row::visible($ctx, "resource", $row)` 过滤候选行 |
| `field_policy` | `table_name`+`field`(unique) / `read_role` + `read_action`(mask\|hide) / `write_role` / `mask` | 返回前 `fn::field::project*()`，写入前 `fn::field::guard_write()` |

`mode` 的六种取值覆盖了后台管理系统的常见需求：`authenticated`（任何已登录者）、`platform`（平台超管）、`tenant_admin`、`group_admin`、`ngac`（对 `node` 做 `op` 判定，可选行级判定）、`never`（直接下线某个页面或端点，不删代码）。

三张表都是 `PERMISSIONS NONE`：只有 definer 上下文的钩子和服务函数能读，业务侧没有任何直读路径。

**路由钩子的四个实测性质**（4.0.0，均已验证，直接决定写法）：

1. `PERMISSIONS WHERE` 表达式**能看到 `$auth`**，因此可以按调用者角色/mod 做前置放行；
2. 它**在 definer 上下文求值**，所以能读 `PERMISSIONS NONE` 的 `route_policy`；
3. 返回 `false` 时服务端直接 `403 Permission denied`，**不会**进入 `MIDDLEWARE`；
4. 它**在 `MIDDLEWARE` 之前求值**——所以匿名请求必须让 `fn::route::allow()` 返回 `true`，否则 401 会变成误导性的 403。`fn::route::allow` 的第一行就是 `$auth = NONE → true`，401 交给 `fn::mw::auth()` 给。

```surql
-- 每个方法块一个钩子，key 与定义处路径一致
FOR get
  MIDDLEWARE api::res::body('json'), fn::mw::auth()
  PERMISSIONS WHERE fn::route::allow('api:get:/admin/routes')
  THEN { fn::api::route_list($request) }
```

**行与字段的实际接线**（`42_api_services_resources.surql`）：

```surql
-- 列表：先按作用域取候选；每批读取一次行策略、一次字段策略
LET $rows = SELECT * FROM resource WHERE <scope predicate>;
LET $visible = fn::row::filter($ctx, "resource", $rows);
RETURN fn::http::ok(200, { count: array::len($visible),
  resources: fn::field::project_all($ctx, "resource", $visible) });

-- 写入：先过 NGAC 可写，再过字段写策略，命中即 403 field_forbidden
LET $denied = fn::field::guard_write($ctx, "resource", $body);
IF $denied != NONE { RETURN fn::http::error(403, "field_forbidden", "...", {fields: $denied}) };
```

`fn::row::filter()` 对一批候选只读取一次 `row_scope`；`fn::field::project_all()` 对一批响应只读取一次字段策略，并只评估一次角色，再把同一组掩码应用到每行。单行读取仍可使用对应的单行入口。字段投影用 `object::entries` / `object::from_entries` / `object::remove` 构造副本，`read_action = "hide"` 时移除键、`"mask"` 时替换为 `mask` 文本；写入守卫只接受白名单内的键，`write_role = "none"` 表示该列对任何调用者都只读。路由清单直接复用已读取的策略行与现有 `ctx`，不逐行重查策略和用户。

**为什么不打开表级 `PERMISSIONS`**：本项目刻意保持表权限关闭（`PERMISSIONS NONE` + 服务函数），因为行级 `PERMISSIONS` 会在每次查询（含 GraphQL、含内部计数）上多求值一次，且难以对「为什么这行不可见」给出统一审计口径；把行/列策略集中在服务函数里，策略变更只影响那几个函数，行为与审计解释保持一致。

**前端零硬编码**（`frontend/src/lib/route-policy.ts`、`components/RouteGuard.tsx`、`pages/PolicyPage`）：登录后取 `GET /auth/routes` 得到 `{ui: [...], api: [...]}`，导航项、页面与区块都由这份清单驱动；`RequireRoute` 守卫真实 URL（直接输入 `/policy` 也会落到「无权限」面板），`PolicyGate` 守卫页内区块（未授权区块连数据都不会请求）。策略控制台改一行就即时生效，前端只做一次 `reload()`。



## 9. SurrealDB 4.0.0 实现注意事项（已落到代码）

1. **`FLEXIBLE` 字段语法**：`DEFINE FIELD attrs ON node TYPE object FLEXIBLE DEFAULT {};`（`FLEXIBLE` 必须在 `TYPE object` 之后）。
2. **原生认证变量**：`$token`、`$session`、`$auth` 是 SurrealDB 管理变量；middleware 只把 `$auth` 作为身份来源，不读取业务 token 表。
3. **Bearer 由 HTTP 层先验证**：无效、过期或缺失的原生 JWT 会在进入业务函数前返回 401；middleware 直接使用 `$auth` 建立上下文。
4. **JSON body 中的 record 样式字符串会被自动转成 record 值**：Custom API `api::req::body('json')` 会把形如 `"node:obj_x"` 的 JSON 字符串解析成 record 类型；因此 `fn::node::resolve` / `fn::edge::resolve` / `fn::resource::resolve` 同时接受 record 与 string，并显式校验表名前缀与存在性。
5. **`type::table()` 返回 `table` 类型而非字符串**：不能用 `type::table($v) = "node"` 做等值判断；代码用 `<string>$v` 前缀（如 `node:` / `app_user:` / `resource:`）判断。
6. **自动生成 record key 不含连字符**：`rand::uuid::v7()` 的连字符会触发 SurrealDB record ID 反引号转义，因此资源 object 节点和默认节点 key 使用去掉 `-` 的 UUID。
7. **多方法路由块语法**：`DEFINE API OVERWRITE '/path' FOR any PERMISSIONS FULL FOR get ... MIDDLEWARE ... PERMISSIONS FULL THEN { ... } FOR post ...;`。
8. **服务端启动**：设置 `SURREAL_BUCKET_FOLDER_ALLOWLIST=<仓库>/extensions/probe/dist`，再执行 `surreal start "surrealkv://ngac-data?versioned=true&retention=90d" --bind 127.0.0.1:18000 --user root --pass root --log warn --deny-arbitrary-query record,guest --allow-experimental surrealism --allow-net 127.0.0.1:18000`。禁止 RECORD/GUEST 任意查询是数据库 EDITOR 代理实例的必要边界；Surrealism、bucket 和 loopback 网络是必需运行配置；`versioned=true` 是历史接口前提，`retention=90d` 是版本快照保留期。CI/Pages 使用相同的临时存储参数，但不保留 Action 结束后的数据。
9. **扩展构建、安装与 reset 顺序**：安装 `zstandard==0.23.0` 后运行 `pwsh extensions/probe/build.ps1` 从源码生成归档，再运行 `python scripts/install_extension.py`。安装脚本重算 digest、创建数据库 EDITOR 和受保护凭据并定义 `ext::ngac_ddl`。使用 `import_surql.py --reset` 时必须先 reset 导入再安装扩展，因为 reset 会重建 namespace；扩展不可用时，DDL 请求返回失败并记录错误回执。

## 10. 扩展指南

- **新增业务资源域**：沿用 `resource` + `object` 节点 + 轻量 `object -> govern -> oa` 的 1:1 模式；或新增独立业务表并在服务函数中调用 `fn::ngac::check`/`fn::resource::can_*` 判定权限。新增资源表若需历史，应同步增加 timeline 事件和受控表白名单。
- **新增接口**：在 `41/42/43/44/45` 中定义 `fn::api::xxx($req: object) -> object`（接收 `$req.context.ctx`），在 `50_api_routes.surql` 中用 `DEFINE API OVERWRITE` 挂载，受保护路由 middleware 链保持 `api::req::body('json'), api::res::body('json'), fn::mw::auth()`。
- **扩展标签类型**：先注册不可变 `tag_type` 版本，再注册 `tag_def` 或通过 `tag_interface` 复用一组标签。新增复合 kind 需要同步扩展 `fn::tag::validate_type` 的 Schema 校验和 `fn::tag::validate_value` 的运行时递归校验；不要绕过服务函数直接写 `entity_tag`。
- **新增操作类型**：目前 `ops` 支持 `read/write/delete/manage`；如新增 `approve`，需同步扩展 `20` 中 `$op IN [...]` 校验、`30` `fn::ops::valid`、以及服务层的 op 校验。
- **调整 TTL**：原生 access 与 grant/session 的过期时间统一定义在 `30_auth_authz.surql` 的 `DEFINE ACCESS app_user ... DURATION FOR TOKEN ... FOR GRANT ... FOR SESSION ...`。
- **接入真实组织**：用 `/admin/groups`、`/admin/tenants`、`/admin/users` 创建租户与账号后，再通过节点/边接口按真实部门（UA）、文档域（OA）、资源目录（object）和策略类（PC）录入策略即可。
