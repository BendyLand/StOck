package repl

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

import "../compile"
import "../utils"

@(test)
test_line_editor_utf8_and_history :: proc(t: ^testing.T) {
	tmp_hist := fmt.tprintf("%s/stock_repl_hist_test_%d.txt", os.temp_dir(context.temp_allocator), os.get_pid())
	defer _ = os.remove(tmp_hist)

	ed: LineEditor
	init_line_editor(&ed, tmp_hist)
	defer destroy_line_editor(&ed)

	// UTF-8 insertion, rune-boundary cursor movement, word deletion, and transpose
	editor_insert_str(&ed, "val λ = 10 + 32")
	testing.expect_value(t, editor_line(&ed), "val λ = 10 + 32")

	editor_delete_word_back(&ed) // removes "32"
	testing.expect_value(t, editor_line(&ed), "val λ = 10 + ")
	editor_insert_str(&ed, "23")
	editor_transpose(&ed) // "23" -> "32"
	testing.expect_value(t, editor_line(&ed), "val λ = 10 + 32")

	editor_move_home(&ed)
	for _ in 0 ..< 5 {
		editor_move_right(&ed) // 'v', 'a', 'l', ' ', 'λ' (2-byte rune)
	}
	editor_backspace(&ed) // deletes entire 2-byte 'λ' atomically
	editor_insert_str(&ed, "ans")
	testing.expect_value(t, editor_line(&ed), "val ans = 10 + 32")

	// History persistence, draft preservation, prefix search, and reverse search
	testing.expect(t, editor_add_history(&ed, "val x = 10"), "expected first history entry added")
	testing.expect(t, !editor_add_history(&ed, "val x = 10"), "expected consecutive duplicate suppressed")
	testing.expect(t, editor_add_history(&ed, "def double(n: Int): Int = n * 2"), "expected second history entry added")
	testing.expect(t, editor_add_history(&ed, "val y = double(x)"), "expected third history entry added")
	testing.expect(t, editor_save_history(&ed), "expected history save to succeed")

	ed2: LineEditor
	init_line_editor(&ed2, tmp_hist)
	defer destroy_line_editor(&ed2)
	testing.expect(t, editor_load_history(&ed2), "expected history load to succeed")
	testing.expect_value(t, len(ed2.history), 3)

	// Draft preserved across Up / Down
	editor_reset_line(&ed2)
	editor_insert_str(&ed2, "draftExpr")
	testing.expect(t, editor_history_prev(&ed2), "expected prev 1")
	testing.expect_value(t, editor_line(&ed2), "val y = double(x)")
	testing.expect(t, editor_history_prev(&ed2), "expected prev 2")
	testing.expect_value(t, editor_line(&ed2), "def double(n: Int): Int = n * 2")
	testing.expect(t, editor_history_next(&ed2), "expected next 1")
	testing.expect(t, editor_history_next(&ed2), "expected next to restore draft")
	testing.expect_value(t, editor_line(&ed2), "draftExpr")

	// Prefix-filtered history navigation (`val ` skips `def double...`)
	editor_reset_line(&ed2)
	editor_insert_str(&ed2, "val ")
	testing.expect(t, editor_history_prefix_prev(&ed2), "expected prefix hit 1")
	testing.expect_value(t, editor_line(&ed2), "val y = double(x)")
	testing.expect(t, editor_history_prefix_prev(&ed2), "expected prefix hit 2")
	testing.expect_value(t, editor_line(&ed2), "val x = 10")

	// Reverse history search
	ridx, rfound := editor_find_reverse_history(&ed2, "double(", len(ed2.history) - 1)
	testing.expect(t, rfound, "expected reverse search hit")
	testing.expect_value(t, ridx, 2)
	ridx2, rfound2 := editor_find_reverse_history(&ed2, "double", ridx - 1)
	testing.expect(t, rfound2, "expected older reverse search hit")
	testing.expect_value(t, ridx2, 1)
}

