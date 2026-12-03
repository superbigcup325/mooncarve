// Self-contained HTML report. One file, inline styles, no external request —
// the point of the browser entry is that nothing leaves the machine.

///|
fn escape_html(text : String, out : StringBuilder) -> Unit {
  for c in text {
    match c {
      '&' => out.write_string("&amp;")
      '<' => out.write_string("&lt;")
      '>' => out.write_string("&gt;")
      '"' => out.write_string("&quot;")
      '\'' => out.write_string("&#39;")
      _ => out.write_char(c)
    }
  }
}

///|
fn html_value(value : @record.Value) -> String {
  let out = StringBuilder()
  match value {
    Null => out.write_string("<span class=null>null</span>")
    Integer(n) => {
      out.write_string("<span class=ty>int</span> ")
      escape_html(n.to_string(), out)
    }
    Real(d) => {
      out.write_string("<span class=ty>real</span> ")
      escape_html(@hex.encode(d.reinterpret_as_uint64().to_be_bytes()), out)
    }
    Text(s) => {
      out.write_string("<span class=ty>text</span> ")
      if s.length() > 24 {
        escape_html(s[:24].to_owned(), out)
        out.write_string("…")
      } else {
        escape_html(s, out)
      }
    }
    Blob(b) => {
      out.write_string("<span class=ty>blob</span> ")
      let hex = @hex.encode(b)
      if hex.length() > 24 {
        escape_html(hex[:24].to_owned(), out)
        out.write_string("…")
      } else {
        escape_html(hex, out)
      }
    }
  }
  out.to_string()
}

///|
fn html_records(
  records : Array[@carve.CarvedRecord],
  out : StringBuilder,
) -> Unit {
  if records.is_empty() {
    out.write_string(
      "<p class=empty>No records were recovered from this image.</p>",
    )
    return
  }
  out.write_string(
    "<table><thead><tr><th>#</th><th>table</th><th>rowid</th><th>confidence</th><th>state</th><th>page:offset</th><th>basis</th><th>columns</th></tr></thead><tbody>",
  )
  for i, record in records {
    out.write_string("<tr><td class=num>")
    out.write_string((i + 1).to_string())
    out.write_string("</td><td>")
    escape_html(record.table, out)
    out.write_string("</td><td class=num>")
    match record.rowid {
      Some(rowid) => out.write_string(rowid.to_string())
      None => out.write_string("<span class=null>unknown</span>")
    }
    out.write_string("</td><td>")
    out.write_string(
      match record.confidence {
        High => "<span class=high>high</span>"
        Medium => "<span class=med>medium</span>"
        Low => "<span class=low>low</span>"
      },
    )
    out.write_string("</td><td>")
    out.write_string(
      match record.state {
        Current => "current"
        Superseded => "superseded"
        Deleted => "deleted"
        Guessed => "guessed"
        RowidReused => "rowid-reused"
      },
    )
    out.write_string("</td><td class=num>")
    for j, entry in record.provenance {
      if j > 0 {
        out.write_string(" ")
      }
      out.write_string(entry.page.to_string())
      out.write_string(":")
      out.write_string(entry.offset.to_string())
      out.write_string("+")
      out.write_string(entry.len.to_string())
    }
    out.write_string("</td><td class=basis>")
    escape_html(record.basis, out)
    out.write_string("</td><td class=cols>")
    for j, value in record.columns {
      if j > 0 {
        out.write_string(" · ")
      }
      out.write_string(html_value(value))
    }
    out.write_string("</td></tr>")
  }
  out.write_string("</tbody></table>")
}

///|
fn html_diagnostics(
  diagnostics : Array[Diagnostic],
  out : StringBuilder,
) -> Unit {
  if diagnostics.is_empty() {
    out.write_string("<p class=empty>No diagnostics: nothing looked wrong.</p>")
    return
  }
  out.write_string(
    "<table><thead><tr><th>category</th><th>page</th><th>offset</th><th>message</th></tr></thead><tbody>",
  )
  for diagnostic in diagnostics {
    out.write_string("<tr><td>")
    escape_html(diagnostic.category, out)
    out.write_string("</td><td class=num>")
    match diagnostic.page {
      Some(page) => out.write_string(page.to_string())
      None => out.write_string("-")
    }
    out.write_string("</td><td class=num>")
    match diagnostic.offset {
      Some(offset) => out.write_string(offset.to_string())
      None => out.write_string("-")
    }
    out.write_string("</td><td>")
    escape_html(diagnostic.message, out)
    out.write_string("</td></tr>")
  }
  out.write_string("</tbody></table>")
}

///|
fn html_card(label : String, value : Int32, out : StringBuilder) -> Unit {
  out.write_string("<div class=card><div class=v>")
  out.write_string(value.to_string())
  out.write_string("</div><div class=k>")
  escape_html(label, out)
  out.write_string("</div></div>")
}

