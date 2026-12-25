# 第二部分：样例场景数据与实际使用

本文档基于 [framework.md](framework.md) 描述的主体框架，用一家常规中小型规模集团（**Nova Group**）的两个租户 **Acme** 与 **Globex** 演示 NGAC 建模、鉴权、权限审计、CRUD、跨租户管理和运维验证。

> 认证只使用原生 `RECORD access + WITH REFRESH`。`frontend/` 中的 JS SDK 负责注册、登录、续期与封装登出；本章 curl 通过原生 `/signin` 获取 JWT，业务请求统一使用 `Authorization: Bearer <原生JWT>`。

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

资源与 object 节点（每个资源 1:1 绑定一个 `object` 节点，再通过轻量 `govern` 指向治理 OA）：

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

### 3.2 GOVERN（资源治理轻量边）

6 个资源分别由同步 `resource_bootstrap` 事件建立一条 `object -> govern -> oa`。`govern` 是 `LIGHTWEIGHT` 关系，不带 `until/reason/ops`，规范 ID 为 `[in,out]`，重复 RELATE 幂等。它只负责把对象接入 OA 树；允许、禁止和有限期语义仍由下面的经典策略边表达。

### 3.3 ASSOC（允许）与 PROHIBIT（禁止）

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

启动服务并导入数据后（见第 7 节），所有业务请求前缀为：

```text
http://127.0.0.1:18000/api/ngac/main
```

> 认证头统一使用 `Authorization: Bearer <原生JWT>`，不接受其他认证头回退。

### 5.1 原生登录与查看当前上下文

```bash
ORIGIN=http://127.0.0.1:18000
BASE=$ORIGIN/api/ngac/main

# 原生 RECORD access 登录；WITH REFRESH 时 token 为 {access, refresh} 对象
LOGIN=$(curl -sS -X POST "$ORIGIN/signin" \
  -H 'Content-Type: application/json' \
  -d '{"ns":"ngac","db":"main","ac":"app_user","username":"alice","password":"Password#123"}')
ACCESS=$(echo "$LOGIN" | python -c 'import sys,json; print(json.load(sys.stdin)["token"]["access"])')

# 当前原生身份与 NGAC 上下文
curl -sS "$BASE/auth/me" \
  -H "Authorization: Bearer $ACCESS" | python -m json.tool
```

原生 `/signin` 响应包含 `code`、`details` 和 `token`；本项目的 `WITH REFRESH` 配置使 `token` 为 `{access, refresh}` 对象。这里仅取 `token.access` 用于 curl 业务接口演示。每次登录创建一条 `auth_session`，并把它与账号的 `login_state` 投影设为 online；原生 refresh 复用同一会话、登记新 jti 并更新时间，普通业务请求不会重复更新登录时间，但 generation 失效或有限期到期后会重建该设备的用户闭包缓存。

可用 `GET /auth/sessions` 查看本账号的脱敏设备会话。完整 token 对和自动续期请使用 `frontend/` 中的 JS SDK：`logout()` 调用 `POST /auth/logout` 只退出当前会话，`logoutAll()` 调用 `POST /auth/logout-all` 退出账号全部会话；两者随后都执行原生 `revoke()` 与 `invalidate()`。offline 会话的 access 和 refresh 都会立即被数据库拒绝。

#### 样例数据下的用户闭包缓存

登录时原生 `AUTHENTICATE` 已建立第一条设备缓存，所以连续调用 `/auth/me`、`/auth/routes` 和资源接口会复用同一闭包。内部缓存不会出现在这些接口的响应中；运维可用 root `/sql` 查看，浏览器不能执行这些查询：

```surql
SELECT id, user, cache_user_node, cache_closure, cache_generation,
       cache_built_at, cache_valid_until
FROM auth_session
WHERE user = app_user:alice
ORDER BY created_at DESC LIMIT 1;

SELECT generation FROM ONLY authz_cache_state:global;
```

| 样例操作 | 当前实现的预期结果 |
| --- | --- |
| Alice 登录后连续请求 | `cache_closure` 包含 `u_alice`、member/finance UA、`ua_acme_all` 与 `pc_acme`；有效命中时 `cache_built_at` 和闭包不变 |
| 管理员新增/删除一条 ASSIGN | 同一事务推进全局 generation；各设备下一次认证 miss 并重建，不需要重新登录 |
| 新增/删除 Bob 的 PROHIBIT | generation 和 Bob 的用户闭包可以保持不变，但下一次 check 立即拒绝/恢复，因为禁止实时读取 |
| Bob 的 `ua_acme_temp` ASSIGN 到期 | 该边的 `until` 已缩短缓存有效期；下一次请求现场去掉 temp 分支，不依赖清理任务 |
| 当前设备登出 | 当前会话 `cache_user_node/cache_valid_until = NONE`、`cache_closure = []`；旧 Bearer 得到 401，其他设备不受影响 |

`scripts/e2e_test.py` 的最后一组会把上述行为做成实际写入和时间边界断言，包括短于会话期限的临时 ASSIGN、同步 generation、实时 PROHIBIT、结构 UA 删除和登出清空。

### 5.2 NGAC 决策与审计

> 以下示例假设已分别用 5.1 的原生 `/signin` 登录 `alice`、`carol`、`grace`、`superadmin`，并把各自的原生 JWT 保存在环境变量 `ALICE`、`CAROL`、`GRACE`、`SUPER` 中。

```bash
# alice 读 handbook（允许）
curl -sS -X POST "$BASE/ngac/check" \
  -H "Authorization: Bearer $ALICE" -H 'Content-Type: application/json' \
  -d '{"op":"read","object":"node:obj_acme_handbook"}'

# alice 读 restricted（拒绝，reason=pc_not_covered）
curl -sS -X POST "$BASE/ngac/check" \
  -H "Authorization: Bearer $ALICE" -H 'Content-Type: application/json' \
  -d '{"op":"read","object":"node:obj_acme_restricted"}'

# carol（租户管理员）审计 alice 对 restricted 的阻塞点
curl -sS -X POST "$BASE/ngac/explain" \
  -H "Authorization: Bearer $CAROL" -H 'Content-Type: application/json' \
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
  -H "Authorization: Bearer $CAROL" -H 'Content-Type: application/json' \
  -d '{"op":"read","object":"node:obj_acme_handbook","user":"bob"}'
```

