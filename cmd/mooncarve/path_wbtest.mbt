/// Whitebox tests for the path comparison that keeps `-o` and `--rebuild` from
/// naming the image being examined.

///|
test "the same spelling is the same file" {
  assert_true(same_path("a.db", "a.db"))
  assert_true(same_path("/tmp/x/a.db", "/tmp/x/a.db"))
}

///|
test "a different spelling of the same file is caught" {
  assert_true(same_path("./a.db", "a.db"))
  assert_true(same_path("a.db", "./a.db"))
  assert_true(same_path("dir/../a.db", "a.db"))
  assert_true(same_path("/x/./a.db", "/x/a.db"))
  assert_true(same_path("dir//a.db", "dir/a.db"))
  assert_true(same_path("/x/../x/a.db", "/x/a.db"))
}

///|
test "different files stay different" {
  assert_false(same_path("a.db", "b.db"))
  assert_false(same_path("a.db", "./b.db"))
  assert_false(same_path("/x/a.db", "a.db"))
  assert_false(same_path("a.db", "a.db.bak"))
}

///|
test "normalisation keeps the shape of the path" {
  assert_eq(normalize_path("a.db"), "a.db")
  assert_eq(normalize_path("./a.db"), "a.db")
  assert_eq(normalize_path("/x/y"), "/x/y")
  assert_eq(normalize_path("x/../.."), "..")
  assert_eq(normalize_path("../a.db"), "../a.db")
}
