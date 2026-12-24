# 第二部分：样例场景数据与实际使用

本文档基于 [framework.md](framework.md) 描述的主体框架，用一家常规中小型规模集团（**Nova Group**）的两个租户 **Acme** 与 **Globex** 演示 NGAC 建模、鉴权、权限审计、CRUD、跨租户管理和运维验证。

> 本章 curl 保留原有 opaque token 调用方式；若使用 `frontend/` 中的 JS SDK 样例，注册/登录/封装登出走原生 record access，业务请求改用 `Authorization: Bearer <原生JWT>`，下文 NGAC 与资源接口路径不变。

## 1. 样例组织架构

```text
group:nova（Nova Group）
├── tenant:acme（Acme Corp）
│   ├── PC：pc_acme、pc_acme_restricted
│   ├── UA：ua_acme_all、ua_acme_admin、ua_acme_member、ua_acme_finance、ua_acme_temp
│   ├── OA 树：
│   │   oa_acme_root（-> pc_acme）
│   │   ├── oa_acme_general
│   │   │   ├── oa_acme_docs        （handbook 等普通文档）
│   │   │   └── oa_acme_restricted  （同时 -> pc_acme_restricted，敏感）
│   │   └── oa_acme_salary          （独立分支，敏感，仅 -> pc_acme）
│   └── 用户：alice、bob、carol
├── tenant:globex（Globex Inc）
│   ├── PC：pc_globex
│   ├── UA：ua_globex_all、ua_globex_admin、ua_globex_member
│   ├── OA 树：
│   │   oa_globex_root（-> pc_globex）
│   │   ├── oa_globex_general
│   │   └── oa_globex_salary（独立分支，敏感）
│   └── 用户：dave、eve
└── 集团级节点：
    PC：pc_group_nova
    UA：ua_group_nova_all、ua_group_nova_admin
    OA：oa_group_nova_shared（集团共享 OA，-> pc_group_nova）
    用户：grace（集团管理员）；平台级节点 ua_platform_superadmin / u_superadmin / superadmin
```

资源与 object 节点（每个资源 1:1 绑定一个 `object` 节点，再 `assign` 到治理 OA）：

| 资源 | object 节点 | 治理 OA | 租户/集团 | 说明 |
| --- | --- | --- | --- | --- |
| `resource:res_acme_handbook` | `node:obj_acme_handbook` | `node:oa_acme_docs` | acme / nova | 普通产品手册 |
| `resource:res_acme_salary` | `node:obj_acme_salary` | `node:oa_acme_salary` | acme / nova | 敏感薪酬表 |
| `resource:res_acme_restricted` | `node:obj_acme_restricted` | `node:oa_acme_restricted` | acme / nova | 额外挂在 restricted PC 下的敏感资源 |
| `resource:res_globex_runbook` | `node:obj_globex_runbook` | `node:oa_globex_general` | globex / nova | Globex 操作手册 |
| `resource:res_globex_salary` | `node:obj_globex_salary` | `node:oa_globex_salary` | globex / nova | Globex 薪酬表 |
| `resource:res_nova_shared` | `node:obj_nova_shared` | `node:oa_group_nova_shared` | 集团共享 / nova | 集团共享资源 |

## 2. 演示账号与角色

| 账号 | 密码 | 应用用户作用域 | NGAC 成员关系（初始） | 角色 |
| --- | --- | --- | --- | --- |
| `superadmin` | `SuperAdmin#123` | tenant/group 均为 NONE | `u_superadmin -> ua_platform_superadmin` | 平台超管，可跨租户 |
| `alice` | `Password#123` | acme / nova | `ua_acme_member`、`ua_acme_finance` | Acme 普通成员 + 财务 |
| `bob` | `Password#123` | acme / nova | `ua_acme_member`（永久）+ `ua_acme_temp`（有限期 10 天） | Acme 普通成员（被禁止） |
| `carol` | `Password#123` | acme / nova | `ua_acme_admin` | Acme 租户管理员 |
| `grace` | `Password#123` | NONE / nova | `ua_group_nova_admin` | Nova 集团管理员 |
| `dave` | `Password#123` | globex / nova | `ua_globex_member` | Globex 普通成员 |
| `eve` | `Password#123` | globex / nova | `ua_globex_admin` | Globex 租户管理员 |

