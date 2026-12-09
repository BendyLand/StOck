import std.concurrent.{Task, Future, Channel, Poll}
import std.sync.{Mutex, AtomicInt}
import std.signal.Signal
import std.process.Process
import std.fs.Fs
import std.os.Sys
import std.time.Time
import std.net.Net

case class WorkItem(id: Int, label: String, values: List[Int])
case class WorkSummary(id: Int, tag: String, total: Int)

enum JobStatus:
  case Done(summary: WorkSummary)
  case Skipped(reason: String)

object FactorConfig:
  val multiplier: Int = 7
  def compute(xs: List[Int]): Int =
    xs.foldLeft(0)((acc, x) => acc + x * multiplier)

@test def testTasksFuturesAndDeepMarshaling(): Unit =
  val item = WorkItem(42, "alpha", List(1, 2, 3, 4))
  val f1 = Task.spawn(() => {
    val score = FactorConfig.compute(item.values)
    JobStatus.Done(WorkSummary(item.id, item.label.toUpper, score))
  })

  val res1 = f1.await()
  assertTrue(f1.isDone)
  res1 match
    case JobStatus.Done(s) =>
      assertEq(s.id, 42)
      assertEq(s.tag, "ALPHA")
      assertEq(s.total, 70)
    case JobStatus.Skipped(_) =>
      fail("expected JobStatus.Done")

  val pre = Future.resolved(99)
  assertTrue(pre.isDone)
  assertEq(pre.poll(), Some(99))
  assertEq(pre.awaitResult(), Ok(99))

  val batch = List(10, 20, 30, 40).map(n => Task.spawn(() => n * n + 1))
  assertEq(Task.all(batch), List(101, 401, 901, 1601))

  val slow = Task.spawn(() => {
    Time.sleep(80)
    "slow"
  })
  assertEq(slow.awaitTimeout(5), None)
  val fast = Task.spawn(() => "fast")
  Task.firstCompleted(List(slow, fast), 2000) match
    case Some((idx, winner)) =>
      assertEq(idx, 1)
      assertEq(winner, "fast")
    case None =>
      fail("expected fast future to finish")
  assertEq(slow.await(), "slow")

@test def testParMapAndAtomicMutexContention(): Unit =
  val inputs = (1 to 120).toList
  val squares = Task.parMap(inputs, x => WorkSummary(x, s"item-$x", x * x), 4)
  assertEq(squares.length, 120)
  assertEq(squares(0), WorkSummary(1, "item-1", 1))
  assertEq(squares(59), WorkSummary(60, "item-60", 3600))
  assertEq(squares(119), WorkSummary(120, "item-120", 14400))

  val atomicSum = AtomicInt(0)
  val casWins = AtomicInt(0)
  val mtx = Mutex()
  val lockedCount = AtomicInt(0)

  val workers = (1 to 6).toList.map(w => Task.spawn(() => {
    var i = 0
    while i < 200 do
      val _ = atomicSum.addAndGet(w)
      if i == 50 then
        if casWins.compareAndSwap(0, w) then
          val _ = atomicSum.addAndGet(1000)
      mtx.withLock(() => {
        val cur = lockedCount.get()
        lockedCount.set(cur + 1)
      })
      i = i + 1
    w
  }))

  assertEq(Task.all(workers), List(1, 2, 3, 4, 5, 6))
  // (1+2+3+4+5+6) * 200 + 1000 = 21 * 200 + 1000 = 5200
  assertEq(atomicSum.get(), 5200)
  assertTrue(casWins.get() >= 1 && casWins.get() <= 6)
  assertEq(lockedCount.get(), 1200)

  Task.parForeach((1 to 50).toList, n => { val _ = atomicSum.addAndGet(n) }, 4)
  // 5200 + 1275 = 6475
  assertEq(atomicSum.value, 6475)

