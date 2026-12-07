import std.test.*

// Runtime stack limits and compiler diagnostics, exercised through real `stock` child processes.

def stockExe(): String =
	val cwd = assertOk(Sys.cwd)
	val candidate = Path.join(cwd, "stock")
	if Fs.exists(candidate) then candidate else assertOk(Sys.exePath)

def runSource(dir: String, name: String, src: String): ProcessResult =
	val path = Path.join(dir, name)
	assertOk(Fs.writeString(path, src))
	assertOk(Process.run(List(stockExe(), path)))

def expectDiagnostic(dir: String, name: String, src: String, location: String, message: String): Unit =
	val res = runSource(dir, name, src)
	assertEq(res.exitCode, 1, s"$name: expected clean exit 1, got ${res.exitCode}; stderr=${res.stderr}")
	assertTrue(res.stderr.contains(s"$name:$location: "), s"$name: expected location '$location' in: ${res.stderr}")
	assertTrue(res.stderr.contains(message), s"$name: expected '$message' in: ${res.stderr}")
	// Every located diagnostic echoes the offending line with a caret underneath
	// (columns count a leading tab as 4, matching the lexer)
	assertTrue(res.stderr.contains(" | "), s"$name: expected a source excerpt in: ${res.stderr}")

@test("deep (100k frame) non-tail recursion runs on heap-allocated VM frames")
def testDeepRecursionSucceeds(): Unit =
	val tmp = assertOk(Fs.createTempDir("stock-deep-"))
	defer Fs.removeAll(tmp)
	val res = runSource(tmp, "deep.st", """def depth(n: Int): Int = if n == 0 then 0 else 1 + depth(n - 1)
def sumTo(n: Int): Int = if n == 0 then 0 else n + sumTo(n - 1)
println(depth(100000))
println(sumTo(50000))
""")
	assertEq(res.exitCode, 0, res.stderr)
	assertEq(res.stdout.trim.lines, List("100000", "1250025000"))

@test("runaway recursion fails with a clean StackOverflowError and collapsed backtrace")
def testRunawayRecursion(): Unit =
	val tmp = assertOk(Fs.createTempDir("stock-overflow-"))
	defer Fs.removeAll(tmp)
	val res = runSource(tmp, "forever.st", """def forever(n: Int): Int = 1 + forever(n + 1)
println("start")
println(forever(0))
""")
	assertEq(res.exitCode, 1, s"expected exit 1 (not a signal), got ${res.exitCode}")
	assertEq(res.stdout.trim, "start", "output produced before the overflow must be flushed")
	assertTrue(res.stderr.contains("StackOverflowError: maximum call depth of 200000 frames exceeded"), res.stderr)
	assertTrue(res.stderr.contains("at forever (recursed "), res.stderr)
	assertTrue(res.stderr.contains("at <top-level>"), res.stderr)

@test("STOCK_MAX_CALL_DEPTH lowers the limit and mutual recursion cycles are collapsed")
def testConfigurableDepthAndCycles(): Unit =
	val tmp = assertOk(Fs.createTempDir("stock-cycle-"))
	defer Fs.removeAll(tmp)
	val path = Path.join(tmp, "cycle.st")
	assertOk(Fs.writeString(path, """object Walker:
	def ping(n: Int): Int = pong(n + 1)
	def pong(n: Int): Int = if n < 0 then 0 else Walker.ping(n)
println(Walker.ping(0))
"""))
	val res = assertOk(Process.run(List(stockExe(), path), env = Map(("STOCK_MAX_CALL_DEPTH", "300"))))
	assertEq(res.exitCode, 1)
	assertTrue(res.stderr.contains("maximum call depth of 300 frames exceeded"), res.stderr)
	assertTrue(res.stderr.contains("(cycle repeated 150 times)"), res.stderr)
	assertTrue(res.stderr.contains("Walker.ping -> Walker.pong") || res.stderr.contains("Walker.pong -> Walker.ping"), res.stderr)

@test("recursion through native higher-order callbacks overflows cleanly instead of crashing the host")
def testNativeCallbackNesting(): Unit =
	val tmp = assertOk(Fs.createTempDir("stock-native-nest-"))
	defer Fs.removeAll(tmp)
	val res = runSource(tmp, "nest.st", """def nest(n: Int): Int = if n == 0 then 0 else List(n).map(x => nest(x - 1) + 1).head
println(nest(2000))
println(nest(10000000))
""")
	assertEq(res.exitCode, 1, s"expected clean exit 1, got ${res.exitCode}: ${res.stderr}")
	assertEq(res.stdout.trim, "2000")
	assertTrue(res.stderr.contains("StackOverflowError: too many nested callbacks through native built-ins"), res.stderr)
	assertTrue(res.stderr.contains("(cycle repeated"), res.stderr)
	assertTrue(res.stderr.contains("<lambda> -> nest") || res.stderr.contains("nest -> <lambda>"), res.stderr)

