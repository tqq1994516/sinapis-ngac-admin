-- framework/surql/50_api_routes.surql
-- HTTP endpoints exposed via DEFINE API.
-- Public URL prefix: /api/ngac/main/<route>
-- Protected business endpoints use fn::mw::auth, which trusts the native session
-- identity in $auth and injects its linked account into $request.context.ctx.

-- ---------------------------------------------------------------------------
-- Database-wide API middleware
--   Timeout applies to every endpoint that does not override it; the CORS
--   headers make the static frontend able to call the instance directly.
--   Endpoint-level MIDDLEWARE (see each DEFINE API) runs on top of this.
-- ---------------------------------------------------------------------------
DEFINE CONFIG OVERWRITE API
  MIDDLEWARE
    api::timeout(15s),
    api::res::headers({
      'Access-Control-Allow-Origin': '*',
      'Access-Control-Allow-Headers': 'authorization, content-type, surreal-ns, surreal-db',
      'Access-Control-Allow-Methods': 'GET, POST, PUT, PATCH, DELETE, OPTIONS'
    });

-- ---------------------------------------------------------------------------
-- Public endpoints
-- ---------------------------------------------------------------------------
DEFINE API OVERWRITE '/health'
  FOR any
  PERMISSIONS FULL
  FOR get
    MIDDLEWARE api::res::body('json')
    PERMISSIONS WHERE fn::route::allow('api:get:/health')
    THEN {
      {
        status: 200,
        body: { ok: true, data: { service: "surreal-ngac-auth", healthy: true } }
      }
    };

-- ---------------------------------------------------------------------------
-- Protected identity endpoint. Authentication itself is native SDK functionality.
-- ---------------------------------------------------------------------------
DEFINE API OVERWRITE '/auth/me'
  FOR any
  PERMISSIONS FULL
  FOR get
    MIDDLEWARE api::res::body('json'), fn::mw::auth()
    PERMISSIONS WHERE fn::route::allow('api:get:/auth/me')
    THEN {
      fn::api::auth_me($request)
    };

DEFINE API OVERWRITE '/auth/sessions'
  FOR any
  PERMISSIONS FULL
  FOR get
    MIDDLEWARE api::res::body('json'), fn::mw::auth()
    PERMISSIONS WHERE fn::route::allow('api:get:/auth/sessions')
    THEN {
      fn::api::auth_sessions($request)
    };

DEFINE API OVERWRITE '/auth/logout'
  FOR any
  PERMISSIONS FULL
  FOR post
    MIDDLEWARE api::res::body('json'), fn::mw::auth()
    PERMISSIONS WHERE fn::route::allow('api:post:/auth/logout')
    THEN {
      fn::api::auth_logout($request)
    };

DEFINE API OVERWRITE '/auth/logout-all'
  FOR any
  PERMISSIONS FULL
  FOR post
    MIDDLEWARE api::res::body('json'), fn::mw::auth()
    PERMISSIONS WHERE fn::route::allow('api:post:/auth/logout-all')
    THEN {
      fn::api::auth_logout_all($request)
    };

-- ---------------------------------------------------------------------------
-- NGAC decision, audit and graph inspection
-- ---------------------------------------------------------------------------
DEFINE API OVERWRITE '/ngac/check'
  FOR any
  PERMISSIONS FULL
  FOR post
    MIDDLEWARE api::req::body('json'), api::res::body('json'), fn::mw::auth()
    PERMISSIONS WHERE fn::route::allow('api:post:/ngac/check')
    THEN {
      fn::api::ngac_check($request)
    };

DEFINE API OVERWRITE '/ngac/explain'
  FOR any
  PERMISSIONS FULL
  FOR post
    MIDDLEWARE api::req::body('json'), api::res::body('json'), fn::mw::auth()
    PERMISSIONS WHERE fn::route::allow('api:post:/ngac/explain')
    THEN {
      fn::api::ngac_explain($request)
    };

DEFINE API OVERWRITE '/ngac/graph'
  FOR any
  PERMISSIONS FULL
  FOR get
    MIDDLEWARE api::res::body('json'), fn::mw::auth()
    PERMISSIONS WHERE fn::route::allow('api:get:/ngac/graph')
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
    PERMISSIONS WHERE fn::route::allow('api:get:/ngac/nodes')
    THEN {
      fn::api::node_list($request)
    }
  FOR post
    MIDDLEWARE api::req::body('json'), api::res::body('json'), fn::mw::auth()
    PERMISSIONS WHERE fn::route::allow('api:post:/ngac/nodes')
    THEN {
      fn::api::node_create($request)
    };

