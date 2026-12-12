///|
test "checksum matches the reference vectors" {
  let raw : Array[Byte] = []
  for i in 0..<16 {
    raw.push(i.to_byte())
  }
  let bytes = Bytes::from_array(raw)
  let (le0, le1) = wal_checksum(bytes.exact_view(), false, 0UL, 0UL)
  inspect(le0.to_uint().to_string(), content="403968012")
  inspect(le1.to_uint().to_string(), content="824845084")
  let (be0, be1) = wal_checksum(bytes.exact_view(), true, 0UL, 0UL)
  inspect(be0.to_uint().to_string(), content="202380312")
  inspect(be1.to_uint().to_string(), content="472066609")
  let (s0, s1) = wal_checksum(
    bytes.exact_view(),
    false,
    0x11223344UL,
    0x55667788UL,
  )
  inspect(s0.to_uint().to_string(), content="982244652")
  inspect(s1.to_uint().to_string(), content="261165712")
}

///|
/// Build a one-frame WAL for these tests: page size 512, frame page 2, commit 1.
fn tiny_wal(damage_checksum : Bool) -> Bytes {
  tiny_wal_frame(2U, 1U, damage_checksum)
}

///|
/// The same one-frame WAL with the commit field chosen by the caller.
fn tiny_wal_commit(damage_checksum : Bool, commit : UInt32) -> Bytes {
  tiny_wal_frame(2U, commit, damage_checksum)
}

///|
/// The same one-frame WAL with both the frame's page number and commit field
/// chosen by the caller. The checksums are computed over whatever is written,
/// so a test can vary either field without the checksum masking the change.
fn tiny_wal_frame(
  page : UInt32,
  commit : UInt32,
  damage_checksum : Bool,
) -> Bytes {
  let page_size = 512
  let header : Array[Byte] = Array::make(32, b'\x00')
  header[3] = b'\x82'
  header[2] = b'\x06'
  header[1] = b'\x7f'
  header[0] = b'\x37'
  header[7] = b'\x18' // version 3007000 = 0x002de218
  header[6] = b'\xe2'
  header[5] = b'\x2d'
  header[4] = b'\x00'
  header[8] = b'\x00'
  header[9] = b'\x00'
  header[10] = b'\x02'
  header[11] = b'\x00'
  header[16] = b'\x11'
  header[17] = b'\x11'
  header[18] = b'\x11'
  header[19] = b'\x11'
  header[20] = b'\x22'
  header[21] = b'\x22'
  header[22] = b'\x22'
  header[23] = b'\x22'
  let frame_header : Array[Byte] = Array::make(24, b'\x00')
  frame_header[0] = (page >> 24).to_byte()
  frame_header[1] = (page >> 16).to_byte()
  frame_header[2] = (page >> 8).to_byte()
  frame_header[3] = page.to_byte()
  frame_header[4] = (commit >> 24).to_byte()
  frame_header[5] = (commit >> 16).to_byte()
  frame_header[6] = (commit >> 8).to_byte()
  frame_header[7] = commit.to_byte()
  frame_header[8] = b'\x11'
  frame_header[9] = b'\x11'
  frame_header[10] = b'\x11'
  frame_header[11] = b'\x11'
  frame_header[12] = b'\x22'
  frame_header[13] = b'\x22'
  frame_header[14] = b'\x22'
  frame_header[15] = b'\x22'
  let frame_header_bytes = Bytes::from_array(frame_header)
  let image : Array[Byte] = Array::make(page_size, b'\x11')
  let header_bytes = Bytes::from_array(header)
  let (h0, h1) = wal_checksum(header_bytes.exact_view()[:24], false, 0UL, 0UL)
  for i in 0..<4 {
    header[24 + i] = (h0 >> (24 - 8 * i)).to_byte()
    header[28 + i] = (h1 >> (24 - 8 * i)).to_byte()
  }
  let (c0, c1) = wal_checksum(
    frame_header_bytes.exact_view()[:8],
    false,
    h0,
    h1,
  )
  let image_bytes = Bytes::from_array(image)
  let (d0, d1) = wal_checksum(image_bytes.exact_view(), false, c0, c1)
  let final0 = if damage_checksum { d0 + 1UL } else { d0 }
  for i in 0..<4 {
    frame_header[16 + i] = (final0 >> (24 - 8 * i)).to_byte()
    frame_header[20 + i] = (d1 >> (24 - 8 * i)).to_byte()
  }
  let out : Array[Byte] = []
  for i in 0..<32 {
    out.push(header[i])
  }
  for i in 0..<24 {
    out.push(frame_header[i])
  }
  for i in 0..<page_size {
    out.push(image[i])
  }
  Bytes::from_array(out)
}

