/// Complement-first carving, in two passes.
///
/// Pass 1 reads freeblocks on pages a b-tree still references: the live cell
/// extents are known cell by cell, so a record is accepted only when it tiles a
/// freed slot exactly.
///
/// Pass 2 reads pages the freelist owns but nothing references. A freed leaf page
/// keeps its old b-tree header, cell pointer array and cells, so its rows still
/// carry rowids; what it does not carry is a table name. The table is inferred
/// from the column count and the serial-type signature of the table's live rows,
/// and only when exactly one table matches. Any row whose rowid is still live is
/// dropped — that is the re-balancing false positive, rejected structurally.

///|
#derive(Eq, @debug.Debug)
pub(all) enum Confidence {
  High
  Medium
  Low
}

///|
#derive(Eq, @debug.Debug)
pub(all) enum RecordState {
  Current
  Superseded
  Deleted
  Guessed
  RowidReused
}

///|
#derive(Eq, @debug.Debug)
pub(all) enum RecoveryTier {
  Full
  Fragment
}

///|
#derive(Eq, @debug.Debug)
pub(all) struct Provenance {
  page : Int32
  offset : Int32
  len : Int32
}

///|
pub(all) struct CarvedRecord {
  table : String
  /// Page-hole records usually lose this: the freeblock header overwrites the
  /// cell's payload-size and rowid varints. Freed-page records keep it.
  rowid : Int64?
  tier : RecoveryTier
  confidence : Confidence
  state : RecordState
  /// Which checks passed. Never empty: a claim without a basis is not evidence.
  basis : String
  provenance : Array[Provenance]
  columns : Array[@record.Value]
}

///|
#derive(@debug.Debug)
pub(all) enum CarveIssue {
  UnreadablePage(Int32, @page.PageError)
  /// The live cell map of this page is incomplete, so its complement is unsafe.
  IncompleteLiveMap(Int32)
  BadFreeBlocks(Int32, @page.PageError)
  /// The table has no live row, so its column count is unknown.
  UnknownSchema(String)
  /// Page, expected column count, decoded column count.
  ColumnMismatch(Int32, Int32, Int32)
  /// A candidate overlapped a live extent: the complement assumption broke.
  OutsideLiveExtents(Int32, Int32, Int32)
  /// More than one start offset tiles the slot exactly: page, block offset, count.
  AmbiguousSlot(Int32, Int32, Int32)
  /// A freed page whose rows fit no single table: page, candidate table count.
  AmbiguousTable(Int32, Int32)
  /// A freed page held no rowid-bearing cells this build can read.
  FreedPageSkipped(Int32)
  /// A freed-page row whose rowid is still live somewhere: page, table, rowid.
  LiveRowidRejected(Int32, String, Int64)
}

///|
pub(all) struct CarveStats {
  mut tables : Int32
  mut pages_scanned : Int32
  mut blocks_seen : Int32
  mut blocks_accepted : Int32
  mut blocks_rejected : Int32
  mut freed_pages_scanned : Int32
  mut freed_records : Int32
  mut live_rowid_rejected : Int32
}

///|
pub(all) struct CarveResult {
  records : Array[CarvedRecord]
  diagnostics : Array[CarveIssue]
  stats : CarveStats
  /// Every page reachable from a table or an overflow chain.
  referenced : Set[Int32]
}

///|
pub(all) struct TableRef {
  name : String
  root : Int64
  sql : String
}

///|
priv struct TableWork {
  name : String
  walk : @btree.TableWalk
  /// From a live row when the table has one, otherwise from its CREATE TABLE.
  column_count : Int32?
  /// Serial-type shape of a live row; the anchor for freed-page attribution.
  signature : String?
}

///|
fn is_space(c : Char) -> Bool {
  c == ' ' || c == '\t' || c == '\n' || c == '\r'
}

///|
fn is_constraint(word : String) -> Bool {
  let upper = word.to_upper()
  upper == "CONSTRAINT" ||
  upper == "PRIMARY" ||
  upper == "UNIQUE" ||
  upper == "CHECK" ||
  upper == "FOREIGN"
}

