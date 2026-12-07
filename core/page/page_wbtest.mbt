/// Whitebox tests for the page-size field and the encoding field.

///|
test "page size 1 means 65536" {
  assert_eq(page_size_of(1), 65536)
}

///|
test "page size accepts the powers of two the format allows" {
  assert_eq(page_size_of(512), 512)
  assert_eq(page_size_of(4096), 4096)
  assert_eq(page_size_of(65536), 65536)
}

///|
test "page size rejects a value that is not a power of two" {
  let rejected = try {
    let _ = page_size_of(1000)
    false
  } catch {
    _ => true
  }
  assert_true(rejected)
}

///|
test "encoding field maps 1 2 3" {
  assert_eq(text_encoding_of(1), Utf8)
  assert_eq(text_encoding_of(2), Utf16Le)
  assert_eq(text_encoding_of(3), Utf16Be)
}

///|
test "unknown encodings report their own error" {
  guard (Ok(text_encoding_of(4)) catch { e => Err(e) })
    is Err(BadTextEncoding(4)) else {
    fail("unknown encoding was mislabeled")
  }
}

///|
fn freeblock_page(next : Byte) -> Page {
  {
    id: 2,
    usable_size: 512,
    bytes: Bytes::makei(512, i => {
      match i {
        0 => b'\x0d'
        2 => b'\x64'
        4 => b'\x01'
        6 => b'\x40'
        9 => b'\xa0'
        100 => next
        101 => b'\x8c'
        103 => b'\x08'
        143 => b'\x04'
        _ => b'\x00'
      }
    }),
  }
}

///|
test "free regions follow both blocks and exclude pointer and cell bytes" {
  assert_eq(free_regions(freeblock_page(b'\x00')), [
    { start: 10, len: 54, },
    { start: 100, len: 8, },
    { start: 140, len: 4, },
  ])
  guard (Ok(free_regions(freeblock_page(b'\x02'))) catch { e => Err(e) })
    is Err(BadFreeblock(652)) else {
    fail("out-of-page freeblock was accepted")
  }
}

///|
test "the page-one header and 65536 sentinel keep metadata out of free ranges" {
  let page : Page = {
    id: 1,
    bytes: Bytes::makei(65536, i => if i == 100 { b'\x0d' } else { b'\x00' }),
    usable_size: 65536,
  }
  assert_eq(free_regions(page), [{ start: 108, len: 65428, }])
}

///|
test "the allocation map tracks independent references and checks page numbers" {
  let map : PageMap = { count: 5, bits: FixedArray::make(2, b'\x00'), }
  map.mark(4, Referenced)
  map.mark(5, Free)
  map.mark(4, Free)
  assert_eq(map.allocation(1), Unreferenced)
  assert_eq(map.allocation(4), Conflicting)
  assert_eq(map.allocation(5), Free)
  guard (Ok(map.allocation(0)) catch { e => Err(e) })
    is Err(PageOutOfRange(0L, 5)) else {
    fail("page zero was accepted")
  }
}

///|
/// `Truncated` reports available-then-required, the contract the enum documents.
/// A short read used to report the offset in the first slot, so a diagnostic
/// read like a byte count.
test "a short read reports available bytes then required bytes" {
  let short = Bytes::make(2, b'\x00')
  guard (Ok(read_u32(short.exact_view(), 0)) catch { e => Err(e) })
    is Err(Truncated(2, 4)) else {
    fail("expected Truncated(available, required)")
  }
  guard (Ok(read_u32(short.exact_view(), 3)) catch { e => Err(e) })
    is Err(Truncated(0, 4)) else {
    fail("a read past the end has no bytes available")
  }
}
