///|
fn small_tree(
  left : Byte,
  overflow_next : Byte,
  first_cell : Byte,
  first_overflow~ : Byte = b'\x04',
  interior_key~ : Byte = b'\x01',
) -> @page.Database raise @page.PageError {
  @page.open_database(
    Bytes::makei(2048, i => {
      match i {
        0..<16 => b"SQLite format 3\x00"[i]
        16 => b'\x02'
        18 | 19 | 59 => b'\x01'
        511 => interior_key
        21 => b'\x40'
        22 | 23 => b'\x20'
        100 => b'\x05'
        104 | 105 | 112 => b'\x01'
        106 | 113 => b'\xfb'
        111 => b'\x03'
        510 => left
        512 | 1024 => b'\x0d'
        516 | 517 | 520 | 1028 | 1029 | 1032 => b'\x01'
        518 => b'\xd2'
        521 => first_cell
        978 => b'\x83'
        979 => b'\x7e' // 510-byte payload, with 39 bytes inline_payload
        980 => b'\x01'
        981 => b'\x03'
        982 => b'\x88'
        983 => b'\x02' // 507-byte BLOB
        1023 => first_overflow
        1030 | 1033 => b'\xfc'
        1532 | 1534 => b'\x02'
        1533 => b'\x02'
        1539 => overflow_next
        _ => b'\x00'
      }
    }),
  )
}

///|
test "table walk continues past an overflowing row with a corrupt chain" {
  let good = walk_table(small_tree(b'\x02', b'\x00', b'\xd2'), 1L)
  assert_eq(good.diagnostics.length(), 0)
  assert_eq(good.rows.length(), 2)
  assert_eq(good.overflow_records, 1)
  assert_eq(good.rows[0].record.values, [
    @record.Blob(Bytes::make(507, b'\x00')),
  ])
  let broken = walk_table(small_tree(b'\x02', b'\x04', b'\xd2'), 1L)
  assert_eq(broken.rows.length(), 1)
  assert_eq(broken.rows[0].rowid, 2L)
  assert_true(live_rowids(broken).contains(1L))
  guard broken.diagnostics is [{ issue: OverflowTail(4, 4), .. }] else {
    fail("expected trailing overflow link to be diagnosed")
  }
  // The chain consumed page 4 before it failed. That page is still evidence of
  // an overflow chain, and leaving it unregistered makes the orphan pass report
  // it as a page no table reaches.
  assert_true(broken.overflow_pages.contains(4))
  assert_true(good.overflow_pages.contains(4))
}

///|
test "tree cycles and out-of-range cells preserve the right subtree" {
  let cycle = walk_table(small_tree(b'\x01', b'\x00', b'\xd2'), 1L)
  guard cycle.diagnostics is [{ issue: RepeatedPage(1), .. }] else {
    fail("expected cycle diagnostic")
  }
  let bad_cell = walk_table(small_tree(b'\x02', b'\x00', b'\xff'), 1L)
  guard bad_cell.diagnostics is [{ page: 2L, offset: Some(511), .. }] else {
    fail("expected cell diagnostic")
  }
  assert_eq(cycle.rows[0].rowid, 2L)
  assert_eq(bad_cell.rows[0].rowid, 2L)
}

///|
test "live extents include the inline payload and overflow pointer only" {
  let database = small_tree(b'\x02', b'\x00', b'\xd2')
  let page = database.page(2L)
  let expected = { page: 2, offset: 466, len: 46, }
  assert_eq(live_cell_extents(page), [expected])
  assert_eq(cell_at(page, 466), expected)
  guard (Ok(cell_at(page, -1)) catch { e => Err(e) })
    is Err(@record.BadCellOffset(-1)) else {
    fail("invalid cell offset was accepted")
  }
}

///|
test "an early overflow terminator leaves the rowid and sibling reachable" {
  let table = walk_table(
    small_tree(b'\x02', b'\x00', b'\xd2', first_overflow=b'\x00'),
    1L,
  )
  assert_eq(table.overflow_failures, 1)
  assert_eq(table.rows[0].rowid, 2L)
  assert_true(live_rowids(table).contains(1L))
  guard table.diagnostics is [{ issue: OverflowEarlyEnd(471), .. }] else {
    fail("expected early overflow terminator")
  }
}

///|
test "a torn interior key costs the key, not the subtree" {
  // The interior cell's 4-byte child pointer is readable; its rowid varint has
  // the continuation bit set at the last usable byte. The child must still be
  // walked: dropping the cell would take a whole subtree out of the live view,
  // and every row in it would then look absent and be reported as deleted.
  let tree = small_tree(b'\x02', b'\x00', b'\xd2', interior_key=b'\x80')
  let walk = walk_table(tree, 1L)
  assert_true(walk.btree_pages.contains(2))
  assert_true(walk.btree_pages.contains(3))
  assert_eq(walk.rows.length(), 2)
}

///|
test "a readable interior key still reaches every child" {
  let tree = small_tree(b'\x02', b'\x00', b'\xd2')
  let walk = walk_table(tree, 1L)
  assert_eq(walk.rows.length(), 2)
  assert_true(walk.btree_pages.contains(2))
  assert_true(walk.btree_pages.contains(3))
}

///|
/// A leaf page whose two cell pointers name extents that share a byte. Each cell
/// is three bytes: payload size, rowid, header length, all zero.
fn overlapping_cell_page() -> @page.Page {
  {
    id: 2,
    usable_size: 512,
    bytes: Bytes::makei(512, i => {
      match i {
        0 => b'\x0d'
        3 => b'\x00'
        4 => b'\x02'
        5 => b'\x01' // content start 500
        6 => b'\xf4'
        8 => b'\x01' // first cell at 500
        9 => b'\xf4'
        10 => b'\x01' // second cell at 502, inside the first
        11 => b'\xf6'
        500 => b'\x01' // payload size 1
        501 => b'\x01' // rowid 1
        502 => b'\x01' // first cell's body; also the second cell's size
        503 => b'\x00' // second cell's rowid
        504 => b'\x01'
        505 => b'\x00'
        _ => b'\x00'
      }
    }),
  }
}

///|
test "two cell extents that share bytes are diagnosed" {
  let scan = scan_live_cells(overlapping_cell_page())
  let mut found = false
  for diagnostic in scan.diagnostics {
    match diagnostic.issue {
      OverlappingCells(500, 502) => found = true
      _ => ()
    }
  }
  assert_true(found)
}
