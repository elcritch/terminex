import std/[asyncdispatch, monotimes, os, osproc, strutils, terminal, times, unittest]
import terminex
import terminex/[asyncSessions, selectorSessions]

when terminalSessionsSupported():
  const
    ChildMode = "TERMINEX_STDLIB_TEST_CHILD"
    TestVariable = "TERMINEX_STDLIB_TEST_VALUE"
    CloseFlood = "--terminex-close-flood"
    TestTimeout = initDuration(seconds = 10)

  type TestSession = typeof(newTerminalSession())

  proc spawnChild(mode: string): TestSession =
    let options = initTerminalSpawnOptions(
      shell = getAppFilename(),
      workingDirectory = getTempDir(),
      environment = [
        initTerminalEnvironmentVariable(ChildMode, mode),
        initTerminalEnvironmentVariable(TestVariable, "child-value"),
        initTerminalEnvironmentVariable("COLUMNS", ""),
        initTerminalEnvironmentVariable("LINES", ""),
      ],
    )
    spawnTerminalSession(options, columns = 80, rows = 24)

  proc child(mode: string) =
    if mode == "exchange":
      echo "ready ", getEnv(TestVariable)
      stdout.flushFile()
      let line = stdin.readLine()
      let size = terminalSize()
      echo "received ", line, " ", size.w, "x", size.h
      quit(7)
    if mode == "burst":
      for line in 0 ..< 1_500:
        echo line, " 0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ"
      echo "final child output"
      quit(9)
    while true:
      stdout.write(repeat('x', 16_384))
      stdout.flushFile()

  proc closeFloodingChild() =
    let session = spawnChild("flood")
    defer:
      session.close()
    let deadline = getMonoTime() + TestTimeout
    var read = 0
    while read == 0 and getMonoTime() < deadline:
      read = session.waitPoll(100).bytesRead
    doAssert read > 0
    # Leave the child alive and producing data while the transport closes.
    session.close()
    doAssert session.state() == tssClosed

  let mode = getEnv(ChildMode)
  if mode.len != 0:
    child(mode)
  if paramCount() == 1 and paramStr(1) == CloseFlood:
    closeFloodingChild()
    quit(0)

  suite "Standard-library terminal sessions":
    test "selector carries input, resize, output, and process exit":
      let session = spawnChild("exchange")
      defer:
        session.close()
      let deadline = getMonoTime() + TestTimeout
      while "ready child-value" notin session.screen.plainText() and
          getMonoTime() < deadline and session.running():
        discard session.waitPoll(100)
      require "ready child-value" in session.screen.plainText()

      session.resize(72, 18)
      session.write("ping\r")
      while session.running() and getMonoTime() < deadline:
        discard session.waitPoll(100)
      check session.state() == tssExited
      check session.exitCode() == 7
      check "received ping 72x18" in session.screen.plainText()

    test "async dispatcher keeps final output across bounded read batches":
      proc run() {.async.} =
        let session = spawnChild("burst")
        defer:
          session.close()
        session.readLimit = 16_384
        let deadline = getMonoTime() + TestTimeout
        var bytesRead = 0
        while session.running() and getMonoTime() < deadline:
          let polled = await session.pollAsync(100)
          bytesRead += polled.bytesRead
        check session.state() == tssExited
        check session.exitCode() == 9
        check bytesRead > 0
        check "final child output" in session.screen.plainText()

      waitFor run()

    test "async readiness can time out and re-arm before child output":
      proc run() {.async.} =
        let session = spawnChild("exchange")
        defer:
          session.close()
        let deadline = getMonoTime() + TestTimeout
        while "ready child-value" notin session.screen.plainText() and
            getMonoTime() < deadline and session.running():
          discard await session.pollAsync(100)
        require "ready child-value" in session.screen.plainText()

        var sawIdle = false
        while not sawIdle and getMonoTime() < deadline:
          let started = getMonoTime()
          let polled = await session.pollAsync(30)
          sawIdle =
            polled.bytesRead == 0 and
            getMonoTime() - started >= initDuration(milliseconds = 25)
        require sawIdle
        session.write("after-timeout\r")
        while session.running() and getMonoTime() < deadline:
          discard await session.pollAsync(100)
        check session.state() == tssExited
        check session.exitCode() == 7
        check "received after-timeout" in session.screen.plainText()

      waitFor run()

    test "closing a live output producer finishes in a separate process":
      let process =
        startProcess(getAppFilename(), args = [CloseFlood], options = {poParentStreams})
      defer:
        if process.running():
          process.kill()
          discard process.waitForExit()
        process.close()
      check process.waitForExit(15_000) == 0
