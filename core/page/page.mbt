/// SQLite database file layout: the 100-byte header and the page size it
/// declares.
///
/// This package is pure computation over a byte range. A caller supplies the
/// bytes; nothing here opens a file, so the same code runs in the browser and
/// in the native CLI.

///|
/// Everything that can be wrong with the file header.
pub(all) suberror PageError {
  /// Fewer bytes than the header needs: available bytes, required bytes.
  Truncated(Int32, Int32)
  /// The header does not begin with "SQLite format 3\0".
  BadMagic
  /// The page-size field is not 512..65536 in a power of two.
  BadPageSize(Int32)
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
/// The fields of the 100-byte header this project needs. Fields a reader may
/// later need are added here rather than re-parsed elsewhere.
pub(all) struct FileHeader {
  page_size : Int32
  page_count : Int32
  encoding : TextEncoding
  /// Bytes reserved per page for extensions; the usable page size is
  /// `page_size - reserved_bytes`.
  reserved_bytes : Int32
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
  raise BadPageSize(raw)
}
