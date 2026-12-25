import { useCallback, useEffect, useState, type FormEvent } from "react";
import { LoaderCircle, Plus, RefreshCw, Route, Rows3, Columns3, XCircle } from "lucide-react";
import {
  ApiError,
  customApi,
  type FieldPolicyRow,
  type RoutePolicyRow,
  type RowScopeRow,
} from "@/lib/custom-api";
import { useRoutePolicy } from "@/lib/route-policy";

const inputClass =
  "rounded-lg border border-slate-200 bg-white px-2.5 py-1.5 text-sm text-slate-900 outline-none transition focus:border-teal-500 focus:ring-2 focus:ring-teal-100";
const buttonClass =
  "inline-flex items-center justify-center gap-2 rounded-lg px-3 py-1.5 text-sm font-medium transition disabled:cursor-not-allowed disabled:opacity-50";

const MODES = ["authenticated", "platform", "tenant_admin", "group_admin", "ngac", "never"];
const OPS = ["read", "write", "delete", "manage"];
const ROLES = ["public", "platform", "tenant_admin", "group_admin"];
const STRATEGIES = ["ngac", "tenant", "all", "none"];

function errorText(error: unknown) {
  if (error instanceof ApiError) {
    return `${error.message}${error.code ? `（${error.code}）` : ""}`;
  }
  return error instanceof Error ? error.message : String(error);
}

function Panel({
  icon,
  title,
  description,
  children,
}: {
  icon: React.ReactNode;
  title: string;
  description: string;
  children: React.ReactNode;
}) {
  return (
    <section className="rounded-2xl border border-slate-200 bg-white p-6 shadow-sm">
      <div className="mb-5 flex items-start gap-3">
        <div className="rounded-lg bg-teal-50 p-2 text-teal-700">{icon}</div>
        <div>
          <h2 className="font-semibold text-slate-950">{title}</h2>
          <p className="mt-1 text-sm text-slate-500">{description}</p>
        </div>
      </div>
      {children}
    </section>
  );
}

