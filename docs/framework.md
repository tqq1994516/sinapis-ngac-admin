# 第一部分：主体框架建模与说明

本文档描述基于 **SurrealDB 4.0.0 + versioned SurrealKV（90 天 retention）** 的后台权限管理脚手架，包括整体架构、NGAC 决策、原生认证、类型化标签、同步事件、图缓存、`VERSION` 历史与 Custom API。样例场景与实际操作见 [example.md](example.md)。

## 1. 目标与边界

- 所有业务接口都通过 `DEFINE API` 暴露，配合自定义 middleware（`fn::mw::auth`）和 service function（`fn::api::*`）实现。
- 认证只使用原生 **RECORD access + WITH REFRESH**（JS SDK 前端）。Custom API 接受原生 Bearer JWT，并通过 `$auth` 建立 NGAC 上下文，不提供自定义登录、刷新或登出业务接口。
- 授权使用 **NGAC（Next Generation Access Control）** 图模型：`node` + `assign` / `assoc` / `prohibit` 三类带属性策略边，另以无属性轻量 `govern` 表达资源 object 到 OA 的固定治理关系。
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
        │
        │  Authorization: Bearer <原生 access JWT>
        ▼
SurrealDB HTTP: /api/ngac/main/<route>
        │  先验证原生 RECORD access JWT，提供 $auth
        ▼
DEFINE API route (framework/surql/50_api_routes.surql)
        │  middleware:
        │    api::req::body('json') / api::res::body('json')
        │    fn::mw::auth()  -> 只信任 $auth，构造受信任 ctx
        ▼
Service function fn::api::* (40/41/42/43/44/45)
        │  调用 helpers (30)、NGAC 决策引擎 (20) 与标签校验器 (25)
        ▼
Tables: group / tenant / node / resource / app_user
        assign / assoc / prohibit（带属性的经典 RELATION）
        govern（LIGHTWEIGHT）/ change_event（时间线索引）
        tag_type / tag_def / tag_interface / entity_tag / entity_interface
Synchronous EVENTs (15): 资源 <-> object/govern 联动 + 变更时间线
        │
        ▼
Versioned SurrealKV: SELECT ... VERSION + retention=90d
```

- **路由层**（`50_api_routes.surql`）：只声明公开 `/health` 和受保护业务路由；受保护路由统一使用 `api::req::body('json'), api::res::body('json'), fn::mw::auth()` 中间件链。原生 `/signup`、`/signin` 和 SDK RPC 不属于 Custom API。
- **认证中间件**（`fn::mw::auth`）：只读取 HTTP 层验证后的 `$auth`，要求它指向 `app_user`；随后校验用户 active、NGAC node 与租户状态，计算 `platform_admin` 并注入 `$request.context.ctx`。
- **服务层**（`fn::api::*`）：参数校验、认证/管理权限检查、NGAC 决策检查、数据读写、统一响应封装。
- **NGAC 引擎**（`20_ngac_core.surql`）：带 visited 集合和深度上限的 BFS 闭包、PReview 风格决策、解释审计。
- **数据层**（`10_schema.surql`）：应用元数据、统一策略图、业务资源和用户。
- **标签层**（`12_tag_schema.surql` + `25_tag_core.surql`）：不可变命名类型、标签定义/接口、实体标签关系、递归值校验、默认值/合并策略与 selector 权限过滤。
- **事件层**（`15_events.surql`）：8 个默认同步事件在同一事务内维护 object/govern、资源投影、删除清理和 `change_event`；成功响应不依赖后续异步任务。
- **历史服务**（`44_api_services_history.surql`）：以 `change_event` 定位版本边界，通过 `SELECT ... VERSION` 读取真实记录快照。
- **GraphQL 只读层**（`46_graphql_readonly.surql`）：三个 `AS SELECT` 视图 + 行级 `PERMISSIONS`，复用同一套 NGAC 判定；写与会话仍走 Custom API。

## 3. 文件布局与导入顺序

```text
framework/surql/
  00_bootstrap.surql          # 创建 namespace `ngac` 与 database `main`
  10_schema.surql             # 表、字段、索引、LIGHTWEIGHT 与 INLINE 缓存
  12_tag_schema.surql         # 类型、标签定义、接口和实体标签关系
  15_events.surql             # 同步资源事件与 change_event 捕获
  20_ngac_core.surql          # 闭包、PC 计算、check、explain
  25_tag_core.surql           # 标签 Schema/值校验、写入、权限与 selector
  30_auth_authz.surql         # RECORD access、$auth middleware、管理权限与解析 helper
  34_policy.surql             # 路由 / 行 / 字段三层策略表与库内校验函数
  40_api_services_auth.surql  # /auth/me 原生身份与上下文查询
  41_api_services_ngac.surql  # check / explain / graph + node / edge CRUD
  42_api_services_resources.surql # 业务资源 CRUD
  43_api_services_admin.surql # group / tenant / user 开通
  44_api_services_history.surql # change_event + VERSION 历史服务
  45_api_services_tags.surql  # 标签注册、实体值、接口和 selector 服务
  46_graphql_readonly.surql   # GraphQL 只读视图、$auth 上下文与 Schema 白名单
  47_type_ddl.surql           # 原生类型（DEFINE TYPE）请求队列
  48_tag_lifecycle.surql      # 类型废弃、全量预检、迁移与审计
  50_api_routes.surql         # 38 条 DEFINE API 路由（方法级 PERMISSIONS 钩子）
  51_api_policy_routes.surql  # /auth/routes 清单与 /admin/routes|scopes|fields 配置接口

example/seed/
  10_org_and_nodes.surql      # Nova 集团、Acme/Globex 租户、节点与 ASSIGN
  20_policy_edges.surql       # ASSOC / PROHIBIT（永久、有限期、已过期证据、跨租户）
  30_users_resources.surql    # 7 个演示账号、6 个样例资源及对应 object 节点
  40_typed_tags.surql         # 10 个命名类型、13 个标签定义与 17 条标签值
  50_policy.surql             # 5 个 UI 策略、6 个管理端点、行范围与字段策略
