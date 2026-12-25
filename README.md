# SurrealDB 4.0 NGAC 后台权限管理脚手架

基于 **SurrealDB 4.0.0 + SurrealKV（versioned=true&retention=90d）** 的可运行后台权限管理系统。业务接口通过 `DEFINE API` + middleware + function 实现，不依赖外部后端服务；认证只保留原生 **`RECORD access + WITH REFRESH`（JS SDK 前端）**。项目包含 NGAC 鉴权与审计、节点/策略边/资源 CRUD、类型化标签、永久与有限期授权/禁止、同步事件自动化、保留 90 天的 `VERSION` 历史快照，以及平台超管跨租户和集团管理员部分跨租户能力。

项目分为两部分：

1. **主体框架**：`framework/surql/` 建模与实现 + [docs/framework.md](docs/framework.md) 设计说明。
2. **样例场景与实际使用**：`example/seed/` 样例数据 + [docs/example.md](docs/example.md) 演示流程与决策矩阵。

## 目录结构

```text
.
├── framework/surql/
│   ├── 00_bootstrap.surql          # namespace / database 初始化
│   ├── 10_schema.surql             # 表、字段、索引、LIGHTWEIGHT 与 INLINE 缓存
│   ├── 11_graph_migration.surql    # 旧资源治理 ASSIGN -> GOVERN 幂等迁移
│   ├── 12_tag_schema.surql         # 类型、标签、接口与实体标签关系
│   ├── 15_events.surql             # 同步资源生命周期事件与 change_event 时间线
│   ├── 20_ngac_core.surql          # NGAC 闭包、决策、explain 核心函数
│   ├── 25_tag_core.surql           # 标签 Schema/递归值校验、权限与 selector
│   ├── 30_auth_authz.surql         # RECORD access、$auth middleware、权限辅助
│   ├── 40_api_services_auth.surql  # 原生身份查询 /auth/me
│   ├── 41_api_services_ngac.surql  # check / explain / graph、节点与策略边 CRUD
│   ├── 42_api_services_resources.surql # 资源 CRUD
│   ├── 43_api_services_admin.surql # 集团 / 租户 / 用户开通
│   ├── 44_api_services_history.surql # VERSION 历史时间线与快照
│   ├── 45_api_services_tags.surql  # 标签注册、写入、接口与 selector API
│   └── 50_api_routes.surql         # 27 条 DEFINE API 路由
├── example/seed/                   # 样例组织、策略、资源与 40_typed_tags.surql
├── scripts/
│   ├── import_surql.py             # 按顺序导入，支持 --reset
│   ├── validate_data.py            # 数据、模型和原生认证边界校验
│   └── e2e_test.py                 # 原生 Bearer JWT + Custom API 端到端测试
├── frontend/
│   ├── src/lib/surreal-auth.ts     # 原生 signup/signin/续期/revoke/invalidate
│   ├── src/lib/custom-api.ts       # 原生 Bearer JWT + Custom API client
│   ├── src/pages/HomePage/         # 资源、NGAC 检查、审计与图页面
│   └── scripts/sdk-smoke.mjs       # 真实 WITH REFRESH 与封装登出验证
└── .github/workflows/
    ├── ci.yml                      # 启动、导入、数据校验、E2E、前端构建与 SDK smoke
    └── pages.yml                   # 临时数据库验证 + GitHub Pages 部署
```

## 功能特性

- **单一原生认证**：`DEFINE ACCESS app_user ON DATABASE TYPE RECORD ... WITH REFRESH`；JS SDK 负责注册、登录、token 恢复与续期、`revoke()` 和 `invalidate()`。
- **Custom API 只处理业务**：所有受保护请求使用 `Authorization: Bearer <原生JWT>`，middleware 只信任 `$auth`。
- **无自定义认证接口**：不存在 `/auth/login`、`/auth/refresh`、`/auth/logout`；`X-Access-Token` 与 `Authorization: Token` 不是回退路径。
- **NGAC 鉴权**：PC / UA / OA / object 节点与 ASSIGN / ASSOC / PROHIBIT 三类边；支持永久和有限期授权/禁止。
- **类型化标签**：支持 record、variant、enum、flags、union、list、option、tuple、map、alias；基础标量只有 `str / float / bool`，明确不支持 `result`；标签值固定命名类型版本，接口可填默认值，selector 逐条执行实体读权限过滤。
- **图执行优化**：资源治理使用无属性 `LIGHTWEIGHT govern`；`node` 配置 `INLINE EDGES 128 INLINE REFERENCES 64`，图遍历与 `<~` 反查可命中内联缓存，超容量自动回退索引。
- **同步事件**：资源创建、标题同步、删除清理由事务内 EVENT 自动完成；策略和资源变更自动写入 `change_event`，不使用非确定性的异步鉴权副作用。
- **版本历史**：`GET /history/:table/:id` 返回时间线和快照；`?at=` 通过 `SELECT ... VERSION` 读取任意时间点，包括删除前状态；SurrealKV 配置 `retention=90d`，由 compaction 回收过期历史版本。
- **权限审计**：`/ngac/explain` 返回阻塞点、缺失 PC、活跃/过期证据；`/ngac/graph` 支持平台、集团、租户作用域。
- **CRUD**：节点、策略边和资源，包含环检测、策略对校验、引用保护和 object 节点联动。
- **多租户**：平台超管跨租户；集团管理员可查看本集团图并配置部分跨租户策略。

