import { getTokens, renewSession, surrealConfig } from "./surreal-auth";

export interface ApiErrorBody {
  code?: string;
  message?: string;
  details?: unknown;
}

export class ApiError extends Error {
  constructor(
    message: string,
    public readonly status: number,
    public readonly code?: string,
    public readonly payload?: unknown,
  ) {
    super(message);
    this.name = "ApiError";
  }
}

interface ApiEnvelope<T> {
  ok?: boolean;
  data?: T;
  error?: ApiErrorBody;
}

async function request<T>(
  path: string,
  options: { method?: string; body?: unknown; tenant?: string } = {},
  retry = true,
): Promise<T> {
  const tokens = getTokens();
  if (!tokens?.access) {
    throw new ApiError("请先登录", 401, "unauthorized");
  }

  const method = options.method ?? "GET";
  let response: Response;
  try {
    response = await fetch(`${surrealConfig.apiBase}${path}`, {
      method,
      headers: {
        Accept: "application/json",
        Authorization: `Bearer ${tokens.access}`,
        ...(options.body !== undefined ? { "Content-Type": "application/json" } : {}),
        ...(options.tenant ? { "X-Tenant": options.tenant } : {}),
      },
      body: options.body !== undefined ? JSON.stringify(options.body) : undefined,
    });
  } catch (error) {
    throw new ApiError(
      error instanceof Error ? error.message : "无法连接 Custom API",
      0,
      "network_error",
    );
  }

  const text = await response.text();
  let payload: ApiEnvelope<T> | T | null = null;
  if (text) {
    try {
      payload = JSON.parse(text) as ApiEnvelope<T> | T;
    } catch {
      payload = text as T;
    }
  }

  // Normally the SDK renews before expiry. This retry closes the small race in
  // which a Custom API request is already in flight during token rotation.
  if (response.status === 401 && retry && getTokens()?.refresh) {
    await renewSession();
    return request<T>(path, options, false);
  }

  const envelope = payload as ApiEnvelope<T> | null;
  if (!response.ok || envelope?.ok === false) {
    const error = envelope?.error;
    throw new ApiError(
      error?.message ?? `Custom API 返回 HTTP ${response.status}`,
      response.status,
      error?.code,
      payload,
    );
  }

  if (envelope && typeof envelope === "object" && "data" in envelope) {
    return envelope.data as T;
  }
  return payload as T;
}

export interface UiRouteManifest {
  key: string;
  label: string;
  description?: string | null;
  parent?: string | null;
  sort?: number | null;
}

/**
 * What the database says this caller is allowed to reach. The browser router
 * renders from this list only: a screen the database did not grant simply does
 * not exist, and a direct URL to it lands on the access-denied panel.
 */
export interface RouteManifest {
  ui: UiRouteManifest[];
  api: string[];
  generated_at?: string;
}

export interface AuthSession {
  id: string;
  login_state: "online" | "offline";
  last_login_at: string;
  expires_at: string;
  logout_at?: string | null;
  created_at: string;
  current: boolean;
  active: boolean;
}

export interface MeResponse {
  context: {
    session_id: string;
    user_id: string;
    username: string;
    name: string;
    user_node: string;
    home_tenant?: string | null;
    tenant_id?: string | null;
    tenant_slug?: string | null;
    tenant_name?: string | null;
    group_id?: string | null;
    platform_admin: boolean;
  };
  user: {
    id: string;
    username: string;
    name: string;
    active: boolean;
    login_state?: "online" | "offline";
    last_login_at?: string | null;
    tenant?: string | null;
    group?: string | null;
    node: string;
    created_at?: string;
  };
  session: AuthSession;
  routes?: RouteManifest;
}

export interface RoutePolicyRow {
  id: string;
  key: string;
  kind: "api" | "ui";
  label?: string | null;
  description?: string | null;
  parent?: string | null;
  sort?: number | null;
  mode: string;
  node?: string | null;
  op?: string | null;
  enabled: boolean;
  updated_at?: string;
}