```

导入顺序严格为：`00` → `10` → `12` → `15` → `20` → `25` → `30` → `34` → `40` → `41` → `42` → `43` → `44` → `45` → `46` → `47` → `50` → `51` → `example/seed/10` → `20` → `30` → `40` → `50`。本地/CI 均可直接运行 `python scripts/import_surql.py`（加 `--reset` 会先删除 `ngac` namespace 再导入）。所有文件只描述当前状态，不含历史数据迁移；`15` 必须先于业务服务和 seed 导入；`34` 必须先于 `40/41/42/50/51`，因为方法级 `PERMISSIONS` 钩子引用 `fn::route::allow`；`12/25/45` 必须先于标签样例，使 `40_typed_tags.surql` 通过正式 `fn::tag::write` 校验路径写值；`46` 必须晚于 `42/45`，因为视图权限表达式引用资源与标签读判定函数；`47` 必须晚于 `30`，其队列函数复用管理权限 helper。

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

资源表配置 `INLINE REFERENCES 8`，`oa` 与 `node` 都是 `REFERENCE` 字段。创建资源时 service 只写 resource 和预分配 object ID；同步 `resource_bootstrap` 事件自动创建 object 节点与 `object -> govern -> oa`。标题/类型变化由 `resource_sync_node` 同步节点投影；删除由 `resource_cleanup` 清理策略边、轻量治理边和 object 节点。轻量边 `govern` 由事件直接创建，schema 中不保留任何历史数据迁移逻辑。

### 4.4 应用用户 `app_user`

- 这是**应用级用户表，同时也是原生 RECORD access 的目标表**。JS SDK 通过 `DEFINE ACCESS app_user` 对同一批记录执行原生 SIGNUP/SIGNIN；Custom API 不再有自定义登录或刷新接口。
- 字段：`username`（唯一索引）、`name`、`password_hash`（Argon2id，`crypto::argon2::generate` 生成，`crypto::argon2::compare` 校验）、`active`、`tenant`、`group`、`node`（对应 NGAC `user` 节点）。
- 用户可属于多个 UA，成员关系通过 `user -> assign -> ua` 表达（支持有限期 `until`）。

### 4.5 原生 grant

原生 access/refresh grant 由 SurrealDB 管理，不映射成业务表。JS SDK 使用 `WITH REFRESH` 获取和轮换 token 对；管理端的 grant 清理/撤销使用 `ACCESS ... PURGE` / `ACCESS ... REVOKE` 运维语句，不能通过 SurQL function 或 Custom API 间接暴露。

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
- `range<min,max>` 是带闭区间的数值标量：两个边界都是 JSON 数字（整数或小数），写成不带空格的一个 token。取值必须是数字且落在 `[min, max]` 内，`value_kind` 记为 `range`，但值仍投影到 `value_float`，所以 `(key, value_float)` 索引和 `gt/gte/lt/lte` selector 不需要第二套实现。错误码：`expected_range`（不是数字）、`range_below_minimum`、`range_above_maximum`、`invalid_range_bounds`（min > max，在写值时才暴露）。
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
up(node) = 从 node 出发沿活跃 assign 与轻量 govern 向上可达的所有节点（含自身）
```

- `assign` 分支只走 `until = NONE` 或 `until > now` 的边；`govern` 没有有效期字段，存在即作为固定治理关系参与闭包。
- 两支使用图遍历后合并去重，并用带 `visited` 的 BFS 避免 DAG 多路径指数爆炸；决策深度上限 32，部分管理 helper 使用 64。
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

`GET /ngac/graph[?tenant=<slug>]` 返回 `nodes`、`external_nodes`、`assign`、`assoc`、`prohibit`、`govern` 及 `counts`/`scope`：

| 调用者 / 参数 | 作用域 |
| --- | --- |
| 平台超管，不传 `tenant` | `scope.type = "all"`：全库所有租户/集团的完整图 |
| 平台超管 / 租户管理员 / 该租户所属集团管理员，传 `tenant=slug` | 该租户内部节点 + 该租户所属集团的集团级节点（`tenant = NONE AND group = tenant.group`）+ 与这些节点相连的跨边界外部节点和边 |
| 集团管理员（非租户管理员），不传 `tenant` | `scope.type = "group"`：该集团拥有的集团级节点 + 与它们相连的跨边界外部节点和边 |
| 租户管理员，不传 `tenant` | 默认按自己的主租户作用域返回 |
| 普通用户 | 403 |

`/ngac/nodes` 与 `/resources` 列表接口同样受作用域与 NGAC 过滤：平台超管默认看全部（`?tenant=` 可限定租户）；租户管理员默认看本租户 + 所属集团共享范围；集团管理员看本集团范围。

### 5.5 版本历史与审计边界

`GET /history/:table/:id[?at=<RFC3339>]` 支持 `resource`、`node`、`assign`、`assoc`、`prohibit`。返回：

- `revisions`：来自 `change_event` 的 CREATE/UPDATE/DELETE 时间线，每项含事件时间和建议读取边界 `snapshot_at`。
- `current`：当前记录；已删除时为 `NONE`。
- `snapshot`：指定 `at` 时通过 `SELECT ... VERSION` 读取的历史状态；不传 `at` 时读取历史列表生成时的最新版本。
- `revisions[].at` 与 `snapshot_at`：各次事件时间和实际用于版本读取的时间，避免把“事件时间”误当成“提交后的版本边界”。

