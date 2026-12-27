import std/unittest
import terminex/termsnapshots

type TwoLineHistory = object
  capacity: int
  lines: seq[TerminexLine]

func initScrollback(_: typedesc[TwoLineHistory], capacity: int): TwoLineHistory =
  TwoLineHistory(capacity: min(max(capacity, 0), 2))

func len(history: TwoLineHistory): int =
  history.lines.len

iterator items(history: TwoLineHistory): TerminexLine =
  for line in history.lines:
    yield line

proc add(history: var TwoLineHistory, line: sink TerminexLine) =
  if history.capacity == 0:
    return
  if history.lines.len == history.capacity:
    history.lines.delete(0)
  history.lines.add(line)

proc clear(history: var TwoLineHistory) =
  history.lines.setLen(0)

suite "Owned terminal snapshots":
  test "skipped snapshots retain all history that fits the terminal capacity":
    let session = newCompactTerminalSession(columns = 12, rows = 2, maxScrollback = 3)
    var screen = session.copyScreen()
    let acknowledged = screen.info
    session.processOutput("one\r\ntwo\r\nthree\r\n")
    let skipped = session.captureScreenUpdate(acknowledged)
    session.processOutput("four\r\nfive\r\nsix\r\nseven")
    screen.applySnapshot(session.captureScreenUpdate(acknowledged))
    check skipped.info.scrollbackLinesAdded < screen.info.scrollbackLinesAdded
    check screen.plainText() == session.screen().plainText()
    check screen.scrollbackCount() == 3
    check screen.info == session.screenInfo()

  test "overlapping cumulative updates neither duplicate nor lose history":
    let session = newCompactTerminalSession(columns = 12, rows = 2, maxScrollback = 10)
    var screen = session.copyScreen()
    let acknowledged = screen.info
    session.processOutput("one\r\ntwo\r\nthree")
    screen.applySnapshot(session.captureScreenUpdate(acknowledged))
    let original = screen
    session.processOutput("\r\nfour\r\nfive")
    screen.applySnapshot(session.captureScreenUpdate(acknowledged))
    check screen.plainText() == session.screen().plainText()
    check original.plainText() == "one\ntwo\nthree"
    check screen.scrollbackCount() == session.screenInfo().scrollbackCount

  test "history reset and resize preserve coherent owned screen data":
    let session = newCompactTerminalSession(columns = 12, rows = 2, maxScrollback = 10)
    session.processOutput("old\r\none\r\ntwo")
    var screen = session.copyScreen()
    let acknowledged = screen.info
    session.clearScrollback()
    session.resize(15, 3)
    session.processOutput("\r\nwide: 界e\u0301")
    screen.applySnapshot(session.captureScreenUpdate(acknowledged))
    check screen.info == session.screenInfo()
    check screen.plainText() == session.screen().plainText()
    for row in 0 ..< screen.totalLineCount():
      check screen.lineAtAbsolute(row) == session.lineAtAbsolute(row)

  test "incremental snapshots preserve wrap widths in history and live rows":
    let session = newCompactTerminalSession(columns = 4, rows = 2, maxScrollback = 3)
    session.processOutput("abcdEFGHx")
    var screen = session.copyScreen()
    check screen.scrollbackCount() == 1
    for row in 0 ..< screen.totalLineCount():
      check screen.lineWrapWidthAtAbsolute(row) == session.lineWrapWidthAtAbsolute(row)
    check screen.lineWrapWidthAtAbsolute(0) == 4
    check screen.lineWrapWidthAtAbsolute(1) == 4
    let acknowledged = screen.info
    session.processOutput("\r\nyyyyZ")
    screen.applySnapshot(session.captureScreenUpdate(acknowledged))
    for row in 0 ..< screen.totalLineCount():
      check screen.lineWrapWidthAtAbsolute(row) == session.lineWrapWidthAtAbsolute(row)
    let beforeResize = screen.info
    session.resize(6, 2)
    screen.applySnapshot(session.captureScreenUpdate(beforeResize))
    for row in 0 ..< screen.totalLineCount():
      check screen.lineWrapWidthAtAbsolute(row) == session.lineWrapWidthAtAbsolute(row)

  test "screen transitions update an acknowledged history wrap without mutation":
    let session = newCompactTerminalSession(columns = 4, rows = 1, maxScrollback = 3)
    session.processOutput("abcdE")
    var screen = session.copyScreen()
    let original = screen
    check screen.lineWrapWidthAtAbsolute(0) == 4
    session.processOutput("\x1b[?1049h")
    let enter = session.captureScreenUpdate(screen.info)
    check enter.history.len == 0
    screen.applySnapshot(enter)
    check screen.lineWrapWidthAtAbsolute(0) == -1
    check original.lineWrapWidthAtAbsolute(0) == 4
    session.processOutput("\x1b[?1049l")
    screen.applySnapshot(session.captureScreenUpdate(screen.info))
    check screen.lineWrapWidthAtAbsolute(0) == 4
    session.resize(6, 1)
    let resized = session.captureScreenUpdate(screen.info)
    check resized.history.len == 0
    screen.applySnapshot(resized)
    check screen.lineWrapWidthAtAbsolute(0) == -1
    check original.lineWrapWidthAtAbsolute(0) == 4

  test "a changed acknowledged tail remains accurate after more history arrives":
    for transition in 0 .. 1:
      let session = newCompactTerminalSession(columns = 4, rows = 1, maxScrollback = 4)
      session.processOutput("abcdE")
      var screen = session.copyScreen()
      let acknowledged = screen.info
      check screen.lineWrapWidthAtAbsolute(0) == 4
      if transition == 0:
        session.processOutput("\x1b[?1049h1234Z")
      else:
        session.resize(6, 1)
        session.processOutput("123456")
      screen.applySnapshot(session.captureScreenUpdate(acknowledged))
      check session.screenInfo().scrollbackCount > 1
      for row in 0 ..< screen.totalLineCount():
        check screen.lineWrapWidthAtAbsolute(row) == session.lineWrapWidthAtAbsolute(
          row
        )
      check screen.lineWrapWidthAtAbsolute(0) == -1

  test "overlapping updates refresh metadata for already applied history":
    let session = newCompactTerminalSession(columns = 4, rows = 1, maxScrollback = 5)
    session.processOutput("abcdE")
    var screen = session.copyScreen()
    let acknowledged = screen.info
    session.processOutput("FGHI")
    screen.applySnapshot(session.captureScreenUpdate(acknowledged))
    check screen.lineWrapWidthAtAbsolute(1) == 4
    session.processOutput("\x1b[?1049h1234Z")
    screen.applySnapshot(session.captureScreenUpdate(acknowledged))
    for row in 0 ..< screen.totalLineCount():
      check screen.lineWrapWidthAtAbsolute(row) == session.lineWrapWidthAtAbsolute(row)
    check screen.lineWrapWidthAtAbsolute(1) == -1

  test "editing the alternate screen keeps the saved primary history wrap":
    let session = newCompactTerminalSession(columns = 4, rows = 1, maxScrollback = 3)
    session.processOutput("abcdE\x1b[?1049h\x1b[1L\x1b[?1049l")
    let screen = session.copyScreen()
    check screen.lineWrapWidthAtAbsolute(0) == 4

  test "resizing the alternate screen does not restore an obsolete history wrap":
    let session = newCompactTerminalSession(columns = 4, rows = 1, maxScrollback = 3)
    session.processOutput("abcdE\x1b[?1049h")
    session.resize(6, 1)
    session.processOutput("\x1b[?1049l")
    let screen = session.copyScreen()
    check screen.lineWrapWidthAtAbsolute(0) == -1

  test "snapshot updates without wrap metadata retain hard line defaults":
    let info = TerminexScreenInfo(
      columns: 4,
      rows: 1,
      scrollbackCount: 1,
      totalLineCount: 2,
      scrollbackLinesAdded: 1,
    )
    let update = TerminalScreenUpdate(
      info: info,
      maxScrollback: 3,
      history: @[newSeq[TerminexCell](4)],
      lines: @[newSeq[TerminexCell](4)],
    )
    var screen: TerminalScreenSnapshot
    screen.applySnapshot(update)
    check screen.lineWrapWidthAtAbsolute(0) == -1
    check screen.lineWrapWidthAtAbsolute(1) == -1

  test "manually constructed updates can omit screen metadata":
    let update =
      TerminalScreenUpdate(maxScrollback: 5, history: @[@[initTerminalCell("x")]])
    var screen: TerminalScreenSnapshot
    screen.applySnapshot(update)
    check screen.scrollbackCount() == 1
    check screen.lineAtAbsolute(0)[0].text == "x"
    check screen.lineWrapWidthAtAbsolute(0) == -1

  test "snapshots respect a custom scrollback's lower retained capacity":
    let session = newTerminalSession(
      TerminexScreen[TerminexCell, TerminexLine, TwoLineHistory],
      columns = 4,
      rows = 1,
      maxScrollback = 5,
    )
    session.processOutput("one\r\nabcdEFGHx")
    var screen = session.copyScreen()
    check screen.scrollbackCount() == 2
    let acknowledged = screen.info
    session.processOutput("yz12")
    screen.applySnapshot(session.captureScreenUpdate(acknowledged))
    check screen.scrollbackCount() == 2
    check screen.totalLineCount() == session.screenInfo().totalLineCount
    for row in 0 ..< screen.totalLineCount():
      check screen.lineAtAbsolute(row) == session.lineAtAbsolute(row)
      check screen.lineWrapWidthAtAbsolute(row) == session.lineWrapWidthAtAbsolute(row)

  test "unchanged history is excluded after acknowledgement":
    let session = newCompactTerminalSession(columns = 12, rows = 2, maxScrollback = 10)
    session.processOutput("one\r\ntwo\r\nthree")
    var screen = session.copyScreen()
    session.processOutput("\rupdated")
    let update = session.captureScreenUpdate(screen.info)
    check update.history.len == 0
    screen.applySnapshot(update)
    check screen.plainText() == session.screen().plainText()

  test "alternate screen output keeps primary history without displaying it":
    let session = newCompactTerminalSession(columns = 12, rows = 2, maxScrollback = 10)
    session.processOutput("one\r\ntwo\r\nthree")
    var screen = session.copyScreen()
    let primary = screen.plainText()
    session.processOutput("\x1b[?1049h")
    screen.applySnapshot(session.captureScreenUpdate(screen.info))
    check screen.alternateScreen
    check screen.plainText() == ""
    session.processOutput("alternate")
    screen.applySnapshot(session.captureScreenUpdate(screen.info))
    check screen.plainText() == "alternate"
    session.processOutput("\x1b[?1049l")
    screen.applySnapshot(session.captureScreenUpdate(screen.info))
    check screen.plainText() == primary

  test "ordinary synchronous sessions can capture snapshots without workers":
    let session = newTerminalSession(columns = 12, rows = 2)
    session.processOutput("single\r\nready\r\ndone")
    let copy = session.copyScreen()
    session.processOutput("\rchanged")
    check copy.plainText() == "single\nready\ndone"
    check copy.plainText() != session.screen().plainText()
