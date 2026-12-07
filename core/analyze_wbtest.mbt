/// Whitebox tests for the arithmetic that sizes the overlay view. A WAL commit
/// field is untrusted, and the view's allocation is `pages * page_size`.

///|
test "a commit inside the describable pages extends the view" {
  // A WAL can legitimately grow a database past its main file: 1 base page plus
  // 50 committed frames describes up to 51 pages.
  assert_eq(view_page_count(1, 50, 50), 50)
  assert_eq(view_page_count(40, 50, 10), 50)
}

///|
test "a commit larger than any image could describe is clamped" {
  // 0x7fffffff pages would overflow the Int32 product with the page size. No
  // image exists for pages past base + frames, so those are not claimed.
  assert_eq(view_page_count(1, 0x7FFFFFFF, 1), 2)
  assert_eq(view_page_count(2, 1000, 3), 5)
}

///|
test "a commit smaller than the file does not shrink the view" {
  assert_eq(view_page_count(10, 0, 0), 10)
  assert_eq(view_page_count(10, 4, 1), 10)
}

///|
test "the clamped page count keeps the byte length inside Int32" {
  let page_size = 65536
  let pages = view_page_count(1, 0x7FFFFFFF, 1)
  // 65536 * 2 is comfortably representable; the unclamped value would not be.
  assert_eq(pages * page_size, 131072)
  assert_true(0x7FFFFFFF * page_size < 0)
}
