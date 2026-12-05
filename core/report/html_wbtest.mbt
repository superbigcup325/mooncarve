///|
test "html escapes user text and stays script-free" {
  let report : Report = {
    generated_at: "1970-01-01T00:00:00Z",
    input_name: "<evil & \"quoted\">.db",
    input_size: 512,
    input_sha256: "0000",
    pages: {
      count: 1,
      btree: 1,
      overflow: 0,
      freelist_trunk: 0,
      freelist_leaf: 0,
      orphan: 0,
    },
    diagnostics: [
      {
        category: "Format",
        page: Some(1),
        offset: None,
        message: "<script>x</script>",
      },
    ],
    recovered: [],
    fragments: [],
    carve: {
      tables: 0,
      pages_scanned: 0,
      blocks_seen: 0,
      blocks_accepted: 0,
      blocks_rejected: 0,
      freed_pages_scanned: 0,
      freed_records: 0,
      live_rowid_rejected: 0,
      ambiguous_slots: 0,
      live_copy_rejected: 0,
      live_payload_rejected: 0,
      history_pages_scanned: 0,
      history_records: 0,
      superseded_records: 0,
      orphan_pages_scanned: 0,
      orphan_records: 0,
    },
    overlay: {
      wal_frames: 0,
      wal_commits: 0,
      wal_dropped: 0,
      journal_records: 0,
      base_images_replaced: 0,
    },
    tables: [],
  }
  let page = render_html(report, true)
  inspect(page.contains("<script>"), content="false")
  inspect(page.contains("&lt;script&gt;x&lt;/script&gt;"), content="true")
  inspect(
    page.contains("&lt;evil &amp; &quot;quoted&quot;&gt;.db"),
    content="true",
  )
  inspect(page.contains("http://"), content="false")
  inspect(page.contains("https://"), content="false")
  inspect(page.contains("<link "), content="false")
  inspect(page.contains("src="), content="false")
}
