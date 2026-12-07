// Write recovered rows back out as a database. The rules are the ones a reader
// needs: no invented values, the source rowid when it survived, one row per rowid,
// and no schema that pretends to know more than the bytes do (every column is
// untyped, so SQLite keeps each value's own storage class).

///|
pub(all) struct RebuildStats {
  mut tables : Int32
  mut rows : Int32
  /// Records dropped because another record already claimed that rowid.
  mut collapsed_rows : Int32
  /// Rows whose rowid had to be minted because the freeblock header ate it.
  mut assigned_rowids : Int32
  mut overflow_pages : Int32
  mut pages : Int32
}

///|
pub(all) struct RebuildResult {
  image : Bytes?
  stats : RebuildStats
  notes : Array[String]
}

///|
const REBUILD_PAGE_SIZE : Int32 = 4096

///|
/// A page under construction: allocated first so its number can be referenced,
/// filled when its content is known.
priv struct Pages {
  data : Array[Array[Byte]]
}

///|
fn Pages::new() -> Pages {
  { data: [], }
}

///|
/// Page ids are 1-based and page 1 is reserved for the schema, so allocation for
/// everything else starts at 2.
fn Pages::alloc(self : Pages) -> Int32 {
  let page : Array[Byte] = Array::make(REBUILD_PAGE_SIZE.to_int(), b'\x00')
  self.data.push(page)
  self.data.length() + 1
}

///|
fn Pages::put(self : Pages, id : Int32, page : Array[Byte]) -> Unit {
  self.data[id - 2] = page
}

///|
fn put_u16(page : Array[Byte], offset : Int32, value : Int32) -> Unit {
  page[offset] = ((value >> 8) & 0xff).to_byte()
  page[offset + 1] = (value & 0xff).to_byte()
}

///|
fn put_u32(page : Array[Byte], offset : Int32, value : UInt32) -> Unit {
  page[offset] = ((value >> 24) & 0xffU).to_byte()
  page[offset + 1] = ((value >> 16) & 0xffU).to_byte()
  page[offset + 2] = ((value >> 8) & 0xffU).to_byte()
  page[offset + 3] = (value & 0xffU).to_byte()
}

///|
fn encode_varint_of(value : UInt64) -> Array[Byte] {
  @record.encode_varint(value)
}

///|
/// Bytes a payload of this length takes inline on a table leaf page.
fn local_payload_size(payload : Int32) -> Int32 {
  let usable = REBUILD_PAGE_SIZE
  let max_local = usable - 35
  let min_local = (usable - 12) * 32 / 255 - 23
  if payload <= max_local {
    return payload
  }
  let candidate = min_local + (payload - min_local) % (usable - 4)
  if candidate > max_local {
    min_local
  } else {
    candidate
  }
}

///|
/// A leaf cell: payload length, rowid, the inline part of the payload, then the
/// first overflow page number when the rest lives elsewhere.
fn leaf_cell(
  pages : Pages,
  stats : RebuildStats,
  rowid : Int64,
  payload : Array[Byte],
) -> Array[Byte] {
  let cell : Array[Byte] = []
  for byte in encode_varint_of(payload.length().to_uint64()) {
    cell.push(byte)
  }
  for byte in encode_varint_of(rowid.reinterpret_as_uint64()) {
    cell.push(byte)
  }
  let inline_len = local_payload_size(payload.length())
  for i in 0..<inline_len {
    cell.push(payload[i])
  }
  if inline_len < payload.length() {
    // Chain the tail through overflow pages, last page's pointer staying zero.
    let chunk_size = REBUILD_PAGE_SIZE - 4
    let mut remaining = payload.length() - inline_len
    let mut offset = inline_len
    let buffers : Array[Array[Byte]] = []
    while remaining > 0 {
      let take = if remaining > chunk_size { chunk_size } else { remaining }
      let page : Array[Byte] = Array::make(REBUILD_PAGE_SIZE.to_int(), b'\x00')
      for i in 0..<take {
        page[i + 4] = payload[offset + i]
      }
      buffers.push(page)
      offset += take
      remaining -= take
    }
    // Allocate after the buffers are known so the pointers can be written.
    let ids : Array[Int32] = []
    for _ in buffers {
      ids.push(pages.alloc())
    }
    stats.overflow_pages += ids.length()
    for i in 0..<buffers.length() {
      let next = if i + 1 < ids.length() {
        ids[i + 1].reinterpret_as_uint()
      } else {
        0U
      }
      put_u32(buffers[i], 0, next)
      pages.put(ids[i], buffers[i])
    }
    // Reserve the overflow pointer, then fill it in.
    for _ in 0..<4 {
      cell.push(b'\x00')
    }
    put_u32(cell, cell.length() - 4, ids[0].reinterpret_as_uint())
  }
  cell
}