事件发生在事务提交之前，因此实现不使用固定的 `+1ms/+1ns` 猜测偏移：第 N 次变更后的状态在第 N+1 次事件时间读取，最新变更在历史列表生成时间读取。删除前的 ASSIGN 等边也可用相同方式追溯。历史接口按记录 tenant/group 实施审计权限，普通成员和跨租户管理员均不能借版本读取越权。轻量 `govern` 不支持字段与事件，其生命周期由 resource/node 时间线覆盖，因此不在历史表白名单内。

## 6. 认证设计

### 6.1 原生 RECORD access + WITH REFRESH

- `30_auth_authz.surql` 定义 `DEFINE ACCESS app_user ... WITH REFRESH`，access 15 分钟，grant/session 30 天。
- 现有 seed 用户的 `password_hash` 可直接用于原生 SIGNIN；SIGNUP 块使用 Argon2id 哈希密码，并创建 `app_user`、NGAC user node 和默认 `ua_acme_member` ASSIGN。
- JS SDK 调用 `signup()` / `signin()`，通过 `auth` 事件跟踪自动续期后的 token 对；其他数据请求只调用 Custom API。
- HTTP 层先验证原生 Bearer JWT，`fn::mw::auth` 再读取 `$auth` 指向的 `app_user`，校验 active/node/tenant 并建立上下文。
- Custom API 仅保留 `GET /auth/me` 身份查询；注册、登录、续期和登出不再暴露为 `/auth/*` 业务路由。
- 封装 `logout()` 内部通过 SDK `revoke()` 撤销 refresh grant，再 `invalidate()` 清理当前连接。`ACCESS ... SHOW / REVOKE` 不能放进 `DEFINE FUNCTION`、`DEFINE API THEN` 或 `DEFINE EVENT`，因此不把 revoke 包装成 SurQL 自定义接口。
- **限制**：上述登出不等于已签发 access JWT 在所有连接上即时全局失效；若需要该能力，应增加 `AUTHENTICATE + jti` 状态校验。

### 6.2 Bearer 传输与 grant 运维

Custom API 请求只使用 `Authorization: Bearer <原生JWT>`。SurrealDB HTTP 层先完成认证，middleware 使用 `$auth`，不会把 token 当业务数据查询。

- `X-Access-Token` 与 `Authorization: Token` 不是认证回退，携带它们访问受保护接口返回 401。
- 原生 grant 的清理和撤销通过 SurrealDB `ACCESS ... PURGE` / `ACCESS ... REVOKE` 运维语句处理，不属于业务 Custom API。
- `/auth/me` 只返回 `context` 和 `user`，不返回应用 session 或 token。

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
  "platform_admin": false
}
```

- `/auth/me` 只返回上述 `context` 与完整 `user`，不包含 `auth_mode`、`session_id`、`access_expires_at` 或 `session`。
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

### 8.1 路由清单（38 条 `DEFINE API`）

前缀：`/api/ngac/main`。**每个方法级块都带 `PERMISSIONS WHERE fn::route::allow('<key>')`**，路由身份（`api:<method>:<path>`）在定义处写死——因为 `$request` 里没有 path/uri，全局 middleware 看不到路由身份。

**公开**

| 方法与路径 | 说明 |
| --- | --- |
| `GET /health` | 健康检查 |

**需要 `Authorization: Bearer <原生JWT>`**

| 方法与路径 | 权限/说明 |
| --- | --- |
| `GET /auth/me` | 返回 `context`、投影后的 `user` 与 `routes` 清单 |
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

常见 HTTP 状态：200（OK）、201（创建）、400（参数/格式/策略对非法）、401（原生认证失败/过期）、403（认证通过但无权限/作用域不允许）、404（节点/边/资源/租户或旧认证路由不存在）、409（重复、节点被引用、受保护节点）、500（未预期异常）。

常见错误码包括：`unauthorized`、`account_unavailable`、`account_not_provisioned`、`tenant_unavailable`、`tenant_suspended`、`invalid_body`、`invalid_op`、`invalid_kind`、`invalid_node_id`、`node_not_found`、`node_exists`、`node_in_use`、`protected_node`、`invalid_assign_pair`、`invalid_assoc_pair`、`invalid_prohibit_pair`、`invalid_ops`、`invalid_until`、`edge_exists`、`edge_not_found`、`would_cycle`、`resource_not_found`、`invalid_title`、`oa_required`、`oa_scope_mismatch`、`scope_required`、`scope_mismatch`、`forbidden`、`invalid_history_table`、`invalid_record_id`、`invalid_timestamp`、`history_not_found`、`invalid_slug`、`group_exists`、`tenant_exists`、`username_exists`、`invalid_username`、`invalid_password`、`invalid_uas`、`invalid_ua`。

### 8.3 资源创建与权限

- 资源必须指定一个 `kind = "oa"` 的治理 OA 节点。
- 租户资源：OA 必须属于同一租户；集团资源（`tenant = NONE`）：OA 必须是同一集团的集团级 OA（`tenant = NONE AND group = 目标集团`）。
- 创建权限：`can_manage_node(ctx, oa_node)`（平台超管/对应租户或集团管理员）**或** NGAC `fn::resource::can_write(ctx.user_node, oa_node)`（对 OA 的 write/manage 允许）。因此普通成员若对 OA 有 write 权限也可以创建资源，但不能删除（除非有 delete/manage）。
- 列表不返回未授权资源：`resource_list` 先按作用域取候选，再对每条资源调用 `fn::resource::can_read`（`read` 或 `manage`）。

### 8.4 同步事件、缓存与版本存储

`15_events.surql` 包含 1 个历史捕获函数和 8 个同步事件：

| 事件 | 职责 |
| --- | --- |
| `resource_bootstrap` | CREATE resource 后创建 object 与 `object -> govern -> oa` |
| `resource_sync_node` | 标题/类型变化同步 object 投影 |
| `resource_cleanup` | 删除资源的三类策略边、govern 和 object |
| `node_change_event` | 捕获 node CREATE/UPDATE/DELETE |
| `resource_change_event` | 捕获 resource CREATE/UPDATE/DELETE |
| `assign_change_event` / `assoc_change_event` / `prohibit_change_event` | 捕获三类策略边变更 |

所有授权关键事件均保持默认同步语义，没有使用 `ASYNC`；API 成功即表示图联动和时间线已在同一事务中完成。版本历史必须启动 `surrealkv://...?versioned=true&retention=90d`；SurrealDB 4.0.0 的 memory/SurrealMX 不提供本实现所需的 `VERSION` 读取。`retention=90d` 让 SurrealKV 在 compaction 时回收超过 90 天的历史版本，`0` 表示永久保留；它不是普通表 TTL，也不会自动删除 `change_event` 行。内联配置只优化常见低/中度节点的局部访问，超桶自动回退，不保证每次查询都命中缓存，也不等于全局性能基准。

