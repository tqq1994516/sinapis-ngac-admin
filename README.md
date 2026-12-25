# SurrealDB 4.0 NGAC 后台权限管理脚手架

基于 **SurrealDB 4.0.0 + SurrealKV（versioned=true&retention=90d）** 的可运行后台权限管理系统。业务接口通过 `DEFINE API` + middleware + function 实现，不依赖外部后端服务；认证采用原生 **`RECORD access + WITH REFRESH`（JS SDK 前端）**。项目包含 NGAC 鉴权与审计、节点/策略边/资源 CRUD、类型化标签、永久与有限期授权/禁止、同步事件自动化、保留 90 天的 `VERSION` 历史快照，以及平台超管跨租户和集团管理员部分跨租户能力。运行时 `DEFINE TYPE` 由必需的 **Surrealism/WASM 数据库级 EDITOR 代理**同步执行。

项目分为两部分：

1. **主体框架**：`framework/surql/` 建模与实现 + [docs/framework.md](docs/framework.md) 设计说明。
2. **样例场景与实际使用**：`example/seed/` 样例数据 + [docs/example.md](docs/example.md) 演示流程与决策矩阵。

## 架构总览

```mermaid
flowchart TB
    subgraph CLIENT["浏览器管理端"]
        direction LR
        UI["React 前端<br/>资源 · NGAC · 标签 · 策略控制台"]
        SDK["SurrealDB JS SDK<br/>signup · signin · refresh<br/>revoke · invalidate"]
        HTTP["Custom API Client<br/>Bearer access JWT"]
        UI --> SDK
        UI --> HTTP
    end

    subgraph DATABASE["主实例 · SurrealDB 4.0 · ngac / main"]
        direction TB
        AUTH["原生 RECORD access<br/>auth_session + WITH REFRESH<br/>独立会话 · 最后登录时间 · jti 撤销"]
        API["DEFINE API<br/>方法级 PERMISSIONS + Middleware"]
        SERVICE["fn::* 数据库服务<br/>CRUD · Search · Tags · History · Admin"]
        POLICY["统一权限判定<br/>route_policy · row_scope · field_policy<br/>NGAC check / explain"]
        CACHE["NGAC 两级用户闭包缓存<br/>request.context + auth_session<br/>generation + 最近 ASSIGN 到期"]
        GRAPH[("NGAC 策略图<br/>node · assign · assoc · prohibit · govern")]
        DATA[("组织与业务数据<br/>group · tenant · app_user · auth_session · resource<br/>tag_type · entity_tag")]
        AUTO["同步 EVENT + CHANGEFEED<br/>资源节点联动 · change_event 时间线"]
        HISTORY[("Versioned SurrealKV<br/>VERSION 快照 · retention 90d")]
        DDL["type_ddl 申请与审批<br/>同步结果 · 失败回执 · 幂等重试"]

        AUTH -->|"认证后的 $auth + $auth.user"| API
        AUTH -->|"命中复用 / 失效重建"| CACHE
        API --> SERVICE
        API --> POLICY
        SERVICE --> POLICY
        CACHE -->|"纯读用户闭包"| POLICY
        POLICY -->|"实时对象、禁止、关联与 PC 覆盖"| GRAPH
        SERVICE -->|"读写"| DATA
        DATA -->|"数据变更触发"| AUTO
        AUTO -->|"资源联动与时间线"| DATA
        AUTO -->|"ASSIGN / 结构变化递增 generation"| CACHE
        GRAPH --> HISTORY
        DATA --> HISTORY
        SERVICE -->|"结构化类型申请 / 审批"| DDL
    end

    subgraph READONLY["独立 GraphQL 只读实例 · 不安装高权限扩展"]
        direction LR
        GQL["GraphQL<br/>gql_* AS SELECT 只读视图"]
        GQLPOLICY["行级 PERMISSIONS<br/>复用 NGAC 判定"]
        GQL --> GQLPOLICY
    end

    subgraph EXTENSION["Surrealism / WASM · 唯一 DDL 执行器"]
        WASM["ext::ngac_ddl::apply_type()<br/>封闭文法二次解析 · 受控能力"]
    end

    NATIVE["本实例数据库级 EDITOR /sql<br/>仅执行一条 DEFINE TYPE OVERWRITE"]

    SDK -->|"原生注册 / 登录 / 续期 / refresh 撤销"| AUTH
    HTTP -->|"业务请求 + 会话管理 / 登出"| API
    UI -. 可选只读查询 .-> GQL
    GQLPOLICY -. 同一框架与权限语义 .-> POLICY
    DDL -->|"唯一扩展调用"| WASM
    WASM -->|"数据库级最小权限代理"| NATIVE
    NATIVE -->|"原生类型定义"| DATA

    classDef entry fill:#dbeafe,stroke:#2563eb,color:#172554;
    classDef policy fill:#ede9fe,stroke:#7c3aed,color:#2e1065;
    classDef store fill:#dcfce7,stroke:#16a34a,color:#14532d;
    classDef extension fill:#ffedd5,stroke:#ea580c,color:#7c2d12;
    class SDK,HTTP,AUTH,API,GQL,GQLPOLICY entry;
    class SERVICE,POLICY,CACHE,AUTO,DDL policy;
    class GRAPH,DATA,HISTORY store;
    class WASM,NATIVE extension;
```