返回中 `reason = "prohibition"`，`blocking_points` 包含 `type = "prohibition"` 及禁止边 `id`、`ops`、`until`、`reason`；`prohibition.active` 为活跃证据，`prohibition.expired` 记录已过期证据。

审计过期授权：

```bash
curl -sS -X POST "$BASE/ngac/explain" \
  -H "Authorization: Bearer $CAROL" -H 'Content-Type: application/json' \
  -d '{"op":"read","object":"node:obj_acme_salary","user":"bob"}'
```

返回 `reason = "no_association"`，同时 `association.expired` 中保留 2020 年到期的旧关联证据，说明“为什么没有生效”。

### 5.3 查询整个 NGAC 图

```bash
# 平台超管：不传 tenant -> 全量跨租户图
curl -sS "$BASE/ngac/graph" -H "Authorization: Bearer $SUPER" | python -m json.tool

# 租户管理员 carol：自己的全部节点/边（Acme + 集团级 + 跨边界外部节点）
curl -sS "$BASE/ngac/graph?tenant=acme" -H "Authorization: Bearer $CAROL"

# 集团管理员 grace：集团作用域图 / 指定租户图
curl -sS "$BASE/ngac/graph" -H "Authorization: Bearer $GRACE"
curl -sS "$BASE/ngac/graph?tenant=globex" -H "Authorization: Bearer $GRACE"
```

返回结构：`scope`（`all` / `tenant` / `group`）、`counts`（`nodes`、`scope_nodes`、`external_nodes`、`assign`、`assoc`、`prohibit`、`govern`）、`nodes`、`external_nodes`、`assign`、`assoc`、`prohibit`、`govern`。

### 5.4 节点 CRUD

```bash
# 创建（carol 在 acme 下创建 UA；未显式传 tenant/group 时默认继承 ctx 的租户与集团）
curl -sS -X POST "$BASE/ngac/nodes" \
  -H "Authorization: Bearer $CAROL" -H 'Content-Type: application/json' \
  -d '{"kind":"ua","id":"ua_acme_docs_editor","name":"Docs Editor","attrs":{"team":"docs"}}'

# 查询 / 修改
curl -sS "$BASE/ngac/nodes/ua_acme_docs_editor" -H "Authorization: Bearer $CAROL"
curl -sS -X PATCH "$BASE/ngac/nodes/ua_acme_docs_editor" \
  -H "Authorization: Bearer $CAROL" -H 'Content-Type: application/json' \
  -d '{"name":"Docs Editor v2","attrs":{"team":"docs","level":2}}'

# 删除（若仍被 assign/assoc/prohibit/govern/resource/app_user 引用，返回 409 node_in_use）
curl -sS -X DELETE "$BASE/ngac/nodes/ua_acme_docs_editor" -H "Authorization: Bearer $CAROL"
```

### 5.5 策略边 CRUD（永久与有限期）

```bash
# 永久 ASSIGN：新 UA 加入 Acme 的 pc_acme
curl -sS -X POST "$BASE/ngac/assign" \
  -H "Authorization: Bearer $CAROL" -H 'Content-Type: application/json' \
  -d '{"in":"node:ua_acme_docs_editor","out":"node:pc_acme","reason":"docs editor policy class"}'

# 有限期 ASSOC：UA 对 docs OA 的 read 授权，7 天后过期（也支持绝对 ISO 时间）
curl -sS -X POST "$BASE/ngac/assoc" \
  -H "Authorization: Bearer $CAROL" -H 'Content-Type: application/json' \
  -d '{"in":"node:ua_acme_docs_editor","out":"node:oa_acme_docs","ops":["read"],"until":"+7d","reason":"temporary docs read"}'

# 永久 PROHIBIT：对某对象禁止 write
curl -sS -X POST "$BASE/ngac/prohibit" \
  -H "Authorization: Bearer $CAROL" -H 'Content-Type: application/json' \
  -d '{"in":"node:ua_acme_docs_editor","out":"node:obj_acme_handbook","ops":["write"],"reason":"handbook read-only"}'

# 删除边（:id 可用返回的完整 id 或短 id，如 assoc:xxx 或 xxx）
curl -sS -X DELETE "$BASE/ngac/assoc/<assoc_id>" -H "Authorization: Bearer $CAROL"
curl -sS -X DELETE "$BASE/ngac/prohibit/<prohibit_id>" -H "Authorization: Bearer $CAROL"
```

- `until` 省略或 `null` → 永久；`+7d` / `+12h` / `+30m` / `+2w` → 相对当前时间；`2030-01-01T00:00:00Z` → 绝对时间。
- `assign` 会检查成环；`assoc` 只允许 `UA -> OA`；`prohibit` 只允许 `user|UA -> OA|object`；`ops` 必须是非空且仅含 `read/write/delete/manage`。
- 跨租户边只有平台超管或同一集团管理员可以创建；租户管理员操作跨租户边返回 403。

### 5.6 业务资源 CRUD 与鉴权

```bash
# carol 在 docs OA 下创建资源（同步事件自动生成 object 节点并 govern 到 oa_acme_docs）
curl -sS -X POST "$BASE/resources" \
  -H "Authorization: Bearer $CAROL" -H 'Content-Type: application/json' \
  -d '{"title":"Acme Release Notes","content":"v1","oa":"node:oa_acme_docs","tenant":"acme"}'

# 读取 / 更新 / 删除（需对应 read/write/delete 或 manage 权限）
curl -sS "$BASE/resources/<resource_id>" -H "Authorization: Bearer $ALICE"
curl -sS "$BASE/resources?tenant=acme" -H "Authorization: Bearer $CAROL"
curl -sS -X PATCH "$BASE/resources/<resource_id>" \
  -H "Authorization: Bearer $CAROL" -H 'Content-Type: application/json' \
  -d '{"title":"Acme Release Notes v2","content":"v2"}'
curl -sS -X DELETE "$BASE/resources/<resource_id>" -H "Authorization: Bearer $CAROL"
```