///|
/// Render the report as one self-contained page. No script, no external asset,
/// no network request: open it offline and the evidence is still there.
pub fn render_html(report : Report, no_timestamp : Bool) -> String {
  let out = StringBuilder()
  out.write_string(
    "<!doctype html>\n<html lang=en>\n<head>\n<meta charset=utf-8>\n<meta name=viewport content=\"width=device-width,initial-scale=1\">\n<title>MoonCarve · ",
  )
  escape_html(report.input_name, out)
  out.write_string(
    "</title>\n<style>\n:root{--fg:#1b1f24;--dim:#5c6b7a;--line:#e3e8ee;--bg:#fbfcfd;--hi:#0b7a4b;--me:#9a6a00;--lo:#8a1c1c}\n" +
    "*{box-sizing:border-box}\n" +
    "body{margin:0;padding:2rem 1.25rem 4rem;background:var(--bg);color:var(--fg);font:15px/1.5 ui-sans-serif,system-ui,-apple-system,Segoe UI,Roboto,sans-serif}\n" +
    "main{max-width:1200px;margin:0 auto}\n" +
    "h1{font-size:1.5rem;margin:0 0 .25rem}\n" +
    "h2{font-size:1.05rem;margin:2.5rem 0 .75rem;padding-bottom:.35rem;border-bottom:1px solid var(--line)}\n" +
    ".sub{margin:.15rem 0;color:var(--dim);font-size:.9rem}\n" +
    "code{font:13px ui-monospace,SFMono-Regular,Menlo,monospace;background:#eef2f6;padding:.1rem .3rem;border-radius:3px}\n" +
    ".cards{display:flex;flex-wrap:wrap;gap:.75rem;margin:1.5rem 0 0}\n" +
    ".card{flex:1 1 140px;background:#fff;border:1px solid var(--line);border-radius:8px;padding:.75rem .9rem}\n" +
    ".card .v{font-size:1.5rem;font-variant-numeric:tabular-nums}\n" +
    ".card .k{color:var(--dim);font-size:.8rem;text-transform:uppercase;letter-spacing:.04em}\n" +
    "table{width:100%;border-collapse:collapse;background:#fff;border:1px solid var(--line);border-radius:8px;overflow:hidden;font-size:.9rem}\n" +
    "th,td{text-align:left;padding:.4rem .55rem;border-bottom:1px solid var(--line);vertical-align:top}\n" +
    "th{background:#f2f5f8;font-weight:600;font-size:.8rem;text-transform:uppercase;letter-spacing:.03em;color:var(--dim)}\n" +
    "tr:last-child td{border-bottom:0}\n" +
    ".num{font-variant-numeric:tabular-nums;white-space:nowrap}\n" +
    ".basis{color:var(--dim);font-size:.8rem}\n" +
    ".cols{font:12px ui-monospace,SFMono-Regular,Menlo,monospace;max-width:46rem}\n" +
    ".ty{color:var(--dim);font-size:.75rem;text-transform:uppercase}\n" +
    ".null{color:#9aa6b2;font-style:italic}\n" +
    ".high{color:var(--hi)}.med{color:var(--me)}.low{color:var(--lo)}\n" +
    ".empty{color:var(--dim);font-style:italic}\n" +
    "footer{margin-top:3rem;padding-top:1rem;border-top:1px solid var(--line);color:var(--dim);font-size:.82rem}\n" +
    "</style>\n</head>\n<body>\n<main>\n<h1>MoonCarve report</h1>\n<p class=sub>",
  )
  escape_html(report.input_name, out)
  out.write_string(" · ")
  out.write_string(report.input_size.to_string())
  out.write_string(" bytes · SHA-256 <code>")
  escape_html(report.input_sha256, out)
  out.write_string("</code></p>\n")
  if !no_timestamp {
    out.write_string("<p class=sub>generated ")
    escape_html(report.generated_at, out)
    out.write_string("</p>\n")
  }
  let sidecars = report.overlay.wal_frames + report.overlay.journal_records
  if sidecars > 0 {
    out.write_string("<p class=sub>overlay: ")
    out.write_string(report.overlay.wal_frames.to_string())
    out.write_string(" WAL frames in ")
    out.write_string(report.overlay.wal_commits.to_string())
    out.write_string(" commits, ")
    out.write_string(report.overlay.journal_records.to_string())
    out.write_string(" journal records · ")
    out.write_string(report.carve.history_records.to_string())
    out.write_string(" rows came from another version of a page</p>\n")
  }
  out.write_string("<div class=cards>\n")
  html_card("pages", report.pages.count, out)
  html_card("b-tree pages", report.pages.btree, out)
  html_card(
    "freelist pages",
    report.pages.freelist_trunk + report.pages.freelist_leaf,
    out,
  )
  html_card("recovered rows", report.recovered.length(), out)
  if sidecars > 0 {
    html_card("from history", report.carve.history_records, out)
    html_card("superseded rows", report.carve.superseded_records, out)
  }
  html_card("diagnostics", report.diagnostics.length(), out)
  out.write_string("</div>\n")
  out.write_string("<h2>Recovered records</h2>\n")
  html_records(report.recovered, out)
  if !report.fragments.is_empty() {
    out.write_string("\n<h2>Fragments (inline prefix only)</h2>\n")
    out.write_string(
      "<p class=empty>These rows are cut short: their payload continued in an overflow chain that could not be read. " +
      "The columns shown are the ones that survived; the rest are missing, not empty.</p>\n",
    )
    html_records(report.fragments, out)
  }
  out.write_string("\n<h2>Diagnostics</h2>\n")
  html_diagnostics(report.diagnostics, out)
  out.write_string(
    "\n<footer>schema_version 1 · mooncarve 0.1.0 · this page is a projection of one analysis; re-running the same bytes reproduces it. Freed pages and page holes are both read; a row whose rowid is still live is never reported.</footer>\n</main>\n</body>\n</html>\n",
  )
  out.to_string()
}