## 3. 样例策略边设计

### 3.1 ASSIGN（层次与成员关系）

- 集团：`ua_group_nova_all -> pc_group_nova`；`ua_group_nova_admin -> ua_group_nova_all`；`oa_group_nova_shared -> pc_group_nova`。
- Acme：
  - `ua_acme_all -> pc_acme`；`ua_acme_admin/member/finance/temp -> ua_acme_all`。
  - `oa_acme_root -> pc_acme`；`oa_acme_general -> oa_acme_root`；`oa_acme_docs -> oa_acme_general`；`oa_acme_salary -> pc_acme`（隔离出 general 树）；`oa_acme_restricted -> oa_acme_general` **且** `oa_acme_restricted -> pc_acme_restricted`。
- Globex：`ua_globex_all -> pc_globex`；`ua_globex_admin/member -> ua_globex_all`；`oa_globex_root -> pc_globex`；`oa_globex_general -> oa_globex_root`；`oa_globex_salary -> pc_globex`。
- 用户成员关系：alice -> member + finance；bob -> member + temp（`until = now + 10d`）；carol -> acme admin；grace -> group nova admin；dave -> globex member；eve -> globex admin；superadmin -> platform superadmin。

### 3.2 ASSOC（允许）与 PROHIBIT（禁止）

| 主体 | 边 | 操作 | 有效期/说明 |
| --- | --- | --- | --- |
| `ua_group_nova_all` | `assoc -> oa_group_nova_shared` | read | 永久，集团成员读共享基线 |
| `ua_group_nova_admin` | `assoc -> oa_group_nova_shared` | read/write/delete/manage | 永久，集团管理员管理共享资源 |
| `ua_group_nova_admin` | `assoc -> oa_acme_salary` | read | 永久，集团管理员对 Acme 薪酬的部分跨租户只读 |
| `ua_group_nova_admin` | `assoc -> oa_globex_salary` | read | 永久，同上，对 Globex 只读 |
| `ua_acme_admin` | `assoc -> oa_acme_root` / `oa_acme_salary` / `oa_acme_restricted` | 全部 | 永久，Acme 租户管理员 |
| `ua_acme_member` | `assoc -> oa_acme_general` | read | 永久 |
| `ua_acme_member` | `assoc -> oa_acme_docs` | read/write | 永久，成员可读/写/在 docs 下建资源 |
| `ua_acme_finance` | `assoc -> oa_acme_salary` | read/write | 永久 |
| `ua_acme_finance` | `assoc -> oa_acme_docs` | read | **有限期**：`until = now + 7d` |
| `ua_acme_member` | `assoc -> oa_acme_salary` | read | **已过期**：`until = 2020-01-01T00:00:00Z`，仅保留审计证据 |
| `ua_acme_temp` | `assoc -> oa_acme_general` | read | 永久 |
| `ua_acme_all` | `assoc -> oa_group_nova_shared` | read | 永久，Acme 读集团共享 |
| `ua_globex_admin` | `assoc -> oa_globex_root` / `oa_globex_salary` | 全部 | 永久 |
| `ua_globex_member` | `assoc -> oa_globex_general` | read | 永久 |
| `ua_globex_all` | `assoc -> oa_group_nova_shared` | read | 永久 |
| `ua_platform_superadmin` | `assoc -> oa_acme_root` / `oa_acme_salary` / `oa_acme_restricted` / `oa_globex_root` / `oa_globex_salary` / `oa_group_nova_shared` | 全部 | 永久，平台超管显式跨租户关联 |
| `u_bob` | `prohibit -> oa_acme_docs` | read | 永久禁止（覆盖允许） |
| `u_bob` | `prohibit -> oa_acme_docs` | write | **有限期**禁止：`until = now + 2d` |

