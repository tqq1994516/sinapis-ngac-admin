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

export interface MeResponse {
  context: {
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
    auth_mode: "native" | "opaque";
    session_id?: string | null;
    access_expires_at?: string | null;
  };
  user: {
    id: string;
    username: string;
    name: string;
    active: boolean;
    tenant?: string | null;
    group?: string | null;
    node: string;
    created_at?: string;
  };
  session: null | {
    id: string;
    created_at?: string;
    access_expires_at?: string;
    refresh_expires_at?: string;
  };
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
  };
  nodes: Array<Record<string, unknown>>;
  edges?: Array<Record<string, unknown>>;
  assign?: Array<Record<string, unknown>>;
  assoc?: Array<Record<string, unknown>>;
  prohibit?: Array<Record<string, unknown>>;
  [key: string]: unknown;
}

export const customApi = {
  me: () => request<MeResponse>("/auth/me"),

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
};
