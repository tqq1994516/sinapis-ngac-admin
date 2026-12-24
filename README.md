# SurrealDB 4.0 NGAC 后台权限管理脚手架

基于 **SurrealDB 4.0.0** 的可运行后台权限管理系统。所有业务接口通过 `DEFINE API` + 自定义 middleware + function 实现，不依赖外部后端服务；同时支持原生 `RECORD ACCESS + WITH REFRESH`（JS SDK 前端）和应用级 opaque access/refresh token 两套认证路径，包含登出、NGAC 鉴权与审计（阻塞点定位 + 全图查询）、节点/策略边/资源 CRUD、永久与有限期授权/禁止，以及平台超管跨租户与集团管理员部分跨租户能力。

项目分为两部分：

1. **主体框架**：`framework/surql/` 建模与实现 + [docs/framework.md](docs/framework.md) 设计说明。
2. **样例场景与实际使用**：`example/seed/` 样例数据 + [docs/example.md](docs/example.md) 演示流程与决策矩阵。

## 目录结构

```text
.
├── framework/surql/
│   ├── 00_bootstrap.surql          # namespace / database 初始化
│   ├── 10_schema.surql             # 应用表与字段定义（app_user / auth_session / node / 边 / resource 等）
│   ├── 20_ngac_core.surql          # NGAC 闭包、决策、explain 核心函数
│   ├── 30_auth_authz.surql         # token / middleware / 权限辅助 / 通用 resolver
│   ├── 40_api_services_auth.surql  # 登录、刷新、登出、me
│   ├── 41_api_services_ngac.surql  # check / explain / graph、节点与策略边 CRUD
│   ├── 42_api_services_resources.surql # 资源 CRUD
│   ├── 43_api_services_admin.surql # 集团 / 租户 / 用户 / 会话清理
│   └── 50_api_routes.surql         # 22 条 DEFINE API 路由
├── example/seed/
│   ├── 10_org_and_nodes.surql      # Nova 集团、Acme/Globex 租户、PC/UA/OA/用户节点
│   ├── 20_policy_edges.surql       # ASSIGN / ASSOC / PROHIBIT 策略边
│   └── 30_users_resources.surql    # 演示账号、业务资源及 object 节点
├── scripts/
│   ├── import_surql.py             # 按顺序导入（支持 --reset 清空重建）
│   ├── validate_data.py            # 样例数据完整性校验（21 项）
│   └── e2e_test.py                 # 端到端接口测试（147 项断言）
├── docs/
│   ├── framework.md                # 主体框架建模与设计说明
│   └── example.md                  # 样例场景、决策矩阵与 curl 实操
├── frontend/                       # React + JS SDK 原生认证样例（业务仅走 Custom API）
│   ├── src/lib/surreal-auth.ts     # signup/signin/续期/封装 logout
│   ├── src/lib/custom-api.ts       # Bearer JWT + Custom API client
│   ├── src/pages/HomePage/         # 资源、NGAC 检查、审计与图页面
│   └── scripts/sdk-smoke.mjs       # 真实 SDK 全链路验证
└── .github/workflows/
    ├── ci.yml                      # 启动、导入、数据校验、E2E、前端构建与 SDK smoke
    └── pages.yml                   # GitHub Pages 静态构建与自动部署
```

## 功能特性

- **Custom API 全栈**：22 条 `DEFINE API` 路由，统一 middleware 完成 JSON body 解析、认证与请求上下文注入；无额外业务服务端。
- **前端样例**：React + TypeScript + Vite；JS SDK 仅负责注册、登录、续期和封装登出，资源、NGAC 决策/审计/图全部走 Custom API。
- **双认证路径**：原生 `DEFINE ACCESS app_user ... WITH REFRESH` 供 JS SDK 注册/登录/续期，middleware 通过 `$auth` 建立 NGAC 上下文；同时保留表驱动 `sat_`/`srt_` opaque token、轮换重用检测及单会话/全部会话登出，兼容原有客户端。
- **NGAC 鉴权**：PC / UA / OA / object 节点与 ASSIGN / ASSOC / PROHIBIT 三类边；支持永久与有限期（相对 `+7d` 或绝对 ISO 时间）授权和禁止。
- **权限审计**：`POST /ngac/explain` 返回决策、原因、缺失 PC、活跃/过期禁止证据与过期关联证据；`GET /ngac/graph` 按平台全量 / 集团 / 租户作用域查看完整图。
- **CRUD**：节点、三类策略边（含环检测、策略对校验、引用保护）、资源（自动创建 object 节点并绑定治理 OA，删除时清理）。
- **多租户**：`tenant` + `group` 作用域隔离；平台超管跨租户；集团管理员可查看本集团全图并配置部分跨租户策略。
- **管理接口**：开通集团/租户（自动创建默认节点与边）、创建用户并分配 UA、会话清理、按角色返回租户列表。

## 快速开始

### 环境要求