- Alice（member）对 docs OA 有 `read/write`，因此可读、可在 docs 下创建资源；但没有 `delete`，删除资源返回 403 `no_association`。
- Bob 对 docs OA 的 read 永久禁止、write 有限期禁止，读取/更新资源都返回 403 `forbidden`，`details.reason = "prohibition"`。
- `GET /resources` 只返回当前用户 NGAC 可读的资源：Alice 看不到 `res_acme_restricted`（PC 未覆盖），也看不到 Globex 资源；Carol 看不到 Globex 资源；Grace 默认只看到集团共享资源 `res_nova_shared`；Superadmin 能看到全部租户资源。

### 5.7 变更时间线与 VERSION 历史快照

```bash
# 查看 handbook 的变更时间线、当前记录和最新版本快照
HISTORY=$(curl -sS "$BASE/history/resource/res_acme_handbook" \
  -H "Authorization: Bearer $CAROL")
echo "$HISTORY" | python -m json.tool

# 取第一个 revision 给出的稳定读取边界，读取创建后的版本
AT=$(echo "$HISTORY" | python -c 'import sys,json; print(json.load(sys.stdin)["data"]["revisions"][0]["snapshot_at"])')
curl -sS --get "$BASE/history/resource/res_acme_handbook" \
  --data-urlencode "at=$AT" -H "Authorization: Bearer $CAROL" | python -m json.tool

# 同样可追溯策略边；使用创建 ASSIGN 时返回的完整 id 或短 id
curl -sS "$BASE/history/assign/<assign_id>" -H "Authorization: Bearer $CAROL"
```

支持的历史表为 `resource/node/assign/assoc/prohibit`。每个 `revisions[i].snapshot_at` 是读取该次变更后状态的推荐边界；`snapshot` 才是记录内容，`change_event` 本身只保存索引和元数据。资源删除后，`current` 和最新 `snapshot` 为空，但传删除前的 revision 边界仍能读到旧版本。Alice 等普通成员调用历史接口返回 403，Carol 不能读取 Globex 历史。

> 事件时间早于事务最终提交，不要自行对事件时间固定加 `1ms` 或 `1ns`。请使用响应提供的 `snapshot_at`；没有更多 revision 时，接口使用历史列表生成时间读取最新状态。

### 5.8 类型化标签：写入、接口与 selector

样例 `40_typed_tags.surql` 注册了 10 个不可变命名类型、13 个标签定义、1 个接口和 17 条标签值。所有值都通过正式 `fn::tag::write` 写入，覆盖 record、variant、enum、flags、union、list、option、tuple、map、alias，以及 `str / float / bool / datetime / record / range<min,max>` 六种基础标量；不支持 `result` 或 `int` 基础类型。

```bash
# 已认证用户读取类型和标签定义；注册写操作仅平台超管可用
curl -sS "$BASE/tags/types" -H "Authorization: Bearer $ALICE"
curl -sS "$BASE/tags/definitions?table=resource" -H "Authorization: Bearer $ALICE"

# 读取 handbook 的 11 条标签和已附加接口
curl -sS "$BASE/tags/entity/resource/res_acme_handbook" \
  -H "Authorization: Bearer $ALICE" | python -m json.tool

# carol 更新 deployment record：replicas 是 float，JSON 整数也可接受
curl -sS -X PUT "$BASE/tags/entity/resource/res_acme_handbook/deployment" \
  -H "Authorization: Bearer $CAROL" -H 'Content-Type: application/json' \
  -d '{"value":{"environment":"prod","replicas":4,"owner":"data-platform"}}'

# option<str>：请求包含 value:null 表示显式空值；省略 value 才会使用默认值
curl -sS -X PUT "$BASE/tags/entity/node/u_alice/nickname" \
  -H "Authorization: Bearer $CAROL" -H 'Content-Type: application/json' \
  -d '{"value":null}'

# selector：只返回调用者实际可读的实体，不是仅按 tenant 过滤
curl -sS -X POST "$BASE/tags/query" \
  -H "Authorization: Bearer $ALICE" -H 'Content-Type: application/json' \
  -d '{"key":"environment","op":"eq","value":"prod","table":"resource"}'
```

接口附加会先预检必需项，再填接口/标签默认值。`core:managed_resource@1` 必需 `environment`（接口默认 `prod`）和 `region`（无默认值），可选 `deployment`。新导入的 restricted 资源尚无 region，直接附加会返回 422 `interface_incomplete`，且不会部分写入 environment；先补 region 后即可成功：

```bash
curl -sS -X PUT "$BASE/tags/entity/resource/res_acme_restricted/region" \
  -H "Authorization: Bearer $CAROL" -H 'Content-Type: application/json' \
  -d '{"value":"beijing"}'

curl -sS -X POST "$BASE/tags/entity/resource/res_acme_restricted/interface" \
  -H "Authorization: Bearer $CAROL" -H 'Content-Type: application/json' \
  -d '{"interface":"tag_interface:core_managed_resource_1"}'

# 分离接口只删除接口关系，已经写入的 environment/region 标签仍保留
curl -sS -X DELETE "$BASE/tags/entity/resource/res_acme_restricted/interface/core_managed_resource_1" \
  -H "Authorization: Bearer $CAROL"
```

普通成员不能修改资源标签；Carol 不能读取 Globex 资源标签；Superadmin 可跨租户注册和查询。标签关系暂未接入 `/history` 白名单，标签类型不可变，标签值历史与 NGAC `VERSION` 历史分开理解。

### 5.9 管理接口与租户开通

