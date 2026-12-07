///|
#derive(@debug.Debug)
pub(all) enum WalkIssue {
  InvalidPage(@page.PageError)
  UnexpectedPageKind(@page.PageKind)
  RepeatedPage(Int32)
  RepeatedCell
  /// Two cell pointers name extents that share bytes: offsets.
  OverlappingCells(Int32, Int32)
  RepeatedRowid(Int64)
  InvalidCell(@record.RecordError)
  OverflowEarlyEnd(Int32)
  OverflowPage(UInt32)
  OverflowCycle(Int32)
  OverflowTail(Int32, UInt32)
  OverflowTooLarge(Int32)
}

///|
#derive(@debug.Debug)
pub(all) struct Diagnostic {
  page : Int64
  offset : Int32?
  issue : WalkIssue
}

///|
pub(all) struct Row {
  rowid : Int64
  cell : CellRef
  record : @record.Record
}

///|
pub struct TableWalk {
  rows : Array[Row]
  /// Cells whose payload continues in an overflow chain that could not be read.
  /// The inline prefix still decodes; the tail is gone.
  partial : Array[PartialRow]
  diagnostics : Array[Diagnostic]
  btree_pages : Set[Int32]
  overflow_pages : Set[Int32]
  overflow_records : Int32
  overflow_failures : Int32
  priv rowids : Set[Int64]
}

///|

///|
pub(all) struct PartialRow {
  rowid : Int64
  cell : CellRef
  values : Array[@record.Value]
  declared : Int32
}

///|
pub fn live_rowids(table : TableWalk) -> Set[Int64] {
  table.rowids.copy()
}

///|
/// Iterative depth-first walk, in cell pointer order, then the right child.
/// Retain rowids from readable live cell headers even if their payload fails.
pub fn walk_table(database : @page.Database, root : Int64) -> TableWalk {
  let rows : Array[Row] = []
  let partial : Array[PartialRow] = []
  let diagnostics = []
  let btree_pages : Set[Int32] = Set([])
  let overflow_pages : Set[Int32] = Set([])
  let rowids : Set[Int64] = Set([])
  let pending = [(root, root, None)]
  let mut overflow_records = 0
  let mut overflow_failures = 0
  while pending.pop() is Some((id, parent, offset)) {
    let page = database.page(id) catch {
      error => {
        diagnostics.push({ page: parent, offset, issue: InvalidPage(error), })
        continue
      }
    }
    if btree_pages.contains(page.id) {
      diagnostics.push({ page: parent, offset, issue: RepeatedPage(page.id), })
      continue
    }
    btree_pages.insert(page.id)
    if database.special_page_kind(page.id) is Some(kind) {
      diagnostics.push({
        page: id,
        offset: None,
        issue: UnexpectedPageKind(kind),
      })
      continue
    }
    let scan = scan_page(page) catch {
      error => {
        diagnostics.push({ page: id, offset: None, issue: InvalidPage(error), })
        continue
      }
    }
    diagnostics.append(scan.diagnostics)
    match scan.layout.kind {
      InteriorTable => {
        if scan.layout.right_child is Some(right) {
          pending.push(
            (right.to_int64(), id, Some(if page.id == 1 { 108 } else { 8 })),
          )
        }
        for i in 0..<scan.cells.length() {
          let cell = scan.cells[scan.cells.length() - 1 - i]
          if cell.left_child is Some(child) {
            pending.push((child.to_int64(), id, Some(cell.location.offset)))
          }
        }
      }
      LeafTable =>
        for cell in scan.cells {
          let offset = Some(cell.location.offset)
          guard cell.rowid is Some(rowid) else { continue }
          if rowids.contains(rowid) {
            diagnostics.push({ page: id, offset, issue: RepeatedRowid(rowid), })
            continue
          }
          rowids.insert(rowid)
          let payload = match
            assemble_payload(database, cell, btree_pages, overflow_pages) {
            Ok(payload) => payload
            Err(issue) => {
              overflow_failures += 1
              diagnostics.push({ page: id, offset, issue, })
              // Keep what the inline part still says: a partial row is evidence,
              // and dropping it silently is how a recovery tool loses data twice.
              let prefix = @record.decode_prefix(
                cell.inline_payload,
                database.header.encoding,
              ) catch {
                _ => continue
              }
              if !prefix.values.is_empty() {
                partial.push({
                  rowid,
                  cell: cell.location,
                  values: prefix.values,
                  declared: prefix.declared,
                })
              }
              continue
            }
          }
          if cell.overflow is Some(_) {
            overflow_records += 1
          }
          let record = @record.decode_record(payload, database.header.encoding) catch {
            error => {
              diagnostics.push({ page: id, offset, issue: InvalidCell(error), })
              continue
            }
          }
          rows.push({ rowid, cell: cell.location, record, })
        }
      kind =>
        diagnostics.push({
          page: id,
          offset: None,
          issue: UnexpectedPageKind(kind),
        })
    }
  }
  rows.sort_by_key(row => row.rowid)
  {
    rows,
    partial,
    diagnostics,
    btree_pages,
    overflow_pages,
    overflow_records,
    overflow_failures,
    rowids,
  }
}