@test def testChannelsBoundedRendezvousForLoopAndSelect(): Unit =
  // 1. Unbounded MPMC + `for msg <- ch` streaming comprehension
  val unb = Channel.unbounded[Int]()
  val p1 = Task.spawn(() => {
    for x <- 1 to 25 do
      val _ = unb.send(x)
    25
  })
  val p2 = Task.spawn(() => {
    for x <- 26 to 50 do
      val _ = unb.send(x)
    25
  })
  val _ = Task.spawn(() => {
    val _ = p1.await()
    val _ = p2.await()
    unb.close()
  })

  var total = 0
  var count = 0
  for msg <- unb do
    total = total + msg
    count = count + 1
  assertEq(count, 50)
  assertEq(total, 1275)
  assertTrue(unb.isClosed)
  assertEq(unb.recv(), None)
  assertTrue(unb.send(999).isErr)

  // 2. Bounded channel backpressure
  val bch = Channel.bounded[String](2)
  assertEq(bch.capacity, 2)
  assertTrue(bch.trySend("m1"))
  assertTrue(bch.trySend("m2"))
  assertFalse(bch.trySend("m3"))
  val blockedSender = Task.spawn(() => {
    val ok1 = bch.send("m3").isOk
    val ok2 = bch.send("m4").isOk
    bch.close()
    ok1 && ok2
  })
  Time.sleep(10)
  val collected = (for s <- bch yield s.toUpper)
  assertTrue(blockedSender.await())
  assertEq(collected, List("M1", "M2", "M3", "M4"))

  // 3. Zero-capacity synchronous rendezvous channel
  val rdv = Channel.rendezvous[WorkSummary]()
  assertEq(rdv.capacity, 0)
  assertFalse(rdv.trySend(WorkSummary(0, "no-receiver", 0)))
  val rdvSender = Task.spawn(() => {
    val r = rdv.send(WorkSummary(7, "handoff", 777))
    rdv.close()
    r.isOk
  })
  assertEq(rdv.recv(), Some(WorkSummary(7, "handoff", 777)))
  assertTrue(rdvSender.await())
  assertEq(rdv.recv(), None)

  // 4. Multi-channel `Channel.select`
  val c0 = Channel[String](4)
  val c1 = Channel[String](4)
  val c2 = Channel[String](4)
  val _ = Task.spawn(() => {
    Time.sleep(5)
    val _ = c1.send("from-1")
    val _ = c2.send("from-2")
    val _ = c0.send("from-0")
    c0.close()
    c1.close()
    c2.close()
  })

  var seen = Set[String]()
  var loopGuard = 0
  while loopGuard < 10 do
    loopGuard = loopGuard + 1
    Channel.select(List(c0, c1, c2), 2000) match
      case Some((idx, payload)) =>
        seen = seen.incl(s"$idx:$payload")
      case None =>
        loopGuard = 100
  assertEq(seen, Set("0:from-0", "1:from-1", "2:from-2"))

@test def testNonBlockingChattyChildProcessCommunicateAndPoll(): Unit =
  if Sys.os() != "windows" then
    // Generates ~240 KiB on BOTH stdout and stderr simultaneously (>64 KiB pipe buffer -> would deadlock sequential blocking reads)
    val script = "in_line=$(cat); i=0; while [ $i -lt 3000 ]; do printf 'OUT-%04d-xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx\\n' $i; printf 'ERR-%04d-yyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyy\\n' $i >&2; i=$((i+1)); done; printf 'STDIN=%s\\n' \"$in_line\""

    // 1. High-level `cp.communicate(stdin, timeoutMs)`
    val cp1 = Process.spawn(List("sh", "-c", script)).unwrap()
    val res1 = cp1.communicate("ping-from-parent", 15000).unwrap()
    assertEq(res1.exitCode, 0)
    assertTrue(res1.stdout.length >= 240000)
    assertTrue(res1.stderr.length >= 240000)
    assertTrue(res1.stdout.contains("OUT-0000-"))
    assertTrue(res1.stdout.contains("OUT-2999-"))
    assertTrue(res1.stdout.contains("STDIN=ping-from-parent"))
    assertTrue(res1.stderr.contains("ERR-0000-"))
    assertTrue(res1.stderr.contains("ERR-2999-"))

    // 2. Explicit `Poll.readable` event loop multiplexing `cp.stdout` and `cp.stderr`
    val cp2 = Process.spawn(List("sh", "-c", script)).unwrap()
    val _ = cp2.stdin.writeLine("event-loop-input").unwrap()
    val _ = cp2.stdin.close().unwrap()

    val outSb = StringBuilder()
    val errSb = StringBuilder()
    while !cp2.stdout.isClosed || !cp2.stderr.isClosed do
      val ready = Poll.readable(List(cp2.stdout, cp2.stderr), 5000).unwrap()
      for idx <- ready do
        if idx == 0 && !cp2.stdout.isClosed then
          val chunk = cp2.stdout.readAvailableString(16384).unwrap()
          if chunk.isEmpty && cp2.stdout.isEof then
            val _ = cp2.stdout.close()
          else
            val _ = outSb.append(chunk)
        else if idx == 1 && !cp2.stderr.isClosed then
          val chunk = cp2.stderr.readAvailableString(16384).unwrap()
          if chunk.isEmpty && cp2.stderr.isEof then
            val _ = cp2.stderr.close()
          else
            val _ = errSb.append(chunk)

    val code2 = cp2.wait().unwrap()
    assertEq(code2, 0)
    val fullOut = outSb.toString()
    val fullErr = errSb.toString()
    assertTrue(fullOut.length >= 240000)
    assertTrue(fullErr.length >= 240000)
    assertTrue(fullOut.contains("STDIN=event-loop-input"))
    assertTrue(fullErr.contains("ERR-2999-"))

