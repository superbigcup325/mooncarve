// CSV export. One row per recovered record, with the evidence columns first so a
// reader can sort or filter by where a row came from before looking at its data.

///|
fn csv_field(text : String, out : StringBuilder) -> Unit {
  let needs_quote = text.contains(",") ||
    text.contains("\"") ||
    text.contains("\n") ||
    text.contains("\r") ||
    text.contains(";")
  if !needs_quote {
    out.write_string(text)
    return
  }
  out.write_char('"')
  for c in text {
    if c == '"' {
      out.write_string("\"\"")
    } else {
      out.write_char(c)
    }
  }
  out.write_char('"')
}

///|
fn csv_value(value : @record.Value, out : StringBuilder) -> Unit {
  match value {
    // An empty field reads as "no value"; the JSON report is where null is
    // distinguishable from an empty string.
    Null => ()
    Integer(n) => out.write_string(n.to_string())
    Real(d) => out.write_string(d.to_string())
    Text(s) => csv_field(s, out)
    Blob(b) => out.write_string(@hex.encode(b))
  }
}

///|
fn csv_basis(record : @carve.CarvedRecord) -> String {
  match record.tier {
    Full => "full"
    Fragment => "fragment"
  }
}

///|
fn csv_record(
  record : @carve.CarvedRecord,
  columns : Int32,
  out : StringBuilder,
) -> Unit {
  csv_field(record.table, out)
  out.write_char(',')
  match record.rowid {
    Some(rowid) => out.write_string(rowid.to_string())
    None => ()
  }
  out.write_char(',')
  out.write_string(csv_basis(record))
  out.write_char(',')
  out.write_string(
    match record.confidence {
      High => "high"
      Medium => "medium"
      Low => "low"
    },
  )
  out.write_char(',')
  out.write_string(
    match record.state {
      Current => "current"
      Superseded => "superseded"
      Deleted => "deleted"
      Guessed => "guessed"
      RowidReused => "rowid-reused"
    },
  )
  out.write_char(',')
  let provenance = record.provenance[0]
  out.write_string(provenance.page.to_string())
  out.write_char(',')
  out.write_string(provenance.offset.to_string())
  out.write_char(',')
  csv_field(record.basis, out)
  for i in 0..<columns {
    out.write_char(',')
    if i < record.columns.length() {
      csv_value(record.columns[i], out)
    }
  }
  out.write_string("\r\n")
}

///|
/// Render records as CSV with a header. `c0..cN` is the widest row in the set, so
/// a fragment with fewer columns keeps its trailing fields empty instead of
/// shifting the ones that survived into the wrong column.
pub fn to_csv(
  records : Array[@carve.CarvedRecord],
  fragments : Array[@carve.CarvedRecord],
) -> String {
  let out = StringBuilder()
  let mut columns = 0
  let all : Array[@carve.CarvedRecord] = []
  for record in records {
    all.push(record)
    if record.columns.length() > columns {
      columns = record.columns.length()
    }
  }
  for record in fragments {
    all.push(record)
    if record.columns.length() > columns {
      columns = record.columns.length()
    }
  }
  out.write_string("table,rowid,tier,confidence,state,page,offset,basis")
  for i in 0..<columns {
    out.write_string(",c")
    out.write_string(i.to_string())
  }
  out.write_string("\r\n")
  for record in all {
    csv_record(record, columns, out)
  }
  out.to_string()
}
