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
