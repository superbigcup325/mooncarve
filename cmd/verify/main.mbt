///|
/// Small decimal parser: the CLI takes one optional count and nothing else.
fn parse_count(text : String) -> Int32 {
  let mut value = 0
  for c in text {
    if c < '0' || c > '9' {
      return 8
    }
    value = value * 10 + (c.to_int() - '0'.to_int())
    if value > 64 {
      return 64
    }
  }
  if value == 0 {
    8
  } else {
    value
  }
}

///|
async fn main {
  let args = @env.args()
  match args[:] {
    [_, "decode", directory] => {
      let status = verify_directory(directory) catch {
        error => {
          log_error("", "Input", @debug.to_string(error), None, None)
          1
        }
      }
      if status != 0 {
        @env.exit(status)
      }
    }
    [_, "freelist", directory] => {
      let status = freelist_directory(directory) catch {
        error => {
          log_error("", "Input", @debug.to_string(error), None, None)
          1
        }
      }
      if status != 0 {
        @env.exit(status)
      }
    }
    [_, "wal", directory] => {
      let status = wal_directory(directory) catch {
        error => {
          log_error("", "Input", @debug.to_string(error), None, None)
          1
        }
      }
      if status != 0 {
        @env.exit(status)
      }
    }
    [_, "journal", directory] => {
      let status = journal_directory(directory) catch {
        error => {
          log_error("", "Input", @debug.to_string(error), None, None)
          1
        }
      }
      if status != 0 {
        @env.exit(status)
      }
    }
    [_, "fuzz", directory, kinds] => {
      let parsed = parse_count(kinds)
      let status = fuzz_directory(directory, parsed) catch {
        error => {
          log_error("", "Input", @debug.to_string(error), None, None)
          1
        }
      }
      if status != 0 {
        @env.exit(status)
      }
    }
    [_, "fuzz", directory] => {
      let status = fuzz_directory(directory, 8) catch {
        error => {
          log_error("", "Input", @debug.to_string(error), None, None)
          1
        }
      }
      if status != 0 {
        @env.exit(status)
      }
    }
    [_, "corpus", directory] => {
      let status = corpus_directory(directory) catch {
        error => {
          log_error("", "Input", @debug.to_string(error), None, None)
          1
        }
      }
      if status != 0 {
        @env.exit(status)
      }
    }
    [_, "carve", directory] => {
      let status = carve_directory(directory) catch {
        error => {
          log_error("", "Input", @debug.to_string(error), None, None)
          1
        }
      }
      if status != 0 {
        @env.exit(status)
      }
    }
    _ => {
      println("usage: moon run cmd/verify -- decode <dir>")
      println("       moon run cmd/verify -- freelist <dir>")
      println("       moon run cmd/verify -- carve  <fixture-dir>")
      println(
        "       moon run cmd/verify -- corpus <dir>     (every .db, twice)",
      )
      println("       moon run cmd/verify -- wal    <dir>   (reads *.db-wal)")
      println(
        "       moon run cmd/verify -- journal <dir>  (reads *.db-journal)",
      )
      @env.exit(1)
    }
  }
}

///|
async fn verify_directory(directory : String) -> Int32 {
  // Accept both the generator's root and an individual fixture directory.
  let dir = if @fs.exists("\{directory}/ok") {
    "\{directory}/ok"
  } else {
    directory
  }
  let entries = @fs.readdir(dir, sort=true)
  let totals = Summary::new()
  let mut count = 0
  let mut status = 0
  println("db\ttables\trows\tfields\tmismatches\tfirst_diff")
  for name in entries {
    guard name.strip_suffix(".db") is Some(stem) else { continue }
    count += 1
    let summary = Summary::new()
    verify_one(dir, name, stem, summary) catch {
      error => {
        let detail = @debug.to_string(error)
        summary.diff(detail)
        log_error(name, "Input", detail, None, None)
      }
    }
    let first_diff = match summary.first_diff {
      Some(detail) => Json::string(detail).stringify()
      None => "-"
    }
    println(
      "\{name}\t\{summary.tables}\t\{summary.rows}\t\{summary.fields}\t\{summary.mismatches}\t\{first_diff}",
    )
    totals.add(summary)
    status = status.max(
      if summary.status != 0 {
        summary.status
      } else if summary.mismatches != 0 {
        1
      } else {
        0
      },
    )
  }
  if count == 0 {
    log_error("", "Input", "no database fixtures in \{dir}", None, None)
    return 1
  }
  println(
    "databases = \{count}, tables = \{totals.tables}, rows = \{totals.rows}, fields = \{totals.fields}, mismatches = \{totals.mismatches}",
  )
  println(
    "pages: btree = \{totals.btree_pages}, overflow = \{totals.overflow_pages}, referenced = \{totals.referenced_pages}, freelist (header) = \{totals.freelist_pages}, outside walked trees = \{totals.other_pages}",
  )
  println(
    "overflow records: assembled = \{totals.overflow_records}, failed = \{totals.overflow_failures}",
  )
  status
}