### 8.5 GraphQL 只读层

Custom API 适合写操作和需要 middleware 的受信任上下文；查询侧若只做"按条件取列表 / 聚合 / 分页"，GraphQL 能省掉一批路由和服务函数。`46_graphql_readonly.surql` 因此只增加只读能力，不改变写路径。

**为什么用视图而不是函数白名单**：4.0.0 接受 `DEFINE CONFIG GRAPHQL ... FUNCTIONS INCLUDE fn::x`，但不会把 `fn::*` 投影成字段；只声明函数时 Schema 生成直接报 `Object Query must define one or more fields`。表会被投影，而 `AS SELECT` 建的表只生成查询字段（`gqlResources`、`gqlResource(id:)`、`gqlResources_aggregate`、`gqlResourcesConnection`），写入恒为 `FOR create, update, delete NONE`。

| 项目 | 实现 |
| --- | --- |
| Schema 白名单 | `DEFINE CONFIG OVERWRITE GRAPHQL TABLES INCLUDE gql_resource, gql_node, gql_entity_tag FUNCTIONS NONE` |
| 调用者上下文 | `fn::gql::ctx()` 只从 `$auth` 重建 `user_id / user_node / tenant_id / group_id / platform_admin`，拒绝 disabled 账号、无 NGAC node 账号和 suspended 租户 |
| 资源行 | `fn::gql::can_read_resource` → `fn::resource::can_read`（read 或 manage） |
| 策略节点行 | 自身 node 直通；其余 `fn::authz::can_read_policy_node`（平台超管 / 租户管理员审计范围 / 集团管理员） |
| 标签行 | `fn::gql::can_read_entity` → `fn::tag::can_read` |
| 投影形态 | record 引用与时间戳在视图中转成字符串，GraphQL 类型保持标量，客户端无需解析 record |

两条实现细节：

1. **视图权限里的函数仍按定义者上下文执行**。基础表保持 `PERMISSIONS NONE`，但权限表达式调用的 `fn::*` 属于已定义函数，能继续遍历 `node / assign / assoc / prohibit / govern`；客户端直接 `SELECT * FROM node` 得到空集。这是把 NGAC 判定放进行级权限的前提，`scripts/graphql_test.py` 会同时验证"能看到该看的"和"看不到不该看的"。
2. **视图行 id 是 `<view_table>:<source_key>`**，因此不能拿 `$this.id` 直接当源记录；`fn::gql::node_from_view` 用 `record::id()` 取回 key 再重建 `node:<key>`，`$this.node` / `$this.entity` 这类投影字段则直接归一化为 record。

**运行时前提**：4.0 把 `/graphql` 计入 record 用户的可执行查询能力。`--deny-arbitrary-query record,guest`（加固预设）下 record 用户访问 `/graphql` 返回 `403 The HTTP route 'graphql' is forbidden`；要开放只读查询需改成 `--deny-arbitrary-query guest`（只读查询预设）。两者都不影响 Custom API，且基础表的 `PERMISSIONS NONE` 始终拦住直接读表。CI 用独立的 `graphql` 作业在 18003 以只读查询预设验证，加固作业仍验证"客户端只能走 Custom API"的边界。

**成本**：行级谓词按行求值，每行都会重建一次上下文并走一次 NGAC 闭包；视图查询应配合 `where` / `limit` / 游标分页，不建议无过滤全量拉取。若后续 4.x 支持函数投影，可把这三条谓词直接暴露为函数字段，视图可保留为兼容层。

### 8.6 原生类型（`DEFINE TYPE`）请求队列与库内落库

`47_type_ddl.surql` 把"运行时创建原生类型"做成三段式，因为 **DDL 无法在普通 record 会话里执行**：

| 事实（4.0.0 实测） | 结果 |
| --- | --- |
| Custom API 的 `THEN` 里写 `DEFINE TYPE` | `IAM error: Not enough permissions to perform this action` |
| root 定义的 `DEFINE FUNCTION` 体内写 `DEFINE TYPE`，record 用户调用 | 同上（函数按调用者权限执行，没有 definer 提权） |
| `DEFINE EVENT` 里写 `DEFINE TYPE`，record 用户写入触发 | `Error while processing event ...: IAM error: Not enough permissions` |
| root / ns / db 的 owner 或 editor 执行 | 成功，且函数体内的 DDL 在**调用时**生效，不是定义时 |

因此队列的职责只有三件：

