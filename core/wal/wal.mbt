// WAL parsing: header, frames, running checksums and commit boundaries.
// Pure: operates on the `-wal` file's bytes.

///|
#derive(@debug.Debug)
pub(all) struct WalHeader {
  /// true when the checksum is computed over big-endian words.
  big_endian : Bool
  version : Int32
  page_size : Int32
  checkpoint : Int32
  salt1 : UInt32
  salt2 : UInt32
}

///|
pub(all) struct WalFrame {
  /// 1-based frame index in the file.
  index : Int32
  /// Page number this frame holds an image of.
  page : Int32
  /// Non-zero on a commit boundary: the database size after that commit.
  commit_size : Int32
  image : Bytes
}

///|
pub(all) struct Wal {
  header : WalHeader?
  /// Frames up to the last commit. Trailing uncommitted frames are dropped.
  frames : Array[WalFrame]
  /// Frames that were present but uncommitted.
  dropped : Int32
  diagnostics : Array[String]
}

///|
fn word_at(bytes : BytesView, offset : Int32, big_endian : Bool) -> UInt32 {
  let a = bytes[offset].to_uint()
  let b = bytes[offset + 1].to_uint()
  let c = bytes[offset + 2].to_uint()
  let d = bytes[offset + 3].to_uint()
  if big_endian {
    (a << 24) | (b << 16) | (c << 8) | d
  } else {
    (d << 24) | (c << 16) | (b << 8) | a
  }
}

///|
fn u32_mask(value : UInt64) -> UInt64 {
  value & 0xffffffffUL
}

///|
/// SQLite's running checksum: two 32-bit accumulators folded over 8-byte pairs.
/// Returns the pair `(s0, s1)` after consuming `bytes`.
pub fn wal_checksum(
  bytes : BytesView,
  big_endian : Bool,
  seed0 : UInt64,
  seed1 : UInt64,
) -> (UInt64, UInt64) {
  let mut s0 = seed0
  let mut s1 = seed1
  let mut offset = 0
  while bytes.length() - offset >= 8 {
    let x0 = word_at(bytes, offset, big_endian).to_uint64()
    let x1 = word_at(bytes, offset + 4, big_endian).to_uint64()
    s0 = u32_mask(s0 + x0 + s1)
    s1 = u32_mask(s1 + x1 + s0)
    offset += 8
  }
  (s0, s1)
}

