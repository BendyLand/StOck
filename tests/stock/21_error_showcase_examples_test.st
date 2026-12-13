import std.test.*

// End-to-end verification of the deliberate error showcase files in `examples/errors/`.
// Checks are intentionally resilient to diagnostic wording/layout improvements: each file
// must fail cleanly with exit code 1 (never 0, never a signal crash), emit a non-empty
// diagnostic on stderr referencing the broken construct, and produce no stdout output.

def stockExe(): String =
	val cwd = assertOk(Sys.cwd)
	val candidate = Path.join(cwd, "stock")
	if Fs.exists(candidate) then candidate else assertOk(Sys.exePath)

def errorsDir(): String =
	Path.join(assertOk(Sys.cwd), "examples/errors")

def expectShowcaseFailure(filename: String, requiredTokens: List[String]): Unit =
	val fullPath = Path.join(errorsDir(), filename)
	assertTrue(Fs.exists(fullPath), s"Missing error showcase file: $fullPath")
	val res = assertOk(Process.run(List(stockExe(), fullPath)))
	assertNe(res.exitCode, 0, s"$filename unexpectedly succeeded with stdout: ${res.stdout}")
	assertEq(res.exitCode, 1, s"$filename exited with ${res.exitCode} instead of clean error code 1; stderr=${res.stderr}")
	assertEq(res.stdout.trim, "", s"$filename produced unexpected stdout before failing: ${res.stdout}")
	assertNe(res.stderr.trim, "", s"$filename failed without emitting any diagnostic on stderr")
	for tok <- requiredTokens do
		assertTrue(
			res.stderr.contains(tok),
			s"$filename stderr did not mention '$tok':\n${res.stderr}"
		)

@test("lexer and parser error showcase examples fail cleanly with located diagnostics")
def testLexerAndParserErrorShowcases(): Unit =
	expectShowcaseFailure("01_lexer_indentation.st", List("01_lexer_indentation.st"))
	expectShowcaseFailure("02_lexer_unterminated_interp.st", List("02_lexer_unterminated_interp.st", "${"))
	expectShowcaseFailure("03_parser_python_if_colon.st", List("03_parser_python_if_colon.st"))
	expectShowcaseFailure("04_parser_unclosed_paren.st", List("04_parser_unclosed_paren.st", "("))

@test("name resolution, typechecker, and pattern matching error showcases fail cleanly")
def testSemanticAndTypeErrorShowcases(): Unit =
	expectShowcaseFailure("05_undefined_ident_typo.st", List("05_undefined_ident_typo.st", "lineTotla"))
	expectShowcaseFailure("06_type_mismatch_and_arity.st", List("06_type_mismatch_and_arity.st", "Double", "String"))
	expectShowcaseFailure("07_try_operator_mismatch.st", List("07_try_operator_mismatch.st", "Option", "Result"))
	expectShowcaseFailure("08_type_bound_violation.st", List("08_type_bound_violation.st", "SessionToken", "Comparable"))
	expectShowcaseFailure("09_non_exhaustive_match.st", List("09_non_exhaustive_match.st", "OrderStatus", "Refunded"))
	expectShowcaseFailure("10_immutability_and_privacy.st", List("10_immutability_and_privacy.st", "retryBudget"))

@test("package loader, comptime, and runtime backtrace error showcases fail cleanly")
def testLoaderComptimeAndRuntimeErrorShowcases(): Unit =
	expectShowcaseFailure("11_missing_import.st", List("11_missing_import.st", "telemetry/exporters"))
	expectShowcaseFailure("12_comptime_io_error.st", List("12_comptime_io_error.st", "Fs"))
	expectShowcaseFailure("13_runtime_errors_and_backtrace.st", List("parseTimeoutMs"))

@test("every .st file in examples/errors/ fails with exit code 1")
def testAllErrorShowcaseFilesRejectCleanly(): Unit =
	val files = assertOk(Fs.glob(Path.join(errorsDir(), "*.st"))).sorted
	assertTrue(files.length >= 13, s"Expected at least 13 error showcase files, found ${files.length}")
	for fp <- files do
		val res = assertOk(Process.run(List(stockExe(), fp)))
		assertNe(res.exitCode, 0, s"$fp unexpectedly succeeded")
		assertEq(res.exitCode, 1, s"$fp exited with ${res.exitCode} (expected 1); stderr=${res.stderr}")
		assertNe(res.stderr.trim, "", s"$fp produced empty stderr")
