# SurrealDB 原生认证 + NGAC Custom API 前端样例

这是一个 React + TypeScript + Vite 样例，连接项目根目录定义的 SurrealDB 4.0 `ngac/main` 数据库。

## 边界

- **仅以下认证操作使用 SurrealDB JavaScript SDK**：`signup`、`signin`、恢复/续期 token，以及封装的 `logout` / `logoutAll`。
- **所有业务操作只调用 `DEFINE API`**：`/auth/me`、`/auth/sessions`、资源 CRUD、`/ngac/check`、`/ngac/explain`、`/ngac/graph` 和 `/tags/*`。当前示例页面聚焦 NGAC 与资源；标签接口已通过后端 E2E 验证，可复用 `src/lib/custom-api.ts` 接入页面。
- 前端不执行 SQL，不直接读写 `app_user`、`auth_session`、`resource`、`node` 或策略边表，也不需要独立业务后端。
- 页面提供 `logout()` 与 `logoutAll()`；内部先调用对应数据库登出接口，再组合 `revoke()` 和 `invalidate()`。

## 启动

先按项目根目录 README 启动 SurrealDB 4.0.0 并导入框架与样例数据，然后：

```powershell
cd frontend
Copy-Item .env.example .env
npm ci
npm run dev
```

打开 `http://localhost:5173`。开发服务器将 `/surreal` 的 HTTP 与 WebSocket 请求代理到 `.env` 中的 `VITE_SURREAL_TARGET`，默认是 `http://127.0.0.1:18000`，因此本地不需要额外配置浏览器 CORS。

演示账号：

| 账号 | 密码 | 用途 |
| --- | --- | --- |
| `alice` | `Password#123` | 普通成员：资源读取/创建、权限允许与拒绝示例 |
| `carol` | `Password#123` | Acme 管理员：审计解释、图与管理能力 |
| `superadmin` | `SuperAdmin#123` | 平台超管：跨租户与全图 |

也可在页面注册新账号。样例 `DEFINE ACCESS app_user` 会在同一个 SIGNUP 块中创建 `app_user`、NGAC user node、到 `ua_acme_member` 的 ASSIGN 和第一条 `auth_session`，因此注册后可立即调用业务 API。**生产环境不应直接沿用公开注册即成为租户成员的策略，应改为邀请或管理员审核开通。**

## 认证实现

`src/lib/surreal-auth.ts`：

```ts
await db.signup({ namespace, database, access, variables });
await db.signin({ namespace, database, access, variables });

// logout()：当前设备；logoutAll() 使用 /auth/logout-all。
await postAuthLogout(access); // 当前 session offline，并撤销其未过期 access jti
await db.revoke(tokens);      // 服务端撤销当前 refresh grant
await db.invalidate();        // 当前 SDK 连接立即退出认证状态
```

实现细节：

1. access 默认 15 分钟，refresh grant/session 默认 30 天，由 SurQL 的 `DEFINE ACCESS ... WITH REFRESH` 配置。每次 SIGNUP/SIGNIN 返回一条新的 `auth_session`；refresh 不新增会话。
2. SDK 在 access 到期前自动续期并轮换 refresh；`auth` 事件把最新 token 对同步到封装层，Custom API 始终读取最新 access。原生 token 的 `ID` 在 refresh 前后保持同一个会话 ID。
3. token 对放在 `sessionStorage`，只用于当前标签页会话恢复。恢复时显式调用 `authenticate({access, refresh})`，避免依赖已经过期的 access。原生 `AUTHENTICATE` 同时校验/重建当前设备的用户闭包缓存；缓存命中不写库，失效时才更新内部字段，前端不需要额外调用。
4. 当前服务可能禁止 guest RPC 的 `USE`，所以 `connect()` 不预选 NS/DB；NS/DB 只放在 record `signup/signin` 参数中。
5. `src/lib/custom-api.ts` 只发 HTTP `Authorization: Bearer <原生JWT>`；SurrealDB 在 Custom API 前验证 JWT，`fn::mw::auth` 从 `$auth` 获取 `auth_session`，再通过 `$auth.user` 获取账号 record ID 并建立 NGAC 上下文。
6. 身份与当前会话通过 `GET /auth/me` 获取，账号的会话列表通过 `GET /auth/sessions` 获取，页面与接口清单通过 `GET /auth/routes` 获取。

