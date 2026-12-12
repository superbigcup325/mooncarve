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
/// and only when exactly one table matches. A row is then classified against that
/// table's live view: an unchanged live rowid is a moved copy and is dropped,
/// a live rowid with a different payload is a superseded version, and only a
/// rowid absent from the live set can be reported as deleted.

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
  /// cell's payload-size and rowid varints. Freed-page and history records keep
  /// it, and a later pass fills it in when the same row turns up twice.
  mut rowid : Int64?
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
  /// The schema's root page for this table is not a table b-tree page, so the
  /// table's live view cannot be read. A freed or orphan page must not be
  /// attributed to such a table: with an unreadable live view every rowid looks
  /// absent, and an intact live row would be reported as a deletion.
  RootPageNotTable(String, Int32)
  /// `WITHOUT ROWID` tables have no rowid and their cells are index records.
  WithoutRowid(String)
  /// The live b-tree of this table could not be read whole: table, issues. Its
  /// missing rowids are not evidence of deletion, so nothing is asserted.
  IncompleteLiveView(String, Int32)
  /// Page, expected column count, decoded column count.
  ColumnMismatch(Int32, Int32, Int32)
  /// A candidate overlapped a live extent: the complement assumption broke.
  OutsideLiveExtents(Int32, Int32, Int32)
  /// More than one start offset tiles the slot exactly: page, block offset, count.
  AmbiguousSlot(Int32, Int32, Int32)
  /// A freed page whose rows fit no single table: page, candidates by signature,
  /// candidates by column count.
  AmbiguousTable(Int32, Int32, Int32)
  /// An orphan page (no table reaches it, the freelist does not own it) held no
  /// rowid-bearing cells this build can read.
  OrphanPageSkipped(Int32)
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
  mut ambiguous_slots : Int32
  /// Page-hole records dropped because their payload is the current payload of a
  /// live row: a moved copy, not a deletion.
  mut live_copy_rejected : Int32
  /// Rowid-less page-hole records dropped because their payload matches a live
  /// row of the table: a moved-copy suspect, not a deletion.
  mut live_payload_rejected : Int32
  mut history_pages_scanned : Int32
  mut history_records : Int32
  mut superseded_records : Int32
  /// Orphan pages (no table reaches them, the freelist does not own them) that
  /// parsed as leaf table pages and were carved, and the rows that came out.
  mut orphan_pages_scanned : Int32
  mut orphan_records : Int32
}

///|
/// One page image from another version of the file: a WAL frame, a rollback
/// journal record, or the base image of a page the WAL has since replaced.
pub(all) struct HistoryImage {
  page : Int32
  image : Bytes
  /// `"wal"` or `"journal"`; goes into `basis` so a reader can tell them apart.
  source : String
}

///|
/// Dedupe state. A row can be reached by more than one pass — a history image and
/// a page hole hold the same bytes — so records are keyed by identity.
priv struct Seen {
  // Identity known: table + rowid + payload, or table + position + payload.
  by_key : Map[String, Int32]
  // Records that carry a rowid, indexed by payload: only these may absorb a
  // rowid-less sighting of the same bytes.
  by_identified_payload : Map[String, Int32]
  // Sightings with no rowid, queued by payload. A row recovered from a page hole
  // and again from a freed page is one row; when the page kept the rowid, the
  // queued sighting is upgraded rather than reported twice.
  anonymous : Map[String, Array[Int32]]
}

///|
fn payload_key(table : String, columns : Array[@record.Value]) -> String {
  table + "\u{1}" + column_key(columns)
}

///|
fn record_key(
  table : String,
  rowid : Int64?,
  columns : Array[@record.Value],
  provenance : Provenance,
) -> String {
  match rowid {
    Some(rowid) =>
      table + "\u{1}" + rowid.to_string() + "\u{1}" + column_key(columns)
    // Without a rowid the only identity a record has is where it sat. Rows that
    // differ solely in an INTEGER PRIMARY KEY are byte-identical — SQLite stores
    // the key as NULL in the payload — so payload equality is not identity.
    None =>
      table +
      "\u{1}" +
      provenance.page.to_string() +
      ":" +
      provenance.offset.to_string() +
      "\u{1}" +
      column_key(columns)
  }
}

///|
/// Fold a repeated sighting into the record that already exists. Returns true
/// when the caller should not add a new record.
fn merge_seen(
  seen : Seen,
  result : CarveResult,
  table : String,
  rowid : Int64?,
  columns : Array[@record.Value],
  provenance : Provenance,
) -> Bool {
  let key = record_key(table, rowid, columns, provenance)
  if seen.by_key.get(key) is Some(index) {
    result.records[index].provenance.push(provenance)
    return true
  }
  match rowid {
    None =>
      match seen.by_identified_payload.get(payload_key(table, columns)) {
        Some(index) => {
          result.records[index].provenance.push(provenance)
          return true
        }
        None => ()
      }
    Some(found) => {
      let payload = payload_key(table, columns)
      match seen.anonymous.get(payload) {
        Some(queue) =>
          if !queue.is_empty() {
            let index = queue.remove(0)
            result.records[index].rowid = Some(found)
            result.records[index].provenance.push(provenance)
            seen.by_identified_payload.set(payload, index)
            seen.by_key.set(
              record_key(table, Some(found), columns, provenance),
              index,
            )
            return true
          }
        None => ()
      }
    }
  }
  false
}

///|
fn remember_seen(
  seen : Seen,
  result : CarveResult,
  table : String,
  rowid : Int64?,
  columns : Array[@record.Value],
  provenance : Provenance,
) -> Unit {
  // Called after the push, so the record just added sits at length - 1.
  let index = result.records.length() - 1
  seen.by_key.set(record_key(table, rowid, columns, provenance), index)
  let payload = payload_key(table, columns)
  match rowid {
    Some(_) =>
      match seen.by_identified_payload.get(payload) {
        Some(_) => ()
        None => seen.by_identified_payload.set(payload, index)
      }
    None =>
      match seen.anonymous.get(payload) {
        Some(queue) => queue.push(index)
        None => seen.anonymous.set(payload, [index])
      }
  }
}

