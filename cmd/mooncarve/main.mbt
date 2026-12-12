/// The native entry point: read a file, ask the core for a report, write JSON.
/// Exit codes follow `docs/architecture.md` §6.

///|
/// Write `bytes` to `path` through a sibling temporary and a rename. A run that
/// fails part-way (a full disk, a file-size limit) then leaves the previous file
/// untouched and no half-written one behind: a report is not worth destroying the
/// one it replaces.
async fn write_atomically(path : String, bytes : Bytes) -> String? {
  let temporary = "\{path}.partial"
  let file = @fs.create(temporary, allow_existing=false, sync=Data) catch {
    error => return Some(@debug.to_string(error))
  }
  file.write(bytes) catch {
    error => {
      file.close()
      @fs.remove(temporary) catch {
        _ => ()
      }
      return Some(@debug.to_string(error))
    }
  }
  file.close()
  @fs.rename(temporary, path) catch {
    error => {
      @fs.remove(temporary) catch {
        _ => ()
      }
      return Some(@debug.to_string(error))
    }
  }
  None
}

///|
/// Fold `.` and `..` segments lexically, so two spellings of one path compare
/// equal. This does not resolve symlinks or hard links: it catches the typo class
/// (`-o evidence.db` on `evidence.db`), not every way to name the same inode.
fn normalize_path(path : String) -> String {
  let absolute = path.has_prefix("/")
  let segments : Array[String] = []
  let mut current = StringBuilder()
  let mut has_current = false
  for c in path {
    if c == '/' {
      if has_current {
        push_segment(segments, current.to_string(), absolute)
        current = StringBuilder()
        has_current = false
      }
    } else {
      current.write_char(c)
      has_current = true
    }
  }
  if has_current {
    push_segment(segments, current.to_string(), absolute)
  }
  let out = StringBuilder()
  if absolute {
    out.write_char('/')
  }
  let mut i = 0
  while i < segments.length() {
    if i > 0 {
      out.write_char('/')
    }
    out.write_string(segments[i])
    i += 1
  }
  out.to_string()
}

///|
fn push_segment(
  segments : Array[String],
  text : String,
  absolute : Bool,
) -> Unit {
  if text == ".." {
    if segments.length() > 0 && segments[segments.length() - 1] != ".." {
      ignore(segments.pop())
    } else if !absolute {
      segments.push("..")
    }
  } else if text != "" && text != "." {
    segments.push(text)
  }
}

///|
/// Whether two paths name the same file as far as spelling can tell.
fn same_path(a : String, b : String) -> Bool {
  normalize_path(a) == normalize_path(b)
}

///|
async fn input_collision(path : String, target : String) -> Bool {
  let inputs = [path, "\{path}-wal", "\{path}-journal", "\{path}-shm"]
  for input in inputs {
    if same_path(target, input) {
      return true
    }
  }
  if @fs.exists(target) {
    let resolved = @fs.realpath(target)
    for input in inputs {
      if @fs.exists(input) && @fs.realpath(input) == resolved {
        return true
      }
    }
  }
  false
}

///|
async fn usage() -> Unit {
  status(
    "usage: moon run cmd/mooncarve -- report <file.db> [-o out] [--no-timestamp] [--html|--csv] [--rebuild out.db]",
  )
}

///|
async fn fail(code : Int32, message : String) -> Unit {
  status(message)
  @env.exit(code)
}

///|
/// Status, diagnostics and usage go to stderr, so a report written to stdout
/// stays pipeable and a redirected stdout never mixes the two.
async fn status(message : String) -> Unit {
  @stdio.stderr.write(@utf8.encode("\{message}\n")) catch {
    _ => ()
  }
}