1. **登记**：`POST /admin/types/requests`（平台超管、租户管理员、集团管理员）。请求体是**结构化 spec**，不是 SurrealQL 文本：

   | spec 形态 | 请求片段 | 渲染出的类型表达式 |
   | --- | --- | --- |
   | `scalar` | `{kind:"scalar", name:"string"}` | `string` |
   | `enum` | `{kind:"enum", cases:["low","high"]}` | `'low' \| 'high'` |
   | `record` | `{kind:"record", table:"resource"}` | `record<resource>` |
   | `array` / `option` / `set` | `{kind:"array", item:{…}}` | `array<T>` / `option<T>` / `set<T>` |
   | `union` | `{kind:"union", items:[{…},{…}]}` | `T \| U` |
   | `object` | `{kind:"object", fields:{code:{…}, stage:{…}}}` | `{ code: string, stage: 'low' \| 'high' }` |

   `fn::ddl::spec_error()` 递归校验（嵌套 ≤ 8 层、标识符与枚举 case 必须匹配 `^[A-Za-z_][A-Za-z0-9_]{0,63}$`、object 字段 1–32 个且键名同规则、union 2–16 项、最多 64 个 case），`fn::ddl::render_spec()` 递归渲染（object 键按字典序，输出稳定可复现）。同名 `pending/approved` 返回 409。
2. **审批**：`POST /admin/types/requests/:id/approve|reject`，只有 `platform_admin` 能调用；记录 `approved_by / approved_at / decision_note`。
3. **落库**：**只有一条通道**——`app_user` access 的 `AUTHENTICATE` 里调用 `fn::ddl::auto_apply()`，`manual` 与 `tag_type` 两类请求都由它落地（前者用 spec 重新渲染，后者用 `fn::ddl::enum_body()` 校验机器生成的枚举体）。超管点下 approve 之后，**下一次认证**（signin、refresh 换 token，或任意带 token 的成功请求）就把它变成真类型，全程没有 root 会话、没有外部脚本。`fn::ddl::apply_one() / apply()` 保留为 root 应急开关，日常流程不再需要。

#### `AUTHENTICATE` 是库内的提权执行点（4.0.0 实测）

| 试验 | 结果 |
| --- | --- |
| record 会话直接调 `fn::ddl::apply_one()` | `IAM error`，类型未创建，请求仍为 `approved` |
| `DEFINE API` 的 `THEN` / `DEFINE FUNCTION` 体 / `DEFINE EVENT` 里写 DDL | 同上（都按调用者身份执行） |
| record 会话经 Custom API 执行 `eval::surql('DEFINE TYPE …')` | 500 `Function 'eval::surql' is not allowed to be executed`——能力闸门在身份判定之前就拦住了 |
| `SIGNIN` 子句里调函数执行 DDL | 登录整体失败：`The record access signin query failed`——**不能**放这里 |
| `AUTHENTICATE` 子句里调函数执行 DDL | **成功**：加固预设（`--deny-arbitrary-query record,guest`）下 record 请求 `/sql` 得到 `403 The HTTP route 'sql' is forbidden`，同一次请求的 `AUTHENTICATE` 仍然把类型建了出来 |
| refresh grant 是否重跑 `AUTHENTICATE` | **重跑**：root 先 `REMOVE TYPE`，再用 refresh token 换 access，类型被重建——`WITH REFRESH` 的续期同样触发落库 |
| `DEFINE EXTENSION` 能否当提权点 | **门能开，权不会升**。① 解析门禁是**运行时能力**而非编译期特性：`--allow-experimental surrealism` 是**隐藏 flag**（`surreal start --help` 里看不到，`surrealdb/server/src/dbs/mod.rs:143`，等价环境变量 `SURREAL_CAPS_ALLOW_EXPERIMENTAL`），打开后启动日志出现 `allow_experimental=surrealism`，`DEFINE EXTENSION … DIGEST …` 立刻在 root 下成功（同一实例未开该 flag 时报 `Surrealism extensions are not enabled`）；stock 4.0.0 二进制里含 `wasmtime`/`cranelift` 符号，运行时确实编进去了。② 真要**调用**还要可加载的 `.surli` 归档落在 bucket 里。③ **`DEFINE EXTENSION` 本身是 owner 权限**，record 会话实测 `IAM error: Not enough permissions … resource "/ns:t/db:t/Module:\"\""`。④ 调用时 `Host::sql()` 走 `Context::new_child_with_capabilities(&self.ctx, …)`，即**调用者上下文的子上下文**（`enter_extension()` 只递增嵌套深度，`Capabilities` 只做交集收窄）。⑤ **扩展里确实能执行 DDL**——实测 `ext::probe::sql("DEFINE TYPE probe_x AS string;")` 之后 `INFO FOR DB` 的 `types` 里出现 `probe_x`，但同一个导出换成 record 会话就是 `Function call error: host transaction.sql: datastore error: IAM error: Not enough permissions to perform this action`。能力上限放开了宿主句柄，身份仍然是调用者的 |

也就是说 `AUTHENTICATE` 不在调用者能力集内求值，它是"库内 root"。三个操作细节：

- **子句顺序**：`WITH REFRESH` 与 `DURATION` 必须写在 `AUTHENTICATE` 之前，否则 `Parse error: Unexpected token 'WITH', expected Eof`。
- **执行频率**：每个带 token 的请求都会求值一次（计数器实测 3 次请求 = 3 次求值；空队列时整请求约 2–8 ms），signin 与 refresh grant 也会求值。所以 approve 之后不需要额外动作，下一次刷新列表/看板、或前端 `renewSession()` 续期就顺带落库了。
- **可用性边界**：`eval::surql` 抛错会中止整条语句，在 `AUTHENTICATE` 里就表现为**每个请求都 401 `There was a problem with authentication`**——fail-closed，不会变成越权，但会锁死登录（4.0.0 实测两次）。因此进入 `eval::surql` 的语句**只可能来自两处**：`fn::ddl::render_spec()` 对已校验 spec 的确定性渲染，或 `fn::ddl::render()` 对 `fn::ddl::enum_body()` 匹配的机器生成枚举体。手工插入的行既无 spec 又不符合枚举形状时，只会被标成 `failed / auto_apply_missing_spec` 或 `failed / auto_apply_unsafe_body`，**永远不进 `eval::surql`**。真被手工插入的行锁住时，root 一条 `UPDATE type_ddl:<id> SET status = "rejected";` 即可恢复。

落库链路全部是 SurQL 函数：