///|
pub(all) struct CarveResult {
  records : Array[CarvedRecord]
  /// Tables as declared in `sqlite_schema`, sorted by name. Carrying the DDL out
  /// of the carve is what lets a rebuild name its columns instead of inventing
  /// `c0..cN`.
  schema : Array[TableRef]
  /// Records whose overflow tail could not be read: the inline prefix decoded, the
  /// rest is missing. Kept apart from `records` so nothing full is mixed with them.
  fragments : Array[CarvedRecord]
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
  without_rowid : Bool
}

///|
priv struct TableWork {
  name : String
  walk : @btree.TableWalk
  /// Whether the schema's root page is a table b-tree page. A table whose root
  /// page is something else has no live view this build can read, and its
  /// absence of live rows is not evidence of deletion.
  root_ok : Bool
  /// From a live row when the table has one, otherwise from its CREATE TABLE.
  column_count : Int32?
  /// Serial-type shape of a live row; the anchor for freed-page attribution.
  signature : String?
  /// Whether the walk read every live page. False means a rowid missing from the
  /// walk may still be live, so no deletion may be asserted for this table.
  complete : Bool
}

///|
/// What the current view of one table says about a page-hole candidate: which
/// rowids are still live, the payload each live rowid holds now, and every
/// payload a live row of this table holds. Carving is complement-first, but the
/// complement is not the same as "deleted" — a row that moved keeps a stale copy
/// in the hole it used to occupy.
priv struct LiveEvidence {
  rowids : Set[Int64]
  payloads : Map[Int64, String]
  payload_set : Set[String]
  /// Whether the table's b-tree walk reached every page without a diagnostic.
  /// When it did not, a rowid missing from `rowids` may simply live on a page
  /// that could not be read, so absence is not evidence of deletion.
  complete : Bool
}

///|
fn live_evidence(work : TableWork) -> LiveEvidence {
  let rowids = @btree.live_rowids(work.walk)
  let payloads : Map[Int64, String] = Map([])
  let payload_set : Set[String] = Set([])
  for row in work.walk.rows {
    let payload = column_key(row.record.values)
    payloads.set(row.rowid, payload)
    payload_set.insert(payload)
  }
  { rowids, payloads, payload_set, complete: work.complete, }
}

///|
/// What a page-hole record is, given the table's live evidence.
priv enum SlotVerdict {
  /// Live rowid, same payload as now: a moved copy of a row that is still here.
  LiveCopy
  /// No rowid, but the payload is one a live row holds: moved-copy suspect.
  LivePayload
  /// Reportable, with the confidence, state and basis the evidence supports.
  Report(Confidence, RecordState, String)
}

///|
/// Classify one record carved out of a freed slot. The live set decides what can
/// be claimed: bytes alone cannot tell a moved copy from a deletion, so only a
/// rowid absent from the live view is called `deleted` at High confidence.
fn classify_slot_record(
  live : LiveEvidence,
  rowid : Int64?,
  columns : Array[@record.Value],
) -> SlotVerdict {
  let payload = column_key(columns)
  match rowid {
    Some(id) =>
      if live.rowids.contains(id) {
        let unchanged = match live.payloads.get(id) {
          Some(current) => current == payload
          None => false
        }
        if unchanged {
          LiveCopy
        } else {
          Report(
            Medium,
            Superseded,
            "rowid_live,payload_changed,reuse_undecidable,inside_freeblock",
          )
        }
      } else if !live.complete {
        // The rowid is missing from a live view that could not be read whole, so
        // absence proves nothing. Report the bytes as a guess: the identity the
        // record needs is exactly what the unreadable page held.
        Report(
          Low,
          Guessed,
          "rowid_absent_from_live,live_view_incomplete,inside_freeblock",
        )
      } else {
        // Medium, never High: the rowid is certain (a b-tree walk read it) but the
        // table is inferred, and a dropped table of the same shape is
        // indistinguishable from the surviving one (D19).
        Report(
          Medium,
          Deleted,
          "exact_tiling,column_count,schema_match,inside_freeblock,rowid_absent_from_live",
        )
      }
    None =>
      if live.payload_set.contains(payload) {
        LivePayload
      } else {
        Report(
          Low,
          Guessed,
          "rowid_lost,payload_absent_from_live,delete_or_superseded_undecidable,inside_freeblock",
        )
      }
  }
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
  tables_from_schema(@btree.walk_table(database, 1L))
}

///|
fn tables_from_schema(schema : @btree.TableWalk) -> Array[TableRef] {
  let tables : Array[TableRef] = []
  for row in schema.rows {
    match row.record.values {
      [Text("table"), Text(name), Text(owner), Integer(root), Text(sql)] if name ==
        owner =>
        tables.push({
          name,
          root,
          sql,
          without_rowid: contains_without_rowid(sql),
        })
      _ => ()
    }
  }
  tables.sort_by_key(table => table.name)
  tables
}

///|
/// Whether page 1 could be walked without a diagnostic. When it could not, a
/// table may be missing from the schema, and with it every page that table
/// reaches — pages that then look unreferenced and whose live rows look deleted.
pub fn schema_complete(database : @page.Database) -> Bool {
  @btree.walk_table(database, 1L).diagnostics.is_empty()
}

