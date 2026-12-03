// The browser binding: decode base64 that the page read with the File API,
// analyze it with the shared core, render the report, hand the text back.
//
// Only three things differ from `cmd/mooncarve`: where the bytes come from,
// that the clock is not consulted (so the page is reproducible), and that the
// result is returned instead of written to a file.

///|
/// Hand the entry point to the page. `analyze(base, name, wal, journal, html)`
/// returns the report text, or a one-key JSON object describing the failure.
extern "js" fn register(
  handler : (String, String, String, String, Bool) -> String,
) -> Unit = "(f) => { globalThis.mooncarve = { analyze: f, version: '0.1.0' }; }"

///|
fn describe(error : @core.AnalyzeError) -> String {
  match error {
    Source(detail) => "source: \{@debug.to_string(detail)}"
    Format(detail) => "format: \{@debug.to_string(detail)}"
    Unsupported(detail) => "unsupported: \{detail}"
  }
}

///|
fn error_json(message : String) -> String {
  let out = StringBuilder()
  out.write_string("{\"error\":\"")
  for c in message {
    match c {
      '"' => out.write_string("\\\"")
      '\\' => out.write_string("\\\\")
      '\n' => out.write_string("\\n")
      _ =>
        if c.to_int() < 0x20 {
          out.write_string(" ")
        } else {
          out.write_char(c)
        }
    }
  }
  out.write_string("\"}")
  out.to_string()
}

///|
/// Empty means "the page did not hand us that file", which is not an error.
fn decode_optional(text : String) -> Bytes? {
  if text.length() == 0 {
    return None
  }
  let bytes = @base64.decode(text.exact_view(), ignore_whitespace=true) catch {
    _ => return None
  }
  Some(bytes)
}

///|
fn analyze(
  base : String,
  name : String,
  wal : String,
  journal : String,
  html : Bool,
) -> String {
  let bytes = match decode_optional(base) {
    Some(bytes) => bytes
    None => return error_json("the database was not base64 or was empty")
  }
  let options = @core.AnalyzeOptions::new(
    if name.length() == 0 {
      "database"
    } else {
      name
    },
  )
  // The page is a document, not a log: two analyses of one file must agree.
  options.no_timestamp = true
  let report = @core.analyze_sources(
    {
      base: bytes,
      wal: decode_optional(wal),
      journal: decode_optional(journal),
    },
    options,
  ) catch {
    error => return error_json(describe(error))
  }
  if html {
    @report.render_html(report, true)
  } else {
    @report.render(report, true)
  }
}

///|
fn main {
  register(analyze)
  println("mooncarve: browser entry ready (globalThis.mooncarve.analyze)")
}
