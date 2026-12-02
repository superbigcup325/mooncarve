/// Whitebox tests for the varint decoder.

///|
test "one byte varints" {
  assert_eq(decode_varint(b"\x00", 0), (0L, 1))
  assert_eq(decode_varint(b"\x7f", 0), (127L, 1))
}

///|
test "two byte varint" {
  assert_eq(decode_varint(b"\x81\x00", 0), (128L, 2))
  assert_eq(decode_varint(b"\xff\x7f", 0), (16383L, 2))
}

///|
test "nine byte varint is the largest value" {
  assert_eq(
    decode_varint(b"\xff\xff\xff\xff\xff\xff\xff\xff\x7f", 0),
    (0x7fffffffffffffffL, 9),
  )
}

///|
test "truncated varint raises instead of panicking" {
  let rejected = try {
    let _ = decode_varint(b"\x80", 0)
    false
  } catch {
    _ => true
  }
  assert_true(rejected)
}

///|
test "SQLite nine-byte varints place the final byte in the low bits" {
  assert_eq(
    decode_sqlite_varint(b"\xc0\x80\x80\x80\x80\x80\x80\x80\x01", 0),
    (0x8000000000000001L, 9),
  )
  assert_eq(
    decode_sqlite_varint(b"\xff\xff\xff\xff\xff\xff\xff\xff\xfe", 0),
    (-2L, 9),
  )
}

///|
test "record separates header bounds from values and decodes signed and empty fields" {
  let decoded = decode_record(
    b"\x08\x00\x03\x05\x08\x09\x0c\x0d\xff\x00\x00\xff\x00\x00\x00\x00\x00",
    @page.Utf8,
  )
  assert_eq(decoded.values, [
    Null,
    Integer(-65536L),
    Integer(-1099511627776L),
    Integer(0L),
    Integer(1L),
    Blob(b""),
    Text(""),
  ])
  guard (Ok(decode_record(b"\x02\x80\x01", @page.Utf8)) catch { e => Err(e) })
    is Err(BadHeaderLength(_, _)) else {
    fail("serial type extended into the body")
  }
}

///|
test "record decodes supplementary UTF-16 characters in either byte order" {
  assert_eq(decode_record(b"\x02\x15\x3d\xd8\x00\xde", @page.Utf16Le).values, [
    Text("😀"),
  ])
  assert_eq(decode_record(b"\x02\x15\xd8\x3d\xde\x00", @page.Utf16Be).values, [
    Text("😀"),
  ])
  guard (Ok(decode_record(b"\x02\x0f\x00", @page.Utf16Be)) catch {
      e => Err(e)
    })
    is Err(BadText(2)) else {
    fail("accepted odd-length UTF-16")
  }
}

///|
test "record header rejects a forged column count" {
  let bytes = Bytes::makei(32771, i => {
    match i {
      0 => b'\x82'
      1 => b'\x80'
      2 => b'\x03'
      _ => b'\x00'
    }
  })
  guard (Ok(decode_record(bytes, @page.Utf8)) catch { e => Err(e) })
    is Err(TooManyColumns(32767)) else {
    fail("accepted an oversized record header")
  }
}

///|
test "record headers need at least one serial type and reject reserved codes" {
  guard (Ok(decode_record_header(b"\x01")) catch { e => Err(e) })
    is Err(BadHeaderLength(1, 1)) else {
    fail("accepted a record header without columns")
  }
  guard (Ok(decode_record_header(b"\x02\x0a")) catch { e => Err(e) })
    is Err(BadSerialType(10)) else {
    fail("accepted a reserved serial code")
  }
}
