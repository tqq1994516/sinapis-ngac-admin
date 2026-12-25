import { NavLink, Outlet, useNavigate } from "react-router-dom";
import { Database, LayoutDashboard, LogOut, SlidersHorizontal } from "lucide-react";
import { useState } from "react";
import { logout, logoutAll, surrealConfig } from "@/lib/surreal-auth";
import { useRoutePolicy } from "@/lib/route-policy";

/**
 * Navigation is derived from the database manifest, not from a static menu:
 * an entry appears only when `route_policy` granted its `ui:*` key. Hiding the
 * link is a convenience; the URL itself is guarded by `RequireRoute` + the API
 * permission hook, so a hidden screen also refuses to load.
 */
const navItems = [
  { key: "ui:identity", to: "/", label: "控制台", icon: <LayoutDashboard size={15} /> },
  { key: "ui:policy-admin", to: "/policy", label: "策略配置", icon: <SlidersHorizontal size={15} /> },
];

export const Layout = () => {
  const { has } = useRoutePolicy();
  const navigate = useNavigate();
  const [busy, setBusy] = useState(false);
  const [logoutWarning, setLogoutWarning] = useState("");

  async function handleLogout(allDevices = false) {
    setBusy(true);
    try {
      const result = allDevices ? await logoutAll() : await logout();
      setLogoutWarning(result.warning ?? "");
      navigate("/", { replace: true });
    } finally {
      setBusy(false);
    }
  }

  return (
    <div className="min-h-screen bg-slate-50 text-slate-800">
      <header className="border-b border-slate-200 bg-white">
        <div className="mx-auto flex max-w-7xl flex-wrap items-center gap-4 px-5 py-3.5 sm:px-8">
          <div className="flex items-center gap-2.5">
            <div className="rounded-lg bg-slate-900 p-2 text-teal-300">
              <Database size={18} />
            </div>
            <div className="leading-tight">
              <div className="text-sm font-bold tracking-tight text-slate-950">SurrealDB NGAC Console</div>
              <div className="text-[11px] text-slate-500">路由、行、字段权限全部由数据库裁决</div>
            </div>
          </div>

          <nav className="flex items-center gap-1">
            {navItems
              .filter((item) => item.to === "/" || has(item.key))
              .map((item) => (
                <NavLink
                  key={item.to}
                  to={item.to}
                  end={item.to === "/"}
                  className={({ isActive }) =>
                    `inline-flex items-center gap-1.5 rounded-lg px-3 py-1.5 text-sm transition ${
                      isActive
                        ? "bg-teal-50 font-medium text-teal-700"
                        : "text-slate-500 hover:bg-slate-50 hover:text-slate-800"
                    }`
                  }
                >
                  {item.icon}
                  {item.label}
                </NavLink>
              ))}
          </nav>

          <div className="ml-auto flex items-center gap-2">
            <span className="hidden rounded-full border border-slate-200 px-3 py-1.5 font-mono text-[11px] text-slate-500 sm:inline">
              {surrealConfig.namespace}/{surrealConfig.database}
            </span>
            <button
              type="button"
              onClick={() => void handleLogout()}
              disabled={busy}
              className="inline-flex items-center gap-1.5 rounded-lg border border-slate-200 bg-white px-3 py-1.5 text-sm text-slate-600 transition hover:bg-slate-50 disabled:opacity-50"
            >
              <LogOut size={15} /> 当前设备登出
            </button>
            <button
              type="button"
              onClick={() => void handleLogout(true)}
              disabled={busy}
              className="inline-flex items-center gap-1.5 rounded-lg border border-slate-200 bg-white px-3 py-1.5 text-sm text-slate-600 transition hover:bg-slate-50 disabled:opacity-50"
            >
              <LogOut size={15} /> 全设备登出
            </button>
          </div>
        </div>
      </header>
      {logoutWarning ? (
        <div role="alert" className="border-b border-amber-200 bg-amber-50 px-5 py-2 text-sm text-amber-900 sm:px-8">
          当前连接已清理，但服务端登出未全部完成：{logoutWarning}
        </div>
      ) : null}
      <main className="mx-auto max-w-7xl px-5 py-6 sm:px-8">
        <Outlet />
      </main>
    </div>
  );
};