@(test)
test_repl_tab_completions :: proc(t: ^testing.T) {
	sess: ReplSession
	init_session(&sess, true)
	defer destroy_session(&sess)

	ed: LineEditor
	init_line_editor(&ed, "")
	defer destroy_line_editor(&ed)
	ed.complete_fn = repl_editor_complete_bridge
	ed.complete_ctx = &sess
	sess.editor = &ed

	_ = eval_chunk(&sess, "case class Account(ownerName: String, balanceCents: Int)")
	_ = eval_chunk(&sess, "val acct = Account(\"Ada\", 5000)")
	_ = eval_chunk(&sess, "extension (s: String):\n\tdef shoutLoud: String = s.toUpperCase + \"!\"")

	// 1. Meta-command single-match completion (`:dis<Tab>` -> `:disasm`)
	editor_reset_line(&ed)
	editor_insert_str(&ed, ":dis")
	changed1, menu1 := editor_apply_tab_completion(&ed, false, context.temp_allocator)
	testing.expect(t, changed1 && len(menu1) == 0, "expected unique :disasm completion")
	testing.expect_value(t, editor_line(&ed), ":disasm")

	// 2. Filepath completion for `:load examples/logs<Tab>` -> `logscope` LCP or `logscope.st`
	editor_reset_line(&ed)
	editor_insert_str(&ed, ":load examples/logscope.s")
	changed_fp, _ := editor_apply_tab_completion(&ed, false, context.temp_allocator)
	testing.expect(t, changed_fp, "expected filepath completion for examples/logscope.st")
	testing.expect_value(t, editor_line(&ed), ":load examples/logscope.st")

	// 3. Stdlib module dot completion (`Fs.readSt<Tab>` -> `Fs.readString`)
	editor_reset_line(&ed)
	editor_insert_str(&ed, "Fs.readSt")
	changed2, _ := editor_apply_tab_completion(&ed, false, context.temp_allocator)
	testing.expect(t, changed2, "expected Fs.readString completion")
	testing.expect_value(t, editor_line(&ed), "Fs.readString")

	// 4. User `case class` field & `.copy` dot completion (`acct.balance<Tab>` -> `acct.balanceCents`)
	editor_reset_line(&ed)
	editor_insert_str(&ed, "acct.balance")
	changed3, _ := editor_apply_tab_completion(&ed, false, context.temp_allocator)
	testing.expect(t, changed3, "expected acct.balanceCents completion")
	testing.expect_value(t, editor_line(&ed), "acct.balanceCents")

	// 5. User `extension` method dot completion (`"hello".shout<Tab>` -> `"hello".shoutLoud`)
	editor_reset_line(&ed)
	editor_insert_str(&ed, "\"hello\".shout")
	changed4, _ := editor_apply_tab_completion(&ed, false, context.temp_allocator)
	testing.expect(t, changed4, "expected extension method shoutLoud completion")
	testing.expect_value(t, editor_line(&ed), "\"hello\".shoutLoud")

	// 6. `import std.ff<Tab>` -> `import std.ffi` and `:doc std.ff<Tab>` -> `:doc std.ffi`
	editor_reset_line(&ed)
	editor_insert_str(&ed, "import std.ff")
	changed5, _ := editor_apply_tab_completion(&ed, false, context.temp_allocator)
	testing.expect(t, changed5, "expected import std.ffi completion")
	testing.expect_value(t, editor_line(&ed), "import std.ffi")

	editor_reset_line(&ed)
	editor_insert_str(&ed, ":doc std.ff")
	changed6, _ := editor_apply_tab_completion(&ed, false, context.temp_allocator)
	testing.expect(t, changed6, "expected :doc std.ffi completion")
	testing.expect_value(t, editor_line(&ed), ":doc std.ffi")
}

