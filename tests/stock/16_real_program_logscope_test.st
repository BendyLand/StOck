import std.test.*

// End-to-end checks for examples/logscope.st — a ~430 line real-world StOck program
// (CLI parsing, streaming file IO with defer, Regex, DateTime, Map/MutableMap/ArrayBuffer,
// enums + case classes + pattern matching, sorting, and formatted table output).

def stockExe(): String =
	val cwd = assertOk(Sys.cwd)
	val candidate = Path.join(cwd, "stock")
	if Fs.exists(candidate) then candidate else assertOk(Sys.exePath)

def logscope(args: List[String]): ProcessResult =
	val cwd = assertOk(Sys.cwd)
	val script = Path.join(cwd, "examples/logscope.st")
	assertOk(Process.run(List(stockExe(), script).concat(args)))

def sampleLog(): String = Path.join(assertOk(Sys.cwd), "examples/logscope_sample.log")

@test("text report: level breakdown, component latency percentiles, and top messages")
def testTextReport(): Unit =
	val res = logscope(List(sampleLog()))
	assertEq(res.exitCode, 0, res.stderr)
	val out = res.stdout
	assertTrue(out.contains("entries analysed: 15 (malformed: 3)"), out)
	assertTrue(out.contains("time range:       2026-12-01T10:15:02.000Z .. 2026-12-01T10:17:45.000Z"), out)
	assertTrue(out.contains("  INFO       8  53.3%  ##############################"), out)
	assertTrue(out.contains("  ERROR      3  20.0%"), out)
	// p50 / p95 / p99 / max per component (2s latency is normalised to 2000 ms)
	assertTrue(out.contains("  api              6       2     61   2000   2000   2000"), out)
	assertTrue(out.contains("  auth             6       1     17    123    123    123"), out)
	assertTrue(out.contains("  [api] upstream timeout                       2"), out)
	assertTrue(out.contains("Distinct client IPs: 5"), out)
	assertTrue(out.contains("  2026-12-01 10:16     6  ########################################"), out)

@test("malformed lines are reported with file:line and a reason")
def testMalformedReport(): Unit =
	val res = logscope(List(sampleLog()))
	val out = res.stdout
	assertTrue(out.contains("Malformed lines (3)"), out)
	assertTrue(out.contains("logscope_sample.log:12: does not match '<time> <LEVEL> [component] ...'"), out)
	assertTrue(out.contains("logscope_sample.log:14: unknown level 'NOTICE'"), out)
	assertTrue(out.contains("logscope_sample.log:15: bad timestamp '2026-13-45T99:00:00Z'"), out)
	val quiet = logscope(List("--quiet-malformed", sampleLog()))
	assertFalse(quiet.stdout.contains("Malformed lines"))

@test("CSV output with filters, quoting, and stdin input")
def testCsvAndFilters(): Unit =
	val res = logscope(List("--format", "csv", "--min-level", "warn", sampleLog()))
	assertEq(res.exitCode, 0, res.stderr)
	val rows = res.stdout.trim.lines
	assertEq(rows.head, "timestamp,level,component,latency_ms,user,message")
	assertEq(rows.length, 7)
	assertEq(rows.last, "2026-12-01T10:17:30.000Z,FATAL,db,,,\"replica lag exceeded, failing over\"")

	val since = logscope(List("--format", "csv", "--component", "api", "--since", "2026-12-01T10:16:10Z", sampleLog()))
	assertEq(since.stdout.trim.lines.length, 5)

	// `-` reads the log from standard input
	val text = assertOk(Fs.readString(sampleLog()))
	val piped = assertOk(Process.run(
		List(stockExe(), Path.join(assertOk(Sys.cwd), "examples/logscope.st"), "--format", "csv", "--component", "auth", "-"),
		stdin = text
	))
	assertEq(piped.exitCode, 0, piped.stderr)
	assertEq(piped.stdout.trim.lines.length, 7)

@test("exit codes: usage errors and missing files exit 2, --fail-on-error exits 1")
def testExitCodes(): Unit =
	val badFlag = logscope(List("--top", "zero", sampleLog()))
	assertEq(badFlag.exitCode, 2)
	assertTrue(badFlag.stderr.contains("--top expects a positive integer"), badFlag.stderr)

	val missing = logscope(List("/definitely/not/here.log"))
	assertEq(missing.exitCode, 2)
	assertTrue(missing.stderr.contains("NotFound"), missing.stderr)

	val noInput = logscope(Nil)
	assertEq(noInput.exitCode, 2)
	assertTrue(noInput.stderr.contains("usage: logscope"), noInput.stderr)

	val strict = logscope(List("--fail-on-error", "--quiet-malformed", sampleLog()))
	assertEq(strict.exitCode, 1)
	val clean = logscope(List("--fail-on-error", "--component", "auth", "--min-level", "info", "--since", "2026-12-01T10:17:00Z", sampleLog()))
	assertEq(clean.exitCode, 0, clean.stdout)

@test("streams a 6,000 line log (several read buffers) without dropping or merging lines")
def testLargeInput(): Unit =
	val tmp = assertOk(Fs.createTempDir("logscope-large-"))
	defer Fs.removeAll(tmp)
	val path = Path.join(tmp, "big.log")
	val sb = StringBuilder()
	for i <- 0 until 6000 do
		val hour = (9 + i / 3600).toString.padLeft(2, '0')
		val minute = ((i / 60) % 60).toString.padLeft(2, '0')
		val second = (i % 60).toString.padLeft(2, '0')
		val level = if i % 10 == 0 then "ERROR" else "INFO"
		sb.append(s"2026-12-02T$hour:$minute:${second}Z $level [svc${i % 3}] user=u${i % 7} latency=${i % 500}ms msg=\"op ${i % 4}\"\n")
	assertOk(Fs.writeString(path, sb.toString))
	val res = logscope(List("--format", "csv", path))
	assertEq(res.exitCode, 0, res.stderr)
	val rows = res.stdout.trim.lines
	assertEq(rows.length, 6001)
	assertEq(rows.last, "2026-12-02T10:39:59.000Z,INFO,svc2,499,u0,op 3")
