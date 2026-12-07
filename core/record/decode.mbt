///|
#derive(Eq, @debug.Debug)
pub(all) enum SerialType {
  Null
  Integer(Int32)
  Real
  Zero
  One
  Blob(Int32)
  Text(Int32)
}

///|
#derive(Eq, @debug.Debug)
pub(all) enum Value {
  Null
  Integer(Int64)
  Real(Double)
  Blob(Bytes)
  Text(String)
}

///|
#derive(Eq, @debug.Debug)
pub(all) struct RecordHeader {
  len : Int32
  columns : Array[SerialType]
}

///|
pub(all) struct Record {
  header : RecordHeader
  values : Array[Value]
  raw : BytesView
}

///|
/// Serial types 10 and 11 are reserved and have no database record encoding.
pub fn serial_type_of(code : Int64) -> SerialType raise RecordError {
  match code {
    0L => Null
    1L | 2L | 3L | 4L => Integer(code.to_int())
    5L => Integer(6)
    6L => Integer(8)
    7L => Real
    8L => Zero
    9L => One
    10L | 11L => raise BadSerialType(code.to_int())
    _ => {
      if code < 12L || (code - 12L) / 2L > 2147483647L {
        raise BadSerialCode(code)
      }
      let len = ((code - 12L) / 2L).to_int()
      if (code & 1L) == 0L {
        Blob(len)
      } else {
        Text(len)
      }
    }
  }
}

///|
/// SQLite's highest supported SQLITE_MAX_COLUMN is 32767 (default 2000).
/// Check before appending so forged headers cannot allocate without bound.
pub fn decode_record_header(
  bytes : BytesView,
) -> RecordHeader raise RecordError {
  let (size, width) = decode_sqlite_varint(bytes, 0)
  if size < 0L || size > 2147483647L {
    raise BadHeaderSize(size)
  }
  let len = size.to_int()
  if len <= width || len > bytes.length() {
    raise BadHeaderLength(len, bytes.length())
  }
  let header = bytes[:len]
  let columns = []
  let mut offset = width
  while offset < len {
    if columns.length() == 32767 {
      raise TooManyColumns(32767)
    }
    let (code, consumed) = decode_sqlite_varint(header, offset) catch {
      Truncated(_, _) => raise BadHeaderLength(len, offset)
      e => raise e
    }
    columns.push(serial_type_of(code))
    offset += consumed
  }
  { len, columns, }
}

///|
fn decode_text(
  bytes : BytesView,
  encoding : @page.TextEncoding,
  offset : Int32,
) -> String raise RecordError {
  match encoding {
    Utf8 =>
      @utf8.decode(bytes) catch {
        @utf8.Malformed(_) => raise BadText(offset)
      }
    Utf16Le | Utf16Be => {
      let endianness = if encoding == Utf16Le {
        @utf16.Little
      } else {
        @utf16.Big
      }
      @utf16.decode(bytes, endianness~) catch {
        @utf16.Malformed(_) => raise BadText(offset)
      }
    }
  }
}

///|
pub fn decode_record(
  bytes : BytesView,
  encoding : @page.TextEncoding,
) -> Record raise RecordError {
  let header = decode_record_header(bytes)
  let values = []
  let mut offset = header.len
  for column in header.columns {
    let len = match column {
      Integer(n) | Blob(n) | Text(n) => n
      Real => 8
      Null | Zero | One => 0
    }
    if len > bytes.length() - offset {
      raise Truncated(offset, bytes.length())
    }
    let content = bytes[offset:offset + len]
    let value : Value = match column {
      Null => Null
      Zero => Integer(0L)
      One => Integer(1L)
      Blob(_) => Blob(content.to_owned())
      Text(_) => Text(decode_text(content, encoding, offset))
      Integer(_) | Real => {
        let mut bits = if content[0].to_int() >= 128 { -1L } else { 0L }
        for byte in content {
          bits = (bits << 8) | byte.to_int().to_int64()
        }
        if column == Real {
          Real(bits.reinterpret_as_double())
        } else {
          Integer(bits)
        }
      }
    }
    values.push(value)
    offset += len
  }
  if offset != bytes.length() {
    raise TrailingBytes(offset, bytes.length())
  }
  { header, values, raw: bytes, }
}

///|
/// Bytes one column of this serial type occupies in the record body.
pub fn body_size(serial : SerialType) -> Int32 {
  match serial {
    Null => 0
    Zero => 0
    One => 0
    Integer(size) => size
    Real => 8
    Blob(len) => len
    Text(len) => len
  }
}

///|
/// Record length and column count from the header alone: no values are decoded, so
/// a caller can reject a candidate reading without paying for a full decode.
pub fn record_shape(bytes : BytesView) -> (Int32, Int32)? {
  shape_of(bytes)
}

///|
/// The one place the header's declared length is summed. The accumulation is in
/// Int64: a forged header can declare a hundred two-gigabyte columns, and an
/// Int32 sum wraps negative — a negative length then passes the bound check and
/// the caller tiles a slot with a nonsense size.
fn shape_of(bytes : BytesView) -> (Int32, Int32)? {
  let header = decode_record_header(bytes) catch { _ => return None }
  let mut total = header.len.to_int64()
  for serial in header.columns {
    total += body_size(serial).to_int64()
  }
  if total > bytes.length().to_int64() || total > 0x7FFFFFFFL {
    return None
  }
  Some((total.to_int(), header.columns.length()))
}

///|
/// Total length of the record starting at byte 0, header included. Carving uses
/// this to walk a freed slot record by record: with the length known from the
/// record's own header, a slot can only be tiled in one way per start offset.
pub fn record_length(bytes : BytesView) -> Int32? {
  match shape_of(bytes) {
    Some((length, _)) => Some(length)
    None => None
  }
}

///|
/// A record whose body is cut short: the values that fit, and how many columns
/// the header declared. Used for a cell whose overflow chain cannot be followed —
/// the inline prefix is real evidence, the missing tail is not invented.
pub(all) struct RecordPrefix {
  values : Array[Value]
  declared : Int32
  complete : Bool
}

///|
pub fn decode_prefix(
  bytes : BytesView,
  encoding : @page.TextEncoding,
) -> RecordPrefix raise RecordError {
  let header = decode_record_header(bytes)
  let values : Array[Value] = []
  let mut offset = header.len
  for column in header.columns {
    let len = body_size(column)
    if len > bytes.length() - offset {
      return { values, declared: header.columns.length(), complete: false, }
    }
    let content = bytes[offset:offset + len]
    let value : Value = match column {
      Null => Null
      Zero => Integer(0L)
      One => Integer(1L)
      Blob(_) => Blob(content.to_owned())
      Text(_) => Text(decode_text(content, encoding, offset))
      Integer(_) | Real => {
        let mut bits = if content[0].to_int() >= 128 { -1L } else { 0L }
        for byte in content {
          bits = (bits << 8) | byte.to_int().to_int64()
        }
        if column == Real {
          Real(bits.reinterpret_as_double())
        } else {
          Integer(bits)
        }
      }
    }
    values.push(value)
    offset += len
  }
  { values, declared: header.columns.length(), complete: true, }
}
