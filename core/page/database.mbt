///|
pub struct Database {
  header : FileHeader
  page_count : Int32
  /// Pages the header claims. Larger than `page_count` when the file was cut
  /// short: a recovery tool reads what is there and says so.
  declared_page_count : Int32
  priv bytes : Bytes
}

///|
pub fn open_database(bytes : Bytes) -> Database raise PageError {
  let header = read_header(bytes)
  let count = bytes.length() / header.page_size
  if count == 0 || bytes.length() % header.page_size != 0 {
    raise BadFileLength(bytes.length(), header.page_size)
  }
  // SQLite falls back to the physical count for legacy or stale headers.
  let declared = if header.page_count != 0U &&
    header.change_counter == header.version_valid_for {
    // The count is read as Int32 everywhere downstream. A header with the high
    // bit set describes no possible file: reinterpreted it is negative, and
    // `allocation_map` would size its bitmap on that number. Refuse it here, at
    // the one place the header is trusted.
    if header.page_count > 0x7FFFFFFFU {
      raise BadPageCount(header.page_count, count)
    }
    header.page_count.reinterpret_as_int()
  } else {
    count
  }
  // A header promising more pages than the file holds means the file was cut
  // short. Clamping keeps the readable prefix analysable, which is the whole
  // point; `declared_page_count` lets the report say what is missing.
  let page_count = if declared > count { count } else { declared }
  { header, page_count, declared_page_count: declared, bytes, }
}

///|
pub fn Database::page(self : Database, id : Int64) -> Page raise PageError {
  if id < 1L || id > self.page_count.to_int64() {
    raise PageOutOfRange(id, self.page_count)
  }
  let id = id.to_int()
  let offset = (id - 1) * self.header.page_size
  {
    id,
    bytes: self.bytes[offset:offset + self.header.page_size],
    usable_size: self.header.page_size - self.header.reserved_bytes,
  }
}

///|
/// Lock and pointer-map roles follow from the page number and file header.
/// Freelist and overflow roles instead come from links to those pages.
pub fn Database::special_page_kind(self : Database, id : Int32) -> PageKind? {
  if id < 1 || id > self.page_count {
    return None
  }
  let lock = 0x40000000 / self.header.page_size + 1
  if id == lock {
    return Some(Lock)
  }
  if id >= 2 && self.header.largest_root_page != 0U {
    let stride = (self.header.page_size - self.header.reserved_bytes) / 5 + 1
    let base = id - (id - 2) % stride
    if id == (if base == lock { base + 1 } else { base }) {
      return Some(Ptrmap)
    }
  }
  None
}

///|
/// Two bits per page preserve independent reachability and freelist evidence.
pub struct PageMap {
  priv count : Int32
  priv bits : FixedArray[Byte]
}

///|
#derive(Eq, @debug.Debug)
pub(all) enum PageAllocation {
  Unreferenced
  Referenced
  Free
  Conflicting
}

///|
pub fn Database::allocation_map(self : Database) -> PageMap {
  {
    count: self.page_count,
    bits: FixedArray::make((self.page_count + 3) / 4, b'\x00'),
  }
}

///|
fn PageMap::slot(self : PageMap, id : Int32) -> (Int32, Int32) raise PageError {
  if id < 1 || id > self.count {
    raise PageOutOfRange(id.to_int64(), self.count)
  }
  let index = id - 1
  (index / 4, 2 * (index % 4))
}

///|
pub fn PageMap::mark(
  self : PageMap,
  id : Int32,
  allocation : PageAllocation,
) -> Unit raise PageError {
  let (slot, shift) = self.slot(id)
  let bits = match allocation {
    Unreferenced => 0
    Referenced => 1
    Free => 2
    Conflicting => 3
  }
  self.bits[slot] = (self.bits[slot].to_int() | (bits << shift)).to_byte()
}

///|
pub fn PageMap::allocation(
  self : PageMap,
  id : Int32,
) -> PageAllocation raise PageError {
  let (slot, shift) = self.slot(id)
  match (self.bits[slot].to_int() >> shift) & 3 {
    0 => Unreferenced
    1 => Referenced
    2 => Free
    _ => Conflicting
  }
}
