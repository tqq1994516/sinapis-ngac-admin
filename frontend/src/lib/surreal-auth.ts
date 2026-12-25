import { Surreal, type Tokens } from "surrealdb";

const STORAGE_KEY = "surreal-ngac.native-tokens.v1";
const httpOrigin = (import.meta.env.VITE_SURREAL_HTTP ?? "/surreal").replace(/\/$/, "");

export const surrealConfig = {
  namespace: import.meta.env.VITE_SURREAL_NS ?? "ngac",
  database: import.meta.env.VITE_SURREAL_DB ?? "main",
  access: import.meta.env.VITE_SURREAL_ACCESS ?? "app_user",
  httpOrigin,
  apiBase: `${httpOrigin}/api/${import.meta.env.VITE_SURREAL_NS ?? "ngac"}/${import.meta.env.VITE_SURREAL_DB ?? "main"}`,
};

function websocketUrl() {
  if (/^https?:\/\//.test(httpOrigin)) {
    return `${httpOrigin.replace(/^http/, "ws")}/rpc`;
  }
  const protocol = window.location.protocol === "https:" ? "wss:" : "ws:";
  return `${protocol}//${window.location.host}${httpOrigin}/rpc`;
}

function formatError(error: unknown) {
  return error instanceof Error ? error.message : String(error);
}

function readStoredTokens(): Tokens | null {
  try {
    const value = sessionStorage.getItem(STORAGE_KEY);
    if (!value) return null;
    const parsed = JSON.parse(value) as Tokens;
    return typeof parsed.access === "string" ? parsed : null;
  } catch {
    return null;
  }
}

let currentTokens: Tokens | null = readStoredTokens();
const listeners = new Set<(tokens: Tokens | null) => void>();

function publishTokens(tokens: Tokens | null) {
  currentTokens = tokens;
  if (tokens) {
    sessionStorage.setItem(STORAGE_KEY, JSON.stringify(tokens));
  } else {
    sessionStorage.removeItem(STORAGE_KEY);
  }
  listeners.forEach((listener) => listener(tokens));
}

export const db = new Surreal();

// The SDK emits this after signin/signup and every automatic refresh rotation.
// Keeping the latest pair here also keeps the Custom API fetch client current.
db.subscribe("auth", (tokens) => {
  publishTokens(tokens?.access ? tokens : null);
});

async function connect() {
  if (!db.isConnected) {
    await db.connect(websocketUrl(), {
      // Do not preselect NS/DB here: hardened servers may deny the guest RPC
      // `use` method. Record signup/signin below carries NS/DB explicitly.
      // Refresh shortly before the 15-minute access token expires.
      expiryMargin: 60,
      reconnect: true,
    });
  }
}

export async function signIn(username: string, password: string) {
  await connect();
  const tokens = await db.signin({
    namespace: surrealConfig.namespace,
    database: surrealConfig.database,
    access: surrealConfig.access,
    variables: { username, password },
  });
  publishTokens(tokens);
  return tokens;
}

export async function signUp(name: string, username: string, password: string) {
  await connect();
  const tokens = await db.signup({
    namespace: surrealConfig.namespace,
    database: surrealConfig.database,
    access: surrealConfig.access,
    variables: { name, username, password },
  });
  publishTokens(tokens);
  return tokens;
}

export async function restoreSession() {
  await connect();
  const saved = currentTokens;
  if (!saved) return null;
  try {
    // Passing the pair explicitly uses the refresh grant and rotates it. This
    // avoids depending on an access JWT that expired while the tab was closed.
    const tokens = await db.authenticate(saved);
    publishTokens(tokens);
    return tokens;
  } catch (error) {
    try {
      await db.invalidate();
    } catch {
      // Local state is cleared below even if the server is unavailable.
    }
    publishTokens(null);
    throw error;
  }
}

export async function renewSession() {
  await connect();
  if (!currentTokens) throw new Error("没有可续期的会话");
  const tokens = await db.authenticate(currentTokens);
  publishTokens(tokens);
  return tokens;
}

/**
 * One encapsulated logout flow for either the current session or every session.
 * The database performs the security state change; the SDK then revokes the
 * current refresh grant and clears this connection.
 */
async function logoutAt(path: "/auth/logout" | "/auth/logout-all") {
  let tokens = currentTokens;
  let databaseLoggedOut = false;
  const warnings: string[] = [];

  const requestDatabaseLogout = async (accessToken: string) => {
    const response = await fetch(`${surrealConfig.apiBase}${path}`, {
      method: "POST",
      headers: { Authorization: `Bearer ${accessToken}` },
    });
    if (!response.ok) {
      const detail = (await response.text()).slice(0, 300);
      throw new Error(`HTTP ${response.status}${detail ? `: ${detail}` : ""}`);
    }
  };

  try {
    if (tokens?.access) {
      try {
        await requestDatabaseLogout(tokens.access);
      } catch (error) {
        // An access token can expire while the tab is open. Rotate once and
        // retry so server-side logout does not depend on that token's lifetime.
        if (tokens.refresh && error instanceof Error && error.message.startsWith("HTTP 401")) {
          tokens = await renewSession();
          await requestDatabaseLogout(tokens.access);
        } else {
          throw error;
        }
      }
      databaseLoggedOut = true;
    }
  } catch (error) {
    warnings.push(`数据库登出失败：${formatError(error)}`);
  }

  let refreshRevoked = false;
  try {
    if (tokens?.refresh) {
      // Capture the latest pair: revoke publishes an auth event without the
      // refresh token, so reading currentTokens afterwards would be too late.
      await db.revoke(tokens);
      refreshRevoked = true;
    }
  } catch (error) {
    warnings.push(`Refresh grant 撤销失败：${formatError(error)}`);
  } finally {
    try {
      await db.invalidate();
    } catch {
      // Local logout still completes if the socket has already disconnected.
    }
    publishTokens(null);
  }

  return {
    loggedOut: databaseLoggedOut,
    revoked: refreshRevoked,
    warning: warnings.length ? warnings.join(" | ") : null,
  };
}

export async function logout() {
  return logoutAt("/auth/logout");
}

export async function logoutAll() {
  return logoutAt("/auth/logout-all");
}

export function getTokens() {
  return currentTokens;
}

export function subscribeTokens(listener: (tokens: Tokens | null) => void) {
  listeners.add(listener);
  return () => {
    listeners.delete(listener);
  };
}

export function accessTokenExpiry(token: string | undefined) {
  if (!token) return null;
  try {
    const payload = token.split(".")[1];
    const normalized = payload.replace(/-/g, "+").replace(/_/g, "/");
    const decoded = JSON.parse(atob(normalized)) as { exp?: number };
    return decoded.exp ? new Date(decoded.exp * 1000) : null;
  } catch {
    return null;
  }
}
