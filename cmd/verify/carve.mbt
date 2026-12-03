// Carve metrics: compare recovered records against the generator's ground truth.

///|
#derive(@json.FromJson)
priv struct TruthRow {
  fields : Array[Array[String]]
}

///|
#derive(@json.FromJson)
priv struct Truth {
  scenario : String
  table : String
  deleted_rows : Array[TruthRow]
  live_rows : Array[TruthRow]
}

///|
priv struct Metrics {
  mut deleted : Int32
  mut recovered : Int32
  mut matched : Int32
  mut spurious : Int32
  mut missed : Int32
  mut live_reread : Int32
}

///|
fn Metrics::new() -> Metrics {
  {
    deleted: 0,
    recovered: 0,
    matched: 0,
    spurious: 0,
    missed: 0,
    live_reread: 0,
  }
}

///|
fn row_key(fields : Array[Array[String]]) -> String {
  let key = StringBuilder()
  for field in fields {
    for part in field {
      key.write_string(part)
      key.write_string("\u{2}")
    }
    key.write_string("\u{1}")
  }
  key.to_string()
}

///|
fn count_rows(rows : Array[TruthRow], counts : Map[String, Int32]) -> Unit {
  for row in rows {
    let key = row_key(row.fields)
    let current = match counts.get(key) {
      Some(n) => n
      None => 0
    }
    counts.set(key, current + 1)
  }
}

///|
fn metric_of(truth : Truth, records : Array[@carve.CarvedRecord]) -> Metrics {
  let metrics = Metrics::new()
  let deleted : Map[String, Int32] = Map([])
  let live : Map[String, Int32] = Map([])
  count_rows(truth.deleted_rows, deleted)
  count_rows(truth.live_rows, live)
  metrics.deleted = truth.deleted_rows.length()
  for record in records {
    if record.table != truth.table {
      continue
    }
    let key = row_key(record.columns.map(encode_field))
    metrics.recovered += 1
    match deleted.get(key) {
      Some(remaining) if remaining > 0 => {
        metrics.matched += 1
        deleted.set(key, remaining - 1)
      }
      _ => metrics.spurious += 1
    }
    match live.get(key) {
      Some(_) => metrics.live_reread += 1
      None => ()
    }
  }
  metrics.missed = truth.deleted_rows.length() - metrics.matched
  metrics
}

///|
pub async fn carve_directory(directory : String) -> Int32 {
  let entries = @fs.readdir(directory, sort=true)
  let totals : Map[String, Metrics] = Map([])
  let mut databases = 0
  let mut live_reread = 0
  let mut failed = false
  println("db\tscenario\tdeleted\trecovered\ttp\tfp\tfn\tlive_reread")
  for name in entries {
    guard name.strip_suffix(".db") is Some(stem) else { continue }
    let truth_text = @fs.read_text("\{directory}/\{stem}.json") catch {
      error => {
        println("\{name}\t-\t-\t-\t-\t-\t-\t-")
        log_error(
          name,
          "Input",
          "missing ground truth: \{@debug.to_string(error)}",
          None,
          None,
        )
        failed = true
        continue
      }
    }
    let truth : Truth = @json.from_json(
      @json.parse(truth_text, reject_duplicate_keys=true),
    ) catch {
      error => {
        log_error(
          name,
          "Input",
          "bad ground truth: \{@debug.to_string(error)}",
          None,
          None,
        )
        failed = true
        continue
      }
    }
    let image = @fs.read_binary("\{directory}/\{name}") catch {
      error => {
        log_error(
          name,
          "Input",
          "unreadable image: \{@debug.to_string(error)}",
          None,
          None,
        )
        failed = true
        continue
      }
    }
    databases += 1
    let wal = sidecar("\{directory}/\{name}-wal")
    let journal = sidecar("\{directory}/\{name}-journal")
    let records = analyze_records(name, image, wal, journal) catch {
      error => {
        log_error(name, category_of(error), detail_of(error), None, None)
        failed = true
        continue
      }
    }
    let metrics = metric_of(truth, records)
    live_reread += metrics.live_reread
    let bucket = match totals.get(truth.scenario) {
      Some(existing) => existing
      None => {
        let fresh = Metrics::new()
        totals.set(truth.scenario, fresh)
        fresh
      }
    }
    bucket.deleted += metrics.deleted
    bucket.recovered += metrics.recovered
    bucket.matched += metrics.matched
    bucket.spurious += metrics.spurious
    bucket.missed += metrics.missed
    bucket.live_reread += metrics.live_reread
    println(
      "\{name}\t\{truth.scenario}\t\{metrics.deleted}\t\{metrics.recovered}\t\{metrics.matched}\t\{metrics.spurious}\t\{metrics.missed}\t\{metrics.live_reread}",
    )
  }
  if databases == 0 {
    log_error("", "Input", "no deleted fixtures in \{directory}", None, None)
    return 1
  }
  println("")
  println(
    "scenario\tdeleted\trecovered\ttp\tfp\tfn\tprecision\trecall\tlive_reread",
  )
  let scenarios = totals.keys().collect()
  scenarios.sort()
  for scenario in scenarios {
    let metrics = totals[scenario]
    let precision = fraction(
      metrics.matched,
      metrics.matched + metrics.spurious,
    )
    let recall = fraction(metrics.matched, metrics.matched + metrics.missed)
    println(
      "\{scenario}\t\{metrics.deleted}\t\{metrics.recovered}\t\{metrics.matched}\t\{metrics.spurious}\t\{metrics.missed}\t\{precision}\t\{recall}\t\{metrics.live_reread}",
    )
  }
  println(
    "databases = \{databases}, live_reread = \{live_reread} (denominators are the deleted and recovered counts above)",
  )
  if live_reread != 0 || failed {
    1
  } else {
    0
  }
}

///|
fn fraction(part : Int32, whole : Int32) -> String {
  if whole == 0 {
    return "n/a"
  }
  let permille = (part.to_int64() * 1000L / whole.to_int64()).to_int()
  "\{permille / 10}.\{permille % 10}"
}

///|
fn category_of(error : @core.AnalyzeError) -> String {
  match error {
    @core.Format(_) => "Format"
    @core.Unsupported(_) => "Unsupported"
    @core.Source(_) => "Capacity"
  }
}

///|
fn detail_of(error : @core.AnalyzeError) -> String {
  @debug.to_string(error)
}

///|
fn analyze_records(
  name : String,
  image : Bytes,
  wal : Bytes?,
  journal : Bytes?,
) -> Array[@carve.CarvedRecord] raise @core.AnalyzeError {
  let options = @core.AnalyzeOptions::new(name)
  options.no_timestamp = true
  let report = @core.analyze_sources({ base: image, wal, journal, }, options)
  report.recovered
}

///|
/// Read a sidecar if the fixture has one; a missing file is not an error, it
/// just means this image keeps its evidence elsewhere.
async fn sidecar(path : String) -> Bytes? {
  if @fs.exists(path) {
    Some(@fs.read_binary(path) catch { _ => return None })
  } else {
    None
  }
}