///|
/// Lay out one b-tree page from its cells, in key order.
fn page_of(
  kind : Int32,
  right_child : Int32,
  cells : Array[Array[Byte]],
  header_offset : Int32,
) -> Array[Byte]? {
  let page : Array[Byte] = Array::make(REBUILD_PAGE_SIZE.to_int(), b'\x00')
  let header_size = header_offset + (if kind == 5 { 12 } else { 8 })
  let pointer_bytes = 2 * cells.length()
  let mut content = 0
  for cell in cells {
    content += cell.length()
  }
  let content_start = REBUILD_PAGE_SIZE - content
  if content_start < header_size + pointer_bytes {
    return None
  }
  page[header_offset] = kind.to_byte()
  put_u16(page, header_offset + 1, 0)
  put_u16(page, header_offset + 3, cells.length())
  put_u16(page, header_offset + 5, content_start)
  page[header_offset + 7] = b'\x00'
  if kind == 5 {
    put_u32(page, header_offset + 8, right_child.reinterpret_as_uint())
  }
  let mut write = REBUILD_PAGE_SIZE
  for i in 0..<cells.length() {
    let cell = cells[i]
    write -= cell.length()
    for j in 0..<cell.length() {
      page[write + j] = cell[j]
    }
    put_u16(
      page,
      header_offset + (if kind == 5 { 12 } else { 8 }) + 2 * i,
      write,
    )
  }
  Some(page)
}

///|
priv struct TreeNode {
  page : Int32
  /// Largest rowid in this subtree: the separator SQLite puts in the parent.
  key : Int64
}

///|
fn leaf_cells_ok(cells : Array[Array[Byte]]) -> Bool {
  page_of(13, 0, cells, 0) is Some(_)
}

///|
/// Interior cells: every child but the last, each with the largest key in its
/// subtree. The last child becomes the page's right-child pointer.
fn interior_cells(placed : Array[TreeNode]) -> Array[Array[Byte]] {
  let cells : Array[Array[Byte]] = []
  for i in 0..<(placed.length() - 1) {
    let cell : Array[Byte] = []
    for j in 0..<4 {
      cell.push(
        (placed[i].page.reinterpret_as_uint() >> (24 - 8 * j)).to_byte(),
      )
    }
    for byte in encode_varint_of(placed[i].key.reinterpret_as_uint64()) {
      cell.push(byte)
    }
    cells.push(cell)
  }
  cells
}

///|
/// Build one table's b-tree: pack leaves, then fold them into interior levels.
fn build_tree(
  pages : Pages,
  stats : RebuildStats,
  rows : Array[(Int64, Array[Byte])],
  notes : Array[String],
  table : String,
) -> TreeNode? {
  let leaves : Array[TreeNode] = []
  let pending : Array[Array[Byte]] = []
  let mut pending_key = 0L
  let mut skipped = 0
  for entry in rows {
    let (rowid, payload) = entry
    pending.push(leaf_cell(pages, stats, rowid, payload))
    if leaf_cells_ok(pending) {
      pending_key = rowid
      continue
    }
    let cell = pending.pop().unwrap()
    if pending.is_empty() {
      // A row bigger than a page with nothing beside it: the overflow chain
      // should have handled this, so the only honest move is to say so.
      skipped += 1
      continue
    }
    match page_of(13, 0, pending, 0) {
      Some(page) => {
        let id = pages.alloc()
        pages.put(id, page)
        leaves.push({ page: id, key: pending_key, })
      }
      None => notes.push("table \{table}: a leaf page could not be laid out")
    }
    pending.clear()
    pending.push(cell)
    pending_key = rowid
  }
  if !pending.is_empty() && leaf_cells_ok(pending) {
    match page_of(13, 0, pending, 0) {
      Some(page) => {
        let id = pages.alloc()
        pages.put(id, page)
        leaves.push({ page: id, key: pending_key, })
      }
      None => notes.push("table \{table}: last leaf page could not be laid out")
    }
  }
  if skipped > 0 {
    notes.push("table \{table}: \{skipped} row(s) did not fit a page")
  }
  if leaves.is_empty() {
    return None
  }
  let mut level = leaves
  while level.length() > 1 {
    let next : Array[TreeNode] = []
    let placed : Array[TreeNode] = []
    for node in level {
      placed.push(node)
      if page_of(5, placed[placed.length() - 1].page, interior_cells(placed), 0)
        is Some(_) {
        continue
      }
      ignore(placed.pop())
      if placed.length() >= 2 {
        let cells = interior_cells(placed)
        let right = placed[placed.length() - 1].page
        match page_of(5, right, cells, 0) {
          Some(page) => {
            let id = pages.alloc()
            pages.put(id, page)
            next.push({ page: id, key: placed[placed.length() - 1].key, })
          }
          None =>
            notes.push("table \{table}: an interior page could not be laid out")
        }
      }
      placed.clear()
      placed.push(node)
    }
    if placed.length() >= 2 {
      let cells = interior_cells(placed)
      let right = placed[placed.length() - 1].page
      match page_of(5, right, cells, 0) {
        Some(page) => {
          let id = pages.alloc()
          pages.put(id, page)
          next.push({ page: id, key: placed[placed.length() - 1].key, })
        }
        None =>
          notes.push("table \{table}: last interior page could not be laid out")
      }
    } else if placed.length() == 1 {
      next.push(placed[0])
    }
    if next.length() == level.length() {
      notes.push("table \{table}: b-tree could not be folded any further")
      break
    }
    level = next
  }
  Some(level[0])
}