@test("stack overflow inside a @test case is reported as that test's failure")
def testOverflowInsideTestRunner(): Unit =
	val tmp = assertOk(Fs.createTempDir("stock-overflow-test-"))
	defer Fs.removeAll(tmp)
	val path = Path.join(tmp, "overflow_test.st")
	assertOk(Fs.writeString(path, """import std.test.*
def loop(n: Int): Int = loop(n + 1) + 1

@test("fine")
def ok(): Unit = assertEq(1 + 1, 2)

@test("overflows")
def bad(): Unit = assertEq(loop(0), 0)
"""))
	val res = assertOk(Process.run(List(stockExe(), "test", path), env = Map(("STOCK_MAX_CALL_DEPTH", "1000"))))
	assertEq(res.exitCode, 1)
	assertTrue(res.stdout.contains("[PASS] fine"), res.stdout)
	assertTrue(res.stdout.contains("[FAIL]"), res.stdout)
	assertTrue(res.stdout.contains("StackOverflowError: maximum call depth of 1000 frames exceeded"), res.stdout)
	assertTrue(res.stdout.contains("1/2 tests passed"), res.stdout)

@test("lexer errors report the starting line:col of the broken token with a caret")
def testLexerDiagnostics(): Unit =
	val tmp = assertOk(Fs.createTempDir("stock-lexdiag-"))
	defer Fs.removeAll(tmp)
	expectDiagnostic(tmp, "unterminated_string.st", "val ok = 1\nval s = \"abc\nprintln(s)\n", "2:9", "Unterminated string literal")
	expectDiagnostic(tmp, "empty_char.st", "val c = ''\n", "1:9", "Empty char literal")
	expectDiagnostic(tmp, "bad_unicode.st", "val s = \"x\\u12G4\"\n", "1:11", "Invalid unicode escape")
	expectDiagnostic(tmp, "block_comment.st", "val a = 1\n  /* never\nclosed\n", "2:3", "Unterminated block comment")
	expectDiagnostic(tmp, "control_char.st", "val a = 1\u0001\n", "1:10", "Unexpected control character (byte 0x01)")
	expectDiagnostic(tmp, "int_range.st", "val big = 99999999999999999999999\n", "1:11", "is out of 64-bit range")

@test("indentation errors: mixed tabs/spaces, inconsistent style, and unmatched unindent")
def testIndentationDiagnostics(): Unit =
	val tmp = assertOk(Fs.createTempDir("stock-indent-"))
	defer Fs.removeAll(tmp)
	expectDiagnostic(tmp, "mixed_line.st", "def f(): Int =\n\t  1\nprintln(f())\n", "2:1", "Mixed tabs and spaces in indentation")
	expectDiagnostic(
		tmp, "inconsistent.st",
		"def f(): Int =\n\tval a = 1\n\ta\ndef g(): Int =\n    2\nprintln(f() + g())\n",
		"5:1", "this line is indented with spaces, but line 2 is indented with tabs"
	)
	expectDiagnostic(
		tmp, "bad_unindent.st",
		"def f(x: Int): Int =\n\t\tval a = x\n\ta\nprintln(f(1))\n",
		"3:5", "Unindent does not match any outer indentation level"
	)
	// Alignment inside parentheses is free-form and must NOT trip the indentation checks
	val aligned = runSource(tmp, "aligned_args.st", "def add3(a: Int, b: Int, c: Int): Int =\n\ta + b + c\nprintln(add3(1,\n             2,\n             3))\n")
	assertEq(aligned.exitCode, 0, aligned.stderr)
	assertEq(aligned.stdout.trim, "6")

@test("parser errors describe the found token and point at unclosed delimiters")
def testParserDiagnostics(): Unit =
	val tmp = assertOk(Fs.createTempDir("stock-parsediag-"))
	defer Fs.removeAll(tmp)
	expectDiagnostic(
		tmp, "unclosed_call.st",
		"val total = compute(1,\n\t2,\n\t3\nprintln(total)\n",
		"4:1", "Expected ')' after arguments (found identifier 'println'); unclosed '(' opened at line 1, column 20"
	)
	// Errors at end of line/file point just past the last real token, on its line
	expectDiagnostic(tmp, "dangling_op.st", "val x = 1 +\n", "1:12", "Syntax error: unexpected end of line")
	expectDiagnostic(tmp, "stray_rparen.st", "val x = (1 + 2))\n", "1:16", "Syntax error: unexpected ')'")
	// Positions of tokens inside `${...}` are mapped back onto the enclosing file
	expectDiagnostic(tmp, "interp_inner.st", "val name = \"x\"\nprintln(s\"value: ${name.size(}\")\n", "2:30", "Syntax error: unexpected '}'")

@test("compiler and type errors carry line:col of the offending expression")
def testLocatedCompileErrors(): Unit =
	val tmp = assertOk(Fs.createTempDir("stock-compilediag-"))
	defer Fs.removeAll(tmp)
	expectDiagnostic(
		tmp, "undefined.st",
		"def total(xs: List[Int]): Int = xs.foldLeft(0)((a, b) => a + b)\n@main def run(): Unit =\n\tval n = total(List(1, 2))\n\tprintln(n + missingName)\n",
		"4:17", "Compile error: undefined identifier 'missingName'"
	)
	expectDiagnostic(tmp, "type_err.st", "def f(): Unit =\n\tval label: String = 42\nf()\n", "2:25", "Type error in declaration of 'label'")
	expectDiagnostic(tmp, "val_reassign.st", "def f(): Unit =\n\tval k = 3\n\tk = 4\nf()\n", "3:5", "cannot reassign immutable 'val' 'k'")
	expectDiagnostic(
		tmp, "arity.st",
		"case class Pair(a: Int, b: Int)\nval p = Pair(1, 2)\nval r = p match\n\tcase Pair(a, b) => a\n\tcase Pair(a, b, c) => a + b + c\nprintln(r)\n",
		"5:10", "pattern 'Pair' expects 2 field(s), got 3"
	)
