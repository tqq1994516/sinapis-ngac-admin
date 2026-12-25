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

DEFINE PARAM OVERWRITE $ngac_ops VALUE ["read", "write", "delete", "manage"];
DEFINE PARAM OVERWRITE $max_nesting_depth VALUE 16;

-- One decision/audit timestamp is passed through every recursive level. This avoids
-- boundary drift between layers and repeatedly evaluating time::now() per frontier row.
DEFINE FUNCTION OVERWRITE fn::ngac::up_rec(
  $frontier: array, $visited: array, $depth: int, $max_depth: int, $now: datetime
) -> array {
  IF $depth >= $max_depth OR array::len($frontier) = 0 {
    RETURN $visited;
  };
  LET $assigned = array::flatten(
    SELECT VALUE ->(assign WHERE until = NONE OR until > $now)->node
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
  RETURN fn::ngac::up_rec($fresh, array::concat($visited, $fresh), $depth + 1, $max_depth, $now);
};

DEFINE FUNCTION OVERWRITE fn::ngac::up_at($start: record, $max_depth: int, $now: datetime) -> array {
  RETURN fn::ngac::up_rec([$start], [$start], 0, $max_depth, $now);
};

-- Returns visited nodes INCLUDING $start, following active assign/govern edges upward.
DEFINE FUNCTION OVERWRITE fn::ngac::up($start: record, $max_depth: int) -> array {
  RETURN fn::ngac::up_at($start, $max_depth, time::now());
};

-- User closures follow active ASSIGN edges only. GOVERN controls structural
-- administration, not permission inheritance, so it must not grant user access.
-- The returned array always starts with the user node, including without a UA.
DEFINE FUNCTION OVERWRITE fn::ngac::up_user_rec(
  $frontier: array, $visited: array, $depth: int, $max_depth: int, $now: datetime
) -> array {
  IF $depth >= $max_depth OR array::len($frontier) = 0 {
    RETURN $visited;
  };
  LET $assigned = array::flatten(
    SELECT VALUE ->(assign WHERE until = NONE OR until > $now)->node
    FROM node WHERE id IN $frontier
  );
  LET $fresh = array::complement(array::distinct($assigned), $visited);
  IF array::len($fresh) = 0 {
    RETURN $visited;
  };
  RETURN fn::ngac::up_user_rec(
    $fresh, array::concat($visited, $fresh), $depth + 1, $max_depth, $now
  );
};

DEFINE FUNCTION OVERWRITE fn::ngac::up_user_at($start: record, $max_depth: int, $now: datetime) -> array {
  RETURN fn::ngac::up_user_rec([$start], [$start], 0, $max_depth, $now);
};

DEFINE FUNCTION OVERWRITE fn::ngac::up_user($start: record, $max_depth: int) -> array {
  RETURN fn::ngac::up_user_at($start, $max_depth, time::now());
};

-- PCs reachable from a node (including the node itself if it is a PC).
DEFINE FUNCTION OVERWRITE fn::ngac::pcs_of($start: record) -> array {
  IF !record::exists($start) {
    RETURN [];
  };
  LET $closure = fn::ngac::up($start, 32);
  RETURN SELECT VALUE id FROM node WHERE id IN $closure AND kind = "pc";
};

-- Union of PCs reachable from all OA heads. A single multi-source BFS replaces
-- one recursive closure per ASSOC; shared visited nodes are visited at their
-- shortest depth, preserving the union while avoiding duplicate DAG walks.
DEFINE FUNCTION OVERWRITE fn::ngac::covered_pcs_at($assocs: array, $now: datetime) -> array {
  IF array::len($assocs) = 0 {
    RETURN [];
  };
  LET $heads = array::distinct(array::map($assocs, |$a| $a.out));
  LET $closure = fn::ngac::up_rec($heads, $heads, 0, 32, $now);
  RETURN SELECT VALUE id FROM node WHERE id IN $closure AND kind = "pc";
};

DEFINE FUNCTION OVERWRITE fn::ngac::covered_pcs($assocs: array) -> array {
  RETURN fn::ngac::covered_pcs_at($assocs, time::now());
};

DEFINE FUNCTION OVERWRITE fn::ngac::is_member($user_node: record, $attribute: record) -> bool {
  IF !record::exists($user_node) OR !record::exists($attribute) {
    RETURN false;
  };
  RETURN $attribute IN fn::ngac::up_user($user_node, 32);
};

-- Compact decision used by CRUD, route policy, lists and GraphQL. Only the user
-- closure is reusable. Object traversal, prohibitions, associations and PC
-- coverage are always evaluated at the same current timestamp.
DEFINE FUNCTION OVERWRITE fn::ngac::check_cached(
  $user_node: record, $user_closure: array, $object_node: record, $op: string, $now: datetime
) -> object {
  IF !record::exists($user_node) {
    RETURN {
      allowed: false, reason: "no_user_node", op: $op,
      user_node: $user_node, object_node: $object_node, evaluated_at: $now
    };
  };
  IF !record::exists($object_node) {
    RETURN {
      allowed: false, reason: "no_object_node", op: $op,
      user_node: $user_node, object_node: $object_node, evaluated_at: $now
    };
  };

  -- A missing or mismatched closure fails closed into a fresh traversal.
  LET $u_closure = IF array::len($user_closure) > 0 AND $user_closure[0] = $user_node {
    $user_closure
  } ELSE {
    fn::ngac::up_user_at($user_node, 32, $now)
  };
  LET $o_closure = fn::ngac::up_at($object_node, 32, $now);
  LET $user_uas = SELECT VALUE id FROM node WHERE id IN $u_closure AND kind = "ua";
  LET $object_oas = SELECT VALUE id FROM node WHERE id IN $o_closure AND (kind = "oa" OR kind = "object");
  LET $required = SELECT VALUE id FROM node WHERE id IN $o_closure AND kind = "pc";

  IF array::len($user_uas) = 0 {
    RETURN {
      allowed: false, reason: "no_user_attribute", op: $op,
      user_node: $user_node, object_node: $object_node, evaluated_at: $now
    };
  };
  IF array::len($object_oas) = 0 {
    RETURN {
      allowed: false, reason: "no_object_attribute", op: $op,
      user_node: $user_node, object_node: $object_node, evaluated_at: $now
    };
  };
  IF array::len($required) = 0 {
    RETURN {
      allowed: false, reason: "object_not_governed", op: $op,
      user_node: $user_node, object_node: $object_node, evaluated_at: $now
    };
  };

  -- Deny first: active PROHIBIT rows are never cached.
  LET $prohib = SELECT VALUE id FROM prohibit
    WHERE in IN $u_closure AND out IN $o_closure AND $op IN ops
      AND (until = NONE OR until > $now);
  IF array::len($prohib) > 0 {
    RETURN {
      allowed: false, reason: "prohibition", op: $op,
      user_node: $user_node, object_node: $object_node, evaluated_at: $now
    };
  };

  -- ASSOC rows and their PC coverage are never cached either.
  LET $assoc_active = SELECT id, in, out, ops, until FROM assoc
    WHERE in IN $u_closure AND out IN $o_closure AND $op IN ops
      AND (until = NONE OR until > $now);
  IF array::len($assoc_active) = 0 {
    RETURN {
      allowed: false, reason: "no_association", op: $op,
      user_node: $user_node, object_node: $object_node, evaluated_at: $now
    };
  };

  LET $covered = fn::ngac::covered_pcs_at($assoc_active, $now);
  LET $missing = array::complement($required, $covered);
  IF array::len($missing) = 0 {
    RETURN {
      allowed: true, reason: "allowed", op: $op,
      user_node: $user_node, object_node: $object_node, evaluated_at: $now
    };
  };
  RETURN {
    allowed: false, reason: "pc_not_covered", op: $op,
    user_node: $user_node, object_node: $object_node, evaluated_at: $now
  };
};

DEFINE FUNCTION OVERWRITE fn::ngac::check($user_node: record, $object_node: record, $op: string) -> object {
  LET $now = time::now();
  LET $closure = fn::ngac::up_user_at($user_node, 32, $now);
  RETURN fn::ngac::check_cached($user_node, $closure, $object_node, $op, $now);
};

-- Request-context entry point. Callers without the internal cache fields retain
-- the original live behaviour, so auxiliary/admin contexts remain compatible.
DEFINE FUNCTION OVERWRITE fn::ngac::check_with_context($ctx: object, $object_node: record, $op: string) -> object {
  IF type::is_array($ctx.user_closure) AND type::is_datetime($ctx.authz_at) {
    RETURN fn::ngac::check_cached(
      $ctx.user_node, $ctx.user_closure, $object_node, $op, $ctx.authz_at
    );
  };
  RETURN fn::ngac::check($ctx.user_node, $object_node, $op);
};

-- Audit-grade explanation: full active/expired evidence and a list of blocking points.
-- This deliberately owns the detailed projection so normal authorization stays compact.
DEFINE FUNCTION OVERWRITE fn::ngac::explain($user_node: record, $object_node: record, $op: string) -> object {
  LET $res = fn::ngac::check($user_node, $object_node, $op);
  LET $now = $res.evaluated_at;
  LET $u_closure = IF $res.reason = "no_user_node" { [] } ELSE { fn::ngac::up_user_at($user_node, 32, $now) };
  LET $o_closure = IF $res.reason = "no_object_node" { [] } ELSE { fn::ngac::up_at($object_node, 32, $now) };
  LET $has_both = array::len($u_closure) > 0 AND array::len($o_closure) > 0;
  LET $user_uas = SELECT VALUE id FROM node WHERE id IN $u_closure AND kind = "ua";
  LET $user_pcs = SELECT VALUE id FROM node WHERE id IN $u_closure AND kind = "pc";
  LET $object_oas = SELECT VALUE id FROM node WHERE id IN $o_closure AND (kind = "oa" OR kind = "object");
  LET $required = SELECT VALUE id FROM node WHERE id IN $o_closure AND kind = "pc";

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

  LET $covered = IF $res.reason IN ["allowed", "pc_not_covered"] {
    fn::ngac::covered_pcs_at($assoc_active, $now)
  } ELSE {
    []
  };
  LET $missing = IF $res.reason = "pc_not_covered" {
    array::complement($required, $covered)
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
      user_attributes: $user_uas,
      policy_classes: $user_pcs
    },
    object: {
      node: $object_node,
      closure: $o_closure,
      object_attributes: $object_oas,
      required_pcs: $required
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
    covered_pcs: $covered,
    missing_pcs: $missing,
    blocking_points: $blocking_points
  };
};
