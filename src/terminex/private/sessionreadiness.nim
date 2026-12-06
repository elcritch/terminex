## Shared readiness rules for the two standard-library adapters.

import ../termsessions

const ClosedOutputPollMilliseconds* = 10

proc waitingForProgress*[Cell, Line, Scrollback](
    session: TerminexSession[Cell, Line, Scrollback],
    polled: TerminexPollResult,
    previousPending: int,
): bool =
  session.running() and polled.bytesRead == 0 and not polled.screenChanged and
    not polled.readPaused and session.pendingWriteBytes() == previousPending

when defined(windows) and compileOption("threads"):
  import std/importutils
  import ./conpty

  proc windowsTransport*[Cell, Line, Scrollback](
      session: TerminexSession[Cell, Line, Scrollback]
  ): WindowsTerminal =
    privateAccess(typeof(session[]))
    session.xConsole
