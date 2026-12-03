///|
test "encoding a record round-trips through the decoder" {
  let values : Array[Value] = [
    Null,
    Integer(0L),
    Integer(1L),
    Integer(-100L),
    Integer(-32768L),
    Integer(8388607L),
    Integer(-140737488355328L),
    Integer(9223372036854775807L),
    Real(1.5),
    Text("héllo"),
    Text(""),
    Blob(b"\x00\xff"),
  ]
  let encoded = encode_record(values)
  let decoded = decode_record(encoded.exact_view(), @page.Utf8)
  inspect(decoded.values.length().to_string(), content="12")
  inspect(decoded.values[0] is Null, content="true")
  inspect(decoded.values[3] is Integer(-100L), content="true")
  inspect(decoded.values[7] is Integer(9223372036854775807L), content="true")
  inspect(decoded.values[8] is Real(_), content="true")
  inspect(decoded.values[9] is Text("héllo"), content="true")
  inspect(decoded.values[10] is Text(""), content="true")
  inspect(decoded.values[11] is Blob(_), content="true")
}

///|
test "a blob stays a blob and text stays text" {
  // Serial types are the thing that matters here: even codes are BLOB, odd are
  // TEXT, and swapping them silently turns binary data into invalid UTF-8.
  let encoded = encode_record([Text("ab")])
  let decoded = decode_record(encoded.exact_view(), @page.Utf8)
  inspect(decoded.header.columns[0] is Text(2), content="true")
  let binary = encode_record([Blob(b"\x00\xff")])
  let back = decode_record(binary.exact_view(), @page.Utf8)
  inspect(back.header.columns[0] is Blob(2), content="true")
}

///|
test "varint encoding matches the decoder for the edge values" {
  for value in [0UL, 1UL, 127UL, 128UL, 16383UL, 16384UL, 0xffffffffUL] {
    let bytes = Bytes::from_array(encode_varint(value))
    let (decoded, width) = decode_sqlite_varint(bytes.exact_view(), 0)
    inspect(decoded.reinterpret_as_uint64() == value, content="true")
    inspect(width.to_string(), content=bytes.length().to_string())
  }
}
