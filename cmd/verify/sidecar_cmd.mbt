// Sidecar accounting: parse `-wal` and `-journal` files and report what the
// parsers could validate.

///|
async fn page_size_of_image(name : String, image : Bytes) -> Int32? {
  let database = @page.open_database(image) catch {
    error => {
      log_error(name, "Format", @debug.to_string(error), None, None)
      return None
    }
  }
  Some(database.header.page_size)
}

///|
pub async fn wal_directory(directory : String) -> Int32 {
  let entries = @fs.readdir(directory, sort=true)
  let mut checked = 0
  let mut bad = 0
  println("db\tpage_size\tversion\tframes\tcommits\tdropped\tpages\tchecksum")
  for name in entries {
    guard name.strip_suffix(".db") is Some(stem) else { continue }
    let wal_path = "\{directory}/\{stem}.db-wal"
    if !@fs.exists(wal_path) {
      continue
    }
    let image = @fs.read_binary("\{directory}/\{name}") catch {
      error => {
        log_error(name, "Input", @debug.to_string(error), None, None)
        bad += 1
        continue
      }
    }
    let page_size = match page_size_of_image(name, image) {
      Some(size) => size
      None => {
        bad += 1
        continue
      }
    }
    let wal_bytes = @fs.read_binary(wal_path) catch {
      error => {
        log_error(name, "Input", @debug.to_string(error), None, None)
        bad += 1
        continue
      }
    }
    let wal = @wal.parse_wal(wal_bytes, page_size)
    checked += 1
    let commits = wal.frames
      .map(frame => frame.commit_size)
      .filter(size => size != 0)
      .length()
    let pages : Set[Int32] = Set([])
    for frame in wal.frames {
      pages.insert(frame.page)
    }
    let verdict = if wal.header is Some(_) && wal.diagnostics.is_empty() {
      "ok"
    } else {
      bad += 1
      "issue"
    }
    let version = match wal.header {
      Some(header) => header.version
      None => 0
    }
    println(
      "\{name}\t\{page_size}\t\{version}\t\{wal.frames.length()}\t\{commits}\t\{wal.dropped}\t\{pages.length()}\t\{verdict}",
    )
    for diagnostic in wal.diagnostics {
      log_error(name, "Format", diagnostic, None, None)
    }
  }
  if checked == 0 {
    log_error(
      "",
      "Input",
      "no database with a -wal sidecar in \{directory}",
      None,
      None,
    )
    return 1
  }
  println("databases = \{checked}, issues = \{bad}")
  if bad != 0 {
    1
  } else {
    0
  }
}

///|
pub async fn journal_directory(directory : String) -> Int32 {
  let entries = @fs.readdir(directory, sort=true)
  let mut checked = 0
  let mut bad = 0
  println("db\tpage_size\trecords\tdeclared\tnonce\tsector\tverdict")
  for name in entries {
    guard name.strip_suffix(".db") is Some(stem) else { continue }
    let journal_path = "\{directory}/\{stem}.db-journal"
    if !@fs.exists(journal_path) {
      continue
    }
    let image = @fs.read_binary("\{directory}/\{name}") catch {
      error => {
        log_error(name, "Input", @debug.to_string(error), None, None)
        bad += 1
        continue
      }
    }
    let page_size = match page_size_of_image(name, image) {
      Some(size) => size
      None => {
        bad += 1
        continue
      }
    }
    let bytes = @fs.read_binary(journal_path) catch {
      error => {
        log_error(name, "Input", @debug.to_string(error), None, None)
        bad += 1
        continue
      }
    }
    let journal = @journal.parse_journal(bytes, page_size)
    checked += 1
    let header = journal.header
    let verdict = if header is Some(_) && journal.diagnostics.is_empty() {
      "ok"
    } else {
      bad += 1
      "issue"
    }
    println(
      "\{name}\t\{page_size}\t\{journal.records.length()}\t\{header.map(h => h.declared_records).unwrap_or(0)}\t\{header.map(h => h.nonce.to_string()).unwrap_or("-")}\t\{header.map(h => h.sector_size).unwrap_or(0)}\t\{verdict}",
    )
    for diagnostic in journal.diagnostics {
      log_error(name, "Format", diagnostic, None, None)
    }
  }
  if checked == 0 {
    log_error(
      "",
      "Input",
      "no database with a -journal sidecar in \{directory}",
      None,
      None,
    )
    return 1
  }
  println("databases = \{checked}, issues = \{bad}")
  if bad != 0 {
    1
  } else {
    0
  }
}
