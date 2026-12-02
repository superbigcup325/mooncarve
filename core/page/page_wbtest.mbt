/// Whitebox tests for the page-size field and the encoding field.

///|
test "page size 1 means 65536" {
  assert_eq(page_size_of(1), 65536)
}

///|
test "page size accepts the powers of two the format allows" {
  assert_eq(page_size_of(512), 512)
  assert_eq(page_size_of(4096), 4096)
  assert_eq(page_size_of(65536), 65536)
}

///|
test "page size rejects a value that is not a power of two" {
  let rejected = try {
    let _ = page_size_of(1000)
    false
  } catch {
    _ => true
  }
  assert_true(rejected)
}

///|
test "encoding field maps 1 2 3" {
  assert_eq(text_encoding_of(1), Utf8)
  assert_eq(text_encoding_of(2), Utf16Le)
  assert_eq(text_encoding_of(3), Utf16Be)
}
