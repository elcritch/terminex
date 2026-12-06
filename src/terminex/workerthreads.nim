## Shared, application-lifetime execution for optional Sigils terminal sessions.
## All access and shutdown calls belong to the facade's owning thread.

import std/exitprocs
import sigils/threads

const terminexThreadBackend* {.strdefine.} =
  when defined(features.terminex.sigilsStdlib): "selector" else: "chronos"

when terminexThreadBackend == "selector":
  import sigils/threadSelectors
  type TerminalWorkerThreadPtr* = SigilSelectorThreadPtr
elif terminexThreadBackend == "chronos":
  import sigils/threadChronos
  type TerminalWorkerThreadPtr* = SigilChronosThreadPtr
else:
  {.error: "terminexThreadBackend must be 'selector' or 'chronos'".}

var
  dispatcher {.threadvar.}: TerminalWorkerThreadPtr
  exitRegistered {.threadvar.}: bool

proc shutdownTerminalWorkers*() {.noconv.} =
  ## Stop and join the calling thread's shared terminal dispatcher. Repeated
  ## calls are harmless. Close sessions first and discard their facades before
  ## shutdown; new sessions may create a fresh dispatcher afterward.
  if not dispatcher.isNil:
    try:
      dispatcher.stop(immediate = true)
    finally:
      try:
        dispatcher.join()
        when terminexThreadBackend == "selector":
          dispatcher.closeSelectorThread()
      finally:
        dispatcher = nil

type TerminalWorkerLifetime* = object
  ## Module guard for applications whose own globals outlive Terminex. Declare
  ## it after those globals so worker tasks finish before their dependencies.

proc `=destroy`(lifetime: TerminalWorkerLifetime) {.raises: [].} =
  try:
    shutdownTerminalWorkers()
  except Exception:
    discard

proc terminalWorkerThread*(): TerminalWorkerThreadPtr =
  ## Borrow the calling thread's shared PTY dispatcher. It sleeps on readiness
  ## while idle and is independent of Sigils' general worker pool.
  startLocalThreadDefault()
  if dispatcher.isNil:
    when terminexThreadBackend == "selector":
      dispatcher = newSigilSelectorThread()
    else:
      dispatcher = newSigilChronosThread()
    dispatcher.start()
  if not exitRegistered:
    addExitProc(shutdownTerminalWorkers)
    exitRegistered = true
  dispatcher

var workerLifetime {.used.}: TerminalWorkerLifetime
