///|
/// A journal header with `records` declared records and a fixed nonce.
fn journal_bytes(
  records : Int32,
  nonce : UInt32,
  page_size : Int32,
  sector : Int32,
) -> Bytes {
  let header : Array[Byte] = Array::make(sector, b'\x00')
  let magic = [0xd9, 0xd5, 0x05, 0xf9, 0x20, 0xa1, 0x63, 0xd7]
  for i in 0..<8 {
    header[i] = magic[i].to_byte()
  }
  let fields = [records, nonce.reinterpret_as_int(), 8, sector, page_size]
  for f, value in fields {
    let offset = 8 + 4 * f
    header[offset] = ((value >> 24) & 0xff).to_byte()
    header[offset + 1] = ((value >> 16) & 0xff).to_byte()
    header[offset + 2] = ((value >> 8) & 0xff).to_byte()
    header[offset + 3] = (value & 0xff).to_byte()
  }
  let out : Array[Byte] = []
  for i in 0..<sector {
    out.push(header[i])
  }
  for record in 0..<records {
    let page = record + 2
    out.push(((page >> 24) & 0xff).to_byte())
    out.push(((page >> 16) & 0xff).to_byte())
    out.push(((page >> 8) & 0xff).to_byte())
    out.push((page & 0xff).to_byte())
    for i in 0..<page_size {
      out.push((i % 251).to_byte())
    }
    let mut sum = nonce
    let mut i = page_size - 200
    while i > 0 {
      sum += (i % 251).reinterpret_as_uint()
      i -= 200
    }
    for shift in [24, 16, 8, 0] {
      out.push((sum >> shift).to_byte())
    }
  }
  Bytes::from_array(out)
}

///|
test "parses records and stops at a checksum mismatch" {
  let parsed = parse_journal(journal_bytes(2, 0U, 512, 512), 512)
  inspect(parsed.header is Some(_), content="true")
  inspect(parsed.records.length().to_string(), content="2")
  inspect(parsed.records[0].page.to_string(), content="2")
  inspect(parsed.records[1].page.to_string(), content="3")
  inspect(parsed.records[0].image.length().to_string(), content="512")
  for nonce in [0U, 0x1234U] {
    let damaged = journal_bytes(2, nonce, 512, 512).to_array()
    let end = damaged.length() - 1
    damaged[end] = (damaged[end].to_int() ^ 1).to_byte()
    let checked = parse_journal(Bytes::from_array(damaged), 512)
    assert_eq(checked.records.length(), 1)
    assert_eq(checked.diagnostics, [
      "journal: record checksum mismatch, stopping",
    ])
  }
}

///|
test "torn and empty journals are reported, not crashes" {
  let empty = parse_journal(Bytes::from_array([]), 512)
  inspect(empty.header is None, content="true")
  inspect(empty.diagnostics.length().to_string(), content="0")
  let short = parse_journal(Bytes::from_array(Array::make(10, b'\x00')), 512)
  inspect(short.header is None, content="true")
  inspect(short.diagnostics.length().to_string(), content="1")
  // A header whose magic is intact but whose record area is truncated keeps the
  // record it could validate and stops.
  let original = journal_bytes(2, 0U, 512, 512)
  let truncated = parse_journal(
    original[:original.length() - 1].to_owned(),
    512,
  )
  inspect(truncated.records.length().to_string(), content="1")
  assert_eq(truncated.diagnostics.length(), 1)
  // A page size that disagrees with the database stops the parse.
  let mismatched = parse_journal(journal_bytes(1, 0U, 512, 512), 1024)
  inspect(mismatched.records.length().to_string(), content="0")
  inspect(mismatched.diagnostics.length().to_string(), content="1")
}