| 函数 | 作用 |
| --- | --- |
| `fn::ddl::scalars()` | 允许出现在 spec 里的标量名白名单 |
| `fn::ddl::spec_error(spec, depth)` | 递归校验 spec（形态、深度、标识符、字段名、枚举 case），返回首个错误码或 `NONE` |
| `fn::ddl::render_spec(spec, depth)` | 递归渲染出类型表达式（object 键按字典序，结果确定） |
| `fn::ddl::spec_statement(name, spec)` | 名称 + spec → `{ error, body, statement }`，登记与落库共用的唯一入口 |
| `fn::ddl::spec_hint(code)` | 错误码 → 面向调用方的说明文案 |
| `fn::ddl::check(name, body)` | 名称/类型体终检（名称规则、内置名占用、长度 ≤4000、不含 `;` 与控制字符） |
| `fn::ddl::render(name, body)` | 生成 `DEFINE TYPE OVERWRITE <name> AS <body>;` |
| `fn::ddl::enum_body(body)` | 机器生成的顺序枚举类型体形状校验（`'a' \| 'b'`） |
| `fn::ddl::built_statement(row)` | 队列行 → 将要执行的语句 + 拒绝原因（`auto_apply_unsafe_body` / `auto_apply_missing_spec`） |
| `fn::ddl::auto_apply()` | 供 `AUTHENTICATE` 调用：每次最多落 2 条已批准请求，不可证明安全即标失败 |
| `fn::ddl::pending(limit)` | 列出 `approved` 请求及将要执行的语句（运维预览） |
| `fn::ddl::apply_one(id, dry_run)` | 校验 → `eval::surql(statement)` → 标记 `applied` 并写 `applied_definition` / `applied_via` |
| `fn::ddl::apply(limit, dry_run)` | 批量排水（全有或全无：一条坏请求会中止整条语句） |
| `fn::ddl::mark_failed(id, reason)` | 记录被 `eval::surql` 中止、函数自身来不及写回的失败 |

`eval::surql()` 就是"数据库内部执行 DDL"的入口：它接受**运行时字符串**，因此语句由库内函数渲染、由库内执行。它有两个硬性前提：

- 服务端必须带 `--allow-eval-query '*'`。`eval::surql / eval::gql` **默认对所有人关闭**，不带这个开关时 root 调用也会得到 `Function 'eval::surql' is not allowed to be executed`；`SURREAL_CAPS_ALLOW_EVAL_QUERY` 取值为用户组名，`all/root/surql` 都会被判 `invalid eval query target name`，只有 `*` 可用。
- 它按**调用者**身份执行。record 会话调 `fn::ddl::apply_one()` 仍然是 `IAM error: Not enough permissions to perform this action`；在加固预设下还会先被 `--deny-arbitrary-query record,guest` 挡在能力层之前。`AUTHENTICATE` 子句是唯一例外（它不属于调用者上下文）。`scripts/e2e_test.py` 的 "a RECORD session still cannot run the DDL applier directly" 与 "The AUTHENTICATE hook materializes an approved spec with no root step" 两节把这些都断言下来。

落库**不需要任何外部脚本**：`scripts/apply_types.py` 已删除，CI 也不再调用它。批准的请求会在下一次认证时自动落地。若要手工验证/运维兜底，仍可用 root 会话直接调函数（`fn::ddl::apply_one` 逐条隔离，`fn::ddl::apply` 全有或全无）：

```bash
curl -sS -X POST "$SURREAL_URL/sql" -u root:root \
  -H "Surreal-NS: ngac" -H "Surreal-DB: main" \
  --data-binary "RETURN fn::ddl::pending(20);"
```

一个已知限制：`eval::surql` 抛错会中止整条语句，`apply_one` 内的状态写回也随之回滚，所以批量的 `fn::ddl::apply` 是"全有或全无"；需要逐条隔离时用 `apply_one`。另外实测：认证过程里 `auto_apply()` 的写入与业务语句同处一个事务，**请求本身失败（4xx）时队列写入会一起回滚**，所以一个失败的请求不会顺带落库；下一次成功的认证才会。若在**已有数据**的 SCHEMAFULL 表上新增字段（例如 `spec`、`applied_via`），4.0 要求 `DEFINE FIELD ... MIGRATE EXISTING ROWS`，清理重建（`import_surql.py --reset`）不受影响。

`type_ddl_from_tag_type` 事件在注册 `kind = "enum"` 的命名类型时自动登记一条候选（body 为按声明顺序排列的字符串字面量联合），这是"trigger 委派"唯一能真正完成的部分：事件只能写数据，不能建类型。超管审批后由 `AUTHENTICATE` 钩子自动落库，随后该枚举类型可被 `enum::values('name')` 读出、也可作为字段类型获得声明顺序排序。

> 关于 `DEFINE TYPE` 能否改用 script / extension：**能力（capability）和权限（authority）是两件事，扩展只能放宽前者。** 实测证据四条：`--allow-experimental surrealism`（隐藏 flag）打开后 root 可 `DEFINE EXTENSION`；同一语句在 record 会话下是 `IAM error … Module:""`；扩展函数体里的 `sql()` 以调用者上下文的子上下文执行；因此 root 调 `sql('DEFINE TYPE …')` 建得出类型、record 会话调同一导出得到 `IAM error`。所以"借扩展给普通用户提权"这条路是死的（`extensions/probe/` 是这条结论的可执行证据），运行时建类型仍由 `AUTHENTICATE` 承担——它是唯一在调用者身份之外求值的纯 SurQL 执行点，不需要额外二进制、不需要上传 WASM、不需要 bucket。

若要真的把扩展跑起来（例如做哈希、解析、外部模型推理这类在 SurQL 里写不动、又不想搬出库的计算），落地顺序是固定的五步。`extensions/probe/` 是这样一条完整可复现的样本（`build.ps1` 一条命令出 `.surli`，`scripts/verify_extension.py` 五条断言跑通全链）：

