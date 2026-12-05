// Carve metrics: compare recovered records against the generator's ground truth.
//
// Two workloads are measured with the same table. A delete workload has
// `deleted_rows` and no superseded payload; an update workload has
// `deleted_rows` empty and the previous version of every rewritten row in
// `superseded_rows`, because the row itself is still live. A recovered record is
// a true positive when its payload equals either kind, and `live_reread` is the
// invariant the harness refuses to pass. It is identity-aware: a record is a live
// reread only when its own rowid still holds that payload, or — with no rowid —
// when its payload is one a live row holds. A dead rowid whose payload happens to
// equal a live row's is a deletion of a different row, not a reread.
//
// An update truth also carries `superseded_present`: the rewritten rows whose
// previous payload is still physically in the image. Most rewritten rows are not
// in it, because the grown cell moved and its bytes were overwritten. `recall`
// divides by every rewritten row and `recall_present` divides by the residue that
// survives; `residue_present` prints the coverage `present/superseded` so the
// second number cannot be read as if it described the whole corpus.

///|
#derive(@json.FromJson)
priv struct TruthRow {
  rowid : String
  fields : Array[Array[String]]
}

///|
#derive(@json.FromJson)
priv struct Truth {
  scenario : String
  table : String
  deleted_rows : Array[TruthRow]
  /// The previous version of a row that is still in the table: an `UPDATE` freed
  /// the old cell and wrote a longer one. Empty for a delete-only workload.
  superseded_rows : Array[TruthRow]
  /// The rowids among `superseded_rows` whose previous payload is still
  /// physically in the image. The generator derives this by scanning the file for
  /// each old `data` blob, so it is an image-scan bound: it counts residue the
  /// slot scan may still be unable to read, and it cannot see a previous version
  /// that survives only in a WAL or rollback journal. Older truth files omit the
  /// key; `parse_truth` fills an empty list in for those.
  superseded_present : Array[String]
  /// Whether the truth recorded `superseded_present` at all. Harness-only: the
  /// generator writes the key for an update workload and older truth files do not.
  /// `parse_truth` injects it, so it never appears in a truth file itself. When it
  /// is false the residue is not measured, and printing `0` would read as one.
  superseded_present_measured : Bool
  live_rows : Array[TruthRow]
}

///|
priv struct Metrics {
  mut deleted : Int32
  mut superseded : Int32
  mut residue_present : Int32
  mut recovered : Int32
  mut matched : Int32
  mut matched_superseded : Int32
  mut spurious : Int32
  mut missed : Int32
  mut live_reread : Int32
  /// Records reported under a table other than the truth's table. Counted rather
  /// than skipped: a misattributed row is a finding, not noise.
  mut other_table : Int32
  /// Orphan pages the carver read for this fixture, and the rows it got from them.
  mut orphan_pages : Int32
  mut orphan_records : Int32
  /// Superseded rows whose truth never recorded `superseded_present`: their residue
  /// is not measured. Any non-zero value makes the coverage print `n/a` instead of
  /// a partial ratio, and makes the residue invariant undefined rather than broken.
  mut unmeasured_superseded : Int32
}

///|
fn Metrics::new() -> Metrics {
  {
    deleted: 0,
    superseded: 0,
    residue_present: 0,
    recovered: 0,
    matched: 0,
    matched_superseded: 0,
    spurious: 0,
    missed: 0,
    live_reread: 0,
    other_table: 0,
    orphan_pages: 0,
    orphan_records: 0,
    unmeasured_superseded: 0,
  }
}

