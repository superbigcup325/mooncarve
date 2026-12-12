// Rollback journal parsing (`journal_mode=DELETE`). The journal holds the page
// images from before a transaction; a torn one is normal after a crash, so the
// walk stops at the first inconsistency and keeps what it validated.

///|
#derive(@debug.Debug)
pub(all) struct JournalHeader {
  declared_records : Int32
  /// Initial value for every record checksum, including when it is zero.
  nonce : UInt32
  initial_size : Int32
  sector_size : Int32
  page_size : Int32
}

///|
pub(all) struct JournalRecord {
  page : Int32
  image : Bytes
}

///|
pub(all) struct Journal {
  header : JournalHeader?
  records : Array[JournalRecord]
  diagnostics : Array[String]
}

///|
fn journal_checksum(image : BytesView, nonce : UInt32) -> UInt64 {
  let mut checksum = nonce.to_uint64()
  let mut i = image.length() - 200
  while i > 0 {
    checksum = (checksum + image[i].to_uint().to_uint64()) & 0xffffffffUL
    i -= 200
  }
  checksum
}

///|
fn be_u32(bytes : BytesView, offset : Int32) -> UInt32 {
  let mut value = 0U
  for i in 0..<4 {
    value = (value << 8) | bytes[offset + i].to_uint()
  }
  value
}

///|
/// Parse a `-journal` file. `0xffffffff` records means "count unknown": the walk
/// then ends at the first page number that cannot be real.
pub fn parse_journal(bytes : Bytes, expected_page_size : Int32) -> Journal {
  let records : Array[JournalRecord] = []
  let diagnostics : Array[String] = []
  if bytes.length() < 28 {
    if bytes.length() > 0 {
      diagnostics.push("journal: shorter than a header")
    }
    return { header: None, records, diagnostics, }
  }
  let view = bytes.exact_view()
  if be_u32(view, 0) != 0xd9d505f9U || be_u32(view, 4) != 0x20a163d7U {
    diagnostics.push("journal: bad magic")
    return { header: None, records, diagnostics, }
  }
  let header : JournalHeader = {
    declared_records: be_u32(view, 8).reinterpret_as_int(),
    nonce: be_u32(view, 12),
    initial_size: be_u32(view, 16).reinterpret_as_int(),
    sector_size: be_u32(view, 20).reinterpret_as_int(),
    page_size: be_u32(view, 24).reinterpret_as_int(),
  }
  if header.page_size < 512 ||
    header.page_size > 65536 ||
    (header.page_size & (header.page_size - 1)) != 0 ||
    header.page_size != expected_page_size {
    diagnostics.push("journal: page size differs from the database")
    return { header: Some(header), records, diagnostics, }
  }
  if header.sector_size < 28 || header.sector_size > bytes.length() {
    diagnostics.push("journal: implausible sector size")
    return { header: Some(header), records, diagnostics, }
  }
  let record_size = header.page_size + 8
  let limit = header.declared_records
  if limit < -1 {
    diagnostics.push("journal: invalid declared record count")
    return { header: Some(header), records, diagnostics, }
  }
  let mut offset = header.sector_size
  let mut read = 0
  while bytes.length() - offset >= record_size {
    if limit >= 0 && read >= limit {
      break
    }
    let page = be_u32(view, offset).reinterpret_as_int()
    if page < 1 || page > header.initial_size {
      diagnostics.push(
        "journal: record ends where the page number stops making sense",
      )
      break
    }
    let image = view[offset + 4:offset + 4 + header.page_size].to_owned()
    let want = be_u32(view, offset + 4 + header.page_size).to_uint64()
    let got = journal_checksum(image.exact_view(), header.nonce)
    if want != got {
      diagnostics.push("journal: record checksum mismatch, stopping")
      break
    }
    records.push({ page, image, })
    read += 1
    offset += record_size
  }
  if read < limit && diagnostics.is_empty() {
    diagnostics.push("journal: read \{read} of \{limit} declared records")
  }
  { header: Some(header), records, diagnostics, }
}
