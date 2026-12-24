-- example/seed/20_policy_edges.surql
-- Sample ASSOC (allow) and PROHIBIT (deny) edges.
-- Demonstrates:
--   * indefinite grants and finite grants (`until` in the future)
--   * already-expired grant evidence for explain/audit
--   * permanent and finite prohibitions that override allows
--   * group-scoped shared OA usable by both tenants
--   * platform superadmin explicit cross-tenant associations
--   * group admin explicit partial cross-tenant associations

-- ---------------------------------------------------------------------------
-- Group-scoped allow associations
-- ---------------------------------------------------------------------------
RELATE node:ua_group_nova_all->assoc->node:oa_group_nova_shared
  SET ops = ["read"], reason = "group members read shared baseline",
      group = group:nova;

RELATE node:ua_group_nova_admin->assoc->node:oa_group_nova_shared
  SET ops = ["read", "write", "delete", "manage"],
      reason = "group admin manages shared resources",
      group = group:nova;

-- Group admin has explicit read-only cross-tenant access to tenant salary OAs.
RELATE node:ua_group_nova_admin->assoc->node:oa_acme_salary
  SET ops = ["read"], reason = "group compliance read on Acme salary",
      group = group:nova;
RELATE node:ua_group_nova_admin->assoc->node:oa_globex_salary
  SET ops = ["read"], reason = "group compliance read on Globex salary",
      group = group:nova;

-- ---------------------------------------------------------------------------
-- Acme allow associations
-- ---------------------------------------------------------------------------
RELATE node:ua_acme_admin->assoc->node:oa_acme_root
  SET ops = ["read", "write", "delete", "manage"],
      reason = "Acme tenant admin root access",
      group = group:nova;
RELATE node:ua_acme_admin->assoc->node:oa_acme_salary
  SET ops = ["read", "write", "delete", "manage"],
      reason = "Acme tenant admin salary access",
      group = group:nova;
RELATE node:ua_acme_admin->assoc->node:oa_acme_restricted
  SET ops = ["read", "write", "delete", "manage"],
      reason = "Acme tenant admin restricted audit access",
      group = group:nova;

RELATE node:ua_acme_member->assoc->node:oa_acme_general
  SET ops = ["read"], reason = "members read general OA",
      group = group:nova;
RELATE node:ua_acme_member->assoc->node:oa_acme_docs
  SET ops = ["read", "write"], reason = "members read/write docs OA",
      group = group:nova;

RELATE node:ua_acme_finance->assoc->node:oa_acme_salary
  SET ops = ["read", "write"], reason = "finance read/write salary OA",
      group = group:nova;

-- Finite allow grant (active): expires in 7 days.
RELATE node:ua_acme_finance->assoc->node:oa_acme_docs
  SET ops = ["read"], reason = "finance temporary cross-team docs read",
      group = group:nova, until = time::now() + 7d;

-- Expired allow grant: kept as audit evidence, never effective.
RELATE node:ua_acme_member->assoc->node:oa_acme_salary
  SET ops = ["read"], reason = "expired demo association",
      group = group:nova, until = <datetime> "2020-01-01T00:00:00Z";

RELATE node:ua_acme_temp->assoc->node:oa_acme_general
  SET ops = ["read"], reason = "temporary reviewer read access",
      group = group:nova;

-- Explicit cross-tenant share from group admin: Acme users can read group shared OA.
RELATE node:ua_acme_all->assoc->node:oa_group_nova_shared
  SET ops = ["read"], reason = "group shared baseline for Acme",
      group = group:nova;

-- ---------------------------------------------------------------------------
-- Globex allow associations
-- ---------------------------------------------------------------------------
RELATE node:ua_globex_admin->assoc->node:oa_globex_root
  SET ops = ["read", "write", "delete", "manage"],
      reason = "Globex tenant admin root access",
      group = group:nova;
RELATE node:ua_globex_admin->assoc->node:oa_globex_salary
  SET ops = ["read", "write", "delete", "manage"],
      reason = "Globex tenant admin salary access",
      group = group:nova;
RELATE node:ua_globex_member->assoc->node:oa_globex_general
  SET ops = ["read"], reason = "Globex members read general OA",
      group = group:nova;
RELATE node:ua_globex_all->assoc->node:oa_group_nova_shared
  SET ops = ["read"], reason = "group shared baseline for Globex",
      group = group:nova;

-- ---------------------------------------------------------------------------
-- Platform superadmin explicit cross-tenant allow associations
-- ---------------------------------------------------------------------------
RELATE node:ua_platform_superadmin->assoc->node:oa_acme_root
  SET ops = ["read", "write", "delete", "manage"],
      reason = "platform superadmin cross-tenant access (Acme root)",
      group = group:nova;
RELATE node:ua_platform_superadmin->assoc->node:oa_acme_salary
  SET ops = ["read", "write", "delete", "manage"],
      reason = "platform superadmin cross-tenant access (Acme salary)",
      group = group:nova;
RELATE node:ua_platform_superadmin->assoc->node:oa_acme_restricted
  SET ops = ["read", "write", "delete", "manage"],
      reason = "platform superadmin cross-tenant access (Acme restricted)",
      group = group:nova;
RELATE node:ua_platform_superadmin->assoc->node:oa_globex_root
  SET ops = ["read", "write", "delete", "manage"],
      reason = "platform superadmin cross-tenant access (Globex root)",
      group = group:nova;
RELATE node:ua_platform_superadmin->assoc->node:oa_globex_salary
  SET ops = ["read", "write", "delete", "manage"],
      reason = "platform superadmin cross-tenant access (Globex salary)",
      group = group:nova;
RELATE node:ua_platform_superadmin->assoc->node:oa_group_nova_shared
  SET ops = ["read", "write", "delete", "manage"],
      reason = "platform superadmin group shared access",
      group = group:nova;

-- ---------------------------------------------------------------------------
-- Prohibitions (deny overrides allow)
-- ---------------------------------------------------------------------------
-- Permanent read prohibition for Bob on the Acme docs OA.
RELATE node:u_bob->prohibit->node:oa_acme_docs
  SET ops = ["read"], reason = "Bob read block on Acme docs",
      group = group:nova;

-- Finite write prohibition: expires in 2 days.
RELATE node:u_bob->prohibit->node:oa_acme_docs
  SET ops = ["write"], reason = "Temporary write freeze for Bob",
      group = group:nova, until = time::now() + 2d;