///|
/// Count column definitions in a CREATE TABLE statement. Used only for tables
/// whose rows were all deleted: the schema is still in `sqlite_schema`, so the
/// column count there is a fact rather than a guess.
fn column_count_from_sql(sql : String) -> Int32? {
  let chars : Array[Char] = []
  for c in sql {
    chars.push(c)
  }
  let mut open = -1
  for i in 0..<chars.length() {
    if chars[i] == '(' {
      open = i
      break
    }
  }
  if open < 0 {
    return None
  }
  let mut depth = 0
  let mut in_single = false
  let mut in_double = false
  let mut counted = 0
  let mut has_content = false
  let mut word_done = false
  let mut first_word = StringBuilder()
  for i in (open + 1)..<chars.length() {
    let c = chars[i]
    if in_single || in_double {
      if (in_single && c == '\'') || (in_double && c == '"') {
        in_single = false
        in_double = false
      }
      continue
    }
    if c == '\'' || c == '"' {
      if c == '\'' {
        in_single = true
      } else {
        in_double = true
      }
      has_content = true
      word_done = true
      continue
    }
    if c == '(' {
      depth += 1
      has_content = true
      word_done = true
      continue
    }
    if c == ')' {
      if depth == 0 {
        if has_content && !is_constraint(first_word.to_string()) {
          counted += 1
        }
        return if counted == 0 { None } else { Some(counted) }
      }
      depth -= 1
      has_content = true
      word_done = true
      continue
    }
    if c == ',' && depth == 0 {
      if has_content && !is_constraint(first_word.to_string()) {
        counted += 1
      }
      has_content = false
      word_done = false
      first_word = StringBuilder()
      continue
    }
    if is_space(c) {
      if has_content {
        word_done = true
      }
      continue
    }
    has_content = true
    if !word_done {
      first_word.write_char(c)
    }
  }
  None
}

///|
/// Tables declared in `sqlite_schema`, sorted by name. Indexes, views and
/// triggers are skipped: they hold no rows to carve.
pub fn tables_of(database : @page.Database) -> Array[TableRef] {
  let tables : Array[TableRef] = []
  let schema = @btree.walk_table(database, 1L)
  for row in schema.rows {
    match row.record.values {
      [Text("table"), Text(name), Text(owner), Integer(root), Text(sql)] if name ==
        owner => tables.push({ name, root, sql, })
      _ => ()
    }
  }
  tables.sort_by_key(table => table.name)
  tables
}

///|
fn column_key(columns : Array[@record.Value]) -> String {
  let key = StringBuilder()
  for value in columns {
    match value {
      Null => key.write_string("N;")
      Integer(n) => {
        key.write_string("I")
        key.write_string(n.to_string())
        key.write_string(";")
      }
      Real(d) => {
        key.write_string("R")
        key.write_string(d.reinterpret_as_uint64().to_string())
        key.write_string(";")
      }
      Text(s) => {
        key.write_string("T")
        key.write_string(s.length().to_string())
        key.write_string(":")
        key.write_string(s)
        key.write_string(";")
      }
      Blob(b) => {
        key.write_string("B")
        key.write_string(b.length().to_string())
        key.write_string(":")
        key.write_string(@hex.encode(b))
        key.write_string(";")
      }
    }
  }
  key.to_string()
}

///|
/// One letter per column: the shape a row has to match to belong to a table.
fn signature_of(values : Array[@record.Value]) -> String {
  let signature = StringBuilder()
  for value in values {
    match value {
      Null => signature.write_char('N')
      Integer(_) => signature.write_char('I')
      Real(_) => signature.write_char('R')
      Text(_) => signature.write_char('T')
      Blob(_) => signature.write_char('B')
    }
  }
  signature.to_string()
}

///|
fn overlaps(
  extents : Array[@btree.CellRef],
  start : Int32,
  len : Int32,
) -> Bool {
  for extent in extents {
    if extent.offset < start + len && start < extent.offset + extent.len {
      return true
    }
  }
  false
}

///|
/// Try every start offset inside a freed slot. The freed cell's own header
/// (payload size, rowid) sat before the payload and the freeblock header
/// overwrote it, so the payload begins somewhere inside the slot; a record only
/// counts when it ends exactly on the slot boundary.
fn tile_slot(
  bytes : BytesView,
  slot_start : Int32,
  slot_end : Int32,
  encoding : @page.TextEncoding,
  column_count : Int32,
) -> Array[(Int32, @record.Record)] {
  let candidates : Array[(Int32, @record.Record)] = []
  let mut start = slot_start
  while start < slot_end {
    let parsed : Result[@record.Record, Unit] = Ok(
      @record.decode_record(bytes[start:slot_end], encoding),
    ) catch {
      _ => Err(())
    }
    match parsed {
      Ok(record) =>
        if record.values.length() == column_count {
          candidates.push((start, record))
        }
      Err(_) => ()
    }
    start += 1
  }
  candidates
}

