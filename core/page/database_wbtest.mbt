/// Whitebox tests for `open_database`: the header fields it trusts and the ones
/// it must refuse before they reach arithmetic.

///|
/// A one-page 512-byte image whose header claims `page_count` pages. The change
/// counter and `version_valid_for` agree, which is the case where SQLite (and
/// `open_database`) takes the header's count instead of the physical one.
fn image_with_page_count(page_count : UInt32) -> Bytes {
  let buf : Array[Byte] = Array::make(512, b'\x00')
  let magic = b"SQLite format 3\x00"
  for i in 0..<16 {
    buf[i] = magic[i]
  }
  buf[16] = b'\x02' // page size 512
  buf[17] = b'\x00'
  buf[18] = b'\x01' // write version: rollback journal
  buf[19] = b'\x01' // read version
  buf[21] = b'\x40' // max payload fraction 64
  buf[22] = b'\x20' // min payload fraction 32
  buf[23] = b'\x20' // leaf payload fraction 32
  buf[24] = b'\x00' // change counter
  buf[25] = b'\x00'
  buf[26] = b'\x00'
  buf[27] = b'\x01'
  buf[28] = (page_count >> 24).to_byte()
  buf[29] = (page_count >> 16).to_byte()
  buf[30] = (page_count >> 8).to_byte()
  buf[31] = page_count.to_byte()
  buf[92] = b'\x00' // version valid for: equal to the change counter
  buf[93] = b'\x00'
  buf[94] = b'\x00'
  buf[95] = b'\x01'
  Bytes::from_array(buf)
}

///|
test "a header page count that does not fit Int32 is refused, never negative" {
  // The field is read as Int32 downstream. A count with the high bit set used to
  // reach the allocation map as a negative number and allocate on it.
  let mut refused = false
  try {
    let database = open_database(image_with_page_count(0x80000000U))
    // If it is ever accepted, the count must at least be usable.
    assert_true(database.page_count > 0)
    assert_true(database.declared_page_count > 0)
  } catch {
    BadPageCount(_, _) => refused = true
    error => fail("a high-bit page count raised \{error}")
  }
  assert_true(refused)
}

///|
test "the all-ones page count is refused the same way" {
  let mut refused = false
  try {
    let database = open_database(image_with_page_count(0xFFFFFFFFU))
    assert_true(database.page_count > 0)
  } catch {
    BadPageCount(_, _) => refused = true
    error => fail("0xffffffff page count raised \{error}")
  }
  assert_true(refused)
}

///|
test "a page count larger than the file is clamped, not refused" {
  // A cut-short file is the tool's normal input: the readable prefix stays
  // analysable and `declared_page_count` reports what is missing.
  let database = open_database(image_with_page_count(9U))
  assert_eq(database.page_count, 1)
  assert_eq(database.declared_page_count, 9)
}
