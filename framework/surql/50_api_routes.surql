-- framework/surql/50_api_routes.surql
-- HTTP endpoints exposed via DEFINE API.
-- Public URL prefix: /api/ngac/main/<route>
-- All business endpoints are protected by fn::mw::auth, which resolves the opaque access
-- token and injects $request.context.ctx for the service function.

-- ---------------------------------------------------------------------------
-- Public endpoints
-- ---------------------------------------------------------------------------
DEFINE API OVERWRITE '/health'
  FOR any
  PERMISSIONS FULL
  FOR get
    MIDDLEWARE api::res::body('json')
    PERMISSIONS FULL
    THEN {
      {
        status: 200,
        body: { ok: true, data: { service: "surreal-ngac-auth", healthy: true } }
      }
    };

DEFINE API OVERWRITE '/auth/login'
  FOR any
  PERMISSIONS FULL
  FOR post
    MIDDLEWARE api::req::body('json'), api::res::body('json')
    PERMISSIONS FULL
    THEN {
      fn::api::auth_login($request)
    };

DEFINE API OVERWRITE '/auth/refresh'
  FOR any
  PERMISSIONS FULL
  FOR post
    MIDDLEWARE api::req::body('json'), api::res::body('json')
    PERMISSIONS FULL
    THEN {
      fn::api::auth_refresh($request)
    };

-- ---------------------------------------------------------------------------
-- Protected authentication/session endpoints
-- ---------------------------------------------------------------------------
DEFINE API OVERWRITE '/auth/logout'
  FOR any
  PERMISSIONS FULL
  FOR post
    MIDDLEWARE api::req::body('json'), api::res::body('json'), fn::mw::auth()
    PERMISSIONS FULL
    THEN {
      fn::api::auth_logout($request)
    };

DEFINE API OVERWRITE '/auth/me'
  FOR any
  PERMISSIONS FULL
  FOR get
    MIDDLEWARE api::res::body('json'), fn::mw::auth()
    PERMISSIONS FULL
    THEN {
      fn::api::auth_me($request)
    };

-- ---------------------------------------------------------------------------
-- NGAC decision, audit and graph inspection
-- ---------------------------------------------------------------------------
DEFINE API OVERWRITE '/ngac/check'
  FOR any
  PERMISSIONS FULL
  FOR post
    MIDDLEWARE api::req::body('json'), api::res::body('json'), fn::mw::auth()
    PERMISSIONS FULL
    THEN {
      fn::api::ngac_check($request)
    };

DEFINE API OVERWRITE '/ngac/explain'
  FOR any
  PERMISSIONS FULL
  FOR post
    MIDDLEWARE api::req::body('json'), api::res::body('json'), fn::mw::auth()
    PERMISSIONS FULL
    THEN {
      fn::api::ngac_explain($request)
    };

DEFINE API OVERWRITE '/ngac/graph'
  FOR any
  PERMISSIONS FULL
  FOR get
    MIDDLEWARE api::res::body('json'), fn::mw::auth()
    PERMISSIONS FULL
    THEN {
      fn::api::ngac_graph($request)
    };

-- ---------------------------------------------------------------------------
-- NGAC node CRUD
-- ---------------------------------------------------------------------------
DEFINE API OVERWRITE '/ngac/nodes'
  FOR any
  PERMISSIONS FULL
  FOR get
    MIDDLEWARE api::res::body('json'), fn::mw::auth()
    PERMISSIONS FULL
    THEN {
      fn::api::node_list($request)
    }
  FOR post
    MIDDLEWARE api::req::body('json'), api::res::body('json'), fn::mw::auth()
    PERMISSIONS FULL
    THEN {
      fn::api::node_create($request)
    };

DEFINE API OVERWRITE '/ngac/nodes/:id'
  FOR any
  PERMISSIONS FULL
  FOR get
    MIDDLEWARE api::res::body('json'), fn::mw::auth()
    PERMISSIONS FULL
    THEN {
      fn::api::node_get($request)
    }
  FOR patch
    MIDDLEWARE api::req::body('json'), api::res::body('json'), fn::mw::auth()
    PERMISSIONS FULL
    THEN {
      fn::api::node_update($request)
    }
  FOR delete
    MIDDLEWARE api::res::body('json'), fn::mw::auth()
    PERMISSIONS FULL
    THEN {
      fn::api::node_delete($request)
    };

-- ---------------------------------------------------------------------------
-- NGAC ASSIGN edge CRUD
-- ---------------------------------------------------------------------------
DEFINE API OVERWRITE '/ngac/assign'
  FOR any
  PERMISSIONS FULL
  FOR post
    MIDDLEWARE api::req::body('json'), api::res::body('json'), fn::mw::auth()
    PERMISSIONS FULL
    THEN {
      fn::api::assign_create($request)
    };

