///|
fn repeat(byte : Byte, count : Int32) -> Bytes {
  Bytes::from_array(Array::make(count, byte))
}

///|
test "sha256 matches the FIPS 180-4 vectors" {
  inspect(
    sha256_hex(b""),
    content="e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855",
  )
  inspect(
    sha256_hex(b"abc"),
    content="ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad",
  )
  inspect(
    sha256_hex(b"abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq"),
    content="248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1",
  )
}

///|
/// 55, 56 and 64 bytes land in a different number of blocks, and the length
/// field has to be big-endian.
test "sha256 padding boundaries" {
  inspect(
    sha256_hex(repeat(b'a', 55)),
    content="9f4390f8d30c2dd92ec9f095b65e2b9ae9b0a925a5258e241c9f1e910f734318",
  )
  inspect(
    sha256_hex(repeat(b'a', 56)),
    content="b35439a4ac6f0948b6d6f9e3c6af0f5f590ce20f1bde7090ef7970686ec6738a",
  )
  inspect(
    sha256_hex(repeat(b'a', 64)),
    content="ffe054fe7ae0cb6dc65c3af9b61d5209f439851db43d0ba5997337df154668eb",
  )
}

///|
test "sha256 is stable for a megabyte of a" {
  inspect(
    sha256_hex(repeat(b'a', 1000000)),
    content="cdc76e5c9914fb9281a1c7e284d73e67f1809a48a497200e046d39ccc7112cd0",
  )
}