@(test)
test_repl_doc_disasm_load_and_history_commands :: proc(t: ^testing.T) {
	tmp_st := fmt.tprintf("%s/stock_repl_load_test_%d.st", os.temp_dir(context.temp_allocator), os.get_pid())
	defer _ = os.remove(tmp_st)

	sample_code := `package demo

case class Vec2(x: Int, y: Int):
	def normSq: Int = x * x + y * y

object Vec2:
	def unitX: Vec2 = Vec2(1, 0)

def scaleVec(v: Vec2, k: Int): Vec2 =
	Vec2(v.x * k, v.y * k)

val loadedSeed = 7
`
	err := os.write_entire_file(tmp_st, transmute([]u8)sample_code)
	testing.expect(t, err == nil, "expected temporary .st file write to succeed")

	script := fmt.tprintf(
`:load %s
scaleVec(Vec2.unitX, loadedSeed).normSq
:doc Fs.lines
:doc scaleVec
:disasm scaleVec
:disasm (1 to 4).map(_ * 2)
:history 3
:quit
`, tmp_st)

	out := run_scripted_repl(script, context.temp_allocator)
	testing.expect(t, strings.contains(out, "loaded "), "expected :load confirmation")
	testing.expect(t, strings.contains(out, "res0: Int = 49"), "expected loaded declarations and val to evaluate to 49")
	testing.expect(t, strings.contains(out, "Fs.lines") && strings.contains(out, "Iterator[String]"), "expected :doc Fs.lines output")
	testing.expect(t, strings.contains(out, "def scaleVec(v: Vec2, k: Int): Vec2"), "expected :doc scaleVec signature")
	testing.expect(t, strings.contains(out, "top$scaleVec"), "expected :disasm scaleVec bytecode block")
	testing.expect(t, strings.contains(out, "__lambda_"), "expected :disasm expression lambda block")
	testing.expect(t, strings.contains(out, ":history 3"), "expected :history listing")
}

@(test)
test_repl_doc_stdlib_and_user_package_import_overviews :: proc(t: ^testing.T) {
	tdir, _ := os.temp_dir(context.temp_allocator)
	pkg_dir := fmt.tprintf("%s/stock_repl_doc_pkg_%d", tdir, os.get_pid())
	_ = os.make_directory(pkg_dir)
	defer _ = os.remove_all(pkg_dir)

	pkg_file := fmt.tprintf("%s/geom.st", pkg_dir)
	pkg_src := `package geom

case class Pt(x: Int, y: Int):
	def manhattan: Int = x + y

enum Axis:
	case Horizontal
	case Vertical

object Constants:
	val origin: Pt = Pt(0, 0)

def shift(p: Pt, dx: Int): Pt =
	Pt(p.x + dx, p.y)
`
	werr := os.write_entire_file(pkg_file, transmute([]u8)pkg_src)
	testing.expect(t, werr == nil, "expected temporary package file write to succeed")

	script := fmt.tprintf(
`:doc std
:doc std.fs
:doc "std/ffi"
:doc import std.test.*
:doc CPtr
import g %q
:doc g
:quit
`, pkg_dir)

	out := run_scripted_repl(script, context.temp_allocator)

	// 1. `:doc std` root index
	testing.expect(t, strings.contains(out, "Available Standard Library Imports:"), "expected :doc std index header")
	testing.expect(t, strings.contains(out, "[Fs, File, SeekFrom, FileStat, DirEntry]"), "expected std.fs exported items in :doc std")

	// 2. `:doc std.fs` explicit types & method signatures
	testing.expect(t, strings.contains(out, "module std.fs") && strings.contains(out, "Types & Modules:"), "expected std.fs overview sections")
	testing.expect(t, strings.contains(out, "def readString(path: String): Result[String, IoError]"), "expected Fs.readString signature in :doc std.fs")
	testing.expect(t, strings.contains(out, "def seek(origin: SeekFrom): Result[Int, IoError]"), "expected File.seek signature in :doc std.fs")
	testing.expect(t, strings.contains(out, "case Start(pos: Int): SeekFrom"), "expected SeekFrom variants in :doc std.fs")
	testing.expect(t, strings.contains(out, "val modifiedUnixMs: Int"), "expected FileStat fields in :doc std.fs")

	// 3. `:doc "std/ffi"` & `:doc import std.test.*` & `:doc CPtr`
	testing.expectf(t, !strings.contains(out, "%!("), "expected zero fmt formatting artifacts in :doc output, got:\n%s", out)
	testing.expect(t, strings.contains(out, "{Ffi, DynLib, FfiFn, CPtr}"), "expected selective import brace list in :doc \"std/ffi\"")
	testing.expect(t, strings.contains(out, "module std.ffi") && strings.contains(out, "def libc(): Result[DynLib, IoError]"), "expected Ffi signatures in :doc \"std/ffi\"")
	testing.expect(t, strings.contains(out, "def bind(name: String, paramTypes: List[String], retType: String): Result[FfiFn, String]"), "expected DynLib.bind signature in :doc \"std/ffi\"")
	testing.expect(t, strings.contains(out, "def assertEq[T](actual: T, expected: T, msg: String = \"\"): Unit"), "expected Assert signatures in :doc import std.test.*")
	testing.expect(t, strings.contains(out, "class CPtr / object CPtr  [import std.ffi]") && strings.contains(out, "def writeCString(text: String): Unit"), "expected full CPtr member list in :doc CPtr")

	// 4. User package import `:doc g`
	testing.expect(t, strings.contains(out, "package geom") && strings.contains(out, "Types & Objects:"), "expected package geom overview")
	testing.expect(t, strings.contains(out, "case class Pt(x: Int, y: Int)") && strings.contains(out, "def manhattan: Int"), "expected Pt class and method in :doc g")
	testing.expect(t, strings.contains(out, "enum Axis") && strings.contains(out, "case Horizontal"), "expected Axis enum and cases in :doc g")
	testing.expect(t, strings.contains(out, "object Constants") && strings.contains(out, "origin"), "expected Constants object and member in :doc g")
	testing.expect(t, strings.contains(out, "Functions & Values:") && strings.contains(out, "def shift(p: Pt, dx: Int): Pt"), "expected shift function signature in :doc g")
}

