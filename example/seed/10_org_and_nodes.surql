-- example/seed/10_org_and_nodes.surql
-- Sample scenario: Nova Group -> tenants Acme and Globex.
-- Creates organization records, unified NGAC nodes, and active ASSIGN edges.
-- Every seeded edge with no `until` is indefinite (permanent).

-- ---------------------------------------------------------------------------
-- Group and tenants
-- ---------------------------------------------------------------------------
CREATE ONLY group:nova SET name = "Nova Group";

CREATE ONLY tenant:acme SET
  name = "Acme Corp",
  status = "active",
  group = group:nova;

CREATE ONLY tenant:globex SET
  name = "Globex Inc",
  status = "active",
  group = group:nova;

-- ---------------------------------------------------------------------------
-- Group-scoped NGAC nodes (tenant = NONE, group = nova)
-- ---------------------------------------------------------------------------
CREATE ONLY node:pc_group_nova SET
  kind = "pc", name = "Nova Group PC", group = group:nova;

CREATE ONLY node:ua_group_nova_all SET
  kind = "ua", name = "Nova Group All Users", group = group:nova;

CREATE ONLY node:ua_group_nova_admin SET
  kind = "ua", name = "Nova Group Administrators", group = group:nova;

CREATE ONLY node:oa_group_nova_shared SET
  kind = "oa", name = "Nova Group Shared Resources", group = group:nova;

-- ---------------------------------------------------------------------------
-- Platform-scoped NGAC node
-- ---------------------------------------------------------------------------
CREATE ONLY node:ua_platform_superadmin SET
  kind = "ua", name = "Platform Superadministrators";

-- ---------------------------------------------------------------------------
-- Acme tenant NGAC nodes
-- ---------------------------------------------------------------------------
CREATE ONLY node:pc_acme SET
  kind = "pc", name = "Acme Tenant PC", tenant = tenant:acme, group = group:nova;
CREATE ONLY node:pc_acme_restricted SET
  kind = "pc", name = "Acme Restricted PC", tenant = tenant:acme, group = group:nova;

CREATE ONLY node:ua_acme_all SET
  kind = "ua", name = "Acme All Users", tenant = tenant:acme, group = group:nova;
CREATE ONLY node:ua_acme_admin SET
  kind = "ua", name = "Acme Tenant Administrators", tenant = tenant:acme, group = group:nova;
CREATE ONLY node:ua_acme_member SET
  kind = "ua", name = "Acme Members", tenant = tenant:acme, group = group:nova;
CREATE ONLY node:ua_acme_finance SET
  kind = "ua", name = "Acme Finance", tenant = tenant:acme, group = group:nova;
CREATE ONLY node:ua_acme_temp SET
  kind = "ua", name = "Acme Temporary Reviewers", tenant = tenant:acme, group = group:nova;

CREATE ONLY node:oa_acme_root SET
  kind = "oa", name = "Acme Root OA", tenant = tenant:acme, group = group:nova;
CREATE ONLY node:oa_acme_general SET
  kind = "oa", name = "Acme General OA", tenant = tenant:acme, group = group:nova;
CREATE ONLY node:oa_acme_docs SET
  kind = "oa", name = "Acme Documents OA", tenant = tenant:acme, group = group:nova;
CREATE ONLY node:oa_acme_salary SET
  kind = "oa", name = "Acme Salary OA", tenant = tenant:acme, group = group:nova,
  sensitive = true, attrs = { classification: "confidential" };
CREATE ONLY node:oa_acme_restricted SET
  kind = "oa", name = "Acme Restricted Audit OA", tenant = tenant:acme, group = group:nova,
  sensitive = true, attrs = { classification: "restricted" };

-- ---------------------------------------------------------------------------
-- Globex tenant NGAC nodes
-- ---------------------------------------------------------------------------
CREATE ONLY node:pc_globex SET
  kind = "pc", name = "Globex Tenant PC", tenant = tenant:globex, group = group:nova;

CREATE ONLY node:ua_globex_all SET
  kind = "ua", name = "Globex All Users", tenant = tenant:globex, group = group:nova;
CREATE ONLY node:ua_globex_admin SET
  kind = "ua", name = "Globex Tenant Administrators", tenant = tenant:globex, group = group:nova;
CREATE ONLY node:ua_globex_member SET
  kind = "ua", name = "Globex Members", tenant = tenant:globex, group = group:nova;

CREATE ONLY node:oa_globex_root SET
  kind = "oa", name = "Globex Root OA", tenant = tenant:globex, group = group:nova;
CREATE ONLY node:oa_globex_general SET
  kind = "oa", name = "Globex General OA", tenant = tenant:globex, group = group:nova;
CREATE ONLY node:oa_globex_salary SET
  kind = "oa", name = "Globex Salary OA", tenant = tenant:globex, group = group:nova,
  sensitive = true, attrs = { classification: "confidential" };

