//! The project's only runtime DDL executor.
//!
//! The guest accepts a type name plus the deterministic body rendered by
//! fn::ddl::render_spec(). It independently parses the closed type grammar,
//! then uses protected BINDINGS and host `http::post` to execute exactly one
//! `DEFINE TYPE OVERWRITE` through a fresh database-EDITOR /sql request. Expected failures
//! are returned as `ERR ...` so the SurQL caller can persist a failed receipt.

use anyhow::{anyhow, bail};
use base64::{Engine as _, engine::general_purpose::STANDARD};
use surrealdb_types::{Object, Value};
use surrealism::{ReadWrite, Transaction};

const SCALARS: &[&str] = &[
    "string", "int", "float", "bool", "datetime", "duration", "decimal", "bytes", "uuid", "number",
    "object", "any", "geometry", "set", "range", "file", "regex", "literal",
];
const RESERVED: &[&str] = &[
    "string",
    "int",
    "float",
    "bool",
    "datetime",
    "duration",
    "record",
    "object",
    "array",
    "any",
    "none",
    "number",
    "decimal",
    "bytes",
    "uuid",
    "geometry",
    "set",
    "range",
    "file",
    "regex",
    "function",
    "literal",
    "option",
    "result",
    "references",
];

fn valid_name(name: &str) -> bool {
    let bytes = name.as_bytes();
    (3..=64).contains(&bytes.len())
        && matches!(bytes.first(), Some(b'a'..=b'z'))
        && bytes
            .iter()
            .all(|b| matches!(b, b'a'..=b'z' | b'0'..=b'9' | b'_'))
        && (name.starts_with("t_") || name.starts_with("g_") || name.starts_with("tag_"))
        && !RESERVED.contains(&name)
}

/// Recursive parser for the exact renderer vocabulary. No generic SQL token is
/// accepted: identifiers, enum cases, punctuation and even separators are
/// consumed explicitly. A semicolon or a second statement therefore cannot pass.
struct TypeParser<'a> {
    input: &'a [u8],
    pos: usize,
}

impl<'a> TypeParser<'a> {
    fn new(input: &'a str) -> Self {
        Self {
            input: input.as_bytes(),
            pos: 0,
        }
    }

    fn parse(mut self) -> anyhow::Result<()> {
        if self.input.is_empty() || self.input.len() > 4000 {
            bail!("type body must contain 1..4000 bytes");
        }
        self.parse_union(0)?;
        if self.pos != self.input.len() {
            bail!("unexpected token at byte {}", self.pos);
        }
        Ok(())
    }

    fn consume(&mut self, token: &[u8]) -> bool {
        if self.input.get(self.pos..self.pos + token.len()) == Some(token) {
            self.pos += token.len();
            true
        } else {
            false
        }
    }

    fn expect(&mut self, token: &[u8]) -> anyhow::Result<()> {
        if self.consume(token) {
            Ok(())
        } else {
            bail!(
                "expected '{}' at byte {}",
                String::from_utf8_lossy(token),
                self.pos
            )
        }
    }

    fn identifier(&mut self) -> anyhow::Result<&'a str> {
        let start = self.pos;
        let Some(first) = self.input.get(self.pos) else {
            bail!("expected identifier at byte {}", self.pos);
        };
        if !matches!(first, b'A'..=b'Z' | b'a'..=b'z' | b'_') {
            bail!("expected identifier at byte {}", self.pos);
        }
        self.pos += 1;
        while matches!(
            self.input.get(self.pos),
            Some(b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'_')
        ) {
            self.pos += 1;
        }
        std::str::from_utf8(&self.input[start..self.pos]).map_err(Into::into)
    }

    fn case_literal(&mut self) -> anyhow::Result<()> {
        self.expect(b"'")?;
        let case = self.identifier()?;
        if case.len() > 64 {
            bail!("enum case exceeds 64 bytes");
        }
        self.expect(b"'")
    }

    fn parse_union(&mut self, depth: usize) -> anyhow::Result<()> {
        if depth > 8 {
            bail!("type nesting is limited to 8 levels");
        }
        self.parse_primary(depth)?;
        while self.consume(b" | ") {
            self.parse_primary(depth)?;
        }
        Ok(())
    }

    fn parse_primary(&mut self, depth: usize) -> anyhow::Result<()> {
        if self.input.get(self.pos) == Some(&b'\'') {
            return self.case_literal();
        }
        if self.consume(b"{ ") {
            let mut fields = 0;
            loop {
                if fields >= 32 {
                    bail!("object type is limited to 32 fields");
                }
                let field = self.identifier()?;
                if !matches!(field.as_bytes().first(), Some(b'a'..=b'z')) || field.len() > 64 {
                    bail!("object field names must be lowercase identifiers");
                }
                self.expect(b": ")?;
                self.parse_union(depth + 1)?;
                fields += 1;
                if self.consume(b", ") {
                    continue;
                }
                self.expect(b" }")?;
                return Ok(());
            }
        }

        let name = self.identifier()?;
        match name {
            "record" => {
                self.expect(b"<")?;
                let table = self.identifier()?;
                if !matches!(table.as_bytes().first(), Some(b'a'..=b'z')) || table.len() > 64 {
                    bail!("record table must be a lowercase identifier");
                }
                self.expect(b">")
            }
            "array" | "option" | "set" if self.consume(b"<") => {
                self.parse_union(depth + 1)?;
                self.expect(b">")
            }
            scalar if SCALARS.contains(&scalar) => Ok(()),
            _ => bail!("unknown type expression '{name}'"),
        }
    }
}

