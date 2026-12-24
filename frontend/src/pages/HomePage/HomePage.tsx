import { useEffect, useRef, useState, type FormEvent, type ReactNode } from "react";
import {
  CheckCircle2,
  Database,
  FileText,
  KeyRound,
  LoaderCircle,
  LogIn,
  LogOut,
  Network,
  Plus,
  RefreshCw,
  Search,
  Server,
  ShieldCheck,
  Trash2,
  UserPlus,
  XCircle,
} from "lucide-react";
import type { Tokens } from "surrealdb";
import {
  accessTokenExpiry,
  getTokens,
  logout,
  restoreSession,
  signIn,
  signUp,
  subscribeTokens,
  surrealConfig,
} from "@/lib/surreal-auth";
import {
  ApiError,
  customApi,
  type GraphResponse,
  type MeResponse,
  type NgacDecision,
  type ResourceItem,
} from "@/lib/custom-api";

const inputClass =
  "w-full rounded-lg border border-slate-200 bg-white px-3 py-2 text-sm text-slate-900 outline-none transition placeholder:text-slate-400 focus:border-teal-500 focus:ring-2 focus:ring-teal-100";
const buttonClass =
  "inline-flex items-center justify-center gap-2 rounded-lg px-3.5 py-2 text-sm font-medium transition disabled:cursor-not-allowed disabled:opacity-50";

const demos = [
  { username: "alice", password: "Password#123", role: "Acme 成员 + 财务" },
  { username: "carol", password: "Password#123", role: "Acme 租户管理员" },
  { username: "superadmin", password: "SuperAdmin#123", role: "平台超管" },
];

function errorText(error: unknown) {
  if (error instanceof ApiError) {
    return `${error.message}${error.code ? `（${error.code}）` : ""}`;
  }
  return error instanceof Error ? error.message : String(error);
}

function JsonBlock({ value }: { value: unknown }) {
  return (
    <pre className="max-h-80 overflow-auto rounded-lg bg-slate-950 p-4 text-xs leading-5 text-slate-100">
      {JSON.stringify(value, null, 2) || "null"}
    </pre>
  );
}

function SectionTitle({
  icon,
  title,
  description,
}: {
  icon: ReactNode;
  title: string;
  description: string;
}) {
  return (
    <div className="mb-5 flex items-start gap-3">
      <div className="rounded-lg bg-teal-50 p-2 text-teal-700">{icon}</div>
      <div>
        <h2 className="font-semibold text-slate-950">{title}</h2>
        <p className="mt-1 text-sm text-slate-500">{description}</p>
      </div>
    </div>
  );
}

