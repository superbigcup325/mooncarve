# Changelog

## Unreleased

### 0.1.1

- Use MoonBit compiler and standard library `1.0.0-rc2+ca74ebe6d` with Moon CLI `0.1.20261207`. Invalid UTF-8 and UTF-16 still report the record offset.
- Reconstruct the WAL view at its last commit. Report history only for page versions that were visible to a reader. Limit the view to the available pages and validate byte-array bounds before copying.
- Exclude live schema pages from orphan carving and account for them in page statistics. On unattributed pages, omit five-column rows indistinguishable from catalog entries.
- Verify rollback journal record checksums for every seed, diagnose missing declared records, and propagate sidecar validation failures in the verification CLI.
- Protect the input database and sidecars when writing reports and rebuilt databases. An occupied temporary output path produces an I/O error.
- Hash full input blocks directly and pad only the final SHA-256 blocks. HTML identifies the source of the digest and the evidence for superseded rows. Report schema version remains 1.
