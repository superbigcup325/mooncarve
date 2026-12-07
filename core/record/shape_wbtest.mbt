///|
test "a record's shape comes from its header alone" {
  let encoded = encode_record([Text("abc"), Blob(b"\x00\x01"), Integer(7L)])
  let shape = record_shape(encoded.exact_view())
  match shape {
    Some((length, columns)) => {
      inspect(length.to_string(), content=encoded.length().to_string())
      inspect(columns.to_string(), content="3")
    }
    None => inspect("none", content="shape")
  }
}

///|
test "a cut header has no shape" {
  let encoded = encode_record([Text("abcdef")])
  let cut = encoded.exact_view()[0:2]
  inspect(record_shape(cut) is None, content="true")
}

///|
/// A header may declare far more body than any file holds. The sum has to be
/// accumulated in a wider type: an Int32 total wraps negative, and a negative
/// length passes a `total > bytes.length()` check.
test "a forged header cannot make the length wrap negative" {
  // Header length 6, then serial types that each declare a ~2 GiB body. Six
  // bytes of input cannot hold any of it.
  let forged : Array[Byte] = [
    b'\x06', b'\x90', b'\x80', b'\x80', b'\x80', b'\x0a',
  ]
  let bytes = Bytes::from_array(forged)
  inspect(record_length(bytes.exact_view()) is None, content="true")
  inspect(record_shape(bytes.exact_view()) is None, content="true")
}

///|
test "a body that exactly fills the input is accepted" {
  let encoded = encode_record([Text("abc")])
  match record_length(encoded.exact_view()) {
    Some(length) =>
      inspect(length.to_string(), content=encoded.length().to_string())
    None => fail("a complete record has a length")
  }
}
