# SurrealDB 4.0 NGAC 后台权限管理脚手架

基于 **SurrealDB 4.0.0 + SurrealKV（versioned=true&retention=90d）** 的可运行后台权限管理系统。业务接口通过 `DEFINE API` + middleware + function 实现，不依赖外部后端服务；认证只保留原生 **`RECORD access + WITH REFRESH`（JS SDK 前端）**。项目包含 NGAC 鉴权与审计、节点/策略边/资源 CRUD、类型化标签、永久与有限期授权/禁止、同步事件自动化、保留 90 天的 `VERSION` 历史快照，以及平台超管跨租户和集团管理员部分跨租户能力。运行时 `DEFINE TYPE` 只能由必需的 **Surrealism/WASM 显式 root 代理**同步执行，不保留其他提权或手工兜底通道。

项目分为两部分：

1. **主体框架**：`framework/surql/` 建模与实现 + [docs/framework.md](docs/framework.md) 设计说明。
2. **样例场景与实际使用**：`example/seed/` 样例数据 + [docs/example.md](docs/example.md) 演示流程与决策矩阵。

## 目录结构

```text
.
├── framework/surql/
│   ├── 00_bootstrap.surql          # namespace / database 初始化
│   ├── 10_schema.surql             # 表、字段、索引、LIGHTWEIGHT 与 INLINE 缓存
│   ├── 12_tag_schema.surql         # 类型、标签、接口与实体标签关系
│   ├── 15_events.surql             # 同步资源生命周期事件与 change_event 时间线
│   ├── 20_ngac_core.surql          # NGAC 闭包、决策、explain 核心函数
│   ├── 25_tag_core.surql           # 标签 Schema/递归值校验、权限与 selector
│   ├── 30_auth_authz.surql         # RECORD access、$auth middleware、权限辅助
│   ├── 34_policy.surql             # 路由 / 行 / 字段三层策略表与库内校验函数
│   ├── 40_api_services_auth.surql  # 原生身份查询 /auth/me
│   ├── 41_api_services_ngac.surql  # check / explain / graph、节点与策略边 CRUD
│   ├── 42_api_services_resources.surql # 资源 CRUD + BM25 检索
│   ├── 43_api_services_admin.surql # 集团 / 租户 / 用户开通
│   ├── 44_api_services_history.surql # VERSION 历史时间线与快照
│   ├── 45_api_services_tags.surql  # 标签注册、写入、接口与 selector API
│   ├── 46_graphql_readonly.surql   # GraphQL 只读视图与 $auth 派生上下文
│   ├── 47_type_ddl.surql          # 结构化类型申请、审批与唯一扩展执行器调用
│   ├── 48_tag_lifecycle.surql     # Tag 类型废弃、全量预检、迁移与审计
│   ├── 50_api_routes.surql         # 38 条 DEFINE API 路由（方法级 PERMISSIONS 钩子）
│   └── 51_api_policy_routes.surql  # /auth/routes 清单 + /admin/routes|scopes|fields 配置
├── example/seed/                   # 样例组织、策略、资源与 40_typed_tags.surql
├── scripts/
│   ├── import_surql.py             # 按顺序导入，支持 --reset
│   ├── validate_data.py            # 数据、模型和原生认证边界校验
│   ├── e2e_test.py                 # 原生 Bearer JWT + Custom API 端到端测试
│   ├── validate_changes.py         # 原生变更流配置与语义验证
│   ├── install_extension.py        # 安装必需的 ext::ngac_ddl 与最小能力
│   ├── verify_extension.py         # ABI、显式提权、调用者隔离与注入验证
│   ├── show_changes.py             # 运维侧读取 SHOW CHANGES
│   └── graphql_test.py             # GraphQL 只读视图、行级权限与查询能力验证
├── extensions/probe/               # WASM 源码、构建脚本与必需 .surli 归档
├── frontend/
│   ├── src/lib/surreal-auth.ts     # 原生 signup/signin/续期/revoke/invalidate
│   ├── src/lib/custom-api.ts       # 原生 Bearer JWT + Custom API client
│   ├── src/lib/route-policy.ts     # 从 /auth/routes 读取数据库裁剪后的屏幕清单
│   ├── src/components/RouteGuard.tsx # RequireRoute（路由级）与 PolicyGate（区块级）
│   ├── src/pages/HomePage/         # 资源、NGAC 检查、审计与图页面
│   ├── src/pages/PolicyPage/       # 路由 / 行 / 字段策略控制台（仅 ui:policy-admin）
│   └── scripts/sdk-smoke.mjs       # 真实 WITH REFRESH 与封装登出验证
└── .github/workflows/
    ├── ci.yml                      # 启动、导入、数据校验、E2E、前端构建、SDK smoke 与 GraphQL 作业
    └── pages.yml                   # 临时数据库验证 + GitHub Pages 部署
```

