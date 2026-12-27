package repl

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:testing"
import "core:unicode/utf8"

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
	testing.expect(t, strings.contains(out, "[List, Array, ArrayBuffer, Deque, PriorityQueue, Map, MutableMap, Set, MutableSet, Iterator, View, Ordering]"), "expected std.collections exported items including MutableSet and View in :doc std")
	testing.expect(t, strings.contains(out, "[Cli, Args, CliSpec, ParsedArgs]"), "expected std.cli exported items including Args in :doc std")
	testing.expect(t, strings.contains(out, "[Gzip, Zlib, Deflate]"), "expected std.compress exported items in :doc std")
	testing.expect(t, strings.contains(out, "[Tar, TarEntry, Zip, ZipEntry]"), "expected std.archive exported items in :doc std")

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
		testing.expect(t, strings.contains(out_idx, "Reserved Lexer Keywords (39") && strings.contains(out_idx, "end"), "expected reserved keywords including 'end' in syntax index")
		testing.expect(t, strings.contains(out_idx, "case class") && strings.contains(out_idx, "comptime"), "expected construct topics in syntax index")

		out_kws, ok_kws := format_repl_doc_query(ReplStateSnapshot{}, "keywords", false, context.temp_allocator)
		out_end, ok_end := format_repl_doc_query(ReplStateSnapshot{}, "end", false, context.temp_allocator)
		testing.expect(t, ok_kws && ok_end && out_kws == out_end, "expected 'keywords' and 'end' doc queries to render reserved keywords card")
		testing.expect(t, strings.contains(out_kws, "reference keywords") && strings.contains(out_kws, "val `end` = 100"), "expected reserved keywords card content")

		out_ab, ok_ab := format_repl_doc_query(ReplStateSnapshot{}, "ArrayBuffer", false, context.temp_allocator)
		testing.expect(t, ok_ab && strings.contains(out_ab, "def distinct: ArrayBuffer[T]") && strings.contains(out_ab, "def sorted: ArrayBuffer[T]") && strings.contains(out_ab, "def map[U](fn: T => U): ArrayBuffer[U]"), "expected ArrayBuffer doc to show ArrayBuffer return types on map/distinct/sorted")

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

