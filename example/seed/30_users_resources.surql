-- example/seed/30_users_resources.surql
-- Sample accounts and business resources protected by NGAC object nodes.
-- Demo credentials:
--   superadmin / SuperAdmin#123
--   alice, bob, carol, grace, dave, eve / Password#123
-- Hashes below are Argon2id for those exact passwords.

-- ---------------------------------------------------------------------------
-- Application users (custom-API login accounts, linked to NGAC user nodes)
-- ---------------------------------------------------------------------------
CREATE ONLY app_user:superadmin SET
  username = "superadmin",
  name = "Platform Superadmin",
  password_hash = '$argon2id$v=19$m=19456,t=2,p=1$6X8dH3cMnaHjQ8NxKgfHqQ$m4gKRDdhyttLJxrBJ8KLJvBBvvL91sMf1pa8HuhRhDU',
  active = true,
  tenant = NONE,
  group = NONE,
  node = node:u_superadmin;

CREATE ONLY app_user:alice SET
  username = "alice",
  name = "Alice",
  password_hash = '$argon2id$v=19$m=19456,t=2,p=1$iGLIQk3TE3Ws/4XtEZAddA$4Rv3bq0UZbnBfFOgorH2LNrDrysGDkZJ6K7E+m8g9so',
  active = true,
  tenant = tenant:acme,
  group = group:nova,
  node = node:u_alice;

CREATE ONLY app_user:bob SET
  username = "bob",
  name = "Bob",
  password_hash = '$argon2id$v=19$m=19456,t=2,p=1$iGLIQk3TE3Ws/4XtEZAddA$4Rv3bq0UZbnBfFOgorH2LNrDrysGDkZJ6K7E+m8g9so',
  active = true,
  tenant = tenant:acme,
  group = group:nova,
  node = node:u_bob;

CREATE ONLY app_user:carol SET
  username = "carol",
  name = "Carol",
  password_hash = '$argon2id$v=19$m=19456,t=2,p=1$iGLIQk3TE3Ws/4XtEZAddA$4Rv3bq0UZbnBfFOgorH2LNrDrysGDkZJ6K7E+m8g9so',
  active = true,
  tenant = tenant:acme,
  group = group:nova,
  node = node:u_carol;

CREATE ONLY app_user:grace SET
  username = "grace",
  name = "Grace",
  password_hash = '$argon2id$v=19$m=19456,t=2,p=1$iGLIQk3TE3Ws/4XtEZAddA$4Rv3bq0UZbnBfFOgorH2LNrDrysGDkZJ6K7E+m8g9so',
  active = true,
  tenant = NONE,
  group = group:nova,
  node = node:u_grace;

CREATE ONLY app_user:dave SET
  username = "dave",
  name = "Dave",
  password_hash = '$argon2id$v=19$m=19456,t=2,p=1$iGLIQk3TE3Ws/4XtEZAddA$4Rv3bq0UZbnBfFOgorH2LNrDrysGDkZJ6K7E+m8g9so',
  active = true,
  tenant = tenant:globex,
  group = group:nova,
  node = node:u_dave;

CREATE ONLY app_user:eve SET
  username = "eve",
  name = "Eve",
  password_hash = '$argon2id$v=19$m=19456,t=2,p=1$iGLIQk3TE3Ws/4XtEZAddA$4Rv3bq0UZbnBfFOgorH2LNrDrysGDkZJ6K7E+m8g9so',
  active = true,
  tenant = tenant:globex,
  group = group:nova,
  node = node:u_eve;

-- ---------------------------------------------------------------------------
-- Business resources. Synchronous events create paired object nodes and
-- lightweight object -> OA GOVERN edges automatically.
-- ---------------------------------------------------------------------------
CREATE ONLY resource:res_acme_handbook SET
  title = "Acme Product Handbook",
  content = "Customer-facing product handbook and release checklist. 客户版产品手册与发布检查清单。",
  search_text = "Acme Product Handbook Customer-facing product handbook and release checklist. 客户版产品手册与发布检查清单。",
  kind = "document",
  tenant = tenant:acme,
  group = group:nova,
  oa = node:oa_acme_docs,
  node = node:obj_acme_handbook,
  owner = app_user:alice;
CREATE ONLY resource:res_acme_salary SET
  title = "Acme 2026 Salary Sheet",
  content = "Confidential compensation table for Acme employees.",
  search_text = "Acme 2026 Salary Sheet Confidential compensation table for Acme employees.",
  kind = "salary",
  tenant = tenant:acme,
  group = group:nova,
  oa = node:oa_acme_salary,
  node = node:obj_acme_salary,
  owner = app_user:carol;
CREATE ONLY resource:res_acme_restricted SET
  title = "Acme Restricted Audit Report",
  content = "Restricted audit findings requiring the restricted policy class.",
  search_text = "Acme Restricted Audit Report Restricted audit findings requiring the restricted policy class.",
  kind = "report",
  tenant = tenant:acme,
  group = group:nova,
  oa = node:oa_acme_restricted,
  node = node:obj_acme_restricted,
  owner = app_user:carol;
CREATE ONLY resource:res_globex_runbook SET
  title = "Globex Operations Runbook",
  content = "Day-to-day operations runbook for Globex.",
  search_text = "Globex Operations Runbook Day-to-day operations runbook for Globex.",
  kind = "document",
  tenant = tenant:globex,
  group = group:nova,
  oa = node:oa_globex_general,
  node = node:obj_globex_runbook,
  owner = app_user:eve;
CREATE ONLY resource:res_globex_salary SET
  title = "Globex 2026 Salary Sheet",
  content = "Confidential compensation table for Globex employees.",
  search_text = "Globex 2026 Salary Sheet Confidential compensation table for Globex employees.",
  kind = "salary",
  tenant = tenant:globex,
  group = group:nova,
  oa = node:oa_globex_salary,
  node = node:obj_globex_salary,
  owner = app_user:eve;
CREATE ONLY resource:res_nova_shared SET
  title = "Nova Group Security Baseline",
  content = "Shared security baseline readable by Acme and Globex members.",
  search_text = "Nova Group Security Baseline Shared security baseline readable by Acme and Globex members.",
  kind = "policy",
  tenant = NONE,
  group = group:nova,
  oa = node:oa_group_nova_shared,
  node = node:obj_nova_shared,
  owner = app_user:grace;
