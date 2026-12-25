-- framework/surql/40_api_services_auth.surql
-- Protected identity, session inspection and session/account logout.
-- SIGNUP / SIGNIN / refresh / refresh-grant revoke / local invalidate remain in
-- the JS SDK; these APIs change only database-side session and jti state.

DEFINE FUNCTION OVERWRITE fn::api::auth_me($req: object) -> object {
  LET $ctx = $req.context.ctx;
  LET $user = SELECT id, username, name, active, login_state, last_login_at, tenant, group, node, created_at
    FROM ONLY $ctx.user_id;
  LET $login_session = SELECT id, login_state, last_login_at, expires_at, logout_at, created_at
    FROM ONLY $ctx.session_id;
  RETURN fn::http::ok(200, {
    -- Explicit public projection: cached graph IDs and cache metadata stay internal.
    context: {
      session_id: $ctx.session_id,
      user_id: $ctx.user_id,
      username: $ctx.username,
      name: $ctx.name,
      user_node: $ctx.user_node,
      home_tenant: $ctx.home_tenant,
      tenant_id: $ctx.tenant_id,
      tenant_slug: $ctx.tenant_slug,
      tenant_name: $ctx.tenant_name,
      group_id: $ctx.group_id,
      platform_admin: $ctx.platform_admin
    },
    user: fn::field::project($ctx, "app_user", $user),
    session: $login_session + {
      current: true,
      active: $login_session.login_state = "online" AND $login_session.expires_at > time::now()
    },
    routes: fn::route::manifest($ctx)
  });
};

-- Only session metadata is returned. auth_tokens and the account credential hash
-- never enter these DTOs.
DEFINE FUNCTION OVERWRITE fn::api::auth_sessions($req: object) -> object {
  LET $ctx = $req.context.ctx;
  LET $rows = SELECT id, login_state, last_login_at, expires_at, logout_at, created_at
    FROM auth_session WHERE user = $ctx.user_id ORDER BY created_at DESC;
  LET $login_sessions = array::map($rows, |$login_session| $login_session + {
    current: $login_session.id = $ctx.session_id,
    active: $login_session.login_state = "online" AND $login_session.expires_at > time::now()
  });
  RETURN fn::http::ok(200, {
    sessions: $login_sessions,
    total: array::len($login_sessions)
  });
};

-- Current-device logout. Other sessions of the same account remain usable.
DEFINE FUNCTION OVERWRITE fn::api::auth_logout($req: object) -> object {
  LET $ctx = $req.context.ctx;
  LET $login_session = SELECT * FROM ONLY $ctx.session_id;
  IF $login_session = NONE OR $login_session.user != $ctx.user_id {
    RETURN fn::http::error(404, "session_not_found", "Login session does not exist", {});
  };
  LET $tokens = array::filter($login_session.auth_tokens ?? [], |$t| $t.exp > time::unix());
  LET $revoked = array::map($tokens, |$t| { jti: $t.jti, exp: $t.exp, revoked: true });
  UPDATE $login_session.id SET
    login_state = "offline",
    logout_at = time::now(),
    auth_tokens = $revoked,
    cache_user_node = NONE,
    cache_closure = [],
    cache_generation = NONE,
    cache_built_at = NONE,
    cache_valid_until = NONE;
  LET $online = SELECT id FROM auth_session
    WHERE user = $ctx.user_id AND login_state = "online" AND expires_at > time::now()
    LIMIT 1;
  UPDATE $ctx.user_id SET login_state = IF array::len($online) > 0 { "online" } ELSE { "offline" };
  RETURN fn::http::ok(200, {
    logged_out: true,
    revoked_tokens: array::len($revoked),
    scope: "session",
    session_id: $login_session.id
  });
};

-- Account-wide logout. Every offline session is rejected by AUTHENTICATE during
-- both bearer authentication and native refresh, so all devices stop immediately.
DEFINE FUNCTION OVERWRITE fn::api::auth_logout_all($req: object) -> object {
  LET $ctx = $req.context.ctx;
  LET $login_sessions = SELECT * FROM auth_session WHERE user = $ctx.user_id;
  FOR $login_session IN $login_sessions {
    LET $tokens = array::filter($login_session.auth_tokens ?? [], |$t| $t.exp > time::unix());
    LET $revoked = array::map($tokens, |$t| { jti: $t.jti, exp: $t.exp, revoked: true });
    UPDATE $login_session.id SET
      login_state = "offline",
      logout_at = time::now(),
      auth_tokens = $revoked,
      cache_user_node = NONE,
      cache_closure = [],
      cache_generation = NONE,
      cache_built_at = NONE,
      cache_valid_until = NONE;
  };
  UPDATE $ctx.user_id SET login_state = "offline";
  RETURN fn::http::ok(200, {
    logged_out: true,
    revoked_sessions: array::len($login_sessions),
    scope: "account"
  });
};
