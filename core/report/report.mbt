/// The report is a value: assembling it is pure, rendering it is pure, and the
/// only field that can differ between two runs is `generated_at`, which
/// `--no-timestamp` removes entirely.

///|
#derive(Eq, @debug.Debug)
pub(all) struct Diagnostic {
  category : String
  page : Int32?
  offset : Int32?
  message : String
}

///|
pub(all) struct PageStats {
  count : Int32
  btree : Int32
  overflow : Int32
  freelist_trunk : Int32
  freelist_leaf : Int32
  orphan : Int32
}

///|

///|
/// What the sidecar files contributed. Zeroes mean "no sidecar next to the
/// database", which is not the same as "a sidecar that said nothing".
#derive(Eq, @debug.Debug)
pub(all) struct Overlay {
  wal_frames : Int32
  wal_commits : Int32
  wal_dropped : Int32
  journal_records : Int32
  base_images_replaced : Int32
}

///|
/// A table the analysis saw, with the column names its DDL declares. Carried so a
/// rebuild can name its columns instead of numbering them.
#derive(Eq, @debug.Debug)
pub(all) struct TableInfo {
  name : String
  root : Int64
  columns : Array[String]
  without_rowid : Bool
}

///|
pub(all) struct Report {
  generated_at : String
  input_name : String
  input_size : Int32
  input_sha256 : String
  pages : PageStats
  diagnostics : Array[Diagnostic]
  recovered : Array[@carve.CarvedRecord]
  fragments : Array[@carve.CarvedRecord]
  carve : @carve.CarveStats
  overlay : Overlay
  /// Sorted by name, so two runs agree.
  tables : Array[TableInfo]
}

///|
const TOOL_VERSION = "0.1.1"

///|
fn hex_digit(nibble : Int32) -> Char {
  if nibble < 10 {
    (0x30 + nibble).unsafe_to_char()
  } else {
    (0x61 + nibble - 10).unsafe_to_char()
  }
}

///|
fn escape_json(text : String, out : StringBuilder) -> Unit {
  out.write_char('"')
  for c in text {
    match c {
      '"' => out.write_string("\\\"")
      '\\' => out.write_string("\\\\")
      '\n' => out.write_string("\\n")
      '\r' => out.write_string("\\r")
      '\t' => out.write_string("\\t")
      _ => {
        let code = c.to_int()
        if code < 0x20 {
          out.write_string("\\u00")
          out.write_char(hex_digit((code >> 4) & 0xf))
          out.write_char(hex_digit(code & 0xf))
        } else {
          out.write_char(c)
        }
      }
    }
  }
  out.write_char('"')
}

///|
fn string_json_value(value : String, out : StringBuilder) -> Unit {
  out.write_char('"')
  for c in value {
    match c {
      '"' => out.write_string("\\\"")
      '\\' => out.write_string("\\\\")
      '\n' => out.write_string("\\n")
      '\r' => out.write_string("\\r")
      '\t' => out.write_string("\\t")
      _ =>
        if c.to_int() < 0x20 {
          out.write_string("\\u00")
          let hex : Array[Char] = [
            '0', '1', '2', '3', '4', '5', '6', '7', '8', '9', 'a', 'b', 'c', 'd',
            'e', 'f',
          ]
          let code = c.to_int()
          out.write_char(hex[code / 16 % 16])
          out.write_char(hex[code % 16])
        } else {
          out.write_char(c)
        }
    }
  }
  out.write_char('"')
}

///|
fn put_string(out : StringBuilder, key : String, value : String) -> Unit {
  out.write_char('"')
  out.write_string(key)
  out.write_string("\":")
  escape_json(value, out)
}

///|
fn put_number(out : StringBuilder, key : String, value : Int32) -> Unit {
  out.write_char('"')
  out.write_string(key)
  out.write_string("\":")
  out.write_string(value.to_string())
}

///|
/// Column values use the same `[type, value]` encoding as the fixture
/// expectations: REAL is the big-endian IEEE-754 bit pattern, BLOB is hex.
fn value_json(value : @record.Value, out : StringBuilder) -> Unit {
  match value {
    Null => out.write_string("[\"null\"]")
    Integer(n) => {
      out.write_string("[\"integer\",")
      escape_json(n.to_string(), out)
      out.write_string("]")
    }
    Real(d) => {
      out.write_string("[\"real\",")
      escape_json(@hex.encode(d.reinterpret_as_uint64().to_be_bytes()), out)
      out.write_string("]")
    }
    Text(s) => {
      out.write_string("[\"text\",")
      escape_json(s, out)
      out.write_string("]")
    }
    Blob(b) => {
      out.write_string("[\"blob\",")
      escape_json(@hex.encode(b), out)
      out.write_string("]")
    }
  }
}

