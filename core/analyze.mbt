/// The core's only way in: an ordered byte stream. Everything above this port
/// is arithmetic over bytes, which is what lets one build serve the CLI and the
/// browser.

///|
#derive(@debug.Debug)
pub(all) suberror SourceError {
  /// An offset past the end: offset, requested length.
  OutOfRange(UInt64, Int32)
  /// A read returned fewer bytes than the stream declares: offset, wanted, got.
  ShortRead(UInt64, Int32, Int32)
}

///|
pub(open) trait Source {
  fn size(Self) -> UInt64
  fn read(Self, offset : UInt64, len : Int32) -> Bytes raise SourceError
}

///|
pub(all) struct BytesSource {
  data : Bytes
}

///|
pub fn BytesSource::from_bytes(data : Bytes) -> BytesSource {
  { data, }
}

///|
pub impl Source for BytesSource with fn size(self) {
  self.data.length().to_uint64()
}

///|
pub impl Source for BytesSource with fn read(self, offset, len) {
  let total = self.data.length()
  if len < 0 || offset > total.to_uint64() {
    raise OutOfRange(offset, len)
  }
  let start = offset.to_int()
  let want = len.min(total - start)
  let buffer : Array[Byte] = Array::make(want, b'\x00')
  for i in 0..<want {
    buffer[i] = self.data[start + i]
  }
  Bytes::from_array(buffer)
}

///|
/// Errors that reach a binding. Each maps to one exit code.
#derive(@debug.Debug)
pub(all) suberror AnalyzeError {
  /// The stream itself failed: unreadable file, truncated read.
  Source(SourceError)
  /// The bytes are not a database this reader can trust.
  Format(@page.PageError)
  /// Understood but out of scope for this build.
  Unsupported(String)
}

///|
pub(all) struct AnalyzeOptions {
  /// Shown in `input.name`; the binding owns paths, the core does not.
  input_name : String
  mut no_timestamp : Bool
  /// Set by the binding; required when `no_timestamp` is false.
  mut timestamp : String
}

///|
pub fn AnalyzeOptions::new(input_name : String) -> AnalyzeOptions {
  { input_name, no_timestamp: false, timestamp: "1970-01-01T00:00:00Z", }
}

///|
/// The bytes an analysis runs on: the database plus whichever sidecars the
/// binding found next to it.
pub(all) struct Sources {
  base : Bytes
  wal : Bytes?
  journal : Bytes?
}

///|
/// Read a whole stream whose size fits a MoonBit byte-array index.
pub fn[S : Source] read_all(source : S) -> Bytes raise SourceError {
  let total = source.size()
  if total > 0x7FFFFFFFUL {
    raise OutOfRange(total, 0)
  }
  let size = total.to_int()
  let buffer : Array[Byte] = Array::make(size, b'\x00')
  let mut offset = 0
  while offset < size {
    let remaining = size - offset
    let chunk = source.read(offset.to_uint64(), remaining)
    if chunk.length() == 0 {
      raise ShortRead(offset.to_uint64(), remaining, 0)
    }
    if chunk.length() > remaining {
      raise OutOfRange(offset.to_uint64(), chunk.length())
    }
    for i in 0..<chunk.length() {
      buffer[offset + i] = chunk[i]
    }
    offset += chunk.length()
  }
  Bytes::from_array(buffer)
}