fn collect_statuses<'a>(value: &'a Value, output: &mut Vec<&'a str>) {
    match value {
        Value::Array(array) => {
            for item in array.iter() {
                collect_statuses(item, output);
            }
        }
        Value::Object(object) => {
            for (key, item) in object.iter() {
                if key == "status" {
                    if let Value::String(status) = item {
                        output.push(status);
                    }
                }
                collect_statuses(item, output);
            }
        }
        _ => {}
    }
}

fn short_error(error: anyhow::Error) -> String {
    error.to_string().chars().take(800).collect()
}

async fn apply(tx: Transaction<ReadWrite>, name: String, body: String) -> anyhow::Result<String> {
    if !valid_name(&name) {
        bail!(
            "type name must start with t_, g_ or tag_ and contain only lowercase identifier characters"
        );
    }
    TypeParser::new(&body)
        .parse()
        .map_err(|e| anyhow!("unsafe type body: {e}"))?;
    let statement = format!("DEFINE TYPE OVERWRITE {name} AS {body};");

    let endpoint: String = surrealism::binding("endpoint").await?;
    let ns: String = surrealism::binding("ns").await?;
    let db: String = surrealism::binding("db").await?;
    let username: String = surrealism::binding("ddl_user").await?;
    let password: String = surrealism::binding("ddl_pass").await?;
    let authorization = STANDARD.encode(format!("{username}:{password}"));

    let mut headers = Object::new();
    headers.insert("content-type", "text/plain; charset=utf-8");
    headers.insert("accept", "application/json");
    headers.insert("authorization", format!("Basic {authorization}"));
    // Database-user Basic Auth needs both the working database and the
    // authentication location. The account is a DATABASE EDITOR, so USE or an
    // authentication location outside this exact database is rejected.
    headers.insert("surreal-ns", ns.clone());
    headers.insert("surreal-db", db.clone());
    headers.insert("surreal-auth-ns", ns);
    headers.insert("surreal-auth-db", db);

    let response: Value = tx
        .run(
            "http::post",
            (
                format!("{}/sql", endpoint.trim_end_matches('/')),
                statement.clone(),
                headers,
            ),
        )
        .await?;
    let mut statuses = Vec::new();
    collect_statuses(&response, &mut statuses);
    if statuses.is_empty() || statuses.iter().any(|status| *status != "OK") {
        let detail = format!("{response:?}")
            .chars()
            .take(800)
            .collect::<String>();
        bail!("database EDITOR /sql rejected the statement: {detail}");
    }
    Ok(statement)
}

pub async fn apply_type(tx: Transaction<ReadWrite>, name: String, body: String) -> String {
    match apply(tx, name, body).await {
        Ok(statement) => format!("OK {statement}"),
        Err(error) => format!("ERR {}", short_error(error)),
    }
}

#[cfg(test)]
mod tests {
    use super::TypeParser;

    #[test]
    fn accepts_the_complete_renderer_vocabulary() {
        for body in [
            "string",
            "'draft' | 'live'",
            "record<resource>",
            "array<option<string>>",
            "set<'low' | 'high'>",
            "string | int",
            "{ code: string, stage: 'low' | 'high', owner: option<record<app_user>> }",
        ] {
            assert!(
                TypeParser::new(body).parse().is_ok(),
                "should accept {body}"
            );
        }
    }

    #[test]
    fn rejects_sql_and_malformed_shapes() {
        for body in [
            "string; CREATE user SET admin = true",
            "string, int",
            "array<string",
            "{ admin: bool }; REMOVE TABLE user",
            "'ok' | 'bad case'",
            "record<resource>; DEFINE TABLE hacked",
        ] {
            assert!(
                TypeParser::new(body).parse().is_err(),
                "should reject {body}"
            );
        }
    }
}
