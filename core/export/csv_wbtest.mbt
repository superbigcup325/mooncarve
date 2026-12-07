/// Whitebox tests for the CSV cell writer. Exported values come from the examined
/// image, so a cell may hold anything a deleted row held.

///|
fn render(text : String) -> String {
  let out = StringBuilder()
  csv_text(text, out)
  out.to_string()
}

///|
test "a cell a spreadsheet would evaluate gets a leading apostrophe" {
  assert_eq(render("=cmd|'/c calc'!A1"), "'=cmd|'/c calc'!A1")
  assert_eq(render("+1+1"), "'+1+1")
  assert_eq(render("-2-2"), "'-2-2")
  assert_eq(render("@SUM(A1:A9)"), "'@SUM(A1:A9)")
  assert_eq(render("\tx"), "'\tx")
}

///|
test "ordinary text is left exactly as it is" {
  assert_eq(render("plain"), "plain")
  assert_eq(render(""), "")
  assert_eq(render("a=b"), "a=b")
  // The guard applies to the first character only.
  assert_eq(render("x=y"), "x=y")
}

///|
test "quoting still applies on top of the guard" {
  // A guarded cell that also needs quoting is quoted, apostrophe included.
  assert_eq(render("=a,b"), "\"'=a,b\"")
  assert_eq(render("=a\"b"), "\"'=a\"\"b\"")
}