///|
/// Parse a `-wal` file. Anything malformed stops the walk at that point and
/// keeps what was already validated: a torn WAL must never abort the analysis.
pub fn parse_wal(bytes : Bytes, expected_page_size : Int32) -> Wal {
  let diagnostics : Array[String] = []
  let frames : Array[WalFrame] = []
  let view = bytes.exact_view()
  if bytes.length() < 32 {
    if bytes.length() > 0 {
      diagnostics.push("wal: shorter than a header")
    }
    return { header: None, frames, dropped: 0, diagnostics, }
  }
  let magic = word_at(view, 0, true)
  if magic != 0x377f0682U && magic != 0x377f0683U {
    diagnostics.push("wal: bad magic")
    return { header: None, frames, dropped: 0, diagnostics, }
  }
  let big_endian = magic == 0x377f0683U
  let header : WalHeader = {
    big_endian,
    version: word_at(view, 4, true).reinterpret_as_int(),
    page_size: word_at(view, 8, true).reinterpret_as_int(),
    checkpoint: word_at(view, 12, true).reinterpret_as_int(),
    salt1: word_at(view, 16, true),
    salt2: word_at(view, 20, true),
  }
  let (s0, s1) = wal_checksum(view[:24], big_endian, 0UL, 0UL)
  let want0 = word_at(view, 24, true).to_uint64()
  let want1 = word_at(view, 28, true).to_uint64()
  if s0 != want0 || s1 != want1 {
    diagnostics.push("wal: header checksum mismatch")
    return { header: None, frames, dropped: 0, diagnostics, }
  }
  // SQLite writes 3007000. A different version means a format this build does
  // not know, and guessing at it would report frames from bytes that are not
  // frames.
  if header.version != 3007000 {
    diagnostics.push("wal: version \{header.version} is not 3007000; not read")
    return { header: Some(header), frames, dropped: 0, diagnostics, }
  }
  if header.page_size < 512 ||
    header.page_size > 65536 ||
    (header.page_size & (header.page_size - 1)) != 0 ||
    header.page_size != expected_page_size {
    diagnostics.push("wal: page size differs from the database")
    return { header: Some(header), frames, dropped: 0, diagnostics, }
  }
  let mut index = 0
  let mut offset = 32
  let mut run0 = s0
  let mut run1 = s1
  let pending : Array[WalFrame] = []
  let frame_size = 24 + header.page_size
  while bytes.length() - offset >= frame_size {
    let frame_header = view[offset:offset + 24]
    let page = word_at(frame_header, 0, true)
    let commit_raw = word_at(frame_header, 4, true)
    let salt1 = word_at(frame_header, 8, true)
    let salt2 = word_at(frame_header, 12, true)
    if salt1 != header.salt1 || salt2 != header.salt2 {
      diagnostics.push("wal: frame salt differs, stopping")
      break
    }
    let (c0, c1) = wal_checksum(frame_header[:8], big_endian, run0, run1)
    let data = view[offset + 24:offset + frame_size]
    let (d0, d1) = wal_checksum(data, big_endian, c0, c1)
    if d0 != word_at(frame_header, 16, true).to_uint64() ||
      d1 != word_at(frame_header, 20, true).to_uint64() {
      diagnostics.push("wal: frame checksum mismatch, stopping")
      break
    }
    // Both fields are read as Int32 downstream: the page number indexes pages
    // and the commit size is multiplied by the page size to size the view. A
    // value with the high bit set is negative once reinterpreted, so it is
    // refused here rather than handed on as a negative page or length.
    if page < 1U || page > 0x7FFFFFFFU {
      diagnostics.push("wal: frame page number is out of range, stopping")
      break
    }
    if commit_raw > 0x7FFFFFFFU {
      diagnostics.push("wal: frame commit size is out of range, stopping")
      break
    }
    run0 = d0
    run1 = d1
    let image = data.to_owned()
    pending.push({
      index,
      page: page.reinterpret_as_int(),
      commit_size: commit_raw.reinterpret_as_int(),
      image,
    })
    if commit_raw != 0U {
      for frame in pending {
        frames.push(frame)
      }
      pending.clear()
    }
    index += 1
    offset += frame_size
  }
  let dropped = pending.length()
  if dropped > 0 {
    diagnostics.push("wal: trailing frames were not committed")
  }
  { header: Some(header), frames, dropped, diagnostics, }
}

///|
/// Visit images a reader could see at a commit, newest first. A cache spill
/// can write a page several times before commit. Only its last write counts.
fn visit_committed(wal : Wal, visit : (WalFrame, Bool) -> Unit) -> Unit {
  let transaction : Set[Int32] = Set([])
  let newer : Set[Int32] = Set([])
  let mut commit_size = 0
  let mut surviving_size = 0x7FFFFFFF
  for i in 0..<wal.frames.length() {
    let frame = wal.frames[wal.frames.length() - 1 - i]
    if frame.commit_size != 0 {
      transaction.clear()
      commit_size = frame.commit_size
      surviving_size = surviving_size.min(commit_size)
    }
    if frame.page > commit_size || transaction.contains(frame.page) {
      continue
    }
    transaction.insert(frame.page)
    visit(frame, frame.page <= surviving_size && !newer.contains(frame.page))
    newer.insert(frame.page)
  }
}

///|
/// The images visible at the last commit.
pub fn current_pages(wal : Wal) -> Map[Int32, Bytes] {
  let pages : Map[Int32, Bytes] = Map([])
  visit_committed(wal, (frame, current) => {
    if current {
      pages.set(frame.page, frame.image)
    }
  })
  pages
}

///|
/// Formerly visible images replaced or truncated by a later commit, oldest first.
pub fn history_pages(wal : Wal) -> Array[(Int32, Bytes)] {
  let older : Array[(Int32, Bytes)] = []
  visit_committed(wal, (frame, current) => {
    if !current {
      older.push((frame.page, frame.image))
    }
  })
  older.rev()
}