///|
/// The characters of a DDL statement with `--` line comments and `/* */` blocks
/// removed. A quoted region keeps its text: `'--'` is data, not a comment.
fn strip_sql_comments(chars : Array[Char]) -> Array[Char] {
  let out : Array[Char] = []
  let mut i = 0
  let mut in_single = false
  let mut in_double = false
  while i < chars.length() {
    let c = chars[i]
    if in_single || in_double {
      out.push(c)
      if (in_single && c == '\'') || (in_double && c == '"') {
        in_single = false
        in_double = false
      }
      i += 1
      continue
    }
    if c == '\'' {
      in_single = true
      out.push(c)
      i += 1
      continue
    }
    if c == '"' {
      in_double = true
      out.push(c)
      i += 1
      continue
    }
    if c == '-' && i + 1 < chars.length() && chars[i + 1] == '-' {
      i += 2
      while i < chars.length() && chars[i] != '\n' {
        i += 1
      }
      continue
    }
    if c == '/' && i + 1 < chars.length() && chars[i + 1] == '*' {
      i += 2
      while i + 1 < chars.length() && !(chars[i] == '*' && chars[i + 1] == '/') {
        i += 1
      }
      i += 2
      continue
    }
    out.push(c)
    i += 1
  }
  out
}

///|
/// Whether the DDL carries the `WITHOUT ROWID` table option. The option follows
/// the column list's closing parenthesis, so it is read from the tokens after
/// that point: the same two words appear inside defaults and check constraints of
/// ordinary rowid tables, and a genuine option may be split across a line break.
/// A substring match gets both of those wrong, in opposite directions.
fn contains_without_rowid(sql : String) -> Bool {
  let raw : Array[Char] = []
  for c in sql {
    raw.push(c)
  }
  let chars = strip_sql_comments(raw)
  // The column list opens at the first parenthesis outside a quoted identifier.
  let mut open = -1
  let mut in_single = false
  let mut in_double = false
  for i in 0..<chars.length() {
    let c = chars[i]
    if in_single || in_double {
      if (in_single && c == '\'') || (in_double && c == '"') {
        in_single = false
        in_double = false
      }
      continue
    }
    if c == '\'' {
      in_single = true
      continue
    }
    if c == '"' {
      in_double = true
      continue
    }
    if c == '(' {
      open = i
      break
    }
  }
  if open < 0 {
    return false
  }
  // Walk to its matching close, counting nested parentheses and skipping quotes.
  let mut depth = 0
  in_single = false
  in_double = false
  let mut close = -1
  for i in open..<chars.length() {
    let c = chars[i]
    if in_single || in_double {
      if (in_single && c == '\'') || (in_double && c == '"') {
        in_single = false
        in_double = false
      }
      continue
    }
    if c == '\'' {
      in_single = true
      continue
    }
    if c == '"' {
      in_double = true
      continue
    }
    if c == '(' {
      depth += 1
      continue
    }
    if c == ')' {
      depth -= 1
      if depth == 0 {
        close = i
        break
      }
    }
  }
  if close < 0 {
    return false
  }
  // Tokenise the table options that follow and look for the adjacent pair.
  let words : Array[String] = []
  let mut word = StringBuilder()
  let mut has_word = false
  in_single = false
  in_double = false
  for i in (close + 1)..<chars.length() {
    let c = chars[i]
    if in_single || in_double {
      if (in_single && c == '\'') || (in_double && c == '"') {
        in_single = false
        in_double = false
      }
      continue
    }
    if c == '\'' {
      in_single = true
      continue
    }
    if c == '"' {
      in_double = true
      continue
    }
    if is_space(c) || c == ',' || c == ';' || c == '(' || c == ')' {
      if has_word {
        words.push(word.to_string().to_upper())
        word = StringBuilder()
        has_word = false
      }
      continue
    }
    word.write_char(c)
    has_word = true
  }
  if has_word {
    words.push(word.to_string().to_upper())
  }
  let mut i = 0
  while i + 1 < words.length() {
    if words[i] == "WITHOUT" && words[i + 1] == "ROWID" {
      return true
    }
    i += 1
  }
  false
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
/// A tiling of one freed slot: the records and where each starts. No rowid: a slot
/// cannot vouch for one (see the comment above `slot_paths`).
priv struct Tiling {
  records : Array[(Int32, @record.Record)]
}

///|
/// Record length at every offset inside the slot, 0 where no record starts. Only
/// headers are read: no values are decoded here.
fn slot_lengths(
  bytes : BytesView,
  slot_start : Int32,
  slot_end : Int32,
) -> Array[Int32] {
  let n = slot_end - slot_start
  let lengths : Array[Int32] = Array::make(n, 0)
  for i in 0..<n {
    match @record.record_length(bytes[slot_start + i:slot_end]) {
      Some(value) => if value > 0 && i + value <= n { lengths[i] = value }
      None => ()
    }
  }
  lengths
}

///|
/// The width of a surviving cell header at absolute offset `p`, for the reachability
/// walk: the header states a payload size that has to equal the record that starts
/// right after it. Only a width whose claim checks out is returned. The rowid the
/// same header encodes is deliberately not returned: it is checked against the same
/// record that supplied its size, which makes the check self-referential, and a
/// slot's bytes are not evidence of identity (D19).
fn verified_header(
  bytes : BytesView,
  p : Int32,
  slot_start : Int32,
  slot_end : Int32,
  lengths : Array[Int32],
) -> Int32? {
  if p + 3 > slot_end {
    return None
  }
  let header = bytes[p:slot_end]
  let (size, size_width) = @record.decode_sqlite_varint(header, 0) catch {
    _ => return None
  }
  if size < 0L || size > 2147483647L || size_width >= header.length() {
    return None
  }
  let (_rowid, rowid_width) = @record.decode_sqlite_varint(
    header[size_width:],
    0,
  ) catch {
    _ => return None
  }
  let gap = size_width + rowid_width
  if gap < 2 || gap > 9 {
    return None
  }
  let next = p + gap - slot_start
  if next < 0 || next >= lengths.length() {
    return None
  }
  if lengths[next] == size.to_int() {
    Some(gap)
  } else {
    None
  }
}

///|
/// A page-hole record has no identity the page can vouch for.
///
/// The bytes in front of it are often still the freed cell's own
/// `varint payload_size, varint rowid` header, and reading them recovers a rowid
/// often enough to be tempting. They are refused here: the payload size in such a
/// header is checked against the length implied by the *same* record's serial
/// types, which is self-referential, so any debris of the right width that holds
/// the right size passes. A review turned one byte of a page's unused slack into
/// a rowid that belongs to a live row, and the residue of a deleted row was then
/// reported as that live row's previous version
/// (`.internal/review/reports/reviewer-code.md`). A wrong identity is worse than
/// none: the live view is read with it, so it decides delete versus superseded for
/// the wrong row.
///
/// Rowids that *are* evidence come from a b-tree walk — the page's cell pointer
/// array names each cell and the walk validates its header — which is how a freed
/// page and a WAL or journal image keep theirs. A page hole says only that these
/// bytes were a record; `guessed` at low confidence is the claim that matches it.

///|
/// Reachability inside one slot. `gap[i]` is how many bytes follow the record that
/// starts at i before the next record: 0 when the record ends the slot, the width
/// of a verified cell header, or the four bytes of a freeblock header that
/// replaced one.
priv struct SlotPaths {
  reach : Array[Bool]
  gap : Array[Int32]
}

///|
fn slot_paths(
  bytes : BytesView,
  slot_start : Int32,
  slot_end : Int32,
) -> SlotPaths {
  let n = slot_end - slot_start
  let lengths = slot_lengths(bytes, slot_start, slot_end)
  let reach : Array[Bool] = Array::make(n + 1, false)
  let gap : Array[Int32] = Array::make(n + 1, 0)
  reach[n] = true
  let mut i = n - 1
  while i >= 0 {
    let step = lengths[i]
    if step > 0 && i + step <= n {
      if i + step == n {
        reach[i] = true
        gap[i] = 0
      } else {
        let mut done = false
        match
          verified_header(
            bytes,
            slot_start + i + step,
            slot_start,
            slot_end,
            lengths,
          ) {
          Some(header_len) => {
            let at = i + step + header_len
            if at < n && reach[at] {
              reach[i] = true
              gap[i] = header_len
              done = true
            }
          }
          None => ()
        }
        if !done {
          // The four bytes are a freeblock header that replaced the cell header.
          let at = i + step + 4
          if at < n && lengths[at] > 0 && reach[at] {
            reach[i] = true
            gap[i] = 4
          }
        }
      }
    }
    i -= 1
  }
  { reach, gap, }
}

///|
/// Decode the chain starting at slot-relative `start`, following the gaps the
/// reachability pass chose. Fails when a record does not decode or does not carry
/// the table's column count.
fn build_tiling(
  bytes : BytesView,
  slot_start : Int32,
  start : Int32,
  slot_end : Int32,
  paths : SlotPaths,
  encoding : @page.TextEncoding,
  column_count : Int32,
) -> Tiling? {
  let records : Array[(Int32, @record.Record)] = []
  let mut at = start
  while at < slot_end - slot_start {
    let length = match @record.record_length(bytes[slot_start + at:slot_end]) {
      Some(length) => length
      None => return None
    }
    if length <= 0 || slot_start + at + length > slot_end {
      return None
    }
    let record = @record.decode_record(
      bytes[slot_start + at:slot_start + at + length],
      encoding,
    ) catch {
      _ => return None
    }
    if record.values.length() != column_count {
      return None
    }
    // No rowid: the gap between two records can hold a cell header, but its size
    // check is self-referential and a slot cannot vouch for an identity (D19). The
    // row is reported as `guessed`/low and classified by payload instead.
    records.push((slot_start + at, record))
    let next = at + length + paths.gap[at]
    if next <= at {
      return None
    }
    at = next
    if records.length() > 4096 {
      return None
    }
  }
  if at != slot_end - slot_start || records.is_empty() {
    return None
  }
  Some({ records, })
}

///|
/// Every way this slot can be tiled, in ascending start order.
fn tile_slot(
  bytes : BytesView,
  slot_start : Int32,
  slot_end : Int32,
  encoding : @page.TextEncoding,
  column_count : Int32,
) -> Array[Tiling] {
  let tilings : Array[Tiling] = []
  let n = slot_end - slot_start
  if n <= 0 {
    return tilings
  }
  let paths = slot_paths(bytes, slot_start, slot_end)
  for start in 0..<n {
    if paths.reach[start] {
      match
        build_tiling(
          bytes, slot_start, start, slot_end, paths, encoding, column_count,
        ) {
        Some(tiling) => tilings.push(tiling)
        None => ()
      }
    }
  }
  tilings
}

///|
/// One slot: a freed freeblock, or a run of freed cells that ended up in the
/// page's unallocated gap. A record only counts when it tiles the slot exactly;
/// the freeblock header may have eaten the first cell's own header, so the walk
/// may start at any offset inside the slot.
fn carve_slot(
  page_id : Int32,
  bytes : BytesView,
  extents : Array[@btree.CellRef],
  slot_start : Int32,
  slot_end : Int32,
  encoding : @page.TextEncoding,
  column_count : Int32,
  table : String,
  live : LiveEvidence,
  result : CarveResult,
  seen : Seen,
) -> Unit {
  if slot_end - slot_start <= 0 {
    result.stats.blocks_rejected += 1
    return
  }
  if overlaps(extents, slot_start, slot_end - slot_start) {
    result.diagnostics.push(
      OutsideLiveExtents(page_id, slot_start, slot_end - slot_start),
    )
    result.stats.blocks_rejected += 1
    return
  }
  let tilings = tile_slot(bytes, slot_start, slot_end, encoding, column_count)
  if tilings.is_empty() {
    result.stats.blocks_rejected += 1
    return
  }
  // Several starts reaching the slot end means the bytes admit more than one
  // self-consistent parse. Nothing in the slot says which one is the freed cell
  // run, so the slot is rejected whole rather than downgraded to the earliest
  // offset (D3): a shifted parse is a phantom row, not weaker evidence.
  if tilings.length() > 1 {
    result.stats.ambiguous_slots += 1
    result.stats.blocks_rejected += 1
    result.diagnostics.push(
      AmbiguousSlot(page_id, slot_start, tilings.length()),
    )
    return
  }
  result.stats.blocks_accepted += 1
  let tiling = tilings[0]
  for offset_record in tiling.records {
    let (offset, record) = offset_record
    match classify_slot_record(live, None, record.values) {
      // Unreachable from this pass: a page hole has no rowid, and `LiveCopy` is
      // only returned for a record that has one. The freed-page and history
      // passes, which do have rowids, are where `live_copy_rejected` moves.
      LiveCopy => continue
      LivePayload => {
        result.stats.live_payload_rejected += 1
        continue
      }
      Report(confidence, state, basis) => {
        // The record's own length, not the rest of the slot: a slot can hold
        // several records, and a provenance span that covers all of them
        // overstates where this row's bytes are.
        let len = match @record.record_length(bytes[offset:slot_end]) {
          Some(length) => length
          None => slot_end - offset
        }
        let provenance : Provenance = { page: page_id, offset, len, }
        if merge_seen(seen, result, table, None, record.values, provenance) {
          continue
        }
        result.records.push({
          table,
          rowid: None,
          tier: Full,
          confidence,
          state,
          basis,
          provenance: [provenance],
          columns: record.values,
        })
        remember_seen(seen, result, table, None, record.values, provenance)
      }
    }
  }
}

///|
/// Pass 1: carve freeblocks on the leaf pages of one table.
fn carve_page_holes(
  database : @page.Database,
  work : TableWork,
  column_count : Int32,
  result : CarveResult,
  seen : Seen,
) -> Unit {
  if !work.complete {
    // Nothing is carved from a table whose live view is incomplete. The bytes
    // are still there, but every one of them could be a live row the walk could
    // not reach, and a guessed record that duplicates a live row is a false
    // positive the live-row gate is right to reject.
    return
  }
  let pages : Array[Int32] = []
  for id in work.walk.btree_pages {
    pages.push(id)
  }
  pages.sort()
  let encoding = database.header.encoding
  let live = live_evidence(work)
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
      carve_slot(
        id,
        bytes,
        scan.extents,
        block.start + 4,
        block.start + block.len,
        encoding,
        column_count,
        work.name,
        live,
        result,
        seen,
      )
    }
    // The gap needs no header skip: the cells there were never given a freeblock.
    let pointers_end = layout.pointers.start + layout.pointers.len
    if layout.content_start > pointers_end {
      result.stats.blocks_seen += 1
      carve_slot(
        id,
        bytes,
        scan.extents,
        pointers_end,
        layout.content_start,
        encoding,
        column_count,
        work.name,
        live,
        result,
        seen,
      )
    }
  }
}