///|
test "parses a committed frame and stops at a bad checksum" {
  let good = parse_wal(tiny_wal(false), 512)
  inspect(good.header is Some(_), content="true")
  inspect(good.frames.length().to_string(), content="1")
  inspect(good.frames[0].page.to_string(), content="2")
  inspect(good.frames[0].commit_size.to_string(), content="1")
  inspect(good.frames[0].image.length().to_string(), content="512")
  inspect(good.diagnostics.length().to_string(), content="0")
  // A damaged frame checksum stops the walk but keeps the header: a torn WAL
  // still describes itself, it just cannot be trusted past that frame.
  let bad = parse_wal(tiny_wal(true), 512)
  inspect(bad.header is Some(_), content="true")
  inspect(bad.frames.length().to_string(), content="0")
  inspect(bad.diagnostics.length().to_string(), content="1")
}

///|
test "empty and short sidecars are not errors" {
  let empty = parse_wal(Bytes::from_array([]), 512)
  inspect(empty.frames.length().to_string(), content="0")
  inspect(empty.diagnostics.length().to_string(), content="0")
  let short = parse_wal(Bytes::from_array(Array::make(8, b'\x00')), 512)
  inspect(short.header is None, content="true")
  inspect(short.diagnostics.length().to_string(), content="1")
}

///|
test "a commit size that cannot be a page count is refused, not reinterpreted" {
  // The field is read as Int32 and later multiplied by the page size. A value
  // with the high bit set would be negative and size an allocation on it.
  let wal = parse_wal(tiny_wal_commit(false, 0xFFFFFFFFU), 512)
  inspect(wal.frames.length().to_string(), content="0")
  inspect(wal.diagnostics.length().to_string(), content="1")
}

///|
test "a frame page number below one is refused" {
  // Page 0 does not exist; accepting it puts `page: 0` into provenance. The
  // frame's checksum is valid here, so only the page check can reject it.
  let wal = parse_wal(tiny_wal_frame(0U, 1U, false), 512)
  inspect(wal.frames.length().to_string(), content="0")
  inspect(wal.diagnostics.length().to_string(), content="1")
}

///|
test "a valid frame is still accepted after the page check" {
  let wal = parse_wal(tiny_wal_frame(7U, 1U, false), 512)
  inspect(wal.frames.length().to_string(), content="1")
  inspect(wal.frames[0].page.to_string(), content="7")
  inspect(wal.diagnostics.length().to_string(), content="0")
}

///|
test "a version this build does not know is refused, not parsed" {
  // 3007000 is what SQLite writes. A different number is a format this build
  // has no business reading frames out of.
  let raw = tiny_wal(false).to_array()
  raw[4] = b'\x00' // version 3008000 = 0x002de300
  raw[5] = b'\x2d'
  raw[6] = b'\xe3'
  raw[7] = b'\x00'
  let bytes = Bytes::from_array(raw)
  // Recompute the header checksum over the new bytes so only the version check
  // can reject the file.
  let (s0, s1) = wal_checksum(bytes.exact_view()[:24], false, 0UL, 0UL)
  let fixed = raw.copy()
  for i in 0..<4 {
    fixed[24 + i] = (s0 >> (24 - 8 * i)).to_byte()
    fixed[28 + i] = (s1 >> (24 - 8 * i)).to_byte()
  }
  let wal = parse_wal(Bytes::from_array(fixed), 512)
  inspect(wal.frames.length().to_string(), content="0")
  inspect(wal.diagnostics.length().to_string(), content="1")
}

///|
test "history contains only images visible at a commit" {
  let wal : Wal = {
    header: None,
    dropped: 0,
    diagnostics: [],
    frames: [
      { index: 1, page: 3, commit_size: 0, image: b"spill", },
      { index: 2, page: 3, commit_size: 3, image: b"visible", },
      { index: 3, page: 1, commit_size: 2, image: b"shrink", },
      { index: 4, page: 3, commit_size: 3, image: b"regrow", },
    ],
  }
  assert_eq(current_pages(wal).get(3), Some(b"regrow"))
  assert_eq(history_pages(wal), [(3, b"visible")])
}