export interface RowScopeRow {
  id: string;
  table_name: string;
  strategy: "ngac" | "tenant" | "all" | "none";
  enabled: boolean;
  note?: string | null;
}

export interface FieldPolicyRow {
  id: string;
  table_name: string;
  field: string;
  read_role: string;
  read_action: "mask" | "hide";
  write_role: string;
  mask?: string | null;
  enabled: boolean;
  note?: string | null;
}

export interface ResourceItem {
  id: string;
  title: string;
  content?: string;
  kind: string;
  tenant?: string | null;
  group?: string | null;
  oa: string;
  node: string;
  owner: string;
}

export interface NgacDecision {
  allowed: boolean;
  reason: string;
  op: string;
  user: string;
  object: string;
  [key: string]: unknown;
}

export interface GraphResponse {
  counts?: {
    nodes?: number;
    scope_nodes?: number;
    external_nodes?: number;
    assign?: number;
    assoc?: number;
    prohibit?: number;
    govern?: number;
  };
  nodes: Array<Record<string, unknown>>;
  edges?: Array<Record<string, unknown>>;
  assign?: Array<Record<string, unknown>>;
  assoc?: Array<Record<string, unknown>>;
  prohibit?: Array<Record<string, unknown>>;
  govern?: Array<Record<string, unknown>>;
  [key: string]: unknown;
}

export const customApi = {
  me: () => request<MeResponse>("/auth/me"),
  sessions: () => request<{ total: number; sessions: AuthSession[] }>("/auth/sessions"),

  resources: (kind = "") =>
    request<{ count: number; resources: ResourceItem[] }>(
      `/resources${kind ? `?kind=${encodeURIComponent(kind)}` : ""}`,
    ),

  createResource: (input: {
    title: string;
    content: string;
    kind: string;
    oa: string;
    tenant?: string;
  }) =>
    request<{ resource: ResourceItem; node: Record<string, unknown> }>("/resources", {
      method: "POST",
      body: input,
    }),

  deleteResource: (id: string) =>
    request<Record<string, unknown>>(`/resources/${encodeURIComponent(id)}`, {
      method: "DELETE",
    }),

  check: (input: { object: string; op: string; user?: string }) =>
    request<NgacDecision>("/ngac/check", { method: "POST", body: input }),

  explain: (input: { object: string; op: string; user?: string }) =>
    request<Record<string, unknown>>("/ngac/explain", { method: "POST", body: input }),

  graph: (tenant = "") =>
    request<GraphResponse>(`/ngac/graph${tenant ? `?tenant=${encodeURIComponent(tenant)}` : ""}`),

  // Route manifest for the client router: the database decides the screens.
  routes: () => request<RouteManifest>("/auth/routes"),

  routePolicies: () => request<{ total: number; policies: RoutePolicyRow[] }>("/admin/routes"),
  upsertRoutePolicy: (input: {
    key: string;
    kind?: "api" | "ui";
    label?: string;
    mode?: string;
    node?: string;
    op?: string;
    sort?: number;
    enabled?: boolean;
  }) => request<{ policy: RoutePolicyRow }>("/admin/routes", { method: "POST", body: input }),

  rowScopes: () => request<{ total: number; scopes: RowScopeRow[] }>("/admin/scopes"),
  upsertRowScope: (input: {
    table_name: string;
    strategy?: string;
    enabled?: boolean;
    note?: string;
  }) => request<{ scope: RowScopeRow }>("/admin/scopes", { method: "POST", body: input }),

  fieldPolicies: (table = "") =>
    request<{ total: number; policies: FieldPolicyRow[] }>(
      `/admin/fields${table ? `?table_name=${encodeURIComponent(table)}` : ""}`,
    ),
  upsertFieldPolicy: (input: {
    table_name: string;
    field: string;
    read_role?: string;
    read_action?: string;
    write_role?: string;
    mask?: string;
    enabled?: boolean;
  }) => request<{ policy: FieldPolicyRow }>("/admin/fields", { method: "POST", body: input }),
};
