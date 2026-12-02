///|
#derive(@json.FromJson)
priv struct ExpectedColumn {
  name : String
  declared_type : String
  rowid_alias : Bool
}

///|
#derive(@json.FromJson)
priv struct ExpectedRow {
  rowid : Int64
  fields : Array[Array[String]]
}

///|
#derive(@json.FromJson)
priv struct ExpectedTable {
  root : Int32
  sql : String
  columns : Array[ExpectedColumn]
  row_count : Int32
  rows : Array[ExpectedRow]
}

///|
#derive(@json.FromJson)
priv struct ExpectedDatabase {
  page_size : Int32
  encoding : String
  page_count : Int32
  freelist_count : UInt32
  tables : Map[String, ExpectedTable]
}

///|
priv struct Summary {
  mut tables : Int32
  mut rows : Int32
  mut fields : Int32
  mut mismatches : Int32
  mut first_diff : String?
  mut status : Int32
  mut btree_pages : Int32
  mut overflow_pages : Int32
  mut referenced_pages : Int32
  mut other_pages : Int32
  mut freelist_pages : Int64
  mut overflow_records : Int32
  mut overflow_failures : Int32
}

///|
fn Summary::new() -> Summary {
  {
    tables: 0,
    rows: 0,
    fields: 0,
    mismatches: 0,
    first_diff: None,
    status: 0,
    btree_pages: 0,
    overflow_pages: 0,
    referenced_pages: 0,
    other_pages: 0,
    freelist_pages: 0L,
    overflow_records: 0,
    overflow_failures: 0,
  }
}

///|
fn Summary::diff(self : Summary, label : String) -> Unit {
  self.mismatches += 1
  if self.first_diff is None {
    self.first_diff = Some(label)
  }
}

///|
fn Summary::add(self : Summary, other : Summary) -> Unit {
  self.tables += other.tables
  self.rows += other.rows
  self.fields += other.fields
  self.mismatches += other.mismatches
  self.btree_pages += other.btree_pages
  self.overflow_pages += other.overflow_pages
  self.referenced_pages += other.referenced_pages
  self.other_pages += other.other_pages
  self.freelist_pages += other.freelist_pages
  self.overflow_records += other.overflow_records
  self.overflow_failures += other.overflow_failures
}

///|
fn compare_header(
  database : @page.Database,
  expected : ExpectedDatabase,
  summary : Summary,
) -> Unit {
  let header = database.header
  let encoding = match header.encoding {
    Utf8 => "UTF-8"
    Utf16Le => "UTF-16LE"
    Utf16Be => "UTF-16BE"
  }
  if header.page_size != expected.page_size {
    summary.diff(
      "page size: expected \{expected.page_size}, got \{header.page_size}",
    )
  }
  if encoding != expected.encoding {
    summary.diff("encoding: expected \{expected.encoding}, got \{encoding}")
  }
  if database.page_count != expected.page_count {
    summary.diff(
      "page count: expected \{expected.page_count}, got \{database.page_count}",
    )
  }
  if header.freelist_count != expected.freelist_count {
    summary.diff(
      "freelist count: expected \{expected.freelist_count}, got \{header.freelist_count}",
    )
  }
}

///|
fn compare_table(
  name : String,
  root : Int64,
  sql : String,
  rows : Array[@btree.Row],
  expected : ExpectedTable,
  summary : Summary,
) -> Unit {
  if root != expected.root.to_int64() {
    summary.diff("\{name}: root mismatch")
  }
  // sqlite_schema stores the column definitions; compare its entire DDL.
  if sql != expected.sql {
    summary.diff("\{name}: schema SQL mismatch")
  }
  if rows.length() != expected.row_count ||
    rows.length() != expected.rows.length() {
    summary.diff(
      "\{name}: expected \{expected.row_count} rows, got \{rows.length()}",
    )
  }
  let wanted = Map([])
  for row in expected.rows {
    if wanted.contains(row.rowid) {
      summary.diff("\{name}: duplicate expected rowid \{row.rowid}")
    }
    wanted.set(row.rowid, row.fields)
  }
  for row in rows {
    match wanted.get(row.rowid) {
      None => summary.diff("\{name}: unexpected rowid \{row.rowid}")
      Some(fields) => {
        compare_row(name, row, fields, expected.columns, summary)
        wanted.remove(row.rowid)
      }
    }
  }
  let missing = wanted.keys().collect()
  missing.sort()
  for rowid in missing {
    summary.diff("\{name}: missing rowid \{rowid}")
  }
}

///|
fn compare_row(
  name : String,
  row : @btree.Row,
  fields : Array[Array[String]],
  columns : Array[ExpectedColumn],
  summary : Summary,
) -> Unit {
  let values = row.record.values
  if values.length() != columns.length() || fields.length() != columns.length() {
    summary.diff("\{name} rowid \{row.rowid}: column count mismatch")
  }
  for index in 0..<values.length().min(fields.length()).min(columns.length()) {
    let column = columns[index]
    let resolved : @record.Value = match values[index] {
      // SQLite keeps the IPK column NULL in the record and stores its key separately.
      Null if column.rowid_alias => Integer(row.rowid)
      // SQLite may store an integral REAL value using an integer serial type.
      Integer(value) if column.declared_type == "REAL" =>
        Real(value.to_double())
      value => value
    }
    let actual = encode_field(resolved)
    if actual != fields[index] {
      let wanted_type = fields[index].get(0).unwrap_or("missing")
      summary.diff(
        "\{name} rowid \{row.rowid} column \{column.name}: expected \{wanted_type}, got \{actual[0]} (type or value differs)",
      )
    }
  }
}

///|
fn encode_field(value : @record.Value) -> Array[String] {
  match value {
    Null => ["null"]
    Integer(n) => ["integer", n.to_string()]
    Real(n) => ["real", @hex.encode(n.reinterpret_as_uint64().to_be_bytes())]
    Text(s) => ["text", s]
    Blob(data) => ["blob", @hex.encode(data)]
  }
}
