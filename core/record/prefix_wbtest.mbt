///|
test "a cut record yields the columns that survived, not invented ones" {
  // Header size 3: serial types integer(1 byte) and text(3 bytes), then the body.
  let full : Array[Byte] = [b'\x03', b'\x01', b'\x13', b'7', b'x', b'y', b'z']
  let complete = decode_prefix(Bytes::from_array(full).exact_view(), @page.Utf8)
  inspect(complete.complete, content="true")
  inspect(complete.declared.to_string(), content="2")
  inspect(complete.values.length().to_string(), content="2")
  // Cut inside the text column: only the integer survives, and the header's
  // column count still says two, so the report can say what is missing.
  let cut : Array[Byte] = [b'\x03', b'\x01', b'\x13', b'7', b'x']
  let partial = decode_prefix(Bytes::from_array(cut).exact_view(), @page.Utf8)
  inspect(partial.complete, content="false")
  inspect(partial.declared.to_string(), content="2")
  inspect(partial.values.length().to_string(), content="1")
  inspect(partial.values[0] is Integer(55L), content="true")
}
