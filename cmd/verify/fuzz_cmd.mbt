// Robustness smoke test: mutate real images in deterministic ways and make sure
// the analyzer never panics, never reads out of bounds, and stays deterministic.
// A panic in this command aborts the process, which is exactly the signal CI
// needs — the point is that no mutant takes the tool down.

///|
/// Deterministic pseudo-random stream (the same LCG the fixtures use), so a
/// failing mutant can be reproduced from its index alone.
struct Lcg {
  mut state : UInt32
}

///|
fn Lcg::next(self : Lcg) -> UInt32 {
  self.state = self.state * 1664525U + 1013904223U
  self.state
}

///|
fn Lcg::below(self : Lcg, bound : Int32) -> Int32 {
  if bound <= 1 {
    return 0
  }
  (self.next() % bound.reinterpret_as_uint()).reinterpret_as_int()
}

///|
fn smaller(a : Int32, b : Int32) -> Int32 {
  if a < b {
    a
  } else {
    b
  }
}

///|
fn larger(a : Int32, b : Int32) -> Int32 {
  if a > b {
    a
  } else {
    b
  }
}

///|
fn mutated(image : Bytes, kind : Int32, rng : Lcg) -> Bytes {
  // Kinds 0 and 1 cut the file short; every other kind keeps the length.
  let length = match kind {
    0 => image.length() * 2 / 3
    1 => smaller(100, image.length())
    _ => image.length()
  }
  let bytes : Array[Byte] = Array::make(length, b'\x00')
  for i in 0..<length {
    bytes[i] = image[i]
  }
  match kind {
    0 | 1 => ()
    2 =>
      // The header page's first half zeroed.
      for i in 0..<smaller(100, length) {
        bytes[i] = b'\x00'
      }
    3 =>
      // A page header claiming an impossible cell area.
      if length > 2 * 512 {
        let start = 512
        bytes[start + 3] = b'\xff'
        bytes[start + 4] = b'\xff'
      }
    4 =>
      // One byte flipped in the middle of the file.
      if length > 0 {
        let at = rng.below(length)
        bytes[at] = bytes[at] ^ b'\x01'
      }
    5 =>
      // Header claiming a page count the file cannot hold.
      for i in 0..<4 {
        bytes[28 + i] = b'\x7f'
      }
    6 =>
      // Freeblock chain pointed at a nonsense offset.
      for page in 1..<=smaller(4, length / 512) {
        let offset = (page - 1) * 512 + 1
        if offset + 1 < length {
          bytes[offset] = b'\xff'
          bytes[offset + 1] = b'\xff'
        }
      }
    _ => {
      // A whole page of zeroes in the middle of the file.
      let page = 1 + rng.below(larger(1, length / 512))
      let start = (page - 1) * 512
      for i in 0..<512 {
        if start + i < length {
          bytes[start + i] = b'\x00'
        }
      }
    }
  }
  Bytes::from_array(bytes)
}

///|
fn analyze_once(name : String, image : Bytes) -> String? {
  let options = @core.AnalyzeOptions::new(name)
  options.no_timestamp = true
  let report = @core.analyze(@core.BytesSource::from_bytes(image), options) catch {
    _ => return None
  }
  Some(@report.render(report, true))
}

///|
/// Mutate every image in `directory` in `kinds` ways each and analyze the result
/// twice. Exit 0 only when every mutant either failed cleanly or produced the
/// same report twice.
pub async fn fuzz_directory(directory : String, kinds : Int32) -> Int32 {
  let entries = @fs.readdir(directory, sort=true)
  let mut images = 0
  let mut mutants = 0
  let mut recovered = 0
  let mut rejected = 0
  let mut failed = 0
  println("db\tmutant\tkind\toutcome")
  for name in entries {
    guard name.has_suffix(".db") else { continue }
    if images >= 6 {
      break
    }
    let image = @fs.read_binary("\{directory}/\{name}") catch { _ => continue }
    images += 1
    for kind in 0..<kinds {
      let rng : Lcg = {
        state: (images * 7919 + kind * 104729).reinterpret_as_uint(),
      }
      let mutant = mutated(image, kind, rng)
      mutants += 1
      let first = analyze_once(name, mutant)
      match first {
        None => {
          rejected += 1
          println("\{name}\t\{kind}\t\{kind}\trejected")
        }
        Some(rendered) => {
          // Same bytes in, same bytes out — even for a torn image.
          let second = analyze_once(name, mutant)
          match second {
            Some(again) =>
              if again == rendered {
                recovered += 1
                println("\{name}\t\{kind}\t\{kind}\tanalyzed")
              } else {
                failed += 1
                println("\{name}\t\{kind}\t\{kind}\tnondeterministic")
                log_error(
                  name,
                  "Format",
                  "mutant \{kind} rendered twice differently",
                  None,
                  None,
                )
              }
            None => {
              failed += 1
              println("\{name}\t\{kind}\t\{kind}\tsecond-run-failed")
              log_error(
                name,
                "Format",
                "mutant \{kind} analyzed once and then failed",
                None,
                None,
              )
            }
          }
        }
      }
    }
  }
  if images == 0 {
    log_error("", "Input", "no images in \{directory}", None, None)
    return 1
  }
  println(
    "images = \{images}, mutants = \{mutants}, analyzed = \{recovered}, rejected = \{rejected}, failed = \{failed}",
  )
  if failed != 0 {
    1
  } else {
    0
  }
}