核心边界：**JS SDK 负责原生注册、登录、续期和 grant 撤销；业务、会话查询与数据库登出统一经过 Custom API。每次登录创建一条 `auth_session`，原生 token 身份稳定指向该会话，业务账号由 `session.user` 关联；当前设备与全设备登出分别控制。用户向上闭包在请求上下文与设备会话中两级复用，ASSIGN 或结构变化同步失效，最终 ASSOC/PROHIBIT 决策仍逐次实时计算。基础表不直接暴露，GraphQL 只提供独立只读视图，运行时类型 DDL 只能经 Surrealism 扩展同步执行。**

## 目录结构

```text
.
├── framework/surql/
│   ├── 00_bootstrap.surql          # namespace / database 初始化
│   ├── 10_schema.surql             # 表、字段、索引、INLINE 配置与会话闭包缓存
│   ├── 12_tag_schema.surql         # 类型、标签、接口与实体标签关系
│   ├── 15_events.surql             # 同步资源事件、change_event 与缓存 generation 失效
│   ├── 20_ngac_core.surql          # NGAC 闭包、上下文决策、实时 check 与 explain
│   ├── 25_tag_core.surql           # 标签 Schema/递归值校验、权限与 selector
│   ├── 30_auth_authz.surql         # RECORD access、缓存 resolver、AUTHENTICATE 与 middleware
│   ├── 34_policy.surql             # 路由 / 行 / 字段三层策略表与库内校验函数
│   ├── 40_api_services_auth.surql  # 身份、会话列表、当前设备与全设备登出
│   ├── 41_api_services_ngac.surql  # check / explain / graph、节点与策略边 CRUD
│   ├── 42_api_services_resources.surql # 资源 CRUD + BM25 检索
│   ├── 43_api_services_admin.surql # 集团 / 租户 / 用户开通
│   ├── 44_api_services_history.surql # VERSION 历史时间线与快照
│   ├── 45_api_services_tags.surql  # 标签注册、写入、接口与 selector API
│   ├── 46_graphql_readonly.surql   # GraphQL 只读视图与 $auth 派生上下文
│   ├── 47_type_ddl.surql          # 结构化类型申请、审批与唯一扩展执行器调用
│   ├── 48_tag_lifecycle.surql     # Tag 类型废弃、全量预检、迁移与审计
│   ├── 50_api_routes.surql         # 41 条 DEFINE API 路由（方法级 PERMISSIONS 钩子）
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
├── extensions/probe/               # WASM 源码、锁文件与构建脚本；.surli 为忽略的本地输出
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

- **原生认证与多设备会话**：`DEFINE ACCESS app_user ON DATABASE TYPE RECORD ... WITH REFRESH` 的 SIGNUP/SIGNIN 返回 `auth_session`；JS SDK 负责注册、登录、token 恢复与续期、`revoke()` 和 `invalidate()`。每次登录创建独立会话，原生 access JWT 的 `ID` 与 refresh grant subject 都稳定指向该会话；`auth_session` 保存设备级状态、到期/退出时间和未过期 access jti 摘要，`app_user` 保存账号资料及在线状态投影，不保存原始 token。
- **Custom API 与分级即时登出**：所有受保护请求使用 `Authorization: Bearer <原生JWT>`，middleware 只信任 `$auth` 并通过 `$auth.user` 获取账号。`POST /auth/logout` 只退出当前会话，`POST /auth/logout-all` 退出账号全部会话；offline 会话的 access 与 refresh 都立即被拒绝，其他在线设备不受影响。前端封装随后撤销当前 refresh grant 并清理 SDK 连接。
- **原生身份与会话接口**：`GET /auth/me` 返回账号安全投影、当前 session 安全投影和公开 NGAC 上下文；`GET /auth/sessions` 只返回本账号的脱敏会话列表并标记 `current/active`；`GET /auth/routes` 返回当前调用者的页面和接口清单。密码哈希、jti 摘要、内部用户闭包及缓存元数据均不暴露。
- **数据驱动的三层策略**：`route_policy`（`api:<method>:<path>` / `ui:<screen>`，mode 可为 authenticated / platform / tenant_admin / group_admin / ngac / never）由 `DEFINE API ... FOR <method> PERMISSIONS WHERE fn::route::allow('<key>')` 在每个方法上执裁；`row_scope`（ngac / tenant / all / none）决定服务函数的行范围；`field_policy`（read_role + mask/hide、write_role=none → `403 field_forbidden`）决定列掩码与可写性。三者都是表数据，改一行即生效，无需重启或部署。
- **前端零硬编码路由**：`GET /auth/routes` 返回数据库为当前调用者裁剪出的屏幕清单，前端 `RequireRoute` / `PolicyGate` 只渲染清单里的页面与区块，直接输入 URL 也会落到「无权限」面板；导航项同样来自清单。
- **NGAC 鉴权**：PC / UA / OA / object 节点与 ASSIGN / ASSOC / PROHIBIT 三类边；支持永久和有限期授权/禁止。普通 `check()` 只返回精简决策，`explain()` 才计算完整闭包与阻塞证据；递归共享统一时间戳，PC 覆盖使用一次多源 BFS。
- **两级用户闭包缓存**：middleware 建立 `request.context.ctx.user_closure`，供同一次请求的服务函数复用；每条 `auth_session` 保存跨请求的用户节点、闭包、generation、构建时间和有效期。只有原生 `AUTHENTICATE` 写缓存，路由、middleware 与 GraphQL 全部使用纯读 resolver；认证阶段的返回值不被当作请求上下文。ASSIGN 和关键结构变化同步递增全局 generation，闭包内有限 ASSIGN 的最早到期与设备会话到期共同约束有效期，登出立即清空。对象闭包、ASSOC、PROHIBIT、PC 覆盖与最终 allow/deny 永远实时计算。
- **类型化标签**：支持 record、variant、enum、flags、union、list、option、tuple、map、alias；基础标量是 `str / float / bool / datetime / record / range<min,max>`（range 是带上下界的数值），明确不支持 `result`；标签值固定命名类型版本，接口可填默认值，selector 逐条执行实体读权限过滤。
- **图执行优化**：资源治理使用无属性 `LIGHTWEIGHT govern`；`node` 配置 `INLINE EDGES 128 INLINE REFERENCES 64`，图遍历与 `<~` 反查可命中内联缓存，超容量自动回退索引。
- **同步事件**：资源创建、标题同步、删除清理由事务内 EVENT 自动完成；策略和资源变更自动写入 `change_event`，不使用非确定性的异步鉴权副作用。
- **版本历史**：`GET /history/:table/:id` 返回时间线和快照；`?at=` 通过 `SELECT ... VERSION` 读取任意时间点，包括删除前状态；SurrealKV 配置 `retention=90d`，由 compaction 回收过期历史版本。
- **原生变更流**：`resource / node / assign / assoc / prohibit / app_user / entity_tag` 全部声明 `CHANGEFEED 90d INCLUDE ORIGINAL`，保留每行变更的旧值 JSON Patch 与删除前整行；只经 root 的 `SHOW CHANGES` 读取（`scripts/show_changes.py`），不暴露为业务接口，也不替代带 actor 的 `change_event` 时间线。
- **全文检索**：`resource.search_text` 是原生存储型 `VALUE title + ' ' + content`，创建和更新由引擎同步维护；`GET /search?q=` 走 `ngac_text` 分析器（class+camel + ngram(2,2)）与 BM25 索引，再批量执行行/字段策略，跨租户与禁令都不会泄漏。
- **权限审计**：`/ngac/explain` 返回阻塞点、缺失 PC、活跃/过期证据；`/ngac/graph` 支持平台、集团、租户作用域。
- **CRUD**：节点、策略边和资源，包含环检测、策略对校验、引用保护和 object 节点联动。
- **多租户**：平台超管跨租户；集团管理员可查看本集团图并配置部分跨租户策略。
- **扩展 DDL 通道**：结构化类型申请经平台超管审批后，由 `ext::ngac_ddl::apply_type()` 在 WASM 内再次解析封闭类型文法，再用受保护的数据库级 EDITOR 凭据回连本实例 `/sql` 执行一条 `DEFINE TYPE OVERWRITE`；成功/失败同步写回审计。扩展不提供任意 SQL 导出。
- **GraphQL 只读查询**：`/graphql` 只暴露 `gql_resource` / `gql_node` / `gql_entity_tag` 三个 `AS SELECT` 只读视图，行级 `PERMISSIONS` 复用同一套 NGAC 判定；支持字段选择、`where`/`filter`、`order`、`limit`/`start`、聚合、游标分页和 `version`，不产生任何表写入 mutation，写操作仍走 Custom API。

## 快速开始

### 环境要求

- SurrealDB **4.0.0**
- Python 3.10+（构建/安装/校验扩展归档需要 `zstandard==0.23.0`，其余脚本只使用标准库）
- Node.js 22+（前端与 JS SDK smoke）
- PowerShell 7、Rust stable + `wasm32-wasip2`、wasm-tools 1.264.0（从源码构建 `.surli`）

### 启动数据库并验证

```powershell
# 终端 1：版本化 SurrealKV + 必需的扩展/bucket/loopback 能力
$env:SURREAL_BUCKET_FOLDER_ALLOWLIST = "$PWD\extensions\probe\dist"
surreal start "surrealkv://ngac-data?versioned=true&retention=90d" --bind 127.0.0.1:18000 --user root --pass root `
  --log warn --deny-arbitrary-query record,guest `
  --allow-experimental surrealism --allow-net 127.0.0.1:18000

