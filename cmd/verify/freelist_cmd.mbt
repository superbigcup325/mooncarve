// Freelist accounting: does the trunk/leaf walk agree with the file header?

///|
pub async fn freelist_directory(directory : String) -> Int32 {
  let entries = @fs.readdir(directory, sort=true)
  let mut databases = 0
  let mut disagreements = 0
  let mut problems = 0
  println("db\tpage_count\ttrunks\tleaves\twalked\theader\tverdict")
  for name in entries {
    guard name.strip_suffix(".db") is Some(_) else { continue }
    let image = @fs.read_binary("\{directory}/\{name}") catch {
      error => {
        log_error(
          name,
          "Input",
          "unreadable image: \{@debug.to_string(error)}",
          None,
          None,
        )
        problems += 1
        continue
      }
    }
    let database = @page.open_database(image) catch {
      error => {
        log_error(name, "Format", @debug.to_string(error), None, None)
        problems += 1
        continue
      }
    }
    let walk = @freelist.walk_freelist(database)
    databases += 1
    let walked = walk.trunks + walk.leaves
    let declared = database.header.freelist_count.reinterpret_as_int()
    let verdict = if walked == declared {
      "agrees"
    } else {
      disagreements += 1
      "mismatch"
    }
    println(
      "\{name}\t\{database.page_count}\t\{walk.trunks}\t\{walk.leaves}\t\{walked}\t\{declared}\t\{verdict}",
    )
    for issue in walk.diagnostics {
      log_error(name, "Format", @debug.to_string(issue), None, None)
    }
  }
  if databases == 0 {
    log_error("", "Input", "no database fixtures in \{directory}", None, None)
    return 1
  }
  println(
    "databases = \{databases}, header_disagreements = \{disagreements}, unreadable = \{problems}",
  )
  if disagreements != 0 || problems != 0 {
    1
  } else {
    0
  }
}