@(test)
test_repl_smart_auto_indent_and_continuation :: proc(t: ^testing.T) {
	// 1. Block openers, quotes before `//` trailing comments, nested `if`/`else`, and `return` auto-dedent
	l1 := `def classify(x: Int, tag: String = "a // b"): String = // header comment`
	testing.expect(t, needs_more_input(l1, l1, 1), "expected block opener before trailing comment to continue")
	testing.expect_value(t, compute_next_line_indent(l1), "    ")

	c2 := fmt.tprintf("%s\n    if x > 0 then", l1)
	testing.expect_value(t, compute_next_line_indent(c2), "        ")

	c3 := fmt.tprintf("%s\n        return \"pos\"", c2)
	opts_after_ret := compute_continuation_read_options(c3)
	testing.expect_value(t, opts_after_ret.initial_indent, "    ")

	// 2. Live `else` auto-dedent (on Space and on Enter, without misfiring on `elsewhere`)
	if_chunk := "if x > 0 then\n    \"pos\""
	if_opts := compute_continuation_read_options(if_chunk)
	testing.expect_value(t, if_opts.initial_indent, "    ")
	testing.expect(t, if_opts.allow_else_dedent, "expected allow_else_dedent after then-branch body")

	ed: LineEditor
	init_line_editor(&ed, "")
	defer destroy_line_editor(&ed)

	// `    else` + Enter -> snaps to `else`
	editor_prepare_line(&ed, if_opts)
	for ch in transmute([]u8)string("else") {
		buf1 := [1]u8{ch}
		editor_insert_char_with_smart_dedent(&ed, buf1[:])
	}
	testing.expect_value(t, editor_line(&ed), "    else")
	testing.expect(t, editor_apply_enter_smart_dedent(&ed), "expected Enter on '    else' to dedent")
	testing.expect_value(t, editor_line(&ed), "else")

	// `    elsewhere ` -> must NOT dedent!
	editor_prepare_line(&ed, if_opts)
	for ch in transmute([]u8)string("elsewhere ") {
		buf1 := [1]u8{ch}
		editor_insert_char_with_smart_dedent(&ed, buf1[:])
	}
	testing.expect_value(t, editor_line(&ed), "    elsewhere ")

	// `    else ` -> snaps immediately on Space so `else if ...` lands at outer indent
	editor_prepare_line(&ed, if_opts)
	for ch in transmute([]u8)string("else ") {
		buf1 := [1]u8{ch}
		editor_insert_char_with_smart_dedent(&ed, buf1[:])
	}
	testing.expect_value(t, editor_line(&ed), "else ")

	// 3. Live `case` auto-dedent inside `match` arms
	match_chunk := "x match\n    case 1 =>\n        println(\"one\")"
	m_opts := compute_continuation_read_options(match_chunk)
	testing.expect_value(t, m_opts.initial_indent, "        ")
	testing.expect(t, m_opts.allow_case_dedent, "expected allow_case_dedent inside case arm body")
	editor_prepare_line(&ed, m_opts)
	for ch in transmute([]u8)string("case ") {
		buf1 := [1]u8{ch}
		editor_insert_char_with_smart_dedent(&ed, buf1[:])
	}
	testing.expect_value(t, editor_line(&ed), "    case ")

	// 4. Multi-line `for` / `yield` auto-dedent
	for_chunk := "for\n    a <- 1 to 2\n    b <- 1 to 2"
	testing.expect(t, needs_more_input("for", "for", 1), "expected bare 'for' line to continue")
	f_opts := compute_continuation_read_options(for_chunk)
	testing.expect_value(t, f_opts.initial_indent, "    ")
	testing.expect(t, f_opts.allow_yield_dedent, "expected allow_yield_dedent inside multi-line for clauses")
	editor_prepare_line(&ed, f_opts)
	for ch in transmute([]u8)string("yield ") {
		buf1 := [1]u8{ch}
		editor_insert_char_with_smart_dedent(&ed, buf1[:])
	}
	testing.expect_value(t, editor_line(&ed), "yield ")

	// 5. Multi-line delimiters: closing `)` snaps to opener indent, and `): Int =` indents body to 4 (not 8!)
	p_chunk := "def add(\n    a: Int,\n    b: Int"
	p_opts := compute_continuation_read_options(p_chunk)
	testing.expect_value(t, p_opts.initial_indent, "    ")
	testing.expect_value(t, p_opts.paren_dedent_cols, 0)
	editor_prepare_line(&ed, p_opts)
	rparen := [1]u8{')'}
	editor_insert_char_with_smart_dedent(&ed, rparen[:])
	testing.expect_value(t, editor_line(&ed), ")")

	p_closed_opener := "def add(\n    a: Int,\n    b: Int): Int ="
	testing.expect_value(t, compute_next_line_indent(p_closed_opener), "    ")

	// Top-level multi-line delimiter expression evaluates immediately once closed at col 0
	list_closed := "val xs = List(\n    1,\n    2\n)"
	testing.expect(t, !needs_more_input(list_closed, ")", 4), "expected closed top-level List(...) to submit without extra blank line")

	// 6. Trailing dot/operator continuations, tab-style preservation & raw triple-quoted strings
	testing.expect(t, needs_more_input("List(1, 2, 3).", "List(1, 2, 3).", 1), "expected trailing '.' to continue")
	testing.expect_value(t, compute_next_line_indent("List(1, 2, 3)."), "    ")
	testing.expect(t, needs_more_input("10 |>", "10 |>", 1), "expected trailing '|>' to continue")
	testing.expect(t, needs_more_input("@main", "@main", 1), "expected standalone '@main' annotation to continue")

	tab_chunk := "enum Color:\n\tcase Red"
	tab_opts := compute_continuation_read_options(tab_chunk)
	testing.expect_value(t, tab_opts.indent_unit, "\t")
	testing.expect_value(t, tab_opts.initial_indent, "\t")

	raw_str_chunk := "val s = \"\"\"\nhello"
	testing.expect(t, needs_more_input(raw_str_chunk, "hello", 2), "expected unclosed triple string to continue")
	testing.expect_value(t, compute_next_line_indent(raw_str_chunk), "")
}

