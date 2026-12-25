import assert from "node:assert/strict";
import { Surreal } from "surrealdb";

const HTTP = (process.env.SURREAL_URL ?? "http://127.0.0.1:18000").replace(/\/$/, "");
const WS = (process.env.SURREAL_WS_URL ?? HTTP.replace(/^http/, "ws") + "/rpc").replace(/\/$/, "");
const NS = process.env.SURREAL_NS ?? "ngac";
const DB = process.env.SURREAL_DB ?? "main";
const ACCESS = process.env.SURREAL_ACCESS ?? "app_user";
const API = `${HTTP}/api/${NS}/${DB}`;
const username = `sdk_demo_${Date.now()}`;

const db = new Surreal();
let latestTokens = null;
db.subscribe("auth", (tokens) => {
  latestTokens = tokens;
});

async function api(path, { method = "GET", body, token } = {}) {
  const access = token ?? latestTokens?.access;
  assert.ok(access, "an access token is required");
  const response = await fetch(`${API}${path}`, {
    method,
    headers: {
      Accept: "application/json",
      Authorization: `Bearer ${access}`,
      ...(body === undefined ? {} : { "Content-Type": "application/json" }),
    },
    body: body === undefined ? undefined : JSON.stringify(body),
  });
  const payload = await response.json();
  if (!response.ok || payload.ok === false) {
    throw new Error(`${method} ${path} failed (${response.status}): ${JSON.stringify(payload)}`);
  }
  return { status: response.status, data: payload.data ?? payload };
}

async function encapsulatedLogout() {
  // One logical logout: database account/jti revocation, native refresh-grant
  // revocation, then local connection invalidation.
  const tokens = { ...latestTokens };
  await api("/auth/logout", { method: "POST", token: tokens.access });
  const response = await fetch(`${API}/auth/me`, {
    headers: { Authorization: `Bearer ${tokens.access}` },
  });
  await response.text();
  assert.equal(response.status, 401, "issued access JWT is rejected immediately after logout");
  console.log("PASS issued access token is rejected immediately after logout");
  try {
    if (tokens?.refresh) await db.revoke(tokens);
  } finally {
    await db.invalidate();
  }
  return tokens;
}

try {
  await db.connect(WS, { expiryMargin: 60 });
  const tokens = await db.signup({
    namespace: NS,
    database: DB,
    access: ACCESS,
    variables: { username, password: "Password#123", name: "SDK Smoke User" },
  });
  assert.ok(tokens.access && tokens.refresh, "WITH REFRESH must return a token pair");
  console.log("PASS native SDK signup");

  const me = await api("/auth/me");
  assert.equal(me.data.user.username, username);
  assert.equal(me.data.context.username, username);
  assert.equal("session" in me.data, false);
  assert.equal(me.data.user.login_state, "online");
  assert.ok(me.data.user.last_login_at, "signup records the initial login time");
  assert.equal("auth_tokens" in me.data.user, false, "token metadata is never exposed by /auth/me");
  console.log("PASS Custom API exposes login state without token metadata");

  await new Promise((resolve) => setTimeout(resolve, 25));
  await db.authenticate(latestTokens);
  const refreshedMe = await api("/auth/me");
  assert.ok(
    Date.parse(refreshedMe.data.user.last_login_at) > Date.parse(me.data.user.last_login_at),
    "native refresh updates last_login_at",
  );
  console.log("PASS native refresh rotates the pair and updates last_login_at");

  const decision = await api("/ngac/check", {
    method: "POST",
    body: { object: "node:obj_acme_handbook", op: "read" },
  });
  assert.equal(decision.data.allowed, true);
  console.log("PASS signup provisioning grants Acme member NGAC access");

  const created = await api("/resources", {
    method: "POST",
    body: {
      title: `SDK smoke ${username}`,
      content: "Created without a business backend or frontend SQL.",
      kind: "document",
      oa: "node:oa_acme_docs",
      tenant: "acme",
    },
  });
  assert.equal(created.status, 201);
  const resourceId = created.data.resource.id;
  console.log("PASS resource creation through Custom API");

  const revokedPair = await encapsulatedLogout();
  assert.equal(latestTokens, null);
  console.log("PASS encapsulated logout revokes refresh and invalidates current connection");

  const replay = new Surreal();
  try {
    await replay.connect(WS);
    await assert.rejects(() => replay.authenticate(revokedPair));
    console.log("PASS revoked refresh token cannot be replayed");
  } finally {
    await replay.close();
  }

  // A later password login reactivates the account, but must not resurrect the
  // access JWT revoked by the previous logout.
  await db.signin({
    namespace: NS,
    database: DB,
    access: ACCESS,
    variables: { username, password: "Password#123" },
  });
  const oldAccessAfterRelogin = await fetch(`${API}/auth/me`, {
    headers: { Authorization: `Bearer ${revokedPair.access}` },
  });
  await oldAccessAfterRelogin.text();
  assert.equal(oldAccessAfterRelogin.status, 401);
  console.log("PASS a new login does not resurrect a previously revoked access token");
  await encapsulatedLogout();

  // Signing in after invalidate must work without recreating the SDK object.
  await db.signin({
    namespace: NS,
    database: DB,
    access: ACCESS,
    variables: { username: "carol", password: "Password#123" },
  });
  await api(`/resources/${encodeURIComponent(resourceId)}`, { method: "DELETE" });
  console.log("PASS existing seed user signin and admin cleanup through Custom API");
  await encapsulatedLogout();
  await db.close();
  console.log(`SDK_SMOKE_OK ${username}`);
} catch (error) {
  console.error(error);
  try {
    await db.close();
  } catch {
    // Preserve the original failure.
  }
  process.exitCode = 1;
}