DEFINE API OVERWRITE '/ngac/nodes/:id'
  FOR any
  PERMISSIONS FULL
  FOR get
    MIDDLEWARE api::res::body('json'), fn::mw::auth()
    PERMISSIONS WHERE fn::route::allow('api:get:/ngac/nodes/:id')
    THEN {
      fn::api::node_get($request)
    }
  FOR patch
    MIDDLEWARE api::req::body('json'), api::res::body('json'), fn::mw::auth()
    PERMISSIONS WHERE fn::route::allow('api:patch:/ngac/nodes/:id')
    THEN {
      fn::api::node_update($request)
    }
  FOR delete
    MIDDLEWARE api::res::body('json'), fn::mw::auth()
    PERMISSIONS WHERE fn::route::allow('api:delete:/ngac/nodes/:id')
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
    PERMISSIONS WHERE fn::route::allow('api:post:/ngac/assign')
    THEN {
      fn::api::assign_create($request)
    };

DEFINE API OVERWRITE '/ngac/assign/:id'
  FOR any
  PERMISSIONS FULL
  FOR delete
    MIDDLEWARE api::res::body('json'), fn::mw::auth()
    PERMISSIONS WHERE fn::route::allow('api:delete:/ngac/assign/:id')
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
    PERMISSIONS WHERE fn::route::allow('api:post:/ngac/assoc')
    THEN {
      fn::api::assoc_create($request)
    };

DEFINE API OVERWRITE '/ngac/assoc/:id'
  FOR any
  PERMISSIONS FULL
  FOR delete
    MIDDLEWARE api::res::body('json'), fn::mw::auth()
    PERMISSIONS WHERE fn::route::allow('api:delete:/ngac/assoc/:id')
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
    PERMISSIONS WHERE fn::route::allow('api:post:/ngac/prohibit')
    THEN {
      fn::api::prohibit_create($request)
    };

DEFINE API OVERWRITE '/ngac/prohibit/:id'
  FOR any
  PERMISSIONS FULL
  FOR delete
    MIDDLEWARE api::res::body('json'), fn::mw::auth()
    PERMISSIONS WHERE fn::route::allow('api:delete:/ngac/prohibit/:id')
    THEN {
      fn::api::prohibit_delete($request)
    };

-- ---------------------------------------------------------------------------
-- Versioned record history (27 API routes in total after tag routes)
-- ---------------------------------------------------------------------------
DEFINE API OVERWRITE '/history/:table/:id'
  FOR any
  PERMISSIONS FULL
  FOR get
    MIDDLEWARE api::res::body('json'), fn::mw::auth()
    PERMISSIONS WHERE fn::route::allow('api:get:/history/:table/:id')
    THEN {
      fn::api::history($request)
    };

-- ---------------------------------------------------------------------------
-- Business resource CRUD
-- ---------------------------------------------------------------------------
DEFINE API OVERWRITE '/resources'
  FOR any
  PERMISSIONS FULL
  FOR get
    MIDDLEWARE api::res::body('json'), fn::mw::auth()
    PERMISSIONS WHERE fn::route::allow('api:get:/resources')
    THEN {
      fn::api::resource_list($request)
    }
  FOR post
    MIDDLEWARE api::req::body('json'), api::res::body('json'), fn::mw::auth()
    PERMISSIONS WHERE fn::route::allow('api:post:/resources')
    THEN {
      fn::api::resource_create($request)
    };

DEFINE API OVERWRITE '/search'
  FOR any
  PERMISSIONS FULL
  FOR get
    MIDDLEWARE api::res::body('json'), fn::mw::auth()
    PERMISSIONS WHERE fn::route::allow('api:get:/search')
    THEN {
      fn::api::search($request)
    };

DEFINE API OVERWRITE '/resources/:id'
  FOR any
  PERMISSIONS FULL
  FOR get
    MIDDLEWARE api::res::body('json'), fn::mw::auth()
    PERMISSIONS WHERE fn::route::allow('api:get:/resources/:id')
    THEN {
      fn::api::resource_get($request)
    }
  FOR patch
    MIDDLEWARE api::req::body('json'), api::res::body('json'), fn::mw::auth()
    PERMISSIONS WHERE fn::route::allow('api:patch:/resources/:id')
    THEN {
      fn::api::resource_update($request)
    }
  FOR delete
    MIDDLEWARE api::res::body('json'), fn::mw::auth()
    PERMISSIONS WHERE fn::route::allow('api:delete:/resources/:id')
    THEN {
      fn::api::resource_delete($request)
    };