@(test)
test_line_editor_soft_tabs_ghost_paste_and_highlighting :: proc(t: ^testing.T) {
	ed: LineEditor
	init_line_editor(&ed, "")
	defer destroy_line_editor(&ed)

	// 1. Soft-tab Backspace, Tab indent snapping, and Shift+Tab dedent
	editor_insert_str(&ed, "        ")
	testing.expect(t, editor_backspace(&ed), "expected soft-tab backspace 8 -> 4")
	testing.expect_value(t, editor_line(&ed), "    ")
	testing.expect(t, editor_backspace(&ed), "expected soft-tab backspace 4 -> 0")
	testing.expect_value(t, editor_line(&ed), "")

	editor_insert_str(&ed, "  ")
	tab_changed, _ := editor_apply_tab_completion(&ed, false, context.temp_allocator)
	testing.expect(t, tab_changed, "expected Tab in leading spaces to snap 2 -> 4")
	testing.expect_value(t, editor_line(&ed), "    ")
	editor_insert_str(&ed, "    println(x)")
	testing.expect(t, editor_dedent_line(&ed), "expected Shift+Tab dedent 8 -> 4 preserving suffix")
	testing.expect_value(t, editor_line(&ed), "    println(x)")

	// 2. Inline history ghost autosuggestions (word-by-word & full accept)
	editor_add_history(&ed, "val scores = List(72, 88, 95)")
	editor_reset_line(&ed)
	editor_insert_str(&ed, "    ")
	testing.expect_value(t, editor_find_autosuggestion(&ed), "") // no ghost text on pure whitespace!

	editor_reset_line(&ed)
	editor_insert_str(&ed, "val sco")
	testing.expect_value(t, editor_find_autosuggestion(&ed), "res = List(72, 88, 95)")
	testing.expect(t, editor_accept_autosuggestion(&ed, true), "expected word-only ghost accept")
	testing.expect_value(t, editor_line(&ed), "val scores")
	testing.expect(t, editor_accept_autosuggestion(&ed, false), "expected full ghost accept")
	testing.expect_value(t, editor_line(&ed), "val scores = List(72, 88, 95)")

	// 3. Bracketed paste (suppresses staircase double-indent and preserves blank lines in multi-line paste)
	opts := default_line_read_options(true)
	opts.initial_indent = "    "
	editor_prepare_line(&ed, opts)
	submit1 := editor_ingest_bracketed_paste(&ed, "    val single = 1")
	testing.expect(t, !submit1, "expected single-line paste without newline not to auto-submit")
	testing.expect_value(t, editor_line(&ed), "    val single = 1")

	editor_reset_line(&ed)
	multi_paste := "enum Shape:\r\n\tcase Circle(r: Double)\r\n\r\n\tdef isRound: Boolean = true\r\n"
	submit2 := editor_ingest_bracketed_paste(&ed, multi_paste)
	testing.expect(t, submit2, "expected multi-line paste to submit first line and queue rest")
	testing.expect_value(t, editor_line(&ed), "enum Shape:")
	p1, ok1 := editor_pop_pending_paste_line(&ed, context.temp_allocator)
	p2, ok2 := editor_pop_pending_paste_line(&ed, context.temp_allocator)
	p3, ok3 := editor_pop_pending_paste_line(&ed, context.temp_allocator)
	_, ok4 := editor_pop_pending_paste_line(&ed, context.temp_allocator)
	testing.expect(t, ok1 && p1 == "\tcase Circle(r: Double)", "expected queued line 1 with tab intact")
	testing.expect(t, ok2 && p2 == "", "expected queued blank line preserved")
	testing.expect(t, ok3 && p3 == "\tdef isRound: Boolean = true", "expected queued line 3")
	testing.expect(t, !ok4, "expected paste queue empty after trailing newline stripped")

	// 4. Matching bracket finder & syntax highlighting column width invariance
	sample_line := `val ok = foo("ignore ) here", (1 + 2)) // ) in comment`
	ma, mb, epos := find_matching_delimiter(sample_line, 37, true) // cursor on outer ')'
	testing.expect_value(t, ma, 12)
	testing.expect_value(t, mb, 37)
	testing.expect_value(t, epos, -1)

	_, _, bad_pos := find_matching_delimiter("1 + 2)", 6, true)
	testing.expect_value(t, bad_pos, 5)

	hb := strings.builder_make(context.temp_allocator)
	write_syntax_highlighted_line(&hb, sample_line, ma, mb, epos)
	highlighted := strings.to_string(hb)
	testing.expect(t, strings.contains(highlighted, "\x1b["), "expected ANSI color escapes in highlighted output")
	testing.expect_value(t, display_col_width(highlighted), display_col_width(sample_line))
}