# 终端 2：先从源码构建归档；reset 会重建 namespace，因此先导入，再安装扩展
python -m pip install zstandard==0.23.0
rustup target add wasm32-wasip2
pwsh extensions\probe\build.ps1  # wasm-tools 不在 PATH 时传 -WasmTools <路径>
python scripts\import_surql.py --reset
python scripts\install_extension.py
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
rustup target add wasm32-wasip2
pwsh extensions/probe/build.ps1
python scripts/import_surql.py --reset
python scripts/install_extension.py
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

`ext::ngac_ddl` 是原生类型落库的**唯一执行器**。批准时 WASM 再次解析结构化 spec 渲染出的封闭类型文法，并通过表达式 BINDINGS 从 `PERMISSIONS NONE` 的凭据记录读取数据库级 EDITOR 身份，回连本实例 `/sql`。bucket、digest、BINDINGS、loopback 网络与归档都是运行必需配置；扩展只导出 `apply_type()` 和纯健康检查 `add()`。

数据库 EDITOR `/sql` 与调用者回执是两个事务。若 DDL 已提交但调用方断连，请求可能停在 `approved`；可对同一个 approve API 重试，仍然只走扩展且语句幂等。GraphQL 的只读验证预设不安装该扩展，也不用于 DDL 管理。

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