## 功能特性

- **单一原生认证**：`DEFINE ACCESS app_user ON DATABASE TYPE RECORD ... WITH REFRESH`；JS SDK 负责注册、登录、token 恢复与续期、`revoke()` 和 `invalidate()`。
- **Custom API 只处理业务**：所有受保护请求使用 `Authorization: Bearer <原生JWT>`，middleware 只信任 `$auth`。
- **无自定义认证接口**：不存在 `/auth/login`、`/auth/refresh`、`/auth/logout`；`X-Access-Token` 与 `Authorization: Token` 不是回退路径。
- **数据驱动的三层策略**：`route_policy`（`api:<method>:<path>` / `ui:<screen>`，mode 可为 authenticated / platform / tenant_admin / group_admin / ngac / never）由 `DEFINE API ... FOR <method> PERMISSIONS WHERE fn::route::allow('<key>')` 在每个方法上执裁；`row_scope`（ngac / tenant / all / none）决定服务函数的行范围；`field_policy`（read_role + mask/hide、write_role=none → `403 field_forbidden`）决定列掩码与可写性。三者都是表数据，改一行即生效，无需重启或部署。
- **前端零硬编码路由**：`GET /auth/routes` 返回数据库为当前调用者裁剪出的屏幕清单，前端 `RequireRoute` / `PolicyGate` 只渲染清单里的页面与区块，直接输入 URL 也会落到「无权限」面板；导航项同样来自清单。
- **NGAC 鉴权**：PC / UA / OA / object 节点与 ASSIGN / ASSOC / PROHIBIT 三类边；支持永久和有限期授权/禁止。
- **类型化标签**：支持 record、variant、enum、flags、union、list、option、tuple、map、alias；基础标量是 `str / float / bool / datetime / record / range<min,max>`（range 是带上下界的数值），明确不支持 `result`；标签值固定命名类型版本，接口可填默认值，selector 逐条执行实体读权限过滤。
- **图执行优化**：资源治理使用无属性 `LIGHTWEIGHT govern`；`node` 配置 `INLINE EDGES 128 INLINE REFERENCES 64`，图遍历与 `<~` 反查可命中内联缓存，超容量自动回退索引。
- **同步事件**：资源创建、标题同步、删除清理由事务内 EVENT 自动完成；策略和资源变更自动写入 `change_event`，不使用非确定性的异步鉴权副作用。
- **版本历史**：`GET /history/:table/:id` 返回时间线和快照；`?at=` 通过 `SELECT ... VERSION` 读取任意时间点，包括删除前状态；SurrealKV 配置 `retention=90d`，由 compaction 回收过期历史版本。
- **原生变更流**：`resource / node / assign / assoc / prohibit / app_user / entity_tag` 全部声明 `CHANGEFEED 90d INCLUDE ORIGINAL`，保留每行变更的旧值 JSON Patch 与删除前整行；只经 root 的 `SHOW CHANGES` 读取（`scripts/show_changes.py`），不暴露为业务接口，也不替代带 actor 的 `change_event` 时间线。
- **全文检索**：`GET /search?q=` 走 `ngac_text` 分析器（class+camel + ngram(2,2)，CJK 2 字即可命中）与 BM25 索引，命中后再逐条过 NGAC 读权限，跨租户与禁令都不会泄漏。
- **权限审计**：`/ngac/explain` 返回阻塞点、缺失 PC、活跃/过期证据；`/ngac/graph` 支持平台、集团、租户作用域。
- **CRUD**：节点、策略边和资源，包含环检测、策略对校验、引用保护和 object 节点联动。
- **多租户**：平台超管跨租户；集团管理员可查看本集团图并配置部分跨租户策略。
- **唯一扩展 DDL 通道**：结构化类型申请经平台超管审批后，由 `ext::ngac_ddl::apply_type()` 在 WASM 内再次解析封闭类型文法，再用受控 BINDINGS 凭据回连本实例 `/sql` 执行一条 `DEFINE TYPE OVERWRITE`；成功/失败同步写回审计。不存在 `AUTHENTICATE` 自动落库、`eval::surql` 或 root 手工 applier。
- **GraphQL 只读查询**：`/graphql` 只暴露 `gql_resource` / `gql_node` / `gql_entity_tag` 三个 `AS SELECT` 只读视图，行级 `PERMISSIONS` 复用同一套 NGAC 判定；支持字段选择、`where`/`filter`、`order`、`limit`/`start`、聚合、游标分页和 `version`，不产生任何表写入 mutation，写操作仍走 Custom API。