@(test)
test_repl_pattern_destructuring_rebind_and_qol_commands :: proc(t: ^testing.T) {
	tdir, _ := os.temp_dir(context.temp_allocator)
	saved_st := fmt.tprintf("%s/stock_repl_saved_%d.st", tdir, os.get_pid())
	reload_st := fmt.tprintf("%s/stock_repl_reload_%d.st", tdir, os.get_pid())
	defer _ = os.remove(saved_st)
	defer _ = os.remove(reload_st)

	_ = os.write_entire_file(reload_st, transmute([]u8)string("def versionNum(): Int = 1\n"))

	script := fmt.tprintf(
`val (a, b) = (10, "stock")
val (a, b) = (b, a)
val h :: tail = List(7, 8, 9)
val x = "hello"
val x = x.length + 1
:paste
case class Pair(left: Int, right: Int):
	def sum: Int = left + right

object Pair:
	def unit: Pair = Pair(1, 1)

val p = Pair.unit
val pSum = p.sum
:end
:vars pSum
:decls Pair
:fmt Pair
:fmt def messy(n:Int):Int={{n+1}}
:time (1 to 100).foldLeft(0, _ + _)
:save %s
:undef pSum
:vars pSum
:reset
:load %s
Pair.unit.sum + x
:load %s
versionNum()
:quit
`, saved_st, saved_st, reload_st)

	out := run_scripted_repl(script, context.temp_allocator)

	// 1. Pattern destructuring + swap + list cons + type-changing val rebinding
	testing.expectf(t, strings.contains(out, "a: Int = 10") && strings.contains(out, "b: String = \"stock\""), "expected tuple destructuring bindings, got:\n%s", out)
	testing.expectf(t, strings.contains(out, "a: String = \"stock\"") && strings.contains(out, "b: Int = 10"), "expected swapped destructuring bindings, got:\n%s", out)
	testing.expectf(t, strings.contains(out, "h: Int = 7") && strings.contains(out, "tail: List[Int] = List(8, 9)"), "expected cons destructuring bindings, got:\n%s", out)
	testing.expectf(t, strings.contains(out, "x: String = \"hello\"") && strings.contains(out, "x: Int = 6"), "expected type-changing val x = x.length + 1, got:\n%s", out)

	// 2. `:paste` multi-declaration with blank lines + multi-val persistence
	testing.expectf(t, strings.contains(out, "defined case class Pair") && strings.contains(out, "defined object Pair"), "expected :paste companion declarations, got:\n%s", out)
	testing.expectf(t, strings.contains(out, "p: Pair = Pair(1, 1)") && strings.contains(out, "pSum: Int = 2"), "expected :paste val bindings to persist, got:\n%s", out)

	// 3. `:vars <filter>` with live values, `:decls <filter>` with clean headers, `:fmt`, `:time`, `:save`, `:undef`
	testing.expectf(t, strings.contains(out, "val pSum: Int = 2"), "expected :vars pSum to display live value '= 2', got:\n%s", out)
	testing.expectf(t, strings.contains(out, "case class Pair(left: Int, right: Int)") && !strings.contains(out, "type:Pair"), "expected clean header in :decls Pair, got:\n%s", out)
	testing.expectf(t, strings.contains(out, "def messy(n: Int): Int ="), "expected :fmt to canonically format inline code, got:\n%s", out)
	testing.expectf(t, strings.contains(out, "5050") && strings.contains(out, "Elapsed:"), "expected :time result 5050 and Elapsed line, got:\n%s", out)
	testing.expectf(t, strings.contains(out, "saved session to "), "expected :save confirmation, got:\n%s", out)
	testing.expectf(t, strings.contains(out, "undefined pSum") && strings.contains(out, "(no matching bindings)"), "expected :undef pSum to remove binding, got:\n%s", out)
	testing.expectf(t, strings.contains(out, "Int = 8"), "expected reloaded :save file to evaluate Pair.unit.sum + x == 8, got:\n%s", out)
	testing.expectf(t, strings.contains(out, "Int = 1"), "expected initial versionNum() == 1, got:\n%s", out)

	// 4. Verify `:reload` (`:r`) picks up file edits on disk + continuation-line local param Tab completion
	sess: ReplSession
	init_session(&sess, true)
	defer destroy_session(&sess)
	_ = eval_chunk(&sess, fmt.tprintf(":load %s", reload_st))
	_ = eval_chunk(&sess, "versionNum()")
	_ = os.write_entire_file(reload_st, transmute([]u8)string("def versionNum(): Int = 99\n"))
	_ = eval_chunk(&sess, ":r")
	_ = eval_chunk(&sess, "versionNum()")
	reload_out := strings.to_string(sess.out_builder)
	testing.expectf(t, strings.contains(reload_out, "Int = 1") && strings.contains(reload_out, "Int = 99"), "expected :r to reload updated file on disk, got:\n%s", reload_out)

	_ = eval_chunk(&sess, "case class Wallet(balanceCents: Int)")
	sess.pending_chunk = "def readWallet(wParam: Wallet): Int ="
	_, dot_cands := compute_repl_completions(session_state_snapshot(&sess), "    wParam.bal", len("    wParam.bal"), context.temp_allocator)
	testing.expect(t, len(dot_cands) == 1 && dot_cands[0].insert_text == "balanceCents", "expected dot completion on local param inside space-indented pending_chunk")
	_, scope_cands := compute_repl_completions(session_state_snapshot(&sess), "    wPa", len("    wPa"), context.temp_allocator)
	found_param := false
	for c in scope_cands {
		if c.insert_text == "wParam" do found_param = true
	}
	testing.expect(t, found_param, "expected scope completion of local param inside space-indented pending_chunk")
}

// Minimal VT100 screen grid simulator supporting both delayed-wrap (`xenl` / pending_wrap)
// and immediate-wrap terminal behaviors for deterministic multi-row line-editor testing.
SimTermGrid :: struct {
	cols:              int,
	rows:              int,
	row:               int,
	col:               int,
	pending_wrap:      bool,
	pending_wrap_mode: bool,
	cells:             []rune, // row * cols + col (`0` denotes right-half cell of a 2-col wide rune)
}