-- ---------------------------------------------------------------------------
-- Application user NGAC nodes
-- ---------------------------------------------------------------------------
CREATE ONLY node:u_superadmin SET
  kind = "user", name = "Platform Superadmin", attrs = { username: "superadmin" };
CREATE ONLY node:u_alice SET
  kind = "user", name = "Alice (Acme Member + Finance)", tenant = tenant:acme, group = group:nova,
  attrs = { username: "alice" };
CREATE ONLY node:u_bob SET
  kind = "user", name = "Bob (Acme Member, restricted)", tenant = tenant:acme, group = group:nova,
  attrs = { username: "bob" };
CREATE ONLY node:u_carol SET
  kind = "user", name = "Carol (Acme Admin)", tenant = tenant:acme, group = group:nova,
  attrs = { username: "carol" };
CREATE ONLY node:u_grace SET
  kind = "user", name = "Grace (Nova Group Admin)", group = group:nova,
  attrs = { username: "grace" };
CREATE ONLY node:u_dave SET
  kind = "user", name = "Dave (Globex Member)", tenant = tenant:globex, group = group:nova,
  attrs = { username: "dave" };
CREATE ONLY node:u_eve SET
  kind = "user", name = "Eve (Globex Admin)", tenant = tenant:globex, group = group:nova,
  attrs = { username: "eve" };

-- ---------------------------------------------------------------------------
-- Group ASSIGN edges
-- ---------------------------------------------------------------------------
RELATE node:ua_group_nova_all->assign->node:pc_group_nova
  SET reason = "group bootstrap";
RELATE node:ua_group_nova_admin->assign->node:ua_group_nova_all
  SET reason = "group bootstrap";
RELATE node:oa_group_nova_shared->assign->node:pc_group_nova
  SET reason = "group bootstrap";

-- ---------------------------------------------------------------------------
-- Acme ASSIGN edges
-- ---------------------------------------------------------------------------
RELATE node:ua_acme_all->assign->node:pc_acme SET reason = "tenant bootstrap";
RELATE node:ua_acme_admin->assign->node:ua_acme_all SET reason = "tenant bootstrap";
RELATE node:ua_acme_member->assign->node:ua_acme_all SET reason = "tenant bootstrap";
RELATE node:ua_acme_finance->assign->node:ua_acme_all SET reason = "tenant bootstrap";
RELATE node:ua_acme_temp->assign->node:ua_acme_all SET reason = "temporary UA inherits all";

RELATE node:oa_acme_root->assign->node:pc_acme SET reason = "tenant bootstrap";
RELATE node:oa_acme_general->assign->node:oa_acme_root SET reason = "department hierarchy";
RELATE node:oa_acme_docs->assign->node:oa_acme_general SET reason = "department hierarchy";
RELATE node:oa_acme_salary->assign->node:pc_acme SET reason = "sensitive OA isolated from general hierarchy";
RELATE node:oa_acme_restricted->assign->node:oa_acme_general SET reason = "restricted branch under general";
RELATE node:oa_acme_restricted->assign->node:pc_acme_restricted SET reason = "restricted OA belongs to an additional PC";

-- ---------------------------------------------------------------------------
-- Globex ASSIGN edges
-- ---------------------------------------------------------------------------
RELATE node:ua_globex_all->assign->node:pc_globex SET reason = "tenant bootstrap";
RELATE node:ua_globex_admin->assign->node:ua_globex_all SET reason = "tenant bootstrap";
RELATE node:ua_globex_member->assign->node:ua_globex_all SET reason = "tenant bootstrap";
RELATE node:oa_globex_root->assign->node:pc_globex SET reason = "tenant bootstrap";
RELATE node:oa_globex_general->assign->node:oa_globex_root SET reason = "department hierarchy";
RELATE node:oa_globex_salary->assign->node:pc_globex SET reason = "sensitive OA isolated from general hierarchy";

-- ---------------------------------------------------------------------------
-- User -> UA ASSIGN edges (indefinite unless `until` is set)
-- ---------------------------------------------------------------------------
RELATE node:u_superadmin->assign->node:ua_platform_superadmin
  SET reason = "platform superadmin membership";

RELATE node:u_alice->assign->node:ua_acme_member SET reason = "employment role";
RELATE node:u_alice->assign->node:ua_acme_finance SET reason = "finance role";
RELATE node:u_bob->assign->node:ua_acme_member SET reason = "employment role";
RELATE node:u_bob->assign->node:ua_acme_temp
  SET reason = "temporary reviewer membership (finite ASSIGN)",
      until = time::now() + 10d;
RELATE node:u_carol->assign->node:ua_acme_admin SET reason = "tenant administrator role";
RELATE node:u_grace->assign->node:ua_group_nova_admin SET reason = "group administrator role";
RELATE node:u_dave->assign->node:ua_globex_member SET reason = "employment role";
RELATE node:u_eve->assign->node:ua_globex_admin SET reason = "tenant administrator role";