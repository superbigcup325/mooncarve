/// Complement-first carving.
///
/// The rule that makes this a recovery tool rather than a pattern scanner: a
/// record is only accepted when its bytes tile a freed slot exactly. The slot is
/// a real freeblock whose capacity comes from the page's freeblock chain, and the
/// payload has to end on the slot boundary to the byte. Nothing is guessed and
/// nothing is trimmed.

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
  /// Recovered only when the cell header survived. The freeblock header usually
  /// overwrites the payload-size and rowid varints, so this is often `None`.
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
}

///|
pub(all) struct CarveStats {
  mut tables : Int32
  mut pages_scanned : Int32
  mut blocks_seen : Int32
  mut blocks_accepted : Int32
  mut blocks_rejected : Int32
}

///|
pub(all) struct CarveResult {
  records : Array[CarvedRecord]
  diagnostics : Array[CarveIssue]
  stats : CarveStats
}

///|
pub(all) struct TableRef {
  name : String
  root : Int64
}

///|
/// Tables declared in `sqlite_schema`, sorted by name. Indexes, views and
/// triggers are skipped: they hold no rows to carve.
pub fn tables_of(database : @page.Database) -> Array[TableRef] {
  let tables : Array[TableRef] = []
  let schema = @btree.walk_table(database, 1L)
  for row in schema.rows {
    match row.record.values {
      [Text("table"), Text(name), Text(owner), Integer(root), Text(_)] if name ==
        owner => tables.push({ name, root, })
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
/// Carve one table. `column_count` comes from the table's live rows; a table with
/// no live row has no schema anchor and is skipped rather than guessed.
fn carve_table(
  database : @page.Database,
  table : String,
  root : Int64,
  result : CarveResult,
) -> Unit {
  let walk = @btree.walk_table(database, root)
  let column_count = if walk.rows.is_empty() {
    result.diagnostics.push(UnknownSchema(table))
    return
  } else {
    walk.rows[0].record.values.length()
  }
  let pages : Array[Int32] = []
  for id in walk.btree_pages {
    pages.push(id)
  }
  pages.sort()
  let encoding = database.header.encoding
  let seen : Map[String, Int32] = Map([])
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
      let key = table + "\u{1}" + column_key(record.values)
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
        table,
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
/// Carve every table in the file. Records are sorted by their first provenance
/// entry so two runs over the same bytes produce the same order.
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
    },
  }
  for table in tables_of(database) {
    result.stats.tables += 1
    carve_table(database, table.name, table.root, result)
  }
  result.records.sort_by_key(record => {
    let first = record.provenance[0]
    (first.page.to_int64() << 32) | first.offset.to_int64()
  })
  result
}
