///|
test "only committed, contiguous images extend the checkpoint" {
  let images : Map[Int32, Bytes] = Map([(2, b""), (3, b""), (5, b"")])
  assert_eq(view_page_count(1, 3, images, 512), 3)
  assert_eq(view_page_count(1, 0x7FFFFFFF, images, 512), 3)
  assert_eq(view_page_count(10, 4, images, 512), 4)
  assert_eq(view_page_count(10, 0, images, 512), 10)
}

///|
test "overlay allocation is checked before multiplying page count and size" {
  assert_eq(view_byte_length(32767, 65536), 2147418112)
  guard (Ok(view_byte_length(32768, 65536)) catch { e => Err(e) })
    is Err(Unsupported(_)) else {
    fail("accepted a two-gibibyte array")
  }
}

///|
priv struct TestSource {
  reported_size : UInt64
  reply : Bytes
}

///|
impl Source for TestSource with fn size(self) {
  self.reported_size
}

///|
impl Source for TestSource with fn read(self, _offset, _len) {
  self.reply
}

///|
test "unrepresentable sizes and excess bytes give typed read errors" {
  for size in [2147483648UL, 4294967296UL] {
    let source : TestSource = { reported_size: size, reply: b"", }
    guard (Ok(read_all(source)) catch { e => Err(e) }) is Err(OutOfRange(n, 0)) else {
      fail("accepted an unrepresentable size")
    }
    assert_eq(n, size)
  }
  let source : TestSource = { reported_size: 1UL, reply: b"ab", }
  guard (Ok(read_all(source)) catch { e => Err(e) }) is Err(OutOfRange(0UL, 2)) else {
    fail("accepted more bytes than requested")
  }
}