```bash
# 平台超管创建集团（自动创建 pc_group_<slug>、ua_group_<slug>_all/admin、oa_group_<slug>_shared 及初始边）
curl -sS -X POST "$BASE/admin/groups" \
  -H "Authorization: Bearer $SUPER" -H 'Content-Type: application/json' \
  -d '{"slug":"umbrella","name":"Umbrella Group"}'

# 平台超管创建租户（自动创建 pc_<slug>、ua_<slug>_all/admin/member、oa_<slug>_root 及初始边，并给平台超管 UA 授权 root OA）
curl -sS -X POST "$BASE/admin/tenants" \
  -H "Authorization: Bearer $SUPER" -H 'Content-Type: application/json' \
  -d '{"slug":"initech","name":"Initech","group":"umbrella"}'

# 创建租户管理员（分配到新租户的 ua_<slug>_admin）
curl -sS -X POST "$BASE/admin/users" \
  -H "Authorization: Bearer $SUPER" -H 'Content-Type: application/json' \
  -d '{"username":"peter","password":"Initech#123","name":"Peter","tenant":"initech","uas":["node:ua_initech_admin"]}'

# 新租户管理员通过原生 RECORD access 登录后即可管理本租户
curl -sS -X POST "$ORIGIN/signin" \
  -H 'Content-Type: application/json' \
  -d '{"ns":"ngac","db":"main","ac":"app_user","username":"peter","password":"Initech#123"}'
```

权限边界：

- `POST /admin/groups`、`POST /admin/tenants` 仅平台超管可用。
- `GET /admin/tenants`：平台超管全部；集团管理员仅本集团；租户管理员仅自己租户。
- `POST /admin/users`：平台超管任意；租户管理员仅限本租户且 UA 必须属于本租户；集团管理员仅限本集团范围内的集团级 UA。
- 原生 grant 的清理和撤销通过 SurrealDB `ACCESS ... PURGE` / `ACCESS ... REVOKE` 运维语句处理，不暴露为业务 Custom API。
- 平台超管可通过节点/资源接口跨租户操作（如为 Globex 创建/删除节点与资源），因为 `platform_admin = true` 且 seed 中拥有显式跨租户 assoc。

### 5.10 GraphQL 只读查询

同一批数据也可以用 `/graphql` 读，权限仍是 NGAC 行级判定。前提：实例以**只读查询预设**启动（`--deny-arbitrary-query guest`），否则 record 用户会拿到 403。

```bash
# 只读查询预设（18002）：record 用户可用 /graphql
surreal start "surrealkv://ngac-gql?versioned=true&retention=90d" \
  --bind 127.0.0.1:18002 --user root --pass root --deny-arbitrary-query guest

# alice 登录，取原生 access（WITH REFRESH 时是 {access, refresh} 对象）
ACCESS=$(curl -sS -X POST http://127.0.0.1:18002/signin -H 'Content-Type: application/json' \
  -d '{"ns":"ngac","db":"main","ac":"app_user","username":"alice","password":"Password#123"}' \
  | python -c "import sys,json;print(json.load(sys.stdin)['token']['access'])")

# 只返回 alice 能 read/manage 的资源，与 /api/ngac/main/resources 完全一致
curl -sS -X POST http://127.0.0.1:18002/graphql \
  -H "Surreal-NS: ngac" -H "Surreal-DB: main" \
  -H "Authorization: Bearer $ACCESS" -H 'Content-Type: application/json' \
  -d '{"query":"{ gqlResources(order:{asc:title}) { id title kind tenant } }"}'

# 过滤 + 聚合 + 游标分页
curl -sS -X POST http://127.0.0.1:18002/graphql \
  -H "Surreal-NS: ngac" -H "Surreal-DB: main" \
  -H "Authorization: Bearer $ACCESS" -H 'Content-Type: application/json' \
  -d '{"query":"{ gqlResources_aggregate(groupBy:[kind]) { kind count } }"}'

# 标签也按实体读权限过滤（alice 只看到自己可读实体上的标签）
curl -sS -X POST http://127.0.0.1:18002/graphql \
  -H "Surreal-NS: ngac" -H "Surreal-DB: main" \
  -H "Authorization: Bearer $ACCESS" -H 'Content-Type: application/json' \
  -d '{"query":"{ gqlEntityTags(where:{key:{eq:\"environment\"}}, limit:10) { key entity value_kind value_str } }"}'
```

对照关系：

| 账号 | `gqlResources` | 说明 |
| --- | --- | --- |
| `alice` | 3 条（handbook / salary / nova_shared） | 与 `GET /resources` 逐条一致 |
| `bob` | Acme 内可见部分 | 无 Globex |
| `carol`（租户管理员） | 本租户全部 | 管理员可见性由 `can_read_policy_node` 决定 |
| `superadmin` | 6 条跨租户 | `gqlNodes_aggregate.count = 37` |

注意：

- 只带 `X-Tenant` 头不会扩权：`fn::gql::ctx()` 只信 `$auth` 对应的 online 会话，账号与租户来自 `$auth.user`。
- Schema 里只有 `signIn` / `signUp` 两个 mutation；`create/update/delete` 一律走 Custom API。
- 匿名请求、被停用账号、`suspended` 租户成员访问 `/graphql` 返回 403/401，不会退化成空结果以外的信息泄露。
- 行级谓词逐行求值，务必带 `where` / `limit`；无过滤全量拉取只适合小租户。

### 5.11 日期 / 引用标签与原生类型请求

```bash
# 平台超管注册一个 datetime 标签和一个 record<app_user> 标签
curl -sS -X POST "$BASE/tags/definitions" \
  -H "Authorization: Bearer $SUPER" -H 'Content-Type: application/json' \
  -d '{"key":"reviewed_at","type":"datetime","applies_to":["resource"]}'

curl -sS -X POST "$BASE/tags/definitions" \
  -H "Authorization: Bearer $SUPER" -H 'Content-Type: application/json' \
  -d '{"key":"reviewer","type":"record<app_user>","applies_to":["resource"]}'

# 写入：datetime 需要 RFC 3339；record 需要能解析成真实 record 的引用
curl -sS -X PUT "$BASE/tags/entity/resource/res_acme_handbook/reviewed_at" \
  -H "Authorization: Bearer $CAROL" -H 'Content-Type: application/json' \
  -d '{"value":"2026-03-01T08:30:00Z"}'

curl -sS -X PUT "$BASE/tags/entity/resource/res_acme_handbook/reviewer" \
  -H "Authorization: Bearer $CAROL" -H 'Content-Type: application/json' \
  -d '{"value":"app_user:alice"}'

# 范围查询走 value_time 索引；引用查询走 value_ref
curl -sS -X POST "$BASE/tags/query" \
  -H "Authorization: Bearer $CAROL" -H 'Content-Type: application/json' \
  -d '{"key":"reviewed_at","op":"gte","value":"2026-01-01T00:00:00Z"}'
```