- SurrealDB **4.0.0**（[Releases](https://github.com/surrealdb/surrealdb/releases/tag/v4.0.0)）
- Python 3.10+（脚本仅使用标准库，无需安装第三方依赖）
- Node.js 22+（仅运行前端与 JS SDK smoke 时需要）

### 本地运行

```powershell
# PowerShell：终端 1 启动内存实例
surreal start memory --bind 127.0.0.1:18000 --user root --pass root `
  --log warn --deny-arbitrary-query record,guest

# 终端 2：项目根目录执行导入与验证
python scripts\import_surql.py --reset   # 清空并导入 bootstrap + framework + seed
python scripts\validate_data.py          # VALIDATION: 21 passed, 0 failed
python scripts\e2e_test.py               # RESULT: 147 passed, 0 failed
```

```bash
# Bash（Linux/macOS）
surreal start memory --bind 127.0.0.1:18000 --user root --pass root \
  --log warn --deny-arbitrary-query record,guest &

python scripts/import_surql.py --reset
python scripts/validate_data.py
python scripts/e2e_test.py
```

- 服务地址：`http://127.0.0.1:18000`
- 自定义 API 前缀：`http://127.0.0.1:18000/api/ngac/main`
- `/sql` 请求头：Basic `root/root` + `Surreal-NS: ngac` + `Surreal-DB: main`（`00_bootstrap.surql` 需无 NS/DB 头）
- 环境变量可覆盖：`SURREAL_URL`、`API_PREFIX`、`WAIT_SECONDS`（`e2e_test.py`）

### 启动 JS SDK 前端

```powershell
cd frontend
Copy-Item .env.example .env
npm ci
npm run dev
```

打开 `http://localhost:5173`。Vite 将 `/surreal` 的 HTTP 和 WebSocket 代理到 `http://127.0.0.1:18000`。前端只通过 SDK 做原生认证，所有业务数据仍调用上述 Custom API；详见 [frontend/README.md](frontend/README.md)。

### GitHub Pages

项目包含 `.github/workflows/pages.yml`。在仓库 **Settings → Pages → Source** 选择 **GitHub Actions**，推送到 `main` 后会自动启动临时内存 SurrealDB、导入数据、执行真实前端 SDK/Custom API 验证，再发布 `frontend/dist/pages`。项目仓库的子路径前缀会自动适配。

默认不需要持久数据库或仓库变量；Action 结束后公开 Pages 使用 `https://surrealdb.invalid` 占位地址，因此线上静态页可访问，但不能继续登录和查询。只有希望公开 Pages 长期连接真实数据库时，才需要配置 `VITE_SURREAL_HTTP` 等仓库变量、独立部署 SurrealDB 并开放 CORS/WSS。完整步骤见 [frontend/README.md#github-pages-部署](frontend/README.md#github-pages-部署)。

### 演示账号

| 用户名 | 密码 | 角色 |
| --- | --- | --- |
| `superadmin` | `SuperAdmin#123` | 平台超管（跨租户） |
| `alice` | `Password#123` | Acme 成员 + 财务 |
| `bob` | `Password#123` | Acme 成员（含永久读禁止与有限期写禁止） |
| `carol` | `Password#123` | Acme 租户管理员 |
| `grace` | `Password#123` | Nova 集团管理员 |
| `dave` | `Password#123` | Globex 成员 |
| `eve` | `Password#123` | Globex 租户管理员 |

## 调用约定

**原生 SDK 前端**：通过 `db.signup()` / `db.signin()` 获取 `{access, refresh}`，业务请求使用 `Authorization: Bearer <access>`；登出调用前端封装的 `logout()`，内部执行 `revoke()` + `invalidate()`。不要把原生 JWT 放到 `X-Access-Token`。

**原有 opaque API 客户端**仍按以下方式调用：

1. 登录获取 `access_token` / `refresh_token`：

```bash
curl -sS -X POST http://127.0.0.1:18000/api/ngac/main/auth/login \
  -H 'Content-Type: application/json' \
  -d '{"username":"alice","password":"Password#123"}'
```

2. 业务请求携带 **`X-Access-Token: sat_...`**（兼容 `Authorization: Token sat_...`）。不要使用 `Authorization: Bearer sat_...`，HTTP 层会将其当作原生 JWT 校验并返回 401。
3. 响应统一为 `{ "ok": true, "data": ... }`；错误为 `{ "ok": false, "error": { "code": "...", "message": "...", "details": {...} } }`。

## API 概览（22 条 `DEFINE API`）

| 方法与路径 | 认证 | 说明 |
| --- | --- | --- |
| `GET /health` | 公开 | 健康检查 |
| `POST /auth/login` | 公开 | 登录，签发 access + refresh |
| `POST /auth/refresh` | 公开（body 传 refresh token） | 轮换刷新；重用触发全家族撤销 |
| `POST /auth/logout` | 受保护 | 登出当前会话；`{"all":true}` 登出全部会话 |
| `GET /auth/me` | 受保护 | 当前用户、租户、集团、NGAC 节点与角色 |
| `POST /ngac/check` | 受保护 | 单个操作决策 |
| `POST /ngac/explain` | 受保护 | 决策 + 阻塞点 + 活跃/过期证据 |
| `GET /ngac/graph` | 受保护 | 全量 / 集团 / 租户 NGAC 图 |
| `GET /ngac/nodes`、`POST /ngac/nodes` | 受保护 | 节点列表 / 创建（pc、ua、oa、object） |
| `GET /ngac/nodes/:id`、`PATCH /ngac/nodes/:id`、`DELETE /ngac/nodes/:id` | 受保护 | 节点查询 / 修改 / 删除（引用中返回 409） |
| `POST /ngac/assign`、`DELETE /ngac/assign/:id` | 受保护 | ASSIGN 边创建（含环检测）/ 删除 |
| `POST /ngac/assoc`、`DELETE /ngac/assoc/:id` | 受保护 | ASSOC 允许边创建 / 删除 |
| `POST /ngac/prohibit`、`DELETE /ngac/prohibit/:id` | 受保护 | PROHIBIT 禁止边创建 / 删除 |
| `GET /resources`、`POST /resources` | 受保护 | 资源列表（按 NGAC 可读过滤）/ 创建 |
| `GET /resources/:id`、`PATCH /resources/:id`、`DELETE /resources/:id` | 受保护 | 资源查询 / 更新 / 删除 |
| `POST /admin/groups` | 平台超管 | 创建集团及默认节点与策略边 |
| `GET /admin/tenants`、`POST /admin/tenants` | 受保护（平台超管创建） | 租户列表（按角色过滤）/ 创建租户 |
| `POST /admin/users` | 平台超管 / 租户管理员（本租户）/ 集团管理员（集团 UA） | 创建应用用户并分配 UA 成员关系 |
| `POST /admin/sessions/purge` | 平台超管 | 清理过期会话 |

## 测试与 CI

- `python scripts/import_surql.py [--reset]`：按 `bootstrap`（`00`）→ `framework`（`10`~`50`）→ `seed`（`10`~`30`）顺序逐语句导入，任何语句返回 error 即失败。
- `python scripts/validate_data.py`：验证 37 个基线节点、6 个资源与 object 绑定、用户成员关系、边端点完整性、永久/有限期/过期策略、敏感 OA 与 restricted PC、跨租户 assoc 等 21 项检查。
- `python scripts/e2e_test.py`：147 项端到端断言，覆盖认证生命周期、决策矩阵、审计、图作用域、节点/边/资源 CRUD、管理接口与权限边界。
- `cd frontend; npm run lint; npm run build`：前端 TypeScript、ESLint 与生产构建。
- `cd frontend; npm run test:sdk`：真实 JS SDK 注册、`$auth` 上下文、NGAC 权限、资源创建、封装登出、refresh 重放失败与既有账号登录。
- `.github/workflows/ci.yml`：在 `ubuntu-latest` 下载 SurrealDB 4.0.0 linux-amd64，启动内存实例，执行导入 → 数据校验 → 147 项 E2E → 前端 lint/build → 原生 SDK smoke，结束后输出日志并停止服务。

## 文档

- [docs/framework.md](docs/framework.md)：架构分层、数据模型、NGAC 语义、认证会话、权限模型、路由与响应、实现约束、扩展指南。
- [docs/example.md](docs/example.md)：Nova/Acme/Globex 样例组织、策略边、决策矩阵、curl 实操示例、本地运行与适配建议。
- [frontend/README.md](frontend/README.md)：原生 JS SDK 认证、封装登出、Custom API 页面、代理配置与 SDK smoke。

## 设计与安全说明

- **原生认证现在可直接使用**：JS SDK 对 `app_user` record access 执行原生注册/登录和 refresh；自定义 API 通过 `$auth` 识别同一用户。`ACCESS ... REVOKE` 仍不能放进 SurQL function/custom API，所以封装登出在 SDK 内执行 `revoke()` + `invalidate()`，不暴露独立 revoke 业务接口。
- **登出边界**：原生 revoke 只撤销 refresh grant，invalidate 只立即清理当前 SDK 连接；已签发 access JWT 若需跨连接即时全局失效，应增加 `AUTHENTICATE + jti` 状态校验。
- **Opaque token 兼容**：旧路径数据库仅存 token SHA-256 哈希；access 与 refresh 绑定 `auth_session`，支持轮换、重用检测和单会话/全部会话撤销。
- **时间语义**：策略边 `until` 到期后不再生效，但记录保留用于 `explain` 审计证据；`assoc` / `prohibit` / `assign` 创建时会校验 `until` 合法性，过去时间返回 400。
- **部署提示**：生产环境请替换演示密码、启用 TLS、修改 root 凭据，并按需限制 `/sql` 管理面访问。样例公开 SIGNUP 默认开通为 Acme 成员，仅用于演示；生产应改为邀请或管理员审核开通。