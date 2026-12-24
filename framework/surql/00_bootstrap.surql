-- framework/surql/00_bootstrap.surql
-- Run against the root /sql endpoint WITHOUT Surreal-NS / Surreal-DB headers.
-- Creates the namespace and database used by this project.

DEFINE NAMESPACE IF NOT EXISTS ngac;
USE NS ngac;
DEFINE DATABASE IF NOT EXISTS main;