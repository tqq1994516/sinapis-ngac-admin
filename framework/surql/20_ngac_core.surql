-- framework/surql/20_ngac_core.surql
-- NGAC policy-graph primitives and decision engine.
--
-- Model summary:
--   assign:   child -> parent (user -> UA, UA -> UA, OA -> OA, object -> OA, node -> PC)
--   assoc:    UA -> OA, carries ops
--   prohibit: user|UA -> OA|object, carries ops; active prohibition overrides every allow
--
-- Decision follows NGAC / PReview Definition 1:
--   For (user, op, object) to be allowed, active associations for `op` whose tail UA is
--   reachable from the user and whose head OA is reachable from the object must together
--   cover EVERY PC reachable from the object.
--
-- All closures are breadth-first with a visited set and a hard depth bound. They do NOT
-- enumerate paths (no `.{..}`), so DAG fan-out cannot cause exponential path explosion.

-- Database-wide constants. One definition, read by functions and by validation code,
-- so the op vocabulary and the nesting bound cannot drift between files.
DEFINE PARAM OVERWRITE $ngac_ops VALUE ["read", "write", "delete", "manage"];
DEFINE PARAM OVERWRITE $max_nesting_depth VALUE 16;

DEFINE FUNCTION OVERWRITE fn::ngac::up_rec($frontier: array, $visited: array, $depth: int, $max_depth: int) -> array {
  IF $depth >= $max_depth OR array::len($frontier) = 0 {
    RETURN $visited;
  };
  -- Graph idioms consume INLINE EDGES caches; indexed adjacency remains the
  -- automatic fallback beyond bucket capacity. Classic ASSIGN keeps its finite
  -- validity predicate, while lightweight GOVERN is always active.
  LET $assigned = array::flatten(
    SELECT VALUE ->(assign WHERE until = NONE OR until > time::now())->node
    FROM node WHERE id IN $frontier
  );
  LET $governed = array::flatten(
    SELECT VALUE ->govern->node FROM node WHERE id IN $frontier
  );
  LET $next = array::union($assigned, $governed);
  LET $fresh = array::complement(array::distinct($next), $visited);
  IF array::len($fresh) = 0 {
    RETURN $visited;
  };
  RETURN fn::ngac::up_rec($fresh, array::concat($visited, $fresh), $depth + 1, $max_depth);
};

-- Returns visited nodes INCLUDING $start, following active assign edges upward.
DEFINE FUNCTION OVERWRITE fn::ngac::up($start: record, $max_depth: int) -> array {
  RETURN fn::ngac::up_rec([$start], [$start], 0, $max_depth);
};

-- PCs reachable from a node (including the node itself if it is a PC).
DEFINE FUNCTION OVERWRITE fn::ngac::pcs_of($start: record) -> array {
  IF !record::exists($start) {
    RETURN [];
  };
  LET $closure = fn::ngac::up($start, 32);
  RETURN SELECT VALUE id FROM node WHERE id IN $closure AND kind = "pc";
};

-- Union of PCs reachable from the OA head of each association.
DEFINE FUNCTION OVERWRITE fn::ngac::covered_pcs($assocs: array) -> array {
  IF array::len($assocs) = 0 {
    RETURN [];
  };
  LET $head = $assocs[0];
  LET $rest = $assocs[1..];
  RETURN array::union(fn::ngac::pcs_of($head.out), fn::ngac::covered_pcs($rest));
};

-- True when $attribute is reachable from $user_node via active assign edges.
DEFINE FUNCTION OVERWRITE fn::ngac::is_member($user_node: record, $attribute: record) -> bool {
  IF !record::exists($user_node) OR !record::exists($attribute) {
    RETURN false;
  };
  RETURN $attribute IN fn::ngac::up($user_node, 32);
};

