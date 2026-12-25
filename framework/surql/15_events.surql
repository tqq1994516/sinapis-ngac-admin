-- framework/surql/15_events.surql
-- Synchronous, transactional invariants and change timelines.
-- Authorization-critical work deliberately does not use ASYNC: API success means
-- the object node, governance edge, cleanup and timeline are already committed.

-- Synchronous invalidation is deliberately narrower than the change history:
-- only ASSIGN topology and structural user/UA/PC changes invalidate user closures.
-- ASSOC/PROHIBIT changes do not bump the generation because decisions read them live.
DEFINE FUNCTION OVERWRITE fn::authz_cache::bump() -> bool {
  UPDATE authz_cache_state:global SET
    generation = generation + 1,
    updated_at = time::now();
  RETURN true;
};

DEFINE FUNCTION OVERWRITE fn::history::capture($value: object, $event: string, $table: string) -> any {
  LET $is_edge = $table IN ["assign", "assoc", "prohibit"];
  LET $in_id = IF $is_edge { $value.in } ELSE { NONE };
  LET $out_id = IF $is_edge { $value.out } ELSE { NONE };
  LET $in_rec = IF $is_edge { SELECT * FROM ONLY $in_id } ELSE { NONE };
  LET $out_rec = IF $is_edge { SELECT * FROM ONLY $out_id } ELSE { NONE };

  -- Cross-tenant/group policy is audited only by the shared group or platform
  -- administrator. A tenant is exposed only when both endpoints share it.
  LET $tenant = IF $is_edge {
    IF $in_rec.tenant != NONE AND $in_rec.tenant = $out_rec.tenant {
      $in_rec.tenant
    } ELSE {
      NONE
    }
  } ELSE {
    $value.tenant
  };
  LET $group = IF $is_edge {
    IF $in_rec.group != NONE { $in_rec.group } ELSE { $out_rec.group }
  } ELSE {
    $value.group
  };
  LET $actor = IF $auth != NONE { $auth.user } ELSE { NONE };

  RETURN CREATE ONLY change_event SET
    target = $value.id,
    table_name = $table,
    action = $event,
    at = time::now(),
    actor = $actor,
    tenant = $tenant,
    group = $group;
};

-- Resource creation needs only the resource row and a preallocated object ID.
-- The paired node and its lightweight object -> OA edge are automatic.
DEFINE EVENT OVERWRITE resource_bootstrap ON resource
  WHEN $event = "CREATE"
  THEN {
    LET $resource_id = $after.id;
    LET $object_id = $after.node;
    LET $oa_id = $after.oa;
    LET $oa = SELECT * FROM ONLY $oa_id;
    IF $oa = NONE OR $oa.kind != "oa" {
      THROW "resource.oa must reference an existing OA";
    };
    LET $existing = SELECT * FROM ONLY $object_id;
    IF $existing != NONE {
      THROW "resource object node already exists";
    };
    CREATE ONLY $object_id SET
      kind = "object",
      name = $after.title,
      tenant = $after.tenant,
      group = $after.group,
      sensitive = $oa.sensitive,
      resource = $resource_id,
      attrs = { resource_kind: $after.kind },
      created_at = time::now();
    RELATE $object_id->govern->$oa_id;
  };

-- The API updates only the resource. Object-node projection and (if enabled by
-- a future API) OA re-governance stay consistent inside the same transaction.
DEFINE EVENT OVERWRITE resource_sync_node ON resource
  WHEN $event = "UPDATE" AND (
    $before.title != $after.title OR
    $before.kind != $after.kind OR
    $before.oa != $after.oa
  )
  THEN {
    LET $object_id = $after.node;
    LET $oa_id = $after.oa;
    LET $oa = SELECT * FROM ONLY $oa_id;
    IF $oa = NONE OR $oa.kind != "oa" {
      THROW "resource.oa must reference an existing OA";
    };
    IF $before.oa != $after.oa {
      DELETE govern WHERE in = $object_id;
      RELATE $object_id->govern->$oa_id;
    };
    UPDATE $object_id SET
      name = $after.title,
      tenant = $after.tenant,
      group = $after.group,
      sensitive = $oa.sensitive,
      attrs.resource_kind = $after.kind,
      updated_at = time::now();
  };

-- Deleting a resource remains one API statement. The event removes policy
-- incidents first, then the lightweight edge and paired object node.
DEFINE EVENT OVERWRITE resource_cleanup ON resource
  WHEN $event = "DELETE"
  THEN {
    LET $object_id = $before.node;
    DELETE assign WHERE in = $object_id OR out = $object_id;
    DELETE assoc WHERE in = $object_id OR out = $object_id;
    DELETE prohibit WHERE in = $object_id OR out = $object_id;
    DELETE govern WHERE in = $object_id OR out = $object_id;
    DELETE $object_id;
  };

-- Lightweight relations intentionally cannot have events. Their lifetime is
-- covered by the paired resource/node timelines above.
DEFINE EVENT OVERWRITE resource_change_event ON resource
  WHEN $event = "CREATE" OR $event = "UPDATE" OR $event = "DELETE"
  THEN {
    fn::history::capture($value, $event, "resource");
  };

DEFINE EVENT OVERWRITE node_change_event ON node
  WHEN $event = "CREATE" OR $event = "UPDATE" OR $event = "DELETE"
  THEN {
    fn::history::capture($value, $event, "node");
    -- Ordinary name/scope projections do not affect membership. Deleting a
    -- user/UA/PC, or changing its structural kind, must invalidate immediately.
    IF ($event = "DELETE" AND $before.kind IN ["user", "ua", "pc"])
      OR ($event = "UPDATE" AND $before.kind != $after.kind
        AND ($before.kind IN ["user", "ua", "pc"] OR $after.kind IN ["user", "ua", "pc"])) {
      fn::authz_cache::bump();
    };
  };

DEFINE EVENT OVERWRITE assign_change_event ON assign
  WHEN $event = "CREATE" OR $event = "UPDATE" OR $event = "DELETE"
  THEN {
    fn::history::capture($value, $event, "assign");
    fn::authz_cache::bump();
  };

DEFINE EVENT OVERWRITE assoc_change_event ON assoc
  WHEN $event = "CREATE" OR $event = "UPDATE" OR $event = "DELETE"
  THEN {
    fn::history::capture($value, $event, "assoc");
  };

DEFINE EVENT OVERWRITE prohibit_change_event ON prohibit
  WHEN $event = "CREATE" OR $event = "UPDATE" OR $event = "DELETE"
  THEN {
    fn::history::capture($value, $event, "prohibit");
  };