拒绝语义（400 `tag_type_mismatch`，`details.code` 指明原因）：

| 输入 | `details.code` |
| --- | --- |
| `"not-a-date"` | `expected_datetime` |
| `"resource:res_acme_salary"`（`record<app_user>` 下） | `record_table_mismatch` |
| `"app_user:not-there"`（无法解析成 record） | `expected_record_ref` |
| `"record<NotAtable>"` 注册 | `unsupported_tag_primitive` |
| `1.2`（`range<0,1>` 下） | `range_above_maximum` |
| `-0.1`（`range<0,1>` 下） | `range_below_minimum` |
| `"0.5"` 字符串（`range<0,1>` 下） | `expected_range` |
| `range<0,1,2>` 注册 | `unsupported_tag_primitive` |

标签本身只存引用，不解引用目标行；引用目标是否可读仍由 NGAC 决定，不会因为写了标签而获得额外权限。

```bash
# 有界数值：range<min,max>，两个边界必填、闭区间、投影到 value_float
curl -sS -X POST "$BASE/tags/definitions" \
  -H "Authorization: Bearer $SUPER" -H 'Content-Type: application/json' \
  -d '{"key":"confidence","type":"range<0,1>","applies_to":["resource"]}'

curl -sS -X PUT "$BASE/tags/entity/resource/res_acme_handbook/confidence" \
  -H "Authorization: Bearer $CAROL" -H 'Content-Type: application/json' \
  -d '{"value":0.42}'

# 越界与类型错误都是 400 tag_type_mismatch，details.code 区分原因
curl -sS -X PUT "$BASE/tags/entity/resource/res_acme_handbook/confidence" \
  -H "Authorization: Bearer $CAROL" -H 'Content-Type: application/json' \
  -d '{"value":1.2}'          # -> range_above_maximum
```

```bash
# 租户管理员提交一个原生类型请求：名称使用受控前缀，body 是结构化 spec
curl -sS -X POST "$BASE/admin/types/requests" \
  -H "Authorization: Bearer $CAROL" -H 'Content-Type: application/json' \
  -d '{"name":"tag_acme_env","spec":{"kind":"enum","cases":["dev","stage","prod"]},"reason":"acme 环境枚举"}'

# 复用同一个 spec 也能拼出复合类型：库内 fn::ddl::render_spec() 渲染成
#   { code: string, stage: 'low' | 'high' }
curl -sS -X POST "$BASE/admin/types/requests" \
  -H "Authorization: Bearer $CAROL" -H 'Content-Type: application/json' \
  -d '{"name":"t_acme_ticket","spec":{"kind":"object","fields":{
        "code":{"kind":"scalar","name":"string"},
        "stage":{"kind":"enum","cases":["low","high"]}}}}'

# 自由文本在申请侧即被拒绝；执行前 WASM 还会再做一次完整文法校验
curl -sS -X POST "$BASE/admin/types/requests" \
  -H "Authorization: Bearer $CAROL" -H 'Content-Type: application/json' \
  -d '{"name":"t_acme_bad","body":"'"'"'a'"'"' | '"'"'b'"'"'"}'   # -> 400 invalid_type_spec

# 平台超管审批：响应返回前，ext::ngac_ddl 已同步执行 DEFINE TYPE
curl -sS -X POST "$BASE/admin/types/requests/<request_id>/approve" \
  -H "Authorization: Bearer $SUPER" -H 'Content-Type: application/json' -d '{"note":"ok"}'
# 成功：status=applied, applied_via=extension
# 失败：HTTP 502 ddl_extension_apply_failed，并留下 status=failed 的错误回执

curl -sS -X POST "$ORIGIN/sql" -u root:root -H "Surreal-NS: ngac" -H "Surreal-DB: main" \
  -H 'Content-Type: text/plain' --data-binary 'RETURN (SELECT name, status, applied_via, applied_definition FROM type_ddl);'
```

```bash
# 审批后立即可用：枚举按声明顺序排序，可读值列表
curl -sS -X POST "$ORIGIN/sql" -u root:root -H "Surreal-NS: ngac" -H "Surreal-DB: main" \
  -H 'Content-Type: text/plain' --data-binary 'RETURN enum::values("tag_acme_env");'
```

`tag_type` 注册 `kind = "enum"` 时会由 `type_ddl_from_tag_type` 事件自动登记候选请求（例如 seed 的 `core:region@1` 会生成 `tag_core_region_v1 AS 'nanjing' | 'shanghai' | 'beijing'`）。手工 `manual` 与自动 `tag_type` 请求都在审批时同步调用 `ext::ngac_ddl::apply_type()`；WASM 完整解析 name/body 后，通过受控 root BINDINGS 回连本实例 `/sql`，只执行一条 `DEFINE TYPE OVERWRITE`。若回执未完成而请求停在 `approved`，可重试同一个 approve API；重试通过同一扩展执行且语句幂等。

### 5.12 标签类型废弃与迁移

下面用独立的 `core:priority` 演示完整闭环。先注册 v1/v2 两个不可变版本、定义标签并写入旧值：