///|
async fn main {
  let args = @env.args()
  if args.length() < 3 || args[1] != "report" {
    usage()
    @env.exit(1)
  }
  let path = args[2]
  let mut output : String? = None
  let mut no_timestamp = false
  let mut html = false
  let mut csv = false
  let mut rebuild_path : String? = None
  let mut index = 3
  while index < args.length() {
    match args[index] {
      "--no-timestamp" => {
        no_timestamp = true
        index += 1
      }
      "--html" => {
        html = true
        index += 1
      }
      "--csv" => {
        csv = true
        index += 1
      }
      "--rebuild" => {
        if index + 1 >= args.length() {
          usage()
          @env.exit(1)
        }
        rebuild_path = Some(args[index + 1])
        index += 2
      }
      "-o" => {
        if index + 1 >= args.length() {
          usage()
          @env.exit(1)
        }
        output = Some(args[index + 1])
        index += 2
      }
      flag => {
        status("unknown option \{flag}")
        usage()
        @env.exit(1)
      }
    }
  }
  // Two output formats and one destination: a silently ignored flag produces a
  // file in a format the caller did not ask for.
  if html && csv {
    status("mooncarve: --html and --csv are exclusive")
    @env.exit(1)
  }
  if rebuild_path is Some(_) && (output is Some(_) || html || csv) {
    status(
      "mooncarve: --rebuild writes a database, so it cannot be combined with -o, --html or --csv",
    )
    @env.exit(1)
  }
  // The input image is the evidence. Writing a report over it destroys the only
  // copy of what is being examined, and a success message makes it look fine.
  let mut target_index = 0
  let targets : Array[String?] = [output, rebuild_path]
  while target_index < targets.length() {
    match targets[target_index] {
      Some(target) => {
        let collision = input_collision(path, target) catch {
          error => {
            fail(
              2,
              "mooncarve: cannot check output \{target}: \{@debug.to_string(error)}",
            )
            return
          }
        }
        if collision {
          status(
            "mooncarve: refusing to write over the input image or a sidecar: \{target}",
          )
          @env.exit(1)
        }
      }
      None => ()
    }
    target_index += 1
  }
  let bytes = @fs.read_binary(path) catch {
    error => {
      fail(2, "mooncarve: cannot read \{path}: \{@debug.to_string(error)}")
      return
    }
  }
  // Sidecars live next to the database; a recovery tool that ignored them would
  // report the state of the last checkpoint and call it current.
  let wal : Bytes? = if @fs.exists("\{path}-wal") {
    Some(
      @fs.read_binary("\{path}-wal") catch {
        error => {
          fail(
            2,
            "mooncarve: cannot read \{path}-wal: \{@debug.to_string(error)}",
          )
          return
        }
      },
    )
  } else {
    None
  }
  let journal : Bytes? = if @fs.exists("\{path}-journal") {
    Some(
      @fs.read_binary("\{path}-journal") catch {
        error => {
          fail(
            2,
            "mooncarve: cannot read \{path}-journal: \{@debug.to_string(error)}",
          )
          return
        }
      },
    )
  } else {
    None
  }
  let options = @core.AnalyzeOptions::new(path)
  options.no_timestamp = no_timestamp
  options.timestamp = @report.rfc3339_from_millis(@env.now())
  let outcome : Result[@report.Report, @core.AnalyzeError] = Ok(
    @core.analyze_sources({ base: bytes, wal, journal, }, options),
  ) catch {
    error => Err(error)
  }
  match outcome {
    Ok(report) => {
      match rebuild_path {
        Some(target) => {
          let names : Map[String, Array[String]] = Map([])
          for table in report.tables {
            names.set(table.name, table.columns)
          }
          let outcome = @export.rebuild(report.recovered, names)
          for note in outcome.notes {
            status("mooncarve: \{note}")
          }
          match outcome.image {
            Some(image) =>
              match write_atomically(target, image) {
                Some(detail) =>
                  fail(2, "mooncarve: cannot write \{target}: \{detail}")
                None => ()
              }
            None => {
              fail(2, "mooncarve: nothing to rebuild")
              return
            }
          }
          status(
            "rebuilt \{outcome.stats.rows} rows in \{outcome.stats.tables} table(s) into \{target}: \{outcome.stats.pages} pages, \{outcome.stats.overflow_pages} overflow, \{outcome.stats.assigned_rowids} rowid(s) assigned, \{outcome.stats.collapsed_rows} duplicate rowid(s) collapsed",
          )
          @env.exit(0)
        }
        None => ()
      }
      let text = if csv {
        @export.to_csv(report.recovered, report.fragments)
      } else if html {
        @report.render_html(report, no_timestamp)
      } else {
        @report.render(report, no_timestamp)
      }
      match output {
        Some(file) =>
          match write_atomically(file, @utf8.encode(text + "\n")) {
            Some(detail) =>
              fail(2, "mooncarve: cannot write \{file}: \{detail}")
            None => ()
          }
        None => println(text)
      }
      @env.exit(0)
    }
    Err(error) => {
      let code = match error {
        @core.Format(detail) => {
          status(
            "mooncarve: not a usable SQLite image: \{@debug.to_string(detail)}",
          )
          2
        }
        @core.Unsupported(detail) => {
          status("mooncarve: unsupported: \{detail}")
          3
        }
        @core.Source(detail) => {
          status("mooncarve: read failed: \{@debug.to_string(detail)}")
          2
        }
      }
      @env.exit(code)
    }
  }
}
