/// Fixture verification harness.
///
/// Week 1 scope: read every database under the given directory, decode its
/// header, and compare the result with the expectation files written by
/// `tests/fixtures/gen.py`. The comparison is not implemented yet; this entry
/// point exists so the CI job and the acceptance command have something to run.

///|
fn main {
  println(
    "mooncarve verify: not implemented yet (week 1 delivers it)\nusage: moon run cmd/verify -- <fixtures-dir>",
  )
}
