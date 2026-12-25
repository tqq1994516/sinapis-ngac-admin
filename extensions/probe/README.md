# Surrealism 扩展：唯一运行时 DDL 执行器

本目录包含主框架必需的 Surrealism/WASM 归档。主实例将它定义为 `ext::ngac_ddl`，由 `fn::ddl::apply_one()` 调用 `apply_type(name, body)`。**运行时 `DEFINE TYPE` 只能经这条显式 root 代理执行；没有 `AUTHENTICATE` 自动落库、`eval::surql`、root 手工 applier 或其他兜底通道。**

## 权限模型与调用链

| 链路 | 4.0.0 实测结果 |
| --- | --- |
| 纯计算 | `add(2,3) = 5`，`hello("ngac") = "hello, ngac"` |
| 调用者事务 `sql(...)` | root 可以执行 DDL；RECORD 得到 `IAM error`。`Host::sql()` 继承调用者身份，不会自动提权 |
| 显式 root 代理 `apply_type(...)` | WASM 从 ABI 5 `BINDINGS` 读取 endpoint、NS/DB 和 root 凭据，经宿主 `http::post` 请求同一实例 `/sql`，同步执行一条受限 `DEFINE TYPE OVERWRITE` |
| 注入拦截 | 第二条语句、非法名称、坏泛型、坏 object 或未知类型在 WASM 内返回 `ERR`，不会发出 root HTTP 请求 |

主框架的实际链路是：

```text
管理员提交结构化 spec
  → 平台超管审批
  → Custom API / fn::ddl::decide()
  → fn::ddl::apply_one() 再次检查 platform_admin
  → ext::ngac_ddl::apply_type(name, body)
  → WASM 再次解析完整封闭类型文法
  → root Basic Auth 回连本实例 /sql
  → DEFINE TYPE OVERWRITE ...
  → 同步写回 applied / failed 和 applied_definition
```

批准接口只有在类型已落库后才返回 `applied`。失败返回 `502 ddl_extension_apply_failed`，并保留 `failed` 回执；登录、刷新 token 和普通业务请求都不会处理 DDL。

## 支持的类型文法

`apply_type` 不是只检查分号，而是递归下降解析并完整消费输入：

- `scalar`：`string / bool / int / float / decimal / number / datetime / duration / bytes / uuid / ulid / any`
- `enum`：`'draft' | 'live'` 形式的有序字符串字面量联合
- `record<...>`、`array<...>`、`set<...>`、`option<...>`：支持可选长度/数值参数与嵌套
- `union`：`|` 联合
- `object`：`{ field: type, optional: option<type> }`

名称只允许 `^(t_|g_|tag_)[a-z0-9_]{1,60}$`，并拒绝内置类型名。SurQL renderer 与 WASM parser 使用同一套封闭词汇，形成提交侧和执行侧双重校验。该函数不接受表名、字段名、完整 DDL 或任意 SurrealQL。

## 文件与产物

```text
extensions/probe/
├── Cargo.toml / Cargo.lock  # 钉死 Surrealism 与 SurrealDB 类型依赖
├── src/lib.rs               # add / hello / sql / apply_type 导出
├── src/root_ddl.rs          # 类型 parser、BINDINGS、root HTTP 代理与单元测试
├── package.toml             # ABI 5、BINDINGS、函数和网络能力声明
├── exports.toml             # 组件导出 ABI 契约
├── build.ps1                # 编译 → 剥 init → 暂存 → 打包
├── strip_init.py            # 删除组件层 init 导出并 validate
├── pack_surli.py            # zstd tar + MANIFEST + digest
└── dist/ngac_ext_probe.surli # 主框架必需、随仓库追踪的运行归档
```

当前归档 digest 为 `sha256:266de7044b56cd121c6f596b3d1028864d9a22cf48784c61f6f05a96db04fa68`。修改 Rust、ABI、导出签名或 package 后必须重新构建并使用新 digest，不能复用旧值。