-- ---------------------------------------------------------------------------
-- Typed tag registry, entity values, interfaces and selector queries
-- ---------------------------------------------------------------------------
DEFINE API OVERWRITE '/tags/types'
  FOR any
  PERMISSIONS FULL
  FOR get
    MIDDLEWARE api::res::body('json'), fn::mw::auth()
    PERMISSIONS WHERE fn::route::allow('api:get:/tags/types')
    THEN {
      fn::api::tag_type_list($request)
    }
  FOR post
    MIDDLEWARE api::req::body('json'), api::res::body('json'), fn::mw::auth()
    PERMISSIONS WHERE fn::route::allow('api:post:/tags/types')
    THEN {
      fn::api::tag_type_create($request)
    };

-- Type lifecycle. DELETE deliberately has no destructive implementation.
DEFINE API OVERWRITE '/tags/types/:id'
  FOR any
  PERMISSIONS FULL
  FOR get
    MIDDLEWARE api::res::body('json'), fn::mw::auth()
    PERMISSIONS WHERE fn::route::allow('api:get:/tags/types/:id')
    THEN {
      fn::api::tag_type_get($request)
    }
  FOR delete
    MIDDLEWARE api::res::body('json'), fn::mw::auth()
    PERMISSIONS WHERE fn::route::allow('api:delete:/tags/types/:id')
    THEN {
      fn::api::tag_type_delete($request)
    };

DEFINE API OVERWRITE '/tags/types/:id/deprecate'
  FOR any
  PERMISSIONS FULL
  FOR post
    MIDDLEWARE api::req::body('json'), api::res::body('json'), fn::mw::auth()
    PERMISSIONS WHERE fn::route::allow('api:post:/tags/types/:id/deprecate')
    THEN {
      fn::api::tag_type_deprecate($request)
    };

DEFINE API OVERWRITE '/tags/types/:id/migrate'
  FOR any
  PERMISSIONS FULL
  FOR get
    MIDDLEWARE api::res::body('json'), fn::mw::auth()
    PERMISSIONS WHERE fn::route::allow('api:get:/tags/types/:id/migrate')
    THEN {
      fn::api::tag_type_migration_list($request)
    }
  FOR post
    MIDDLEWARE api::req::body('json'), api::res::body('json'), fn::mw::auth()
    PERMISSIONS WHERE fn::route::allow('api:post:/tags/types/:id/migrate')
    THEN {
      fn::api::tag_type_migrate($request)
    };

DEFINE API OVERWRITE '/tags/definitions'
  FOR any
  PERMISSIONS FULL
  FOR get
    MIDDLEWARE api::res::body('json'), fn::mw::auth()
    PERMISSIONS WHERE fn::route::allow('api:get:/tags/definitions')
    THEN {
      fn::api::tag_def_list($request)
    }
  FOR post
    MIDDLEWARE api::req::body('json'), api::res::body('json'), fn::mw::auth()
    PERMISSIONS WHERE fn::route::allow('api:post:/tags/definitions')
    THEN {
      fn::api::tag_def_create($request)
    };

DEFINE API OVERWRITE '/tags/interfaces'
  FOR any
  PERMISSIONS FULL
  FOR get
    MIDDLEWARE api::res::body('json'), fn::mw::auth()
    PERMISSIONS WHERE fn::route::allow('api:get:/tags/interfaces')
    THEN {
      fn::api::tag_interface_list($request)
    }
  FOR post
    MIDDLEWARE api::req::body('json'), api::res::body('json'), fn::mw::auth()
    PERMISSIONS WHERE fn::route::allow('api:post:/tags/interfaces')
    THEN {
      fn::api::tag_interface_create($request)
    };

DEFINE API OVERWRITE '/tags/entity/:table/:id'
  FOR any
  PERMISSIONS FULL
  FOR get
    MIDDLEWARE api::res::body('json'), fn::mw::auth()
    PERMISSIONS WHERE fn::route::allow('api:get:/tags/entity/:table/:id')
    THEN {
      fn::api::tag_entity_get($request)
    };

DEFINE API OVERWRITE '/tags/entity/:table/:id/:key'
  FOR any
  PERMISSIONS FULL
  FOR put
    MIDDLEWARE api::req::body('json'), api::res::body('json'), fn::mw::auth()
    PERMISSIONS WHERE fn::route::allow('api:put:/tags/entity/:table/:id/:key')
    THEN {
      fn::api::tag_entity_put($request)
    }
  FOR delete
    MIDDLEWARE api::res::body('json'), fn::mw::auth()
    PERMISSIONS WHERE fn::route::allow('api:delete:/tags/entity/:table/:id/:key')
    THEN {
      fn::api::tag_entity_delete($request)
    };