1. 服务端带 `--allow-experimental surrealism`（或 `SURREAL_CAPS_ALLOW_EXPERIMENTAL=surrealism`）启动；这一步只解决"能不能定义"。另需 `SURREAL_BUCKET_FOLDER_ALLOWLIST=<目录>` 放行 file bucket，否则 `DEFINE BUCKET … BACKEND "file://…"` 直接 `File access denied`。
2. 编 guest 组件：`rustup target add wasm32-wasip2` 后 `cargo build --release --target wasm32-wasip2`，并**钉死 `RUSTC`**（PATH 里另有 rustc 时会 `can't find crate for 'core'`，换工具链后不清 `target/` 会 E0514）。官方路径是 `surreal ext build`（3.x 的 `surreal module` 已迁出），它会跑一次 `init` 并把内存快照写回、同时删掉 `init` 导出；没有 CLI 时必须手工删**组件层**那一条 `(export $"#funcNN init" …)`（删核心模块那条会让 alias 悬空，`wasm-tools validate` 报 `core instance N has no export named 'init'`），否则宿主报 `the component still exports 'init', so it was not pre-initialised`。SDK 侧还有两个坑：`surrealdb-types` 要开 `cbor`（发布的 `SurrealValue` derive 会生成 `from_cbor`，关掉该特性连 crate 自身都编不过），且 `surrealdb-types-derive` 必须与 `surrealdb-types` 同 minor（`^4.0.0` 会解析到 4.1.x，derive 与 4.0.0 运行时不兼容）。
3. 把归档放进某个 bucket（`DEFINE BUCKET`），`DEFINE EXTENSION ext::x FROM f"bucket:/x.surli" DIGEST "…" SIGNER …` 或 `UNSIGNED`；`DIGEST` 就是 `sha256(MANIFEST)`（`MANIFEST` 每行 `sha256:<hex>  <path>`，按路径字节序）。给了 `DIGEST` 可以省掉定义期读归档。
4. `CAPABILITIES { queries: true, write: true, net: […], functions: […], timeout: 2s }` 按需收紧——默认全关，写什么能力就开什么。注意这是**宿主句柄**的上限：开了 `write` 也只是允许扩展发起写，写不写得成仍看调用者。
5. 只允许 owner 定义扩展；业务侧调用它时它仍以调用者身份跑。本工程的 route/row/field 三层策略因此继续用 `fn::route::allow()` / `fn::row::visible()` / `fn::field::project*()` 这类 SurQL 函数实现——可审计、可版本化、能进 `CHANGEFEED`，这正是权限判定该待的地方；扩展只在"计算复杂到 SurQL 写不动"时才值得引入。

授权仍走 NGAC：`fn::ddl::can_request` 复用 `fn::authz::is_tenant_admin` / `is_group_admin` 与 `ctx.platform_admin`；`fn::ddl::visible` 决定列表可见范围，审批权限不再引入第二套 RBAC 表。

### 8.7 全局 API middleware 与库级常量

`50_api_routes.surql` 顶部有一条 `DEFINE CONFIG OVERWRITE API`，给全部 31 条路由统一挂了 `api::timeout(15s)` 和 CORS 响应头（`Access-Control-Allow-Origin / -Headers / -Methods`）。端点自己的 `MIDDLEWARE` 会在这条全局配置之上叠加，因此 `fn::mw::auth()` 仍然逐路由执行；`/health` 与浏览器预检（`OPTIONS`）落在各路由的 `FOR any PERMISSIONS FULL` 上，不受登录门槛影响。

`20_ngac_core.surql` 顶部用 `DEFINE PARAM` 定义了库级常量：`$ngac_ops`（`read/write/delete/manage`）和 `$max_nesting_depth`（16）。op 词表此前在 `30`、`41`、`43` 各写一遍，嵌套深度在 `25` 写了三遍，现在只有一处定义；改词表或改深度上限不必再翻文件。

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

- **4.0.0 只接受单列 `FULLTEXT` 索引**（多列报 `Expected one column, found 2`），所以标题与正文投影进 `search_text`，由资源服务函数在创建/更新时写入，`validate_data.py` 断言 `search_text == title + ' ' + content` 防止漂移。没有用 EVENT 维护：`resource_change_event` 监听所有 UPDATE，事件里再写一行会凭空多出一条时间线。
- **CJK 需要 ngram**：`class` 分词器把连续中文当一个 token（`财务手册` 是一个词），查询 `财务` 根本不匹配；`ngram(2,2)` 让二字子串可命中，同时保持英文召回。代价是分词量约为词数的 2 倍。
- **MATCHES 运算符只能吃函数参数**：`@@ $q` 可行；`LET $q2 = $q` 后再用会报 `stale IR id: ir_lower::expr: value`，`@1@ <string>$q` 会丢掉 MATCHES 子句（`no MATCHES clause found`），`$req.query.q` 也不行。因此拆成 `fn::search::hits($q, $tenant, $group, $platform, $limit)`（只做检索，`$q` 是形参）和 `fn::api::search($req)`（校验、作用域、NGAC 过滤、投影）。

检索顺序固定为「作用域过滤 → 全文匹配 → NGAC 读权限」：全文谓词必须待在 `WHERE` 里，事后在 SurrealQL 里过滤会把全库打分一遍；命中后再逐条 `fn::resource::can_read`，所以跨租户文档和 PROHIBIT 掉的文档都不会出现在结果里（e2e 有对应用例）。`limit` 来自查询串，永远是字符串，需要 `type::int()` 显式转换，非数字返回 `invalid_search_limit`。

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
-- 列表：先按作用域取候选，再逐行过策略，最后投影字段
LET $rows = SELECT * FROM resource WHERE <scope predicate>;
LET $visible = array::filter($rows, |$r| fn::row::visible($ctx, "resource", $r));
RETURN fn::http::ok(200, { count: array::len($visible),
  resources: array::map($visible, |$r| fn::field::project_all($ctx, "resource", $r)) });