///|
fn record_json(record : @carve.CarvedRecord, out : StringBuilder) -> Unit {
  out.write_char('{')
  put_string(out, "table", record.table)
  out.write_char(',')
  out.write_string("\"rowid\":")
  match record.rowid {
    Some(rowid) => out.write_string(rowid.to_string())
    None => out.write_string("null")
  }
  out.write_char(',')
  put_string(
    out,
    "tier",
    match record.tier {
      Full => "full"
      Fragment => "fragment"
    },
  )
  out.write_char(',')
  put_string(
    out,
    "confidence",
    match record.confidence {
      High => "high"
      Medium => "medium"
      Low => "low"
    },
  )
  out.write_char(',')
  put_string(
    out,
    "state",
    match record.state {
      Current => "current"
      Superseded => "superseded"
      Deleted => "deleted"
      Guessed => "guessed"
      RowidReused => "rowid-reused"
    },
  )
  out.write_char(',')
  put_string(out, "basis", record.basis)
  out.write_string(",\"provenance\":[")
  for i, entry in record.provenance {
    if i > 0 {
      out.write_char(',')
    }
    out.write_char('{')
    put_number(out, "page", entry.page)
    out.write_char(',')
    put_number(out, "offset", entry.offset)
    out.write_char(',')
    put_number(out, "len", entry.len)
    out.write_char('}')
  }
  out.write_string("],\"columns\":[")
  for i, value in record.columns {
    if i > 0 {
      out.write_char(',')
    }
    value_json(value, out)
  }
  out.write_string("]}")
}

///|
fn diagnostic_json(diagnostic : Diagnostic, out : StringBuilder) -> Unit {
  out.write_char('{')
  put_string(out, "category", diagnostic.category)
  out.write_string(",\"page\":")
  match diagnostic.page {
    Some(page) => out.write_string(page.to_string())
    None => out.write_string("null")
  }
  out.write_string(",\"offset\":")
  match diagnostic.offset {
    Some(offset) => out.write_string(offset.to_string())
    None => out.write_string("null")
  }
  out.write_char(',')
  put_string(out, "message", diagnostic.message)
  out.write_char('}')
}

///|
fn record_array(
  records : Array[@carve.CarvedRecord],
  out : StringBuilder,
) -> Unit {
  out.write_char('[')
  for i, record in records {
    if i > 0 {
      out.write_char(',')
    }
    record_json(record, out)
  }
  out.write_char(']')
}