```bash
# v1 使用 active；v2 改名为 live
curl -sS -X POST "$BASE/tags/types" -H "Authorization: Bearer $SUPER" \
  -H 'Content-Type: application/json' \
  -d '{"namespace":"core","name":"priority","version":1,"kind":"enum","definition":{"cases":["draft","active","retired"]}}'
curl -sS -X POST "$BASE/tags/types" -H "Authorization: Bearer $SUPER" \
  -H 'Content-Type: application/json' \
  -d '{"namespace":"core","name":"priority","version":2,"kind":"enum","definition":{"cases":["draft","live","retired"]}}'
curl -sS -X POST "$BASE/tags/definitions" -H "Authorization: Bearer $SUPER" \
  -H 'Content-Type: application/json' \
  -d '{"key":"priority","type":"tag_type:core_priority_1","applies_to":["resource"],"default_value":"draft"}'
curl -sS -X PUT "$BASE/tags/entity/resource/res_acme_handbook/priority" \
  -H "Authorization: Bearer $CAROL" -H 'Content-Type: application/json' -d '{"value":"active"}'
```

废弃不等于删除。`DELETE /tags/types/core_priority_1` 返回 405；正确操作是标记废弃并声明替代版本：

```bash
curl -sS -X POST "$BASE/tags/types/core_priority_1/deprecate" \
  -H "Authorization: Bearer $SUPER" -H 'Content-Type: application/json' \
  -d '{"reason":"active renamed to live","replacement":"tag_type:core_priority_2"}'
```

此时：

- `GET /tags/entity/resource/res_acme_handbook` 仍返回旧值 `active` 和 `type_ref = tag_type:core_priority_1`；
- 新建指向 v1 的定义、在新类型里嵌套引用 v1、或通过 `PUT .../priority` 写新值都会被拒；
- 若另一 active 命名类型还引用 v1，废弃先返回 `tag_type_has_dependents`，需要先升级/废弃那个依赖包。

先 dry-run，确认影响范围和映射，再执行：

```bash
# 只预检，不修改；返回 definitions / values / interfaces 和 before/after 样本
curl -sS -X POST "$BASE/tags/types/core_priority_1/migrate" \
  -H "Authorization: Bearer $SUPER" -H 'Content-Type: application/json' \
  -d '{"target":"tag_type:core_priority_2","value_map":{"active":"live"},"dry_run":true}'

# 全量预检通过后执行：值 -> live，type_ref -> v2，tag_def 同步重绑，普通写入恢复
curl -sS -X POST "$BASE/tags/types/core_priority_1/migrate" \
  -H "Authorization: Bearer $SUPER" -H 'Content-Type: application/json' \
  -d '{"target":"tag_type:core_priority_2","value_map":{"active":"live"}}'

# 查询迁移回执；失败执行也会留下 failed 回执与逐行错误
curl -sS "$BASE/tags/types/core_priority_1/migrate" -H "Authorization: Bearer $SUPER"
```

`value_map` 只转换 `enum` 值、`flags` 名称和 `variant.case`；variant payload、record、list、map 等其他值保持原样并重新按目标 schema 校验。任一老值、标签默认值或接口默认值不兼容目标，整个执行返回 422，业务数据不变。成功行的 `migrated_from / migration / migrated_at / migrated_by` 保留来源和审计链接。

### 5.13 全文检索与原生变更流

检索走 `GET /search`，命中后再逐条过 NGAC 读权限，所以同一个 `q` 在不同账号下结果不同：

```bash
# alice（Acme 文档 OA 成员）能搜到 Acme 手册
curl -sS "$BASE/search?q=handbook" -H "Authorization: Bearer $ALICE"

# 中文两字即可命中：class 分词器把「财务手册」当一个 token，靠 ngram(2,2) 子串匹配
curl -sS "$BASE/search?q=%E4%BA%A7%E5%93%81%E6%89%8B%E5%86%8C" -H "Authorization: Bearer $ALICE"

# carol（Acme 租户管理员）搜到的只有本租户：Globex 的 runbook 不会出现
curl -sS "$BASE/search?q=salary" -H "Authorization: Bearer $CAROL"

# bob 对 Acme 文档有 PROHIBIT，即使 BM25 命中也会被滤掉（count = 0）
curl -sS "$BASE/search?q=handbook" -H "Authorization: Bearer $BOB"

# q 至少 2 字符、limit 1–50，越界返回 400
curl -sS "$BASE/search?q=a" -H "Authorization: Bearer $ALICE"
curl -sS "$BASE/search?q=handbook&limit=99" -H "Authorization: Bearer $ALICE"
```

变更流是运维侧的只读取证层，**不是**业务接口：`SHOW CHANGES` 在 `DEFINE FUNCTION` / `DEFINE API` 体内是语法错误，只能在 root 的 `/sql` 顶层执行。

```bash
# 看某个表的变更：versionstamp、动作、以及更新时被替换掉的旧值
python scripts/show_changes.py --table resource --limit 5

# 只看某条记录（脚本在客户端按 record id 过滤）
python scripts/show_changes.py --table resource --record resource:res_acme_handbook

# 从某个版本戳或某个时间点开始读，直接看底层返回
curl -sS -X POST "$ORIGIN/sql" -u root:root -H "Surreal-NS: ngac" -H "Surreal-DB: main" \
  -H 'Content-Type: text/plain' --data-binary "SHOW CHANGES FOR TABLE resource SINCE d'2026-01-01T00:00:00Z' LIMIT 5;"
```

`INCLUDE ORIGINAL` 才会保留旧值：更新记录形如 `{current: {...}, update: [{op: "replace", path: "/n", value: <旧值>}]}`，删除记录形如 `{delete: {id, original: {删前整行}}}`。业务侧时间线仍读 `GET /history/:table/:id`，因为只有 `change_event` 知道 actor / tenant / group。

## 6. 三层策略演示：路由 / 行 / 字段

样例把「页面能不能打开、哪些行能看见、哪些列能读能写」全部写成表数据（`example/seed/50_policy.surql`，13 条语句），校验在库内完成，下面都是实测结果。

### 6.1 种子策略

