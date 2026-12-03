/// The native entry point: read a file, ask the core for a report, write JSON.
/// Exit codes follow `docs/architecture.md` §6.

///|
fn usage() -> Unit {
  println(
    "usage: moon run cmd/mooncarve -- report <file.db> [-o out] [--no-timestamp] [--html|--csv] [--rebuild out.db]",
  )
}

///|
fn fail(code : Int32, message : String) -> Unit {
  println(message)
  @env.exit(code)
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
        println("unknown option \{flag}")
        usage()
        @env.exit(1)
      }
    }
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
            println("mooncarve: \{note}")
          }
          match outcome.image {
            Some(image) =>
              @fs.write_binary(target, image) catch {
                error =>
                  fail(
                    2,
                    "mooncarve: cannot write \{target}: \{@debug.to_string(error)}",
                  )
              }
            None => {
              fail(2, "mooncarve: nothing to rebuild")
              return
            }
          }
          println(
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
          @fs.write_text(file, text + "\n") catch {
            error =>
              fail(
                2,
                "mooncarve: cannot write \{file}: \{@debug.to_string(error)}",
              )
          }
        None => println(text)
      }
      @env.exit(0)
    }
    Err(error) => {
      let code = match error {
        @core.Format(detail) => {
          println(
            "mooncarve: not a usable SQLite image: \{@debug.to_string(detail)}",
          )
          2
        }
        @core.Unsupported(detail) => {
          println("mooncarve: unsupported: \{detail}")
          3
        }
        @core.Source(detail) => {
          println("mooncarve: read failed: \{@debug.to_string(detail)}")
          2
        }
      }
      @env.exit(code)
    }
  }
}