-- 写入：先过 NGAC 可写，再过字段写策略，命中即 403 field_forbidden
LET $denied = fn::field::guard_write($ctx, "resource", $body);
IF $denied != NONE { RETURN fn::http::error(403, "field_forbidden", "...", {fields: $denied}) };
```

字段投影用 `object::entries` / `object::from_entries` / `object::remove` 构造副本，`read_action = "hide"` 时移除键、`"mask"` 时替换为 `mask` 文本；写入守卫只接受白名单内的键，`write_role = "none"` 表示该列对任何调用者都只读。

**为什么不打开表级 `PERMISSIONS`**：本项目刻意保持表权限关闭（`PERMISSIONS NONE` + 服务函数），因为行级 `PERMISSIONS` 会在每次查询（含 GraphQL、含内部计数）上多求值一次，且难以对「为什么这行不可见」给出统一审计口径；把行/列策略集中在服务函数里，策略变更只影响那几个函数，行为与审计解释保持一致。

**前端零硬编码**（`frontend/src/lib/route-policy.ts`、`components/RouteGuard.tsx`、`pages/PolicyPage`）：登录后取 `GET /auth/routes` 得到 `{ui: [...], api: [...]}`，导航项、页面与区块都由这份清单驱动；`RequireRoute` 守卫真实 URL（直接输入 `/policy` 也会落到「无权限」面板），`PolicyGate` 守卫页内区块（未授权区块连数据都不会请求）。策略控制台改一行就即时生效，前端只做一次 `reload()`。



## 9. SurrealDB 4.0.0 实现注意事项（已落到代码）

1. **`FLEXIBLE` 字段语法**：`DEFINE FIELD attrs ON node TYPE object FLEXIBLE DEFAULT {};`（`FLEXIBLE` 必须在 `TYPE object` 之后）。
2. **原生认证变量**：`$token`、`$session`、`$auth` 是 SurrealDB 管理变量；middleware 只把 `$auth` 作为身份来源，不读取业务 token 表。
3. **Bearer 由 HTTP 层先验证**：无效、过期或缺失的原生 JWT 会在进入业务函数前返回 401；middleware 不做第二套 token 校验。
4. **JSON body 中的 record 样式字符串会被自动转成 record 值**：Custom API `api::req::body('json')` 会把形如 `"node:obj_x"` 的 JSON 字符串解析成 record 类型；因此 `fn::node::resolve` / `fn::edge::resolve` / `fn::resource::resolve` 同时接受 record 与 string，并显式校验表名前缀与存在性。
5. **`type::table()` 返回 `table` 类型而非字符串**：不能用 `type::table($v) = "node"` 做等值判断；代码用 `<string>$v` 前缀（如 `node:` / `app_user:` / `resource:`）判断。
6. **自动生成 record key 不含连字符**：`rand::uuid::v7()` 的连字符会触发 SurrealDB record ID 反引号转义，因此资源 object 节点和默认节点 key 使用去掉 `-` 的 UUID。
7. **多方法路由块语法**：`DEFINE API OVERWRITE '/path' FOR any PERMISSIONS FULL FOR get ... MIDDLEWARE ... PERMISSIONS FULL THEN { ... } FOR post ...;`。
8. **服务端启动**：`surreal start "surrealkv://ngac-data?versioned=true&retention=90d" --bind 127.0.0.1:18000 --user root --pass root --log warn --deny-arbitrary-query record,guest --allow-eval-query '*'`。`--deny-arbitrary-query` 用于降低误用任意查询的风险；`--allow-eval-query '*'` 只放开 `eval::surql / eval::gql` 这两个函数（默认连 root 都被拒），它是原生类型在库内落地的入口，调用时仍按调用者身份判权；`versioned=true` 是历史接口的硬性前提，`retention=90d` 是版本快照保留期。CI/Pages 使用相同的临时存储参数，但不保留 Action 结束后的数据。

## 10. 扩展指南

- **新增业务资源域**：沿用 `resource` + `object` 节点 + 轻量 `object -> govern -> oa` 的 1:1 模式；或新增独立业务表并在服务函数中调用 `fn::ngac::check`/`fn::resource::can_*` 判定权限。新增资源表若需历史，应同步增加 timeline 事件和受控表白名单。
- **新增接口**：在 `41/42/43/44/45` 中定义 `fn::api::xxx($req: object) -> object`（接收 `$req.context.ctx`），在 `50_api_routes.surql` 中用 `DEFINE API OVERWRITE` 挂载，受保护路由 middleware 链保持 `api::req::body('json'), api::res::body('json'), fn::mw::auth()`。
- **扩展标签类型**：先注册不可变 `tag_type` 版本，再注册 `tag_def` 或通过 `tag_interface` 复用一组标签。新增复合 kind 需要同步扩展 `fn::tag::validate_type` 的 Schema 校验和 `fn::tag::validate_value` 的运行时递归校验；不要绕过服务函数直接写 `entity_tag`。
- **新增操作类型**：目前 `ops` 支持 `read/write/delete/manage`；如新增 `approve`，需同步扩展 `20` 中 `$op IN [...]` 校验、`30` `fn::ops::valid`、以及服务层的 op 校验。
- **调整 TTL**：原生 access 与 grant/session 的过期时间统一定义在 `30_auth_authz.surql` 的 `DEFINE ACCESS app_user ... DURATION FOR TOKEN ... FOR GRANT ... FOR SESSION ...`。
- **接入真实组织**：用 `/admin/groups`、`/admin/tenants`、`/admin/users` 创建租户与账号后，再通过节点/边接口按真实部门（UA）、文档域（OA）、资源目录（object）和策略类（PC）录入策略即可。