///|
/// Fold one database's result into a scenario bucket or the corpus total.
fn Metrics::add(self : Metrics, other : Metrics) -> Unit {
  self.deleted += other.deleted
  self.superseded += other.superseded
  self.residue_present += other.residue_present
  self.recovered += other.recovered
  self.matched += other.matched
  self.matched_superseded += other.matched_superseded
  self.spurious += other.spurious
  self.missed += other.missed
  self.live_reread += other.live_reread
  self.other_table += other.other_table
  self.orphan_pages += other.orphan_pages
  self.orphan_records += other.orphan_records
  self.unmeasured_superseded += other.unmeasured_superseded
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
fn state_name(state : @carve.RecordState) -> String {
  match state {
    Current => "current"
    Superseded => "superseded"
    Deleted => "deleted"
    Guessed => "guessed"
    RowidReused => "rowid-reused"
  }
}

///|
fn confidence_name(confidence : @carve.Confidence) -> String {
  match confidence {
    High => "high"
    Medium => "medium"
    Low => "low"
  }
}

///|
fn breakdown_key(
  scenario : String,
  state : String,
  confidence : String,
) -> String {
  "\{scenario}/\{state}/\{confidence}"
}

///|
/// Count one recovered record in the state x confidence table for its scenario.
fn bump(
  breakdown : Map[String, Int32],
  scenario : String,
  state : String,
  confidence : String,
) -> Unit {
  let key = breakdown_key(scenario, state, confidence)
  let current = match breakdown.get(key) {
    Some(n) => n
    None => 0
  }
  breakdown.set(key, current + 1)
}

///|
/// The superseded truth the image is said to still hold: distinct rowids that
/// appear both in `superseded_present` and in `superseded_rows`. A duplicate
/// listing counts once, and a rowid that names no superseded row is returned
/// separately so the caller can reject a truth that disagrees with itself instead
/// of quietly shrinking the denominator.
fn residue_rows(truth : Truth) -> (Int32, Array[String]) {
  let known : Set[String] = Set([])
  for row in truth.superseded_rows {
    known.insert(row.rowid)
  }
  let listed : Set[String] = Set([])
  let unknown : Array[String] = []
  for rowid in truth.superseded_present {
    if listed.contains(rowid) {
      continue
    }
    listed.insert(rowid)
    if !known.contains(rowid) {
      unknown.push(rowid)
    }
  }
  let mut present = 0
  for rowid in listed {
    if known.contains(rowid) {
      present += 1
    }
  }
  unknown.sort()
  (present, unknown)
}

///|
/// One record counts once: as a deleted row first, then as a superseded payload,
/// otherwise it is spurious.
///
/// `live_reread` is identity-aware and is the invariant, not a score. A record is
/// a live reread when its own row is still live with the same payload, or — when
/// the record has no rowid — when its payload is one a live row holds. A record
/// whose rowid is dead but whose payload happens to equal a live row's payload is
/// a legitimate deletion of a different row, not a reread: the freed-page pass
/// reads that rowid off the cell, and calling it a reread would fail every
/// fixture with duplicate payloads.
///
/// The live view is the union of every table's rows in the truth, and a record
/// reported under a table other than `truth.table` is counted in `other_table`
/// rather than skipped: a misattributed row is a finding, and skipping it would
/// also skip its live-reread check.
fn metric_of(
  truth : Truth,
  residue_present : Int32,
  records : Array[@carve.CarvedRecord],
  breakdown : Map[String, Int32],
) -> Metrics {
  let metrics = Metrics::new()
  let deleted : Map[String, Int32] = Map([])
  let superseded : Map[String, Int32] = Map([])
  // Rowid -> the payloads that rowid holds in any table of the truth. Rowids are
  // per table, so the value is a set: a record is a reread only when its own
  // rowid holds that payload, not when some other row holds the same bytes.
  let live_by_rowid : Map[String, Set[String]] = Map([])
  let live_payloads : Set[String] = Set([])
  count_rows(truth.deleted_rows, deleted)
  count_rows(truth.superseded_rows, superseded)
  for row in truth.live_rows {
    let key = row_key(row.fields)
    live_payloads.insert(key)
    match live_by_rowid.get(row.rowid) {
      Some(payloads) => payloads.insert(key)
      None => live_by_rowid.set(row.rowid, Set([key]))
    }
  }
  metrics.deleted = truth.deleted_rows.length()
  metrics.superseded = truth.superseded_rows.length()
  metrics.residue_present = residue_present
  metrics.unmeasured_superseded = if truth.superseded_present_measured {
    0
  } else {
    truth.superseded_rows.length()
  }
  for record in records {
    let key = row_key(record.columns.map(encode_field))
    // The invariant is checked first and for every record, whatever table it was
    // reported under: a live row of any table in the truth makes it a reread.
    let reread = match record.rowid {
      Some(rowid) =>
        match live_by_rowid.get(rowid.to_string()) {
          Some(payloads) => payloads.contains(key)
          None => false
        }
      None => live_payloads.contains(key)
    }
    if reread {
      metrics.live_reread += 1
    }
    if record.table != truth.table {
      metrics.other_table += 1
      continue
    }
    metrics.recovered += 1
    bump(
      breakdown,
      truth.scenario,
      state_name(record.state),
      confidence_name(record.confidence),
    )
    let remaining_deleted = match deleted.get(key) {
      Some(n) => n
      None => 0
    }
    if remaining_deleted > 0 {
      metrics.matched += 1
      deleted.set(key, remaining_deleted - 1)
    } else {
      let remaining_superseded = match superseded.get(key) {
        Some(n) => n
        None => 0
      }
      if remaining_superseded > 0 {
        metrics.matched += 1
        metrics.matched_superseded += 1
        superseded.set(key, remaining_superseded - 1)
      } else {
        metrics.spurious += 1
      }
    }
  }
  metrics.missed = metrics.deleted + metrics.superseded - metrics.matched
  metrics
}

///|
/// Decode ground truth. Truth written before the update workload existed has no
/// `superseded_rows` key; an absent list is the same as an empty one, so fill it
/// in rather than fail an older corpus. The same holds for `superseded_present`,
/// which older update truth did not record: absent means "not measured", and it
/// parses as an empty list, which leaves `recall_present` undefined instead of
/// pretending the residue is zero. Whether the key was there is carried into the
/// truth so the tables can print `n/a` instead of a measured-looking `0`.
fn parse_truth(text : String) -> Result[Truth, String] {
  let json = @json.parse(text, reject_duplicate_keys=true) catch {
    error => return Err(@debug.to_string(error))
  }
  if json is Object(fields) {
    if !fields.contains("superseded_rows") {
      fields.set("superseded_rows", Json::array([]))
    }
    if fields.contains("superseded_present") {
      fields.set("superseded_present_measured", Json::boolean(true))
    } else {
      fields.set("superseded_present_measured", Json::boolean(false))
      fields.set("superseded_present", Json::array([]))
    }
  }
  let truth : Truth = @json.from_json(json) catch {
    error => return Err(@debug.to_string(error))
  }
  Ok(truth)
}

///|
/// The residue measure's coverage, `present/superseded`, or `n/a` when the truth
/// never measured it: a delete corpus, or an older update truth with no
/// `superseded_present` key. A `0` there would read as a measurement.
fn residue_coverage(metrics : Metrics) -> String {
  if metrics.superseded == 0 || metrics.unmeasured_superseded > 0 {
    "n/a"
  } else {
    "\{metrics.residue_present}/\{metrics.superseded}"
  }
}

///|
/// The summary line. `residue_present` prints as present/superseded — the
/// coverage of the measure, so 116/1101 cannot be read as if it described the
/// whole corpus — and `recall_present` divides the recovered old versions by that
/// same surviving residue, not by every rewritten row.
fn summary_line(name : String, metrics : Metrics) -> String {
  let precision = fraction(metrics.matched, metrics.matched + metrics.spurious)
  // Both kinds of truth are positives: a delete corpus has no superseded rows,
  // an update corpus has no deleted rows, so the denominator is honest for both.
  let recall = fraction(metrics.matched, metrics.deleted + metrics.superseded)
  // The old denominator counts every rewritten row, including the previous
  // versions whose bytes are no longer in the image, so it understates the
  // carver. `recall_present` divides by the residue that survives; both numbers
  // are printed and neither replaces the other.
  let recall_present = fraction(
    metrics.matched_superseded,
    metrics.residue_present,
  )
  let residue = residue_coverage(metrics)
  "\{name}\t\{metrics.deleted}\t\{metrics.superseded}\t\{residue}\t\{metrics.recovered}\t\{metrics.matched}\t\{metrics.spurious}\t\{metrics.missed}\t\{precision}\t\{recall}\t\{recall_present}\t\{metrics.other_table}\t\{metrics.live_reread}\t\{metrics.matched_superseded}\t\{metrics.orphan_pages}\t\{metrics.orphan_records}"
}

///|
pub async fn carve_directory(directory : String) -> Int32 {
  let entries = @fs.readdir(directory, sort=true)
  let totals : Map[String, Metrics] = Map([])
  let breakdown : Map[String, Int32] = Map([])
  let mut databases = 0
  let mut failed = false
  println(
    "db\tscenario\tdeleted\tsuperseded\tresidue_present\trecovered\ttp\tfp\tfn\tother_table\tlive_reread\tsuperseded_found\torphan_pages_scanned\torphan_records",
  )
  for name in entries {
    guard name.strip_suffix(".db") is Some(stem) else { continue }
    let truth_text = @fs.read_text("\{directory}/\{stem}.json") catch {
      error => {
        println("\{name}\t-\t-\t-\t-\t-\t-\t-\t-\t-\t-\t-\t-\t-")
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
    let truth = match parse_truth(truth_text) {
      Ok(truth) => truth
      Err(detail) => {
        log_error(name, "Input", "bad ground truth: \{detail}", None, None)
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
    let report = analyze_report(name, image, wal, journal) catch {
      error => {
        log_error(name, category_of(error), detail_of(error), None, None)
        failed = true
        continue
      }
    }
    let records = report.recovered
    let (residue_present, unlisted) = residue_rows(truth)
    // A present rowid that names no superseded row is a broken truth. Filtering
    // it away silently would shrink the denominator without saying so.
    if !unlisted.is_empty() {
      log_error(
        name,
        "Input",
        "superseded_present names \{unlisted.length()} rowid(s) with no superseded row, first \{unlisted[0]}",
        None,
        None,
      )
      failed = true
    }
    let metrics = metric_of(truth, residue_present, records, breakdown)
    metrics.orphan_pages = report.carve.orphan_pages_scanned
    metrics.orphan_records = report.carve.orphan_records
    // The residue metric's own invariant: present cannot exceed the truth and a
    // recovered old version cannot exceed the residue that is present. A truth
    // that breaks this is broken, not a good score. When the truth never recorded
    // `superseded_present` the invariant is undefined, not violated.
    if metrics.unmeasured_superseded == 0 &&
      (
        metrics.matched_superseded > metrics.residue_present ||
        metrics.residue_present > metrics.superseded
      ) {
      log_error(
        name,
        "Input",
        "residue_present invariant broken: matched \{metrics.matched_superseded}, present \{metrics.residue_present}, superseded \{metrics.superseded}",
        None,
        None,
      )
      failed = true
    }
    // A fixture whose truth rows sit under a table name the report never uses
    // would otherwise score zero silently and disable the live-reread gate: the
    // records are there, under another table's name.
    if truth.deleted_rows.length() + truth.superseded_rows.length() > 0 &&
      metrics.recovered == 0 &&
      !records.is_empty() {
      log_error(
        name,
        "Input",
        "truth table \{truth.table} matches no recovered record, but the report has \{records.length()} (other_table \{metrics.other_table})",
        None,
        None,
      )
      failed = true
    }
    let bucket = match totals.get(truth.scenario) {
      Some(existing) => existing
      None => {
        let fresh = Metrics::new()
        totals.set(truth.scenario, fresh)
        fresh
      }
    }
    bucket.add(metrics)
    let residue = residue_coverage(metrics)
    println(
      "\{name}\t\{truth.scenario}\t\{metrics.deleted}\t\{metrics.superseded}\t\{residue}\t\{metrics.recovered}\t\{metrics.matched}\t\{metrics.spurious}\t\{metrics.missed}\t\{metrics.other_table}\t\{metrics.live_reread}\t\{metrics.matched_superseded}\t\{metrics.orphan_pages}\t\{metrics.orphan_records}",
    )
  }
  if databases == 0 {
    log_error(
      "",
      "Input",
      "no fixtures with ground truth in \{directory}",
      None,
      None,
    )
    return 1
  }
  println("")
  println(
    "scenario\tdeleted\tsuperseded\tresidue_present\trecovered\ttp\tfp\tfn\tprecision\trecall\trecall_present\tother_table\tlive_reread\tsuperseded_found\torphan_pages_scanned\torphan_records",
  )
  let scenarios = totals.keys().collect()
  scenarios.sort()
  let total = Metrics::new()
  for scenario in scenarios {
    let metrics = totals[scenario]
    println(summary_line(scenario, metrics))
    total.add(metrics)
  }
  println(summary_line("total", total))
  println(
    "databases = \{databases}, live_reread = \{total.live_reread}, superseded_found = \{total.matched_superseded}, orphan_pages_scanned = \{total.orphan_pages}, orphan_records = \{total.orphan_records} (recall denominator is deleted + superseded; residue_present is printed as present/superseded, the coverage of the measure (for example 38/367 means the image still holds residue for 38 of that fixture's 367 rewritten rows), not a rate over the corpus; recall_present is matched_superseded / residue_present; precision denominator is tp + fp; orphan_pages_scanned and orphan_records are carve's accounting for pages no table reaches)",
  )
  println("")
  println("recovered by state and confidence")
  println("scenario\tstate\tconfidence\trecovered")
  let state_order : Array[String] = [
    "deleted", "superseded", "guessed", "current", "rowid-reused",
  ]
  let confidence_order : Array[String] = ["high", "medium", "low"]
  for scenario in scenarios {
    for state in state_order {
      for confidence in confidence_order {
        let key = breakdown_key(scenario, state, confidence)
        match breakdown.get(key) {
          Some(count) if count > 0 =>
            println("\{scenario}\t\{state}\t\{confidence}\t\{count}")
          _ => ()
        }
      }
    }
  }
  // The gate: a live row re-reported as recovered is the one result the project
  // does not ship, whatever the precision column says.
  if total.live_reread != 0 || failed {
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
fn analyze_report(
  name : String,
  image : Bytes,
  wal : Bytes?,
  journal : Bytes?,
) -> @report.Report raise @core.AnalyzeError {
  let options = @core.AnalyzeOptions::new(name)
  options.no_timestamp = true
  @core.analyze_sources({ base: image, wal, journal, }, options)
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
