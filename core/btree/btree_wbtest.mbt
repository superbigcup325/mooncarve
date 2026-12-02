///|
fn small_tree(
  left : Byte,
  overflow_next : Byte,
  first_cell : Byte,
  first_overflow~ : Byte = b'\x04',
) -> @page.Database raise @page.PageError {
  @page.open_database(
    Bytes::makei(2048, i => {
      match i {
        0..<16 => b"SQLite format 3\x00"[i]
        16 => b'\x02'
        18 | 19 | 59 | 511 => b'\x01'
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