DEFINE API OVERWRITE '/ngac/assign/:id'
  FOR any
  PERMISSIONS FULL
  FOR delete
    MIDDLEWARE api::res::body('json'), fn::mw::auth()
    PERMISSIONS FULL
    THEN {
      fn::api::assign_delete($request)
    };

-- ---------------------------------------------------------------------------
-- NGAC ASSOC edge CRUD
-- ---------------------------------------------------------------------------
DEFINE API OVERWRITE '/ngac/assoc'
  FOR any
  PERMISSIONS FULL
  FOR post
    MIDDLEWARE api::req::body('json'), api::res::body('json'), fn::mw::auth()
    PERMISSIONS FULL
    THEN {
      fn::api::assoc_create($request)
    };

DEFINE API OVERWRITE '/ngac/assoc/:id'
  FOR any
  PERMISSIONS FULL
  FOR delete
    MIDDLEWARE api::res::body('json'), fn::mw::auth()
    PERMISSIONS FULL
    THEN {
      fn::api::assoc_delete($request)
    };

-- ---------------------------------------------------------------------------
-- NGAC PROHIBIT edge CRUD
-- ---------------------------------------------------------------------------
DEFINE API OVERWRITE '/ngac/prohibit'
  FOR any
  PERMISSIONS FULL
  FOR post
    MIDDLEWARE api::req::body('json'), api::res::body('json'), fn::mw::auth()
    PERMISSIONS FULL
    THEN {
      fn::api::prohibit_create($request)
    };

DEFINE API OVERWRITE '/ngac/prohibit/:id'
  FOR any
  PERMISSIONS FULL
  FOR delete
    MIDDLEWARE api::res::body('json'), fn::mw::auth()
    PERMISSIONS FULL
    THEN {
      fn::api::prohibit_delete($request)
    };

-- ---------------------------------------------------------------------------
-- Business resource CRUD
-- ---------------------------------------------------------------------------
DEFINE API OVERWRITE '/resources'
  FOR any
  PERMISSIONS FULL
  FOR get
    MIDDLEWARE api::res::body('json'), fn::mw::auth()
    PERMISSIONS FULL
    THEN {
      fn::api::resource_list($request)
    }
  FOR post
    MIDDLEWARE api::req::body('json'), api::res::body('json'), fn::mw::auth()
    PERMISSIONS FULL
    THEN {
      fn::api::resource_create($request)
    };

DEFINE API OVERWRITE '/resources/:id'
  FOR any
  PERMISSIONS FULL
  FOR get
    MIDDLEWARE api::res::body('json'), fn::mw::auth()
    PERMISSIONS FULL
    THEN {
      fn::api::resource_get($request)
    }
  FOR patch
    MIDDLEWARE api::req::body('json'), api::res::body('json'), fn::mw::auth()
    PERMISSIONS FULL
    THEN {
      fn::api::resource_update($request)
    }
  FOR delete
    MIDDLEWARE api::res::body('json'), fn::mw::auth()
    PERMISSIONS FULL
    THEN {
      fn::api::resource_delete($request)
    };

-- ---------------------------------------------------------------------------
-- Administration (tenants / groups / users / session cleanup)
-- ---------------------------------------------------------------------------
DEFINE API OVERWRITE '/admin/groups'
  FOR any
  PERMISSIONS FULL
  FOR post
    MIDDLEWARE api::req::body('json'), api::res::body('json'), fn::mw::auth()
    PERMISSIONS FULL
    THEN {
      fn::api::group_create($request)
    };

DEFINE API OVERWRITE '/admin/tenants'
  FOR any
  PERMISSIONS FULL
  FOR get
    MIDDLEWARE api::res::body('json'), fn::mw::auth()
    PERMISSIONS FULL
    THEN {
      fn::api::tenant_list($request)
    }
  FOR post
    MIDDLEWARE api::req::body('json'), api::res::body('json'), fn::mw::auth()
    PERMISSIONS FULL
    THEN {
      fn::api::tenant_create($request)
    };

DEFINE API OVERWRITE '/admin/users'
  FOR any
  PERMISSIONS FULL
  FOR post
    MIDDLEWARE api::req::body('json'), api::res::body('json'), fn::mw::auth()
    PERMISSIONS FULL
    THEN {
      fn::api::user_create($request)
    };

DEFINE API OVERWRITE '/admin/sessions/purge'
  FOR any
  PERMISSIONS FULL
  FOR post
    MIDDLEWARE api::res::body('json'), fn::mw::auth()
    PERMISSIONS FULL
    THEN {
      fn::api::session_purge($request)
    };