///|
async fn log_error(
  name : String,
  category : String,
  detail : String,
  page : Int64?,
  offset : Int32?,
) -> Unit {
  let event : Json = {
    "db": name,
    "category": category,
    "page": page,
    "offset": offset,
    "error": detail,
  }
  @stdio.stderr.write(@utf8.encode(event.stringify() + "\n")) catch {
    error => println("could not write diagnostic: \{@debug.to_string(error)}")
  }
}

///|
async fn verify_one(
  dir : String,
  name : String,
  stem : StringView,
  summary : Summary,
) -> Unit {
  let image = @fs.read_binary("\{dir}/\{name}")
  let database = @page.open_database(image) catch {
    error => {
      let detail = @debug.to_string(error)
      summary.diff(detail)
      summary.status = 2
      log_error(name, "Format", detail, None, None)
      return
    }
  }
  let schema = @btree.walk_table(database, 1L)
  let allocation = database.allocation_map()
  let btree_pages : Set[Int32] = Set([])
  let overflow_pages : Set[Int32] = Set([])
  observe_walk(name, schema, summary, allocation, btree_pages, overflow_pages)
  let expected : ExpectedDatabase = @json.from_json(
    @json.parse(
      @fs.read_text("\{dir}/../expect/\{stem}.json"),
      reject_duplicate_keys=true,
    ),
  )
  compare_header(database, expected, summary)
  let tables = Set([])
  for row in schema.rows {
    match row.record.values {
      [Text("table"), Text(table), Text(owner), Integer(root), Text(sql)] if table ==
        owner => {
        if tables.contains(table) {
          summary.diff("duplicate table in sqlite_schema: \{table}")
          continue
        }
        tables.insert(table)
        summary.tables += 1
        let rows = @btree.walk_table(database, root)
        observe_walk(
          name, rows, summary, allocation, btree_pages, overflow_pages,
        )
        summary.rows += rows.rows.length()
        for live_row in rows.rows {
          summary.fields += live_row.record.values.length()
        }
        match expected.tables.get(table) {
          Some(expectation) =>
            compare_table(table, root, sql, rows.rows, expectation, summary)
          None => summary.diff("unexpected table \{table}")
        }
      }
      [Text("index" | "trigger" | "view"), _, _, _, _] => ()
      _ => {
        let detail = "malformed sqlite_schema row \{row.rowid}"
        summary.diff(detail)
        summary.status = 2
        log_error(
          name,
          "Format",
          detail,
          Some(row.cell.page.to_int64()),
          Some(row.cell.offset),
        )
      }
    }
  }
  let expected_names = expected.tables.keys().collect()
  expected_names.sort()
  for table in expected_names {
    if !tables.contains(table) {
      summary.diff("missing table \{table}")
    }
  }
  summary.btree_pages = btree_pages.length()
  summary.overflow_pages = overflow_pages.length()
  summary.freelist_pages = database.header.freelist_count.to_int64()
  for id in 1..<=database.page_count {
    match allocation.allocation(id) {
      Referenced | Conflicting => summary.referenced_pages += 1
      Unreferenced | Free => summary.other_pages += 1
    }
  }
}

///|
async fn observe_walk(
  db : String,
  walk : @btree.TableWalk,
  summary : Summary,
  allocation : @page.PageMap,
  btree_pages : Set[Int32],
  overflow_pages : Set[Int32],
) -> Unit {
  for page in walk.btree_pages {
    allocation.mark(page, Referenced)
    btree_pages.insert(page)
  }
  for page in walk.overflow_pages {
    allocation.mark(page, Referenced)
    overflow_pages.insert(page)
  }
  summary.overflow_records += walk.overflow_records
  summary.overflow_failures += walk.overflow_failures
  for diagnostic in walk.diagnostics {
    let detail = @debug.to_string(diagnostic.issue)
    summary.diff("page \{diagnostic.page}: \{detail}")
    let status = match diagnostic.issue {
      @btree.UnexpectedPageKind(InteriorIndex | LeafIndex) => 3
      @btree.InvalidPage(@page.NotBtreePage(Unknown(_))) => 3
      _ => 2
    }
    summary.status = summary.status.max(status)
    log_error(
      db,
      if status == 3 {
        "Unsupported"
      } else {
        "Format"
      },
      detail,
      Some(diagnostic.page),
      diagnostic.offset,
    )
  }
}