@test def testPollReadableWithTcpSockets(): Unit =
  val listener = Net.listen("127.0.0.1", 0).unwrap()
  defer { val _ = listener.close() }
  val port = listener.localPort

  // Before any client connects, 0ms poll reports no ready handles
  assertEq(Poll.readable(List(listener), 0).unwrap(), List())

  val writerTask = Task.spawn(() => {
    val client = Net.connect("127.0.0.1", port, 3000).unwrap()
    val _ = client.writeLine("hello-from-polled-socket")
    val _ = client.close()
    true
  })

  val readyListen = Poll.readable(List(listener), 3000).unwrap()
  assertEq(readyListen, List(0))
  val serverConn = listener.accept().unwrap()
  defer { val _ = serverConn.close() }

  val readyRead = Poll.readable(List(serverConn), 3000).unwrap()
  assertEq(readyRead, List(0))
  assertEq(serverConn.readLine().unwrap(), Some("hello-from-polled-socket"))
  assertTrue(writerTask.await())

@test def testOsSignalCallbacksPollingAndChildGracefulCleanup(): Unit =
  if Sys.os() != "windows" then
    // 1. Safe-point callback via `Sys.onSignal` / `Signal.on`
    var caught = List[String]()
    val _ = Sys.onSignal("SIGUSR1", sig => {
      caught = caught ++ List(sig)
    }).unwrap()
    val _ = Signal.send(Sys.pid(), "SIGUSR1").unwrap()
    val _ = Signal.raise("USR1").unwrap()
    assertEq(caught, List("SIGUSR1", "SIGUSR1"))
    assertEq(Signal.count("SIGUSR1"), 2)
    val _ = Signal.reset("SIGUSR1").unwrap()

    // 2. Synchronous trap + `Signal.poll` / `Signal.wait`
    val _ = Signal.trap(List("SIGUSR1", "SIGUSR2")).unwrap()
    assertEq(Signal.poll(), None)
    val _ = Task.spawn(() => {
      Time.sleep(15)
      val _ = Sys.sendSignal(Sys.pid(), "SIGUSR2")
    })
    assertEq(Signal.wait(2000), Some("SIGUSR2"))
    Signal.resetAll()

    // 3. End-to-end child StOck process trapping `SIGINT` and running `defer` cleanup before exit
    val exe = Sys.exePath().unwrap()
    val tmpDir = Fs.createTempDir("stock-sig-test-").unwrap()
    defer { val _ = Fs.removeAll(tmpDir) }
    val scriptPath = s"$tmpDir/worker_trap.st"
    val markerPath = s"$tmpDir/cleanup_marker.txt"

    val childCode = s"""
import std.fs.Fs
import std.os.Sys
import std.time.Time

@main def main(args: List[String]): Unit =
  defer {
    val _ = Fs.writeString("$markerPath", "defer-cleaned-after-sigint")
  }
  val _ = Sys.trapSignals(List("SIGINT", "SIGTERM")).unwrap()
  println("READY")
  var ticks = 0
  while !Sys.isInterrupted && ticks < 400 do
    Time.sleep(20)
    ticks = ticks + 1
"""
    val _ = Fs.writeString(scriptPath, childCode).unwrap()
    val child = Process.spawn(List(exe, scriptPath)).unwrap()
    val firstLine = child.stdout.readLine().unwrap()
    assertEq(firstLine, Some("READY"))

    val _ = child.sendSignal("SIGINT").unwrap()
    val exitRes = child.communicate("", 5000).unwrap()
    assertEq(exitRes.exitCode, 0)
    assertEq(Fs.readString(markerPath).unwrap(), "defer-cleaned-after-sigint")
