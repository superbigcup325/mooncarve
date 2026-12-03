///|
#derive(Eq, @debug.Debug)
pub(all) struct CellRef {
  page : Int32
  offset : Int32
  len : Int32
}

///|
priv struct Cell {
  location : CellRef
  left_child : UInt32?
  rowid : Int64?
  payload_size : Int32
  inline_payload : BytesView
  overflow : UInt32?
}

///|
fn local_size(total : Int32, usable : Int32, kind : @page.PageKind) -> Int32 {
  let max = if kind == LeafTable {
    usable - 35
  } else {
    (usable - 12) * 64 / 255 - 23
  }
  if total <= max {
    return total
  }
  let min = (usable - 12) * 32 / 255 - 23
  let candidate = min + (total - min) % (usable - 4)
  if candidate <= max {
    candidate
  } else {
    min
  }
}

///|
fn parse_cell(
  page_id : Int32,
  bytes : BytesView,
  layout : @page.BtreeLayout,
  offset : Int32,
) -> Cell raise @record.RecordError {
  let limit = bytes.length()
  if offset < layout.pointers.start + layout.pointers.len || offset > limit - 4 {
    raise @record.BadCellOffset(offset)
  }
  let mut cursor = offset
  let left_child = if layout.right_child is Some(_) {
    let child = @page.read_u32(bytes, cursor) catch {
      _ => raise @record.Truncated(cursor, limit)
    }
    cursor += 4
    Some(child)
  } else {
    None
  }
  let total = if layout.kind == InteriorTable {
    0
  } else {
    let (total, width) = @record.decode_sqlite_varint(bytes, cursor)
    if total <= 0L || total > 2147483645L {
      raise @record.BadPayloadSize(total)
    }
    cursor += width
    total.to_int()
  }
  let rowid = if layout.kind == InteriorTable || layout.kind == LeafTable {
    let (key, width) = @record.decode_sqlite_varint(bytes, cursor)
    cursor += width
    Some(key)
  } else {
    None
  }
  let inline_len = local_size(total, limit, layout.kind)
  let spills = total > inline_len
  let consumed = inline_len + (if spills { 4 } else { 0 })
  if consumed > limit - cursor {
    raise @record.Truncated(cursor, limit)
  }
  let overflow = if spills {
    Some(
      @page.read_u32(bytes, cursor + inline_len) catch {
        _ => raise @record.Truncated(cursor + inline_len, limit)
      },
    )
  } else {
    None
  }
  {
    location: {
      page: page_id,
      offset,
      len: (cursor + consumed - offset).max(4),
    },
    left_child,
    rowid,
    payload_size: total,
    inline_payload: bytes[cursor:cursor + inline_len],
    overflow,
  }
}

///|
/// Parse at any offset outside the page header and cell pointer array.
pub fn cell_at(
  page : @page.Page,
  offset : Int32,
) -> CellRef raise @record.RecordError {
  let (layout, bytes) = (@page.btree_layout(page), page.usable_bytes()) catch {
    _ => raise @record.BadCellPage
  }
  parse_cell(page.id, bytes, layout, offset).location
}

///|
priv struct ScannedPage {
  layout : @page.BtreeLayout
  cells : Array[Cell]
  diagnostics : Array[Diagnostic]
}

///|
fn scan_page(page : @page.Page) -> ScannedPage raise @page.PageError {
  let layout = @page.btree_layout(page)
  let bytes = page.usable_bytes()
  let cells = []
  let diagnostics = []
  let offsets : Set[Int32] = Set([])
  for slot in 0..<(layout.pointers.len / 2) {
    let offset = @page.read_u16(bytes, layout.pointers.start + 2 * slot)
    let cell = try {
      if offset < layout.content_start {
        raise @record.BadCellOffset(offset)
      }
      if offsets.contains(offset) {
        diagnostics.push({
          page: page.id.to_int64(),
          offset: Some(offset),
          issue: RepeatedCell,
        })
        continue
      }
      offsets.insert(offset)
      parse_cell(page.id, bytes, layout, offset)
    } catch {
      error => {
        diagnostics.push({
          page: page.id.to_int64(),
          offset: Some(offset),
          issue: InvalidCell(error),
        })
        continue
      }
    }
    cells.push(cell)
  }
  { layout, cells, diagnostics, }
}

///|
pub(all) struct CellScan {
  extents : Array[CellRef]
  diagnostics : Array[Diagnostic]
}

///|
/// Pair extents with diagnostics so callers can reject an incomplete live map.
pub fn scan_live_cells(page : @page.Page) -> CellScan {
  match (Ok(scan_page(page)) catch { error => Err(error) }) {
    Ok(scan) => {
      let extents = scan.cells.map(cell => cell.location)
      extents.sort_by_key(cell => cell.offset)
      { extents, diagnostics: scan.diagnostics, }
    }
    Err(error) =>
      {
        extents: [],
        diagnostics: [
          { page: page.id.to_int64(), offset: None, issue: InvalidPage(error), },
        ],
      }
  }
}

///|
/// Return the live extents that can be read. Use scan_live_cells to establish
/// whether the result is complete before using its complement.
pub fn live_cell_extents(page : @page.Page) -> Array[CellRef] {
  scan_live_cells(page).extents
}

///|
/// One cell decoded out of a page image the walk did not reach: a freed page, a
/// WAL frame or a journal record. Cells whose payload continues in an overflow
/// chain are skipped, because that chain lives in the database, not in the image.
pub(all) struct CellData {
  rowid : Int64?
  record : @record.Record
  cell : CellRef
}

///|
pub fn read_cells(
  page : @page.Page,
  encoding : @page.TextEncoding,
) -> Array[CellData] {
  let out : Array[CellData] = []
  let scan = match (Ok(scan_page(page)) catch { _ => Err(()) }) {
    Ok(scan) => scan
    Err(_) => return out
  }
  if scan.layout.kind != LeafTable {
    return out
  }
  for cell in scan.cells {
    if cell.overflow is Some(_) {
      continue
    }
    let record = @record.decode_record(cell.inline_payload, encoding) catch {
      _ => continue
    }
    out.push({ rowid: cell.rowid, record, cell: cell.location, })
  }
  out
}
