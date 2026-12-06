import terminex

when terminalSessionsSupported():
  import std/[asyncdispatch, monotimes, os, osproc, strutils, terminal, times, unittest]
  import terminex/[asyncSessions, selectorSessions]
  when defined(posix):
    import std/[tempfiles, termios]

  const
    TestVariable = "TERMINEX_STDLIB_TEST_VALUE"
    RunScenario = "--terminex-scenario"
    TestTimeout = initDuration(seconds = 10)

  type TestSession = typeof(newTerminalSession())

  when defined(posix):
    const
      InputGateVariable = "TERMINEX_STDLIB_TEST_INPUT_GATE"
      SilentInputLength = 256 * 1024

  proc spawnChild(
      mode: string, extraEnvironment: openArray[TerminexEnvironmentVariable] = []
  ): TestSession =
    let options = initTerminalSpawnOptions(
      command = mode,
      shell = getAppFilename(),
      workingDirectory = getTempDir(),
      environment =
        @[
          initTerminalEnvironmentVariable(TestVariable, "child-value"),
          initTerminalEnvironmentVariable("COLUMNS", ""),
          initTerminalEnvironmentVariable("LINES", ""),
        ] & @extraEnvironment,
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
      stderr.writeLine("final child stderr")
      quit(9)
    when defined(posix):
      if mode == "silent-input":
        var attributes: Termios
        let fd = stdin.getFileHandle()
        doAssert tcGetAttr(fd, addr attributes) == 0
        attributes.c_iflag = 0
        attributes.c_lflag = attributes.c_lflag and not (ECHO or ICANON)
        attributes.c_cc[VMIN] = '\1'
        attributes.c_cc[VTIME] = '\0'
        doAssert tcSetAttr(fd, TCSANOW, addr attributes) == 0
        echo "ready for silent input"
        stdout.flushFile()
        let gate = getEnv(InputGateVariable)
        let deadline = getMonoTime() + TestTimeout
        while not fileExists(gate) and getMonoTime() < deadline:
          sleep(1)
        doAssert fileExists(gate)
        var remaining = SilentInputLength
        var buffer: array[4096, char]
        while remaining > 0:
          let received = stdin.readBuffer(addr buffer[0], min(buffer.len, remaining))
          doAssert received > 0
          remaining -= received
        echo "received silent input"
        quit(0)
    when defined(windows):
      if mode == "closed-input":
        echo "output before input closed"
        quit(0)
    if mode == "flood":
      while true:
        stdout.write(repeat('x', 16_384))
        stdout.flushFile()
    quit(99)

  proc exchangeWithSelector() =
    let session = spawnChild("exchange")
    defer:
      session.close()
    let deadline = getMonoTime() + TestTimeout
    while "ready child-value" notin session.screen.plainText() and
        getMonoTime() < deadline and session.running():
      discard session.waitPoll(100)
    doAssert "ready child-value" in session.screen.plainText(), session.lastError()

    session.resize(72, 18)
    session.write("ping\r")
    while session.running() and getMonoTime() < deadline:
      discard session.waitPoll(100)
    doAssert session.state() == tssExited, session.lastError()
    doAssert session.exitCode() == 7
    doAssert "received ping 72x18" in session.screen.plainText(),
      session.screen.plainText()

  proc drainWithAsyncDispatch() {.async.} =
    let session = spawnChild("burst")
    defer:
      session.close()
    session.readLimit = 16_384
    let deadline = getMonoTime() + TestTimeout
    var bytesRead = 0
    while session.running() and getMonoTime() < deadline:
      let polled = await session.pollAsync(100)
      bytesRead += polled.bytesRead
    doAssert session.state() == tssExited, session.lastError()
    doAssert session.exitCode() == 9
    doAssert bytesRead > 0
    doAssert "final child output" in session.screen.plainText()
    doAssert "final child stderr" in session.screen.plainText()

  proc rearmAfterTimeout() {.async.} =
    let session = spawnChild("exchange")
    defer:
      session.close()
    let deadline = getMonoTime() + TestTimeout
    while "ready child-value" notin session.screen.plainText() and
        getMonoTime() < deadline and session.running():
      discard await session.pollAsync(100)
    doAssert "ready child-value" in session.screen.plainText(), session.lastError()

    var sawIdle = false
    while not sawIdle and getMonoTime() < deadline:
      let started = getMonoTime()
      let polled = await session.pollAsync(30)
      sawIdle =
        polled.bytesRead == 0 and
        getMonoTime() - started >= initDuration(milliseconds = 25)
    doAssert sawIdle, "idle timeout never returned"
    let pending = session.pollAsync(10_000)
    doAssert not pending.finished
    session.write("after-timeout\r")
    doAssert await withTimeout(pending, 3_000),
      "terminal progress did not wake the dispatcher"
    discard pending.read()
    while session.running() and getMonoTime() < deadline:
      discard await session.pollAsync(100)
    doAssert session.state() == tssExited, session.lastError()
    doAssert session.exitCode() == 7
    doAssert "received after-timeout" in session.screen.plainText()

  when defined(posix):
    proc queueInputDuringAsyncWait() {.async.} =
      let directory = createTempDir("terminex-input-", "")
      defer:
        removeDir(directory)
      let gate = directory / "read"
      let session = spawnChild(
        "silent-input", [initTerminalEnvironmentVariable(InputGateVariable, gate)]
      )
      defer:
        session.close()
      let deadline = getMonoTime() + TestTimeout
      while "ready for silent input" notin session.screen.plainText() and
          getMonoTime() < deadline and session.running():
        discard await session.pollAsync(100)
      doAssert "ready for silent input" in session.screen.plainText()

      let pending = session.pollAsync(10_000)
      doAssert not pending.finished
      session.write(repeat('x', SilentInputLength))
      doAssert session.pendingWriteBytes() > 0
      writeFile(gate, "")
      doAssert await withTimeout(pending, 3_000),
        "queued input did not wake the dispatcher"
      discard pending.read()
      while session.running() and getMonoTime() < deadline:
        discard await session.pollAsync(100)
      doAssert session.state() == tssExited, session.lastError()
      doAssert session.exitCode() == 0
      doAssert "received silent input" in session.screen.plainText()

  when defined(windows):
    proc runPowerShellCommand() =
      let session = spawnTerminalSession(
        initTerminalSpawnOptions(
          shell = "powershell.exe",
          command = "Write-Output ('terminex-length=' + (\"two words\").Length)",
        )
      )
      defer:
        session.close()
      let deadline = getMonoTime() + TestTimeout
      while session.running() and getMonoTime() < deadline:
        discard session.waitPoll(100)
      doAssert session.state() == tssExited, session.lastError()
      doAssert session.exitCode() == 0, session.screen.plainText()
      doAssert "terminex-length=9" in session.screen.plainText(),
        session.screen.plainText()

    proc writeAfterInputCloses() =
      let session = spawnChild("closed-input")
      defer:
        session.close()
      let deadline = getMonoTime() + TestTimeout
      var inputClosed: bool
      while not inputClosed and getMonoTime() < deadline:
        try:
          session.write("x")
        except TerminexSessionError as error:
          doAssert error.msg == "terminal input is closed", error.msg
          inputClosed = true
        if not inputClosed:
          sleep(1)
      doAssert inputClosed, "input writes continued succeeding after child exit"
      doAssert session.running(), "the session still has output to drain"
      doAssert not session.interrupt()
      while session.running() and getMonoTime() < deadline:
        discard session.waitPoll(100)
      doAssert session.state() == tssExited, session.lastError()
      doAssert session.exitCode() == 0
      doAssert "output before input closed" in session.screen.plainText()

  proc closeFloodingChild() =
    let session = spawnChild("flood")
    defer:
      session.close()
    session.readLimit = 16_384
    let deadline = getMonoTime() + TestTimeout
    var read = 0
    while read == 0 and getMonoTime() < deadline:
      read = session.waitPoll(100).bytesRead
    doAssert read > 0, session.lastError()
    # Leave the child alive and producing data while the transport closes.
    session.close()
    doAssert session.state() == tssClosed

  if paramCount() == 2:
    case paramStr(1)
    of "-lc":
      child(paramStr(2))
    of RunScenario:
      case paramStr(2)
      of "selector":
        exchangeWithSelector()
      of "async-drain":
        waitFor drainWithAsyncDispatch()
      of "async-timeout":
        waitFor rearmAfterTimeout()
      of "async-late-write":
        when defined(posix):
          waitFor queueInputDuringAsyncWait()
      of "powershell":
        when defined(windows):
          runPowerShellCommand()
      of "closed-input":
        when defined(windows):
          writeAfterInputCloses()
      of "close":
        closeFloodingChild()
      else:
        quit(99)
      quit(0)
    else:
      discard

  proc runIsolated(scenario: string) =
    # A transport bug can block in the native API itself. Bound each scenario
    # even when its in-process deadline cannot run.
    let process = startProcess(
      getAppFilename(), args = [RunScenario, scenario], options = {poParentStreams}
    )
    defer:
      if process.running():
        process.kill()
        discard process.waitForExit()
      process.close()
    check process.waitForExit(20_000) == 0

  suite "Standard-library terminal sessions":
    test "selector carries input, resize, output, and process exit":
      runIsolated("selector")

    test "async dispatcher drains final output before reporting exit":
      runIsolated("async-drain")

    test "async readiness can time out and re-arm before child output":
      runIsolated("async-timeout")

    when defined(posix):
      test "an idle async wait watches input queued after it begins":
        runIsolated("async-late-write")

    when defined(windows):
      test "PowerShell receives quoted command text":
        runIsolated("powershell")

      test "closed ConPTY input rejects writes before final output is drained":
        runIsolated("closed-input")

    test "closing a live output producer finishes":
      runIsolated("close")
