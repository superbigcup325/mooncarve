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
/// Compatibility entry point. Its nine-byte result uses the original
/// layout of this API. On-disk consumers use decode_sqlite_varint.
pub fn decode_varint(
  bytes : Bytes,
  offset : Int32,
) -> (Int64, Int32) raise RecordError {
  let (value, width) = decode_sqlite_varint(bytes, offset)
  if width == 9 {
    (
      (value.reinterpret_as_uint64() >> 8).reinterpret_as_int64() |
      (value << 56),
      width,
    )
  } else {
    (value, width)
  }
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
      raise Truncated(n, n)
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