// 页面只调用封装：数据库状态变更 → revoke(tokens) → invalidate()
await logout();       // 当前设备
// await logoutAll(); // 或退出账号的全部设备
```

- access 默认 15 分钟，refresh grant/session 默认 30 天。每次 SIGNUP/SIGNIN 创建新的 `auth_session`；refresh 只轮换 token，不新增设备，也不改变 token 的会话 ID。
- SDK 自动续期并轮换 refresh；`auth` 事件同步最新 token 对给 Custom API client。登录和 refresh 更新当前会话的 `last_login_at`，普通业务请求不重复更新时间。
- `POST /auth/logout` 只 offline 当前会话并撤销其未过期 access jti；其他在线会话不受影响。`POST /auth/logout-all` offline 本账号全部会话，使所有设备的 access 与 refresh 立即不可用。
- 两种前端封装都会随后 `revoke()` 当前 refresh grant、`invalidate()` 清理当前 SDK 连接；全设备登出不依赖当前 SDK 能否枚举其他设备的 grant，而是由数据库在 AUTHENTICATE 阶段拒绝 offline 会话。
- 重新登录创建新会话，不会复活旧会话或旧 jti；过期摘要由后续认证请求清理，原始 token 永不入库。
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
- GraphQL 没有 middleware，`fn::gql::principal()` 校验 `$auth` 对应的 online 会话，通过 `$auth.user` 重建身份，并以纯读 resolver 取得会话闭包；资源和标签行权限复用该闭包，节点视图的管理角色使用完整 `fn::gql::ctx()`。这些路径忽略 `X-Tenant`，缓存 miss 时现场计算但不写库。
- 4.0.0 的 `FUNCTIONS INCLUDE` 不会把 `fn::*` 投影成字段（仅有函数时 Schema 生成直接失败），因此只读能力用视图表达，而不是函数白名单。
- 行级谓词仍按行求值；大结果集请配合 `where` / `limit` / 游标分页使用。

## API 概览（41 条 `DEFINE API` 路由）

除 `GET /health` 外，以下路由都要求原生 Bearer JWT；每个方法都带 `PERMISSIONS WHERE fn::route::allow('<key>')` 钩子，先在路由层裁决，再进 middleware 与服务函数。

| 方法与路径 | 说明 |
| --- | --- |
| `GET /health` | 公开健康检查 |
| `GET /auth/me` | 当前账号安全投影、当前会话安全投影、登录时间与 NGAC 上下文（含 `routes` 屏幕清单） |
| `GET /auth/sessions` | 本账号的脱敏多设备会话列表，标记 `current/active` |
| `POST /auth/logout` | 当前会话置为 offline 并撤销其未过期 access jti，实现当前设备即时登出 |
| `POST /auth/logout-all` | 本账号全部会话置为 offline 并撤销各自 access jti，实现全设备即时登出 |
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
| `POST /admin/types/requests` | 提交 `DEFINE TYPE` 请求：body 为**结构化 spec**（`scalar`/`enum`/`record`/`array`/`option`/`set`/`union`/`object`，最多 8 层），由库内 `fn::ddl::render_spec()` 渲染（超管、租户管理员、集团管理员） |
| `POST /admin/types/requests/:id/approve`、`.../reject` | 批准 / 驳回（仅平台超管） |

## 测试与 CI

- `python scripts/import_surql.py [--reset]`：按 schema → tag schema/events → NGAC/tag core → auth → services → routes → seed 顺序导入，每条都是可重复执行的当前状态。
- `python scripts/validate_data.py`：检查样例完整性、轻量边、内联缓存、版本读取、原生会话边界和标签类型/值，断言 41 条路由且**每条方法都被 `fn::route::allow()` 钩住**，并对 7 条热点权限/会话查询断言命中声明索引（不得退化为 `TableScan`）。
- `python scripts/e2e_test.py`：覆盖 NGAC 决策、审计、图、CRUD、同步事件、历史快照、标签递归校验、日期/引用标量、默认值、接口、selector、**类型废弃/老数据兼容/dry-run/全量迁移/失败中止与迁移审计**、原生类型请求队列和权限隔离，以及**三层策略的库内执裁**（清单因用户而异、`mode=ngac` 走图、匿名 401 而非 403、成员 403、路由开关即时生效、字段掩码/隐藏随角色变化、写守卫返回 `field_forbidden`、行范围策略切换）。
- `python scripts/install_extension.py`：重算必需 `.surli` 的 MANIFEST digest，安装 `ext::ngac_ddl`、bucket、ABI 5 BINDINGS 和最小网络/函数能力。
- `python scripts/verify_extension.py`：在独立 probe 实例验证数据库 EDITOR 的 IAM/跨库隔离、INFO 秘密保护、无任意 SQL 导出、同步建枚举/复合类型，以及注入在 HTTP 前被拒绝。
- `python scripts/validate_types.py`：校验队列与类型注册表一致；所有 `applied` 都有对应类型且 `applied_via=extension`，手工请求都带 spec，执行语句与渲染结果一致；spec renderer、`fn::ddl::apply_one()`、原生会话校验和 `WITH REFRESH` 配置齐全，`tag_value`/`tag_kind` 覆盖全部标量。
- `python scripts/validate_changes.py`：校验 7 张审计表的 `CHANGEFEED 90d INCLUDE ORIGINAL`、样例写入确实进入变更流，并用一次性探针表验证「更新记录旧值 JSON Patch、删除保留整行」语义。
- `python scripts/show_changes.py --table resource --limit 20`：运维侧读取原生变更流（versionstamp / 动作 / 变更路径），支持 `--since <versionstamp|RFC3339>` 与 `--record`。
- `python scripts/graphql_test.py`：校验 GraphQL Schema 只有只读视图与 `signIn`/`signUp`、行级可见性与 Custom API 一致、filter/aggregate/游标分页可用；在加固预设下自动记为 SKIP。默认请求 `http://127.0.0.1:18000`，验证只读预设时用 `SURREAL_URL=http://127.0.0.1:18002 python scripts/graphql_test.py`。
- `cd frontend; npm run lint; npm run build`：前端 TypeScript、ESLint 与生产构建。
- `cd frontend; npm run test:sdk`：用两个独立 SDK 连接验证真实注册与 `WITH REFRESH`、refresh 保持同一会话且不新增设备、当前设备登出不影响另一设备、旧 refresh 防重放、重新登录创建新会话且不复活旧 token，以及全设备登出后所有 access/refresh 立即失效；同时覆盖登录时间、token 元数据保护、NGAC 与资源调用。
- GitHub Actions 在 Runner 临时目录启动 **versioned SurrealKV + `retention=90d`**，安装必需扩展，并用隔离 probe 实例验证权限边界，再执行相同的数据、历史、标签与前端验证；`graphql` 作业单独用不安装高权限扩展的只读查询预设启动 18003 并运行 GraphQL 套件。

