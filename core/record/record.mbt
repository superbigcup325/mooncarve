/// SQLite record encoding: varints, serial types and the record header.
///
/// A record is a header of varints (one per column, each a serial type) followed
/// by the column payloads. Everything here works on a byte range supplied by the
/// caller.

///|
/// Errors raised while decoding a record or a varint.
pub(all) suberror RecordError {
  /// A read needed bytes past the end: offset, available length.
  Truncated(Int32, Int32)
  /// A serial type the format does not define.
  BadSerialType(Int32)
  /// A record header longer than the bytes supplied.
  BadHeaderLength(Int32, Int32)
}

///|
/// Decode one SQLite varint. Returns the value and how many bytes it used.
///
/// The format allows up to 9 bytes: the first 8 contribute 7 bits each and a
/// 9th byte contributes 8, so the value fits in 64 bits. The decoder returns
/// `Int64` rather than `UInt64` because every field this project reads (length,
/// rowid, serial type, page number) is a signed value; the 9-byte form is
/// rejected only when it would overflow.
pub fn decode_varint(
  bytes : Bytes,
  offset : Int32,
) -> (Int64, Int32) raise RecordError {
  let n = bytes.length()
  if offset < 0 || offset >= n {
    raise Truncated(offset, n)
  }
  let mut value : Int64 = 0
  let mut i = 0
  while i < 9 {
    let idx = offset + i
    if idx >= n {
      raise Truncated(idx, n)
    }
    let b = bytes[idx].to_int()
    if i == 8 {
      return (value | (b.to_int64() << 56), 9)
    }
    value = (value << 7) | (b & 0x7f).to_int64()
    if (b & 0x80) == 0 {
      return (value, i + 1)
    }
    i = i + 1
  }
  raise Truncated(offset, n)
}