## 快速开始

### 环境要求

- SurrealDB **4.0.0**
- Python 3.10+（安装/校验扩展归档需要 `zstandard==0.23.0`，其余脚本只使用标准库）
- Node.js 22+（前端与 JS SDK smoke）

### 启动数据库并验证

```powershell
# 终端 1：版本化 SurrealKV + 必需的扩展/bucket/loopback 能力
$env:SURREAL_BUCKET_FOLDER_ALLOWLIST = "$PWD\extensions\probe\dist"
surreal start "surrealkv://ngac-data?versioned=true&retention=90d" --bind 127.0.0.1:18000 --user root --pass root `
  --log warn --deny-arbitrary-query record,guest `
  --allow-experimental surrealism --allow-net 127.0.0.1:18000

# 终端 2：先安装唯一 DDL 执行器，再导入框架
python -m pip install zstandard==0.23.0
python scripts\install_extension.py
python scripts\import_surql.py --reset
python scripts\validate_data.py
python scripts\e2e_test.py
```

```bash
# Linux / macOS
export SURREAL_BUCKET_FOLDER_ALLOWLIST="$PWD/extensions/probe/dist"
surreal start "surrealkv://ngac-data?versioned=true&retention=90d" --bind 127.0.0.1:18000 --user root --pass root \
  --log warn --deny-arbitrary-query record,guest \
  --allow-experimental surrealism --allow-net 127.0.0.1:18000 &

python -m pip install zstandard==0.23.0
python scripts/install_extension.py
python scripts/import_surql.py --reset
python scripts/validate_data.py
python scripts/e2e_test.py
```

- 数据库：`http://127.0.0.1:18000`
- Custom API 前缀：`http://127.0.0.1:18000/api/ngac/main`
- 可覆盖环境变量：`SURREAL_URL`、`SURREAL_NS`、`SURREAL_DB`、`SURREAL_ACCESS`、`API_PREFIX`、`WAIT_SECONDS`

`SELECT ... VERSION` 依赖 versioned SurrealKV。启动 URI 中的 `retention=90d` 将历史版本默认保留 90 天；物理回收发生在 compaction 时，不是到期同一秒的精确 TTL。它只回收版本快照，不会删除普通 `change_event` 行。若改用 `memory` 或不支持版本化的引擎，鉴权、标签和 CRUD 仍可用，但历史接口会返回引擎能力错误。

### 两种启动预设与 GraphQL

| 预设 | 启动参数 | Custom API | `/graphql`（record 用户） |
| --- | --- | --- | --- |
| 加固预设（默认） | `--deny-arbitrary-query record,guest` + Surrealism/bucket/loopback | 可用 | 403 `The HTTP route 'graphql' is forbidden` |
| 只读查询验证预设 | `--deny-arbitrary-query guest --allow-experimental surrealism`（不安装高权限扩展） | 只读业务与查询验证 | 可用，且只返回 NGAC 允许的行 |