DEFINE API OVERWRITE '/tags/entity/:table/:id/interface'
  FOR any
  PERMISSIONS FULL
  FOR post
    MIDDLEWARE api::req::body('json'), api::res::body('json'), fn::mw::auth()
    PERMISSIONS WHERE fn::route::allow('api:post:/tags/entity/:table/:id/interface')
    THEN {
      fn::api::tag_interface_attach($request)
    };

DEFINE API OVERWRITE '/tags/entity/:table/:id/interface/:interface'
  FOR any
  PERMISSIONS FULL
  FOR delete
    MIDDLEWARE api::res::body('json'), fn::mw::auth()
    PERMISSIONS WHERE fn::route::allow('api:delete:/tags/entity/:table/:id/interface/:interface')
    THEN {
      fn::api::tag_interface_detach($request)
    };

DEFINE API OVERWRITE '/tags/query'
  FOR any
  PERMISSIONS FULL
  FOR post
    MIDDLEWARE api::req::body('json'), api::res::body('json'), fn::mw::auth()
    PERMISSIONS WHERE fn::route::allow('api:post:/tags/query')
    THEN {
      fn::api::tag_query($request)
    };

-- ---------------------------------------------------------------------------
-- Administration (tenants / groups / users)
-- ---------------------------------------------------------------------------
DEFINE API OVERWRITE '/admin/groups'
  FOR any
  PERMISSIONS FULL
  FOR post
    MIDDLEWARE api::req::body('json'), api::res::body('json'), fn::mw::auth()
    PERMISSIONS WHERE fn::route::allow('api:post:/admin/groups')
    THEN {
      fn::api::group_create($request)
    };

DEFINE API OVERWRITE '/admin/tenants'
  FOR any
  PERMISSIONS FULL
  FOR get
    MIDDLEWARE api::res::body('json'), fn::mw::auth()
    PERMISSIONS WHERE fn::route::allow('api:get:/admin/tenants')
    THEN {
      fn::api::tenant_list($request)
    }
  FOR post
    MIDDLEWARE api::req::body('json'), api::res::body('json'), fn::mw::auth()
    PERMISSIONS WHERE fn::route::allow('api:post:/admin/tenants')
    THEN {
      fn::api::tenant_create($request)
    };

DEFINE API OVERWRITE '/admin/users'
  FOR any
  PERMISSIONS FULL
  FOR post
    MIDDLEWARE api::req::body('json'), api::res::body('json'), fn::mw::auth()
    PERMISSIONS WHERE fn::route::allow('api:post:/admin/users')
    THEN {
      fn::api::user_create($request)
    };

-- ---------------------------------------------------------------------------
-- Administration (native type / DEFINE TYPE request queue)
-- Filing is open to platform, tenant and group administrators; only the platform
-- administrator may approve. Requests carry a structured spec. Approval
-- synchronously calls the mandatory ext::ngac_ddl database EDITOR proxy and writes an
-- applied/failed receipt.
-- ---------------------------------------------------------------------------
DEFINE API OVERWRITE '/admin/types/requests'
  FOR any
  PERMISSIONS FULL
  FOR get
    MIDDLEWARE api::res::body('json'), fn::mw::auth()
    PERMISSIONS WHERE fn::route::allow('api:get:/admin/types/requests')
    THEN {
      fn::ddl::list($request.context.ctx, IF type::is_string($request.query.status) { string::trim($request.query.status) } ELSE { "" })
    }
  FOR post
    MIDDLEWARE api::req::body('json'), api::res::body('json'), fn::mw::auth()
    PERMISSIONS WHERE fn::route::allow('api:post:/admin/types/requests')
    THEN {
      fn::ddl::request($request.context.ctx, $request.body)
    };

DEFINE API OVERWRITE '/admin/types/requests/:id/approve'
  FOR any
  PERMISSIONS FULL
  FOR post
    MIDDLEWARE api::req::body('json'), api::res::body('json'), fn::mw::auth()
    PERMISSIONS WHERE fn::route::allow('api:post:/admin/types/requests/:id/approve')
    THEN {
      fn::ddl::decide($request.context.ctx, $request.params.id, "approve", $request.body.note)
    };

DEFINE API OVERWRITE '/admin/types/requests/:id/reject'
  FOR any
  PERMISSIONS FULL
  FOR post
    MIDDLEWARE api::req::body('json'), api::res::body('json'), fn::mw::auth()
    PERMISSIONS WHERE fn::route::allow('api:post:/admin/types/requests/:id/reject')
    THEN {
      fn::ddl::decide($request.context.ctx, $request.params.id, "reject", $request.body.note)
    };
