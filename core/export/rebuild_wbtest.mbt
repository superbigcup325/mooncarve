/// Whitebox tests for the identifier quoting a rebuild writes into its DDL.
/// Table and column names come from the examined image, so both are untrusted.

///|
test "an identifier is double-quoted and its quotes doubled" {
  assert_eq(quoted_identifier("samples"), "\"samples\"")
  assert_eq(quoted_identifier("we\"ird"), "\"we\"\"ird\"")
  assert_eq(quoted_identifier("a\"b\"c"), "\"a\"\"b\"\"c\"")
}

///|
test "an empty identifier stays one quoted token" {
  assert_eq(quoted_identifier(""), "\"\"")
}

///|
test "a name that would end the identifier early cannot break out" {
  // The exact name that used to produce `CREATE TABLE "we"ird"(...)`, which
  // SQLite rejects with "malformed database schema".
  let ddl = "CREATE TABLE " + quoted_identifier("we\"ird") + "(\"c0\")"
  assert_eq(ddl, "CREATE TABLE \"we\"\"ird\"(\"c0\")")
  // A payload that tries to close the identifier and add a statement stays
  // inside the quotes.
  let hostile = quoted_identifier("x\"(a TEXT); DROP TABLE t; --")
  assert_true(hostile.has_prefix("\"x\"\"(a TEXT); DROP TABLE t; --\""))
}
