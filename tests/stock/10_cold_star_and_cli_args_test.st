import std.test.*

def resolveStockExe(): String =
	val cwd = assertOk(Sys.cwd)
	val candidate = Path.join(cwd, "stock")
	if Fs.exists(candidate) then candidate else assertOk(Sys.exePath)

@test("cold .star round-trip rehydrates comptime Map, Set, Bytes, Regex, Struct, Closure, and DateTime in fresh OS process")
def testColdStarRoundTrip(): Unit =
	val exe = resolveStockExe()
	val tmpDir = assertOk(Fs.createTempDir("stock-cold-star-"))
	defer Fs.removeAll(tmpDir)

	val srcPath = Path.join(tmpDir, "cold_app.st")
	val starPath = Path.join(tmpDir, "cold_app.star")

	val programSrc =
		"""case class BuildMeta(name: String, version: Int)

object PureConfig:
	val meta: BuildMeta = BuildMeta("stock-core", 7)
	val scaleFn: Int => Int = x => x * 3 + 1

val ctList: List[Int] = comptime:
	List(10, 20, 30, 40)

val ctMap: Map[String, Int] = comptime:
	Map(("http", 80), ("https", 443), ("custom", 8080))

val ctSet: Set[String] = comptime:
	Set("read", "write", "exec")

val ctBytes: Bytes = comptime:
	Bytes.fromHex("DEADBEEF").unwrap

val ctRegex: Regex = comptime:
	Regex.compile("^tag-([0-9]+)$", "i").unwrap

val ctDate: DateTime = comptime:
	DateTime.parseIso8601("2026-12-06T08:15:30Z").unwrap

@main def runColdArchive(args: List[String]): Unit =
	val m = ctRegex.findFirst("TAG-909").get
	val port = ctMap.getOrElse("https", 0)
	val perms = if ctSet.contains("exec") && !ctSet.contains("root") then "ok" else "bad"
	val scaled = PureConfig.scaleFn(ctList.sum)
	println(s"meta=${PureConfig.meta.name}:${PureConfig.meta.version}")
	println(s"re=${m.groups.head}|port=$port|perms=$perms|hex=${ctBytes.toHex}|scaled=$scaled|yr=${ctDate.year}")
	println(s"args=${args.mkString(",")}|sysArgs=${Sys.args.mkString(",")}")
"""

	assertOk(Fs.writeString(srcPath, programSrc))

	// 1. Emit standalone .star archive
	val emitRes = assertOk(Process.run(List(exe, "--emit", "-o", starPath, srcPath)))
	assertEq(emitRes.exitCode, 0, s"emit stderr: ${emitRes.stderr}")
	assertTrue(Fs.isFile(starPath))

	// 2. Delete original .st source so child process can ONLY execute the .star archive cold
	assertOk(Fs.remove(srcPath))
	assertFalse(Fs.exists(srcPath))

	// 3. Execute .star in a fresh OS process with CLI arguments (including '--' separator)
	val runRes = assertOk(Process.run(List(exe, starPath, "alpha", "--", "--raw-flag", "omega")))
	assertEq(runRes.exitCode, 0, s"cold star stderr: ${runRes.stderr}")

	val outLines = runRes.stdout.trim.lines
	assertEq(outLines.length, 3)
	assertEq(outLines(0), "meta=stock-core:7")
	assertEq(outLines(1), "re=909|port=443|perms=ok|hex=deadbeef|scaled=301|yr=2026")
	assertEq(outLines(2), "args=alpha,--raw-flag,omega|sysArgs=alpha,--raw-flag,omega")

@test("@main(args) forwards CLI arguments when running .st source directly")
def testMainArgsFromSource(): Unit =
	val exe = resolveStockExe()
	val tmpDir = assertOk(Fs.createTempDir("stock-cli-args-"))
	defer Fs.removeAll(tmpDir)

	val srcPath = Path.join(tmpDir, "echo_args.st")
	val src =
		"""@main def entry(args: List[String]): Unit =
	println(s"count=${args.length}:[${args.mkString("|")}]")
"""
	assertOk(Fs.writeString(srcPath, src))

	val r1 = assertOk(Process.run(List(exe, srcPath)))
	assertEq(r1.exitCode, 0)
	assertEq(r1.stdout.trim, "count=0:[]")

	val r2 = assertOk(Process.run(List(exe, srcPath, "one", "two", "--", "--emit", "-o")))
	assertEq(r2.exitCode, 0)
	assertEq(r2.stdout.trim, "count=4:[one|two|--emit|-o]")