///|
/// Pass 1: carve freeblocks on the leaf pages of one table.
fn carve_page_holes(
  database : @page.Database,
  work : TableWork,
  column_count : Int32,
  result : CarveResult,
  seen : Map[String, Int32],
) -> Unit {
  let pages : Array[Int32] = []
  for id in work.walk.btree_pages {
    pages.push(id)
  }
  pages.sort()
  let encoding = database.header.encoding
  for id in pages {
    let page = database.page(id.to_int64()) catch {
      error => {
        result.diagnostics.push(UnreadablePage(id, error))
        continue
      }
    }
    let layout = @page.btree_layout(page) catch {
      error => {
        result.diagnostics.push(UnreadablePage(id, error))
        continue
      }
    }
    // Only leaf table pages hold records; interior cells hold child pointers.
    if layout.kind != @page.LeafTable {
      continue
    }
    result.stats.pages_scanned += 1
    let scan = @btree.scan_live_cells(page)
    if !scan.diagnostics.is_empty() {
      result.diagnostics.push(IncompleteLiveMap(id))
      continue
    }
    let blocks = @page.free_blocks(page) catch {
      error => {
        result.diagnostics.push(BadFreeBlocks(id, error))
        continue
      }
    }
    let bytes = page.usable_bytes() catch {
      error => {
        result.diagnostics.push(UnreadablePage(id, error))
        continue
      }
    }
    for block in blocks {
      result.stats.blocks_seen += 1
      // Four metadata bytes belong to the freeblock itself.
      if block.len <= 4 {
        result.stats.blocks_rejected += 1
        continue
      }
      let slot_start = block.start + 4
      let slot_end = block.start + block.len
      if overlaps(scan.extents, slot_start, slot_end - slot_start) {
        result.diagnostics.push(
          OutsideLiveExtents(id, slot_start, slot_end - slot_start),
        )
        result.stats.blocks_rejected += 1
        continue
      }
      let candidates = tile_slot(
        bytes, slot_start, slot_end, encoding, column_count,
      )
      if candidates.is_empty() {
        result.stats.blocks_rejected += 1
        continue
      }
      if candidates.length() > 1 {
        result.diagnostics.push(
          AmbiguousSlot(id, block.start, candidates.length()),
        )
        result.stats.blocks_rejected += 1
        continue
      }
      let (offset, record) = candidates[0]
      let len = slot_end - offset
      let key = work.name + "\u{1}" + column_key(record.values)
      match seen.get(key) {
        Some(index) => {
          let existing = result.records[index]
          existing.provenance.push({ page: id, offset, len, })
          result.stats.blocks_rejected += 1
          continue
        }
        None => ()
      }
      seen.set(key, result.records.length())
      result.records.push({
        table: work.name,
        rowid: None,
        tier: Full,
        confidence: High,
        state: Deleted,
        basis: "exact_tiling,column_count,schema_match,inside_freeblock",
        provenance: [{ page: id, offset, len, }],
        columns: record.values,
      })
      result.stats.blocks_accepted += 1
    }
  }
}

///|
/// Which table a freed page's row belongs to. A unique serial-type signature is
/// a real anchor; a unique column count is weaker, and the basis string says
/// which one was used. Anything ambiguous is dropped rather than guessed.
fn infer_table(
  work : Array[TableWork],
  values : Array[@record.Value],
) -> (TableWork?, Bool) {
  let signature = signature_of(values)
  let count = values.length()
  let by_shape : Array[TableWork] = []
  let by_count : Array[TableWork] = []
  for table in work {
    match table.column_count {
      Some(columns) =>
        if columns == count {
          by_count.push(table)
          match table.signature {
            Some(shape) => if shape == signature { by_shape.push(table) }
            None => ()
          }
        }
      None => ()
    }
  }
  if by_shape.length() == 1 {
    return (Some(by_shape[0]), true)
  }
  if by_count.length() == 1 {
    return (Some(by_count[0]), false)
  }
  (None, false)
}

