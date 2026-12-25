-- framework/surql/40_api_services_auth.surql
-- Protected identity inspection for a native RECORD access session.
-- SIGNUP / SIGNIN / refresh / revoke / invalidate are handled by the JS SDK,
-- not by custom API routes or application-owned session tables.

DEFINE FUNCTION OVERWRITE fn::api::auth_me($req: object) -> object {
  LET $ctx = $req.context.ctx;
  LET $user = SELECT id, username, name, active, tenant, group, node, created_at
    FROM ONLY $ctx.user_id;
  RETURN fn::http::ok(200, {
    context: $ctx,
    user: fn::field::project($ctx, "app_user", $user),
    routes: fn::route::manifest($ctx)
  });
};