> 资源 `res_acme_restricted` 的 object 节点挂在 `oa_acme_restricted` 下，而该 OA 既在 `oa_acme_general` 下，又指向额外的 `pc_acme_restricted`。Alice 经 member -> docs/general 的关联只能覆盖 `pc_acme`，因此读取该资源被 `pc_not_covered` 拒绝；Carol 的管理员关联直接指向 `oa_acme_restricted`，该 OA 可达 `pc_acme` 与 `pc_acme_restricted` 两个 PC，因此允许。

## 4. 预期决策矩阵（节选）

| 调用者 | 对象 | 操作 | 结果 | 原因 |
| --- | --- | --- | --- | --- |
| alice | `node:obj_acme_handbook` | read | 允许 | `allowed`（member -> docs read/write） |
| alice | `node:obj_acme_handbook` | delete | 拒绝 | `no_association` |
| alice | `node:obj_acme_restricted` | read | 拒绝 | `pc_not_covered`（缺 `node:pc_acme_restricted`） |
| alice | `node:obj_acme_salary` | read / write | 允许 | `allowed`（finance 关联） |
| alice | `node:obj_globex_runbook` | read | 拒绝 | `no_association`（跨租户隔离） |
| alice | `node:obj_nova_shared` | read | 允许 | `allowed`（集团共享） |
| bob | `node:obj_acme_handbook` | read | 拒绝 | `prohibition`（永久禁止） |
| bob | `node:obj_acme_handbook` | write | 拒绝 | `prohibition`（有限期 +2d 禁止） |
| bob | `node:obj_acme_salary` | read | 拒绝 | `no_association`（member 的旧关联已过期） |
| carol | `node:obj_acme_restricted` | read | 允许 | `allowed`（admin 显式关联 restricted OA） |
| carol | `node:obj_globex_runbook` | read | 拒绝 | `no_association`（租户管理员不跨租户） |
| grace | `node:obj_acme_salary` | read | 允许 | `allowed`（集团管理员显式只读跨租户） |
| grace | `node:obj_acme_salary` | write | 拒绝 | `no_association` |
| grace | `node:obj_globex_salary` | read | 允许 | `allowed` |
| grace | `node:obj_acme_restricted` | read | 拒绝 | `no_association` |
| superadmin | `node:obj_acme_handbook` / `node:obj_globex_salary` | read | 允许 | `allowed`（平台超管显式关联 + platform_admin） |
| superadmin | `node:obj_globex_salary` | delete | 允许 | `allowed` |
| dave | `node:obj_globex_runbook` | read | 允许 | `allowed` |
| dave | `node:obj_acme_handbook` | read | 拒绝 | `no_association` |
| eve | `node:obj_globex_salary` | read | 允许 | `allowed` |

以上矩阵已全部编码在 `scripts/e2e_test.py` 中断言。

## 5. 实际操作（curl 示例）

启动服务并导入数据后（见第 6 节），所有业务请求前缀为：

```text
http://127.0.0.1:18000/api/ngac/main
```

> 认证头使用 `X-Access-Token: <access_token>`；不要使用 `Authorization: Bearer <access_token>`（会被 SurrealDB HTTP 层当作原生 JWT 拦截，返回 401）。

### 5.1 登录、查看当前上下文、刷新、登出