export default function PolicyPage() {
  const { manifest, reload: reloadManifest } = useRoutePolicy();
  const [routes, setRoutes] = useState<RoutePolicyRow[]>([]);
  const [scopes, setScopes] = useState<RowScopeRow[]>([]);
  const [fields, setFields] = useState<FieldPolicyRow[]>([]);
  const [loading, setLoading] = useState(true);
  const [busy, setBusy] = useState("");
  const [error, setError] = useState("");
  const [draft, setDraft] = useState({
    table_name: "resource",
    field: "owner",
    read_role: "tenant_admin",
    read_action: "mask",
    write_role: "none",
    mask: "***",
  });

  const load = useCallback(async () => {
    setLoading(true);
    setError("");
    try {
      const [routeResult, scopeResult, fieldResult] = await Promise.all([
        customApi.routePolicies(),
        customApi.rowScopes(),
        customApi.fieldPolicies(),
      ]);
      setRoutes(routeResult.policies);
      setScopes(scopeResult.scopes);
      setFields(fieldResult.policies);
    } catch (loadError) {
      setError(errorText(loadError));
    } finally {
      setLoading(false);
    }
  }, []);

  useEffect(() => {
    const timer = setTimeout(() => void load(), 0);
    return () => clearTimeout(timer);
  }, [load]);

  async function mutate(label: string, action: () => Promise<unknown>) {
    setBusy(label);
    setError("");
    try {
      await action();
      await load();
      // A route change also changes the caller's own manifest and the nav bar.
      await reloadManifest();
    } catch (mutationError) {
      setError(errorText(mutationError));
    } finally {
      setBusy("");
    }
  }

  async function handleAddField(event: FormEvent) {
    event.preventDefault();
    await mutate("add-field", () => customApi.upsertFieldPolicy(draft));
  }

  return (
    <div className="space-y-6">
      <section className="rounded-2xl border border-slate-200 bg-white p-6 shadow-sm">
        <div className="flex flex-wrap items-start justify-between gap-3">
          <div>
            <h1 className="text-xl font-bold tracking-tight text-slate-950">策略配置 · 数据库内裁决</h1>
            <p className="mt-1 max-w-3xl text-sm leading-6 text-slate-500">
              这里的每一行都是表数据，不是代码：改一次 <span className="font-mono text-xs">route_policy</span> 就
              决定了某个 URL 是否可达，改 <span className="font-mono text-xs">row_scope</span> 决定行范围，
              改 <span className="font-mono text-xs">field_policy</span> 决定列掩码与可写性。校验发生在
              Custom API 的 <span className="font-mono text-xs">PERMISSIONS WHERE</span> 钩子与服务函数里，
              前端只是展示结果。
            </p>
          </div>
          <button
            type="button"
            onClick={() => void load()}
            disabled={loading}
            className={`${buttonClass} border border-slate-200 bg-white hover:bg-slate-50`}
          >
            <RefreshCw size={15} /> 刷新
          </button>
        </div>

        {error && (
          <div className="mt-4 flex items-start gap-2 rounded-xl border border-red-200 bg-red-50 px-4 py-3 text-sm text-red-700">
            <XCircle className="mt-0.5 shrink-0" size={16} /> <span>{error}</span>
          </div>
        )}

        <div className="mt-4 flex flex-wrap gap-2">
          {manifest.api.length === 0 ? (
            <span className="text-xs text-slate-400">当前账号没有可用的管理接口</span>
          ) : (
            manifest.api.map((key) => (
              <span key={key} className="rounded-full bg-slate-100 px-2.5 py-1 font-mono text-[11px] text-slate-600">
                {key}
              </span>
            ))
          )}
        </div>
      </section>

      <Panel
        icon={<Route size={18} />}
        title="路由策略 route_policy"
        description="api:* 控制 Custom API 端点，ui:* 控制前端页面；mode=ngac 时按图判定"
      >
        {loading ? (
          <LoaderCircle className="animate-spin text-teal-600" size={18} />
        ) : (
          <div className="overflow-x-auto">
            <table className="w-full min-w-[860px] text-left text-sm">
              <thead className="text-xs uppercase tracking-wide text-slate-400">
                <tr>
                  <th className="pb-2">key</th>
                  <th className="pb-2">mode</th>
                  <th className="pb-2">ngac 对象 / 操作</th>
                  <th className="pb-2 text-right">启用</th>
                </tr>
              </thead>
              <tbody className="divide-y divide-slate-100">
                {routes.map((row) => (
                  <tr key={row.id}>
                    <td className="py-2.5 pr-4">
                      <div className="font-mono text-xs text-slate-800">{row.key}</div>
                      <div className="text-[11px] text-slate-400">{row.label || row.kind}</div>
                    </td>
                    <td className="py-2.5 pr-4">
                      <select
                        className={inputClass}
                        value={row.mode}
                        disabled={Boolean(busy)}
                        onChange={(event) =>
                          void mutate(row.key, () =>
                            customApi.upsertRoutePolicy({
                              key: row.key,
                              kind: row.kind,
                              mode: event.target.value,
                              node: event.target.value === "ngac" ? row.node ?? "" : undefined,
                              op: event.target.value === "ngac" ? row.op ?? "read" : undefined,
                            }),
                          )
                        }
                      >
                        {MODES.map((mode) => (
                          <option key={mode} value={mode}>
                            {mode}
                          </option>
                        ))}
                      </select>
                    </td>
                    <td className="py-2.5 pr-4">
                      {row.mode === "ngac" ? (
                        <div className="flex gap-2">
                          <input
                            className={`${inputClass} w-56 font-mono text-xs`}
                            defaultValue={row.node ?? ""}
                            aria-label="NGAC 对象节点"
                            onBlur={(event) => {
                              if (event.target.value === (row.node ?? "")) return;
                              void mutate(row.key, () =>
                                customApi.upsertRoutePolicy({
                                  key: row.key,
                                  kind: row.kind,
                                  mode: "ngac",
                                  node: event.target.value,
                                  op: row.op ?? "read",
                                }),
                              );
                            }}
                          />
                          <select
                            className={inputClass}
                            value={row.op ?? "read"}
                            onChange={(event) =>
                              void mutate(row.key, () =>
                                customApi.upsertRoutePolicy({
                                  key: row.key,
                                  kind: row.kind,
                                  mode: "ngac",
                                  node: row.node ?? "",
                                  op: event.target.value,
                                }),
                              )
                            }
                          >
                            {OPS.map((op) => (
                              <option key={op} value={op}>
                                {op}
                              </option>
                            ))}
                          </select>
                        </div>
                      ) : (
                        <span className="text-xs text-slate-400">—</span>
                      )}
                    </td>
                    <td className="py-2.5 text-right">
                      <input
                        type="checkbox"
                        className="h-4 w-4 accent-teal-600"
                        checked={row.enabled}
                        disabled={Boolean(busy)}
                        onChange={(event) =>
                          void mutate(row.key, () =>
                            customApi.upsertRoutePolicy({
                              key: row.key,
                              kind: row.kind,
                              mode: row.mode,
                              node: row.mode === "ngac" ? row.node ?? "" : undefined,
                              op: row.mode === "ngac" ? row.op ?? "read" : undefined,
                              enabled: event.target.checked,
                            }),
                          )
                        }
                      />
                    </td>
                  </tr>
                ))}
              </tbody>
            </table>
          </div>
        )}
      </Panel>

      <Panel
        icon={<Rows3 size={18} />}
        title="行范围 row_scope"
        description="ngac: 逐行过图; tenant: 同租户; all: 全部可见; none: 全部不可见"
      >
        <div className="space-y-2">
          {scopes.map((row) => (
            <div key={row.id} className="flex flex-wrap items-center gap-3 rounded-lg border border-slate-100 bg-slate-50 px-3 py-2">
              <span className="w-40 font-mono text-xs text-slate-800">{row.table_name}</span>
              <select
                className={inputClass}
                value={row.strategy}
                disabled={Boolean(busy)}
                onChange={(event) =>
                  void mutate(row.table_name, () =>
                    customApi.upsertRowScope({ table_name: row.table_name, strategy: event.target.value }),
                  )
                }
              >
                {STRATEGIES.map((strategy) => (
                  <option key={strategy} value={strategy}>
                    {strategy}
                  </option>
                ))}
              </select>
              <label className="ml-auto flex items-center gap-2 text-xs text-slate-500">
                启用
                <input
                  type="checkbox"
                  className="h-4 w-4 accent-teal-600"
                  checked={row.enabled}
                  disabled={Boolean(busy)}
                  onChange={(event) =>
                    void mutate(row.table_name, () =>
                      customApi.upsertRowScope({
                        table_name: row.table_name,
                        strategy: row.strategy,
                        enabled: event.target.checked,
                      }),
                    )
                  }
                />
              </label>
            </div>
          ))}
          {scopes.length === 0 && !loading && (
            <p className="text-sm text-slate-400">还没有行范围策略，服务函数按 NGAC 默认可读判定。</p>
          )}
        </div>
      </Panel>

      <Panel
        icon={<Columns3 size={18} />}
        title="字段策略 field_policy"
        description="读角色不足时掩码或隐藏；写角色不足时返回 403 field_forbidden"
      >
        <div className="space-y-2">
          {fields.map((row) => (
            <div
              key={row.id}
              className="flex flex-wrap items-center gap-2 rounded-lg border border-slate-100 bg-slate-50 px-3 py-2"
            >
              <span className="w-52 font-mono text-xs text-slate-800">
                {row.table_name}.{row.field}
              </span>
              <select
                className={inputClass}
                value={row.read_role}
                disabled={Boolean(busy)}
                onChange={(event) =>
                  void mutate(row.id, () =>
                    customApi.upsertFieldPolicy({
                      table_name: row.table_name,
                      field: row.field,
                      read_role: event.target.value,
                    }),
                  )
                }
              >
                {ROLES.map((role) => (
                  <option key={role} value={role}>
                    read: {role}
                  </option>
                ))}
              </select>
              <select
                className={inputClass}
                value={row.read_action}
                disabled={Boolean(busy)}
                onChange={(event) =>
                  void mutate(row.id, () =>
                    customApi.upsertFieldPolicy({
                      table_name: row.table_name,
                      field: row.field,
                      read_action: event.target.value,
                    }),
                  )
                }
              >
                <option value="mask">mask</option>
                <option value="hide">hide</option>
              </select>
              <select
                className={inputClass}
                value={row.write_role}
                disabled={Boolean(busy)}
                onChange={(event) =>
                  void mutate(row.id, () =>
                    customApi.upsertFieldPolicy({
                      table_name: row.table_name,
                      field: row.field,
                      write_role: event.target.value,
                    }),
                  )
                }
              >
                {[...ROLES, "none"].map((role) => (
                  <option key={role} value={role}>
                    write: {role}
                  </option>
                ))}
              </select>
              <input
                className={`${inputClass} w-32 font-mono text-xs`}
                defaultValue={row.mask ?? "***"}
                aria-label="掩码文本"
                onBlur={(event) => {
                  if (event.target.value === (row.mask ?? "")) return;
                  void mutate(row.id, () =>
                    customApi.upsertFieldPolicy({
                      table_name: row.table_name,
                      field: row.field,
                      mask: event.target.value,
                    }),
                  );
                }}
              />
              <label className="ml-auto flex items-center gap-2 text-xs text-slate-500">
                启用
                <input
                  type="checkbox"
                  className="h-4 w-4 accent-teal-600"
                  checked={row.enabled}
                  disabled={Boolean(busy)}
                  onChange={(event) =>
                    void mutate(row.id, () =>
                      customApi.upsertFieldPolicy({
                        table_name: row.table_name,
                        field: row.field,
                        enabled: event.target.checked,
                      }),
                    )
                  }
                />
              </label>
            </div>
          ))}
        </div>

        <form className="mt-5 flex flex-wrap items-end gap-2 border-t border-slate-100 pt-5" onSubmit={handleAddField}>
          <label className="text-xs text-slate-500">
            表
            <input
              className={`${inputClass} mt-1 block w-32 font-mono text-xs`}
              value={draft.table_name}
              onChange={(event) => setDraft({ ...draft, table_name: event.target.value })}
              required
            />
          </label>
          <label className="text-xs text-slate-500">
            字段
            <input
              className={`${inputClass} mt-1 block w-32 font-mono text-xs`}
              value={draft.field}
              onChange={(event) => setDraft({ ...draft, field: event.target.value })}
              required
            />
          </label>
          <label className="text-xs text-slate-500">
            读角色
            <select
              className={`${inputClass} mt-1 block`}
              value={draft.read_role}
              onChange={(event) => setDraft({ ...draft, read_role: event.target.value })}
            >
              {ROLES.map((role) => (
                <option key={role} value={role}>
                  {role}
                </option>
              ))}
            </select>
          </label>
          <label className="text-xs text-slate-500">
            动作
            <select
              className={`${inputClass} mt-1 block`}
              value={draft.read_action}
              onChange={(event) => setDraft({ ...draft, read_action: event.target.value })}
            >
              <option value="mask">mask</option>
              <option value="hide">hide</option>
            </select>
          </label>
          <label className="text-xs text-slate-500">
            写角色
            <select
              className={`${inputClass} mt-1 block`}
              value={draft.write_role}
              onChange={(event) => setDraft({ ...draft, write_role: event.target.value })}
            >
              {[...ROLES, "none"].map((role) => (
                <option key={role} value={role}>
                  {role}
                </option>
              ))}
            </select>
          </label>
          <label className="text-xs text-slate-500">
            掩码
            <input
              className={`${inputClass} mt-1 block w-24 font-mono text-xs`}
              value={draft.mask}
              onChange={(event) => setDraft({ ...draft, mask: event.target.value })}
            />
          </label>
          <button type="submit" disabled={Boolean(busy)} className={`${buttonClass} bg-teal-700 text-white hover:bg-teal-800`}>
            {busy === "add-field" ? <LoaderCircle className="animate-spin" size={15} /> : <Plus size={15} />} 新增字段策略
          </button>
        </form>
      </Panel>
    </div>
  );
}