@(test)
test_repl_stdlib_direct_constructors_imports_and_creation_docs :: proc(t: ^testing.T) {
	script := `:doc File
:doc TcpStream
:doc FileStat
:doc std.fs.FileStat
import std.fs.File
val f = File("README.md")
:type f
val cspec = CliSpec("demo", "Demo CLI")
:type cspec
val p0 = CPtr()
p0.isNull
val d = Duration(1500)
d.toNanos
val ord = Ordering((a: Int, b: Int) => a > b)
List(1, 3, 2).sorted(ord)
:quit
`
	out := run_scripted_repl(script, context.temp_allocator)

	// Creation / factory notes in `:doc`
	testing.expect(t, strings.contains(out, "class File / object File  [import std.fs]"), "expected File doc header")
	testing.expect(t, strings.contains(out, "Construction: File(path, mode = \"r\")"), "expected direct construction line in :doc File")
	testing.expect(t, strings.contains(out, "Created via: Net.connect(host, port)") && strings.contains(out, "(not directly constructible with TcpStream(...))"), "expected factory creation line in :doc TcpStream")
	testing.expect(t, strings.contains(out, "Created via: Fs.stat(path)") && strings.contains(out, "(not directly constructible with FileStat(...))"), "expected factory creation line in :doc FileStat / std.fs.FileStat")

	// Direct constructors, static types, and `import std.fs.File` in REPL
	testing.expectf(t, strings.contains(out, "Result[File, IoError]"), "expected File(\"README.md\") inferred as Result[File, IoError], got:\n%s", out)
	testing.expect(t, strings.contains(out, "CliSpec"), "expected CliSpec inferred type")
	testing.expect(t, strings.contains(out, "Boolean = true"), "expected CPtr().isNull == true")
	testing.expect(t, strings.contains(out, "Int = 1500"), "expected Duration(1500).toNanos == 1500")
	testing.expect(t, strings.contains(out, "List(3, 2, 1)"), "expected Ordering((a, b) => a > b) descending sort")
}

