import assert from "node:assert/strict";
import { Surreal } from "surrealdb";

const HTTP = (process.env.SURREAL_URL ?? "http://127.0.0.1:18000").replace(/\/$/, "");
const WS = (process.env.SURREAL_WS_URL ?? HTTP.replace(/^http/, "ws") + "/rpc").replace(/\/$/, "");
const NS = process.env.SURREAL_NS ?? "ngac";
const DB = process.env.SURREAL_DB ?? "main";
const ACCESS = process.env.SURREAL_ACCESS ?? "app_user";
const API = `${HTTP}/api/${NS}/${DB}`;
const username = `sdk_demo_${Date.now()}`;
const password = "Password#123";

async function api(path, { method = "GET", body, token } = {}) {
  assert.ok(token, "an access token is required");
  const response = await fetch(`${API}${path}`, {
    method,
    headers: {
      Accept: "application/json",
      Authorization: `Bearer ${token}`,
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

async function statusWithAccess(path, token) {
  const response = await fetch(`${API}${path}`, {
    headers: { Accept: "application/json", Authorization: `Bearer ${token}` },
  });
  await response.text();
  return response.status;
}

async function signin(db, name = username, secret = password) {
  return db.signin({
    namespace: NS,
    database: DB,
    access: ACCESS,
    variables: { username: name, password: secret },
  });
}

async function encapsulatedLogout(db, tokens, allDevices = false) {
  const path = allDevices ? "/auth/logout-all" : "/auth/logout";
  const result = await api(path, { method: "POST", token: tokens.access });
  try {
    if (tokens.refresh) await db.revoke(tokens);
  } finally {
    await db.invalidate();
  }
  return result.data;
}

async function assertRefreshRejected(tokens, message) {
  const replay = new Surreal();
  try {
    await replay.connect(WS);
    await assert.rejects(() => replay.authenticate(tokens), message);
  } finally {
    await replay.close();
  }
}

const deviceA = new Surreal();
const deviceB = new Surreal();
let resourceId;

try {
  await deviceA.connect(WS, { expiryMargin: 60 });
  await deviceB.connect(WS, { expiryMargin: 60 });

  let tokensA = await deviceA.signup({
    namespace: NS,
    database: DB,
    access: ACCESS,
    variables: { username, password, name: "SDK Smoke User" },
  });
  assert.ok(tokensA.access && tokensA.refresh, "WITH REFRESH must return a token pair");
  console.log("PASS native SDK signup");

  const meA = await api("/auth/me", { token: tokensA.access });
  const sessionA1 = meA.data.session.id;
  assert.equal(meA.data.user.username, username);
  assert.equal(meA.data.context.username, username);
  assert.equal(meA.data.context.session_id, sessionA1);
  assert.equal(meA.data.session.current, true);
  assert.equal(meA.data.session.active, true);
  assert.equal(meA.data.user.login_state, "online");
  assert.ok(meA.data.user.last_login_at, "signup records the initial login time");
  assert.equal("auth_tokens" in meA.data.user, false);
  assert.equal("auth_tokens" in meA.data.session, false);
  console.log("PASS /auth/me exposes one safe current-session projection");

  let tokensB = await signin(deviceB);
  const meB = await api("/auth/me", { token: tokensB.access });
  const sessionB = meB.data.session.id;
  assert.notEqual(sessionB, sessionA1, "a second login creates an independent session");
  const twoSessions = await api("/auth/sessions", { token: tokensA.access });
  assert.equal(twoSessions.data.total, 2);
  assert.equal(twoSessions.data.sessions.filter((row) => row.active).length, 2);
  assert.equal(twoSessions.data.sessions.find((row) => row.id === sessionA1)?.current, true);
  assert.ok(twoSessions.data.sessions.every((row) => !("auth_tokens" in row) && !("user" in row)));
  console.log("PASS two SDK connections have two independent active sessions");

  await new Promise((resolve) => setTimeout(resolve, 30));
  tokensA = await deviceA.authenticate(tokensA);
  const refreshedA = await api("/auth/me", { token: tokensA.access });
  assert.equal(refreshedA.data.session.id, sessionA1, "refresh stays on the same session");
  assert.ok(Date.parse(refreshedA.data.session.last_login_at) > Date.parse(meA.data.session.last_login_at));
  assert.equal((await api("/auth/sessions", { token: tokensB.access })).data.total, 2);
  console.log("PASS native refresh rotates tokens without creating another device");

  const decision = await api("/ngac/check", {
    method: "POST",
    token: tokensB.access,
    body: { object: "node:obj_acme_handbook", op: "read" },
  });
  assert.equal(decision.data.allowed, true);
  const created = await api("/resources", {
    method: "POST",
    token: tokensB.access,
    body: {
      title: `SDK smoke ${username}`,
      content: "Created without a business backend or frontend SQL.",
      kind: "document",
      oa: "node:oa_acme_docs",
      tenant: "acme",
    },
  });
  assert.equal(created.status, 201);
  resourceId = created.data.resource.id;
  console.log("PASS NGAC and resource APIs use the account linked to each session");

  const oldPairA = { ...tokensA };
  const currentLogout = await encapsulatedLogout(deviceA, tokensA);
  assert.equal(currentLogout.scope, "session");
  assert.equal(currentLogout.session_id, sessionA1);
  assert.equal(await statusWithAccess("/auth/me", oldPairA.access), 401);
  assert.equal(await statusWithAccess("/auth/me", tokensB.access), 200);
  const afterCurrentLogout = await api("/auth/sessions", { token: tokensB.access });
  assert.equal(afterCurrentLogout.data.sessions.find((row) => row.id === sessionA1)?.login_state, "offline");
  assert.equal(afterCurrentLogout.data.sessions.find((row) => row.id === sessionB)?.active, true);
  assert.equal(afterCurrentLogout.data.sessions.find((row) => row.id === sessionB)?.current, true);
  console.log("PASS current-device logout revokes only its own access and session");
  await assertRefreshRejected(oldPairA, "revoked current-session refresh must not replay");
  console.log("PASS current-device logout revokes the native refresh grant");

  tokensA = await signin(deviceA);
  const sessionA2 = (await api("/auth/me", { token: tokensA.access })).data.session.id;
  assert.notEqual(sessionA2, sessionA1);
  assert.equal(await statusWithAccess("/auth/me", oldPairA.access), 401);
  assert.equal((await api("/auth/sessions", { token: tokensB.access })).data.total, 3);
  console.log("PASS a new login creates a new session without reviving the old token");

  const loggedOutPairA = { ...tokensA };
  const loggedOutPairB = { ...tokensB };
  const allLogout = await encapsulatedLogout(deviceB, tokensB, true);
  assert.equal(allLogout.scope, "account");
  assert.equal(allLogout.revoked_sessions, 3);
  assert.equal(await statusWithAccess("/auth/me", loggedOutPairA.access), 401);
  assert.equal(await statusWithAccess("/auth/me", loggedOutPairB.access), 401);
  console.log("PASS account-wide logout immediately rejects every device access token");
  await assertRefreshRejected(loggedOutPairA, "offline session must reject another device refresh");
  console.log("PASS account-wide logout blocks refresh even for a grant not revoked by this SDK");

  // The new password login creates a fresh session and cannot revive any old one.
  const carolTokens = await signin(deviceA, "carol");
  await api(`/resources/${encodeURIComponent(resourceId)}`, { method: "DELETE", token: carolTokens.access });
  resourceId = undefined;
  await encapsulatedLogout(deviceA, carolTokens);
  console.log("PASS existing seed user signin, admin cleanup and session logout");

  await deviceA.close();
  await deviceB.close();
  console.log(`SDK_SMOKE_OK ${username}`);
} catch (error) {
  console.error(error);
  if (resourceId) {
    try {
      const carolTokens = await signin(deviceA, "carol");
      await api(`/resources/${encodeURIComponent(resourceId)}`, { method: "DELETE", token: carolTokens.access });
      await encapsulatedLogout(deviceA, carolTokens);
    } catch (cleanupError) {
      console.error("cleanup failed", cleanupError);
    }
  }
  try { await deviceA.close(); } catch { /* Preserve the original failure. */ }
  try { await deviceB.close(); } catch { /* Preserve the original failure. */ }
  process.exitCode = 1;
}