## 构建

```powershell
rustup target add wasm32-wasip2
pwsh extensions/probe/build.ps1 -WasmTools C:\tools\wasm-tools.exe
cargo test --manifest-path extensions/probe/Cargo.toml --target x86_64-pc-windows-msvc
```

目标是 `wasm32-wasip2`，不是 `wasm32-wasip1`。stock 4.0 要求预初始化组件；`build.ps1` 使用 `strip_init.py` 删除组件层对外 `init` 导出，再执行 `wasm-tools parse` 和 `validate`。最终 `.surli` 是 zstd 压缩 tar，`MANIFEST` 的 SHA-256 就是 `DEFINE EXTENSION ... DIGEST` 的值。

## 主实例安装

服务必须启用 Surrealism、file bucket 目录白名单和本实例 loopback 网络：

```powershell
$env:SURREAL_BUCKET_FOLDER_ALLOWLIST = "$PWD\extensions\probe\dist"
surreal start "surrealkv://ngac-data?versioned=true&retention=90d" `
  --bind 127.0.0.1:18000 --user root --pass root --log warn `
  --deny-arbitrary-query record,guest `
  --allow-experimental surrealism --allow-net 127.0.0.1:18000

python -m pip install zstandard==0.23.0
python scripts/install_extension.py
python scripts/import_surql.py --reset
```

`install_extension.py` 从归档重新计算 digest，定义 `ngac_modules` bucket 和 `ext::ngac_ddl`，注入 BINDINGS，并只开放 `http::post` 与目标 loopback 网络。扩展未安装、bucket 不可读、digest 不匹配或网络未放行时，DDL 会失败；系统不会切换到其他执行器。

`--deny-arbitrary-query record,guest` 是带高权限代理实例的必要边界。若允许 RECORD 任意 `/sql`，调用者就可能直接触达扩展导出；不要在同一业务实例上同时开放任意 RECORD 查询和该 root 代理。

## 独立验证

主实例禁止 RECORD `/sql`，所以“普通事务不自动提权”的负例在独立临时实例执行：

```powershell
python scripts/verify_extension.py `
  --url http://127.0.0.1:18014 `
  --bucket "$PWD/extensions/probe/dist"
```

该实例需以 `memory`、`--allow-experimental surrealism`、`--allow-net 127.0.0.1:18014` 和相同 bucket allowlist 启动。验证覆盖 ABI 5、纯计算、root/RECORD 调用者事务差异、显式 root 代理的枚举与复合类型、SQL 注入拒绝和负向类型检查。GitHub Actions 使用独立 18004 等价探针端口运行同一脚本；主 E2E 则验证 Custom API 审批、同步回执和无兜底行为。

## 运维与安全边界

- **独立事务**：root `/sql` 是新的 HTTP 请求和事务。DDL 已提交后，调用者后续断连或回执失败不能回滚它。若请求停在 `approved`，可对同一个 approve API 重试；仍只走扩展，且 `DEFINE TYPE OVERWRITE` 幂等。
- **高权限代理**：`apply_type` 的能力来自 BINDINGS 中的另一组凭据和另一次 HTTP 请求，不是调用者事务自动提权。主框架禁止任意 RECORD `/sql`，业务端只能经 Custom API 间接调用。
- **双重校验**：申请侧校验租户/集团 scope、平台超管审批和结构化 spec；WASM 再校验名称及完整文法。失败不会发出 root 请求。
- **密钥与供应链**：ABI 5 的 `sensitive = true` 不等于对 owner 加密，root 查询 definition 仍可能看到字面量。生产应使用受控 secret、独立高权限凭据、签名归档、digest/依赖审查和受限 bucket。
- **探针导出不是业务 API**：`sql()` 只用于证明调用者权限模型；业务只使用 `apply_type()`，不得把任意 SQL、root 参数或扩展直连接口暴露给前端。