`ext::ngac_ddl` 是原生类型落库的**唯一执行器**。`AUTHENTICATE` 只检查 `$auth` 用户存在且 active，不再处理 DDL；项目也不需要 `--allow-eval-query`。批准时 WASM 再次解析结构化 spec 渲染出的封闭类型文法，并通过 BINDINGS 中的受控 root 凭据回连本实例 `/sql`。因此 bucket、digest、BINDINGS、loopback 网络与归档都是运行必需配置，而不是可选实验。普通 `Host::sql()` 仍继承调用者身份，RECORD 直接 DDL 会得到 `IAM error`；显式提权只发生在另一次 root HTTP 请求中。

root HTTP 与调用者回执是两个事务。若 DDL 已提交但调用方断连，请求可能停在 `approved`；可对同一个 approve API 重试，仍然只走扩展且语句幂等。不要把高权限扩展安装到允许 RECORD 任意 `/sql` 的实例：GraphQL 的只读验证预设不安装该扩展，也不用于 DDL 管理。

SurrealDB 4.0 把 `/graphql` 归入 record 用户的可执行查询能力，因此**能否用 GraphQL 由启动参数决定，而不是由 Schema 决定**。加固预设保留"客户端只能通过 Custom API 交互"的边界；只读查询验证预设用于独立的 GraphQL 实例，基础表的 `PERMISSIONS NONE` 仍然拦住直接读表。

```powershell
# 只读查询预设（本地 18002）
surreal start "surrealkv://ngac-data-graphql?versioned=true&retention=90d" --bind 127.0.0.1:18002 --user root --pass root `
  --log warn --deny-arbitrary-query guest --allow-experimental surrealism
$env:SURREAL_URL="http://127.0.0.1:18002"
python scripts\import_surql.py --reset
python scripts\graphql_test.py
```

```bash
# Linux / macOS
surreal start "surrealkv://ngac-data-graphql?versioned=true&retention=90d" --bind 127.0.0.1:18002 --user root --pass root \
  --log warn --deny-arbitrary-query guest --allow-experimental surrealism &
SURREAL_URL=http://127.0.0.1:18002 python scripts/import_surql.py --reset
SURREAL_URL=http://127.0.0.1:18002 python scripts/graphql_test.py
```

### 启动 JS SDK 前端

```powershell
cd frontend
Copy-Item .env.example .env
npm ci
npm run dev
```

Vite 将 `/surreal` 的 HTTP 和 WebSocket 代理到 `http://127.0.0.1:18000`。前端只用 SDK 做原生认证，业务数据全部通过 Custom API；详见 [frontend/README.md](frontend/README.md)。

### 演示账号

| 用户名 | 密码 | 角色 |
| --- | --- | --- |
| `superadmin` | `SuperAdmin#123` | 平台超管（跨租户） |
| `alice` | `Password#123` | Acme 成员 + 财务 |
| `bob` | `Password#123` | Acme 成员（含永久/有限期禁止） |
| `carol` | `Password#123` | Acme 租户管理员 |
| `grace` | `Password#123` | Nova 集团管理员 |
| `dave` | `Password#123` | Globex 成员 |
| `eve` | `Password#123` | Globex 租户管理员 |

## 认证与调用约定

```ts
// JS SDK：原生 RECORD access + WITH REFRESH
const tokens = await db.signin({ namespace, database, access: "app_user", variables });
// tokens = { access, refresh }

// Custom API：只携带最新原生 access JWT
fetch(`${apiBase}/resources`, {
  headers: { Authorization: `Bearer ${tokens.access}` },
});

// 页面只调用封装 logout()；内部执行 revoke(tokens) + invalidate()
await logout();
```