## 登出的准确语义

- 原生 SIGNIN 校验密码后创建一条 `online` 会话；SIGNUP 创建账号后也创建第一条会话。会话的 `last_login_at` 表示该设备最近一次成功登录或原生 refresh 的登记时间，账号行只保存聚合投影。
- `AUTHENTICATE` 通过首次见到的 access `jti` 区分新签发 token 与普通请求：登录和 refresh 时在当前会话登记 `{jti, exp, revoked:false}` 并更新时间。普通业务请求不重复更新登录时间；若 generation 失效或缓存到期，只重建当前会话的用户闭包缓存。
- `POST /auth/logout` 只把当前 `$auth` 会话设为 `offline`，撤销其未过期 jti 并清空用户闭包缓存。当前设备的 access/refresh 立即失效，其他在线设备仍可继续调用和 refresh。
- `POST /auth/logout-all` 把 `$auth.user` 下全部会话设为 `offline`、撤销各自 jti 并清空缓存。其他设备的 grant 不需要被当前浏览器逐个枚举，数据库会在 refresh 的 AUTHENTICATE 阶段拒绝 offline 会话。
- 两种浏览器封装随后都调用 `revoke()` 撤销当前 refresh grant、`invalidate()` 清理当前 SDK 连接。如果调用数据库登出时 access 已过期，封装会先用完整 token 对 refresh 一次，再重试数据库登出。
- 重新登录创建新会话，不清除旧会话的撤销状态；新 token 可以使用，旧 token 不会复活。过期 jti 会由后续认证请求清理，原始 access/refresh token 永不入库。
- `/auth/me` 只暴露账号和当前会话的安全投影，`/auth/sessions` 只返回本账号脱敏会话；两者都不返回 `auth_tokens`、密码哈希、`cache_*` 或内部请求闭包。
- 浏览器封装只是开发体验边界，不是安全边界：前端代码可以被查看或修改，真正的鉴权仍在数据库 Custom API 和 NGAC 函数中执行。

## 路由与页面权限

- 登录后调用 `GET /auth/routes` 得到数据库为本账号裁剪出的清单 `{ui: [...], api: [...]}`（`frontend/src/lib/route-policy.ts`，60 秒缓存，登出即失效）。
- `RequireRoute policy="ui:policy-admin"`（`src/components/RouteGuard.tsx`）守卫真实路由 `/policy`：没有该 key 时直接渲染「无权限」面板，因此手输 URL 也不会加载页面。
- `PolicyGate policy="ui:resources|ui:ngac-check|ui:ngac-graph"` 守卫主页区块：未授权区块不挂载，也就不会发出任何数据请求。
- 顶部导航只列出清单中的条目；`/policy` 页面（`src/pages/PolicyPage`）可改 `route_policy / row_scope / field_policy`，保存后调用一次 `reload()`，导航与区块即时变化，无需重新部署。
- 前端守卫只是体验层：真正的拒绝发生在 Custom API 的 `PERMISSIONS WHERE fn::route::allow()` 钩子和服务函数里，改前端代码也拿不到数据。

## 页面中的 Custom API 示例

- 当前身份：`GET /auth/me`，返回 `context`、安全 `user`、当前 `session` 与 `routes` 清单；`GET /auth/sessions` 返回本账号多设备会话列表。
- 资源中心：`GET /resources`、`POST /resources`、`DELETE /resources/:id`，行范围与列掩码由数据库策略决定。
- 权限诊断：`POST /ngac/check`；管理员可调用 `POST /ngac/explain` 查看阻塞点与证据。
- 图审计：`GET /ngac/graph`，平台超管可留空 tenant 查询全图；统计面板同时展示 ASSIGN、ASSOC、PROHIBIT 与轻量 GOVERN。
- 策略控制台：`GET|POST /admin/routes`、`/admin/scopes`、`/admin/fields`，仅平台超管。
- 最近响应面板展示每次业务请求的真实 JSON，便于对照 SurQL 函数调试。