///|
/// Whether a table's root page is a table b-tree page. A schema pointer can name
/// a page of another kind — the anti-forensic corpus does exactly that — and a
/// table whose root is an index or an overflow page has no reachable rows, which
/// must not be read as "every row of it was deleted".
fn is_table_root(database : @page.Database, root : Int64) -> Bool {
  let page = database.page(root) catch { _ => return false }
  let layout = @page.btree_layout(page) catch { _ => return false }
  match layout.kind {
    InteriorTable | LeafTable => true
    _ => false
  }
}

///|
/// Which table a freed page's row belongs to. The column count is the anchor and
/// it has to be unique: an emptied table has no live row to give it a signature,
/// so a serial-type match computed over the remaining tables says nothing about
/// whether the page belonged to that emptied table. When exactly one table has
/// the row's column count, a signature match on that table is a second, stronger
/// anchor and the caller may claim High confidence; anything else is dropped
/// (D11). Returns the table, whether the attribution is strong, and the two
/// candidate counts for the diagnostic.
fn infer_table(
  work : Array[TableWork],
  values : Array[@record.Value],
) -> (TableWork?, Bool, Int32, Int32) {
  let signature = signature_of(values)
  let count = values.length()
  let by_count : Array[TableWork] = []
  let mut by_shape = 0
  let mut shape_matched = false
  for table in work {
    // A table whose live b-tree could not be read whole cannot be told apart
    // from its own residue: every rowid on the unreadable page looks absent.
    if !table.root_ok || !table.complete {
      continue
    }
    match table.column_count {
      Some(columns) =>
        if columns == count {
          by_count.push(table)
          match table.signature {
            Some(shape) =>
              if shape == signature {
                by_shape += 1
                shape_matched = true
              }
            None => ()
          }
        }
      None => ()
    }
  }
  if by_count.length() != 1 {
    return (None, false, by_shape, by_count.length())
  }
  (Some(by_count[0]), shape_matched, by_shape, 1)
}

