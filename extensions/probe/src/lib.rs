//! Surrealism guest for the project's single runtime DDL path.
//!
//! `apply_type` accepts only the closed native-type grammar. It executes one
//! `DEFINE TYPE OVERWRITE` through a fresh HTTP request authenticated as a
//! DATABASE EDITOR. No arbitrary-SQL export is shipped: the only write effect
//! available to callers is the parsed type statement in `root_ddl`.

use surrealism::{ReadWrite, Transaction, surrealism};

mod root_ddl;

/// Parse the closed native-type grammar and execute exactly one DDL statement
/// through database-EDITOR HTTP. Returns `OK <statement>` or `ERR <reason>`.
#[surrealism]
async fn apply_type(tx: Transaction<ReadWrite>, name: String, body: String) -> String {
    root_ddl::apply_type(tx, name, body).await
}

/// Pure installation health check; it has no transaction or host capabilities.
#[surrealism]
fn add(a: i64, b: i64) -> i64 {
    a + b
}