///|
/// Rows of a table in b-tree order, one per rowid. A rowid seen twice keeps the
/// first record: two versions of one row cannot both be a row.
fn ordered_rows(
  records : Array[@carve.CarvedRecord],
  columns : Int32,
  stats : RebuildStats,
) -> Array[(Int64, Array[Byte])] {
  let rows : Array[(Int64, Array[Byte])] = []
  let claimed : Set[Int64] = Set([])
  let mut highest = 0L
  for record in records {
    if record.rowid is Some(rowid) && rowid > highest {
      highest = rowid
    }
  }
  let mut next = highest + 1L
  for record in records {
    let rowid = match record.rowid {
      Some(found) => {
        if claimed.contains(found) {
          stats.collapsed_rows += 1
          continue
        }
        found
      }
      None => {
        let value = next
        next += 1L
        stats.assigned_rowids += 1
        value
      }
    }
    claimed.insert(rowid)
    let values : Array[@record.Value] = []
    for i in 0..<columns {
      if i < record.columns.length() {
        values.push(record.columns[i])
      } else {
        values.push(Null)
      }
    }
    let payload : Array[Byte] = []
    for byte in @record.encode_record(values) {
      payload.push(byte)
    }
    rows.push((rowid, payload))
  }
  rows.sort_by_key(entry => entry.0)
  rows
}

