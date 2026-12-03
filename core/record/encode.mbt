// Record encoding: the inverse of decode, used when a recovery is written back out
// as a database rather than as a report.

///|
/// SQLite's varint: seven bits per byte, big-endian, high bit set on every byte
/// that is followed by another. Values that need nine bytes use the ninth for a
/// full eight bits, which is how negative rowids are stored — so this is not the
/// same as a generic base-128 encoder.
pub fn encode_varint(value : UInt64) -> Array[Byte] {
  if value <= 0x7fUL {
    return [value.to_byte()]
  }
  if value < 72057594037927936UL {
    // Up to eight bytes of seven bits.
    let reversed : Array[Byte] = []
    let mut remaining = value
    while remaining > 0UL {
      reversed.push((remaining & 0x7fUL).to_byte())
      remaining = remaining >> 7
    }
    let out : Array[Byte] = []
    let mut index = reversed.length() - 1
    while index > 0 {
      out.push(reversed[index] | b'\x80')
      index -= 1
    }
    out.push(reversed[0])
    return out
  }
  let out : Array[Byte] = Array::make(9, b'\x00')
  out[8] = (value & 0xffUL).to_byte()
  let mut remaining = value >> 8
  let mut index = 7
  while index >= 0 {
    out[index] = ((remaining & 0x7fUL) | 0x80UL).to_byte()
    remaining = remaining >> 7
    index -= 1
  }
  out
}

///|
/// Serial type for a value, plus the body bytes it needs. Text is written as
/// UTF-8 so a rebuilt database has one encoding, whatever the source used.
fn encode_value(value : Value) -> (Int64, Array[Byte]) {
  match value {
    Null => (0L, [])
    Integer(0L) => (8L, [])
    Integer(1L) => (9L, [])
    Integer(n) =>
      if n >= -128L && n <= 127L {
        (1L, [n.to_byte()])
      } else if n >= -32768L && n <= 32767L {
        (2L, [(n >> 8).to_byte(), n.to_byte()])
      } else if n >= -8388608L && n <= 8388607L {
        (3L, [(n >> 16).to_byte(), (n >> 8).to_byte(), n.to_byte()])
      } else if n >= -2147483648L && n <= 2147483647L {
        (
          4L,
          [
            (n >> 24).to_byte(),
            (n >> 16).to_byte(),
            (n >> 8).to_byte(),
            n.to_byte(),
          ],
        )
      } else if n >= -140737488355328L && n <= 140737488355327L {
        (
          5L,
          [
            (n >> 40).to_byte(),
            (n >> 32).to_byte(),
            (n >> 24).to_byte(),
            (n >> 16).to_byte(),
            (n >> 8).to_byte(),
            n.to_byte(),
          ],
        )
      } else {
        (
          6L,
          [
            (n >> 56).to_byte(),
            (n >> 48).to_byte(),
            (n >> 40).to_byte(),
            (n >> 32).to_byte(),
            (n >> 24).to_byte(),
            (n >> 16).to_byte(),
            (n >> 8).to_byte(),
            n.to_byte(),
          ],
        )
      }
    Real(d) => {
      let bits = d.reinterpret_as_uint64()
      let bytes : Array[Byte] = []
      let mut index = 7
      while index >= 0 {
        bytes.push((bits >> (index * 8)).to_byte())
        index -= 1
      }
      (7L, bytes)
    }
    Text(s) => {
      // UTF-8, whatever the source database used: a rebuilt file declares one
      // encoding, so a UTF-16 source is transcoded rather than copied.
      let bytes : Array[Byte] = []
      for byte in @utf8.encode(s) {
        bytes.push(byte)
      }
      (13L + 2L * bytes.length().to_int64(), bytes)
    }
    Blob(b) => {
      let bytes : Array[Byte] = []
      for byte in b {
        bytes.push(byte)
      }
      (12L + 2L * bytes.length().to_int64(), bytes)
    }
  }
}

///|
/// Encode a row as SQLite stores it: header size, serial types, then the body.
pub fn encode_record(values : Array[Value]) -> Bytes {
  let serials : Array[Int64] = []
  let body : Array[Byte] = []
  for value in values {
    let (serial, bytes) = encode_value(value)
    serials.push(serial)
    for byte in bytes {
      body.push(byte)
    }
  }
  let type_bytes : Array[Byte] = []
  for serial in serials {
    for byte in encode_varint(serial.reinterpret_as_uint64()) {
      type_bytes.push(byte)
    }
  }
  let header_size = 1 + type_bytes.length()
  let out : Array[Byte] = []
  for byte in encode_varint(header_size.to_uint64()) {
    out.push(byte)
  }
  for byte in type_bytes {
    out.push(byte)
  }
  for byte in body {
    out.push(byte)
  }
  Bytes::from_array(out)
}