@(test)
test_repl_type_resolution_chains_and_adt_display :: proc(t: ^testing.T) {
	script := `val f = File("README.md")
val f2 = f.unwrap
val t = f2.readText()
val s = t.unwrap
val firstLine = s.lines().head
val _ = f2.close()
val optStr = Some("hello")
val optLen = optStr.map(_.length)
val mapped = List(1, 2, 3).map(x => s"v$x")
val mp = Map("a" -> 10, "b" -> 20)
val mv = mp.get("a").unwrap
val st = Fs.stat("README.md").unwrap
val sz = st.size
val inc = (x: Int) => x + 1
def greet(who: String) = s"hi $who"
val g = greet("Ada")
:vars
:quit
`
	out := run_scripted_repl(script, context.temp_allocator)

	// 1. Exact progression from `errs`: `Result[File, IoError]` -> `File` -> `Result[String, IoError]` (`Ok("...")`) -> `String`
	testing.expectf(t, strings.contains(out, "f: Result[File, IoError] = Ok(File(README.md, open))"), "expected f: Result[File, IoError], got:\n%s", out)
	testing.expectf(t, strings.contains(out, "f2: File = File(README.md, open)"), "expected f2: File (not Any), got:\n%s", out)
	testing.expectf(t, strings.contains(out, "t: Result[String, IoError] = Ok(\"# StOck"), "expected t: Result[String, IoError] = Ok(\"...\"), got:\n%s", out)
	testing.expectf(t, strings.contains(out, "s: String = \"# StOck"), "expected s: String = \"...\", got:\n%s", out)
	testing.expectf(t, strings.contains(out, "firstLine: String = \"# StOck\""), "expected firstLine: String, got:\n%s", out)

	// 2. Unboxed ADT string formatting + higher-order / collection / lambda / unannotated def type inference
	testing.expectf(t, strings.contains(out, "optStr: Option[String] = Some(\"hello\")"), "expected Some(\"hello\") formatting and Option[String] type, got:\n%s", out)
	testing.expectf(t, strings.contains(out, "optLen: Option[Int] = Some(5)"), "expected optLen: Option[Int] = Some(5), got:\n%s", out)
	testing.expectf(t, strings.contains(out, "mapped: List[String] = List(v1, v2, v3)"), "expected mapped: List[String], got:\n%s", out)
	testing.expectf(t, strings.contains(out, "mp: Map[String, Int] ="), "expected mp: Map[String, Int], got:\n%s", out)
	testing.expectf(t, strings.contains(out, "mv: Int = 10"), "expected mv: Int = 10, got:\n%s", out)
	testing.expectf(t, strings.contains(out, "st: FileStat ="), "expected st: FileStat, got:\n%s", out)
	testing.expectf(t, strings.contains(out, "sz: Int ="), "expected sz: Int, got:\n%s", out)
	testing.expectf(t, strings.contains(out, "inc: Int => Int ="), "expected inc: Int => Int, got:\n%s", out)
	testing.expectf(t, strings.contains(out, "g: String = \"hi Ada\""), "expected g: String from unannotated def, got:\n%s", out)
	testing.expectf(t, !strings.contains(out, ": Any"), "expected zero fallback ': Any' bindings in REPL session, got:\n%s", out)
}

@(test)
test_repl_docs_alias_and_language_construct_queries :: proc(t: ^testing.T) {
	// 1. Standalone stateless `format_repl_doc_query` (used directly by `stock docs <topic>`)
	{
		out_idx, ok_idx := format_repl_doc_query(ReplStateSnapshot{}, "syntax", false, context.temp_allocator)
		testing.expect(t, ok_idx, "expected 'syntax' index lookup to succeed")
		testing.expect(t, strings.contains(out_idx, "syntax — StOck Language Constructs & Keywords"), "expected syntax index header")
		testing.expect(t, strings.contains(out_idx, "case class") && strings.contains(out_idx, "comptime"), "expected construct topics in syntax index")

		out_match, ok_match := format_repl_doc_query(ReplStateSnapshot{}, "match", false, context.temp_allocator)
		testing.expect(t, ok_match, "expected 'match' construct lookup to succeed")
		testing.expect(t, strings.contains(out_match, "keyword match / case") && strings.contains(out_match, "Syntax & Example:"), "expected match doc & example")

		out_cc, ok_cc := format_repl_doc_query(ReplStateSnapshot{}, "case   class", false, context.temp_allocator)
		testing.expect(t, ok_cc, "expected 'case   class' construct lookup to succeed")
		testing.expect(t, strings.contains(out_cc, "keyword case class"), "expected case class doc")

		out_try, ok_try := format_repl_doc_query(ReplStateSnapshot{}, "?", false, context.temp_allocator)
		testing.expect(t, ok_try, "expected '?' operator construct lookup to succeed")
		testing.expect(t, strings.contains(out_try, "operator ?"), "expected ? operator doc")

		out_arrow, ok_arrow := format_repl_doc_query(ReplStateSnapshot{}, "->", false, context.temp_allocator)
		testing.expect(t, ok_arrow, "expected '->' operator alias lookup to succeed")
		testing.expect(t, strings.contains(out_arrow, "operators |> / ->"), "expected pipeline/tuple operator doc")

		_, ok_missing := format_repl_doc_query(ReplStateSnapshot{}, "__nonexistent_construct_xyz__", false, context.temp_allocator)
		testing.expect(t, !ok_missing, "expected unknown topic to return ok=false")
	}

	// 2. `:docs` alias + language constructs + session symbol shadowing in REPL
	script := `:docs match
:docs "case class"
:docs defer
def main(): Int = 77
:docs main
:docs @main
:quit
`
	out := run_scripted_repl(script, context.temp_allocator)
	testing.expect(t, strings.contains(out, "keyword match / case"), "expected :docs match output")
	testing.expect(t, strings.contains(out, "keyword case class"), "expected :docs \"case class\" output")
	testing.expect(t, strings.contains(out, "keyword defer"), "expected :docs defer output")
	testing.expectf(t, strings.contains(out, "def main(): Int"), "expected user-defined def main() to take precedence over alias 'main', got:\n%s", out)
	testing.expect(t, strings.contains(out, "annotation @main"), "expected :docs @main to still show @main annotation doc")

	// 3. `:docs` tab completion
	_, cands := compute_repl_completions(ReplStateSnapshot{}, ":docs com", len(":docs com"), context.temp_allocator)
	found_comptime := false
	for c in cands {
		if c.insert_text == "comptime" {
			found_comptime = true
		}
	}
	testing.expect(t, found_comptime, "expected ':docs com<Tab>' to complete 'comptime'")
}

