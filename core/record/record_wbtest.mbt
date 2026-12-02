/// Whitebox tests for the varint decoder.

///|
test "one byte varints" {
  assert_eq(decode_varint(b"\x00", 0), (0L, 1))
  assert_eq(decode_varint(b"\x7f", 0), (127L, 1))
}

///|
test "two byte varint" {
  assert_eq(decode_varint(b"\x81\x00", 0), (128L, 2))
  assert_eq(decode_varint(b"\xff\x7f", 0), (16383L, 2))
}

///|
test "nine byte varint is the largest value" {
  assert_eq(
    decode_varint(b"\xff\xff\xff\xff\xff\xff\xff\xff\x7f", 0),
    (0x7fffffffffffffffL, 9),
  )
}

///|
test "truncated varint raises instead of panicking" {
  let rejected = try {
    let _ = decode_varint(b"\x80", 0)
    false
  } catch {
    _ => true
  }
  assert_true(rejected)
}
