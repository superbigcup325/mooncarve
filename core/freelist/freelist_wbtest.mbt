/// Whitebox tests for the freelist walk's page-id guards. Page 1 is the
/// `sqlite_schema` b-tree root: it is always allocated, so no chain may list it.

///|
/// A three-page 512-byte image whose header points at trunk page 2, and whose
/// trunk lists exactly one leaf: `leaf`.
fn image_with_leaf(
  leaf : UInt32,
  declared : UInt32,
) -> @page.Database raise @page.PageError {
  let page_size = 512
  let buf : Array[Byte] = Array::make(page_size * 3, b'\x00')
  let magic = b"SQLite format 3\x00"
  for i in 0..<16 {
    buf[i] = magic[i]
  }
  buf[16] = b'\x02' // page size 512
  buf[17] = b'\x00'
  buf[18] = b'\x01'
  buf[19] = b'\x01'
  buf[21] = b'\x40'
  buf[22] = b'\x20'
  buf[23] = b'\x20'
  buf[24] = b'\x00' // change counter
  buf[25] = b'\x00'
  buf[26] = b'\x00'
  buf[27] = b'\x01'
  buf[28] = b'\x00' // page count 3
  buf[29] = b'\x00'
  buf[30] = b'\x00'
  buf[31] = b'\x03'
  buf[32] = b'\x00' // freelist trunk: page 2
  buf[33] = b'\x00'
  buf[34] = b'\x00'
  buf[35] = b'\x02'
  buf[36] = (declared >> 24).to_byte()
  buf[37] = (declared >> 16).to_byte()
  buf[38] = (declared >> 8).to_byte()
  buf[39] = declared.to_byte()
  buf[92] = b'\x00' // version valid for: equal to the change counter
  buf[93] = b'\x00'
  buf[94] = b'\x00'
  buf[95] = b'\x01'
  // Trunk page 2: no continuation, one leaf.
  let trunk = page_size
  buf[trunk + 0] = b'\x00'
  buf[trunk + 1] = b'\x00'
  buf[trunk + 2] = b'\x00'
  buf[trunk + 3] = b'\x00'
  buf[trunk + 4] = b'\x00'
  buf[trunk + 5] = b'\x00'
  buf[trunk + 6] = b'\x00'
  buf[trunk + 7] = b'\x01'
  buf[trunk + 8] = (leaf >> 24).to_byte()
  buf[trunk + 9] = (leaf >> 16).to_byte()
  buf[trunk + 10] = (leaf >> 8).to_byte()
  buf[trunk + 11] = leaf.to_byte()
  @page.open_database(Bytes::from_array(buf))
}

///|
test "a chain that lists page 1 as a leaf is refused" {
  // Page 1 holds sqlite_schema and is never freed. Accepting it turns the live
  // schema cells into "freed page" rows and exports them as deletions.
  let database = image_with_leaf(1U, 2U)
  let walk = walk_freelist(database)
  inspect(walk.leaves.to_string(), content="0")
  let mut refused = false
  for issue in walk.diagnostics {
    match issue {
      BadLeafPage(1U, _) => refused = true
      _ => ()
    }
  }
  assert_true(refused)
}

///|
test "a chain that lists page 2 as a leaf is refused too" {
  // Page 2 is the trunk itself, so it cannot also be a leaf of the same chain.
  let database = image_with_leaf(2U, 2U)
  let walk = walk_freelist(database)
  inspect(walk.leaves.to_string(), content="0")
}

///|
test "an ordinary leaf page is accepted" {
  let database = image_with_leaf(3U, 2U)
  let walk = walk_freelist(database)
  inspect(walk.leaves.to_string(), content="1")
  inspect(walk.pages.length().to_string(), content="2")
  inspect(walk.diagnostics.length().to_string(), content="0")
}