@(test)
test_compiler_docs_json_dump_validity_and_completeness :: proc(t: ^testing.T) {
	raw_json := compile.format_compiler_docs_json(context.temp_allocator)
	testing.expect(t, len(raw_json) > 1000, "expected non-trivial JSON output")

	// Ensure HTML `<script type="application/json">` safety: no unescaped `</` anywhere in the payload
	testing.expect(t, !strings.contains(raw_json, "</"), "expected 'format_compiler_docs_json' to escape '</' as '<\\/' for safe HTML embedding")

	// Parse with Odin's RFC 8259 JSON parser to verify 100% syntactic validity
	parsed, jerr := json.parse(transmute([]u8)raw_json, allocator = context.temp_allocator)
	testing.expectf(t, jerr == .None, "expected valid JSON from format_compiler_docs_json, got error: %v", jerr)
	if jerr != .None {
		return
	}

	root, is_obj := parsed.(json.Object)
	testing.expect(t, is_obj, "expected root JSON value to be an Object")
	if !is_obj {
		return
	}

	ver, ok_ver := root["version"].(json.String)
	testing.expect(t, ok_ver && ver == utils.STOCK_VERSION, "expected version field matching STOCK_VERSION")

	lex_obj, ok_lex := root["lexer"].(json.Object)
	testing.expect(t, ok_lex, "expected lexer object")
	if ok_lex {
		kws, ok_kw := lex_obj["keywords"].(json.Array)
		ops_arr, ok_op := lex_obj["operators"].(json.Array)
		testing.expect(t, ok_kw && len(kws) >= 30, "expected >= 30 active lexer keywords")
		testing.expect(t, ok_op && len(ops_arr) >= 30, "expected >= 30 active lexer operators")
	}

	constructs, ok_c := root["constructs"].(json.Array)
	testing.expect(t, ok_c && len(constructs) == len(compile.LANGUAGE_CONSTRUCT_DOCS), "expected all language constructs in JSON")

	prelude, ok_p := root["prelude"].(json.Array)
	testing.expect(t, ok_p && len(prelude) == len(compile.PRELUDE_FUNCTIONS), "expected all prelude functions in JSON")

	prims, ok_pr := root["primitives"].(json.Array)
	testing.expect(t, ok_pr && len(prims) >= 14, "expected all built-in primitive types in JSON")

	imports, ok_im := root["imports"].(json.Array)
	testing.expect(t, ok_im && len(imports) == len(compile.STDLIB_IMPORT_OVERVIEWS), "expected all 26 std.* import overviews in JSON")

	symbols, ok_sy := root["symbols"].(json.Array)
	testing.expect(t, ok_sy && len(symbols) >= 65, "expected complete stdlib symbol directory in JSON")
}