///|
/// Carve one page that nothing references any more: a page the freelist owns, or
/// an orphan page (a page no table reaches and the freelist does not list — a
/// leaked page, which is still evidence). Its rows keep their rowids because the
/// cell pointer array and the cells survive, so the same live-evidence rule as a
/// page hole decides what each one is: an unchanged live rowid is a moved copy, a
/// live rowid with a different payload is a superseded version, and only a rowid
/// absent from the live set is reported as deleted.
fn carve_freed_like_page(
  database : @page.Database,
  work : Array[TableWork],
  id : Int32,
  source : String,
  evidence : Map[String, LiveEvidence],
  result : CarveResult,
  seen : Seen,
) -> Unit {
  let page = database.page(id.to_int64()) catch { _ => return }
  let layout = @page.btree_layout(page) catch { _ => return }
  if layout.kind != @page.LeafTable {
    return
  }
  let walk = @btree.walk_table(database, id.to_int64())
  if walk.rows.is_empty() {
    if source == "orphan_page" {
      result.diagnostics.push(OrphanPageSkipped(id))
    } else {
      result.diagnostics.push(FreedPageSkipped(id))
    }
    return
  }
  if source == "orphan_page" {
    result.stats.orphan_pages_scanned += 1
  } else {
    result.stats.freed_pages_scanned += 1
  }
  for row in walk.rows {
    if catalog_entry(row.record.values) {
      continue
    }
    let (table, strong, by_shape, by_count_candidates) = infer_table(
      work,
      row.record.values,
    )
    let table = match table {
      Some(table) => table
      None => {
        result.diagnostics.push(
          AmbiguousTable(id, by_shape, by_count_candidates),
        )
        continue
      }
    }
    let live = match evidence.get(table.name) {
      Some(live) => live
      None => {
        let computed = live_evidence(table)
        evidence.set(table.name, computed)
        computed
      }
    }
    let inference = if strong {
      "table_inferred_by_signature"
    } else {
      "table_inferred_by_column_count"
    }
    match classify_slot_record(live, Some(row.rowid), row.record.values) {
      LiveCopy => {
        result.stats.live_rowid_rejected += 1
        result.diagnostics.push(LiveRowidRejected(id, table.name, row.rowid))
        continue
      }
      // Unreachable in this pass: a freed-page row always has a rowid, and
      // `LivePayload` is only returned for a record without one.
      LivePayload => continue
      Report(_, state, _) => {
        let basis = match state {
          Superseded =>
            "\{source},rowid_live,payload_changed,cell_intact,rowid_from_cell_header,reuse_undecidable,\{inference}"
          _ =>
            if live.complete {
              "\{source},rowid_absent_from_live,cell_intact,rowid_from_cell_header,\{inference}"
            } else {
              "\{source},rowid_absent_from_live,live_view_incomplete,cell_intact,rowid_from_cell_header,\{inference}"
            }
        }
        // A freed page names no table: attribution is inference, whether from a
        // unique serial-type signature or from a unique column count, and a
        // dropped table of the same shape is indistinguishable from the surviving
        // one (copying a table's rows elsewhere and dropping it leaves exactly
        // that). So a freed-page deletion is Medium at best. High would need a
        // certain table *and* a certain rowid, and no residue in a page has both:
        // a page hole has the table and not the row, a freed page the row and not
        // the table.
        let report_confidence = if live.complete { Medium } else { Low }
        let provenance : Provenance = {
          page: row.cell.page,
          offset: row.cell.offset,
          len: row.cell.len,
        }
        if merge_seen(
            seen,
            result,
            table.name,
            Some(row.rowid),
            row.record.values,
            provenance,
          ) {
          continue
        }
        result.records.push({
          table: table.name,
          rowid: Some(row.rowid),
          tier: Full,
          confidence: report_confidence,
          state,
          basis,
          provenance: [
            { page: row.cell.page, offset: row.cell.offset, len: row.cell.len, },
          ],
          columns: row.record.values,
        })
        remember_seen(
          seen,
          result,
          table.name,
          Some(row.rowid),
          row.record.values,
          provenance,
        )
        if state == Superseded {
          result.stats.superseded_records += 1
        }
        if source == "orphan_page" {
          result.stats.orphan_records += 1
        } else {
          result.stats.freed_records += 1
        }
      }
    }
  }
}