///|
fn diagnostic_of(issue : @carve.CarveIssue) -> @report.Diagnostic {
  match issue {
    UnreadablePage(page, error) =>
      {
        category: "Format",
        page: Some(page),
        offset: None,
        message: "unreadable page: \{@debug.to_string(error)}",
      }
    IncompleteLiveMap(page) =>
      {
        category: "Format",
        page: Some(page),
        offset: None,
        message: "live cell map is incomplete; page complement not carved",
      }
    BadFreeBlocks(page, error) =>
      {
        category: "Format",
        page: Some(page),
        offset: None,
        message: "freeblock chain rejected: \{@debug.to_string(error)}",
      }
    UnknownSchema(table) =>
      {
        category: "Unsupported",
        page: None,
        offset: None,
        message: "table \{table} has no live row, so its column count is unknown",
      }
    RootPageNotTable(table, page) =>
      {
        category: "Format",
        page: Some(page),
        offset: None,
        message: "table \{table} root page \{page} is not a table b-tree page; its live view is unreadable, so no freed page is attributed to it",
      }
    ColumnMismatch(page, expected, got) =>
      {
        category: "Format",
        page: Some(page),
        offset: None,
        message: "decoded \{got} columns, table has \{expected}",
      }
    OutsideLiveExtents(page, start, len) =>
      {
        category: "Format",
        page: Some(page),
        offset: Some(start),
        message: "candidate at \{start}..\{start + len} overlaps a live cell",
      }
    AmbiguousSlot(page, block, count) =>
      {
        category: "Format",
        page: Some(page),
        offset: Some(block),
        message: "\{count} start offsets tile the freed slot; dropped as ambiguous",
      }
    WithoutRowid(table) =>
      {
        category: "Unsupported",
        page: None,
        offset: None,
        message: "table \{table} is WITHOUT ROWID; its cells are index records and are not carved",
      }
    IncompleteLiveView(table, issues) =>
      {
        category: "Format",
        page: None,
        offset: None,
        message: "incomplete live view for table \{table} (\{issues} table-walk issue(s)); carving skipped",
      }
    AmbiguousTable(page, by_shape, by_count) =>
      {
        category: "Unsupported",
        page: Some(page),
        offset: None,
        message: "freed page rows fit no single table (\{by_shape} by signature, \{by_count} by column count)",
      }
    OrphanPageSkipped(page) =>
      {
        category: "Unsupported",
        page: Some(page),
        offset: None,
        message: "orphan page holds no readable rowid-bearing cells",
      }
    FreedPageSkipped(page) =>
      {
        category: "Unsupported",
        page: Some(page),
        offset: None,
        message: "freed page holds no readable rowid-bearing cells",
      }
    LiveRowidRejected(page, table, rowid) =>
      {
        category: "Format",
        page: Some(page),
        offset: None,
        message: "rowid \{rowid} of table \{table} is still live; dropped",
      }
  }
}

///|
fn diagnostic_of_freelist(
  issue : @freelist.FreelistIssue,
) -> @report.Diagnostic {
  {
    category: "Format",
    page: None,
    offset: None,
    message: "freelist: \{@debug.to_string(issue)}",
  }
}

///|
/// Column names as the DDL declares them. Unquoted identifiers and quoted ones
/// both land here without their quotes, which is what a rebuild needs.
fn ddl_columns(sql : String) -> Array[String] {
  @carve.column_names(sql)
}

///|
fn table_infos(schema : Array[@carve.TableRef]) -> Array[@report.TableInfo] {
  let infos : Array[@report.TableInfo] = []
  for table in schema {
    infos.push({
      name: table.name,
      root: table.root,
      columns: ddl_columns(table.sql),
      without_rowid: table.without_rowid,
    })
  }
  infos.sort_by_key(info => info.name)
  infos
}

///|
/// A commit can shrink the checkpoint or extend it with actual page images.
/// A duplicate frame cannot stand in for a missing page.
fn view_page_count(
  base_pages : Int32,
  wal_commit_pages : Int32,
  overlays : Map[Int32, Bytes],
  page_size : Int32,
) -> Int32 {
  if wal_commit_pages == 0 {
    return base_pages
  }
  let mut pages = base_pages.min(wal_commit_pages)
  let lock_page = 0x40000000 / page_size + 1
  while pages < wal_commit_pages &&
        (pages + 1 == lock_page || overlays.contains(pages + 1)) {
    pages += 1
  }
  pages
}