```bash
BASE=http://127.0.0.1:18000/api/ngac/main

# 登录 alice
LOGIN=$(curl -sS -X POST "$BASE/auth/login" \
  -H 'Content-Type: application/json' \
  -d '{"username":"alice","password":"Password#123"}')
echo "$LOGIN" | python -m json.tool
ACCESS=$(echo "$LOGIN" | python -c 'import sys,json; print(json.load(sys.stdin)["data"]["access_token"])')
REFRESH=$(echo "$LOGIN" | python -c 'import sys,json; print(json.load(sys.stdin)["data"]["refresh_token"])')

# 当前上下文 / 用户 / 会话
curl -sS "$BASE/auth/me" -H "X-Access-Token: $ACCESS" | python -m json.tool

# 刷新（旧 refresh 立即轮换失效；旧 access 同时失效）
NEW=$(curl -sS -X POST "$BASE/auth/refresh" \
  -H 'Content-Type: application/json' -d "{\"refresh_token\":\"$REFRESH\"}")
ACCESS2=$(echo "$NEW" | python -c 'import sys,json; print(json.load(sys.stdin)["data"]["access_token"])')

# 登出当前会话
curl -sS -X POST "$BASE/auth/logout" \
  -H "X-Access-Token: $ACCESS2" -H 'Content-Type: application/json' -d '{}'

# 登出全部会话（先用同一账号重新登录取得新的 access token）
LOGIN2=$(curl -sS -X POST "$BASE/auth/login" \
  -H 'Content-Type: application/json' \
  -d '{"username":"alice","password":"Password#123"}')
ACCESS_ALL=$(echo "$LOGIN2" | python -c 'import sys,json; print(json.load(sys.stdin)["data"]["access_token"])')
curl -sS -X POST "$BASE/auth/logout" \
  -H "X-Access-Token: $ACCESS_ALL" -H 'Content-Type: application/json' -d '{"all":true}'
```

响应示例（登录成功）：

```json
{
  "ok": true,
  "data": {
    "token_type": "Bearer",
    "access_token": "sat_...",
    "refresh_token": "srt_...",
    "access_expires_at": "2026-12-24T...",
    "refresh_expires_at": "2027-01-23T...",
    "expires_in": 900,
    "user": {
      "id": "app_user:alice",
      "username": "alice",
      "tenant": "tenant:acme",
      "group": "group:nova",
      "node": "node:u_alice"
    }
  }
}
```

### 5.2 NGAC 决策与审计

> 以下示例假设已分别用 5.1 的方式登录 `alice`、`carol`、`grace`、`superadmin`，并把各自的 `access_token` 保存在环境变量 `ALICE`、`CAROL`、`GRACE`、`SUPER` 中。

```bash
# alice 读 handbook（允许）
curl -sS -X POST "$BASE/ngac/check" \
  -H "X-Access-Token: $ALICE" -H 'Content-Type: application/json' \
  -d '{"op":"read","object":"node:obj_acme_handbook"}'

# alice 读 restricted（拒绝，reason=pc_not_covered）
curl -sS -X POST "$BASE/ngac/check" \
  -H "X-Access-Token: $ALICE" -H 'Content-Type: application/json' \
  -d '{"op":"read","object":"node:obj_acme_restricted"}'

# carol（租户管理员）审计 alice 对 restricted 的阻塞点
curl -sS -X POST "$BASE/ngac/explain" \
  -H "X-Access-Token: $CAROL" -H 'Content-Type: application/json' \
  -d '{"op":"read","object":"node:obj_acme_restricted","user":"alice"}'
```

`explain` 关键返回片段：

```json
{
  "ok": true,
  "data": {
    "decision": "deny",
    "allowed": false,
    "reason": "pc_not_covered",
    "missing_pcs": ["node:pc_acme_restricted"],
    "blocking_points": [
      {
        "type": "policy_class_not_covered",
        "pc": "node:pc_acme_restricted",
        "message": "Required policy class is not covered by any active association for this operation"
      }
    ]
  }
}
```

审计 bob 的禁止边：

```bash
curl -sS -X POST "$BASE/ngac/explain" \
  -H "X-Access-Token: $CAROL" -H 'Content-Type: application/json' \
  -d '{"op":"read","object":"node:obj_acme_handbook","user":"bob"}'
```

返回中 `reason = "prohibition"`，`blocking_points` 包含 `type = "prohibition"` 及禁止边 `id`、`ops`、`until`、`reason`；`prohibition.active` 为活跃证据，`prohibition.expired` 记录已过期证据。

审计过期授权：

```bash
curl -sS -X POST "$BASE/ngac/explain" \
  -H "X-Access-Token: $CAROL" -H 'Content-Type: application/json' \
  -d '{"op":"read","object":"node:obj_acme_salary","user":"bob"}'
```

返回 `reason = "no_association"`，同时 `association.expired` 中保留 2020 年到期的旧关联证据，说明“为什么没有生效”。

