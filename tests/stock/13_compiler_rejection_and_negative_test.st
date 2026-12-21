import std.test.*

def resolveStockCompiler(): String =
	val cwd = assertOk(Sys.cwd)
	val candidate = Path.join(cwd, "stock")
	if Fs.exists(candidate) then candidate else assertOk(Sys.exePath)

def expectCompileFailure(exe: String, dir: String, filename: String, code: String, expectedDiagnosticSubstr: String): Unit =
	val path = Path.join(dir, filename)
	assertOk(Fs.writeString(path, code))
	val res = assertOk(Process.run(List(exe, path)))
	// Must exit with controlled compile error code 1 (never 0, and never a signal crash > 128)
	assertEq(res.exitCode, 1, s"Expected clean rejection (exit 1) for $filename, got exit=${res.exitCode}, stderr=${res.stderr}")
	assertTrue(
		res.stderr.contains(expectedDiagnosticSubstr),
		s"Expected '$expectedDiagnosticSubstr' in stderr for $filename, got: ${res.stderr}"
	)

@test("type checker rejects mismatched primitive, tuple, and generic type arguments")
def testRejectsTypeAndGenericMismatches(): Unit =
	val exe = resolveStockCompiler()
	val tmpDir = assertOk(Fs.createTempDir("stock-neg-types-"))
	defer Fs.removeAll(tmpDir)

	expectCompileFailure(
		exe, tmpDir, "bad_prim.st",
		"""@main def run(): Unit =
	val count: Int = "not-an-int"
""",
		"Type error"
	)

	expectCompileFailure(
		exe, tmpDir, "bad_generic_list.st",
		"""@main def run(): Unit =
	val xs: List[Int] = List("wrong", "element")
""",
		"Type error"
	)

	expectCompileFailure(
		exe, tmpDir, "bad_generic_class.st",
		"""class Box[T](val item: T)
@main def run(): Unit =
	val b: Box[Int] = Box("not-an-int")
""",
		"Type error"
	)

	expectCompileFailure(
		exe, tmpDir, "bad_explicit_targs.st",
		"""class PairBox[A, B](val a: A, val b: B)
@main def run(): Unit =
	val p = PairBox[Int, String]("swapped", 42)
""",
		"Type error"
	)

	expectCompileFailure(
		exe, tmpDir, "bad_fn_arg.st",
		"""def sumAll(xs: List[Int]): Int = xs.sum
@main def run(): Unit =
	println(sumAll(List("oops")))
""",
		"Type error"
	)

@test("compiler rejects private class/object/package access outside companion and val reassignments")
def testRejectsPrivateAccessAndValMutation(): Unit =
	val exe = resolveStockCompiler()
	val tmpDir = assertOk(Fs.createTempDir("stock-neg-vis-"))
	defer Fs.removeAll(tmpDir)

	expectCompileFailure(
		exe, tmpDir, "private_field.st",
		"""class Account:
	private var secret: Int = 42
@main def run(): Unit =
	val a = Account()
	println(a.secret)
""",
		"is private to class 'Account'"
	)

	expectCompileFailure(
		exe, tmpDir, "private_method.st",
		"""class TokenGen:
	private def mint(): String = "tok"
@main def run(): Unit =
	val g = TokenGen()
	println(g.mint())
""",
		"is private to class 'TokenGen'"
	)

	// Cross-package private symbol rejection
	val pkgDir = Path.join(tmpDir, "subpkg")
	assertOk(Fs.mkdirAll(pkgDir))
	assertOk(Fs.writeString(
		Path.join(pkgDir, "lib.st"),
		"""package subpkg
private val hiddenKey: Int = 99
val publicKey: Int = 1
"""
	))
	expectCompileFailure(
		exe, tmpDir, "cross_pkg_private.st",
		"""import "subpkg"
@main def run(): Unit =
	println(subpkg.hiddenKey)
""",
		"is private to package 'subpkg'"
	)

	// Immutable val reassignment (local & field)
	expectCompileFailure(
		exe, tmpDir, "reassign_val_local.st",
		"""@main def run(): Unit =
	val fixed = 10
	fixed = 20
""",
		"cannot reassign immutable 'val'"
	)

	expectCompileFailure(
		exe, tmpDir, "reassign_val_field.st",
		"""class Config(val port: Int)
@main def run(): Unit =
	val c = Config(8080)
	c.port = 9090
""",
		"cannot reassign immutable 'val' field"
	)

