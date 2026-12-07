///|
/// Validate and collect page views first. A forged payload length cannot cause
/// an allocation until the image contains the exact linked byte span.
fn assemble_payload(
  database : @page.Database,
  cell : Cell,
  btree_pages : Set[Int32],
  overflow_pages : Set[Int32],
) -> Result[BytesView, WalkIssue] {
  let visited : Set[Int32] = Set([])
  let outcome = collect_overflow(
    database, cell, btree_pages, overflow_pages, visited,
  )
  // Pages the chain consumed are overflow pages even when the chain breaks: the
  // bytes are still part of a row, and leaving them unregistered sends them to
  // the orphan pass, which reports them as pages no table reaches.
  for id in visited {
    overflow_pages.insert(id)
  }
  outcome
}

///|
fn collect_overflow(
  database : @page.Database,
  cell : Cell,
  btree_pages : Set[Int32],
  overflow_pages : Set[Int32],
  visited : Set[Int32],
) -> Result[BytesView, WalkIssue] {
  guard cell.overflow is Some(first) else { return Ok(cell.inline_payload) }
  let mut remaining = cell.payload_size - cell.inline_payload.length()
  let capacity = database.header.page_size - database.header.reserved_bytes - 4
  if remaining.to_int64() >
    (database.page_count - 1).to_int64() * capacity.to_int64() {
    return Err(OverflowTooLarge(remaining))
  }
  let chunks = []
  let mut next = first
  while remaining > 0 {
    if next == 0U {
      return Err(OverflowEarlyEnd(remaining))
    }
    let page = database.page(next.to_int64()) catch {
      _ => return Err(OverflowPage(next))
    }
    if visited.contains(page.id) {
      return Err(OverflowCycle(page.id))
    }
    if page.id == 1 ||
      database.special_page_kind(page.id) is Some(_) ||
      btree_pages.contains(page.id) ||
      overflow_pages.contains(page.id) {
      return Err(OverflowPage(next))
    }
    visited.insert(page.id)
    let take = remaining.min(capacity)
    chunks.push(page.bytes[4:4 + take])
    remaining -= take
    next = @page.read_u32(page.bytes, 0) catch {
      _ => return Err(OverflowPage(next))
    }
    if remaining == 0 && next != 0U {
      return Err(OverflowTail(page.id, next))
    }
  }
  let payload = @buffer.Buffer(capacity=cell.payload_size)
  payload.write_bytesview(cell.inline_payload)
  for chunk in chunks {
    payload.write_bytesview(chunk)
  }
  Ok(payload.to_bytes()[:])
}