make_sim_term :: proc(cols: int, rows: int, pending_wrap_mode: bool, alloc := context.temp_allocator) -> SimTermGrid {
	g := SimTermGrid {
		cols              = cols,
		rows              = rows,
		pending_wrap_mode = pending_wrap_mode,
		cells             = make([]rune, cols * rows, alloc),
	}
	for i in 0 ..< len(g.cells) {
		g.cells[i] = ' '
	}
	return g
}

sim_term_feed :: proc(g: ^SimTermGrid, seq: string) {
	i := 0
	for i < len(seq) {
		ch := seq[i]
		if ch == '\r' {
			g.col = 0
			g.pending_wrap = false
			i += 1
			continue
		}
		if ch == '\n' {
			g.pending_wrap = false
			g.row = min(g.rows - 1, g.row + 1)
			i += 1
			continue
		}
		if ch == 0x1b && i + 1 < len(seq) && seq[i + 1] == '[' {
			j := i + 2
			for j < len(seq) && !((seq[j] >= 'A' && seq[j] <= 'Z') || (seq[j] >= 'a' && seq[j] <= 'z')) {
				j += 1
			}
			if j >= len(seq) {
				break
			}
			cmd := seq[j]
			param_str := seq[i + 2 : j]
			n := 1
			if len(param_str) > 0 {
				if parsed, ok := strconv.parse_int(param_str); ok {
					n = parsed
				}
			}
			switch cmd {
			case 'A':
				g.pending_wrap = false
				g.row = max(0, g.row - max(n, 1))
			case 'B':
				g.pending_wrap = false
				g.row = min(g.rows - 1, g.row + max(n, 1))
			case 'C':
				g.pending_wrap = false
				g.col = min(g.cols - 1, g.col + max(n, 1))
			case 'D':
				g.pending_wrap = false
				g.col = max(0, g.col - max(n, 1))
			case 'J':
				g.pending_wrap = false
				for c := g.col; c < g.cols; c += 1 {
					g.cells[g.row * g.cols + c] = ' '
				}
				for r := g.row + 1; r < g.rows; r += 1 {
					for c := 0; c < g.cols; c += 1 {
						g.cells[r * g.cols + c] = ' '
					}
				}
			case 'K':
				g.pending_wrap = false
				for c := g.col; c < g.cols; c += 1 {
					g.cells[g.row * g.cols + c] = ' '
				}
			case 'm':
				// SGR attributes do not alter cursor or pending_wrap state
			}
			i = j + 1
			continue
		}

		r, rw_bytes := utf8.decode_rune_in_string(seq[i:])
		i += max(rw_bytes, 1)
		w := rune_display_width(r)
		if w <= 0 {
			continue
		}
		if g.pending_wrap {
			g.row = min(g.rows - 1, g.row + 1)
			g.col = 0
			g.pending_wrap = false
		}
		if w == 2 && g.cols >= 2 && g.col + 2 > g.cols {
			g.cells[g.row * g.cols + g.col] = ' '
			g.row = min(g.rows - 1, g.row + 1)
			g.col = 0
		}
		g.cells[g.row * g.cols + g.col] = r
		if w == 2 && g.col + 1 < g.cols {
			g.cells[g.row * g.cols + g.col + 1] = 0
		}
		if g.col + w >= g.cols {
			if g.pending_wrap_mode {
				g.col = g.cols - 1
				g.pending_wrap = true
			} else {
				g.row = min(g.rows - 1, g.row + 1)
				g.col = 0
			}
		} else {
			g.col += w
		}
	}
}

sim_term_row_text :: proc(g: ^SimTermGrid, r: int, alloc := context.temp_allocator) -> string {
	b := strings.builder_make(alloc)
	for c in 0 ..< g.cols {
		cell := g.cells[r * g.cols + c]
		if cell != 0 {
			strings.write_rune(&b, cell)
		}
	}
	return strings.trim_right(strings.to_string(b), " ")
}

