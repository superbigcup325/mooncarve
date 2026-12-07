///|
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
fn error_json(message : String) -> String {
  Json::object({ "error": Json::string(message) }).stringify()
}

///|
/// Same host contract as the JS bundle. The host instantiates the module with
/// the js-string builtins and imported string constants in module "_".
#export_name("analyze")
pub fn analyze(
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
  options.no_timestamp = true
  let report = @core.analyze_sources(
    {
      base: bytes,
      wal: decode_optional(wal),
      journal: decode_optional(journal),
    },
    options,
  ) catch {
    Source(detail) => return error_json("source: \{@debug.to_string(detail)}")
    Format(detail) => return error_json("format: \{@debug.to_string(detail)}")
    Unsupported(detail) => return error_json("unsupported: \{detail}")
  }
  if html {
    @report.render_html(report, true)
  } else {
    @report.render(report, true)
  }
}