### 5.3 查询整个 NGAC 图

```bash
# 平台超管：不传 tenant -> 全量跨租户图
curl -sS "$BASE/ngac/graph" -H "X-Access-Token: $SUPER" | python -m json.tool

# 租户管理员 carol：自己的全部节点/边（Acme + 集团级 + 跨边界外部节点）
curl -sS "$BASE/ngac/graph?tenant=acme" -H "X-Access-Token: $CAROL"

# 集团管理员 grace：集团作用域图 / 指定租户图
curl -sS "$BASE/ngac/graph" -H "X-Access-Token: $GRACE"
curl -sS "$BASE/ngac/graph?tenant=globex" -H "X-Access-Token: $GRACE"
```

返回结构：`scope`（`all` / `tenant` / `group`）、`counts`（`nodes`、`scope_nodes`、`external_nodes`、`assign`、`assoc`、`prohibit`）、`nodes`、`external_nodes`、`assign`、`assoc`、`prohibit`。

### 5.4 节点 CRUD

```bash
# 创建（carol 在 acme 下创建 UA；未显式传 tenant/group 时默认继承 ctx 的租户与集团）
curl -sS -X POST "$BASE/ngac/nodes" \
  -H "X-Access-Token: $CAROL" -H 'Content-Type: application/json' \
  -d '{"kind":"ua","id":"ua_acme_docs_editor","name":"Docs Editor","attrs":{"team":"docs"}}'

# 查询 / 修改
curl -sS "$BASE/ngac/nodes/ua_acme_docs_editor" -H "X-Access-Token: $CAROL"
curl -sS -X PATCH "$BASE/ngac/nodes/ua_acme_docs_editor" \
  -H "X-Access-Token: $CAROL" -H 'Content-Type: application/json' \
  -d '{"name":"Docs Editor v2","attrs":{"team":"docs","level":2}}'

# 删除（若仍被 assign/assoc/prohibit/resource/app_user 引用，返回 409 node_in_use）
curl -sS -X DELETE "$BASE/ngac/nodes/ua_acme_docs_editor" -H "X-Access-Token: $CAROL"
```

### 5.5 策略边 CRUD（永久与有限期）

```bash
# 永久 ASSIGN：新 UA 加入 Acme 的 pc_acme
curl -sS -X POST "$BASE/ngac/assign" \
  -H "X-Access-Token: $CAROL" -H 'Content-Type: application/json' \
  -d '{"in":"node:ua_acme_docs_editor","out":"node:pc_acme","reason":"docs editor policy class"}'

# 有限期 ASSOC：UA 对 docs OA 的 read 授权，7 天后过期（也支持绝对 ISO 时间）
curl -sS -X POST "$BASE/ngac/assoc" \
  -H "X-Access-Token: $CAROL" -H 'Content-Type: application/json' \
  -d '{"in":"node:ua_acme_docs_editor","out":"node:oa_acme_docs","ops":["read"],"until":"+7d","reason":"temporary docs read"}'

# 永久 PROHIBIT：对某对象禁止 write
curl -sS -X POST "$BASE/ngac/prohibit" \
  -H "X-Access-Token: $CAROL" -H 'Content-Type: application/json' \
  -d '{"in":"node:ua_acme_docs_editor","out":"node:obj_acme_handbook","ops":["write"],"reason":"handbook read-only"}'

# 删除边（:id 可用返回的完整 id 或短 id，如 assoc:xxx 或 xxx）
curl -sS -X DELETE "$BASE/ngac/assoc/<assoc_id>" -H "X-Access-Token: $CAROL"
curl -sS -X DELETE "$BASE/ngac/prohibit/<prohibit_id>" -H "X-Access-Token: $CAROL"
```

- `until` 省略或 `null` → 永久；`+7d` / `+12h` / `+30m` / `+2w` → 相对当前时间；`2030-01-01T00:00:00Z` → 绝对时间。
- `assign` 会检查成环；`assoc` 只允许 `UA -> OA`；`prohibit` 只允许 `user|UA -> OA|object`；`ops` 必须是非空且仅含 `read/write/delete/manage`。
- 跨租户边只有平台超管或同一集团管理员可以创建；租户管理员操作跨租户边返回 403。