@test("Shebang (#!) scripts execute directly, forward .st file args, and compile to .star")
def testShebangExecutableScripts(): Unit =
	val exe = assertOk(Fs.canonicalize(resolveStockExe()))
	val tmpDir = assertOk(Fs.createTempDir("stock-shebang-"))
	defer Fs.removeAll(tmpDir)

	val helperSt = Path.join(tmpDir, "helper_input.st")
	assertOk(Fs.writeString(helperSt, "val placeholder = 1\n"))

	// 1. Extensionless executable script with `#!<stock>` invoked directly via OS kernel
	val directScript = Path.join(tmpDir, "run-tool")
	val directSrc =
		s"#!$exe\n" +
		"""@main def main(args: List[String]): Unit =
	println(s"shebang:${args.mkString("|")}")
"""
	assertOk(Fs.writeString(directScript, directSrc))
	val chmodRes = assertOk(Process.run(List("chmod", "+x", directScript)))
	assertEq(chmodRes.exitCode, 0)

	val execRes = assertOk(Process.run(List(directScript, helperSt, "--flag", "42")))
	assertEq(execRes.exitCode, 0, s"direct shebang stderr: ${execRes.stderr}")
	assertEq(execRes.stdout.trim, s"shebang:$helperSt|--flag|42")

	// 2. `.st` source with `#!/usr/bin/env stock` works with `stock <file.st>` and `stock --emit`
	val envScript = Path.join(tmpDir, "env_script.st")
	val envStar = Path.join(tmpDir, "env_script.star")
	val envSrc =
		"""#!/usr/bin/env stock

def compute(x: Int): Int = x * 6 + 6
println(s"env=${compute(6)}")
"""
	assertOk(Fs.writeString(envScript, envSrc))

	val srcRun = assertOk(Process.run(List(exe, envScript)))
	assertEq(srcRun.exitCode, 0, s"env shebang run stderr: ${srcRun.stderr}")
	assertEq(srcRun.stdout.trim, "env=42")

	val emitRun = assertOk(Process.run(List(exe, "--emit", "-o", envStar, envScript)))
	assertEq(emitRun.exitCode, 0, s"env shebang emit stderr: ${emitRun.stderr}")
	val starRun = assertOk(Process.run(List(exe, envStar)))
	assertEq(starRun.exitCode, 0)
	assertEq(starRun.stdout.trim, "env=42")

@test("CLI build flags (--emit, -o/--output) work trailing --emit while direct run forwards post-target flags")
def testPositionIndependentCliFlags(): Unit =
	val exe = resolveStockExe()
	val tmpDir = assertOk(Fs.createTempDir("stock-cli-flex-"))
	defer Fs.removeAll(tmpDir)

	val srcPath = Path.join(tmpDir, "flex_app.st")
	val starA = Path.join(tmpDir, "flex_a.star")
	val starB = Path.join(tmpDir, "flex_b.star")

	val src =
		"""@main def main(args: List[String]): Unit =
	println(s"flex=[${args.mkString(",")}]")
"""
	assertOk(Fs.writeString(srcPath, src))

	// `--emit` before target with `-o` AFTER the source file
	val emitAfter = assertOk(Process.run(List(exe, "--emit", srcPath, "-o", starA)))
	assertEq(emitAfter.exitCode, 0, s"emitAfter stderr: ${emitAfter.stderr}")
	assertTrue(Fs.isFile(starA))

	// `--output=<path>` (implying `--emit`) before the source file
	val emitEq = assertOk(Process.run(List(exe, s"--output=$starB", srcPath)))
	assertEq(emitEq.exitCode, 0, s"emitEq stderr: ${emitEq.stderr}")
	assertTrue(Fs.isFile(starB))

	// `--disasm` BEFORE target disassembles, while `-d`, `-h`, `-o`, `--disasm` AFTER target forward into `Sys.args`!
	val disasmBefore = assertOk(Process.run(List(exe, "--disasm", starA, "add", "42.10", "-d", "-2d", "-h")))
	assertEq(disasmBefore.exitCode, 0, s"disasmBefore stderr: ${disasmBefore.stderr}")
	assertTrue(disasmBefore.stdout.contains("=== Constant Pool"), disasmBefore.stdout)
	assertTrue(disasmBefore.stdout.contains("flex=[add,42.10,-d,-2d,-h]"), disasmBefore.stdout)

	val directForward = assertOk(Process.run(List(exe, starA, "first", "--disasm", "-o", "out.json", "second")))
	assertEq(directForward.exitCode, 0, s"directForward stderr: ${directForward.stderr}")
	assertFalse(directForward.stdout.contains("=== Constant Pool"), directForward.stdout)
	assertTrue(directForward.stdout.contains("flex=[first,--disasm,-o,out.json,second]"), directForward.stdout)

	// Unknown flag before target fails cleanly instead of acting as a filename
	val badFlag = assertOk(Process.run(List(exe, "--unknown-flag", srcPath)))
	assertTrue(badFlag.exitCode != 0)
	assertTrue(badFlag.stderr.contains("Unknown option '--unknown-flag'"), badFlag.stderr)
