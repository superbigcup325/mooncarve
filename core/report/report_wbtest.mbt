///|
test "rfc3339 from milliseconds" {
  inspect(rfc3339_from_millis(0UL), content="1970-01-01T00:00:00Z")
  inspect(rfc3339_from_millis(1764691200000UL), content="2025-12-02T16:00:00Z")
  inspect(rfc3339_from_millis(1735689600000UL), content="2025-01-01T00:00:00Z")
  inspect(rfc3339_from_millis(951782400000UL), content="2000-02-29T00:00:00Z")
}