### 5.6 业务资源 CRUD 与鉴权

```bash
# carol 在 docs OA 下创建资源（自动生成 object 节点并 assign 到 oa_acme_docs）
curl -sS -X POST "$BASE/resources" \
  -H "X-Access-Token: $CAROL" -H 'Content-Type: application/json' \
  -d '{"title":"Acme Release Notes","content":"v1","oa":"node:oa_acme_docs","tenant":"acme"}'

# 读取 / 更新 / 删除（需对应 read/write/delete 或 manage 权限）
curl -sS "$BASE/resources/<resource_id>" -H "X-Access-Token: $ALICE"
curl -sS "$BASE/resources?tenant=acme" -H "X-Access-Token: $CAROL"
curl -sS -X PATCH "$BASE/resources/<resource_id>" \
  -H "X-Access-Token: $CAROL" -H 'Content-Type: application/json' \
  -d '{"title":"Acme Release Notes v2","content":"v2"}'
curl -sS -X DELETE "$BASE/resources/<resource_id>" -H "X-Access-Token: $CAROL"
```

- Alice（member）对 docs OA 有 `read/write`，因此可读、可在 docs 下创建资源；但没有 `delete`，删除资源返回 403 `no_association`。
- Bob 对 docs OA 的 read 永久禁止、write 有限期禁止，读取/更新资源都返回 403 `forbidden`，`details.reason = "prohibition"`。
- `GET /resources` 只返回当前用户 NGAC 可读的资源：Alice 看不到 `res_acme_restricted`（PC 未覆盖），也看不到 Globex 资源；Carol 看不到 Globex 资源；Grace 默认只看到集团共享资源 `res_nova_shared`；Superadmin 能看到全部租户资源。

### 5.7 管理接口与租户开通

```bash
# 平台超管创建集团（自动创建 pc_group_<slug>、ua_group_<slug>_all/admin、oa_group_<slug>_shared 及初始边）
curl -sS -X POST "$BASE/admin/groups" \
  -H "X-Access-Token: $SUPER" -H 'Content-Type: application/json' \
  -d '{"slug":"umbrella","name":"Umbrella Group"}'

# 平台超管创建租户（自动创建 pc_<slug>、ua_<slug>_all/admin/member、oa_<slug>_root 及初始边，并给平台超管 UA 授权 root OA）
curl -sS -X POST "$BASE/admin/tenants" \
  -H "X-Access-Token: $SUPER" -H 'Content-Type: application/json' \
  -d '{"slug":"initech","name":"Initech","group":"umbrella"}'

# 创建租户管理员（分配到新租户的 ua_<slug>_admin）
curl -sS -X POST "$BASE/admin/users" \
  -H "X-Access-Token: $SUPER" -H 'Content-Type: application/json' \
  -d '{"username":"peter","password":"Initech#123","name":"Peter","tenant":"initech","uas":["node:ua_initech_admin"]}'

# 新租户管理员登录后即可在本租户内管理节点/边/资源、创建本租户用户
curl -sS -X POST "$BASE/auth/login" \
  -H 'Content-Type: application/json' \
  -d '{"username":"peter","password":"Initech#123"}'
```

权限边界：

- `POST /admin/groups`、`POST /admin/tenants` 仅平台超管可用。
- `GET /admin/tenants`：平台超管全部；集团管理员仅本集团；租户管理员仅自己租户。
- `POST /admin/users`：平台超管任意；租户管理员仅限本租户且 UA 必须属于本租户；集团管理员仅限本集团范围内的集团级 UA。
- `POST /admin/sessions/purge` 仅平台超管可用。
- 平台超管可通过节点/资源接口跨租户操作（如为 Globex 创建/删除节点与资源），因为 `platform_admin = true` 且 seed 中拥有显式跨租户 assoc。

## 6. 本地运行与验证

### 6.1 启动 SurrealDB 4.0.0