-- Compact decision result used by CRUD handlers and list filters.
-- reason codes:
--   allowed | no_user_node | no_object_node | no_user_attribute | no_object_attribute
--   object_not_governed | prohibition | no_association | pc_not_covered
DEFINE FUNCTION OVERWRITE fn::ngac::check($user_node: record, $object_node: record, $op: string) -> object {
  LET $now = time::now();
  IF !record::exists($user_node) {
    RETURN {
      allowed: false, reason: "no_user_node", op: $op,
      user_node: $user_node, object_node: $object_node,
      user_closure: [], user_attributes: [], user_pcs: [],
      object_closure: [], object_attributes: [], required_pcs: [],
      covered_pcs: [], blocking: []
    };
  };
  IF !record::exists($object_node) {
    RETURN {
      allowed: false, reason: "no_object_node", op: $op,
      user_node: $user_node, object_node: $object_node,
      user_closure: [], user_attributes: [], user_pcs: [],
      object_closure: [], object_attributes: [], required_pcs: [],
      covered_pcs: [], blocking: []
    };
  };

  LET $u_closure = fn::ngac::up($user_node, 32);
  LET $o_closure = fn::ngac::up($object_node, 32);
  LET $user_uas = SELECT VALUE id FROM node WHERE id IN $u_closure AND kind = "ua";
  LET $user_pcs = SELECT VALUE id FROM node WHERE id IN $u_closure AND kind = "pc";
  LET $object_oas = SELECT VALUE id FROM node WHERE id IN $o_closure AND (kind = "oa" OR kind = "object");
  LET $required = SELECT VALUE id FROM node WHERE id IN $o_closure AND kind = "pc";

  IF array::len($user_uas) = 0 {
    RETURN {
      allowed: false, reason: "no_user_attribute", op: $op,
      user_node: $user_node, object_node: $object_node,
      user_closure: $u_closure, user_attributes: $user_uas, user_pcs: $user_pcs,
      object_closure: $o_closure, object_attributes: $object_oas, required_pcs: $required,
      covered_pcs: [], blocking: []
    };
  };
  IF array::len($object_oas) = 0 {
    RETURN {
      allowed: false, reason: "no_object_attribute", op: $op,
      user_node: $user_node, object_node: $object_node,
      user_closure: $u_closure, user_attributes: $user_uas, user_pcs: $user_pcs,
      object_closure: $o_closure, object_attributes: $object_oas, required_pcs: $required,
      covered_pcs: [], blocking: []
    };
  };
  IF array::len($required) = 0 {
    RETURN {
      allowed: false, reason: "object_not_governed", op: $op,
      user_node: $user_node, object_node: $object_node,
      user_closure: $u_closure, user_attributes: $user_uas, user_pcs: $user_pcs,
      object_closure: $o_closure, object_attributes: $object_oas, required_pcs: [],
      covered_pcs: [], blocking: []
    };
  };

  -- Deny first: any active prohibition matching user closure, object closure and op blocks.
  LET $prohib = SELECT * FROM prohibit
    WHERE in IN $u_closure AND out IN $o_closure AND $op IN ops
      AND (until = NONE OR until > $now);
  IF array::len($prohib) > 0 {
    LET $prohib_blocking = array::map($prohib, |$p| {
      type: "prohibition", id: $p.id, ops: $p.ops, until: $p.until, reason: $p.reason
    });
    RETURN {
      allowed: false, reason: "prohibition", op: $op,
      user_node: $user_node, object_node: $object_node,
      user_closure: $u_closure, user_attributes: $user_uas, user_pcs: $user_pcs,
      object_closure: $o_closure, object_attributes: $object_oas, required_pcs: $required,
      covered_pcs: [], blocking: $prohib_blocking
    };
  };

  -- Active allow associations whose UA tail is in user closure and OA head is in object closure.
  LET $assoc_active = SELECT * FROM assoc
    WHERE in IN $u_closure AND out IN $o_closure AND $op IN ops
      AND (until = NONE OR until > $now);
  IF array::len($assoc_active) = 0 {
    RETURN {
      allowed: false, reason: "no_association", op: $op,
      user_node: $user_node, object_node: $object_node,
      user_closure: $u_closure, user_attributes: $user_uas, user_pcs: $user_pcs,
      object_closure: $o_closure, object_attributes: $object_oas, required_pcs: $required,
      covered_pcs: [], blocking: []
    };
  };

  LET $covered = fn::ngac::covered_pcs($assoc_active);
  LET $missing = array::complement($required, $covered);
  IF array::len($missing) = 0 {
    RETURN {
      allowed: true, reason: "allowed", op: $op,
      user_node: $user_node, object_node: $object_node,
      user_closure: $u_closure, user_attributes: $user_uas, user_pcs: $user_pcs,
      object_closure: $o_closure, object_attributes: $object_oas, required_pcs: $required,
      covered_pcs: $covered, blocking: []
    };
  };

  LET $pc_blocking = array::map($missing, |$pc| {
    type: "policy_class_not_covered", pc: $pc,
    reason: "Required PC is not covered by active associations for this operation"
  });
  RETURN {
    allowed: false, reason: "pc_not_covered", op: $op,
    user_node: $user_node, object_node: $object_node,
    user_closure: $u_closure, user_attributes: $user_uas, user_pcs: $user_pcs,
    object_closure: $o_closure, object_attributes: $object_oas, required_pcs: $required,
    covered_pcs: $covered, blocking: $pc_blocking
  };
};

