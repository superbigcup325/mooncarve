# NIST CFReDS SQLite answer key

The U.S. National Institute of Standards and Technology (NIST) published these
SQLite fixtures and their answer key through its Computer Forensics Tool Testing
(CFTT) program and the Computer Forensic Reference Data Sets (CFReDS) portal.
The NIST fixtures and answer key are U.S. government works in the public domain
in the United States. [CFTT SQLite testing](https://www.nist.gov/itl/ssd/software-quality-group/computer-forensics-tool-testing-program-cftt/cftt-technical/sqlite)

- [SFT-01 SQLite databases with header and table information](https://cfreds.nist.gov/all/NIST/SQLiteDatabasesHeaderandTableinfo)
- [SFT-03 SQLite data recovery with deleted and modified records](https://cfreds.nist.gov/all/NIST/SQLiteDataRecoverydeletedandmodifiedrecords)

The 20 files came byte for byte from the local snapshot of
`SecurityRonin/sqlite-forensic` at `tests/data/cfreds/`. They comprise
10 databases, four rollback journals, two WALs, two
shared-memory files, the [NIST RTF](CFReDS-SQLite-ground-truth.rtf), and the
[upstream README](README.upstream.md). The last file is from the Apache-2.0
sqlite-forensic repository and was renamed here to preserve its original text.
The RTF also describes SFT-05, whose databases are outside this subset.

## Integrity

All 10 databases match the MD5 and SHA1 values in the RTF. The local
[manifest](manifest.json) records sizes, MD5 and SHA-256 for all 20 files.
The journal mode reflects the NIST label, and the encoding and page size come
from the SQLite header. A companion file inherits its database's metadata and
truth counts.

The copied iOS SFT-03 WAL shared-memory file has MD5
`de20051f4c922a7f6713744eae2746d2`. The upstream README lists
`a4bf442e42045c41dc342dd9506f940d` for that file. The RTF publishes hashes for
database files. The manifest pins the bytes from the local snapshot, including
this sidecar.

## Scoring

Run from the repository root.

```bash
python3 -B tests/corpus/cfreds.py --check
python3 -B tests/corpus/cfreds.py --check --json /tmp/cfreds.json
python3 -B tests/corpus/cfreds.py --refresh-manifest
```

The driver runs mooncarve on temporary copies of each database and its sidecars.
It uses SQLite on those copies for the committed live view, with WAL enabled
where present. A recovered row counts as a live reread if its table and rowid
still hold the same payload, or if its rowid is unknown and the same table holds
the payload. The gate checks all full recovered records.

Deletion scoring consumes the published IDs as an `InvoiceId` multiset, using
one entry per match. The PERSIST RTF names `InvoiceId` in its DELETE list and
the WAL RTF names `InvoiceLineId`. Both columns agree in these WAL `invoice_items`
rows. The WAL list includes `2144` twice and omits `2145`, while a comparison
of SQLite's base and committed views shows one deletion for each ID on both
platforms. The score keeps the published list intact. Each WAL report therefore
has one unmatched `2145` and one unfilled `2144` entry. UPDATE matches consume
the separate `InvoiceLineId` list after the live-row check.

| Variant | Databases | Deleted matched / truth | Spurious | Missed | Live reread | Updated matched / truth |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| SFT-01 UTF-8 WAL | 2 | 0 / 0 | 0 | 0 | 0 | 0 / 0 |
| SFT-01 UTF-16BE PERSIST | 2 | 0 / 0 | 0 | 0 | 0 | 0 / 0 |
| SFT-01 UTF-16LE OFF | 2 | 0 / 0 | 0 | 0 | 0 | 0 / 0 |
| SFT-03 PERSIST | 2 | 0 / 200 | 0 | 200 | 0 | 0 / 200 |
| SFT-03 WAL | 2 | 198 / 200 | 2 | 2 | 0 | 0 / 200 |
| Total | 10 | 198 / 400 | 2 | 202 | 0 | 0 / 400 |

`0 / 0` indicates that SFT-01 has no row-level DELETE or UPDATE workload.
`status=ok` means the integrity checks passed and there were zero live rereads.
All four PERSIST journals yield `journal: bad magic` on their zeroed headers.
Mooncarve accepts zero journal records for history and reports no
`deleted` or `superseded` records from those journals.

## MD5 comparison

The manifest pins the observed MD5 values in this table for every file.

| File | Observed MD5 | RTF MD5 |
| --- | --- | --- |
| `CFReDS-SQLite-ground-truth.rtf` | `18b406cf17e4e6019bedd159b4ebb4a0` | — |
| `README.upstream.md` | `c2828e6dc884f27d837f2d9ca5b55c31` | — |
| `sft-01_utf16be_persist_android.sqlite` | `2cecc0c57a08b9cc7dcbf79fc709c925` | `2cecc0c57a08b9cc7dcbf79fc709c925` |
| `sft-01_utf16be_persist_android.sqlite-journal` | `ca73132379f043755a1f4c726e085ee3` | — |
| `sft-01_utf16be_persist_ios.sqlite` | `050ca34817a01990bc01a795c989d805` | `050ca34817a01990bc01a795c989d805` |
| `sft-01_utf16be_persist_ios.sqlite-journal` | `a49f3056a1ec698960fd560a54b60ece` | — |
| `sft-01_utf16le_off_android.sqlite` | `3b61eb03fac965e4e1cd675cbaa28bf3` | `3b61eb03fac965e4e1cd675cbaa28bf3` |
| `sft-01_utf16le_off_ios.sqlite` | `012ec1241e8ae60295845c1eb56fc96a` | `012ec1241e8ae60295845c1eb56fc96a` |
| `sft-01_utf8_wal_android.sqlite` | `f2af4866f3b413331e2271c0ff7bd27e` | `f2af4866f3b413331e2271c0ff7bd27e` |
| `sft-01_utf8_wal_ios.sqlite` | `e3a55b86c26ffa14ad80b03c0f19fc5f` | `e3a55b86c26ffa14ad80b03c0f19fc5f` |
| `sft-03-WAL_android.sqlite` | `424fa1917b366122c2dd8ae9b5419ee2` | `424fa1917b366122c2dd8ae9b5419ee2` |
| `sft-03-WAL_android.sqlite-shm` | `1491f478e2b33694400cb232f4e74633` | — |
| `sft-03-WAL_android.sqlite-wal` | `cd464a1dde5e1f3b4f089a26c623ba16` | — |
| `sft-03-WAL_ios.sqlite` | `3b09e123eafe41afab769f34a296453c` | `3b09e123eafe41afab769f34a296453c` |
| `sft-03-WAL_ios.sqlite-shm` | `de20051f4c922a7f6713744eae2746d2` | — |
| `sft-03-WAL_ios.sqlite-wal` | `5c06b76ce5628e601443472a3dd94129` | — |
| `SFT-03_PERSIST_android.sqlite` | `ff8571e426b93c658e16c66bdc276291` | `ff8571e426b93c658e16c66bdc276291` |
| `SFT-03_PERSIST_android.sqlite-journal` | `ffd6bd7ac00a11a0832e8fc0fb375618` | — |
| `SFT-03_PERSIST_ios.sqlite` | `8233765792b1717a6041137dfc35bf8e` | `8233765792b1717a6041137dfc35bf8e` |
| `SFT-03_PERSIST_ios.sqlite-journal` | `c254dd2a52e64ab1b9ee905caaefee0a` | — |