- access 默认 15 分钟，refresh grant/session 默认 30 天。
- SDK 自动续期并轮换 refresh；`auth` 事件同步最新 token 对给 Custom API client。
- `revoke()` 撤销 refresh grant；`invalidate()` 清理当前 SDK 连接。
- 已签发的 access JWT 在其他连接上仍可能存活到自身 `exp`；如需跨连接即时失效，应增加 `AUTHENTICATE + jti` 状态校验。
- 原生 grant 的 `ACCESS ... PURGE` / `ACCESS ... REVOKE` 属于管理运维操作，不暴露为业务 Custom API。

curl 场景可用原生 `/signin` 获取 JWT，完整示例见 [docs/example.md](docs/example.md)。

## GraphQL 只读查询

`framework/surql/46_graphql_readonly.surql` 定义三个只读视图，`DEFINE CONFIG GRAPHQL` 只把它们放进 Schema，`FUNCTIONS NONE`：

| GraphQL 字段 | 视图 | 行级权限 |
| --- | --- | --- |
| `gqlResources` | `gql_resource` | `fn::resource::can_read($ctx.user_node, node)` |
| `gqlNodes` | `gql_node` | 自身节点直通，其余走 `fn::authz::can_read_policy_node` |
| `gqlEntityTags` | `gql_entity_tag` | `fn::tag::can_read($ctx, entity)` |

```graphql
query {
  gqlResources(where: { kind: { eq: "salary" } }, order: { asc: title }, limit: 20) {
    id title kind tenant owner
  }
  gqlResources_aggregate(groupBy: [kind]) { kind count }
  gqlEntityTags(limit: 50) { key entity value_kind value_str value_float value_bool }
}
```

```bash
curl -s -X POST http://127.0.0.1:18002/graphql \
  -H "Surreal-NS: ngac" -H "Surreal-DB: main" \
  -H "Authorization: Bearer $ACCESS" \
  -H "Content-Type: application/json" \
  -d '{"query":"{ gqlResources { id title tenant } }"}'
```

约束与取舍：

- 视图是 `AS SELECT`，只有查询能力；Schema 里的 mutation 只有原生 `signIn` / `signUp`，没有 `create*/update*/delete*`。
- 基础表仍是 `PERMISSIONS NONE`，不进入 Schema；视图权限表达式里调用的函数保留定义者执行上下文，所以 NGAC 图仍可遍历而客户端读不到图。
- GraphQL 没有 middleware，`fn::gql::ctx()` 只从 `$auth` 重建用户/租户/集团/超管标记，忽略 `X-Tenant`。
- 4.0.0 的 `FUNCTIONS INCLUDE` 不会把 `fn::*` 投影成字段（仅有函数时 Schema 生成直接失败），因此只读能力用视图表达，而不是函数白名单。
- 行级谓词按行求值，每行都会重建一次上下文；大结果集请配合 `where` / `limit` / 游标分页使用。

## API 概览（38 条 `DEFINE API` 路由）

除 `GET /health` 外，以下路由都要求原生 Bearer JWT；每个方法都带 `PERMISSIONS WHERE fn::route::allow('<key>')` 钩子，先在路由层裁决，再进 middleware 与服务函数。

