/// SQLite record encoding: varints, serial types and the record header.
///
/// A record is a header of varints (one per column, each a serial type) followed
/// by the column payloads. Everything here works on a byte range supplied by the
/// caller.

///|
/// Errors raised while decoding a record or a varint.
#derive(@debug.Debug)
pub(all) suberror RecordError {
  /// A read needed bytes past the end: offset, available length.
  Truncated(Int32, Int32)
  /// A serial type the format does not define.
  BadSerialType(Int32)
  /// A record header has no serial types or extends outside the available bytes.
  BadHeaderLength(Int32, Int32)
  BadHeaderSize(Int64)
  BadSerialCode(Int64)
  TooManyColumns(Int32)
  BadText(Int32)
  TrailingBytes(Int32, Int32)
  BadCellOffset(Int32)
  BadPayloadSize(Int64)
  BadCellPage
}

///|
/// Compatibility entry point over `Bytes`. It decodes exactly what
/// `decode_sqlite_varint` decodes. An earlier version rotated the nine-byte
/// result into its own layout, which made a negative rowid come back as an
/// unrelated 57-bit number and made a nine-byte varint disagree with the file
/// it was read from; no caller used it and the file format has one layout.
pub fn decode_varint(
  bytes : Bytes,
  offset : Int32,
) -> (Int64, Int32) raise RecordError {
  decode_sqlite_varint(bytes, offset)
}

///|
/// Read a SQLite varint within the supplied view, including signed rowids.
pub fn decode_sqlite_varint(
  bytes : BytesView,
  offset : Int32,
) -> (Int64, Int32) raise RecordError {
  let n = bytes.length()
  if offset < 0 || offset >= n {
    raise Truncated(offset, n)
  }
  let mut value : Int64 = 0
  let mut i = 0
  while i < 9 {
    if i >= n - offset {
      // Offset where the varint ran out, and the available length.
      raise Truncated(offset + i, n)
    }
    let idx = offset + i
    let b = bytes[idx].to_int()
    if i == 8 {
      return ((value << 8) | b.to_int64(), 9)
    }
    value = (value << 7) | (b & 0x7f).to_int64()
    if (b & 0x80) == 0 {
      return (value, i + 1)
    }
    i = i + 1
  }
  raise Truncated(offset, n)
}