///|
/// Pass 2: the leaf pages the freelist owns. A page a table still reaches is not
/// free, whatever the chain says.
fn carve_freed_pages(
  database : @page.Database,
  work : Array[TableWork],
  freelist : Array[@freelist.FreelistEntry],
  evidence : Map[String, LiveEvidence],
  result : CarveResult,
  seen : Seen,
) -> Unit {
  for entry in freelist {
    if entry.role != Leaf {
      continue
    }
    if result.referenced.contains(entry.page) {
      continue
    }
    carve_freed_like_page(
      database,
      work,
      entry.page,
      "freed_page",
      evidence,
      result,
      seen,
    )
  }
}

///|
/// Pass 2b: orphan pages — pages no table reaches and the freelist does not own,
/// which SQLite has leaked (a failed balance, a truncated file). They are residue
/// all the same: leaving them unread would put real deletions into the harness's
/// `fn` column with nothing said about them.
fn carve_orphan_pages(
  database : @page.Database,
  work : Array[TableWork],
  freelist : Array[@freelist.FreelistEntry],
  evidence : Map[String, LiveEvidence],
  result : CarveResult,
  seen : Seen,
) -> Unit {
  let listed : Set[Int32] = Set([])
  for entry in freelist {
    listed.insert(entry.page)
  }
  for id in 2..<=database.page_count {
    if result.referenced.contains(id) || listed.contains(id) {
      continue
    }
    carve_freed_like_page(
      database, work, id, "orphan_page", evidence, result, seen,
    )
  }
}

///|
/// Index of the payload each live row currently has, so a history image can tell
/// "this row is still here unchanged" from "this row was updated".
fn live_payload_index(work : Array[TableWork]) -> Map[String, String] {
  let index : Map[String, String] = Map([])
  for table in work {
    for row in table.walk.rows {
      index.set(
        table.name + "\u{1}" + row.rowid.to_string(),
        column_key(row.record.values),
      )
    }
  }
  index
}