///|
/// Apply page overlays to a base image: the result is the bytes a reader sees
/// once those versions are taken into account.
fn apply_overlay(
  base : Bytes,
  page_size : Int32,
  overlays : Map[Int32, Bytes],
  total_pages : Int32,
) -> Bytes raise AnalyzeError {
  // In WAL mode the main file can be shorter than the database: newer pages
  // live only in the WAL, and the last commit's size says how long the view is.
  let length = view_byte_length(total_pages, page_size)
  let out : Array[Byte] = Array::make(length, b'\x00')
  for i in 0..<base.length() {
    if i < length {
      out[i] = base[i]
    }
  }
  for id in overlays.keys() {
    if id < 1 || id > total_pages {
      continue
    }
    let offset = (id - 1) * page_size
    let image = overlays[id]
    for i in 0..<page_size {
      if i < image.length() {
        out[offset + i] = image[i]
      }
    }
  }
  Bytes::from_array(out)
}

///|
fn view_byte_length(
  pages : Int32,
  page_size : Int32,
) -> Int32 raise AnalyzeError {
  if pages > 0x7FFFFFFF / page_size {
    raise Unsupported("committed database exceeds the byte-array size limit")
  }
  pages * page_size
}

///|
/// Analyze in-memory bytes. The heavy lifting lives in the layer packages; this
/// function sequences them and projects the result into a report.
pub fn analyze_bytes(
  bytes : Bytes,
  options : AnalyzeOptions,
) -> @report.Report raise AnalyzeError {
  analyze_sources({ base: bytes, wal: None, journal: None, }, options)
}