export default function HomePage() {
  const [tokens, setTokens] = useState<Tokens | null>(() => getTokens());
  const [me, setMe] = useState<MeResponse | null>(null);
  const [resources, setResources] = useState<ResourceItem[]>([]);
  const [decision, setDecision] = useState<NgacDecision | null>(null);
  const [explanation, setExplanation] = useState<Record<string, unknown> | null>(null);
  const [graph, setGraph] = useState<GraphResponse | null>(null);
  const [lastResponse, setLastResponse] = useState<{ label: string; value: unknown } | null>(null);
  const [authMode, setAuthMode] = useState<"signin" | "signup">("signin");
  const [username, setUsername] = useState("alice");
  const [password, setPassword] = useState("Password#123");
  const [displayName, setDisplayName] = useState("");
  const [confirmPassword, setConfirmPassword] = useState("");
  const [authBusy, setAuthBusy] = useState(false);
  const [busyAction, setBusyAction] = useState("");
  const [booting, setBooting] = useState(Boolean(getTokens()));
  const [error, setError] = useState("");
  const [notice, setNotice] = useState("");
  const [resourceKind, setResourceKind] = useState("");
  const [newTitle, setNewTitle] = useState("");
  const [newContent, setNewContent] = useState("");
  const [newOa, setNewOa] = useState("node:oa_acme_docs");
  const [checkObject, setCheckObject] = useState("node:obj_acme_handbook");
  const [checkOp, setCheckOp] = useState("read");
  const [checkUser, setCheckUser] = useState("");
  const [graphTenant, setGraphTenant] = useState("acme");
  const bootstrapped = useRef(false);

  useEffect(() => {
    const unsubscribe = subscribeTokens((nextTokens) => {
      setTokens(nextTokens);
      if (!nextTokens) {
        setMe(null);
        setResources([]);
        setDecision(null);
        setExplanation(null);
        setGraph(null);
      }
    });
    return unsubscribe;
  }, []);

  useEffect(() => {
    if (bootstrapped.current) return;
    bootstrapped.current = true;
    let active = true;

    async function bootstrap() {
      if (!getTokens()) {
        setBooting(false);
        return;
      }
      try {
        const restored = await restoreSession();
        if (restored) {
          const [meResult, resourceResult] = await Promise.all([
            customApi.me(),
            customApi.resources(),
          ]);
          if (!active) return;
          setMe(meResult);
          setResources(resourceResult.resources);
          setGraphTenant(meResult.context.tenant_slug ?? "");
          setLastResponse({ label: "GET /auth/me", value: meResult });
          setNotice("已通过原生 refresh token 恢复会话");
        }
      } catch (restoreError) {
        if (active) setError(`会话恢复失败，请重新登录：${errorText(restoreError)}`);
      } finally {
        if (active) setBooting(false);
      }
    }

    void bootstrap();
    return () => {
      active = false;
    };
  }, []);

  async function runApi<T>(label: string, operation: () => Promise<T>) {
    setBusyAction(label);
    setError("");
    try {
      const result = await operation();
      setLastResponse({ label, value: result });
      return result;
    } catch (apiError) {
      setError(errorText(apiError));
      setLastResponse({
        label,
        value: apiError instanceof ApiError ? apiError.payload ?? apiError.message : String(apiError),
      });
      throw apiError;
    } finally {
      setBusyAction("");
    }
  }

  async function loadIdentityAndResources() {
    const meResult = await runApi("GET /auth/me", customApi.me);
    setMe(meResult);
    setGraphTenant(meResult.context.tenant_slug ?? "");
    const resourceResult = await runApi("GET /resources", () => customApi.resources(resourceKind));
    setResources(resourceResult.resources);
  }

  async function handleAuth(event: FormEvent) {
    event.preventDefault();
    setError("");
    setNotice("");
    if (authMode === "signup" && password !== confirmPassword) {
      setError("两次输入的密码不一致");
      return;
    }
    if (authMode === "signup" && password.length < 8) {
      setError("注册密码至少需要 8 个字符");
      return;
    }

    setAuthBusy(true);
    try {
      if (authMode === "signin") {
        await signIn(username.trim(), password);
        setNotice("原生 SIGNIN 成功，SDK 将自动续期");
      } else {
        await signUp(displayName.trim(), username.trim(), password);
        setNotice("原生 SIGNUP 成功，已开通为 Acme 样例成员");
      }
      await loadIdentityAndResources();
      setConfirmPassword("");
    } catch (authError) {
      setError(errorText(authError));
    } finally {
      setAuthBusy(false);
    }
  }

  async function handleLogout() {
    setAuthBusy(true);
    setError("");
    const result = await logout();
    setMe(null);
    setResources([]);
    setLastResponse(null);
    setNotice(
      result.warning
        ? `当前连接已登出；refresh 撤销失败：${result.warning}`
        : "已封装完成 refresh revoke + 当前连接 invalidate",
    );
    setAuthBusy(false);
  }

  async function handleCreateResource(event: FormEvent) {
    event.preventDefault();
    try {
      await runApi("POST /resources", () =>
        customApi.createResource({
          title: newTitle,
          content: newContent,
          kind: "document",
          oa: newOa,
          tenant: me?.context.tenant_slug ?? undefined,
        }),
      );
      setNewTitle("");
      setNewContent("");
      const result = await runApi("GET /resources", () => customApi.resources(resourceKind));
      setResources(result.resources);
      setNotice("资源已通过 Custom API 创建");
    } catch {
      // runApi has already rendered the error and response payload.
    }
  }

  async function handleDeleteResource(id: string) {
    try {
      await runApi(`DELETE /resources/${id}`, () => customApi.deleteResource(id));
      const result = await runApi("GET /resources", () => customApi.resources(resourceKind));
      setResources(result.resources);
      setNotice("资源已删除");
    } catch {
      // A denied delete is intentional in the NGAC demo.
    }
  }

  async function handleCheck() {
    try {
      const result = await runApi("POST /ngac/check", () =>
        customApi.check({
          object: checkObject,
          op: checkOp,
          ...(checkUser.trim() ? { user: checkUser.trim() } : {}),
        }),
      );
      setDecision(result);
      setExplanation(null);
    } catch {
      setDecision(null);
    }
  }

  async function handleExplain() {
    try {
      const result = await runApi("POST /ngac/explain", () =>
        customApi.explain({
          object: checkObject,
          op: checkOp,
          ...(checkUser.trim() ? { user: checkUser.trim() } : {}),
        }),
      );
      setExplanation(result);
    } catch {
      setExplanation(null);
    }
  }

  async function handleGraph() {
    try {
      const result = await runApi("GET /ngac/graph", () => customApi.graph(graphTenant.trim()));
      setGraph(result);
    } catch {
      setGraph(null);
    }
  }

  const expiry = accessTokenExpiry(tokens?.access);
  const graphCounts = graph?.counts as
    | { nodes?: number; assign?: number; assoc?: number; prohibit?: number }
    | undefined;

  return (
    <div className="min-h-screen bg-slate-50 text-slate-800">
      <header className="border-b border-slate-200 bg-white">
        <div className="mx-auto flex max-w-7xl flex-col gap-4 px-5 py-5 sm:px-8 lg:flex-row lg:items-center lg:justify-between">
          <div className="flex items-center gap-3">
            <div className="rounded-xl bg-slate-900 p-2.5 text-teal-300">
              <Database size={24} />
            </div>
            <div>
              <div className="flex flex-wrap items-center gap-2">
                <h1 className="text-xl font-bold tracking-tight text-slate-950">SurrealDB NGAC Console</h1>
                <span className="rounded-full bg-teal-50 px-2.5 py-1 text-xs font-medium text-teal-700">4.0 native auth</span>
              </div>
              <p className="mt-1 text-sm text-slate-500">JS SDK 只负责认证，业务数据全部经过 Custom API</p>
            </div>
          </div>
          <div className="flex flex-wrap items-center gap-2 text-xs text-slate-500">
            <span className="inline-flex items-center gap-1.5 rounded-full border border-slate-200 px-3 py-1.5">
              <Server size={14} /> {surrealConfig.httpOrigin}
            </span>
            <span className="rounded-full border border-slate-200 px-3 py-1.5">
              {surrealConfig.namespace}/{surrealConfig.database} · {surrealConfig.access}
            </span>
          </div>
        </div>
      </header>

      <main className="mx-auto max-w-7xl space-y-6 px-5 py-6 sm:px-8">
        {error && (
          <div className="flex items-start gap-2 rounded-xl border border-red-200 bg-red-50 px-4 py-3 text-sm text-red-700">
            <XCircle className="mt-0.5 shrink-0" size={17} /> <span>{error}</span>
          </div>
        )}
        {notice && (
          <div className="flex items-start gap-2 rounded-xl border border-teal-200 bg-teal-50 px-4 py-3 text-sm text-teal-800">
            <CheckCircle2 className="mt-0.5 shrink-0" size={17} /> <span>{notice}</span>
          </div>
        )}

        {!tokens ? (
          <div className="grid gap-6 lg:grid-cols-[0.9fr_1.1fr]">
            <section className="rounded-2xl border border-slate-200 bg-white p-6 shadow-sm">
              <SectionTitle
                icon={<KeyRound size={20} />}
                title="原生账号认证"
                description="SIGNUP / SIGNIN 返回 access + refresh，密码不会写入前端存储"
              />
              <div className="mb-5 grid grid-cols-2 rounded-lg bg-slate-100 p-1">
                {(["signin", "signup"] as const).map((mode) => (
                  <button
                    key={mode}
                    type="button"
                    onClick={() => {
                      setAuthMode(mode);
                      setError("");
                    }}
                    className={`rounded-md px-3 py-2 text-sm font-medium transition ${
                      authMode === mode ? "bg-white text-slate-950 shadow-sm" : "text-slate-500 hover:text-slate-800"
                    }`}
                  >
                    {mode === "signin" ? "登录" : "注册样例账号"}
                  </button>
                ))}
              </div>

              <form className="space-y-4" onSubmit={handleAuth}>
                {authMode === "signup" && (
                  <label className="block text-sm font-medium text-slate-700">
                    显示名称
                    <input
                      className={`${inputClass} mt-1.5`}
                      value={displayName}
                      onChange={(event) => setDisplayName(event.target.value)}
                      placeholder="例如：演示成员"
                    />
                  </label>
                )}
                <label className="block text-sm font-medium text-slate-700">
                  用户名
                  <input
                    className={`${inputClass} mt-1.5`}
                    value={username}
                    onChange={(event) => setUsername(event.target.value)}
                    autoComplete="username"
                    required
                  />
                </label>
                <label className="block text-sm font-medium text-slate-700">
                  密码
                  <input
                    type="password"
                    className={`${inputClass} mt-1.5`}
                    value={password}
                    onChange={(event) => setPassword(event.target.value)}
                    autoComplete={authMode === "signin" ? "current-password" : "new-password"}
                    required
                  />
                </label>
                {authMode === "signup" && (
                  <label className="block text-sm font-medium text-slate-700">
                    确认密码
                    <input
                      type="password"
                      className={`${inputClass} mt-1.5`}
                      value={confirmPassword}
                      onChange={(event) => setConfirmPassword(event.target.value)}
                      autoComplete="new-password"
                      required
                    />
                  </label>
                )}
                <button
                  type="submit"
                  disabled={authBusy}
                  className={`${buttonClass} w-full bg-slate-900 py-2.5 text-white hover:bg-slate-700`}
                >
                  {authBusy ? <LoaderCircle className="animate-spin" size={17} /> : authMode === "signin" ? <LogIn size={17} /> : <UserPlus size={17} />}
                  {authMode === "signin" ? "通过 SDK 登录" : "通过 SDK 注册并登录"}
                </button>
              </form>

              <div className="mt-6 border-t border-slate-100 pt-5">
                <p className="mb-3 text-xs font-medium uppercase tracking-wide text-slate-400">填入演示账号</p>
                <div className="space-y-2">
                  {demos.map((demo) => (
                    <button
                      key={demo.username}
                      type="button"
                      onClick={() => {
                        setAuthMode("signin");
                        setUsername(demo.username);
                        setPassword(demo.password);
                      }}
                      className="flex w-full items-center justify-between rounded-lg border border-slate-200 px-3 py-2 text-left text-sm hover:border-teal-300 hover:bg-teal-50"
                    >
                      <span className="font-mono font-medium text-slate-800">{demo.username}</span>
                      <span className="text-xs text-slate-500">{demo.role}</span>
                    </button>
                  ))}
                </div>
              </div>
            </section>

            <section className="rounded-2xl border border-slate-200 bg-slate-900 p-6 text-white shadow-sm">
              <div className="mb-6 inline-flex rounded-lg bg-white/10 p-2 text-teal-300"><ShieldCheck size={22} /></div>
              <h2 className="text-2xl font-bold tracking-tight">认证与业务边界清晰分离</h2>
              <p className="mt-3 max-w-xl text-sm leading-6 text-slate-300">
                浏览器只通过 WebSocket RPC 完成原生认证。用户信息、资源 CRUD、NGAC 检查、阻塞点解释和全图审计，均使用 HTTP Bearer JWT 调用现有 DEFINE API。
              </p>
              <div className="mt-7 space-y-4">
                {[
                  ["01", "SDK signup / signin", "原生 record access + WITH REFRESH，自动轮换 token"],
                  ["02", "Authorization: Bearer", "SurrealDB 先验证 JWT，middleware 再从 $auth 构造 NGAC 上下文"],
                  ["03", "封装 logout", "内部依次执行 refresh revoke 与当前连接 invalidate，页面不接触审计细节"],
                  ["04", "Custom API only", "没有前端 SQL、没有直接表权限、没有额外业务后端"],
                ].map(([number, title, text]) => (
                  <div key={number} className="flex gap-4 rounded-xl border border-white/10 bg-white/5 p-4">
                    <span className="font-mono text-sm text-teal-300">{number}</span>
                    <div>
                      <h3 className="text-sm font-semibold">{title}</h3>
                      <p className="mt-1 text-xs leading-5 text-slate-400">{text}</p>
                    </div>
                  </div>
                ))}
              </div>
            </section>
          </div>
        ) : booting || !me ? (
          <section className="flex min-h-80 flex-col items-center justify-center gap-4 rounded-2xl border border-slate-200 bg-white p-8 text-center">
            <LoaderCircle className="animate-spin text-teal-600" size={30} />
            <div>
              <h2 className="font-semibold text-slate-950">正在恢复原生会话</h2>
              <p className="mt-1 text-sm text-slate-500">刷新 token 并调用 GET /auth/me</p>
            </div>
            <button type="button" onClick={handleLogout} className={`${buttonClass} border border-slate-200 bg-white hover:bg-slate-50`}>
              <LogOut size={16} /> 取消并登出
            </button>
          </section>
        ) : (
          <>
            <section className="flex flex-col gap-4 rounded-2xl border border-slate-200 bg-white p-5 shadow-sm lg:flex-row lg:items-center lg:justify-between">
              <div className="flex items-center gap-4">
                <div className="flex h-11 w-11 items-center justify-center rounded-full bg-teal-100 text-lg font-bold text-teal-800">
                  {me.user.name.slice(0, 1).toUpperCase()}
                </div>
                <div>
                  <div className="flex flex-wrap items-center gap-2">
                    <h2 className="font-semibold text-slate-950">{me.user.name}</h2>
                    <span className="rounded-full bg-slate-100 px-2 py-0.5 font-mono text-xs text-slate-600">{me.user.username}</span>
                    {me.context.platform_admin && <span className="rounded-full bg-amber-50 px-2 py-0.5 text-xs font-medium text-amber-700">平台超管</span>}
                  </div>
                  <p className="mt-1 text-xs text-slate-500">
                    {me.context.tenant_name ?? "集团/平台作用域"} · {me.context.user_node} · {me.context.auth_mode}
                  </p>
                </div>
              </div>
              <div className="flex flex-wrap items-center gap-3">
                <div className="text-xs text-slate-500">
                  <div>access 到期：{expiry?.toLocaleString() ?? "未知"}</div>
                  <div className="mt-1">refresh：SDK 自动续期并轮换</div>
                </div>
                <button
                  type="button"
                  onClick={() => void loadIdentityAndResources().catch(() => undefined)}
                  disabled={Boolean(busyAction)}
                  className={`${buttonClass} border border-slate-200 bg-white hover:bg-slate-50`}
                >
                  <RefreshCw size={16} /> 刷新数据
                </button>
                <button
                  type="button"
                  onClick={() => void handleLogout()}
                  disabled={authBusy}
                  className={`${buttonClass} bg-slate-900 text-white hover:bg-slate-700`}
                >
                  {authBusy ? <LoaderCircle className="animate-spin" size={16} /> : <LogOut size={16} />} 登出
                </button>
              </div>
            </section>

            <div className="grid gap-6 xl:grid-cols-2">
              <section className="rounded-2xl border border-slate-200 bg-white p-6 shadow-sm">
                <SectionTitle
                  icon={<FileText size={20} />}
                  title="资源中心"
                  description="GET /resources · POST /resources · DELETE /resources/:id"
                />
                <div className="mb-4 flex gap-2">
                  <select className={inputClass} value={resourceKind} onChange={(event) => setResourceKind(event.target.value)}>
                    <option value="">全部资源</option>
                    <option value="document">document</option>
                    <option value="project">project</option>
                  </select>
                  <button
                    type="button"
                    onClick={() => void runApi("GET /resources", () => customApi.resources(resourceKind)).then((result) => setResources(result.resources)).catch(() => undefined)}
                    className={`${buttonClass} shrink-0 border border-slate-200 bg-white hover:bg-slate-50`}
                  >
                    <Search size={16} /> 查询
                  </button>
                </div>

                <div className="mb-6 max-h-64 space-y-2 overflow-auto">
                  {resources.length === 0 ? (
                    <div className="rounded-lg border border-dashed border-slate-200 p-5 text-center text-sm text-slate-400">当前作用域没有可见资源</div>
                  ) : (
                    resources.map((resource) => (
                      <div key={resource.id} className="flex items-center gap-3 rounded-lg border border-slate-100 bg-slate-50 px-3 py-2.5">
                        <div className="min-w-0 flex-1">
                          <div className="truncate text-sm font-medium text-slate-900">{resource.title}</div>
                          <div className="mt-0.5 truncate font-mono text-[11px] text-slate-500">{resource.id} · {resource.node}</div>
                        </div>
                        <span className="rounded bg-white px-2 py-1 text-[11px] text-slate-500">{resource.kind}</span>
                        <button
                          type="button"
                          title="删除资源（NGAC 可能拒绝）"
                          onClick={() => void handleDeleteResource(resource.id)}
                          className="rounded-md p-1.5 text-slate-400 hover:bg-red-50 hover:text-red-600"
                        >
                          <Trash2 size={15} />
                        </button>
                      </div>
                    ))
                  )}
                </div>

                <form className="space-y-3 border-t border-slate-100 pt-5" onSubmit={handleCreateResource}>
                  <h3 className="text-sm font-semibold text-slate-800">新建 document</h3>
                  <input className={inputClass} value={newTitle} onChange={(event) => setNewTitle(event.target.value)} placeholder="资源标题" required />
                  <textarea className={`${inputClass} min-h-20 resize-y`} value={newContent} onChange={(event) => setNewContent(event.target.value)} placeholder="内容（可选）" />
                  <input className={`${inputClass} font-mono text-xs`} value={newOa} onChange={(event) => setNewOa(event.target.value)} aria-label="治理 OA 节点" required />
                  <button type="submit" disabled={Boolean(busyAction)} className={`${buttonClass} bg-teal-700 text-white hover:bg-teal-800`}>
                    <Plus size={16} /> 通过 Custom API 创建
                  </button>
                </form>
              </section>

              <section className="rounded-2xl border border-slate-200 bg-white p-6 shadow-sm">
                <SectionTitle
                  icon={<ShieldCheck size={20} />}
                  title="NGAC 权限诊断"
                  description="POST /ngac/check · POST /ngac/explain（审计解释需要管理权限）"
                />
                <div className="space-y-3">
                  <label className="block text-xs font-medium text-slate-500">
                    对象节点
                    <input className={`${inputClass} mt-1.5 font-mono text-xs`} value={checkObject} onChange={(event) => setCheckObject(event.target.value)} />
                  </label>
                  <div className="grid grid-cols-2 gap-3">
                    <label className="block text-xs font-medium text-slate-500">
                      操作
                      <select className={`${inputClass} mt-1.5`} value={checkOp} onChange={(event) => setCheckOp(event.target.value)}>
                        <option value="read">read</option>
                        <option value="write">write</option>
                        <option value="delete">delete</option>
                        <option value="manage">manage</option>
                      </select>
                    </label>
                    <label className="block text-xs font-medium text-slate-500">
                      用户（留空为当前用户）
                      <input className={`${inputClass} mt-1.5`} value={checkUser} onChange={(event) => setCheckUser(event.target.value)} placeholder="alice / node:u_alice" />
                    </label>
                  </div>
                  <div className="flex flex-wrap gap-2">
                    {[
                      ["允许示例", "node:obj_acme_handbook", "read"],
                      ["无关联示例", "node:obj_acme_handbook", "delete"],
                      ["阻塞点示例", "node:obj_acme_restricted", "read"],
                    ].map(([label, object, op]) => (
                      <button
                        key={label}
                        type="button"
                        onClick={() => {
                          setCheckObject(object);
                          setCheckOp(op);
                        }}
                        className="rounded-full bg-slate-100 px-3 py-1.5 text-xs text-slate-600 hover:bg-teal-50 hover:text-teal-700"
                      >
                        {label}
                      </button>
                    ))}
                  </div>
                  <div className="flex gap-2 pt-1">
                    <button type="button" onClick={() => void handleCheck()} disabled={Boolean(busyAction)} className={`${buttonClass} bg-slate-900 text-white hover:bg-slate-700`}>
                      <Search size={16} /> 检查权限
                    </button>
                    <button type="button" onClick={() => void handleExplain()} disabled={Boolean(busyAction)} className={`${buttonClass} border border-slate-200 bg-white hover:bg-slate-50`}>
                      <ShieldCheck size={16} /> 审计解释
                    </button>
                  </div>
                </div>

                {decision && (
                  <div className={`mt-5 rounded-xl border p-4 ${decision.allowed ? "border-teal-200 bg-teal-50" : "border-red-200 bg-red-50"}`}>
                    <div className="flex items-center gap-2">
                      {decision.allowed ? <CheckCircle2 className="text-teal-700" size={20} /> : <XCircle className="text-red-600" size={20} />}
                      <span className={`font-semibold ${decision.allowed ? "text-teal-800" : "text-red-700"}`}>
                        {decision.allowed ? "允许" : "拒绝"} · {decision.reason}
                      </span>
                    </div>
                    <p className="mt-2 font-mono text-xs text-slate-600">{decision.user} → {decision.op} → {decision.object}</p>
                  </div>
                )}
                {explanation && (
                  <div className="mt-4">
                    <h3 className="mb-2 text-xs font-semibold uppercase tracking-wide text-slate-500">阻塞点与路径解释</h3>
                    <JsonBlock value={explanation} />
                  </div>
                )}
              </section>
            </div>

            <div className="grid gap-6 lg:grid-cols-[0.85fr_1.15fr]">
              <section className="rounded-2xl border border-slate-200 bg-white p-6 shadow-sm">
                <SectionTitle
                  icon={<Network size={20} />}
                  title="NGAC 全图审计"
                  description="GET /ngac/graph；平台超管可留空租户查看全图"
                />
                <div className="flex gap-2">
                  <input className={inputClass} value={graphTenant} onChange={(event) => setGraphTenant(event.target.value)} placeholder="acme（留空需平台权限）" />
                  <button type="button" onClick={() => void handleGraph()} disabled={Boolean(busyAction)} className={`${buttonClass} shrink-0 bg-slate-900 text-white hover:bg-slate-700`}>
                    查询图
                  </button>
                </div>
                {graph && graphCounts && (
                  <div className="mt-5 grid grid-cols-4 gap-2 text-center">
                    {[
                      ["节点", graphCounts.nodes],
                      ["ASSIGN", graphCounts.assign],
                      ["ASSOC", graphCounts.assoc],
                      ["禁止", graphCounts.prohibit],
                    ].map(([label, value]) => (
                      <div key={label} className="rounded-lg bg-slate-50 p-3">
                        <div className="text-xl font-bold text-slate-900">{value ?? 0}</div>
                        <div className="mt-1 text-[11px] text-slate-500">{label}</div>
                      </div>
                    ))}
                  </div>
                )}
                <p className="mt-5 text-xs leading-5 text-slate-500">完整节点和边数据保留在右侧响应面板。普通成员只能读取自己被授权的图作用域，管理接口不会绕过 NGAC。</p>
              </section>

              <section className="rounded-2xl border border-slate-200 bg-white p-6 shadow-sm">
                <div className="mb-4 flex items-center justify-between">
                  <div>
                    <h2 className="font-semibold text-slate-950">最近一次 Custom API 响应</h2>
                    <p className="mt-1 font-mono text-xs text-teal-700">{lastResponse?.label ?? "尚未调用"}</p>
                  </div>
                  {busyAction && <LoaderCircle className="animate-spin text-teal-600" size={19} />}
                </div>
                {lastResponse ? <JsonBlock value={lastResponse.value} /> : <div className="rounded-lg border border-dashed border-slate-200 p-8 text-center text-sm text-slate-400">操作上方任意业务功能查看响应</div>}
              </section>
            </div>
          </>
        )}

        <footer className="rounded-xl border border-amber-200 bg-amber-50 px-4 py-3 text-xs leading-5 text-amber-800">
          <strong>登出边界：</strong>revoke 撤销 refresh grant，invalidate 立即清理当前 SDK 连接；已签发的原生 access JWT 默认仍是自包含凭证，直到自身过期。若要求所有连接上的 access token 也即时全局失效，需要另行启用 AUTHENTICATE + jti 状态校验。本样例不会把 revoke 或审计写操作暴露成独立业务接口。
        </footer>
      </main>
    </div>
  );
}