///|
/// Pass 3: rows that only exist in another version of a page. The rowid and the
/// cell header survive in those images, so the only thing left to decide is
/// whether the row is gone from the current view (deleted) or changed in it
/// (superseded).
fn carve_history(
  database : @page.Database,
  work : Array[TableWork],
  images : Array[HistoryImage],
  result : CarveResult,
  seen : Seen,
) -> Unit {
  let payloads = live_payload_index(work)
  for image in images {
    if image.page == 1 {
      continue
    }
    let page : @page.Page = {
      id: image.page,
      bytes: image.image.exact_view(),
      usable_size: database.header.page_size - database.header.reserved_bytes,
    }
    let layout = @page.btree_layout(page) catch { _ => continue }
    if layout.kind != @page.LeafTable {
      continue
    }
    let cells = @btree.read_cells(page, database.header.encoding)
    if cells.is_empty() {
      continue
    }
    result.stats.history_pages_scanned += 1
    for cell in cells {
      // A historical page can have changed owners. These five fields also
      // describe catalog entries, so they cannot establish a user-table row.
      if catalog_entry(cell.record.values) {
        continue
      }
      let rowid = match cell.rowid {
        Some(rowid) => rowid
        None => continue
      }
      let (table, _, _, _) = infer_table(work, cell.record.values)
      let table = match table {
        Some(table) => table
        None => continue
      }
      let key = "\{table.name}\u{1}\{rowid.to_string()}"
      let live = @btree.live_rowids(table.walk).contains(rowid)
      let same_payload = match payloads.get(key) {
        Some(current) => current == column_key(cell.record.values)
        None => false
      }
      if live && same_payload {
        // Still the current version of a live row: nothing was deleted here.
        continue
      }
      let state = if live {
        result.stats.superseded_records += 1
        Superseded
      } else if !table.complete {
        // An absent rowid from a live view that could not be read whole proves
        // nothing about this row.
        Guessed
      } else {
        Deleted
      }
      let provenance : Provenance = {
        page: image.page,
        offset: cell.cell.offset,
        len: cell.cell.len,
      }
      if merge_seen(
          seen,
          result,
          table.name,
          Some(rowid),
          cell.record.values,
          provenance,
        ) {
        continue
      }
      result.records.push({
        table: table.name,
        rowid: Some(rowid),
        tier: Full,
        confidence: if state == Guessed {
          Low
        } else {
          Medium
        },
        state,
        basis: if state == Superseded {
          "\{image.source}_superseded,cell_intact,rowid_from_cell_header,reuse_undecidable,table_inferred"
        } else if state == Guessed {
          "\{image.source},rowid_absent_from_live,live_view_incomplete,cell_intact,rowid_from_cell_header,table_inferred"
        } else {
          "\{image.source}_deleted,cell_intact,rowid_from_cell_header,table_inferred"
        },
        provenance: [provenance],
        columns: cell.record.values,
      })
      remember_seen(
        seen,
        result,
        table.name,
        Some(rowid),
        cell.record.values,
        provenance,
      )
      result.stats.history_records += 1
    }
  }
}

///|
fn catalog_entry(values : Array[@record.Value]) -> Bool {
  match values {
    [Text(kind), Text(name), Text(owner), Integer(_), Text(sql)] =>
      match kind {
        "table" | "view" => name == owner && sql.has_prefix("CREATE ")
        "index" | "trigger" => sql.has_prefix("CREATE ")
        _ => false
      }
    [Text("index"), Text(name), Text(_), Integer(_), Null] =>
      name.has_prefix("sqlite_autoindex_")
    _ => false
  }
}