///|
/// Write a database containing every recovered row. Returns no image when there is
/// nothing to write: an empty file would look like a database and be worse.
pub fn rebuild(
  records : Array[@carve.CarvedRecord],
  column_names : Map[String, Array[String]],
) -> RebuildResult {
  let stats : RebuildStats = {
    tables: 0,
    rows: 0,
    collapsed_rows: 0,
    assigned_rowids: 0,
    overflow_pages: 0,
    pages: 0,
  }
  let notes : Array[String] = []
  let groups : Map[String, Array[@carve.CarvedRecord]] = Map([])
  let table_names : Array[String] = []
  for record in records {
    match groups.get(record.table) {
      Some(list) => list.push(record)
      None => {
        let list : Array[@carve.CarvedRecord] = [record]
        groups.set(record.table, list)
        table_names.push(record.table)
      }
    }
  }
  if table_names.is_empty() {
    notes.push("no recovered rows: nothing to rebuild")
    return { image: None, stats, notes, }
  }
  table_names.sort()
  let pages = Pages::new()
  let roots : Array[(String, Int32, String)] = []
  for name in table_names {
    let list = groups[name]
    let mut columns = 0
    for record in list {
      if record.columns.length() > columns {
        columns = record.columns.length()
      }
    }
    let rows = ordered_rows(list, columns, stats)
    if rows.length() == 0 {
      continue
    }
    stats.tables += 1
    stats.rows += rows.length()
    match build_tree(pages, stats, rows, notes, name) {
      Some(root) => {
        let ddl = "CREATE TABLE " +
          quoted_identifier(name) +
          "(" +
          column_list(columns, column_names.get(name)) +
          ")"
        roots.push((name, root.page, ddl))
      }
      None => notes.push("table \{name}: no page could be built")
    }
  }
  if roots.is_empty() {
    notes.push("no table could be rebuilt")
    return { image: None, stats, notes, }
  }
  // Page 1 holds the schema; it is written last because it references the roots.
  let schema_cells : Array[Array[Byte]] = []
  let mut pointer_end = 100 + 8
  for i in 0..<roots.length() {
    let (name, root, ddl) = roots[i]
    let values : Array[@record.Value] = [
      Text("table"),
      Text(name),
      Text(name),
      Integer(root.to_int64()),
      Text(ddl),
    ]
    let payload : Array[Byte] = []
    for byte in @record.encode_record(values) {
      payload.push(byte)
    }
    let cell : Array[Byte] = []
    for byte in encode_varint_of(payload.length().to_uint64()) {
      cell.push(byte)
    }
    for byte in encode_varint_of((i + 1).to_uint64()) {
      cell.push(byte)
    }
    for byte in payload {
      cell.push(byte)
    }
    schema_cells.push(cell)
    pointer_end += 2
  }
  let mut content = 0
  for cell in schema_cells {
    content += cell.length()
  }
  if REBUILD_PAGE_SIZE - content < pointer_end {
    notes.push("schema does not fit one page: rebuild refused")
    return { image: None, stats, notes, }
  }
  let page1 : Array[Byte] = Array::make(REBUILD_PAGE_SIZE.to_int(), b'\x00')
  let signature : Array[Byte] = [
    b'S', b'Q', b'L', b'i', b't', b'e', b' ', b'f', b'o', b'r', b'm', b'a', b't',
    b' ', b'3', b'\x00',
  ]
  for i in 0..<16 {
    page1[i] = signature[i]
  }
  put_u16(page1, 16, REBUILD_PAGE_SIZE)
  page1[18] = b'\x01'
  page1[19] = b'\x01'
  page1[20] = b'\x00'
  page1[21] = b'\x40'
  page1[22] = b'\x20'
  page1[23] = b'\x20'
  let total_pages = pages.data.length() + 1
  put_u32(page1, 24, 1U)
  put_u32(page1, 28, total_pages.reinterpret_as_uint())
  put_u32(page1, 40, 1U)
  put_u32(page1, 44, 4U)
  put_u32(page1, 56, 1U)
  put_u32(page1, 92, 1U)
  put_u32(page1, 96, 3045000U)
  let header_end = 100
  let mut content_start = REBUILD_PAGE_SIZE
  page1[header_end] = b'\x0d'
  put_u16(page1, header_end + 1, 0)
  put_u16(page1, header_end + 3, schema_cells.length())
  page1[header_end + 7] = b'\x00'
  for i in 0..<schema_cells.length() {
    let cell = schema_cells[i]
    content_start -= cell.length()
    for j in 0..<cell.length() {
      page1[content_start + j] = cell[j]
    }
    put_u16(page1, header_end + 8 + 2 * i, content_start)
  }
  put_u16(page1, header_end + 5, content_start)
  let image : Array[Byte] = []
  for byte in page1 {
    image.push(byte)
  }
  for page in pages.data {
    for byte in page {
      image.push(byte)
    }
  }
  stats.pages = total_pages
  { image: Some(Bytes::from_array(image)), stats, notes, }
}

///|

///|
/// The column list for a rebuilt table. Names come from the source DDL when it
/// A double-quoted SQL identifier. An embedded `"` doubles, which is the only
/// escaping SQLite's identifier quoting has. Both table and column names come
/// from the examined image, so neither may be concatenated raw: a name holding a
/// quote would end the identifier early and leave the schema SQL unparseable.
fn quoted_identifier(text : String) -> String {
  let out = StringBuilder()
  out.write_char('"')
  for c in text {
    if c == '"' {
      out.write_string("\"\"")
    } else {
      out.write_char(c)
    }
  }
  out.write_char('"')
  out.to_string()
}

///|
/// The column list of a rebuilt table: the names the DDL declares when they
/// could be read; a table whose columns are unknown falls back to `c0..cN` rather
/// than inventing names.
fn column_list(columns : Int32, names : Array[String]?) -> String {
  let out = StringBuilder()
  for i in 0..<columns {
    if i > 0 {
      out.write_string(",")
    }
    let name = match names {
      Some(list) => if i < list.length() { Some(list[i]) } else { None }
      None => None
    }
    match name {
      Some(name) => out.write_string(quoted_identifier(name))
      None => {
        out.write_string("c")
        out.write_string(i.to_string())
      }
    }
  }
  out.to_string()
}
