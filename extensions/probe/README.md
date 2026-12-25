# `extensions/probe` — Surrealism 扩展链路的最小可运行样本

这个目录存在的唯一目的，是把「SurrealDB 4.0 的 Surrealism 扩展到底能不能用、能不能当提权点」
从文档推测变成可复现的实测。结论先放这里，步骤在下面。

| 问题 | 实测结果（4.0.0 for windows on x86_64） |
| --- | --- |
| 扩展能不能被加载并调用 | 能。`ext::probe::add(2,3)` → `5`，`ext::probe::hello("ngac")` → `'hello, ngac'` |
| 扩展里能不能执行 DDL | 能。`ext::probe::sql("DEFINE TYPE probe_x AS string;")` 之后 `INFO FOR DB` 的 `types` 里出现 `probe_x` |
| 那是不是就能让普通用户借扩展建类型 | 不能。同一个导出，换成 RECORD 会话调用 → `IAM error: Not enough permissions to perform this action` |
| 那它的权限是谁的 | 调用者的。`Host::sql()` 走 `Context::new_child_with_capabilities(&self.ctx, …)`，`enter_extension()` 只递增嵌套深度，不换身份 |

所以对这个项目而言：**扩展是「计算」的容器，不是「授权」的跳板**。运行时的类型落库仍然只能放在
`AUTHENTICATE` 钩子里（全库唯一在调用者身份之外求值的位置），route/row/field 三层的判定继续留在
SurrealQL 函数里 —— 可审计、可版本化、能进 `CHANGEFEED`，这些都是扩展给不了的。

## 归档里有什么

```
extensions/probe/
├── Cargo.toml           # cdylib，钉死 surrealism =0.7.0 / surrealdb-types =4.0.0 / 同名 derive
├── src/lib.rs           # add / hello / sql 三个导出
├── package.toml         # 落在 .surli 内 surrealism/package.toml
├── exports.toml         # 落在 .surli 内 surrealism/exports.toml（Kind 的 hex 是契约的一部分）
├── build.ps1            # 一条命令：编译 → 剥 init → 暂存 → 打包
├── strip_init.py        # 删组件层 `init` 导出并 validate
├── pack_surli.py        # 手打包：zstd tar + MANIFEST，打印 DIGEST
└── README.md
```

## 一条命令出归档

```powershell
pwsh extensions/probe/build.ps1 -WasmTools C:\tools\wasm-tools.exe
```

它做的是下面第 1–3 步，产出 `dist/ngac_ext_probe.surli` 并打印 `digest`。构建是确定性的：
同样的源码与版本重编，`digest` 稳定为 `sha256:9c16d7ad7c1cdb9b00aed327b0dccb2bcf52c95d884f36373e1bda0dae42f851`。

## 五步跑通（手工版）

### 1. 编译 guest 组件

目标是 `wasm32-wasip2`（组件模型），不是 `wasm32-wasip1`。

```powershell
rustup target add wasm32-wasip2
$env:RUSTC = "$env:USERPROFILE\.rustup\toolchains\stable-x86_64-pc-windows-msvc\bin\rustc.exe"
rustup run stable cargo build --release --target wasm32-wasip2
```

两个坑，都会以看不懂的方式失败：

* **必须钉 `RUSTC`**。机器上如果还有独立安装的 rustc（例如 `C:\Program Files\Rust stable MSVC`），
  cargo 会用 PATH 里那个去编 `wasm32-wasip2`，报 `can't find crate for 'core'`。
* **先清 `target/`**。换工具链后残留的 rlib 会触发 `E0514: found crate compiled by an incompatible
  version of rustc`。

产物校验：magic `00 61 73 6d`，版本字节 `0d 00 01 00`（组件），字符串表里含 `surrealism:extension`。

### 2. 剥掉组件层的 `init` 导出

stock 二进制拒绝未预初始化的组件：

```
the component still exports 'init', so it was not pre-initialised; rebuild it with 'surreal ext build'
```

判断在 `surrealism/runtime/src/runtime.rs`（`comp.get_export_index(None, "init")`）。官方的
`surreal ext build` 会跑一次 `init` 并把内存快照写回，同时删掉这个导出；这里没有 CLI，就手工删。

组件里 `"init"` 出现三处，**只删第三处**：

```
;; 1) 核心模块内的定义        —— 留着
(export "init" (func $init))
;; 2) 组件层的 alias           —— 留着
(alias core export $main "init" (core func $init))
;; 3) 组件层的对外导出        —— 删掉这一整行
(export $"#func36 init" (@name "init") (func $init))
```

