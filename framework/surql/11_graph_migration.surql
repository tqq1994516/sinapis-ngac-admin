-- framework/surql/11_graph_migration.surql
-- Idempotent in-place migration from property-bearing resource-governance ASSIGN
-- edges to canonical lightweight GOVERN edges. Runs before events are installed.

FOR $res IN (SELECT id, node, oa FROM resource WHERE node != NONE AND oa != NONE) {
  LET $object_id = $res.node;
  LET $oa_id = $res.oa;
  RELATE $object_id->govern->$oa_id;
  DELETE assign WHERE in = $object_id AND out = $oa_id
    AND reason = "resource governance";
};

-- Re-writing existing REFERENCE fields populates backlink caches after an
-- in-place schema upgrade. Fresh installations simply repeat the same links.
UPDATE resource SET node = node, oa = oa;
UPDATE app_user SET node = node;
UPDATE node SET resource = resource;