## 快速开始

### 环境要求

- SurrealDB **4.0.0**
- Python 3.10+（脚本只使用标准库）
- Node.js 22+（前端与 JS SDK smoke）

### 启动数据库并验证

```powershell
# 终端 1：启动启用版本化的 SurrealKV（本地数据保存在 ngac-data）
surreal start "surrealkv://ngac-data?versioned=true&retention=90d" --bind 127.0.0.1:18000 --user root --pass root `
  --log warn --deny-arbitrary-query record,guest

# 终端 2：项目根目录
python scripts\import_surql.py --reset
python scripts\validate_data.py
python scripts\e2e_test.py
```

```bash
# Linux / macOS
surreal start "surrealkv://ngac-data?versioned=true&retention=90d" --bind 127.0.0.1:18000 --user root --pass root \
  --log warn --deny-arbitrary-query record,guest &

python scripts/import_surql.py --reset
python scripts/validate_data.py
python scripts/e2e_test.py
```

- 数据库：`http://127.0.0.1:18000`
- Custom API 前缀：`http://127.0.0.1:18000/api/ngac/main`
- 可覆盖环境变量：`SURREAL_URL`、`SURREAL_NS`、`SURREAL_DB`、`SURREAL_ACCESS`、`API_PREFIX`、`WAIT_SECONDS`

`SELECT ... VERSION` 依赖 versioned SurrealKV。启动 URI 中的 `retention=90d` 将历史版本默认保留 90 天；物理回收发生在 compaction 时，不是到期同一秒的精确 TTL。它只回收版本快照，不会删除普通 `change_event` 行。若改用 `memory` 或不支持版本化的引擎，鉴权、标签和 CRUD 仍可用，但历史接口会返回引擎能力错误。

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

## API 概览（27 条 `DEFINE API` 路由）

除 `GET /health` 外，以下路由都要求原生 Bearer JWT。

| 方法与路径 | 说明 |
| --- | --- |
| `GET /health` | 公开健康检查 |
| `GET /auth/me` | 当前原生用户、租户、集团与 NGAC 上下文 |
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
| `GET /history/:table/:id[?at=RFC3339]` | 资源、节点或策略边的时间线与版本快照 |
| `GET /tags/types`、`POST /tags/types` | 命名类型列表 / 平台注册 |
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

## 测试与 CI

- `python scripts/import_surql.py [--reset]`：按 schema → graph migration → tag schema/events → NGAC/tag core → auth → services → routes → seed 顺序导入。
- `python scripts/validate_data.py`：检查样例完整性、轻量边、内联缓存、版本读取、原生认证边界和标签类型/值。
- `python scripts/e2e_test.py`：覆盖 NGAC 决策、审计、图、CRUD、同步事件、历史快照，以及标签递归校验、默认值、接口、selector 和权限隔离。
- `cd frontend; npm run lint; npm run build`：前端 TypeScript、ESLint 与生产构建。
- `cd frontend; npm run test:sdk`：真实 SDK 注册、`WITH REFRESH` token 对、`$auth`、NGAC、资源、封装登出和 revoked refresh 重放失败。
- GitHub Actions 在 Runner 临时目录启动 **versioned SurrealKV + `retention=90d`**，执行相同的数据、历史、标签与前端验证。

## GitHub Pages

`.github/workflows/pages.yml` 会在 Runner 临时目录启动 versioned SurrealKV（`retention=90d`）、导入数据、执行真实前端 SDK/Custom API 验证，再发布静态前端。默认不需要持久数据库；Action 结束后临时数据随 Runner 回收，公开 Pages 使用 `https://surrealdb.invalid` 占位地址，因此静态页可访问但不能继续登录和查询。

只有希望公开 Pages 长期连接真实数据库时，才配置 `VITE_SURREAL_HTTP` 等仓库变量、独立部署 SurrealDB 并开放 CORS/WSS。详见 [frontend/README.md](frontend/README.md)。

## 升级与安全说明

- `11_graph_migration.surql` 会把旧 `reason = "resource governance"` 的 `object -> assign -> oa` 迁移为轻量 `govern`，并重建 `REFERENCE` 反向引用缓存；执行前仍建议备份。历史只对新存储支持范围内的版本可读，切换引擎不会凭空补出旧快照；90 天保留期也只影响版本快照，不清理 `change_event` 普通记录。
- 生产环境请替换演示密码、启用 TLS、修改 root 凭据，并限制 `/sql` 管理面访问。
- 样例公开 SIGNUP 默认开通为 Acme 成员，仅用于演示；生产应改为邀请或管理员审核开通。