-- Audit-grade explanation: full active/expired evidence and a list of blocking points.
DEFINE FUNCTION OVERWRITE fn::ngac::explain($user_node: record, $object_node: record, $op: string) -> object {
  LET $res = fn::ngac::check($user_node, $object_node, $op);
  LET $now = time::now();
  LET $u_closure = $res.user_closure;
  LET $o_closure = $res.object_closure;
  LET $has_both = array::len($u_closure) > 0 AND array::len($o_closure) > 0;

  LET $prohib_all = IF $has_both {
    SELECT * FROM prohibit WHERE in IN $u_closure AND out IN $o_closure AND $op IN ops
  } ELSE { [] };
  LET $prohib_active = array::filter($prohib_all, |$e| $e.until = NONE OR $e.until > $now);
  LET $prohib_expired = array::filter($prohib_all, |$e| $e.until != NONE AND $e.until <= $now);

  LET $assoc_all = IF $has_both {
    SELECT * FROM assoc WHERE in IN $u_closure AND out IN $o_closure AND $op IN ops
  } ELSE { [] };
  LET $assoc_active = array::filter($assoc_all, |$e| $e.until = NONE OR $e.until > $now);
  LET $assoc_expired = array::filter($assoc_all, |$e| $e.until != NONE AND $e.until <= $now);
  LET $assoc_evidence = array::map($assoc_active, |$a| $a + {
    covered_pcs: fn::ngac::pcs_of($a.out)
  });

  LET $missing = IF $res.reason = "pc_not_covered" {
    array::complement($res.required_pcs, $res.covered_pcs)
  } ELSE {
    []
  };
  LET $prohibition_points = array::map($prohib_active, |$p| ({
    type: "prohibition", id: $p.id, ops: $p.ops, until: $p.until, reason: $p.reason,
    message: "Active prohibition overrides all allows"
  }));
  LET $pc_points = array::map($missing, |$pc| ({
    type: "policy_class_not_covered", pc: $pc,
    message: "Required policy class is not covered by any active association for this operation"
  }));
  LET $gap_points = IF $res.reason = "no_user_node" {
    [{ type: "no_user_node", message: "User node does not exist" }]
  } ELSE IF $res.reason = "no_object_node" {
    [{ type: "no_object_node", message: "Object node does not exist" }]
  } ELSE IF $res.reason = "no_user_attribute" {
    [{ type: "no_user_attribute", message: "User node is not assigned to any user attribute (UA)" }]
  } ELSE IF $res.reason = "no_object_attribute" {
    [{ type: "no_object_attribute", message: "Object node is not assigned to any object attribute (OA)" }]
  } ELSE IF $res.reason = "object_not_governed" {
    [{ type: "object_not_governed", message: "Object closure reaches no policy class (PC); fail-closed" }]
  } ELSE IF $res.reason = "no_association" {
    [{ type: "no_association", message: "No active association connects a reachable UA to a reachable OA for this operation" }]
  } ELSE { [] };
  LET $blocking_points = array::flatten([$prohibition_points, $pc_points, $gap_points]);

  RETURN {
    decision: IF $res.allowed { "allow" } ELSE { "deny" },
    allowed: $res.allowed,
    reason: $res.reason,
    op: $op,
    evaluated_at: $now,
    user: {
      node: $user_node,
      closure: $u_closure,
      user_attributes: $res.user_attributes,
      policy_classes: $res.user_pcs
    },
    object: {
      node: $object_node,
      closure: $o_closure,
      object_attributes: $res.object_attributes,
      required_pcs: $res.required_pcs
    },
    prohibition: {
      active: $prohib_active,
      expired: $prohib_expired,
      all_matches: $prohib_all
    },
    association: {
      active: $assoc_evidence,
      expired: $assoc_expired,
      all_matches: $assoc_all
    },
    covered_pcs: $res.covered_pcs,
    missing_pcs: $missing,
    blocking_points: $blocking_points
  };
};