/// Corpus sweep: analyze every database under a directory, twice.
///
/// This is the directory half of the corpus gate, and it is deliberately narrow.
/// It has no answer key: the keys for the third-party corpus are XML and are read
/// by `tests/corpus/nemetz.py`, which also prints precision and recall. What is
/// left here is what needs no truth, and is worth asserting on any directory of
/// bytes — a corpus, a device image, a folder of case files:
///
/// - every file either yields a report or is refused with a typed category; an
///   analysis never aborts, and `Internal` is a failure, not a diagnostic;
/// - two runs over the same bytes render byte-identically (I2);
/// - the report's own accounting is reachable (pages, records, fragments,
///   diagnostics), so a file that silently produces nothing is visible.
///
/// A refusal is not a failure here: a deliberately malformed file is supposed to
/// be refused. The caller decides what its own corpus requires.

///|
priv struct CorpusTotals {
  mut files : Int32
  mut reports : Int32
  mut refused : Int32
  mut unreadable : Int32
  mut nondeterministic : Int32
  mut pages : Int32
  mut records : Int32
  mut fragments : Int32
  mut diagnostics : Int32
}

///|
fn CorpusTotals::new() -> CorpusTotals {
  {
    files: 0,
    reports: 0,
    refused: 0,
    unreadable: 0,
    nondeterministic: 0,
    pages: 0,
    records: 0,
    fragments: 0,
    diagnostics: 0,
  }
}

///|
async fn is_directory(path : String) -> Bool {
  let _ = @fs.readdir(path, sort=true) catch { _ => return false }
  true
}

///|
/// Every database under `directory` — `.db` and the `.sqlite` spelling the NIST
/// CFReDS reference set uses — depth first, sorted at the end so two runs and
/// two machines agree on the order.
async fn collect_databases(directory : String) -> Array[String] {
  let found : Array[String] = []
  let pending : Array[String] = [directory]
  while pending.length() > 0 {
    let dir = match pending.pop() {
      Some(dir) => dir
      None => break
    }
    let entries = @fs.readdir(dir, sort=true) catch { _ => continue }
    for name in entries {
      let path = "\{dir}/\{name}"
      if name.has_suffix(".db") || name.has_suffix(".sqlite") {
        found.push(path)
      } else if is_directory(path) {
        pending.push(path)
      }
    }
  }
  found.sort()
  found
}

///|
async fn read_sidecar(path : String) -> Bytes? {
  if !@fs.exists(path) {
    return None
  }
  let bytes = @fs.read_binary(path) catch { _ => return None }
  Some(bytes)
}

///|
priv enum CorpusRun {
  Report(@report.Report)
  /// The reader refused the file with a category and a reason.
  Refused(String)
  /// The file could not be read at all.
  Unreadable(String)
}

///|
async fn analyze_corpus_file(path : String) -> CorpusRun {
  let bytes = @fs.read_binary(path) catch {
    error => return Unreadable(@debug.to_string(error))
  }
  let wal = read_sidecar("\{path}-wal")
  let journal = read_sidecar("\{path}-journal")
  let options = @core.AnalyzeOptions::new(path)
  options.no_timestamp = true
  options.timestamp = "1970-01-01T00:00:00Z"
  let outcome : Result[@report.Report, @core.AnalyzeError] = Ok(
    @core.analyze_sources({ base: bytes, wal, journal, }, options),
  ) catch {
    error => Err(error)
  }
  match outcome {
    Ok(report) => Report(report)
    Err(@core.Format(detail)) => Refused("format: \{@debug.to_string(detail)}")
    Err(@core.Unsupported(detail)) => Refused("unsupported: \{detail}")
    Err(@core.Source(detail)) => Unreadable(@debug.to_string(detail))
  }
}

///|
/// Why a second run is not the same bytes. Kept as a sentence so the table can
/// say what broke instead of only that something did.
fn differ(before : String, after : String) -> String {
  let shorter = before.length().min(after.length())
  let mut index = 0
  while index < shorter && before[index] == after[index] {
    index += 1
  }
  if index >= shorter {
    "differs at length \{before.length()} vs \{after.length()}"
  } else {
    "differs at byte \{index}"
  }
}

///|
pub async fn corpus_directory(directory : String) -> Int32 {
  let databases = collect_databases(directory)
  if databases.length() == 0 {
    log_error("", "Input", "no database files under \{directory}", None, None)
    return 1
  }
  let totals = CorpusTotals::new()
  println("db\tpages\trecords\tfragments\tdiagnostics\tstatus")
  for path in databases {
    totals.files += 1
    let name = path
    let first = analyze_corpus_file(path)
    let second = analyze_corpus_file(path)
    let status = match (first, second) {
      (Report(report), Report(again)) => {
        let one = @report.render(report, true)
        let other = @report.render(again, true)
        if one != other {
          totals.nondeterministic += 1
          "nondeterministic: \{differ(one, other)}"
        } else {
          totals.reports += 1
          totals.pages += report.pages.count
          totals.records += report.recovered.length()
          totals.fragments += report.fragments.length()
          totals.diagnostics += report.diagnostics.length()
          "report"
        }
      }
      (Refused(reason), _) | (_, Refused(reason)) => {
        totals.refused += 1
        reason
      }
      (Unreadable(reason), _) | (_, Unreadable(reason)) => {
        totals.unreadable += 1
        "unreadable: \{reason}"
      }
    }
    let (pages, records, fragments, diagnostics) = match first {
      Report(report) =>
        (
          report.pages.count,
          report.recovered.length(),
          report.fragments.length(),
          report.diagnostics.length(),
        )
      _ => (0, 0, 0, 0)
    }
    println(
      "\{name}\t\{pages}\t\{records}\t\{fragments}\t\{diagnostics}\t\{status}",
    )
  }
  println(
    "databases = \{totals.files}, reports = \{totals.reports}, refused = \{totals.refused}, unreadable = \{totals.unreadable}, nondeterministic = \{totals.nondeterministic}, pages = \{totals.pages}, records = \{totals.records}, fragments = \{totals.fragments}, diagnostics = \{totals.diagnostics}",
  )
  if totals.nondeterministic != 0 || totals.unreadable != 0 {
    return 1
  }
  0
}
