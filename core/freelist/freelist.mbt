/// The freelist: a chain of trunk pages, each listing the leaf pages it owns.
///
/// A trunk page is `[next trunk : u32][leaf count : u32][leaf page ids : u32×n]`
/// at the start of the page; a leaf page holds nothing but its own old content.
/// Trunk pages in the chain are themselves free, so the header's `freelist_count`
/// counts both roles and the walk has to account for both.

///|
#derive(@debug.Debug)
pub(all) enum FreelistIssue {
  /// The trunk page number is outside the file or the page could not be read.
  InvalidTrunk(@page.PageError)
  /// The same trunk page appears twice: the chain has a cycle.
  RepeatedTrunk(Int32)
  /// The declared leaf count exceeds what the page can hold: declared, capacity.
  BadLeafCount(UInt32, Int32)
  /// A leaf page id is outside the file, or names page 1: id, page count.
  BadLeafPage(UInt32, Int32)
  /// A trunk page id names page 1, which is never free: id, page count.
  BadTrunkPage(UInt32, Int32)
  /// A page is listed as a leaf twice.
  RepeatedLeaf(Int32)
  /// The walk found a different number of pages than the header claims.
  DeclaredCount(Int32, Int32)
}

///|
#derive(Eq, @debug.Debug)
pub(all) enum FreelistRole {
  Trunk
  Leaf
}

///|
#derive(Eq, @debug.Debug)
pub(all) struct FreelistEntry {
  page : Int32
  role : FreelistRole
}

///|
pub(all) struct FreelistWalk {
  /// Trunks in chain order, then leaves in the order they were listed.
  pages : Array[FreelistEntry]
  trunks : Int32
  leaves : Int32
  diagnostics : Array[FreelistIssue]
}

///|
/// Walk the whole chain. A broken link stops that branch and records a
/// diagnostic; it never aborts the scan, because a damaged trunk is exactly the
/// case this tool exists for.
pub fn walk_freelist(database : @page.Database) -> FreelistWalk {
  let pages : Array[FreelistEntry] = []
  let diagnostics : Array[FreelistIssue] = []
  let trunks : Set[Int32] = Set([])
  let leaves : Set[Int32] = Set([])
  let capacity = (
      database.header.page_size - database.header.reserved_bytes - 8
    ) /
    4
  let mut next = database.header.freelist_trunk
  while next != 0U {
    // Page 1 holds sqlite_schema and is always allocated. SQLite never frees it,
    // so a chain that starts or continues at page 1 is damaged, and reading the
    // schema page as a trunk would invent leaves out of its cell bytes.
    if next == 1U {
      diagnostics.push(BadTrunkPage(next, database.page_count))
      break
    }
    let trunk = next
    let page = database.page(trunk.to_int64()) catch {
      error => {
        diagnostics.push(InvalidTrunk(error))
        break
      }
    }
    if trunks.contains(page.id) {
      diagnostics.push(RepeatedTrunk(page.id))
      break
    }
    trunks.insert(page.id)
    let bytes = page.usable_bytes() catch {
      error => {
        diagnostics.push(InvalidTrunk(error))
        break
      }
    }
    let continuation = @page.read_u32(bytes, 0) catch {
      error => {
        diagnostics.push(InvalidTrunk(error))
        break
      }
    }
    let declared = @page.read_u32(bytes, 4) catch {
      error => {
        diagnostics.push(InvalidTrunk(error))
        break
      }
    }
    if declared > capacity.reinterpret_as_uint() {
      diagnostics.push(BadLeafCount(declared, capacity))
      break
    }
    pages.push({ page: page.id, role: Trunk, })
    for slot in 0..<declared.reinterpret_as_int() {
      let leaf = @page.read_u32(bytes, 8 + 4 * slot) catch {
        error => {
          diagnostics.push(InvalidTrunk(error))
          break
        }
      }
      // Page 1 is the schema root and is never on the freelist: listing it makes
      // the carver read live schema cells as freed-page rows, which then leave
      // the report as deletions under an unrelated table's name.
      if leaf < 2U || leaf > database.page_count.reinterpret_as_uint() {
        diagnostics.push(BadLeafPage(leaf, database.page_count))
        continue
      }
      let id = leaf.reinterpret_as_int()
      if leaves.contains(id) || trunks.contains(id) {
        diagnostics.push(RepeatedLeaf(id))
        continue
      }
      leaves.insert(id)
      pages.push({ page: id, role: Leaf, })
    }
    next = continuation
  }
  let found = pages.length()
  let declared = database.header.freelist_count.reinterpret_as_int()
  if found != declared {
    diagnostics.push(DeclaredCount(found, declared))
  }
  { pages, trunks: trunks.length(), leaves: leaves.length(), diagnostics, }
}

///|
/// Free pages that are not reachable from the chain but are also not referenced
/// by any b-tree or overflow page: they are the residue a damaged file leaves
/// behind. Counted, not carved, in this milestone.
pub fn unreachable_pages(
  database : @page.Database,
  referenced : Set[Int32],
) -> Int32 {
  let free : Set[Int32] = Set([])
  for entry in walk_freelist(database).pages {
    free.insert(entry.page)
  }
  let mut count = 0
  for id in 2..<=database.page_count {
    if free.contains(id) || referenced.contains(id) {
      continue
    }
    if database.special_page_kind(id) is Some(_) {
      continue
    }
    count += 1
  }
  count
}
