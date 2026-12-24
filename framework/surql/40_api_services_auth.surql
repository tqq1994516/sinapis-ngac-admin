-- framework/surql/40_api_services_auth.surql
-- Custom auth service functions used by public login/refresh endpoints and protected auth endpoints.
--
-- Design notes:
--   * Access token: opaque random bearer token, 15 minute TTL, stored only as SHA-256 hash.
--   * Refresh token: opaque random bearer token, 30 day TTL, rotated on every refresh.
--   * Old refresh token reuse is treated as token theft and revokes all active sessions of the user.
--   * Logout revokes the current session (or all sessions when {"all": true}) immediately.

DEFINE FUNCTION OVERWRITE fn::api::auth_login($req: object) -> object {
  LET $body = $req.body;
  IF $body = NONE OR !type::is_object($body) {
    RETURN fn::http::error(400, "invalid_body", "JSON object body is required", {});
  };
  LET $username = $body.username;
  LET $password = $body.password;
  IF !type::is_string($username) OR !type::is_string($password) OR $username = "" OR $password = "" {
    RETURN fn::http::error(400, "missing_credentials", "username and password are required", {});
  };

  LET $user = array::first(
    SELECT * FROM app_user WHERE username = $username AND active = true LIMIT 1
  );
  IF $user = NONE {
    RETURN fn::http::error(401, "invalid_credentials", "Invalid username or password", {});
  };
  IF !crypto::argon2::compare($user.password_hash, $password) {
    RETURN fn::http::error(401, "invalid_credentials", "Invalid username or password", {});
  };

  LET $access_token = fn::token::access();
  LET $refresh_token = fn::token::refresh();
  LET $now = time::now();
  LET $sess = CREATE ONLY auth_session SET
    user = $user.id,
    access_hash = crypto::sha256($access_token),
    refresh_hash = crypto::sha256($refresh_token),
    access_expires_at = $now + 15m,
    refresh_expires_at = $now + 30d,
    ip = session::ip(),
    user_agent = $req.headers["user-agent"];

  RETURN fn::http::ok(200, {
    token_type: "Bearer",
    access_token: $access_token,
    refresh_token: $refresh_token,
    access_expires_at: $sess.access_expires_at,
    refresh_expires_at: $sess.refresh_expires_at,
    expires_in: 900,
    user: {
      id: $user.id,
      username: $user.username,
      name: $user.name,
      tenant: $user.tenant,
      group: $user.group,
      node: $user.node
    }
  });
};

DEFINE FUNCTION OVERWRITE fn::api::auth_refresh($req: object) -> object {
  LET $body = $req.body;
  IF $body = NONE OR !type::is_object($body) {
    RETURN fn::http::error(400, "invalid_body", "JSON object body is required", {});
  };
  LET $raw_refresh = $body.refresh_token;
  IF !type::is_string($raw_refresh) OR $raw_refresh = "" {
    RETURN fn::http::error(400, "missing_refresh_token", "refresh_token is required", {});
  };

  LET $refresh_hash = crypto::sha256($raw_refresh);
  LET $sess = array::first(
    SELECT * FROM auth_session WHERE refresh_hash = $refresh_hash LIMIT 1
  );
  IF $sess = NONE {
    RETURN fn::http::error(401, "invalid_refresh_token", "Refresh token is invalid", {});
  };
  IF $sess.revoked_at != NONE {
    -- Reuse of an already rotated token is treated as theft: revoke the whole token family.
    IF $sess.revoke_reason = "rotated" {
      UPDATE auth_session SET revoked_at = time::now(), revoke_reason = "refresh_reuse"
        WHERE user = $sess.user AND revoked_at = NONE;
      RETURN fn::http::error(401, "refresh_token_reuse", "Refresh token reuse detected; all sessions were revoked", {});
    };
    RETURN fn::http::error(401, "invalid_refresh_token", "Refresh token is revoked", {});
  };
  LET $now = time::now();
  IF $sess.refresh_expires_at <= $now {
    UPDATE $sess.id SET revoked_at = $now, revoke_reason = "expired";
    RETURN fn::http::error(401, "refresh_token_expired", "Refresh token has expired", {});
  };

  LET $user = SELECT * FROM ONLY $sess.user;
  IF $user = NONE OR $user.active != true {
    RETURN fn::http::error(401, "account_unavailable", "Account is disabled or missing", {});
  };

  LET $access_token = fn::token::access();
  LET $refresh_token = fn::token::refresh();
  LET $new_sess = CREATE ONLY auth_session SET
    user = $user.id,
    access_hash = crypto::sha256($access_token),
    refresh_hash = crypto::sha256($refresh_token),
    access_expires_at = $now + 15m,
    refresh_expires_at = $now + 30d,
    rotated_from = $sess.id,
    ip = session::ip(),
    user_agent = $req.headers["user-agent"];
  UPDATE $sess.id SET revoked_at = $now, revoke_reason = "rotated";

  RETURN fn::http::ok(200, {
    token_type: "Bearer",
    access_token: $access_token,
    refresh_token: $refresh_token,
    access_expires_at: $new_sess.access_expires_at,
    refresh_expires_at: $new_sess.refresh_expires_at,
    expires_in: 900
  });
};

DEFINE FUNCTION OVERWRITE fn::api::auth_logout($req: object) -> object {
  LET $ctx = $req.context.ctx;
  LET $body = IF type::is_object($req.body) { $req.body } ELSE { {} };
  LET $all = IF $body.all = true { true } ELSE { false };
  LET $now = time::now();

  LET $revoked = IF $all {
    (UPDATE auth_session SET revoked_at = $now, revoke_reason = "logout_all"
      WHERE user = $ctx.user_id AND revoked_at = NONE RETURN BEFORE)
  } ELSE {
    (UPDATE $ctx.session_id SET revoked_at = $now, revoke_reason = "logout"
      WHERE revoked_at = NONE RETURN BEFORE)
  };

  RETURN fn::http::ok(200, {
    logged_out: true,
    scope: IF $all { "all" } ELSE { "current" },
    revoked_sessions: array::len($revoked),
    logged_out_at: $now
  });
};

DEFINE FUNCTION OVERWRITE fn::api::auth_me($req: object) -> object {
  LET $ctx = $req.context.ctx;
  LET $user = SELECT id, username, name, active, tenant, group, node, created_at
    FROM ONLY $ctx.user_id;
  LET $sess_info = IF $ctx.session_id != NONE {
    SELECT id, created_at, access_expires_at, refresh_expires_at, rotated_from, ip, user_agent
      FROM ONLY $ctx.session_id
  } ELSE {
    NONE
  };
  RETURN fn::http::ok(200, {
    context: $ctx,
    user: $user,
    session: $sess_info
  });
};