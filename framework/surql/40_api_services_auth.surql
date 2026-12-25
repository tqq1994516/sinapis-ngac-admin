-- framework/surql/40_api_services_auth.surql
-- Protected identity inspection and account-level logout for native RECORD access.
-- SIGNUP / SIGNIN / refresh / refresh-grant revoke / local invalidate remain in
-- the JS SDK; this API only changes database-side login and jti revocation state.

DEFINE FUNCTION OVERWRITE fn::api::auth_me($req: object) -> object {
  LET $ctx = $req.context.ctx;
  LET $user = SELECT id, username, name, active, login_state, last_login_at, tenant, group, node, created_at
    FROM ONLY $ctx.user_id;
  RETURN fn::http::ok(200, {
    context: $ctx,
    user: fn::field::project($ctx, "app_user", $user),
    routes: fn::route::manifest($ctx)
  });
};

-- Account-level logout: revoke every unexpired native access-token jti known for
-- this user and mark the account offline. A fresh password SIGNIN can reactivate
-- the account, but revoked jtis remain unusable. The JS SDK subsequently revokes
-- the current refresh grant and clears its local connection.
DEFINE FUNCTION OVERWRITE fn::api::auth_logout($req: object) -> object {
  LET $ctx = $req.context.ctx;
  LET $user = SELECT id, login_state, auth_tokens FROM ONLY $ctx.user_id;
  IF $user = NONE {
    RETURN fn::http::error(404, "user_not_found", "User does not exist", {});
  };
  LET $tokens = array::filter($user.auth_tokens ?? [], |$t| $t.exp > time::unix());
  LET $revoked = array::map($tokens, |$t| { jti: $t.jti, exp: $t.exp, revoked: true });
  UPDATE $user.id SET login_state = "offline", auth_tokens = $revoked;
  RETURN fn::http::ok(200, {
    logged_out: true,
    revoked_tokens: array::len($revoked),
    scope: "account"
  });
};