| 类型 | key / 目标 | 配置 |
| --- | --- | --- |
| UI | `ui:identity` | `mode=authenticated`，`sort=10` |
| UI | `ui:resources` | `mode=authenticated`，`sort=20` |
| UI | `ui:ngac-check` | `mode=authenticated`，`sort=30` |
| UI | `ui:ngac-graph` | `mode=ngac`，`node=node:oa_acme_root`，`op=read`，`sort=40` |
| UI | `ui:policy-admin` | `mode=platform`，`sort=90` |
| API | `/admin/routes`、`/admin/scopes`、`/admin/fields` 的 GET/POST | 6 条全部 `mode=platform` |
| 行 | `row_scope:resource` | `strategy=ngac` |
| 字段 | `field_policy:app_user.password_hash` | `read_role=platform` + `hide`，`write_role=none` |

注意 `ui:ngac-graph` 没有写「租户管理员可见」，而是写「能 `read` `oa_acme_root` 才可见」——判断权交回图，所以将来加一个能读该 OA 的 UA 时不需要改策略。

### 6.2 同一份代码，清单因人而异

```bash
ORIGIN=http://127.0.0.1:18000
BASE=$ORIGIN/api/ngac/main
su=$(curl -sS -X POST $ORIGIN/signin -H 'Content-Type: application/json' \
  -d '{"ns":"ngac","db":"main","ac":"app_user","username":"superadmin","password":"SuperAdmin#123"}' \
  | python -c 'import json,sys;print(json.load(sys.stdin)["token"]["access"])')

curl -sS "$BASE/auth/routes" -H "Authorization: Bearer $su"
```

| 账号 | `ui` 清单 | `api` 清单 |
| --- | --- | --- |
| `superadmin` | 5 个（含 `ui:policy-admin`、`ui:ngac-graph`） | 6 个 `/admin/*` |
| `carol`（租户管理员） | 4 个（含 `ui:ngac-graph`，无 `ui:policy-admin`） | 0 个 |
| `alice`（成员 + 财务） | 3 个（identity / resources / ngac-check） | 0 个 |

`alice` 少了 `ui:ngac-graph` 不是因为角色名，而是她的 UA 在本样例中没有 `read` `oa_acme_root` 的路径。

### 6.3 关掉一个页面（不删代码、不重新部署）

```bash
# 先把 ui:ngac-check 下线，alice 的清单立刻少一项
curl -sS -X POST "$BASE/admin/routes" -H "Authorization: Bearer $su" -H 'Content-Type: application/json' \
  -d '{"key":"ui:ngac-check","mode":"never"}'

# 再打开
curl -sS -X POST "$BASE/admin/routes" -H "Authorization: Bearer $su" -H 'Content-Type: application/json' \
  -d '{"key":"ui:ngac-check","kind":"ui","label":"NGAC 权限诊断","mode":"authenticated","sort":30}'
```

同一时刻，`alice` 调 `GET /admin/routes` 得到 `403`（路由钩子在她进入服务函数之前就拒绝），`GET /auth/routes` 得到 `200`，匿名调 `GET /auth/routes` 得到 `401`（钩子对 `$auth = NONE` 放行，401 由 middleware 给）。

### 6.4 列掩码与写守卫

```bash
# 成员只看到掩码，租户管理员仍看真实内容
curl -sS -X POST "$BASE/admin/fields" -H "Authorization: Bearer $su" -H 'Content-Type: application/json' \
  -d '{"table_name":"resource","field":"content","read_role":"tenant_admin","read_action":"mask","mask":"[restricted]"}'

# 某列对所有人都只读：写入直接 403，而不是悄悄丢弃
curl -sS -X POST "$BASE/admin/fields" -H "Authorization: Bearer $su" -H 'Content-Type: application/json' \
  -d '{"table_name":"resource","field":"title","read_role":"public","write_role":"none","mask":"***"}'

curl -sS -X PATCH "$BASE/resources/res_acme_handbook" -H "Authorization: Bearer $ca" \
  -H 'Content-Type: application/json' -d '{"title":"hijacked"}'
# → {"ok":false,"error":{"code":"field_forbidden",...}}，行内容保持不变
```

注意更新走 `PATCH /resources/:id`（`FOR patch`），不是 `PUT`。

### 6.5 行范围是一个开关

```bash
curl -sS -X POST "$BASE/admin/scopes" -H "Authorization: Bearer $su" -H 'Content-Type: application/json' \
  -d '{"table_name":"resource","strategy":"none"}'      # 成员 GET /resources → count 0
curl -sS -X POST "$BASE/admin/scopes" -H "Authorization: Bearer $su" -H 'Content-Type: application/json' \
  -d '{"table_name":"resource","strategy":"ngac"}'      # 恢复逐行过图
```

### 6.6 前端表现

- 导航项来自 `/auth/routes`：`alice` 看不到「策略配置」入口；`superadmin` 登录后立即出现。
- 直接输入 `http://localhost:5173/policy`：`alice` 看到「当前账号没有这个页面的授权」面板，`superadmin` 看到三张策略表。
- 控制台里取消 `ui:ngac-check` 的「启用」后，`alice` 的清单立刻变成 2 项；重新勾选恢复 3 项（浏览器实测）。
- HomePage 的「NGAC 全图审计」区块由 `PolicyGate` 守卫，未授权时显示提示卡而不是空白。

## 7. 本地运行与验证

### 7.1 启动 SurrealDB 4.0.0

需要 `surreal` 4.0.0 二进制（Windows 为 `surreal-v4.0.0.windows-amd64.exe`；Linux 为 `surreal-v4.0.0.linux-amd64.tgz` 解压出的 `surreal`）。

```powershell
# PowerShell（Windows）：bucket、Surrealism 与 loopback 是必需配置
$env:SURREAL_BUCKET_FOLDER_ALLOWLIST = "$PWD\extensions\probe\dist"
surreal start "surrealkv://ngac-data?versioned=true&retention=90d" --bind 127.0.0.1:18000 --user root --pass root `
  --log warn --deny-arbitrary-query record,guest `
  --allow-experimental surrealism --allow-net 127.0.0.1:18000

# 另开一个终端进入项目根目录：先装扩展，再导入框架
python -m pip install zstandard==0.23.0
python scripts\install_extension.py
python scripts\import_surql.py          # 如需清空重建：python scripts\import_surql.py --reset
python scripts\validate_data.py         # 数据、模型与原生认证边界校验
python scripts\e2e_test.py              # 原生 Bearer JWT + 同步扩展 DDL 端到端验证
python scripts\validate_types.py        # 类型注册表、执行回执与扩展 provenance 校验
```