| 方法与路径 | 说明 |
| --- | --- |
| `GET /health` | 公开健康检查 |
| `GET /auth/me` | 当前原生用户、租户、集团与 NGAC 上下文（含 `routes` 屏幕清单） |
| `GET /auth/routes` | 当前调用者可访问的 UI / API 清单，前端路由据此渲染 |
| `GET /admin/routes`、`POST /admin/routes` | 路由策略列表 / upsert（仅平台超管） |
| `GET /admin/scopes`、`POST /admin/scopes` | 行范围策略列表 / upsert（仅平台超管） |
| `GET /admin/fields`、`POST /admin/fields` | 字段策略列表 / upsert（仅平台超管） |
| `POST /ngac/check` | 单个操作决策 |
| `POST /ngac/explain` | 决策、阻塞点与活跃/过期证据 |
| `GET /ngac/graph` | 全量 / 集团 / 租户 NGAC 图 |
| `GET /ngac/nodes`、`POST /ngac/nodes` | 节点列表 / 创建 |
| `GET /ngac/nodes/:id`、`PATCH /ngac/nodes/:id`、`DELETE /ngac/nodes/:id` | 节点查询 / 修改 / 删除 |
| `POST /ngac/assign`、`DELETE /ngac/assign/:id` | ASSIGN 创建 / 删除 |
| `POST /ngac/assoc`、`DELETE /ngac/assoc/:id` | ASSOC 创建 / 删除 |
| `POST /ngac/prohibit`、`DELETE /ngac/prohibit/:id` | PROHIBIT 创建 / 删除 |
| `GET /resources`、`POST /resources` | 资源列表 / 创建 |
| `GET /resources/:id`、`PATCH /resources/:id`、`DELETE /resources/:id` | 资源查询 / 更新 / 删除 |
| `GET /search?q=&tenant=&limit=` | 资源标题/正文的 BM25 全文检索，结果按 NGAC 读权限过滤 |
| `GET /history/:table/:id[?at=RFC3339]` | 资源、节点或策略边的时间线与版本快照 |
| `GET /tags/types`、`POST /tags/types` | 命名类型列表 / 平台注册 |
| `GET /tags/types/:id`、`DELETE /tags/types/:id` | 类型与使用量查询 / 始终返回 405，禁止物理删除 |
| `POST /tags/types/:id/deprecate` | 废弃类型并可选登记 replacement；老数据仍可读，新写入关闭 |
| `GET /tags/types/:id/migrate`、`POST /tags/types/:id/migrate` | 迁移审计列表 / dry-run 或执行全量预检迁移 |
| `GET /tags/definitions`、`POST /tags/definitions` | 标签定义列表 / 平台注册 |
| `GET /tags/interfaces`、`POST /tags/interfaces` | 标签接口列表 / 平台注册 |
| `GET /tags/entity/:table/:id` | 读取实体的标签值和已附加接口 |
| `PUT /tags/entity/:table/:id/:key`、`DELETE ...` | 校验并写入 / 删除单个标签值 |
| `POST /tags/entity/:table/:id/interface` | 预检并附加接口、填默认值 |
| `DELETE /tags/entity/:table/:id/interface/:interface` | 分离接口但保留标签值 |
| `POST /tags/query` | 按 selector 查询并执行实体读权限过滤 |
| `POST /admin/groups` | 创建集团及默认节点与策略边 |
| `GET /admin/tenants`、`POST /admin/tenants` | 租户列表 / 创建 |
| `POST /admin/users` | 创建应用用户并分配 UA |
| `GET /admin/types/requests[?status=]` | 原生类型请求列表（超管全量，租户/集团管理员仅本作用域） |
| `POST /admin/types/requests` | 提交 `DEFINE TYPE` 请求：body 为**结构化 spec**（`scalar`/`enum`/`record`/`array`/`option`/`set`/`union`/`object`，最多 8 层），由库内 `fn::ddl::render_spec()` 渲染，不再接受自由文本 SurrealQL（超管、租户管理员、集团管理员） |
| `POST /admin/types/requests/:id/approve`、`.../reject` | 批准 / 驳回（仅平台超管） |

## 测试与 CI

