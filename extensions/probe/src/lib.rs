//! A minimal Surrealism guest used to prove the whole chain end to end.
//!
//! Two pure exports (`add`, `hello`) and one transaction export (`sql`). The
//! last one exists to answer the only question that matters for this project:
//! an extension that runs `DEFINE TYPE …` through its own handle — does it
//! work, and on whose authority?
//!
//! Measured on 4.0.0, with `CAPABILITIES { queries: true, write: true }`:
//!
//! * called by root → the type is created (`INFO FOR DB` shows `probe_x`);
//! * called by a RECORD session → `host transaction.sql: datastore error:
//!   IAM error: Not enough permissions to perform this action`.
//!
//! So the transaction export is not a privilege boundary. Runtime DDL instead
//! uses `apply_type`: an explicit, narrowly parsed root HTTP proxy. It is the
//! project's only materialization path; AUTHENTICATE/eval::surql are not used.

use surrealism::{ReadWrite, Transaction, surrealism};

mod root_ddl;

/// Parse the closed native-type grammar and execute exactly one DDL statement
/// through root-authenticated HTTP. Returns `OK <statement>` or `ERR <reason>`.
#[surrealism]
async fn apply_type(tx: Transaction<ReadWrite>, name: String, body: String) -> String {
    root_ddl::apply_type(tx, name, body).await
}

/// Add two integers.
#[surrealism]
fn add(a: i64, b: i64) -> i64 {
    a + b
}

/// Return a fixed greeting for a name.
#[surrealism]
fn hello(name: String) -> String {
    format!("hello, {name}")
}

/// Run one statement through the caller's transaction and return its value.
#[surrealism]
async fn sql(tx: Transaction<ReadWrite>, statement: String) -> anyhow::Result<String> {
    let value: surrealdb_types::Value = tx.sql(&statement).await?;
    Ok(format!("{value:?}"))
}
