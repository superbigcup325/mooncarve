///|
/// Live evidence for a table whose live rowid 7 holds `[Null, Text("kept")]`,
/// plus live rowid 9 whose payload the walk could not read (a partial row).
fn live_for_classification() -> LiveEvidence {
  let rowids : Set[Int64] = Set([])
  rowids.insert(7L)
  rowids.insert(9L)
  let kept = column_key([Null, Text("kept")])
  let payloads : Map[Int64, String] = Map([])
  payloads.set(7L, kept)
  let payload_set : Set[String] = Set([])
  payload_set.insert(kept)
  { rowids, payloads, payload_set, complete: true, }
}

///|
/// A page-hole record carries no rowid (a slot cannot vouch for one), so the
/// `Some` cases below are the freed-page and history passes, whose rowids come
/// from a b-tree walk over an intact cell pointer array.
test "classification follows live evidence, not the complement alone" {
  let live = live_for_classification()
  // Same rowid, same payload: a moved copy of a row that is still here.
  match classify_slot_record(live, Some(7L), [Null, Text("kept")]) {
    LiveCopy => ()
    _ => fail("an unchanged live row must be dropped as a moved copy")
  }
  // Same rowid, different payload: the live row now holds something else.
  match classify_slot_record(live, Some(7L), [Null, Text("old")]) {
    Report(Medium, Superseded, basis) =>
      inspect(
        basis,
        content="rowid_live,payload_changed,reuse_undecidable,inside_freeblock",
      )
    _ => fail("live rowid with a changed payload must be superseded at Medium")
  }
  // Live rowid whose payload the walk could not read: never called deleted.
  match classify_slot_record(live, Some(9L), [Null, Text("old")]) {
    Report(Medium, Superseded, _) => ()
    _ => fail("an unreadable live payload must not become a deletion")
  }
  // Rowid absent from the live set: a deletion, but never above Medium, because the
  // table it belongs to is inferred (D19).
  match classify_slot_record(live, Some(8L), [Null, Text("gone")]) {
    Report(Medium, Deleted, basis) =>
      inspect(
        basis,
        content="exact_tiling,column_count,schema_match,inside_freeblock,rowid_absent_from_live",
      )
    _ => fail("rowid-absent record must be reported as deleted at Medium")
  }
  // No rowid, payload a live row holds: moved-copy suspect, dropped.
  match classify_slot_record(live, None, [Null, Text("kept")]) {
    LivePayload => ()
    _ => fail("rowid-less record matching a live payload must be dropped")
  }
  // No rowid, payload no live row holds: undecidable, so guessed at Low.
  match classify_slot_record(live, None, [Null, Text("gone")]) {
    Report(Low, Guessed, basis) =>
      inspect(
        basis,
        content="rowid_lost,payload_absent_from_live,delete_or_superseded_undecidable,inside_freeblock",
      )
    _ => fail("rowid-less record with no live payload must be guessed at Low")
  }
}

///|
/// `WITHOUT ROWID` is a table option that follows the column list. The same two
/// words appear in defaults and check constraints of ordinary tables, and a
/// genuine option may be split across a line break, so it is decided on tokens
/// after the closing parenthesis rather than on a substring.
test "the without-rowid option is read as a table option" {
  assert_false(contains_without_rowid("CREATE TABLE t(a, b TEXT)"))
  assert_true(contains_without_rowid("CREATE TABLE t(a, b) WITHOUT ROWID"))
  assert_true(contains_without_rowid("CREATE TABLE t(a, b) without rowid"))
  assert_true(contains_without_rowid("CREATE TABLE t(a, b) WITHOUT\n  ROWID"))
  assert_true(contains_without_rowid("CREATE TABLE t(a) WITHOUT ROWID, STRICT"))
}

///|
test "the words inside a column definition are not the option" {
  // A default or a check constraint may hold the same words in an ordinary
  // rowid table. Reading them as the option skips the table and its live rows
  // get carved as orphan pages under another table's name.
  assert_false(
    contains_without_rowid("CREATE TABLE t(a, b TEXT DEFAULT 'without rowid')"),
  )
  assert_false(
    contains_without_rowid("CREATE TABLE t(a CHECK (a <> 'without rowid'))"),
  )
  // A column named `without` of type `rowid` is legal too.
  assert_false(contains_without_rowid("CREATE TABLE t(without rowid)"))
  // A quoted identifier must not be mistaken for the option either.
  assert_false(contains_without_rowid("CREATE TABLE t(a) -- WITHOUT ROWID\n"))
}

///|
/// Live evidence for a table whose b-tree walk reported a page it could not read.
fn incomplete_live() -> LiveEvidence {
  let rowids : Set[Int64] = Set([])
  let payloads : Map[Int64, String] = Map([])
  let payload_set : Set[String] = Set([])
  { rowids, payloads, payload_set, complete: false, }
}

///|
test "an incomplete live view never yields a deletion claim" {
  // One unreadable page takes its rowids out of the live set, so every row on it
  // looks absent. The bytes are still evidence, but the identity is not: the
  // record is guessed at Low, never asserted as a deletion.
  let live = incomplete_live()
  match classify_slot_record(live, Some(8L), [Null, Text("gone")]) {
    Report(Low, Guessed, basis) =>
      inspect(
        basis,
        content="rowid_absent_from_live,live_view_incomplete,inside_freeblock",
      )
    _ => fail("an incomplete live view must not assert a deletion")
  }
  // A rowid that is live still decides: superseded is a statement about the live
  // row, and an incomplete view cannot make it wrong.
  let live_kept = live_for_classification()
  match classify_slot_record(live_kept, Some(7L), [Null, Text("old")]) {
    Report(Medium, Superseded, _) => ()
    _ => fail("a live rowid must still be superseded")
  }
}

///|
/// A record at a chosen slot and identity, for the ordering tests.
fn record_at(
  table : String,
  rowid : Int64,
  state : RecordState,
  page : Int32,
  offset : Int32,
) -> CarvedRecord {
  {
    table,
    rowid: Some(rowid),
    tier: Full,
    confidence: Low,
    state,
    basis: "test",
    provenance: [{ page, offset, len: 4, }],
    columns: [],
  }
}

///|
test "records sharing a slot still have one order" {
  // A base image and a history image can report the same page and offset. The
  // key used to be (page, offset) alone, so their order fell to an unstable
  // sort; the comparison now continues through table, rowid and state.
  let a = record_at("a", 1L, Deleted, 3, 100)
  let b = record_at("b", 1L, Deleted, 3, 100)
  assert_true(compare_records(a, b) < 0)
  assert_true(compare_records(b, a) > 0)
  assert_eq(compare_records(a, a), 0)
  // A smaller page orders first whatever the identity.
  assert_true(compare_records(record_at("z", 9L, Deleted, 2, 500), a) < 0)
  // Same page and offset, same table: the rowid decides.
  assert_true(
    compare_records(
      record_at("a", 1L, Deleted, 3, 100),
      record_at("a", 2L, Deleted, 3, 100),
    ) <
    0,
  )
}