- `python scripts/import_surql.py [--reset]`：按 schema → tag schema/events → NGAC/tag core → auth → services → routes → seed 顺序导入，每条都是可重复执行的当前状态。
- `python scripts/validate_data.py`：检查样例完整性、轻量边、内联缓存、版本读取、原生认证边界和标签类型/值，断言 38 条路由且**每条方法都被 `fn::route::allow()` 钩住**，并对 6 条热点权限查询断言命中声明索引（不得退化为 `TableScan`）。
- `python scripts/e2e_test.py`：覆盖 NGAC 决策、审计、图、CRUD、同步事件、历史快照、标签递归校验、日期/引用标量、默认值、接口、selector、**类型废弃/老数据兼容/dry-run/全量迁移/失败中止与迁移审计**、原生类型请求队列和权限隔离，以及**三层策略的库内执裁**（清单因用户而异、`mode=ngac` 走图、匿名 401 而非 403、成员 403、路由开关即时生效、字段掩码/隐藏随角色变化、写守卫返回 `field_forbidden`、行范围策略切换）。
- `python scripts/install_extension.py`：重算必需 `.surli` 的 MANIFEST digest，安装 `ext::ngac_ddl`、bucket、ABI 5 BINDINGS 和最小网络/函数能力。
- `python scripts/verify_extension.py`：在独立 probe 实例验证普通调用者事务不会自动提权、显式 root 代理可同步建枚举/复合类型，以及注入在 HTTP 前被拒绝。
- `python scripts/validate_types.py`：校验队列与类型注册表一致；所有 `applied` 都有对应类型且 `applied_via=extension`，手工请求都带 spec，执行语句与渲染结果一致；旧 `auto_apply/apply/mark_failed` 不存在，`AUTHENTICATE` 不含任何 DDL 逻辑，`tag_value`/`tag_kind` 覆盖全部标量。批准接口同步完成落库，登录/续期不会处理队列。
- `python scripts/validate_changes.py`：校验 7 张审计表的 `CHANGEFEED 90d INCLUDE ORIGINAL`、样例写入确实进入变更流，并用一次性探针表验证「更新记录旧值 JSON Patch、删除保留整行」语义。
- `python scripts/show_changes.py --table resource --limit 20`：运维侧读取原生变更流（versionstamp / 动作 / 变更路径），支持 `--since <versionstamp|RFC3339>` 与 `--record`。
- `python scripts/graphql_test.py`：校验 GraphQL Schema 只有只读视图与 `signIn`/`signUp`、行级可见性与 Custom API 一致、filter/aggregate/游标分页可用；在加固预设下自动记为 SKIP。默认请求 `http://127.0.0.1:18000`，验证只读预设时用 `SURREAL_URL=http://127.0.0.1:18002 python scripts/graphql_test.py`。
- `cd frontend; npm run lint; npm run build`：前端 TypeScript、ESLint 与生产构建。
- `cd frontend; npm run test:sdk`：真实 SDK 注册、`WITH REFRESH` token 对、`$auth`、NGAC、资源、封装登出和 revoked refresh 重放失败。
- GitHub Actions 在 Runner 临时目录启动 **versioned SurrealKV + `retention=90d`**，安装必需扩展，并用隔离 probe 实例验证权限边界，再执行相同的数据、历史、标签与前端验证；`graphql` 作业单独用不安装高权限扩展的只读查询预设启动 18003 并运行 GraphQL 套件。

## GitHub Pages

`.github/workflows/pages.yml` 会在 Runner 临时目录启动 versioned SurrealKV（`retention=90d`）、导入数据、执行真实前端 SDK/Custom API 验证，再发布静态前端。默认不需要持久数据库；Action 结束后临时数据随 Runner 回收，公开 Pages 使用 `https://surrealdb.invalid` 占位地址，因此静态页可访问但不能继续登录和查询。

只有希望公开 Pages 长期连接真实数据库时，才配置 `VITE_SURREAL_HTTP` 等仓库变量、独立部署 SurrealDB 并开放 CORS/WSS。详见 [frontend/README.md](frontend/README.md)。

## 升级与安全说明

- 工程只保留当前状态的 SurQL，不再携带历史数据迁移脚本；升级已有实例请先备份再按新 schema 重建或自行编写一次性脚本。历史只对新存储支持范围内的版本可读，切换引擎不会凭空补出旧快照；90 天保留期也只影响版本快照，不清理 `change_event` 普通记录。
- 生产环境请替换演示密码、启用 TLS、修改 root 凭据，并限制 `/sql` 管理面访问。带 `ext::ngac_ddl` 的实例必须继续禁止 RECORD/GUEST 任意 `/sql`；BINDINGS 中的高权限凭据应交由受控 secret/密钥管理，`.surli` 应启用签名并进行供应链审查。root 回连是独立事务，不能用业务回滚假装撤销已提交 DDL。
- 样例公开 SIGNUP 默认开通为 Acme 成员，仅用于演示；生产应改为邀请或管理员审核开通。