需要 `surreal` 4.0.0 二进制（Windows 为 `surreal-v4.0.0.windows-amd64.exe`；Linux 为 `surreal-v4.0.0.linux-amd64.tgz` 解压出的 `surreal`）。

```powershell
# PowerShell（Windows）
surreal start memory --bind 127.0.0.1:18000 --user root --pass root `
  --log warn --deny-arbitrary-query record,guest

# 另开一个终端进入项目根目录
python scripts\import_surql.py          # 如需清空重建：python scripts\import_surql.py --reset
python scripts\validate_data.py         # 期望：VALIDATION: 21 passed, 0 failed
python scripts\e2e_test.py              # 期望：RESULT: 147 passed, 0 failed
```

```bash
# Bash（Linux/macOS）
surreal start memory --bind 127.0.0.1:18000 --user root --pass root \
  --log warn --deny-arbitrary-query record,guest &

python scripts/import_surql.py
python scripts/validate_data.py
python scripts/e2e_test.py
```

数据校验脚本 `scripts/validate_data.py` 会检查：集团/租户/演示账号齐全、37 个基线节点存在、资源与 object 节点 1:1 及治理 ASSIGN 完整、所有用户有节点和成员关系、所有边端点存在、有限期 ASSOC/ASSIGN 与过期证据存在、Bob 的永久/有限期禁止边、敏感 OA 与 restricted PC 覆盖、平台超管与集团管理员跨租户 assoc 等。

### 6.2 端到端测试覆盖（`scripts/e2e_test.py`，147 项断言）

- 认证：缺失/错误凭据、健康检查、`X-Access-Token` 与 `Authorization: Token`、access/refresh 轮换、旧 access 失效、旧 refresh 重用全家族撤销、单会话登出、全部登出。
- NGAC 决策：23 组 allow/deny 场景（成员、财务、禁止、有限期禁止、过期授权、缺失 PC、租户隔离、集团共享、集团管理员只读跨租户、平台超管跨租户）。
- 审计：`explain` 缺失 PC 阻塞点、活跃禁止边、有限期禁止 `until`、过期关联证据、允许决策无阻塞点、解释接口的管理权限。
- 图：租户图、集团作用域图、超管全量图、普通用户 403、跨租户管理员 403、不存在租户 404。
- CRUD：节点增删改查与重复/非法 kind/受保护节点；ASSIGN/ASSOC/PROHIBIT 永久与有限期创建、重复冲突、非法策略对、非法 `until`、删除、节点引用保护；租户管理员跨租户边 403；集团管理员集团级节点与部分跨租户 ASSOC。
- 资源：创建生成无连字符 object id、读/更新/删除、Alice 创建与删除边界、Bob prohibition 拒绝、列表 NGAC 过滤、Globex/Acme 隔离、集团共享资源。
- 管理：集团/租户/用户开通、重复冲突、角色列表作用域、新租户管理员登录并管理本租户、跨租户用户开通拒绝、超管跨租户节点、会话清理权限。

## 7. 适配真实企业的建议

1. 用 `/admin/groups` 和 `/admin/tenants` 建立集团/租户骨架（或直接按 seed 文件方式批量导入）。
2. 把部门/岗位映射为 UA（如 `ua_<tenant>_<dept>`），通过 `/ngac/assign` 把 UA 挂到对应 PC；把文档域/数据域映射为 OA 树，把具体业务资源映射为 `object` 节点并挂到 OA。
3. 先用 `POST /ngac/assoc` 配置最小允许权限，再用 `POST /ngac/prohibit` 配置临时/敏感禁止；用 `until` 表达临时授权/临时冻结，保留过期记录作为审计依据。
4. 每次权限变更后，用 `POST /ngac/explain` 验证预期决策与阻塞点，用 `GET /ngac/graph` 查看完整拓扑，再通过 `scripts/e2e_test.py` 回归。
5. 将 `scripts/validate_data.py`、`scripts/e2e_test.py` 接入自己的 CI；示例 GitHub Actions 工作流见 `.github/workflows/ci.yml`。