@(test)
test_line_editor_wrapped_line_navigation_and_editing :: proc(t: ^testing.T) {
	// Test against both standard `xenl` delayed-wrap and immediate-wrap terminal models
	for pending_mode in ([2]bool{true, false}) {
		term_w :: 24
		term_h :: 16
		sim := make_sim_term(term_w, term_h, pending_mode)

		ed: LineEditor
		init_line_editor(&ed, "")
		defer destroy_line_editor(&ed)
		ed.use_color = true
		ed.render_line_fn = repl_render_highlighted_line

		prompt_colored := "\x1b[1;36mstock>\x1b[0m "
		prompt_plain := "stock> " // 7 cols

		assert_screen_matches_editor :: proc(
			t: ^testing.T,
			sim: ^SimTermGrid,
			ed: ^LineEditor,
			origin_row: int,
			prompt_plain: string,
			expected_ghost: string,
		) {
			// Build expected grid independently by laying out `prompt_plain + expanded(line) + expected_ghost`
			exp := make_sim_term(sim.cols, sim.rows, false)
			exp.row = origin_row
			sim_term_feed(&exp, prompt_plain)
			eb := strings.builder_make(context.temp_allocator)
			write_expanded_slice(&eb, editor_line(ed))
			sim_term_feed(&exp, strings.to_string(eb))
			if len(expected_ghost) > 0 {
				sim_term_feed(&exp, expected_ghost)
			}

			for r in origin_row ..< sim.rows {
				got_r := sim_term_row_text(sim, r)
				exp_r := sim_term_row_text(&exp, r)
				testing.expectf(
					t,
					got_r == exp_r,
					"wrapped screen row %d mismatch (pending_wrap=%v, cursor=%d, len=%d):\n  got: %q\n  exp: %q",
					r, sim.pending_wrap_mode, ed.cursor, len(ed.buf), got_r, exp_r,
				)
			}

			// Verify hardware cursor position matches logical `ed.cursor`
			line := editor_line(ed)
			p0 := advance_display_pos(TermCursorPos{0, 0}, prompt_plain, sim.cols)
			cpos := advance_display_pos(p0, line[:ed.cursor], sim.cols)
			if ed.cursor < len(line) && line[ed.cursor] != '\t' {
				nr, _ := utf8.decode_rune_in_string(line[ed.cursor:])
				rw := rune_display_width(nr)
				if rw > 1 && sim.cols >= rw && cpos.col + rw > sim.cols {
					cpos.row += 1
					cpos.col = 0
				}
			}
			testing.expectf(
				t,
				sim.row == origin_row + cpos.row && sim.col == cpos.col && !sim.pending_wrap,
				"cursor mismatch (pending_wrap=%v, byte_cursor=%d): got (%d, %d, pw=%v), expected (%d, %d)",
				sim.pending_wrap_mode, ed.cursor, sim.row, sim.col, sim.pending_wrap, origin_row + cpos.row, cpos.col,
			)
		}

		// Seed a long history entry so inline ghost autosuggestions also activate while typing
		long_hist := `val resultValue = List(10, 20, 30).map(x => x * 2).filter(_ > 25)`
		editor_add_history(&ed, long_hist)
		editor_add_history(&ed, "val short = 1")
		editor_reset_line(&ed)
		editor_reset_render_state(&ed)

		current_expected_ghost :: proc(ed: ^LineEditor, prompt_plain: string, term_w: int) -> string {
			if !ed.use_color || ed.cursor != len(ed.buf) {
				return ""
			}
			g := editor_find_autosuggestion(ed)
			if len(g) == 0 {
				return ""
			}
			p0 := advance_display_pos(TermCursorPos{0, 0}, prompt_plain, term_w)
			le := advance_display_pos(p0, editor_line(ed), term_w)
			gt, _ := clamp_ghost_to_columns(g, term_w - 1 - le.col, context.temp_allocator)
			return gt
		}

		// 1. Initial empty prompt render
		sim_term_feed(&sim, build_redraw_prompt_sequence(&ed, prompt_colored, term_w))
		assert_screen_matches_editor(t, &sim, &ed, 0, prompt_plain, "")

		// 2. Type a 3-row wrapped line with a typo near the start (`"vla "` instead of `"val "`),
		// crossing exact wrap multiples (cols 24, 48, 72) character-by-character.
		typo_line := `vla totalScore = (100 + 200 + 300) * (4 + 5) + 999`
		for i := 0; i < len(typo_line); i += 1 {
			ch := [1]u8{typo_line[i]}
			editor_insert_char_with_smart_dedent(&ed, ch[:])
			sim_term_feed(&sim, build_redraw_prompt_sequence(&ed, prompt_colored, term_w))
			assert_screen_matches_editor(t, &sim, &ed, 0, prompt_plain, current_expected_ghost(&ed, prompt_plain, term_w))
		}
		testing.expect(t, ed.rendered_end_row >= 2, "expected test line to wrap across at least 3 rows")

		// 3. Move cursor left one arrow key at a time all the way back to byte 0:
		// prompt MUST stay anchored at row 0 without ever reprinting onto lower rows!
		for editor_move_left(&ed) {
			sim_term_feed(&sim, build_redraw_prompt_sequence(&ed, prompt_colored, term_w))
			assert_screen_matches_editor(t, &sim, &ed, 0, prompt_plain, "")
		}
		testing.expect_value(t, ed.cursor, 0)

		// 4. Navigate to `"vla"` at the beginning, delete `"la"`, and insert `"al"` while wrapped
		for _ in 0 ..< 3 {
			editor_move_right(&ed)
			sim_term_feed(&sim, build_redraw_prompt_sequence(&ed, prompt_colored, term_w))
			assert_screen_matches_editor(t, &sim, &ed, 0, prompt_plain, "")
		}
		editor_backspace(&ed)
		sim_term_feed(&sim, build_redraw_prompt_sequence(&ed, prompt_colored, term_w))
		assert_screen_matches_editor(t, &sim, &ed, 0, prompt_plain, "")
		editor_backspace(&ed)
		sim_term_feed(&sim, build_redraw_prompt_sequence(&ed, prompt_colored, term_w))
		assert_screen_matches_editor(t, &sim, &ed, 0, prompt_plain, "")

		for bch in ([2]u8{'a', 'l'}) {
			ch := [1]u8{bch}
			editor_insert_bytes(&ed, ch[:])
			sim_term_feed(&sim, build_redraw_prompt_sequence(&ed, prompt_colored, term_w))
			assert_screen_matches_editor(t, &sim, &ed, 0, prompt_plain, "")
		}
		testing.expect(t, strings.has_prefix(editor_line(&ed), "val totalScore"), "expected typo fixed at start of wrapped line")

		// 5. Word-right / Word-left / Home / End / Delete / Kill across wrapped rows
		editor_move_word_right(&ed)
		sim_term_feed(&sim, build_redraw_prompt_sequence(&ed, prompt_colored, term_w))
		assert_screen_matches_editor(t, &sim, &ed, 0, prompt_plain, "")

		editor_move_end(&ed)
		sim_term_feed(&sim, build_redraw_prompt_sequence(&ed, prompt_colored, term_w))
		assert_screen_matches_editor(t, &sim, &ed, 0, prompt_plain, "")

		editor_move_word_left(&ed)
		sim_term_feed(&sim, build_redraw_prompt_sequence(&ed, prompt_colored, term_w))
		assert_screen_matches_editor(t, &sim, &ed, 0, prompt_plain, "")

		editor_move_home(&ed)
		sim_term_feed(&sim, build_redraw_prompt_sequence(&ed, prompt_colored, term_w))
		assert_screen_matches_editor(t, &sim, &ed, 0, prompt_plain, "")

		// 6. Shrink across exact wrap boundary `2 * term_w` (48 cols -> 47 -> 24 -> 23) and verify zero stale cells
		editor_set_line(&ed, strings.repeat("x", term_w * 2 - len(prompt_plain) + 1, context.temp_allocator)) // 49 total cols
		ed.cursor = 2
		sim_term_feed(&sim, build_redraw_prompt_sequence(&ed, prompt_colored, term_w))
		assert_screen_matches_editor(t, &sim, &ed, 0, prompt_plain, "")

		editor_delete_char(&ed) // 49 -> 48 total cols (exact multiple of term_w!)
		sim_term_feed(&sim, build_redraw_prompt_sequence(&ed, prompt_colored, term_w))
		assert_screen_matches_editor(t, &sim, &ed, 0, prompt_plain, "")

		editor_delete_char(&ed) // 48 -> 47 total cols
		sim_term_feed(&sim, build_redraw_prompt_sequence(&ed, prompt_colored, term_w))
		assert_screen_matches_editor(t, &sim, &ed, 0, prompt_plain, "")

		// 7. History Up/Down between 3-row wrapped entry and 1-row short entry, plus inline ghost on wrapped row
		testing.expect(t, editor_history_prev(&ed), "expected history prev 1")
		sim_term_feed(&sim, build_redraw_prompt_sequence(&ed, prompt_colored, term_w))
		assert_screen_matches_editor(t, &sim, &ed, 0, prompt_plain, "")

		testing.expect(t, editor_history_prev(&ed), "expected history prev 2 (long wrapped)")
		sim_term_feed(&sim, build_redraw_prompt_sequence(&ed, prompt_colored, term_w))
		assert_screen_matches_editor(t, &sim, &ed, 0, prompt_plain, "")

		// Move back to row 0 on the recalled long history line, then press Down to switch to the short 1-row entry
		ed.cursor = 4
		sim_term_feed(&sim, build_redraw_prompt_sequence(&ed, prompt_colored, term_w))
		assert_screen_matches_editor(t, &sim, &ed, 0, prompt_plain, "")

		testing.expect(t, editor_history_next(&ed), "expected history next back to short entry")
		sim_term_feed(&sim, build_redraw_prompt_sequence(&ed, prompt_colored, term_w))
		assert_screen_matches_editor(t, &sim, &ed, 0, prompt_plain, "")

		// Prefix of `long_hist` that already wraps onto row 1, verifying ghost text on wrapped row
		wrapped_prefix := long_hist[:28] // 7 + 28 = 35 cols -> row 1 col 11
		editor_set_line(&ed, wrapped_prefix)
		sim_term_feed(&sim, build_redraw_prompt_sequence(&ed, prompt_colored, term_w, true))
		rem_ghost, _ := clamp_ghost_to_columns(long_hist[28:], term_w - 1 - ((len(prompt_plain) + len(wrapped_prefix)) % term_w), context.temp_allocator)
		assert_screen_matches_editor(t, &sim, &ed, 0, prompt_plain, rem_ghost)

		// 8. UTF-8 multi-byte (`λ`), tab expansion (`\t`), and 2-col wide CJK (`你好`) wrapping at right margin
		utf8_line := "val λ = \"你好世界\"\t+ 42"
		editor_set_line(&ed, utf8_line)
		sim_term_feed(&sim, build_redraw_prompt_sequence(&ed, prompt_colored, term_w, false))
		assert_screen_matches_editor(t, &sim, &ed, 0, prompt_plain, "")
		for editor_move_left(&ed) {
			sim_term_feed(&sim, build_redraw_prompt_sequence(&ed, prompt_colored, term_w, false))
			assert_screen_matches_editor(t, &sim, &ed, 0, prompt_plain, "")
		}

		// 9. Reverse search (`Ctrl+R`) displaying a multi-row match and transitioning back to normal prompt
		sim_term_feed(&sim, build_reverse_search_sequence(&ed, "map", long_hist, true, term_w))
		editor_set_line(&ed, "val x = 1")
		sim_term_feed(&sim, build_redraw_prompt_sequence(&ed, prompt_colored, term_w, false))
		assert_screen_matches_editor(t, &sim, &ed, 0, prompt_plain, "")

		// 10. Submitting (`Enter`) while cursor sits on row 0 of a 3-row wrapped line must land below ALL wrapped rows
		editor_set_line(&ed, long_hist)
		ed.cursor = 3 // row 0!
		sim_term_feed(&sim, build_redraw_prompt_sequence(&ed, prompt_colored, term_w, false))
		assert_screen_matches_editor(t, &sim, &ed, 0, prompt_plain, "")
		expected_next_row := (len(prompt_plain) + len(long_hist) - 1) / term_w + 1
		sim_term_feed(&sim, build_finish_prompt_sequence(&ed, prompt_colored, term_w))
		testing.expect_value(t, sim.row, expected_next_row)
		testing.expect_value(t, sim.col, 0)

		// 11. Next prompt starts cleanly at `expected_next_row` without clobbering submitted multi-row line above
		origin2 := sim.row
		editor_reset_line(&ed)
		editor_set_line(&ed, strings.repeat("z", term_w - len(prompt_plain), context.temp_allocator)) // exact term_w cols!
		ed.cursor = 1
		sim_term_feed(&sim, build_redraw_prompt_sequence(&ed, prompt_colored, term_w, false))
		assert_screen_matches_editor(t, &sim, &ed, origin2, prompt_plain, "")
		// Submitting an exact `term_w`-column line lands on `origin2 + 1` (no spurious extra blank line!)
		sim_term_feed(&sim, build_finish_prompt_sequence(&ed, prompt_colored, term_w))
		testing.expect_value(t, sim.row, origin2 + 1)
		testing.expect_value(t, sim.col, 0)

		// 12. Tab completion menu & Ctrl+C interrupt from row 0 of a multi-row wrapped line
		origin3 := sim.row
		editor_reset_line(&ed)
		editor_set_line(&ed, typo_line) // 7 + 50 = 57 cols -> 3 rows (origin3 .. origin3 + 2)
		ed.cursor = 4 // row 0!
		sim_term_feed(&sim, build_redraw_prompt_sequence(&ed, prompt_colored, term_w, false))
		assert_screen_matches_editor(t, &sim, &ed, origin3, prompt_plain, "")

		sim_term_feed(&sim, build_advance_below_prompt_sequence(&ed))
		testing.expect_value(t, sim.row, origin3 + 3)
		testing.expect_value(t, sim.col, 0)
		sim_term_feed(&sim, "  candA  candB\r\n")
		origin4 := sim.row
		testing.expect_value(t, origin4, origin3 + 4)
		sim_term_feed(&sim, build_redraw_prompt_sequence(&ed, prompt_colored, term_w, false))
		assert_screen_matches_editor(t, &sim, &ed, origin4, prompt_plain, "")

		sim_term_feed(&sim, build_interrupt_prompt_sequence(&ed, prompt_colored, term_w))
		testing.expect_value(t, sim.row, origin4 + 3)
		testing.expect_value(t, sim.col, 0)
	}
}
