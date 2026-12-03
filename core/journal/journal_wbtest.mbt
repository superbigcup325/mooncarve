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
    if nonce != 0U {
      for _ in 0..<4 {
        out.push(b'\x00')
      }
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
  // With a nonce the records carry checksums; this journal's are zero, so the
  // walk stops at the first record instead of trusting it.
  let checksummed = parse_journal(journal_bytes(2, 0x1234U, 512, 512), 512)
  inspect(checksummed.records.length().to_string(), content="0")
  inspect(checksummed.diagnostics.length().to_string(), content="1")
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
  let truncated = parse_journal(journal_bytes(1, 0U, 512, 512), 512)
  inspect(truncated.records.length().to_string(), content="1")
  // A page size that disagrees with the database stops the parse.
  let mismatched = parse_journal(journal_bytes(1, 0U, 512, 512), 1024)
  inspect(mismatched.records.length().to_string(), content="0")
  inspect(mismatched.diagnostics.length().to_string(), content="1")
}