///|
/// Pass 2: carve pages the freelist owns and nothing references.
fn carve_freed_pages(
  database : @page.Database,
  work : Array[TableWork],
  freelist : Array[@freelist.FreelistEntry],
  result : CarveResult,
  seen : Map[String, Int32],
) -> Unit {
  for entry in freelist {
    if entry.role != Leaf {
      continue
    }
    let id = entry.page
    // A page that is still reachable is not free, whatever the chain says.
    if result.referenced.contains(id) {
      continue
    }
    let page = database.page(id.to_int64()) catch { _ => continue }
    let layout = @page.btree_layout(page) catch { _ => continue }
    if layout.kind != @page.LeafTable {
      continue
    }
    let walk = @btree.walk_table(database, id.to_int64())
    if walk.rows.is_empty() {
      result.diagnostics.push(FreedPageSkipped(id))
      continue
    }
    result.stats.freed_pages_scanned += 1
    for row in walk.rows {
      let (table, strong) = infer_table(work, row.record.values)
      match table {
        None => result.diagnostics.push(AmbiguousTable(id, 0))
        Some(table) =>
          if @btree.live_rowids(table.walk).contains(row.rowid) {
            result.stats.live_rowid_rejected += 1
            result.diagnostics.push(
              LiveRowidRejected(id, table.name, row.rowid),
            )
            continue
          }
      }
      let table = match table {
        Some(table) => table
        None => continue
      }
      let basis = if strong {
        "freed_page,cell_intact,rowid_recovered,table_inferred_by_signature"
      } else {
        "freed_page,cell_intact,rowid_recovered,table_inferred_by_column_count"
      }
      let key = "\{table.name}\u{1}\{row.rowid.to_string()}\u{1}" +
        column_key(row.record.values)
      match seen.get(key) {
        Some(index) => {
          let existing = result.records[index]
          existing.provenance.push({
            page: row.cell.page,
            offset: row.cell.offset,
            len: row.cell.len,
          })
          continue
        }
        None => ()
      }
      seen.set(key, result.records.length())
      result.records.push({
        table: table.name,
        rowid: Some(row.rowid),
        tier: Full,
        confidence: Medium,
        state: Deleted,
        basis,
        provenance: [
          { page: row.cell.page, offset: row.cell.offset, len: row.cell.len, },
        ],
        columns: row.record.values,
      })
      result.stats.freed_records += 1
    }
  }
}

///|
/// Carve every table in the file, then the freed pages. Records are sorted by
/// their first provenance entry so two runs over the same bytes agree.
pub fn carve(database : @page.Database) -> CarveResult {
  let result : CarveResult = {
    records: [],
    diagnostics: [],
    stats: {
      tables: 0,
      pages_scanned: 0,
      blocks_seen: 0,
      blocks_accepted: 0,
      blocks_rejected: 0,
      freed_pages_scanned: 0,
      freed_records: 0,
      live_rowid_rejected: 0,
    },
    referenced: Set([]),
  }
  let work : Array[TableWork] = []
  for table in tables_of(database) {
    result.stats.tables += 1
    let walk = @btree.walk_table(database, table.root)
    for page in walk.btree_pages {
      result.referenced.insert(page)
    }
    for page in walk.overflow_pages {
      result.referenced.insert(page)
    }
    let (column_count, signature) = if walk.rows.is_empty() {
      (column_count_from_sql(table.sql), None)
    } else {
      let live = walk.rows[0].record.values
      (Some(live.length()), Some(signature_of(live)))
    }
    work.push({ name: table.name, walk, column_count, signature, })
  }
  let seen : Map[String, Int32] = Map([])
  for table in work {
    if table.walk.rows.is_empty() {
      result.diagnostics.push(UnknownSchema(table.name))
      continue
    }
    carve_page_holes(
      database,
      table,
      table.walk.rows[0].record.values.length(),
      result,
      seen,
    )
  }
  let freelist = @freelist.walk_freelist(database)
  carve_freed_pages(database, work, freelist.pages, result, seen)
  result.records.sort_by_key(record => {
    let first = record.provenance[0]
    (first.page.to_int64() << 32) | first.offset.to_int64()
  })
  result
}