删错第 1 处会让第 2 处悬空，`wasm-tools validate` 报 `core instance N has no export named 'init'`，
wasmtime 直接 `failed to parse WebAssembly module`。正确删完后 `validate` 退出码 0。

```powershell
wasm-tools print mod.wasm -o mod.wat
python extensions/probe/strip_init.py --wat mod.wat --wasm mod_stripped.wasm `
  --wasm-tools C:\tools\wasm-tools.exe
```

`strip_init.py` 只删组件层那一行，然后自己跑 `wasm-tools parse` 与 `wasm-tools validate`：
组件层没有恰好一条匹配时会直接拒绝（0 条说明 SDK 已经换了行为，2 条说明结构变了），
比手工删安全。

### 3. 打包

把 `mod.wasm`、`package.toml`、`exports.toml` 放进 `pkg/surrealism/`，然后：

```powershell
python -m pip install --proxy http://10.8.0.242:8838 -i https://pypi.org/simple zstandard
python extensions/probe/pack_surli.py
```

输出里的 `digest: sha256:…` 就是第 5 步 `DIGEST` 要填的值。

### 4. 起一个允许扩展的实例

解析门禁是**运行时**能力，不是编译特性：`--allow-experimental surrealism` 是隐藏 flag
（`--help` 不显示，`surrealdb/server/src/dbs/mod.rs:143`，等价 `SURREAL_CAPS_ALLOW_EXPERIMENTAL`）。
file bucket 另需服务端环境变量放行目录，否则 `DEFINE BUCKET … BACKEND "file://…"` 报
`File access denied`。

```powershell
$env:SURREAL_BUCKET_FOLDER_ALLOWLIST = "C:\Users\chenxu.tian\AppData\Local\Temp\surli-buckets"
.\surreal.exe start --allow-experimental surrealism `
  --bind 127.0.0.1:18012 --user root --pass root --log warn memory
```

`--allow-experimental` 只接受 `surrealism` 和 `kvexport` 两个值（枚举在
`surrealdb/rpc/src/capabilities/mod.rs`），没有 `files`；而且它是多值参数，写成
`--allow-experimental surrealism files` 会直接报 invalid target。

### 5. 定义并调用

```sql
DEFINE BUCKET modules BACKEND "file://C:/Users/chenxu.tian/AppData/Local/Temp/surli-buckets";
DEFINE EXTENSION ext::probe
  FROM f"modules:/ngac_ext_probe.surli"
  DIGEST "sha256:…"                     -- 第 3 步打印的值
  UNSIGNED                              -- 没有签名，开发自用
  CAPABILITIES { queries: true, write: true };

RETURN ext::probe::add(2, 3);                    -- 5
RETURN ext::probe::hello("ngac");                -- 'hello, ngac'
RETURN ext::probe::sql("DEFINE TYPE probe_x AS string;");   -- root 下真的建出来了
```

`CAPABILITIES` 里的 `queries` / `write` 是给扩展的宿主句柄授权的，不是给调用者的。想让 `sql()`
这类导出能写库，`write: true` 是必需的；但即便开了，RECORD 会话调用它做 DDL 仍旧是
`IAM error` —— 宿主句柄的能力上限不等于调用者的权限。

## 自动化校验

`scripts/verify_extension.py` 把第 4、5 步和「权限不升」的断言串起来，但它需要一个带着
`--allow-experimental surrealism` 与 `SURREAL_BUCKET_FOLDER_ALLOWLIST` 启动的实例，
和 CI 里那个跑主用例的服务不是同一类，所以**没有**接进 `ci.yml`。手工跑：

```powershell
python scripts/verify_extension.py --url http://127.0.0.1:18012 --bucket C:\Users\chenxu.tian\AppData\Local\Temp\surli-buckets
```

## 为什么不把这个样本当成运行时能力用

* 归档是**外置文件**。数据库要能读到它，就得给 bucket 开目录白名单；这等于把「能否建类型」
  这个能力的一部分挪到了文件系统上，跨环境部署时是最容易被绕过的一环。
* `exports.toml` 里的 `args` / `returns` 是编码后的 Kind 字节。改签名忘了重生成，报错发生在
  调用解码阶段，离改动点很远。
* 扩展能做的事，`DEFINE FUNCTION` + `AUTHENTICATE` 都能做，而且策略留在库里、可 diff、可回滚、
  能被 `CHANGEFEED` 记录。扩展多出来的只有「用 Rust 写热路径」这一条，本项目暂时不需要。

等哪天出现「判定逻辑复杂到 SurrealQL 写不动」的场景，再回来把这段链路当模板用 —— 至少它现在是
跑通过的，不是猜的。