@test("compiler rejects runtime I/O or external mutation inside comptime blocks")
def testRejectsImpureComptime(): Unit =
	val exe = resolveStockCompiler()
	val tmpDir = assertOk(Fs.createTempDir("stock-neg-comptime-"))
	defer Fs.removeAll(tmpDir)

	expectCompileFailure(
		exe, tmpDir, "comptime_fs.st",
		"""val data = comptime:
	Fs.readString("secret.txt")
@main def run(): Unit =
	println(data)
""",
		"Comptime"
	)

	expectCompileFailure(
		exe, tmpDir, "comptime_ext_mut.st",
		"""@main def run(): Unit =
	var outside = 0
	val x = comptime:
		outside = 5
		outside
	println(x)
""",
		"Comptime"
	)

@test("compiler rejects non-exhaustive enum matches and invalid pattern destructuring")
def testRejectsInvalidAndNonExhaustivePatterns(): Unit =
	val exe = resolveStockCompiler()
	val tmpDir = assertOk(Fs.createTempDir("stock-neg-match-"))
	defer Fs.removeAll(tmpDir)

	expectCompileFailure(
		exe, tmpDir, "non_exhaustive_enum.st",
		"""enum TrafficLight:
	case Red, Yellow, Green

def action(light: TrafficLight): String =
	light match
		case TrafficLight.Red    => "stop"
		case TrafficLight.Yellow => "slow"

@main def run(): Unit =
	println(action(TrafficLight.Green))
""",
		"non-exhaustive match on enum 'TrafficLight' (missing case 'Green')"
	)

	expectCompileFailure(
		exe, tmpDir, "unknown_enum_case.st",
		"""enum Color:
	case Red, Blue

@main def run(): Unit =
	val c = Color.Red
	val s = c match
		case Color.Red    => "r"
		case Color.Purple => "p"
		case _            => "other"
	println(s)
""",
		"unknown case 'Purple' on enum 'Color'"
	)

	expectCompileFailure(
		exe, tmpDir, "wrong_pattern_arity.st",
		"""case class Pair(a: Int, b: Int)
@main def run(): Unit =
	val p = Pair(1, 2)
	val x = p match
		case Pair(a, b, c) => a + b + c
	println(x)
""",
		"pattern 'Pair' expects 2 field(s), got 3"
	)

	expectCompileFailure(
		exe, tmpDir, "non_case_class_destructure.st",
		"""class PlainBox(val x: Int)
@main def run(): Unit =
	val b = PlainBox(7)
	val res = b match
		case PlainBox(v) => v
		case _           => 0
	println(res)
""",
		"cannot destructure non-case class 'PlainBox'"
	)

	expectCompileFailure(
		exe, tmpDir, "shebang_not_on_first_line.st",
		"""val x = 1
#!/usr/bin/env stock
println(x)
""",
		"2:1: Unexpected character '#'"
	)

	expectCompileFailure(
		exe, tmpDir, "hash_comment_rejected_with_shebang_line_numbers.st",
		"""#!/usr/bin/env stock
val ok = 10
# not a valid comment
println(ok)
""",
		"3:1: Unexpected character '#'"
	)

	expectCompileFailure(
		exe, tmpDir, "unknown_stdlib_module_method.st",
		"""@main def run(): Unit =
	println(Time.nowMillis())
""",
		"unknown method 'nowMillis' on 'Time'"
	)

	expectCompileFailure(
		exe, tmpDir, "unknown_builtin_type_method.st",
		"""@main def run(): Unit =
	val spec = Cli.spec("ledger").bogusOption("x")
	println(spec)
""",
		"unknown method 'bogusOption' on 'CliSpec'"
	)

	expectCompileFailure(
		exe, tmpDir, "invalid_parenthesized_ascription.st",
		"""def takeInt(n: Int): Int = n
@main def run(): Unit =
	println(takeInt(("not-an-int": Int)))
""",
		"Type error in type ascription: expected 'Int', got 'String'"
	)
