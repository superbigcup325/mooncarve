///|
#derive(Eq, @debug.Debug)
pub(all) enum PageKind {
  InteriorTable
  LeafTable
  InteriorIndex
  LeafIndex
  Overflow
  FreelistTrunk
  FreelistLeaf
  Ptrmap
  Lock
  Unknown(Int32)
}

///|
pub fn btree_kind_of(raw : Int32) -> PageKind {
  match raw {
    2 => InteriorIndex
    5 => InteriorTable
    10 => LeafIndex
    13 => LeafTable
    _ => Unknown(raw)
  }
}

///|
pub(all) struct Page {
  id : Int32
  bytes : BytesView
  usable_size : Int32
}

///|
pub fn Page::usable_bytes(self : Page) -> BytesView raise PageError {
  if self.usable_size < 480 ||
    self.usable_size > 65536 ||
    self.usable_size > self.bytes.length() {
    raise BadUsableSize(self.usable_size)
  }
  self.bytes[:self.usable_size]
}

///|
#derive(Eq, @debug.Debug)
pub(all) struct ByteRange {
  start : Int32
  len : Int32
}

///|
pub(all) struct BtreeLayout {
  kind : PageKind
  pointers : ByteRange
  content_start : Int32
  first_freeblock : Int32
  fragment_count : Int32
  right_child : UInt32?
}

///|
pub fn btree_layout(page : Page) -> BtreeLayout raise PageError {
  let bytes = page.usable_bytes()
  let start = if page.id == 1 { 100 } else { 0 }
  let kind = btree_kind_of(read_u8(bytes, start))
  let right_child = match kind {
    InteriorTable | InteriorIndex => Some(read_u32(bytes, start + 8))
    LeafTable | LeafIndex => None
    _ => raise NotBtreePage(kind)
  }
  let pointers_start = start + (if right_child is Some(_) { 12 } else { 8 })
  let pointers_len = 2 * read_u16(bytes, start + 3)
  let raw_content_start = read_u16(bytes, start + 5)
  let content_start = if raw_content_start == 0 {
    65536
  } else {
    raw_content_start
  }
  if pointers_start + pointers_len > content_start ||
    content_start > bytes.length() {
    raise BadCellArea(pointers_start + pointers_len, content_start)
  }
  let fragment_count = read_u8(bytes, start + 7)
  if fragment_count > 60 {
    raise BadFragmentCount(fragment_count)
  }
  {
    kind,
    pointers: { start: pointers_start, len: pointers_len, },
    content_start,
    first_freeblock: read_u16(bytes, start + 1),
    fragment_count,
    right_child,
  }
}

///|
/// Return page-relative half-open ranges. A fragment count cannot locate
/// individual fragments. Freeblock ranges include their four metadata bytes.
pub fn free_regions(page : Page) -> Array[ByteRange] raise PageError {
  let layout = btree_layout(page)
  let bytes = page.usable_bytes()
  let ranges : Array[ByteRange] = []
  let pointers_end = layout.pointers.start + layout.pointers.len
  if pointers_end < layout.content_start {
    ranges.push({
      start: pointers_end,
      len: layout.content_start - pointers_end,
    })
  }
  let mut offset = layout.first_freeblock
  let mut min_offset = layout.content_start
  while offset != 0 {
    if offset < min_offset || offset > bytes.length() - 4 {
      raise BadFreeblock(offset)
    }
    let next = read_u16(bytes, offset)
    let size = read_u16(bytes, offset + 2)
    if size < 4 || size > bytes.length() - offset {
      raise BadFreeblock(offset)
    }
    let end = offset + size
    // Increasing, disjoint links rule out cycles without a visited set.
    min_offset = end
    if ranges.last() is Some(previous) &&
      previous.start + previous.len == offset {
      ignore(ranges.pop())
      ranges.push({ start: previous.start, len: end - previous.start, })
    } else {
      ranges.push({ start: offset, len: size, })
    }
    offset = next
  }
  ranges
}

///|
/// Each freeblock in ascending page offset, header included, coalescing
/// nothing. Carving needs the individual freed slots: the exact-tiling test is
/// per slot, so a merged range cannot be used.
pub fn free_blocks(page : Page) -> Array[ByteRange] raise PageError {
  let layout = btree_layout(page)
  let bytes = page.usable_bytes()
  let blocks : Array[ByteRange] = []
  let mut offset = layout.first_freeblock
  let mut min_offset = layout.content_start
  while offset != 0 {
    if offset < min_offset || offset > bytes.length() - 4 {
      raise BadFreeblock(offset)
    }
    let next = read_u16(bytes, offset)
    let size = read_u16(bytes, offset + 2)
    if size < 4 || size > bytes.length() - offset {
      raise BadFreeblock(offset)
    }
    blocks.push({ start: offset, len: size, })
    min_offset = offset + size
    offset = next
  }
  blocks
}