## GitHub Pages

`.github/workflows/pages.yml` 会在 Runner 临时目录启动 versioned SurrealKV（`retention=90d`）、导入数据、执行真实前端 SDK/Custom API 验证，再发布静态前端。默认不需要持久数据库；Action 结束后临时数据随 Runner 回收，公开 Pages 使用 `https://surrealdb.invalid` 占位地址，因此静态页可访问但不能继续登录和查询。

只有希望公开 Pages 长期连接真实数据库时，才配置 `VITE_SURREAL_HTTP` 等仓库变量、独立部署 SurrealDB 并开放 CORS/WSS。详见 [frontend/README.md](frontend/README.md)。

## 升级与安全说明

- SurQL 文件按当前 schema 幂等导入。升级已有实例请先备份，再按目标 schema 重建或编写一次性升级脚本；`VERSION` 可读取存储保留范围内的快照，90 天保留期只影响版本快照，不清理 `change_event` 普通记录。
- 生产环境请替换演示密码、启用 TLS、修改 bootstrap root 凭据，并限制 `/sql` 管理面访问。带 `ext::ngac_ddl` 的实例必须继续禁止 RECORD/GUEST 任意 `/sql`；数据库 EDITOR 凭据只保存在 `PERMISSIONS NONE` 的记录中，BINDINGS 不展开密码字面量。生产还应使用签名 `.surli`、受控 secret 管理和供应链审查。扩展回连是独立事务，不能用业务回滚撤销已提交 DDL。
- 样例公开 SIGNUP 默认开通为 Acme 成员，仅用于演示；生产应改为邀请或管理员审核开通。
