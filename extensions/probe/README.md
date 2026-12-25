# `ext::ngac_ddl`：数据库级受限 DDL 扩展

这是运行时 `DEFINE TYPE` 的唯一执行器。它只向 SurQL 暴露两个函数：

```surql
RETURN ext::ngac_ddl::add(1, 2);
-- 安装阶段健康检查：3

RETURN ext::ngac_ddl::apply_type("tag_demo_status", "'draft' | 'done'");
-- OK DEFINE TYPE OVERWRITE tag_demo_status AS 'draft' | 'done'
```

`apply_type(name, body)` 先由 WASM 内部的递归下降解析器校验完整输入，仅接受单个类型表达式及其嵌套结构；拒绝第二条语句、尾随 token、非法空格、未知标量和坏泛型。通过后，它使用受保护的数据库级 `EDITOR` 凭据回连本实例 `/sql`，执行一条 `DEFINE TYPE OVERWRITE <name> AS <body>`。返回值统一为 `OK <statement>` 或 `ERR <reason>`，供 SurQL 同步写入 `applied/failed` 回执。

不提供任意 SQL、任意查询、字符串 DDL 透传或网络代理导出。安装脚本生成的数据库身份不能管理 IAM 用户，也不能访问其他数据库。

## 构建

要求 PowerShell 7、Rust stable、`wasm32-wasip2` target、wasm-tools 1.264.0 与 Python `zstandard==0.23.0`。

```powershell
python -m pip install zstandard==0.23.0
rustup target add wasm32-wasip2
# wasm-tools 已在 PATH 时直接运行 build.ps1；否则用 -WasmTools 指定可执行文件。
pwsh -File .\build.ps1 -WasmTools <wasm-tools路径>
```

脚本执行 release 构建、组件层 `init` 导出剥离、wasm-tools validate、`.surli` 打包和归档检查。输出为 `dist/ngac_ext_probe.surli`，包版本 `1.1.0`，guest ABI `5`。

`target/`、`pkg/`、`dist/` 和中间 WASM/WAT 都是忽略的编译产物，不归 Git 管理。CI 与 Pages 从 `Cargo.lock` 锁定的源码依赖现场构建；每次构建会打印归档 digest，安装器也会从 `MANIFEST` 字节内容重新计算 SHA-256，而不是依赖仓库中的固定哈希或压缩文件哈希。

## 部署与最小权限

业务实例启动时启用 Surrealism、受控 file bucket 和唯一 loopback 网络目标，并禁止 RECORD/GUEST 任意查询。安装器执行以下步骤：

1. 校验 `.surli` 归档、MANIFEST digest 和 guest ABI。
2. 创建随机密码的数据库级 `ngac_ddl_editor`，角色为 `EDITOR`。
3. 将随机用户名和密码保存在 `PERMISSIONS NONE` 的 `extension_secret:ngac_ddl`。
4. `DEFINE EXTENSION BINDINGS` 只保存从该记录读取的 SELECT 表达式，不在 `INFO FOR DB` 中展开密码字面量。
5. 只授予 `write`、`http::post` 与同一 loopback target，并设置 16 MiB 内存和 10 秒超时。
6. 通过 `add()` 做健康检查，再检查扩展定义与能力配置。

凭据只供扩展回连使用，不进入前端、Custom API 或业务响应。HTTP 请求同时携带工作数据库定位头和认证定位头；目标固定为安装时选择的同一 SurrealDB 实例。

开发归档使用 `UNSIGNED` 加 digest 校验。生产部署还应使用签名归档、受控 secret 管理和供应链审查。

## 验证

在独立、可销毁的 probe 实例上执行：

```powershell
$env:SURREAL_URL = "http://127.0.0.1:18001"
python .\..\..\scripts\verify_extension.py
```

探针覆盖：

- 归档 digest、导出列表与能力边界；
- 数据库级 EDITOR 不能管理 IAM、不能跨数据库；
- `INFO FOR DB` 不包含数据库 EDITOR 密码字面量；
- RECORD 通过受限函数同步创建枚举、record、数组和复合 object 类型；
- 第二条语句、尾随 token、非法空格与未知类型的注入在 HTTP 前被拒绝。

不要在存有重要数据的数据库中运行验证脚本。

## 事务边界

扩展 `/sql` 请求是独立事务。DDL 已提交后，调用方后续失败不能回滚它；如果业务回执尚未完成，可以重试同一个 approve API。执行语句使用 `DEFINE TYPE OVERWRITE`，重试保持幂等，实际执行仍只经过本扩展。
