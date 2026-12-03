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
  mut include_fragments : Bool
}

///|
pub fn AnalyzeOptions::new(input_name : String) -> AnalyzeOptions {
  {
    input_name,
    no_timestamp: false,
    timestamp: "1970-01-01T00:00:00Z",
    include_fragments: false,
  }
}

///|
/// Read a whole stream. Bounded on purpose: a 4 GiB ceiling keeps the offset to
/// `Int` conversion honest and matches the browser entry's capacity story.
pub fn[S : Source] read_all(source : S) -> Bytes raise SourceError {
  let total = source.size()
  if total > 4294967296UL {
    raise OutOfRange(total, 0)
  }
  let size = total.to_int()
  let buffer : Array[Byte] = Array::make(size, b'\x00')
  let mut offset = 0
  while offset < size {
    let chunk = source.read(offset.to_uint64(), size - offset)
    if chunk.length() == 0 {
      raise ShortRead(offset.to_uint64(), size, 0)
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
    AmbiguousTable(page, candidates) =>
      {
        category: "Unsupported",
        page: Some(page),
        offset: None,
        message: "freed page rows fit no single table (\{candidates} candidates)",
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
/// Analyze in-memory bytes. The heavy lifting lives in the layer packages; this
/// function only sequences them and projects the result into a report.
pub fn analyze_bytes(
  bytes : Bytes,
  options : AnalyzeOptions,
) -> @report.Report raise AnalyzeError {
  let database = @page.open_database(bytes) catch {
    error => raise Format(error)
  }
  let allocation = database.allocation_map()
  let tables = @carve.tables_of(database)
  let btree_pages : Set[Int32] = Set([])
  let overflow_pages : Set[Int32] = Set([])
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
  let carved = @carve.carve(database)
  let diagnostics = []
  for issue in carved.diagnostics {
    diagnostics.push(diagnostic_of(issue))
  }
  for issue in freelist.diagnostics {
    diagnostics.push(diagnostic_of_freelist(issue))
  }
  {
    generated_at: options.timestamp,
    input_name: options.input_name,
    input_size: bytes.length(),
    input_sha256: @report.sha256_hex(bytes),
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
    fragments: [],
    carve: carved.stats,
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
