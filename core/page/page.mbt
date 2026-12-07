/// SQLite database file layout: the 100-byte header and the page size it
/// declares.
///
/// This package is pure computation over a byte range. A caller supplies the
/// bytes; nothing here opens a file, so the same code runs in the browser and
/// in the native CLI.

///|
/// Everything that can be wrong with the file header.
#derive(@debug.Debug)
pub(all) suberror PageError {
  /// Fewer bytes than the header needs: available bytes, required bytes.
  Truncated(Int32, Int32)
  /// The header does not begin with "SQLite format 3\0".
  BadMagic
  /// The page-size field is not 512..65536 in a power of two.
  BadPageSize(Int32)
  BadTextEncoding(Int32)
  BadVersion(Int32, Int32)
  BadUsableSize(Int32)
  BadPayloadFractions
  BadFileLength(Int32, Int32)
  BadPageCount(UInt32, Int32)
  PageOutOfRange(Int64, Int32)
  NotBtreePage(PageKind)
  BadCellArea(Int32, Int32)
  BadFragmentCount(Int32)
  BadFreeblock(Int32)
}

///|
/// Text encoding of the strings stored in the database. The header stores
/// 1, 2 and 3; anything else is treated as a corrupt header by the reader.
#derive(Eq, @debug.Debug)
pub(all) enum TextEncoding {
  Utf8
  Utf16Le
  Utf16Be
}

///|
/// The declared fields of the 100-byte SQLite database header.
pub(all) struct FileHeader {
  magic : BytesView
  page_size : Int32
  write_version : Int32
  read_version : Int32
  reserved_bytes : Int32
  max_payload_fraction : Int32
  min_payload_fraction : Int32
  leaf_payload_fraction : Int32
  change_counter : UInt32
  page_count : UInt32
  freelist_trunk : UInt32
  freelist_count : UInt32
  schema_cookie : UInt32
  schema_format : UInt32
  suggested_cache_size : Int32
  largest_root_page : UInt32
  encoding : TextEncoding
  user_version : Int32
  incremental_vacuum : UInt32
  application_id : UInt32
  expansion : BytesView
  version_valid_for : UInt32
  sqlite_version : UInt32
}

///|
/// The page size the header field denotes. The field is 16-bit, so 1 encodes
/// 65536, which cannot be written literally.
pub fn page_size_of(raw : Int32) -> Int32 raise PageError {
  if raw == 1 {
    return 65536
  }
  let ok = raw >= 512 && raw <= 65536 && (raw & (raw - 1)) == 0
  if !ok {
    raise BadPageSize(raw)
  }
  raw
}

///|
/// Decode the text-encoding field: 1 = UTF-8, 2 = UTF-16le, 3 = UTF-16be.
pub fn text_encoding_of(raw : Int32) -> TextEncoding raise PageError {
  if raw == 1 {
    return Utf8
  }
  if raw == 2 {
    return Utf16Le
  }
  if raw == 3 {
    return Utf16Be
  }
  raise BadTextEncoding(raw)
}

///|
fn check_span(
  bytes : BytesView,
  offset : Int32,
  len : Int32,
) -> Unit raise PageError {
  if offset < 0 || offset > bytes.length() || len > bytes.length() - offset {
    // The enum's contract: how many bytes were available at `offset`, and how
    // many the read needed. Reporting the offset here made a diagnostic read
    // like a byte count.
    raise Truncated((bytes.length() - offset).max(0), len)
  }
}

///|
pub fn read_u8(bytes : BytesView, offset : Int32) -> Int32 raise PageError {
  check_span(bytes, offset, 1)
  bytes[offset].to_int()
}

///|
pub fn read_u16(bytes : BytesView, offset : Int32) -> Int32 raise PageError {
  check_span(bytes, offset, 2)
  (bytes[offset].to_int() << 8) | bytes[offset + 1].to_int()
}

///|
pub fn read_u32(bytes : BytesView, offset : Int32) -> UInt32 raise PageError {
  check_span(bytes, offset, 4)
  let mut value = 0U
  for byte in bytes[offset:offset + 4] {
    value = (value << 8) | byte.to_uint()
  }
  value
}

///|
pub fn read_header(bytes : BytesView) -> FileHeader raise PageError {
  if bytes.length() < 100 {
    raise Truncated(bytes.length(), 100)
  }
  let magic = bytes[:16]
  if !(magic is [.. b"SQLite format 3\x00"]) {
    raise BadMagic
  }
  let page_size = page_size_of(read_u16(bytes, 16))
  let write_version = read_u8(bytes, 18)
  let read_version = read_u8(bytes, 19)
  if write_version < 1 ||
    write_version > 2 ||
    read_version < 1 ||
    read_version > 2 {
    raise BadVersion(write_version, read_version)
  }
  let reserved_bytes = read_u8(bytes, 20)
  if page_size - reserved_bytes < 480 {
    raise BadUsableSize(page_size - reserved_bytes)
  }
  let max_payload_fraction = read_u8(bytes, 21)
  let min_payload_fraction = read_u8(bytes, 22)
  let leaf_payload_fraction = read_u8(bytes, 23)
  if max_payload_fraction != 64 ||
    min_payload_fraction != 32 ||
    leaf_payload_fraction != 32 {
    raise BadPayloadFractions
  }
  let raw_encoding = read_u32(bytes, 56)
  let schema_format = read_u32(bytes, 44)
  // An empty SQLite database produced by VACUUM has no encoding yet.
  let encoding = if raw_encoding == 0U && schema_format == 0U {
    Utf8
  } else {
    text_encoding_of(raw_encoding.reinterpret_as_int())
  }
  {
    magic,
    page_size,
    write_version,
    read_version,
    reserved_bytes,
    max_payload_fraction,
    min_payload_fraction,
    leaf_payload_fraction,
    change_counter: read_u32(bytes, 24),
    page_count: read_u32(bytes, 28),
    freelist_trunk: read_u32(bytes, 32),
    freelist_count: read_u32(bytes, 36),
    schema_cookie: read_u32(bytes, 40),
    schema_format,
    suggested_cache_size: read_u32(bytes, 48).reinterpret_as_int(),
    largest_root_page: read_u32(bytes, 52),
    encoding,
    user_version: read_u32(bytes, 60).reinterpret_as_int(),
    incremental_vacuum: read_u32(bytes, 64),
    application_id: read_u32(bytes, 68),
    expansion: bytes[72:92],
    version_valid_for: read_u32(bytes, 92),
    sqlite_version: read_u32(bytes, 96),
  }
}