```bash
# Bash（Linux/macOS）
export SURREAL_BUCKET_FOLDER_ALLOWLIST="$PWD/extensions/probe/dist"
surreal start "surrealkv://ngac-data?versioned=true&retention=90d" --bind 127.0.0.1:18000 --user root --pass root \
  --log warn --deny-arbitrary-query record,guest \
  --allow-experimental surrealism --allow-net 127.0.0.1:18000 &

python -m pip install zstandard==0.23.0
python scripts/install_extension.py
python scripts/import_surql.py
python scripts/validate_data.py
python scripts/e2e_test.py
python scripts/validate_types.py
python scripts/validate_changes.py
```

> 必须启用 versioned SurrealKV 才能运行历史校验。启动 URI 的 `retention=90d` 默认保留 90 天历史版本，由 compaction 回收过期快照，不是精确到秒的表 TTL，也不会删除普通 `change_event` 行。内存引擎可运行普通鉴权、标签和 CRUD，但无法提供本项目使用的 `SELECT ... VERSION` 能力。

数据校验脚本 `scripts/validate_data.py` 会检查：集团/租户/演示账号齐全、37 个基线节点存在、资源与 object 节点 1:1、6 条轻量治理边、所有用户有节点和成员关系、所有边端点存在、有限期 ASSOC/ASSIGN 与过期证据存在、Bob 的永久/有限期禁止边、敏感 OA 与 restricted PC 覆盖、平台超管与集团管理员跨租户 assoc；同时验证图缓存、版本读取、41 条 API、原生存储型 `search_text VALUE` 与 BM25 索引，以及 10 个标签类型、13 个定义、17 条标签值、类型版本、`str / float / bool / datetime / record / range<min,max>` 标量边界和原生类型请求队列一致性。

### 7.2 端到端测试覆盖（`scripts/e2e_test.py`）

- 认证：原生 `/signin`、Bearer `$auth` 上下文和无效凭据拒绝；`WITH REFRESH` 续期、登录时间更新、jti 元数据保护、账号级 access 即时失效、refresh 防重放和重新登录不复活旧 token 由 `frontend/scripts/sdk-smoke.mjs` 验证。
- NGAC 决策：23 组 allow/deny 场景（成员、财务、禁止、有限期禁止、过期授权、缺失 PC、租户隔离、集团共享、集团管理员只读跨租户、平台超管跨租户）。
- 审计：`explain` 缺失 PC 阻塞点、活跃禁止边、有限期禁止 `until`、过期关联证据、允许决策无阻塞点、解释接口的管理权限。
- 图：租户图、集团作用域图、超管全量图、普通用户 403、跨租户管理员 403、不存在租户 404。
- CRUD：节点增删改查与重复/非法 kind/受保护节点；ASSIGN/ASSOC/PROHIBIT 永久与有限期创建、重复冲突、非法策略对、非法 `until`、删除、节点引用保护；租户管理员跨租户边 403；集团管理员集团级节点与部分跨租户 ASSOC。
- 资源：创建生成无连字符 object id、同步事件更新节点、读/更新/删除、Alice 创建与删除边界、Bob prohibition 拒绝、列表 NGAC 过滤、Globex/Acme 隔离、集团共享资源。
- 事件与历史：资源 v1/v2 快照、object 独立时间线、ASSIGN 创建/删除及删除前快照、资源删除后追溯、轻量边自动清理、普通用户与跨租户 403、非法表/时间参数 400。
- 原生类型：结构化 spec、租户/集团申请与超管审批、WASM 同步落库复合类型和自动枚举、`applied_via=extension`、SQL 注入拒绝、失败回执与同路径重试。
- 类型化标签：类型注册权限、禁止 `result/int`、record 可选/未知/必填字段、所有复合类型正反向值、显式 `null`、合并策略、接口预检/默认值/分离、selector 数值与 variant case 查询、跨租户和 NGAC 读权限过滤。
- 检索：BM25 命中与分数、CJK 二字子串、租户作用域、跨租户与 PROHIBIT 过滤、短查询/越界 limit/未知租户 400·404、写后即时可搜、改正文后旧词消失新词命中、删除后掉出索引。
- 管理：集团/租户/用户开通、重复冲突、角色列表作用域、新租户管理员原生登录并管理本租户、跨租户用户开通拒绝和超管跨租户节点。
- 三层策略：清单因用户而异（超管 5 个 UI + 6 个 API、carol 4 个 UI、alice 3 个 UI）、`mode=ngac` 真的走图（`ui:ngac-graph` 只对能读 `oa_acme_root` 的账号出现）、匿名调 `/auth/routes` 是 401 而非 403、成员调 `/admin/routes` 是 403、路由开关即时增删清单项、字段掩码随角色变化且可开关、写守卫返回 `field_forbidden` 且行内容不变、行范围 `none` 使可见数归零再恢复。

## 8. 适配真实企业的建议

1. 用 `/admin/groups` 和 `/admin/tenants` 建立集团/租户骨架（或直接按 seed 文件方式批量导入）。
2. 把部门/岗位映射为 UA（如 `ua_<tenant>_<dept>`），通过 `/ngac/assign` 把 UA 挂到对应 PC；把文档域/数据域映射为 OA 树，把具体业务资源映射为 `object` 节点并挂到 OA。
3. 先用 `POST /ngac/assoc` 配置最小允许权限，再用 `POST /ngac/prohibit` 配置临时/敏感禁止；用 `until` 表达临时授权/临时冻结，保留过期记录作为审计依据。
4. 每次权限变更后，用 `POST /ngac/explain` 验证预期决策与阻塞点，用 `GET /ngac/graph` 查看完整拓扑，再通过 `scripts/e2e_test.py` 回归。
5. 将 `scripts/validate_data.py`、`scripts/e2e_test.py` 接入自己的 CI；示例 GitHub Actions 工作流见 `.github/workflows/ci.yml`。
