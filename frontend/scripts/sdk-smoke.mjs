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
  const tokens = latestTokens;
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
  console.log("PASS Custom API reads $auth without an application session table");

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