///|
/// Carve every table in the file, then the freed pages, then the other versions
/// of pages handed in by the caller (WAL frames, journal records, replaced base
/// pages). Records are sorted by their first provenance entry so two runs over
/// the same bytes agree.
pub fn carve(
  database : @page.Database,
  history : Array[HistoryImage],
) -> CarveResult {
  let result : CarveResult = {
    records: [],
    schema: [],
    fragments: [],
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
      ambiguous_slots: 0,
      live_copy_rejected: 0,
      live_payload_rejected: 0,
      history_pages_scanned: 0,
      history_records: 0,
      superseded_records: 0,
      orphan_pages_scanned: 0,
      orphan_records: 0,
    },
    referenced: Set([]),
  }
  let schema = @btree.walk_table(database, 1L)
  for id in schema.btree_pages {
    result.referenced.insert(id)
  }
  for id in schema.overflow_pages {
    result.referenced.insert(id)
  }
  let schema_ok = schema.diagnostics.is_empty()
  let work : Array[TableWork] = []
  for table in tables_from_schema(schema) {
    result.schema.push(table)
    result.stats.tables += 1
    if table.without_rowid {
      // Its cells are index records: the row is the key, and there is no rowid
      // to check the live-row rule against, so nothing is claimed about it.
      result.diagnostics.push(WithoutRowid(table.name))
      continue
    }
    let walk = @btree.walk_table(database, table.root)
    for page in walk.btree_pages {
      result.referenced.insert(page)
    }
    for page in walk.overflow_pages {
      result.referenced.insert(page)
    }
    let root_ok = is_table_root(database, table.root)
    if !root_ok {
      result.diagnostics.push(RootPageNotTable(table.name, table.root.to_int()))
    }
    let (column_count, signature) = if walk.rows.is_empty() {
      (column_count_from_sql(table.sql), None)
    } else {
      let live = walk.rows[0].record.values
      (Some(live.length()), Some(signature_of(live)))
    }
    // A schema page that could not be read whole may have hidden a table, and
    // with it every page that table reaches: those pages then look unreferenced
    // and their live rows look deleted. No table's live view is trustworthy in
    // that case, so none of them may assert a deletion.
    let complete = root_ok && walk.diagnostics.is_empty() && schema_ok
    if !complete {
      result.diagnostics.push(
        IncompleteLiveView(table.name, walk.diagnostics.length()),
      )
    }
    work.push({
      name: table.name,
      walk,
      root_ok,
      column_count,
      signature,
      complete,
    })
  }
  // Fragments first: they are the weakest evidence, and a later full record of the
  // same row should win rather than be hidden behind it.
  let fragment_seen : Set[String] = Set([])
  for table in work {
    if !table.complete {
      continue
    }
    for row in table.walk.partial {
      let key = "\{table.name}\u{1}\{row.rowid.to_string()}"
      if fragment_seen.contains(key) {
        continue
      }
      fragment_seen.insert(key)
      // These rows come from live leaf cells: the walk read the cell header and
      // the inline prefix, and only the overflow tail was unreadable. The row is
      // therefore still live, and calling it deleted would be a deletion claim
      // about a row nothing deleted.
      result.fragments.push({
        table: table.name,
        rowid: Some(row.rowid),
        tier: Fragment,
        confidence: Low,
        state: Current,
        basis: "inline_prefix,overflow_unreadable,\{row.values.length()}/\{row.declared}_columns",
        provenance: [
          { page: row.cell.page, offset: row.cell.offset, len: row.cell.len, },
        ],
        columns: row.values,
      })
    }
  }
  let seen : Seen = {
    by_key: Map([]),
    by_identified_payload: Map([]),
    anonymous: Map([]),
  }
  // Passes that know a rowid run first: a rowid-less sighting of the same bytes
  // then folds into them instead of being reported a second time.
  let freelist = @freelist.walk_freelist(database)
  // One live view per table, shared by the passes that need it. Built lazily: a
  // file with no freed page pays nothing for a live view it never consults.
  let evidence : Map[String, LiveEvidence] = Map([])
  carve_freed_pages(database, work, freelist.pages, evidence, result, seen)
  carve_orphan_pages(database, work, freelist.pages, evidence, result, seen)
  carve_history(database, work, history, result, seen)
  for table in work {
    if table.walk.rows.is_empty() {
      // An unreadable root page is already diagnosed and has no live view to
      // complete; a reachable table with no row really does have an unknown
      // column count.
      if table.root_ok {
        result.diagnostics.push(UnknownSchema(table.name))
      }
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
  result.records.sort_by(compare_records)
  result.fragments.sort_by(compare_records)
  result
}

///|
/// A total order over recovered records: where the bytes sit, then the identity
/// that separates two records of the same slot (a base image and a history image
/// can share a page and offset), then the state and basis. `sort_by_key` on
/// (page, offset) left ties to an unstable sort, so two records in one slot had
/// no defined order.
fn compare_records(a : CarvedRecord, b : CarvedRecord) -> Int32 {
  let pa = a.provenance[0]
  let pb = b.provenance[0]
  let by_page = pa.page.compare(pb.page)
  if by_page != 0 {
    return by_page
  }
  let by_offset = pa.offset.compare(pb.offset)
  if by_offset != 0 {
    return by_offset
  }
  let by_table = a.table.compare(b.table)
  if by_table != 0 {
    return by_table
  }
  let by_rowid = match (a.rowid, b.rowid) {
    (Some(x), Some(y)) => x.compare(y)
    (Some(_), None) => -1
    (None, Some(_)) => 1
    (None, None) => 0
  }
  if by_rowid != 0 {
    return by_rowid
  }
  let by_state = state_rank(a.state).compare(state_rank(b.state))
  if by_state != 0 {
    return by_state
  }
  a.basis.compare(b.basis)
}

///|
fn state_rank(state : RecordState) -> Int32 {
  match state {
    Current => 0
    Superseded => 1
    Deleted => 2
    Guessed => 3
    RowidReused => 4
  }
}

///|
/// Column names from a `CREATE TABLE` statement, in declaration order. Only the
/// first identifier of each top-level item is taken; table constraints are
/// skipped. Empty when the DDL cannot be read, so a caller can fall back instead
/// of guessing.
pub fn column_names(sql : String) -> Array[String] {
  let chars : Array[Char] = []
  for c in sql {
    chars.push(c)
  }
  let names : Array[String] = []
  let mut open = -1
  for i in 0..<chars.length() {
    if chars[i] == '(' {
      open = i
      break
    }
  }
  if open < 0 {
    return names
  }
  let mut depth = 0
  let mut in_single = false
  let mut in_double = false
  let mut at_item_start = true
  let mut skip_item = false
  let mut current = StringBuilder()
  let mut index = open + 1
  while index < chars.length() {
    let c = chars[index]
    if in_single {
      if c == '\'' {
        in_single = false
      }
      index += 1
      continue
    }
    if in_double {
      if c == '"' {
        // A doubled quote inside a quoted identifier is one character.
        if index + 1 < chars.length() && chars[index + 1] == '"' {
          current.write_char('"')
          index += 2
          continue
        }
        in_double = false
      } else {
        current.write_char(c)
      }
      index += 1
      continue
    }
    if c == ')' {
      if depth == 0 {
        if !skip_item && current.to_string().length() > 0 {
          names.push(current.to_string())
        }
        return names
      }
      depth -= 1
      index += 1
      continue
    }
    if c == '(' {
      depth += 1
      index += 1
      continue
    }
    if c == ',' && depth == 0 {
      if !skip_item && current.to_string().length() > 0 {
        names.push(current.to_string())
      }
      current = StringBuilder()
      skip_item = false
      at_item_start = true
      index += 1
      continue
    }
    if at_item_start {
      if is_space(c) {
        index += 1
        continue
      }
      at_item_start = false
      if c == '"' {
        in_double = true
        index += 1
        continue
      }
      if c == '[' || c == '`' {
        let closing = if c == '[' { ']' } else { '`' }
        index += 1
        while index < chars.length() && chars[index] != closing {
          current.write_char(chars[index])
          index += 1
        }
        index += 1
        // Anything after the identifier in this item is a type or a constraint.
        while index < chars.length() &&
              chars[index] != ',' &&
              chars[index] != ')' {
          index += 1
        }
        continue
      }
      if c == '\'' {
        in_single = true
        skip_item = true
        index += 1
        continue
      }
      // A bare word: keep reading until it ends.
      while index < chars.length() {
        let word_char = chars[index]
        if is_space(word_char) ||
          word_char == ',' ||
          word_char == '(' ||
          word_char == ')' {
          break
        }
        current.write_char(word_char)
        index += 1
      }
      if is_constraint(current.to_string()) {
        skip_item = true
      }
      // Skip the rest of this item.
      while index < chars.length() && chars[index] != ',' && chars[index] != ')' {
        if chars[index] == '(' {
          let mut nesting = 0
          while index < chars.length() {
            if chars[index] == '(' {
              nesting += 1
            } else if chars[index] == ')' {
              nesting -= 1
              if nesting == 0 {
                index += 1
                break
              }
            }
            index += 1
          }
          continue
        }
        index += 1
      }
      continue
    }
    index += 1
  }
  names
}