///|
/// Render the report. `no_timestamp` drops `generated_at` so two runs over the
/// same bytes can be compared byte for byte.
pub fn render(report : Report, no_timestamp : Bool) -> String {
  let out = StringBuilder()
  out.write_string("{\"schema_version\":1,\"tool\":{\"name\":")
  escape_json("mooncarve", out)
  out.write_string(",\"version\":")
  escape_json(TOOL_VERSION, out)
  out.write_string("}")
  if !no_timestamp {
    out.write_char(',')
    put_string(out, "generated_at", report.generated_at)
  }
  out.write_string(",\"input\":{")
  put_string(out, "name", report.input_name)
  out.write_char(',')
  put_number(out, "size", report.input_size)
  out.write_char(',')
  put_string(out, "sha256", report.input_sha256)
  out.write_string("},\"pages\":{")
  put_number(out, "count", report.pages.count)
  out.write_char(',')
  put_number(out, "btree", report.pages.btree)
  out.write_char(',')
  put_number(out, "overflow", report.pages.overflow)
  out.write_char(',')
  put_number(out, "freelist_trunk", report.pages.freelist_trunk)
  out.write_char(',')
  put_number(out, "freelist_leaf", report.pages.freelist_leaf)
  out.write_char(',')
  put_number(out, "orphan", report.pages.orphan)
  out.write_string("},\"carve\":{")
  put_number(out, "tables", report.carve.tables)
  out.write_char(',')
  put_number(out, "pages_scanned", report.carve.pages_scanned)
  out.write_char(',')
  put_number(out, "blocks_seen", report.carve.blocks_seen)
  out.write_char(',')
  put_number(out, "blocks_accepted", report.carve.blocks_accepted)
  out.write_char(',')
  put_number(out, "blocks_rejected", report.carve.blocks_rejected)
  out.write_char(',')
  put_number(out, "freed_pages_scanned", report.carve.freed_pages_scanned)
  out.write_char(',')
  put_number(out, "freed_records", report.carve.freed_records)
  out.write_char(',')
  put_number(out, "orphan_pages_scanned", report.carve.orphan_pages_scanned)
  out.write_char(',')
  put_number(out, "orphan_records", report.carve.orphan_records)
  out.write_char(',')
  put_number(out, "live_rowid_rejected", report.carve.live_rowid_rejected)
  out.write_char(',')
  put_number(out, "ambiguous_slots", report.carve.ambiguous_slots)
  out.write_char(',')
  put_number(out, "live_copy_rejected", report.carve.live_copy_rejected)
  out.write_char(',')
  put_number(out, "live_payload_rejected", report.carve.live_payload_rejected)
  out.write_char(',')
  put_number(out, "history_pages_scanned", report.carve.history_pages_scanned)
  out.write_char(',')
  put_number(out, "history_records", report.carve.history_records)
  out.write_char(',')
  put_number(out, "superseded_records", report.carve.superseded_records)
  out.write_string("},\"tables\":[")
  for i, table in report.tables {
    if i > 0 {
      out.write_char(',')
    }
    out.write_string("{\"name\":")
    string_json_value(table.name, out)
    out.write_string(",\"root\":")
    out.write_string(table.root.to_string())
    out.write_string(",\"without_rowid\":")
    out.write_string(if table.without_rowid { "true" } else { "false" })
    out.write_string(",\"columns\":[")
    for j, column in table.columns {
      if j > 0 {
        out.write_char(',')
      }
      string_json_value(column, out)
    }
    out.write_string("]}")
  }
  out.write_string("],\"overlay\":{")
  put_number(out, "wal_frames", report.overlay.wal_frames)
  out.write_char(',')
  put_number(out, "wal_commits", report.overlay.wal_commits)
  out.write_char(',')
  put_number(out, "wal_dropped", report.overlay.wal_dropped)
  out.write_char(',')
  put_number(out, "journal_records", report.overlay.journal_records)
  out.write_char(',')
  put_number(out, "base_images_replaced", report.overlay.base_images_replaced)
  out.write_string("},\"diagnostics\":[")
  for i, diagnostic in report.diagnostics {
    if i > 0 {
      out.write_char(',')
    }
    diagnostic_json(diagnostic, out)
  }
  out.write_string("],\"recovered\":")
  record_array(report.recovered, out)
  out.write_string(",\"recovered_fragments\":")
  record_array(report.fragments, out)
  out.write_string("}")
  out.to_string()
}

///|
/// Civil date from days since 1970-01-01 (Howard Hinnant's algorithm), so the
/// timestamp the CLI stamps needs no calendar library and stays testable as a
/// pure function of milliseconds.
fn civil_from_days(days : Int64) -> (Int64, Int64, Int64) {
  let z = days + 719468L
  let era = (if z >= 0L { z } else { z - 146096L }) / 146097L
  let doe = z - era * 146097L
  let yoe = (doe - doe / 1460L + doe / 36524L - doe / 146096L) / 365L
  let year = yoe + era * 400L
  let doy = doe - (365L * yoe + yoe / 4L - yoe / 100L)
  let mp = (5L * doy + 2L) / 153L
  let day = doy - (153L * mp + 2L) / 5L + 1L
  let month = mp + (if mp < 10L { 3L } else { -9L })
  (year + (if month <= 2L { 1L } else { 0L }), month, day)
}

///|
fn two_digits(value : Int64) -> String {
  if value < 10L {
    "0\{value}"
  } else {
    value.to_string()
  }
}

///|
/// RFC 3339 in UTC, truncated to seconds: the report never carries sub-second
/// precision, so two runs within the same second still agree.
pub fn rfc3339_from_millis(millis : UInt64) -> String {
  let seconds = (millis / 1000UL).reinterpret_as_int64()
  let days = seconds / 86400L
  let rest = seconds % 86400L
  let (year, month, day) = civil_from_days(days)
  let hour = rest / 3600L
  let minute = rest % 3600L / 60L
  let second = rest % 60L
  "\{year}-\{two_digits(month)}-\{two_digits(day)}T\{two_digits(hour)}:\{two_digits(minute)}:\{two_digits(second)}Z"
}
