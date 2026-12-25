import type { ReactNode } from "react";
import { Link } from "react-router-dom";
import { LoaderCircle, ShieldAlert } from "lucide-react";
import { getTokens } from "@/lib/surreal-auth";
import { useRoutePolicy } from "@/lib/route-policy";

function DeniedPanel({ policy, note }: { policy: string; note: ReactNode }) {
  return (
    <section className="mx-auto max-w-3xl rounded-2xl border border-amber-200 bg-amber-50 p-8">
      <div className="mb-4 inline-flex rounded-lg bg-white p-2 text-amber-600">
        <ShieldAlert size={22} />
      </div>
      <h2 className="text-lg font-semibold text-amber-900">当前账号没有这个页面的授权</h2>
      <p className="mt-2 text-sm leading-6 text-amber-800">{note}</p>
      <p className="mt-4 rounded-lg bg-white/70 px-3 py-2 font-mono text-xs text-amber-900">{policy}</p>
      <Link to="/" className="mt-6 inline-block text-sm font-medium text-teal-700 hover:underline">
        返回控制台
      </Link>
    </section>
  );
}

/**
 * Route-level guard: the URL exists in the bundle, but the screen only renders
 * when `route_policy` granted this key to the caller. Deep links therefore fail
 * closed instead of relying on a hidden nav entry.
 */
export function RequireRoute({ policy, children }: { policy: string; children: ReactNode }) {
  const { loading, has } = useRoutePolicy();

  if (!getTokens()) {
    return (
      <DeniedPanel
        policy={policy}
        note="请先在控制台用原生 RECORD access 登录，数据库才会返回屏幕清单。"
      />
    );
  }
  if (loading && !has(policy)) {
    return (
      <section className="mx-auto flex max-w-3xl items-center justify-center gap-3 rounded-2xl border border-slate-200 bg-white p-10 text-sm text-slate-500">
        <LoaderCircle className="animate-spin text-teal-600" size={18} /> 正在向数据库确认页面权限
      </section>
    );
  }
  if (!has(policy)) {
    return (
      <DeniedPanel
        policy={policy}
        note={
          <>
            数据库返回的屏幕清单里没有这个 key。它由 <span className="font-mono text-xs">route_policy</span> 决定，
            可以在「策略配置」页或 <span className="font-mono text-xs">POST /admin/routes</span> 中调整。
          </>
        }
      />
    );
  }
  return <>{children}</>;
}

/**
 * Section-level guard inside a page. Nothing is rendered when the key is absent,
 * so a hidden section never even mounts its data loaders.
 */
export function PolicyGate({
  policy,
  children,
  fallback = null,
}: {
  policy: string;
  children: ReactNode;
  fallback?: ReactNode;
}) {
  const { has, loading } = useRoutePolicy();
  if (loading && !has(policy)) return null;
  return has(policy) ? <>{children}</> : <>{fallback}</>;
}