///|
/// Analyze the database together with its sidecars. The current view is the base
/// image with committed WAL frames applied, or with rollback journal pre-images
/// restored. Replaced checkpoint images and earlier committed WAL images are
/// candidates for history carving.
pub fn analyze_sources(
  sources : Sources,
  options : AnalyzeOptions,
) -> @report.Report raise AnalyzeError {
  let base_database = @page.open_database(sources.base) catch {
    error => raise Format(error)
  }
  let page_size = base_database.header.page_size
  let mut base_pages = sources.base.length() / page_size
  let overlays : Map[Int32, Bytes] = Map([])
  let history : Array[@carve.HistoryImage] = []
  let extra : Array[@report.Diagnostic] = []
  let mut wal_frames = 0
  let mut wal_commit_pages = 0
  let mut wal_commits = 0
  let mut wal_dropped = 0
  let mut journal_records = 0
  let mut base_replaced = 0
  match sources.wal {
    Some(bytes) => {
      let wal = @wal.parse_wal(bytes, page_size)
      wal_frames = wal.frames.length()
      wal_dropped = wal.dropped
      for frame in wal.frames {
        if frame.commit_size != 0 {
          wal_commits += 1
          wal_commit_pages = frame.commit_size
          base_pages = base_pages.min(frame.commit_size)
        }
      }
      for diagnostic in wal.diagnostics {
        extra.push({
          category: "Format",
          page: None,
          offset: None,
          message: "\{diagnostic}",
        })
      }
      let current = @wal.current_pages(wal)
      for id in current.keys() {
        overlays.set(id, current[id])
      }
      for entry in @wal.history_pages(wal) {
        history.push({ page: entry.0, image: entry.1, source: "wal", })
      }
      // The base image of a page the WAL replaced is an older version too.
      for id in overlays.keys() {
        let page = base_database.page(id.to_int64()) catch { _ => continue }
        let base_image = page.bytes.to_owned()
        if base_image != overlays[id] {
          base_replaced += 1
          history.push({ page: id, image: base_image, source: "wal_base", })
        }
      }
    }
    None => ()
  }
  match sources.journal {
    Some(bytes) => {
      let journal = @journal.parse_journal(bytes, page_size)
      journal_records = journal.records.length()
      for diagnostic in journal.diagnostics {
        extra.push({
          category: "Format",
          page: None,
          offset: None,
          message: "\{diagnostic}",
        })
      }
      // A rollback journal that still has a valid header is hot: the engine
      // rolls it back the next time it opens the file, so its pre-images are the
      // current state, not an older version of it. Replaying them here is what
      // makes the report agree with what SQLite would show — treating them as
      // history would call every row the uncommitted DELETE removed "deleted",
      // and those rows are live. SQLite invalidates the header (zeroed magic)
      // before it unlinks a committed journal, so a valid header is the
      // discriminator; `journal_records` still reports what was replayed.
      let mut replayed = 0
      for record in journal.records {
        let current = base_database.page(record.page.to_int64()) catch {
          _ => continue
        }
        if current.bytes.to_owned() != record.image {
          overlays.set(record.page, record.image)
          base_replaced += 1
          replayed += 1
        }
      }
      if replayed > 0 {
        extra.push({
          category: "Format",
          page: None,
          offset: None,
          message: "journal replayed: \{replayed} page(s) restored to their pre-transaction state; the transaction it covered was never committed, so the rows it removed are live",
        })
      }
    }
    None => ()
  }
  let total_pages = view_page_count(
    base_pages, wal_commit_pages, overlays, page_size,
  )
  let view = apply_overlay(sources.base, page_size, overlays, total_pages)
  let database = @page.open_database(view) catch {
    error => raise Format(error)
  }
  let expected_pages = if wal_commit_pages > 0 {
    wal_commit_pages
  } else {
    database.declared_page_count
  }
  let allocation = database.allocation_map()
  let tables = @carve.tables_of(database)
  let schema = @btree.walk_table(database, 1L)
  let btree_pages = schema.btree_pages
  let overflow_pages = schema.overflow_pages
  for table in tables {
    let walk = @btree.walk_table(database, table.root)
    for page in walk.btree_pages {
      btree_pages.insert(page)
      allocation.mark(page, Referenced) catch {
        _ => ()
      }
    }
    for page in walk.overflow_pages {
      overflow_pages.insert(page)
      allocation.mark(page, Referenced) catch {
        _ => ()
      }
    }
  }
  let freelist = @freelist.walk_freelist(database)
  let mut orphan = 0
  for id in 1..<=database.page_count {
    // Page 1 is the schema b-tree root: always allocated, and walked as the
    // schema rather than as a table, so it is neither an orphan nor a free page.
    if id == 1 {
      continue
    }
    if btree_pages.contains(id) || overflow_pages.contains(id) {
      continue
    }
    let slot = allocation.allocation(id) catch { _ => continue }
    match slot {
      Referenced | Conflicting => continue
      Unreferenced | Free => {
        let mut is_free = false
        for entry in freelist.pages {
          if entry.page == id {
            is_free = true
            break
          }
        }
        if is_free || database.special_page_kind(id) is Some(_) {
          continue
        }
        orphan += 1
      }
    }
  }
  let carved = @carve.carve(database, history)
  let diagnostics : Array[@report.Diagnostic] = []
  if expected_pages > database.page_count {
    diagnostics.push({
      category: "Format",
      page: None,
      offset: None,
      message: "expected \{expected_pages} pages, the view holds \{database.page_count}: \{expected_pages - database.page_count} page(s) are missing and their records cannot be read",
    })
  }
  for diagnostic in extra {
    diagnostics.push(diagnostic)
  }
  for issue in carved.diagnostics {
    diagnostics.push(diagnostic_of(issue))
  }
  for issue in freelist.diagnostics {
    diagnostics.push(diagnostic_of_freelist(issue))
  }
  {
    generated_at: options.timestamp,
    input_name: options.input_name,
    input_size: sources.base.length(),
    input_sha256: @report.sha256_hex(sources.base),
    pages: {
      count: database.page_count,
      btree: btree_pages.length(),
      overflow: overflow_pages.length(),
      freelist_trunk: freelist.trunks,
      freelist_leaf: freelist.leaves,
      orphan,
    },
    diagnostics,
    recovered: carved.records,
    fragments: carved.fragments,
    carve: carved.stats,
    tables: table_infos(carved.schema),
    overlay: {
      wal_frames,
      wal_commits,
      wal_dropped,
      journal_records,
      base_images_replaced: base_replaced,
    },
  }
}

///|
pub fn[S : Source] analyze(
  source : S,
  options : AnalyzeOptions,
) -> @report.Report raise AnalyzeError {
  let bytes = read_all(source) catch { error => raise Source(error) }
  analyze_bytes(bytes, options)
}