## 验证

SurrealDB 服务与 seed 就绪后：

```powershell
cd frontend
npm run lint       # TypeScript + ESLint
npm run build      # 生产构建
npm run test:sdk   # 真实 WebSocket SDK + HTTP Custom API 全链路
```

`test:sdk` 使用两个独立 SDK 连接，覆盖：原生注册与第二设备登录、refresh 保持同一会话且不新增设备、普通请求不重复更新时间、token 元数据不泄漏、新用户 NGAC 权限与资源创建、当前设备登出不影响另一设备、旧 refresh 重放失败、重新登录创建新会话且不复活旧 token，以及全设备登出后两个设备的 access/refresh 都失效。GitHub Actions 也会执行这些检查。

## GitHub Pages 部署

仓库根目录的 `.github/workflows/pages.yml` 会在推送到 `main` 分支的相关变更后自动运行，也可在 Actions 中手动执行。工作流会在 Runner 临时目录启动 **versioned SurrealKV + `retention=90d`**、导入框架和样例数据、运行真实 JS SDK/Custom API smoke，随后停止数据库并发布静态前端。因此，只要求 Action 阶段验证前端可用时，**不需要部署持久数据库，也不需要配置任何仓库变量**。

1. 将项目推送到 GitHub，默认发布分支为 `main`；使用其他分支时需修改 workflow 的 `branches`。
2. 打开仓库 **Settings → Pages**，在 **Build and deployment → Source** 选择 **GitHub Actions**。
3. 运行 **Deploy frontend to GitHub Pages**。项目站点会自动使用 `/<repository>/` 作为资源及路由前缀；名为 `<owner>.github.io` 的用户/组织站点自动使用 `/`。

未配置 `VITE_SURREAL_HTTP` 时，发布 bundle 使用 `https://surrealdb.invalid` 占位地址：Action 内的前端功能验证是真实的，但 Action 结束后公开 Pages 页面不能登录或查询数据。这是预期行为，不会把临时 Runner 地址伪装成持久服务。

如果以后希望公开 Pages 也能持续登录和操作数据，再部署公网 SurrealDB，并在 **Settings → Secrets and variables → Actions → Variables** 配置以下可选变量后重新运行工作流：

| Variable | 示例 / 默认值 | 说明 |
| --- | --- | --- |
| `VITE_SURREAL_HTTP` | `https://db.example.com` | 持久公网 SurrealDB HTTPS 地址；不配置即使用上述占位地址 |
| `VITE_SURREAL_NS` | `ngac` | namespace |
| `VITE_SURREAL_DB` | `main` | database |
| `VITE_SURREAL_ACCESS` | `app_user` | record access 名称 |

此时还应在 SurrealDB 的 CORS 配置中允许 Pages origin，例如 `https://<owner>.github.io`，并确认 `https://.../api/ngac/main/health` 与 `wss://.../rpc` 可从公网访问。不要把 root 密码或管理凭据写入这些变量；`VITE_` 值会进入公开的前端 bundle。

> 公开 Pages 不建议直接连接生产数据库。当前样例 SIGNUP 会让新用户自动成为 Acme 成员，公开部署前应改为邀请或管理员审核开通，并使用专门的演示库与最小权限配置。

本地验证 Pages 构建：

```powershell
cd frontend
$env:MIAODA_CLIENT_BASE_PATH="/your-repository/"
$env:VITE_SURREAL_HTTP="https://db.example.com"
npm run build:pages
```

静态产物位于 `frontend/dist/pages`。普通 `npm run build` 的既有输出结构和本地开发代理均不受影响。

## 其他部署提示

`VITE_SURREAL_HTTP=/surreal` 的同源代理由 Vite **开发服务器**提供。部署静态构建时，应将 `VITE_SURREAL_HTTP` 改为 SurrealDB 的绝对 HTTPS 地址并配置允许的 CORS origin，或者由你的网关提供同样的 `/surreal` 反向代理。生产环境还应启用 TLS、替换演示密码、限制 root/SQL 管理面，并按实际开通流程修改原生 SIGNUP。
