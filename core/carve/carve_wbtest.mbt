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
  { rowids, payloads, payload_set, }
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
