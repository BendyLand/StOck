package tests

import "core:encoding/json"
import "core:mem"
import "core:mem/virtual"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:testing"

import "../ast"
import "../compile"
import "../format"
import inst "../instructions"
import "../ops"
import "../parser"
import "../repl"
import "../testrunner"
import "../tokens"
import "../types"
import "../utils"
import "../vm"

// ============================================================================
// Isolated, Thread-Safe, Leak-Clean Test Harness for `odin test`
// ============================================================================

TestHarness :: struct {
	arena:   ^virtual.Arena,
	alloc:   mem.Allocator,
	tmp_dir: string,
}

init_test_harness :: proc(t: ^testing.T) -> TestHarness {
	arena := utils.make_arena()
	alloc := virtual.arena_allocator(arena)
	tmp_dir, err := os.make_directory_temp("", "stock-odin-suite-", alloc)
	testing.expectf(t, err == nil, "Failed to create isolated test directory: %v", err)
	return TestHarness{
		arena   = arena,
		alloc   = alloc,
		tmp_dir = tmp_dir,
	}
}

destroy_test_harness :: proc(h: ^TestHarness) {
	if h.tmp_dir != "" {
		_ = os.remove_all(h.tmp_dir)
	}
	ast.free_node_positions()
	utils.destroy_arena(h.arena)
}

run_stock_snippet :: proc(
	t: ^testing.T,
	h: ^TestHarness,
	filename: string,
	source: string,
	stdin_str: Maybe(string) = nil,
	cli_args: []string = nil,
	via_star: bool = false,
) -> string {
	src_path, _ := filepath.join({h.tmp_dir, filename}, h.alloc)
	werr := os.write_entire_file_from_string(src_path, source)
	testing.expectf(t, werr == nil, "Failed to write snippet '%s': %v", src_path, werr)

	target_path := src_path
	if via_star {
		star_path, _ := filepath.join({h.tmp_dir, strings.concatenate({filename, ".star"}, h.alloc)}, h.alloc)
		target_path = compile.compile_to_star(src_path, star_path, h.alloc)
	}

	bundle := compile.load_or_compile_target(target_path, h.alloc)
	defer delete(bundle.methods)

	state := vm.VM{
		program               = bundle.bytecode,
		methods               = bundle.methods,
		const_pool            = bundle.consts,
		stdin_override        = stdin_str,
		capture_stdout        = true,
		keep_alive_after_halt = true,
		program_args          = cli_args,
	}
	vm.run_vm(&state, h.alloc)
	out := strings.clone(string(state.captured_stdout[:]), h.alloc)
	state.keep_alive_after_halt = false
	vm.destroy_vm_state(&state)
	return out
}

// ============================================================================
// 1. Lexer & Indentation Suite
// ============================================================================

@(test)
test_suite_lexer_and_indentation :: proc(t: ^testing.T) {
	h := init_test_harness(t)
	defer destroy_test_harness(&h)

	src := `package demo

/* outer /* nested */ comment */
def compute(` + "`type`" + `: Int): Long =
	defer cleanup()
	val hex = 0xFF_00L
	val bin = 0b1010_0101
	hex + bin
`
	toks := tokens.lex(src, h.alloc, "lex_check.st")
	defer free(toks)

	testing.expect(t, len(toks^) > 15, "Expected non-trivial token stream")
	testing.expect_value(t, toks[0].kind, tokens.TokenKind.KwPackage)
	testing.expect_value(t, toks[1].lexeme, "demo")

	saw_backtick := false
	saw_defer := false
	saw_indent := false
	saw_dedent := false
	for tk in toks^ {
		if tk.is_backtick && tk.lexeme == "type" do saw_backtick = true
		if tk.kind == .KwDefer do saw_defer = true
		if tk.kind == .Indent do saw_indent = true
		if tk.kind == .Dedent do saw_dedent = true
	}
	testing.expect(t, saw_backtick, "Expected backtick-escaped identifier token")
	testing.expect(t, saw_defer, "Expected KwDefer token")
	testing.expect(t, saw_indent && saw_dedent, "Expected Indent and Dedent tokens")
}

// ============================================================================
// 2. Parser & AST Construction Suite
// ============================================================================

@(test)
test_suite_parser_and_ast :: proc(t: ^testing.T) {
	h := init_test_harness(t)
	defer destroy_test_harness(&h)

	src := `package demo
import std.fs.{Fs, SeekFrom}

enum Expr:
	case Lit(v: Int)
	case Add(a: Expr, b: Expr)

@main def run(args: List[String]): Unit =
	defer println("done")
	val xs = List(1, 2, 3).map(_ * 2)
`
	p_file, _ := filepath.join({h.tmp_dir, "ast_test.st"}, h.alloc)
	_ = os.write_entire_file_from_string(p_file, src)

	prog := parser.parse_file(p_file, h.alloc)
	testing.expect_value(t, prog.PackageName, "demo")
	testing.expect_value(t, len(prog.Imports), 1)
	testing.expect_value(t, len(prog.Decls), 2)

	ed, is_enum := prog.Decls[0].(ast.StEnumDecl)
	testing.expect(t, is_enum, "First top-level declaration should be StEnumDecl")
	testing.expect_value(t, ed.Name, "Expr")
	testing.expect_value(t, len(ed.Cases), 2)

	md, is_meth := prog.Decls[1].(ast.StMethodDecl)
	testing.expect(t, is_meth && md.IsMain, "Second top-level declaration should be @main StMethodDecl")
	testing.expect_value(t, len(md.Params), 1)
	blk, is_blk := md.Body^.(ast.StBlock)
	testing.expect(t, is_blk && len(blk.Stmts) == 2, "Expected 2 statements in @main body")
	_, is_defer := blk.Stmts[0].(ast.StDeferStmt)
	testing.expect(t, is_defer, "First statement in @main body should be StDeferStmt")
}

// ============================================================================
// 3. Stack VM Opcode & Frame Dispatch Suite
// ============================================================================

@(test)
test_suite_vm_opcodes_and_frames :: proc(t: ^testing.T) {
	h := init_test_harness(t)
	defer destroy_test_harness(&h)

	// Verify stack manipulation, arithmetic, call/return, and stdout capture
	a := types.data(i64(15), nil)
	b := types.data(i64(27), nil)
	labeled := []^inst.LabeledInstruction{
		inst.instruction(.Push, a, h.alloc),
		inst.instruction(.Push, b, h.alloc),
		inst.str_to_labeled_inst("entry", h.alloc),
		inst.instruction(.Call, types.data("add_fn", h.alloc), h.alloc),
		inst.instruction(.Halt, nil, h.alloc),
		inst.str_to_labeled_inst("add_fn", h.alloc),
		inst.instruction(.Add, nil, h.alloc),
		inst.instruction(.Return, nil, h.alloc),
	}
	bc := inst.resolve_labels(labeled, h.alloc)
	state := vm.VM{
		program               = bc,
		keep_alive_after_halt = true,
	}
	vm.run_vm(&state, h.alloc)
	testing.expect_value(t, state.sp, 1)
	testing.expect_value(t, state.stack[0].value.(i64), i64(42))
	state.keep_alive_after_halt = false
	vm.destroy_vm_state(&state)
}

// ============================================================================
// 4. Classes, Case Classes, Traits, Enums & Pattern Matching Suite
// ============================================================================

@(test)
test_suite_oop_traits_and_pattern_matching :: proc(t: ^testing.T) {
	h := init_test_harness(t)
	defer destroy_test_harness(&h)

	src := `
trait Measurable:
	def scale: Int = 2
	def metric(): Int

case class Vec2(x: Int, y: Int) extends Measurable:
	override def metric(): Int = (x + y) * scale

enum Tree:
	case Leaf(v: Int)
	case Node(left: Tree, right: Tree)

	def sum: Int = this match
		case Tree.Leaf(v)    => v
		case Tree.Node(l, r) => l.sum + r.sum

@main def run(): Unit =
	val v1 = Vec2(3, 4)
	val v2 = v1.copy(y = 10)
	val t = Tree.Node(Tree.Leaf(5), Tree.Node(Tree.Leaf(7), Tree.Leaf(8)))
	println(s"${v1.metric()}:${v2.metric()}:${v1 == Vec2(3, 4)}:${t.sum}")
`
	out := run_stock_snippet(t, &h, "oop.st", src, via_star = true)
	testing.expect_value(t, strings.trim_space(out), "14:26:true:20")
}

// ============================================================================
// 5. Closures, Upvalue Cells, Loops, & Block-Scoped `defer` Suite
// ============================================================================

@(test)
test_suite_closures_loops_and_defer :: proc(t: ^testing.T) {
	h := init_test_harness(t)
	defer destroy_test_harness(&h)

	src := `
def makeCounter(start: Int): () => Int =
	var n = start
	() =>
		n += 1
		n

def traceDefer(early: Boolean): String =
	val log = ArrayBuffer.empty[String]
	def inner(): Int =
		defer log.append("fn")
		val v = {
			defer log.append("b1")
			defer log.append("b2")
			if early then return 99
			10
		}
		for i <- 0 until 3 do
			defer log.append(s"L$i")
			if i == 1 then break
		v + 1
	val res = inner()
	s"$res:${log.mkString(",")}"

@main def run(): Unit =
	val c = makeCounter(10)
	val cVals = List(c(), c(), c()).mkString("-")
	val sq = for x <- 1 to 5 if x % 2 == 1 yield x * x
	println(s"$cVals|${sq.mkString(",")}|${traceDefer(false)}|${traceDefer(true)}")
`
	out := run_stock_snippet(t, &h, "closures_defer.st", src, via_star = true)
	testing.expect_value(
		t,
		strings.trim_space(out),
		"11-12-13|1,9,25|11:b2,b1,L0,L1,fn|99:b2,b1,fn",
	)
}

// ============================================================================
// 6. Multi-Package Resolution & `.star` Archive Wire Format Suite
// ============================================================================

@(test)
test_suite_packages_and_star_archive :: proc(t: ^testing.T) {
	h := init_test_harness(t)
	defer destroy_test_harness(&h)

	math_dir, _ := filepath.join({h.tmp_dir, "geom"}, h.alloc)
	app_dir, _ := filepath.join({h.tmp_dir, "app"}, h.alloc)
	_ = os.make_directory_all(math_dir)
	_ = os.make_directory_all(app_dir)

	geom_file, _ := filepath.join({math_dir, "rect.st"}, h.alloc)
	app_file, _ := filepath.join({app_dir, "main.st"}, h.alloc)

	_ = os.write_entire_file_from_string(geom_file, `package geom
private def bonus(): Int = 5
case class Rect(w: Int, h: Int):
	def area(): Int = w * h + bonus()
`)
	_ = os.write_entire_file_from_string(app_file, `package main
import g "../geom"
@main def run(): Unit =
	println(g.Rect(4, 6).area())
`)

	star_out, _ := filepath.join({h.tmp_dir, "app_bundle.star"}, h.alloc)
	written := compile.compile_to_star(app_dir, star_out, h.alloc)
	testing.expect_value(t, written, star_out)

	raw_star, rerr := os.read_entire_file_from_path(star_out, h.alloc)
	testing.expectf(t, rerr == nil && len(raw_star) >= 8, "Failed reading .star output: %v", rerr)
	testing.expect(t, inst.has_star_magic(raw_star), "Missing STAR header magic")
	testing.expect_value(t, raw_star[4], u8(1))

	bundle := compile.load_or_compile_target(star_out, h.alloc)
	defer delete(bundle.methods)
	state := vm.VM{
		program               = bundle.bytecode,
		methods               = bundle.methods,
		const_pool            = bundle.consts,
		capture_stdout        = true,
		keep_alive_after_halt = true,
	}
	vm.run_vm(&state, h.alloc)
	testing.expect_value(t, strings.trim_space(string(state.captured_stdout[:])), "29")
	state.keep_alive_after_halt = false
	vm.destroy_vm_state(&state)
}

// ============================================================================
// 7. Compile-Time (`comptime`) Folding & Constant Pool Serialization Suite
// ============================================================================

@(test)
test_suite_comptime_folding :: proc(t: ^testing.T) {
	h := init_test_harness(t)
	defer destroy_test_harness(&h)

	src := `
val CT_FIB = comptime:
	var a = 0
	var b = 1
	for _ <- 0 until 10 do
		val next = a + b
		a = b
		b = next
	a

val CT_BYTES = comptime Bytes.fromHex("DEADBEEF").unwrap
val CT_MAP = Map(("k1", 100), ("k2", 200))
val CT_SET = Set("x", "y")
val CT_RE = comptime Regex.compile("^item-([0-9]+)$").unwrap
val CT_PATH = comptime Path.join("dir", "sub", "../file.st")
val CT_DT = comptime DateTime.parseIso8601("2026-05-01T12:30:00.000Z").unwrap

@main def run(): Unit =
	println(s"$CT_FIB|${CT_BYTES.toHex}|${CT_MAP("k2")}|${CT_SET("x")}|${CT_RE.isMatch("item-42")}|$CT_PATH|${CT_DT.year}-${CT_DT.month}")
`
	src_path, _ := filepath.join({h.tmp_dir, "ct.st"}, h.alloc)
	star_path, _ := filepath.join({h.tmp_dir, "ct.star"}, h.alloc)
	_ = os.write_entire_file_from_string(src_path, src)
	_ = compile.compile_to_star(src_path, star_path, h.alloc)

	bc, methods, consts := inst.read_star_file(star_path, h.alloc)
	defer delete(methods)

	saw_bytes := false
	saw_map := false
	saw_set := false
	saw_regex := false
	for ce in consts {
		#partial switch ce.kind {
		case .Bytes: saw_bytes = true
		case .Map:   saw_map = true
		case .Set:   saw_set = true
		case .Regex: saw_regex = true
		}
	}
	testing.expect(t, saw_bytes && saw_map && saw_set && saw_regex, "Expected Bytes, Map, Set, and Regex entries in .star constant pool")

	state := vm.VM{
		program               = bc,
		methods               = methods,
		const_pool            = consts,
		capture_stdout        = true,
		keep_alive_after_halt = true,
	}
	vm.run_vm(&state, h.alloc)
	testing.expect_value(t, strings.trim_space(string(state.captured_stdout[:])), "55|deadbeef|200|true|true|dir/file.st|2026-5")
	state.keep_alive_after_halt = false
	vm.destroy_vm_state(&state)
}

// ============================================================================
// 8. Standard Stream I/O & Printf Formatting Suite
// ============================================================================

@(test)
test_suite_stdio_and_formatting :: proc(t: ^testing.T) {
	h := init_test_harness(t)
	defer destroy_test_harness(&h)

	src := `
@main def run(): Unit =
	val name = StdIn.readLine()
	val count = StdIn.readInt()
	val price = StdIn.readDouble()
	val buf = StdOut.buffer()
	buf.printf("%-5s|%04d|%+07.2f|%x|%o|%b|%c|%t|100%%", name, count, price, 254, 63, 13, 'Z', true)
	StdOut.writeBytes(Bytes.fromString("RAW:"))
	println(buf.output)
`
	out := run_stock_snippet(t, &h, "stdio_fmt.st", src, stdin_str = "item\n7\n12.5\n")
	testing.expect_value(t, strings.trim_space(out), "RAW:item |0007|+012.50|fe|77|1101|Z|true|100%")
}

// ============================================================================
// 9. Math Built-in Module Suite
// ============================================================================

@(test)
test_suite_math_module :: proc(t: ^testing.T) {
	h := init_test_harness(t)
	defer destroy_test_harness(&h)

	src := `
import std.math.*

@main def run(): Unit =
	assert(abs(-9) == 9 && abs(-2.5) == 2.5, "abs")
	assert(clamp(15, 0, 10) == 10 && signum(-8) == -1, "clamp/signum")
	assert(hypot(3.0, 4.0) == 5.0 && powInt(2, 10) == 1024, "hypot/powInt")
	assert(rint(2.5) == 2.0 && rint(3.5) == 4.0 && round(2.5) == 3, "rint/round")
	assert(floorDiv(-7, 3) == -3 && floorMod(-7, 3) == 2, "floorDiv/floorMod")
	assert(gcd(48, 18) == 6 && lcm(12, 18) == 36, "gcd/lcm")
	assert(bitCount(0b101101) == 4 && trailingZeros(40) == 3, "bits")
	Math.setSeed(99L)
	val a = Math.randomInt(1000)
	Math.setSeed(99L)
	assert(a == Math.randomInt(1000), "seeded PRNG")
	println("math-ok")
`
	out := run_stock_snippet(t, &h, "math.st", src)
	testing.expect_value(t, strings.trim_space(out), "math-ok")
}

// ============================================================================
// 10. Result, Error ADTs, Safe Parsers, & Native Bytes Suite
// ============================================================================

@(test)
test_suite_result_errors_and_bytes :: proc(t: ^testing.T) {
	h := init_test_harness(t)
	defer destroy_test_harness(&h)

	src := `
import std.errors.{IoError, NetError}

@main def run(): Unit =
	val r1: Result[Int, String] = Ok(21)
	val r2: Result[Int, String] = Err("bad")
	assert(r1.map(_ * 2).unwrap == 42 && r2.getOrElse(9) == 9, "Result combinators")
	assert(IoError.NotFound("x").kind == "NotFound" && NetError.TimedOut("t").message == "t", "Error ADTs")
	assert(" -42 ".toIntOpt == Some(-42) && "nan".toIntOpt == None && "true".toBooleanOpt == Some(true), "Safe parsers")

	val b = Bytes.alloc(16)
	b.writeU16BE(0, 0xABCD)
	b.writeI32LE(2, -98765)
	b.writeF64BE(6, 3.125)
	assert(b.readU16BE(0) == 0xABCD && b.readI32LE(2) == -98765 && b.readF64BE(6) == 3.125, "Bytes endian R/W")
	assert(Bytes(0xFF).decodeUtf8.isErr && Bytes.fromString("ok").toHex == "6f6b", "Bytes UTF-8/hex")
	println("bytes-ok")
`
	out := run_stock_snippet(t, &h, "bytes_res.st", src)
	testing.expect_value(t, strings.trim_space(out), "bytes-ok")
}

// ============================================================================
// 11. Collections, Deque, PriorityQueue, StringBuilder, Text Ops, & GC Suite
// ============================================================================

@(test)
test_suite_collections_text_and_gc :: proc(t: ^testing.T) {
	h := init_test_harness(t)
	defer destroy_test_harness(&h)

	src := `
case class Key(a: Int, b: String)

@main def run(): Unit =
	val mm = MutableMap.empty[Key, Int]
	mm(Key(1, "x")) = 10
	mm(Key(1, "x")) += 5
	assert(mm(Key(1, "x")) == 15, "MutableMap case-class key")

	val s = Set(1, 2, 3).union(Set(3, 4)).intersect(Set(2, 4, 8))
	assert(s == Set(4, 2), "Set ops")

	val dq = Deque(2, 3)
	dq.pushFront(1).pushBack(4)
	assert(dq.popFront() == 1 && dq.popBack() == 4 && dq.toList == List(2, 3), "Deque")

	val pq = PriorityQueue(9, 1, 5, 3)
	assert(pq.drainToList() == List(1, 3, 5, 9), "PriorityQueue")

	val sb = StringBuilder()
	sb.append("ab").appendChar('c').reverse()
	assert(sb.toString == "cba", "StringBuilder")

	assert("  a,b,c  ".trim.split(",").map(_.toUpperCase) == List("A", "B", "C"), "String/Seq ops")

	// Trigger mark-and-sweep GC cycles while holding live collection roots
	var acc = 0
	for i <- 0 until 5500 do
		val transient = List(i, i + 1).map(_ + 1)
		acc += transient.head - 1
	assert(acc == (5499 * 5500) / 2 && mm(Key(1, "x")) == 15, "GC root preservation")
	println("collections-gc-ok")
`
	out := run_stock_snippet(t, &h, "col_gc.st", src)
	testing.expect_value(t, strings.trim_space(out), "collections-gc-ok")
}

// ============================================================================
// 12. Regex Module Suite
// ============================================================================

@(test)
test_suite_regex_module :: proc(t: ^testing.T) {
	h := init_test_harness(t)
	defer destroy_test_harness(&h)

	src := `
import std.regex.{Regex}

@main def run(): Unit =
	assert(Regex.compile("[bad").isErr, "Invalid regex")
	val re = Regex.compile("([a-z]+)-([0-9]+)", "i").unwrap
	assert(re.isMatch("item AB-99!") && re.isFullMatch("AB-99"), "isMatch/isFullMatch")
	val hits = re.findAll("x=a-1 y=BB-22")
	assert(hits.length == 2 && hits.head.groups == List("a", "1"), "findAll/groups")
	assert(re.replaceAll("a-1 and b-2", "$2:$1") == "1:a and 2:b", "replaceAll")
	val lit = Regex.escape("a+b.c?")
	assert(Regex.compile(lit).unwrap.isFullMatch("a+b.c?"), "escape")
	println("regex-ok")
`
	out := run_stock_snippet(t, &h, "regex.st", src)
	testing.expect_value(t, strings.trim_space(out), "regex-ok")
}

// ============================================================================
// 13. Path & Filesystem + Streaming File Handles Suite
// ============================================================================

@(test)
test_suite_path_and_filesystem :: proc(t: ^testing.T) {
	h := init_test_harness(t)
	defer destroy_test_harness(&h)

	src := `
import std.path.{Path}
import std.fs.{Fs, SeekFrom}

@main def run(): Unit =
	assert(Path.join("x", "y", "../z/doc.md") == "x/z/doc.md", "Path.join")
	assert(Path.withExt("x/doc.md", ".html") == "x/doc.html", "Path.withExt")

	val root = Fs.createTempDir("stock-fs-suite-").unwrap
	defer { val _ = Fs.removeAll(root) }

	val sub = Path.join(root, "sub")
	assert(Fs.mkdirAll(sub).isOk, "mkdirAll")
	val fpath = Path.join(sub, "data.txt")
	assert(Fs.writeString(fpath, "alpha\nbeta\n").isOk, "writeString")

	val line1 = Fs.withFile(fpath, "r", f => f.readLineOpt().unwrap.getOrElse("")).unwrap
	assert(line1 == "alpha", "Fs.withFile")

	val rw = Fs.open(fpath, "r+").unwrap
	defer { val _ = rw.close() }
	val _ = rw.seek(0, SeekFrom.End)
	val _ = rw.writeLine("gamma")
	val _ = rw.seek(0, SeekFrom.Start)
	assert(rw.readLines().unwrap == List("alpha", "beta", "gamma"), "seek/writeLine/readLines")

	val copied = Path.join(root, "copy.txt")
	assert(Fs.copy(fpath, copied).isOk && Fs.stat(copied).unwrap.isFile, "copy/stat")
	assert(Fs.listDir(sub).unwrap.length == 1 && Fs.glob(Path.join(sub, "*.txt")).unwrap.length == 1, "listDir/glob")
	assert(Fs.readString(Path.join(root, "nope.txt")).unwrapErr.kind == "NotFound", "NotFound")
	println("fs-ok")
`
	out := run_stock_snippet(t, &h, "fs.st", src)
	testing.expect_value(t, strings.trim_space(out), "fs-ok")
}

// ============================================================================
// 14. Sys, Process, & Time / DateTime Suite
// ============================================================================

@(test)
test_suite_sys_process_and_time :: proc(t: ^testing.T) {
	h := init_test_harness(t)
	defer destroy_test_harness(&h)

	src := `
import std.os.{Sys}
import std.process.{Process}
import std.time.{Time, DateTime}

@main def run(args: List[String]): Unit =
	assert(args == List("one", "two") && Sys.args == args, "CLI args")
	assert(Sys.cpuCount >= 1 && Sys.pid > 0 && Sys.cwd().isOk, "Sys props")

	val res = Process.run(List("sh", "-c", "tr a-z A-Z"), None, Map.empty, "hello").unwrap
	assert(res.exitCode == 0 && res.stdout == "HELLO", "Process.run")

	val child = Process.spawn(List("sh", "-c", "read x; printf 'ok:%s' \"$x\"")).unwrap
	val _ = child.stdin.writeLine("42")
	val _ = child.stdin.close()
	val out = child.stdout.readString().unwrap
	val _ = child.stdout.close()
	val _ = child.stderr.close()
	assert(child.wait() == Ok(0) && out == "ok:42", "Process.spawn")

	val dt = DateTime.parseIso8601("2026-12-06T15:30:00.500-05:00").unwrap
	assert(dt.year == 2026 && dt.offsetMinutes == -300 && dt.toIso8601 == "2026-12-06T15:30:00.500-05:00", "DateTime")
	val (v, ms) = Time.measure(() => 7 * 6)
	assert(v == 42 && ms >= 0.0 && Time.monoNanos() >= 0L, "Time.measure")
	println("sys-proc-time-ok")
`
	cli := []string{"one", "two"}
	out := run_stock_snippet(t, &h, "sys_time.st", src, cli_args = cli)
	testing.expect_value(t, strings.trim_space(out), "sys-proc-time-ok")
}

// ============================================================================
// 15. Examples Regression Suite (examples/example1.st .. example4.st)
// ============================================================================

@(test)
test_suite_examples_regression :: proc(t: ^testing.T) {
	h := init_test_harness(t)
	defer destroy_test_harness(&h)

	example_files := []string{
		"examples/example1.st",
		"examples/example2.st",
		"examples/example3.st",
		"examples/example4.st",
	}
	for ex in example_files {
		if !os.exists(ex) {
			continue
		}
		bundle := compile.load_or_compile_target(ex, h.alloc)
		state := vm.VM{
			program               = bundle.bytecode,
			methods               = bundle.methods,
			const_pool            = bundle.consts,
			capture_stdout        = true,
			keep_alive_after_halt = true,
		}
		vm.run_vm(&state, h.alloc)
		testing.expectf(t, len(state.captured_stdout) > 0, "Expected non-empty output from %s", ex)
		state.keep_alive_after_halt = false
		vm.destroy_vm_state(&state)
		delete(bundle.methods)
	}
}

// ============================================================================
// 16. Native `@test` Framework & `tests/stock/` Language Suite
// ============================================================================

@(test)
test_suite_native_stock_test_runner :: proc(t: ^testing.T) {
	h := init_test_harness(t)
	defer destroy_test_harness(&h)

	// 1. Verify recoverable failure reporting across passing + failing `@test` functions
	mixed_src := `import std.test.*

@test("passing check")
def testPassOne(): Unit =
	assertEq(2 + 3, 5)

@test("intentional dynamic assert failure")
def testFailDynamic(): Unit =
	val got = 19
	assert(got == 42, s"mismatch: got=$got")

@test("intentional failure inside higher-order closure")
def testFailInClosure(): Unit =
	List(1, 2, 3).foreach(x => assertNe(x, 2, "hit two"))

@test("subsequent test still passes cleanly")
def testPassAfterFailure(): Unit =
	assertEq(assertSome(Some("ok")), "ok")
`
	src_path, _ := filepath.join({h.tmp_dir, "mixed_test.st"}, h.alloc)
	werr := os.write_entire_file_from_string(src_path, mixed_src)
	testing.expectf(t, werr == nil, "Failed to write mixed_test.st: %v", werr)

	bundle := compile.load_or_compile_target(src_path, h.alloc)
	defer delete(bundle.methods)

	discovered := vm.discover_tests_in_methods(bundle.methods, src_path, "", h.alloc)
	testing.expect_value(t, len(discovered), 4)

	o0 := vm.run_single_discovered_test(bundle.bytecode, bundle.methods, bundle.consts, discovered[0], h.alloc)
	testing.expect(t, o0.passed, "Expected testPassOne to pass")

	o1 := vm.run_single_discovered_test(bundle.bytecode, bundle.methods, bundle.consts, discovered[1], h.alloc)
	testing.expect(t, !o1.passed, "Expected testFailDynamic to fail")
	testing.expect_value(t, o1.failure_msg, "mismatch: got=19")

	o2 := vm.run_single_discovered_test(bundle.bytecode, bundle.methods, bundle.consts, discovered[2], h.alloc)
	testing.expect(t, !o2.passed, "Expected testFailInClosure to fail")
	testing.expect(t, strings.contains(o2.failure_msg, "hit two"), "Expected custom failure message from closure")

	o3 := vm.run_single_discovered_test(bundle.bytecode, bundle.methods, bundle.consts, discovered[3], h.alloc)
	testing.expect(t, o3.passed, "Expected testPassAfterFailure to pass")

	// 2. Run the non-subprocess StOck `.st` suites in-process under Odin's leak tracker
	core_suites := []string{
		"tests/stock/01_literals_operators_lexing_test.st",
		"tests/stock/02_control_flow_and_defer_test.st",
		"tests/stock/03_functions_closures_and_recursion_test.st",
		"tests/stock/04_oop_classes_traits_objects_test.st",
		"tests/stock/05_enums_tuples_and_pattern_matching_test.st",
		"tests/stock/06_packages_imports_and_comptime_test.st",
		"tests/stock/07_errors_text_bytes_and_regex_test.st",
		"tests/stock/08_collections_and_math_test.st",
		"tests/stock/11_gc_reentrancy_and_edge_cases_test.st",
		"tests/stock/17_ergonomics_extensions_iterators_bounds_test.st",
	}
	summary, all_ok := testrunner.run_stock_test_suites(testrunner.StockTestOptions{
		targets = core_suites,
		quiet   = true,
	})
	testing.expect(t, all_ok, "Expected all core StOck language test suites to pass")
	testing.expect_value(t, summary.tests_failed, 0)
	testing.expect(t, summary.tests_passed >= 45, "Expected >= 45 native @test cases")
}

@(test)
test_bytecode_peephole_static_slots_and_rta_pruning :: proc(t: ^testing.T) {
	h := init_test_harness(t)
	defer destroy_test_harness(&h)

	star_path, _ := filepath.join({h.tmp_dir, "example14.star"}, h.alloc)
	_ = compile.compile_to_star("examples/example14.st", star_path, h.alloc)

	bundle := compile.load_or_compile_target(star_path, h.alloc)
	defer delete(bundle.methods)

	// 1. Dead comptime-folded definitions & lambdas are pruned from the emitted bundle
	_, has_walk := bundle.methods["pkg$0$shadowgraph/GraphNode.walkSum"]
	_, has_combine := bundle.methods["object$pkg$0$shadowgraph/BlockArgs.combine"]
	_, has_shadow_ctor := bundle.methods["ctor$pkg$0$shadowgraph/ShadowBox"]
	_, has_shadow_compute := bundle.methods["pkg$0$shadowgraph/ShadowBox.compute"]
	_, has_lambda_0 := bundle.methods["__lambda_0"]

	testing.expect(t, has_walk, "Expected live GraphNode.walkSum method to be retained")
	testing.expect(t, has_combine, "Expected live BlockArgs.combine method to be retained")
	testing.expect(t, !has_shadow_ctor, "Expected folded ShadowBox constructor to be pruned")
	testing.expect(t, !has_shadow_compute, "Expected folded ShadowBox.compute method to be pruned")
	testing.expect(t, !has_lambda_0, "Expected comptime-only __lambda_0 closure to be pruned")

	// 2. All field accesses resolve to static integer slot indices and no Push/PushConst+Pop pairs remain
	int_get_member_count := 0
	int_set_field_count := 0
	for i in 0 ..< len(bundle.bytecode) {
		ins := bundle.bytecode[i]
		if ins.opcode == ops.OpCode.GetMember {
			testing.expect(t, ins.operand != nil && ins.operand.?.kind == i64, "Expected GetMember to use static i64 slot")
			int_get_member_count += 1
		}
		if ins.opcode == ops.OpCode.SetField {
			testing.expect(t, ins.operand != nil && ins.operand.?.kind == i64, "Expected SetField to use static i64 slot")
			int_set_field_count += 1
		}
		if i + 1 < len(bundle.bytecode) {
			nxt := bundle.bytecode[i + 1]
			if (ins.opcode == ops.OpCode.Push || ins.opcode == ops.OpCode.PushConst) && nxt.opcode == ops.OpCode.Pop {
				testing.expect(t, false, "Found uneliminated Push/PushConst + Pop pair in example14.star")
			}
		}
	}
	testing.expect(t, int_get_member_count >= 4, "Expected static slot GetMember instructions in walkSum")
	testing.expect(t, int_set_field_count >= 4, "Expected static slot SetField instructions in example14")

	// 3. Round-tripped .star executes identically
	state := vm.VM{
		program               = bundle.bytecode,
		methods               = bundle.methods,
		const_pool            = bundle.consts,
		capture_stdout        = true,
		keep_alive_after_halt = true,
	}
	vm.run_vm(&state, h.alloc)
	out := strings.clone(string(state.captured_stdout[:]), h.alloc)
	state.keep_alive_after_halt = false
	vm.destroy_vm_state(&state)

	testing.expect_value(t, out, "Ring sum: 193\nShadow result: 140\nBlock args: 10036\n")
}

@(test)
test_star_info_and_precompiled_star_library_linking :: proc(t: ^testing.T) {
	h := init_test_harness(t)
	defer destroy_test_harness(&h)

	// ------------------------------------------------------------------------
	// Part 1: Compile `examples/shadowgraph` as a standalone `.star` library,
	// inspect it with `format_target_info`, and run `example14.st` against ONLY
	// `shadowgraph.star` (with zero `.st` files for `shadowgraph`!).
	// ------------------------------------------------------------------------
	iso_dir, _ := filepath.join({h.tmp_dir, "iso_example14"}, h.alloc)
	_ = os.make_directory(iso_dir)

	sg_star, _ := filepath.join({iso_dir, "shadowgraph.star"}, h.alloc)
	_ = compile.compile_to_star("examples/shadowgraph", sg_star, h.alloc)

	sg_info := compile.format_target_info(sg_star, h.alloc)
	testing.expect(t, strings.contains(sg_info, "STAR v1 (library)"), "Expected library format header in --info")
	testing.expect(t, strings.contains(sg_info, "Package: shadowgraph"), "Expected package shadowgraph in --info")
	testing.expect(t, strings.contains(sg_info, "class GraphNode(val id: Int, var weight: Int)"), "Expected GraphNode signature in --info")
	testing.expect(t, strings.contains(sg_info, "var next: GraphNode"), "Expected GraphNode.next field in --info")
	testing.expect(t, strings.contains(sg_info, "def walkSum(steps: Int): Int"), "Expected walkSum signature in --info")
	testing.expect(t, strings.contains(sg_info, "class ShadowBox(val x: Int)"), "Expected ShadowBox preserved in library .star")
	testing.expect(t, strings.contains(sg_info, "object BlockArgs"), "Expected BlockArgs object in --info")
	testing.expect(t, strings.contains(sg_info, "def combine(a: Int, b: Int): Int"), "Expected combine signature in --info")

	ex14_src, ex14_err := os.read_entire_file("examples/example14.st", h.alloc)
	testing.expectf(t, ex14_err == nil, "Failed reading examples/example14.st: %v", ex14_err)
	iso_ex14, _ := filepath.join({iso_dir, "example14.st"}, h.alloc)
	_ = os.write_entire_file(iso_ex14, ex14_src)

	app_star, _ := filepath.join({iso_dir, "example14.star"}, h.alloc)
	_ = compile.compile_to_star(iso_ex14, app_star, h.alloc)

	app_info := compile.format_target_info(app_star, h.alloc)
	testing.expect(t, strings.contains(app_info, "executable, @main = runShadowAndCycles"), "Expected @main in executable --info")
	testing.expect(t, strings.contains(app_info, "Package: shadowgraph (dependency)"), "Expected bundled dependency in --info")

	bundle := compile.load_or_compile_target(app_star, h.alloc)
	defer delete(bundle.methods)
	_, still_pruned_shadow := bundle.methods["pkg$0$shadowgraph/ShadowBox.compute"]
	testing.expect(t, !still_pruned_shadow, "Expected unused ShadowBox.compute from .star library to still be pruned after comptime folding")

	state := vm.VM{
		program               = bundle.bytecode,
		methods               = bundle.methods,
		const_pool            = bundle.consts,
		capture_stdout        = true,
		keep_alive_after_halt = true,
	}
	vm.run_vm(&state, h.alloc)
	out1 := strings.clone(string(state.captured_stdout[:]), h.alloc)
	state.keep_alive_after_halt = false
	vm.destroy_vm_state(&state)
	testing.expect_value(t, out1, "Ring sum: 193\nShadow result: 140\nBlock args: 10036\n")

	// ------------------------------------------------------------------------
	// Part 2: Multi-package transitive `.star` library (classes, default args,
	// traits with default methods & fields, enums, pure objects, top-level vals)
	// with ALL original library `.st` source directories deleted from disk!
	// ------------------------------------------------------------------------
	geom_dir, _ := filepath.join({h.tmp_dir, "src_geom"}, h.alloc)
	phys_dir, _ := filepath.join({h.tmp_dir, "src_phys"}, h.alloc)
	libs_dir, _ := filepath.join({h.tmp_dir, "compiled_libs"}, h.alloc)
	client_dir, _ := filepath.join({h.tmp_dir, "client_app"}, h.alloc)
	_ = os.make_directory(geom_dir)
	_ = os.make_directory(phys_dir)
	_ = os.make_directory(libs_dir)
	_ = os.make_directory(client_dir)

	geom_st, _ := filepath.join({geom_dir, "vec2.st"}, h.alloc)
	_ = os.write_entire_file_from_string(geom_st, `package geom

case class Vec2(x: Int, y: Int):
	def magSq(): Int = x * x + y * y
`)

	phys_st, _ := filepath.join({phys_dir, "physics.st"}, h.alloc)
	_ = os.write_entire_file_from_string(phys_st, `package physics

import "../src_geom"

trait Taggable:
	val tagPrefix: String = "item"
	def tagLabel(name: String): String = s"$tagPrefix:$name"

enum StepMode:
	case Fast
	case Scaled(factor: Int)

	def scale(): Int =
		this match
			case StepMode.Fast => 1
			case StepMode.Scaled(f) => f

class Body(val pos: geom.Vec2, var mass: Int = 10) extends Taggable:
	var vel: Int = 2

	def advance(dt: Int = 3, mode: StepMode = StepMode.Fast): Int =
		this.vel = this.vel + dt * mode.scale()
		this.pos.magSq() + this.mass * this.vel

object Constants:
	val BASE_OFFSET = 100
	def adjust(v: Int): Int = v + BASE_OFFSET

val LIB_VERSION = 7

def originBody(m: Int = 4): Body =
	Body(geom.Vec2(3, 4), m)
`)

	phys_star, _ := filepath.join({libs_dir, "physics-v1.star"}, h.alloc)
	_ = compile.compile_to_star(phys_dir, phys_star, h.alloc)

	// Delete ALL library `.st` source directories!
	_ = os.remove_all(geom_dir)
	_ = os.remove_all(phys_dir)

	phys_info := compile.format_target_info(phys_star, h.alloc)
	testing.expect(t, strings.contains(phys_info, "Package: physics"), "Expected physics package in --info")
	testing.expect(t, strings.contains(phys_info, "trait Taggable"), "Expected Taggable trait in --info")
	testing.expect(t, strings.contains(phys_info, "enum StepMode"), "Expected StepMode enum in --info")
	testing.expect(t, strings.contains(phys_info, "Package: geom (dependency)"), "Expected geom bundled dependency in --info")

	client_st, _ := filepath.join({client_dir, "main.st"}, h.alloc)
	_ = os.write_entire_file_from_string(client_st, `package main

import "physics"

class Sensor(val id: String) extends physics.Taggable

@main def run(): Unit =
	val b1 = physics.originBody()
	val r1 = b1.advance()
	val r2 = b1.advance(2, physics.StepMode.Scaled(5))
	val s = Sensor("thermo")
	val total = physics.Constants.adjust(r1 + r2) + physics.LIB_VERSION
	println(s"${b1.tagLabel("body")}|${s.tagLabel(s.id)}|${b1.pos.magSq()}|$total")
`)

	lib_slice := []string{libs_dir}
	compile.set_extra_lib_paths(lib_slice)
	defer compile.clear_extra_lib_paths()

	// Verify LSP semantic analysis succeeds cleanly against the precompiled `.star` library
	snap := compile.analyze_entry_for_lsp(client_st, h.alloc)
	if diags, has_d := snap.diagnostics[client_st]; has_d {
		testing.expect_value(t, len(diags), 0)
	}

	client_bundle := compile.load_or_compile_target(client_st, h.alloc)
	defer delete(client_bundle.methods)
	cstate := vm.VM{
		program               = client_bundle.bytecode,
		methods               = client_bundle.methods,
		const_pool            = client_bundle.consts,
		capture_stdout        = true,
		keep_alive_after_halt = true,
	}
	vm.run_vm(&cstate, h.alloc)
	out2 := strings.trim_space(string(cstate.captured_stdout[:]))
	cstate.keep_alive_after_halt = false
	vm.destroy_vm_state(&cstate)

	// b1 = Body(Vec2(3,4), mass=4), magSq=25, initial vel=2
	// r1 = b1.advance(dt=3, Fast): vel = 2 + 3*1 = 5 -> 25 + 4*5 = 45
	// r2 = b1.advance(dt=2, Scaled(5)): vel = 5 + 2*5 = 15 -> 25 + 4*15 = 85
	// total = Constants.adjust(45 + 85) + 7 = 230 + 7 = 237
	testing.expect_value(t, out2, "item:body|item:thermo|25|237")
}

@(test)
test_star_merge_libraries_conflicts_and_interactive_entrypoints :: proc(t: ^testing.T) {
	h := init_test_harness(t)
	defer destroy_test_harness(&h)

	// ------------------------------------------------------------------------
	// 1. Merge two separate library `.star` archives (`geom.star` + `physics.star`,
	//    where `physics.star` also bundled `geom`) into a single fat `engine.star`
	//    and import BOTH `"geom"` and `"physics"` from `engine.star`!
	// ------------------------------------------------------------------------
	m_geom_dir, _ := filepath.join({h.tmp_dir, "m_geom"}, h.alloc)
	m_phys_dir, _ := filepath.join({h.tmp_dir, "m_phys"}, h.alloc)
	m_out_dir, _ := filepath.join({h.tmp_dir, "m_out"}, h.alloc)
	m_app_dir, _ := filepath.join({h.tmp_dir, "m_app"}, h.alloc)
	_ = os.make_directory(m_geom_dir)
	_ = os.make_directory(m_phys_dir)
	_ = os.make_directory(m_out_dir)
	_ = os.make_directory(m_app_dir)

	geom_src_file, _ := filepath.join({m_geom_dir, "vec.st"}, h.alloc)
	_ = os.write_entire_file_from_string(geom_src_file, `package geom

case class Vec2(x: Int, y: Int):
	def dot(other: Vec2): Int = x * other.x + y * other.y
`)

	phys_src_file, _ := filepath.join({m_phys_dir, "body.st"}, h.alloc)
	_ = os.write_entire_file_from_string(phys_src_file, `package physics

import g "../m_geom"

class Particle(val pos: g.Vec2, val weight: Int):
	def energy(axis: g.Vec2): Int = pos.dot(axis) * weight
`)

	geom_star, _ := filepath.join({m_out_dir, "geom.star"}, h.alloc)
	phys_star, _ := filepath.join({m_out_dir, "physics.star"}, h.alloc)
	engine_star, _ := filepath.join({m_out_dir, "engine.star"}, h.alloc)
	_ = compile.compile_to_star(m_geom_dir, geom_star, h.alloc)
	_ = compile.compile_to_star(m_phys_dir, phys_star, h.alloc)

	_, merr, mok := compile.merge_star_archives([]string{geom_star, phys_star}, engine_star, h.alloc)
	testing.expectf(t, mok, "Expected geom.star + physics.star merge to succeed, got: %s", merr)

	// Delete ALL `.st` sources AND the individual `.star` files so ONLY `engine.star` exists!
	_ = os.remove_all(m_geom_dir)
	_ = os.remove_all(m_phys_dir)
	_ = os.remove(geom_star)
	_ = os.remove(phys_star)

	engine_info := compile.format_target_info(engine_star, h.alloc)
	testing.expect(t, strings.contains(engine_info, "STAR v1 (library)"), "Expected merged engine.star to be a library")
	testing.expect(t, strings.contains(engine_info, "Package: geom\n"), "Expected geom exported in engine.star")
	testing.expect(t, strings.contains(engine_info, "Package: physics\n"), "Expected physics exported in engine.star")
	testing.expect(t, !strings.contains(engine_info, "(dependency)"), "Expected shared geom to be deduplicated & promoted to exported")

	app_st, _ := filepath.join({m_app_dir, "game.st"}, h.alloc)
	_ = os.write_entire_file_from_string(app_st, `package main

import "geom"
import "physics"

@main def run(): Unit =
	val p = physics.Particle(geom.Vec2(3, 4), 5)
	println(p.energy(geom.Vec2(2, 10)))
`)

	engine_libs := []string{engine_star}
	compile.set_extra_lib_paths(engine_libs)
	game_bundle := compile.load_or_compile_target(app_st, h.alloc)
	compile.clear_extra_lib_paths()
	defer delete(game_bundle.methods)

	gstate := vm.VM{
		program               = game_bundle.bytecode,
		methods               = game_bundle.methods,
		const_pool            = game_bundle.consts,
		capture_stdout        = true,
		keep_alive_after_halt = true,
	}
	vm.run_vm(&gstate, h.alloc)
	gout := strings.trim_space(string(gstate.captured_stdout[:]))
	gstate.keep_alive_after_halt = false
	vm.destroy_vm_state(&gstate)
	// (3*2 + 4*10) * 5 = 46 * 5 = 230
	testing.expect_value(t, gout, "230")

	// ------------------------------------------------------------------------
	// 2. Same-package merge (`package utils` across two `.star` files) +
	//    duplicate-symbol conflict detection
	// ------------------------------------------------------------------------
	ua_st, _ := filepath.join({h.tmp_dir, "utils_a.st"}, h.alloc)
	ub_st, _ := filepath.join({h.tmp_dir, "utils_b.st"}, h.alloc)
	udup_st, _ := filepath.join({h.tmp_dir, "utils_dup.st"}, h.alloc)
	_ = os.write_entire_file_from_string(ua_st, "package utils\ndef triple(x: Int): Int = x * 3\n")
	_ = os.write_entire_file_from_string(ub_st, "package utils\ndef quad(x: Int): Int = x * 4\n")
	_ = os.write_entire_file_from_string(udup_st, "package utils\ndef triple(x: Int): Int = x * 30\n")

	ua_star, _ := filepath.join({m_out_dir, "ua.star"}, h.alloc)
	ub_star, _ := filepath.join({m_out_dir, "ub.star"}, h.alloc)
	udup_star, _ := filepath.join({m_out_dir, "udup.star"}, h.alloc)
	ufull_star, _ := filepath.join({m_out_dir, "utils.star"}, h.alloc)
	_ = compile.compile_to_star(ua_st, ua_star, h.alloc)
	_ = compile.compile_to_star(ub_st, ub_star, h.alloc)
	_ = compile.compile_to_star(udup_st, udup_star, h.alloc)

	_, uerr, uok := compile.merge_star_archives([]string{ua_star, ub_star}, ufull_star, h.alloc)
	testing.expectf(t, uok, "Expected disjoint same-package merge to succeed: %s", uerr)

	bad_star, _ := filepath.join({m_out_dir, "bad.star"}, h.alloc)
	_, duperr, dupok := compile.merge_star_archives([]string{ua_star, udup_star}, bad_star, h.alloc)
	testing.expect(t, !dupok, "Expected duplicate symbol in same package to fail merge")
	testing.expect(t, strings.contains(duperr, "duplicate symbol 'triple' in package 'utils'"), "Expected clear duplicate symbol error")

	_ = os.remove(ua_st)
	_ = os.remove(ub_st)
	_ = os.remove(udup_st)
	_ = os.remove(ua_star)
	_ = os.remove(ub_star)
	_ = os.remove(udup_star)

	utils_libs := []string{ufull_star}
	compile.set_extra_lib_paths(utils_libs)
	uapp_out := run_stock_snippet(t, &h, "use_merged_utils.st", `package main
import "utils"
@main def run(): Unit =
	println(utils.triple(7) + utils.quad(5))
`)
	compile.clear_extra_lib_paths()
	testing.expect_value(t, strings.trim_space(uapp_out), "41")

	// ------------------------------------------------------------------------
	// 3. Interactive multiple-`@main` prompt: re-prompts on invalid choice,
	//    executes chosen `@main`, and supports `0` (library mode)
	// ------------------------------------------------------------------------
	ma_st, _ := filepath.join({h.tmp_dir, "alpha_main.st"}, h.alloc)
	mb_st, _ := filepath.join({h.tmp_dir, "beta_main.st"}, h.alloc)
	_ = os.write_entire_file_from_string(ma_st, "package alpha\nval TAG = \"A\"\n@main def startAlpha(): Unit = println(s\"MAIN:$TAG\")\n")
	_ = os.write_entire_file_from_string(mb_st, "package beta\nval TAG = \"B\"\n@main def startBeta(): Unit = println(s\"MAIN:$TAG\")\n")

	ma_star, _ := filepath.join({m_out_dir, "alpha.star"}, h.alloc)
	mb_star, _ := filepath.join({m_out_dir, "beta.star"}, h.alloc)
	_ = compile.compile_to_star(ma_st, ma_star, h.alloc)
	_ = compile.compile_to_star(mb_st, mb_star, h.alloc)

	prompt_buf := strings.builder_make(h.alloc)
	pick2_star, _ := filepath.join({m_out_dir, "picked_beta.star"}, h.alloc)
	_, p2_err, p2_ok := compile.merge_star_archives(
		[]string{ma_star, mb_star},
		pick2_star,
		h.alloc,
		stdin_override = "99\n2\n",
		prompt_capture = &prompt_buf,
	)
	testing.expectf(t, p2_ok, "Expected interactive merge choice '2' to succeed: %s", p2_err)
	prompt_str := strings.to_string(prompt_buf)
	testing.expect(t, strings.contains(prompt_str, "Multiple entrypoints detected. Select which one to use:"), "Expected multi-entrypoint header")
	testing.expect(t, strings.contains(prompt_str, "[1] startAlpha"), "Expected option [1] startAlpha in prompt")
	testing.expect(t, strings.contains(prompt_str, "[2] startBeta"), "Expected option [2] startBeta in prompt")
	testing.expect(t, strings.contains(prompt_str, "Invalid selection '99'"), "Expected re-prompt on out-of-range choice")

	p2_bundle := compile.load_or_compile_target(pick2_star, h.alloc)
	defer delete(p2_bundle.methods)
	p2_vm := vm.VM{
		program               = p2_bundle.bytecode,
		methods               = p2_bundle.methods,
		const_pool            = p2_bundle.consts,
		capture_stdout        = true,
		keep_alive_after_halt = true,
	}
	vm.run_vm(&p2_vm, h.alloc)
	p2_out := strings.trim_space(string(p2_vm.captured_stdout[:]))
	p2_vm.keep_alive_after_halt = false
	vm.destroy_vm_state(&p2_vm)
	testing.expect_value(t, p2_out, "MAIN:B")

	// Also verify selecting `0` emits a combined library without `@main`
	pick0_buf := strings.builder_make(h.alloc)
	pick0_star, _ := filepath.join({m_out_dir, "picked_none.star"}, h.alloc)
	_, p0_err, p0_ok := compile.merge_star_archives(
		[]string{ma_star, mb_star},
		pick0_star,
		h.alloc,
		stdin_override = "0\n",
		prompt_capture = &pick0_buf,
	)
	testing.expectf(t, p0_ok, "Expected choice '0' (none/library) to succeed: %s", p0_err)
	p0_info := compile.format_target_info(pick0_star, h.alloc)
	testing.expect(t, strings.contains(p0_info, "STAR v1 (library)"), "Expected choice 0 to emit library archive")
}

// ============================================================================
// 19. Section 1: Prelude.readLine Option, Negative Bounds/? Diagnostics & .star
// ============================================================================

@(test)
test_section1_readline_option_and_negative_diagnostics :: proc(t: ^testing.T) {
	h := init_test_harness(t)
	defer destroy_test_harness(&h)

	// 1. Top-level Prelude `readLine()` and `readLine(prompt)` return `Option[String]`
	//    (never leaking raw `Null`), both directly and from `.star` archives.
	rl_src := `
@main def run(): Unit =
	val a: Option[String] = readLine()
	val b: Option[String] = readLine("prompt> ")
	val c: Option[String] = readLine()
	val summary = List(a, b, c).map(opt => opt match
		case Some(s) => s"Some($s)"
		case None => "None"
	).mkString("|")
	println("")
	println(summary)
`
	out_direct := run_stock_snippet(t, &h, "readline_opt.st", rl_src, stdin_str = "alpha\nbeta\n")
	testing.expect(t, strings.contains(out_direct, "Some(alpha)|Some(beta)|None"), "Expected Prelude.readLine() to return Some/None")

	out_star := run_stock_snippet(t, &h, "readline_opt_star.st", rl_src, stdin_str = "one\n", via_star = true)
	testing.expect(t, strings.contains(out_star, "Some(one)|None|None"), "Expected Prelude.readLine() via .star to return Some/None")

	// 2. Negative compile-time diagnostics for unsatisfied type bounds and invalid `?`
	NegativeCase :: struct {
		name:          string,
		code:          string,
		expected_frag: string,
	}
	neg_cases := []NegativeCase{
		{
			name = "neg_trait_bound.st",
			code = `trait Renderable:
	def render(): String

class Plain(val x: Int)

def showIt[T <: Renderable](v: T): String = v.render()

@main def run(): Unit =
	println(showIt(Plain(1)))
`,
			expected_frag = "does not satisfy bound",
		},
		{
			name = "neg_numeric_bound.st",
			code = `def addPair[T <: Numeric](a: T, b: T): T = a + b

@main def run(): Unit =
	println(addPair("not", "num"))
`,
			expected_frag = "does not satisfy bound",
		},
		{
			name = "neg_try_non_adt.st",
			code = `def compute(): Option[Int] =
	val x = 42?
	Some(x)

@main def run(): Unit =
	println(compute())
`,
			expected_frag = "'?' operator requires",
		},
		{
			name = "neg_try_mismatched_return.st",
			code = `def badMix(): Result[Int, String] =
	val x = Some(10)?
	Ok(x)

@main def run(): Unit =
	println(badMix())
`,
			expected_frag = "requires enclosing function to return",
		},
	}

	for nc in neg_cases {
		p, _ := filepath.join({h.tmp_dir, nc.name}, h.alloc)
		_ = os.write_entire_file_from_string(p, nc.code)
		snap := compile.analyze_entry_for_lsp(p, h.alloc)
		diags := snap.diagnostics[p]
		testing.expectf(t, len(diags) > 0, "Expected compile diagnostic for %s, got 0 diagnostics", nc.name)
		matched := false
		for d in diags {
			if strings.contains(d.message, nc.expected_frag) {
				matched = true
				break
			}
		}
		testing.expectf(t, matched, "Expected diagnostic containing '%s' for %s, got: %v", nc.expected_frag, nc.name, diags)
	}
}

@(test)
test_section1_star_library_extensions_bounds_and_extractors :: proc(t: ^testing.T) {
	h := init_test_harness(t)
	defer destroy_test_harness(&h)

	lib_src_dir, _ := filepath.join({h.tmp_dir, "ergolib_src"}, h.alloc)
	lib_out_dir, _ := filepath.join({h.tmp_dir, "ergolib_out"}, h.alloc)
	app_dir, _ := filepath.join({h.tmp_dir, "ergo_app"}, h.alloc)
	_ = os.make_directory(lib_src_dir)
	_ = os.make_directory(lib_out_dir)
	_ = os.make_directory(app_dir)

	lib_st, _ := filepath.join({lib_src_dir, "ergolib.st"}, h.alloc)
	_ = os.write_entire_file_from_string(lib_st, `package ergolib

trait Scored:
	def score(): Int

case class Entry(label: String, pts: Int) extends Scored:
	def score(): Int = pts

def bestOf[T <: Scored](a: T, b: T): T =
	if a.score() >= b.score() then a else b

extension (s: String):
	def slugify: String = s.trim.toLowerCase.replace(" ", "-")

extension [T <: Scored](item: T) def badge: String =
	s"[${item.score()}]"

object KeyInt:
	def unapply(raw: String): Option[(String, Int)] =
		val parts = raw.split("=")
		if parts.length == 2 then
			parts(1).toIntOpt.map(n => (parts(0), n))
		else
			None
`)

	ergo_star, _ := filepath.join({lib_out_dir, "ergolib.star"}, h.alloc)
	_ = compile.compile_to_star(lib_src_dir, ergo_star, h.alloc)
	_ = os.remove_all(lib_src_dir)

	info := compile.format_target_info(ergo_star, h.alloc)
	testing.expect(t, strings.contains(info, "Package: ergolib"), "Expected ergolib package in --info")
	testing.expect(t, strings.contains(info, "def bestOf[T <: Scored]"), "Expected bounded generic signature in --info")
	testing.expect(t, strings.contains(info, "extension"), "Expected extension declaration in --info")
	testing.expect(t, strings.contains(info, "object KeyInt"), "Expected extractor object KeyInt in --info")

	app_st, _ := filepath.join({app_dir, "main.st"}, h.alloc)
	_ = os.write_entire_file_from_string(app_st, `package main

import ergolib.*

case class LocalCard(title: String, rating: Int) extends Scored:
	def score(): Int = rating

@main def run(): Unit =
	val winner = bestOf(Entry("alpha", 12), Entry("beta", 29))
	val local = LocalCard(" My Card ", 50)
	val parsed = "retries=7" match
		case KeyInt(k, n) => s"$k:$n"
		case _ => "none"
	println(s"${winner.label}${winner.badge}|${local.title.slugify}${local.badge}|$parsed")
`)

	lib_paths := []string{lib_out_dir}
	compile.set_extra_lib_paths(lib_paths)
	defer compile.clear_extra_lib_paths()

	snap := compile.analyze_entry_for_lsp(app_st, h.alloc)
	if diags, has_d := snap.diagnostics[app_st]; has_d {
		testing.expectf(t, len(diags) == 0, "Expected 0 LSP diagnostics against ergolib.star, got: %v", diags)
	}

	bundle := compile.load_or_compile_target(app_st, h.alloc)
	defer delete(bundle.methods)

	state := vm.VM{
		program               = bundle.bytecode,
		methods               = bundle.methods,
		const_pool            = bundle.consts,
		capture_stdout        = true,
		keep_alive_after_halt = true,
	}
	vm.run_vm(&state, h.alloc)
	out := strings.trim_space(string(state.captured_stdout[:]))
	state.keep_alive_after_halt = false
	vm.destroy_vm_state(&state)

	testing.expect_value(t, out, "beta[29]|my-card[50]|retries:7")
}

// ============================================================================
// 20. Section 2: Stdlib Net/Json/Toml/Csv/Cli/Crypto/Duration/ULong & Leak Check
// ============================================================================

@(test)
test_section2_comptime_encodings_cli_crypto_time_ulong_and_gc :: proc(t: ^testing.T) {
	h := init_test_harness(t)
	defer destroy_test_harness(&h)

	src := `
import std.bytes.Bytes
import std.math.ULong
import std.time.{DateTime, Duration}
import std.crypto.Crypto
import std.encoding.{Base64, Url}
import std.json.Json
import std.csv.Csv
import std.toml.Toml
import std.cli.Cli
import std.net.Net

case class Item(id: ULong, weight: Double, tag: Option[String])

val COMPTIME_B3 = comptime { Crypto.blake3("abc") }
val COMPTIME_DUR = comptime { Duration.parse("1h15m").unwrap() }
val COMPTIME_B64 = comptime { Base64.encode("stock-v2") }

@main def run(): Unit = {
	val spec = Cli.spec("svc", "Service runner")
		.flag("verbose", "v", "Verbose")
		.intOption("port", "p", "Port", Some(8080))
		.positional("mode", "Run mode")
	val parsed = spec.parseSys().unwrap()
	val port = parsed.getIntOrElse("port", 0).unwrap()
	val mode = parsed.positional(0).getOrElse("none")

	val buf = Bytes.alloc(12)
	buf.writeF32LE(0, 3.25)
	buf.writeU64BE(4, 18446744073709551610uL)
	val f32v = buf.readF32LE(0)
	val u64v = buf.readU64BE(4)

	val item = Item(u64v, f32v, Some(mode))
	val decoded = Json.decode[Item](Json.stringify(item)).unwrap()

	val dt = DateTime.of(2024, 1, 31, 10, 0, 0).unwrap().plusMonths(1) + COMPTIME_DUR

	// Allocate an ephemeral UDP socket and let GC + VM teardown clean it up without explicit close()
	val ephemeralUdp = Net.bindUdp("127.0.0.1:0").unwrap()
	val hasPort = ephemeralUdp.localPort > 0

	println(s"${COMPTIME_B3.take(8)}|$COMPTIME_B64|${parsed.hasFlag("verbose")}|$port|${decoded.id.toUnsignedString}|${decoded.weight}|${decoded.tag.getOrElse("")}|${dt.format("yyyy-MM-dd HH:mm")}|$hasPort")
}
`
	cli := []string{"-v", "--port", "9091", "serve"}
	expected := "6437b3ac|c3RvY2stdjI=|true|9091|18446744073709551610|3.25|serve|2024-02-29 11:15|true"

	out1 := strings.trim_space(run_stock_snippet(t, &h, "sec2_direct.st", src, cli_args = cli, via_star = false))
	testing.expect_value(t, out1, expected)

	out2 := strings.trim_space(run_stock_snippet(t, &h, "sec2_star.st", src, cli_args = cli, via_star = true))
	testing.expect_value(t, out2, expected)
}

@(test)
test_section2_star_library_json_decode_relocation :: proc(t: ^testing.T) {
	h := init_test_harness(t)
	defer destroy_test_harness(&h)

	aux_dir, _ := filepath.join({h.tmp_dir, "auxpkg"}, h.alloc)
	cfg_dir, _ := filepath.join({h.tmp_dir, "cfgpkg"}, h.alloc)
	out_dir, _ := filepath.join({h.tmp_dir, "star_out"}, h.alloc)
	app_dir, _ := filepath.join({h.tmp_dir, "app"}, h.alloc)
	_ = os.make_directory(aux_dir)
	_ = os.make_directory(cfg_dir)
	_ = os.make_directory(out_dir)
	_ = os.make_directory(app_dir)

	aux_st, _ := filepath.join({aux_dir, "aux.st"}, h.alloc)
	_ = os.write_entire_file_from_string(aux_st, "package auxpkg\ndef offsetPort(p: Int): Int = p + 10\n")

	cfg_st, _ := filepath.join({cfg_dir, "cfg.st"}, h.alloc)
	_ = os.write_entire_file_from_string(cfg_st, `package cfgpkg

import std.toml.Toml
import std.json.Json

case class DbCfg(host: String, port: Int, pool: Option[Int])

def decodeTomlCfg(raw: String): Result[DbCfg, String] = {
	val j = Toml.parse(raw)?
	Json.decode[DbCfg](j)
}
`)

	aux_star, _ := filepath.join({out_dir, "auxpkg.star"}, h.alloc)
	cfg_star, _ := filepath.join({out_dir, "cfgpkg.star"}, h.alloc)
	_ = compile.compile_to_star(aux_dir, aux_star, h.alloc)
	_ = compile.compile_to_star(cfg_dir, cfg_star, h.alloc)
	_ = os.remove_all(aux_dir)
	_ = os.remove_all(cfg_dir)

	app_st, _ := filepath.join({app_dir, "main.st"}, h.alloc)
	_ = os.write_entire_file_from_string(app_st, `package main

import "auxpkg"
import "cfgpkg"

@main def run(): Unit = {
	val cfg = cfgpkg.decodeTomlCfg("host = \"db.internal\"\nport = 5422\n").unwrap()
	println(s"${cfg.host}:${auxpkg.offsetPort(cfg.port)}:${cfg.pool.getOrElse(8)}")
}
`)

	libs := []string{out_dir}
	compile.set_extra_lib_paths(libs)
	defer compile.clear_extra_lib_paths()

	bundle := compile.load_or_compile_target(app_st, h.alloc)
	defer delete(bundle.methods)

	state := vm.VM{
		program               = bundle.bytecode,
		methods               = bundle.methods,
		const_pool            = bundle.consts,
		capture_stdout        = true,
		keep_alive_after_halt = true,
	}
	vm.run_vm(&state, h.alloc)
	out := strings.trim_space(string(state.captured_stdout[:]))
	state.keep_alive_after_halt = false
	vm.destroy_vm_state(&state)

	testing.expect_value(t, out, "db.internal:5432:8")
}

// ============================================================================
// 21. Section 3: Concurrency, Channels, Non-Blocking Poll & Signals Leak Check
// ============================================================================

@(test)
test_section3_concurrency_channels_poll_and_signals_leak_free :: proc(t: ^testing.T) {
	h := init_test_harness(t)
	defer destroy_test_harness(&h)

	app_st, _ := filepath.join({h.tmp_dir, "main.st"}, h.alloc)
	_ = os.write_entire_file_from_string(app_st, `import std.concurrent.{Task, Channel, Poll}
import std.sync.{Mutex, AtomicInt}
import std.signal.Signal
import std.os.Sys

case class Msg(id: Int, text: String)

@main def run(): Unit =
	val counter = AtomicInt(0)
	val mtx = Mutex()
	val ch = Channel.bounded[Msg](4)

	val prod1 = Task.spawn(() => {
		for i <- 1 to 10 do
			val _ = ch.send(Msg(i, s"p1-$i"))
		10
	})
	val prod2 = Task.spawn(() => {
		for i <- 11 to 20 do
			val _ = ch.send(Msg(i, s"p2-$i"))
		10
	})
	val _ = Task.spawn(() => {
		val _ = prod1.await()
		val _ = prod2.await()
		ch.close()
	})

	var sumIds = 0
	for m <- ch do
		mtx.withLock(() => {
			val _ = counter.addAndGet(m.id)
		})
		sumIds = sumIds + m.id

	val mapped = Task.parMap(List(1, 2, 3, 4, 5, 6), x => x * 10, 3)

	val sigCh = Channel.unbounded[String]()
	if Sys.os() != "windows" then
		val _ = Signal.on("SIGUSR1", s => { val _ = sigCh.send(s) })
		val _ = Signal.send(Sys.pid(), "SIGUSR1")
		Signal.resetAll()
	else
		val _ = sigCh.send("SIGUSR1")
	sigCh.close()
	val sigList = (for s <- sigCh yield s)

	println(s"${counter.get()}|$sumIds|${mapped.sum}|${sigList.mkString(",")}")
`)

	snap := compile.analyze_entry_for_lsp(app_st, h.alloc)
	if diags, has_d := snap.diagnostics[app_st]; has_d {
		testing.expectf(t, len(diags) == 0, "Expected 0 LSP diagnostics in Section 3 test, got: %v", diags)
	}

	bundle := compile.load_or_compile_target(app_st, h.alloc)
	defer delete(bundle.methods)

	state := vm.VM{
		program               = bundle.bytecode,
		methods               = bundle.methods,
		const_pool            = bundle.consts,
		capture_stdout        = true,
		keep_alive_after_halt = true,
	}
	vm.run_vm(&state, h.alloc)
	out := strings.trim_space(string(state.captured_stdout[:]))
	state.keep_alive_after_halt = false
	vm.destroy_vm_state(&state)

	testing.expect_value(t, out, "210|210|210|SIGUSR1")
}

// ============================================================================
// 19. Section 4 Tooling & Distribution Suite (`bundle`, `-e`, `repl`, `fmt`, `stock.toml`, `std.ffi`)
// ============================================================================

@(test)
test_section4_bundle_eval_repl_fmt_manifest_and_ffi_leak_free :: proc(t: ^testing.T) {
	h := init_test_harness(t)
	defer destroy_test_harness(&h)

	// ------------------------------------------------------------------------
	// 1. Transitive `stock.toml` cross-repository manifest resolution + `stock bundle`
	// ------------------------------------------------------------------------
	repo_core, _ := filepath.join({h.tmp_dir, "coremath-repo"}, h.alloc)
	repo_geom, _ := filepath.join({h.tmp_dir, "geom-repo"}, h.alloc)
	repo_geom_src, _ := filepath.join({repo_geom, "src"}, h.alloc)
	repo_app, _ := filepath.join({h.tmp_dir, "app-repo"}, h.alloc)
	repo_app_src, _ := filepath.join({repo_app, "src"}, h.alloc)
	_ = os.make_directory(repo_core)
	_ = os.make_directory(repo_geom)
	_ = os.make_directory(repo_geom_src)
	_ = os.make_directory(repo_app)
	_ = os.make_directory(repo_app_src)

	core_st, _ := filepath.join({repo_core, "coremath.st"}, h.alloc)
	_ = os.write_entire_file_from_string(core_st, "package coremath\ndef sq(n: Int): Int = n * n\n")

	geom_toml, _ := filepath.join({repo_geom, "stock.toml"}, h.alloc)
	_ = os.write_entire_file_from_string(geom_toml, `[package]
name = "geom"
version = "0.1.0"
src = "src"

[dependencies]
coremath = { path = "../coremath-repo" }
`)
	geom_st, _ := filepath.join({repo_geom_src, "vec.st"}, h.alloc)
	_ = os.write_entire_file_from_string(geom_st, `package geom
import "coremath"
case class Vec2(x: Int, y: Int):
	def magSq: Int = coremath.sq(x) + coremath.sq(y)
`)

	app_toml, _ := filepath.join({repo_app, "stock.toml"}, h.alloc)
	_ = os.write_entire_file_from_string(app_toml, `[package]
name = "app"
version = "0.1.0"
entry = "src/main.st"

[dependencies]
geom = "../geom-repo"
`)
	app_st, _ := filepath.join({repo_app_src, "main.st"}, h.alloc)
	_ = os.write_entire_file_from_string(app_st, `import "geom"
import std.os.Sys
@main def main(args: List[String]): Unit =
	val v = geom.Vec2(3, 4)
	println(s"${v.magSq}:${args.mkString(",")}")
`)

	// Compile & run directly by passing `repo_app` directory (resolving `entry = "src/main.st"` via `stock.toml`)
	{
		app_bundle := compile.load_or_compile_target(repo_app, h.alloc)
		defer delete(app_bundle.methods)
		state := vm.VM{
			program               = app_bundle.bytecode,
			methods               = app_bundle.methods,
			const_pool            = app_bundle.consts,
			program_args          = []string{"--flag", "ok"},
			capture_stdout        = true,
			keep_alive_after_halt = true,
		}
		vm.run_vm(&state, h.alloc)
		got := strings.trim_space(string(state.captured_stdout[:]))
		state.keep_alive_after_halt = false
		vm.destroy_vm_state(&state)
		testing.expect_value(t, got, "25:--flag,ok")
	}

	// Bundle `repo_app` into a single-file binary and verify embedded `.star` extraction & execution
	{
		fake_host, _ := filepath.join({h.tmp_dir, "host_stub.bin"}, h.alloc)
		_ = os.write_entire_file_from_string(fake_host, "\x7fELF_MOCK_HOST_STOCK_BINARY_HEADER")
		bundled_out, _ := filepath.join({h.tmp_dir, "my_bundled_app"}, h.alloc)

		written, berr, bok := compile.bundle_to_executable(repo_app, bundled_out, fake_host, h.alloc)
		testing.expectf(t, bok, "bundle_to_executable failed: %s", berr)
		testing.expect_value(t, written, bundled_out)

		extracted, ex_ok := inst.try_extract_bundled_star_from_file(bundled_out, h.alloc)
		testing.expect(t, ex_ok, "Expected STKBUNDL trailer extraction to succeed")
		if ex_ok {
			bc, methods, consts, _, rerr, rok := inst.try_read_star_bytes_with_meta(extracted, bundled_out, h.alloc)
			testing.expectf(t, rok, "try_read_star_bytes_with_meta failed: %s", rerr)
			if rok {
				defer delete(methods)
				state := vm.VM{
					program               = bc,
					methods               = methods,
					const_pool            = consts,
					program_args          = []string{"-o", "custom"},
					capture_stdout        = true,
					keep_alive_after_halt = true,
				}
				vm.run_vm(&state, h.alloc)
				got := strings.trim_space(string(state.captured_stdout[:]))
				state.keep_alive_after_halt = false
				vm.destroy_vm_state(&state)
				testing.expect_value(t, got, "25:-o,custom")
			}
		}

		// Re-bundling using an already-bundled executable as `--target-bin` strips old trailer cleanly
		rebundled_out, _ := filepath.join({h.tmp_dir, "my_rebundled_app"}, h.alloc)
		_, rberr, rbok := compile.bundle_to_executable(repo_app, rebundled_out, bundled_out, h.alloc)
		testing.expectf(t, rbok, "Re-bundling failed: %s", rberr)
		_, rex_ok := inst.try_extract_bundled_star_from_file(rebundled_out, h.alloc)
		testing.expect(t, rex_ok, "Expected rebundled executable extraction to succeed")
	}

	// ------------------------------------------------------------------------
	// 2. Inline `-e` evaluation (`compile_inline_source`)
	// ------------------------------------------------------------------------
	{
		eb := compile.compile_inline_source(`val xs = Sys.args.map(_.toUpperCase); println(xs.mkString("|"))`, "<eval>", h.alloc)
		defer delete(eb.methods)
		state := vm.VM{
			program               = eb.bytecode,
			methods               = eb.methods,
			const_pool            = eb.consts,
			program_args          = []string{"alpha", "beta"},
			capture_stdout        = true,
			keep_alive_after_halt = true,
		}
		vm.run_vm(&state, h.alloc)
		got := strings.trim_space(string(state.captured_stdout[:]))
		state.keep_alive_after_halt = false
		vm.destroy_vm_state(&state)
		testing.expect_value(t, got, "ALPHA|BETA")
	}

	// ------------------------------------------------------------------------
	// 3. Multi-turn scripted REPL session (`repl.run_scripted_repl`)
	// ------------------------------------------------------------------------
	{
		repl_script := `import std.encoding.{Json}
case class Pair(a: Int, b: Int):
	def sum: Int = a + b

object Counter:
	var n: Int = 0

val once = { println("INIT_ONCE"); 10 }
var total = once + 5
total += 7
Counter.n = 3
val inc = (x: Int) => x + Counter.n
Pair(total, inc(8)).sum
res0 * 2
:type Pair(1, 2)
def greet() = "v1"
greet()
def greet() = "v2"
greet()
:reset
1 + 2
:quit
`
		repl_out := repl.run_scripted_repl(repl_script, h.alloc)
		// `INIT_ONCE` must appear EXACTLY once across all subsequent turns!
		first_init := strings.index(repl_out, "INIT_ONCE")
		last_init := strings.last_index(repl_out, "INIT_ONCE")
		testing.expectf(t, first_init >= 0 && first_init == last_init, "Expected INIT_ONCE exactly once in REPL output:\n%s", repl_out)
		testing.expectf(t, strings.contains(repl_out, "res0: Int = 33"), "Expected res0: Int = 33 in REPL output:\n%s", repl_out)
		testing.expectf(t, strings.contains(repl_out, "res1: Int = 66"), "Expected res1: Int = 66 in REPL output:\n%s", repl_out)
		testing.expectf(t, strings.contains(repl_out, "\nPair\n"), "Expected ':type Pair(1, 2)' -> Pair in REPL output:\n%s", repl_out)
		testing.expectf(t, strings.contains(repl_out, `"v2"`), "Expected redefined greet() -> \"v2\" in REPL output:\n%s", repl_out)
		testing.expectf(t, strings.contains(repl_out, "Session reset.\nres0: Int = 3"), "Expected :reset to reset res0 counter:\n%s", repl_out)
	}

	// ------------------------------------------------------------------------
	// 4. Canonical Formatter (`format.format_source`) — comments, mixed indent healing & idempotence
	// ------------------------------------------------------------------------
	{
		unformatted := `#!/usr/bin/env stock
// Top comment


import std.text.{ StringBuilder }
import std.test.*

/* block /* nested */ comment */
case class Box(w:Int,h:Int):
    def area:Int=w*h // mixed 4-space indent healed to tab!
	def scaled(k:Int):Box=
		val f = -1 + (-k)
		Box(w*k,h*k+f)
`
		f1, ferr1, fok1 := format.format_source(unformatted, "box.st", h.alloc)
		testing.expectf(t, fok1, "format_source failed: %s", ferr1)
		f2, ferr2, fok2 := format.format_source(f1, "box.st", h.alloc)
		testing.expectf(t, fok2, "second format_source failed: %s", ferr2)
		testing.expect_value(t, f1, f2) // strict idempotence!
		testing.expect(t, strings.has_prefix(f1, "#!/usr/bin/env stock\n// Top comment\n"), "Expected shebang + top comment preserved")
		testing.expect(t, strings.contains(f1, "import std.text.{StringBuilder}\nimport std.test.*\n"), "Expected canonical import formatting")
		testing.expect(t, strings.contains(f1, "/* block /* nested */ comment */"), "Expected nested block comment preserved")
		testing.expect(t, strings.contains(f1, "\tdef area: Int = w * h // mixed 4-space indent healed to tab!\n"), "Expected healed tab indent + inline comment")
		testing.expect(t, strings.contains(f1, "\t\tval f = -1 + (-k)\n"), "Expected unary minus spacing preserved")

		// Verify mixed tabs + spaces on the same line are also healed cleanly by `format_source`!
		mixed_line_src := "def f(x: Int): Int =\n\tif x > 0 then\n\t    x + 1\n\telse\n\t\t0\n"
		fm, fm_err, fm_ok := format.format_source(mixed_line_src, "mixed.st", h.alloc)
		testing.expectf(t, fm_ok, "Expected format_source to heal mixed tabs/spaces on one line, got: %s", fm_err)
		testing.expect(t, strings.contains(fm, "\t\tx + 1\n"), "Expected mixed tab+4-spaces line healed to 2 tabs")

		// Verify token-stream-preserving formatting across real repository `.st` suites!
		for suite_rel in ([]string{
			"tests/stock/01_literals_operators_lexing_test.st",
			"tests/stock/04_oop_classes_traits_objects_test.st",
			"tests/stock/17_ergonomics_extensions_iterators_bounds_test.st",
			"examples/logscope.st",
		}) {
			if raw_b, rerr := os.read_entire_file(suite_rel, h.alloc); rerr == nil {
				s1, e1, ok1 := format.format_source(string(raw_b), suite_rel, h.alloc)
				testing.expectf(t, ok1, "Formatter failed on %s: %s", suite_rel, e1)
				if ok1 {
					s2, e2, ok2 := format.format_source(s1, suite_rel, h.alloc)
					testing.expectf(t, ok2 && s1 == s2, "Formatter not idempotent on %s: %s", suite_rel, e2)
				}
			}
		}
	}

	// ------------------------------------------------------------------------
	// 5. `std.ffi` C dynamic library binding & CPtr memory helpers (leak-free!)
	// ------------------------------------------------------------------------
	{
		ffi_out := run_stock_snippet(t, &h, "ffi_check.st", `import std.ffi.{Ffi}

def runFfi(): Result[String, Any] =
	val libc = Ffi.libc()?
	defer libc.close()
	val libm = Ffi.libm()?
	defer libm.close()

	val cStrlen = libc.bind("strlen", List("cstring"), "usize")?
	val cAbs = libc.bind("abs", List("i32"), "i32")?
	val cMemcmp = libc.bind("memcmp", List("ptr", "ptr", "usize"), "i32")?
	val cSqrt = libm.bind("sqrt", List("f64"), "f64")?

	val n1 = cStrlen("StOck FFI")?
	val n2 = cAbs(-42)?
	val r = cSqrt(81.0)?

	val b1 = Bytes.fromUtf8("abcd")
	val b2 = Bytes.fromUtf8("abcd")
	val cmp = cMemcmp.call(b1, b2, 4)?

	val bufSum = Ffi.withBuffer(16, ptr => {
		ptr.writeI32(0, 120)
		ptr.writeI32(4, 300)
		ptr.writeF64(8, 2.5)
		val a = ptr.readI32(0)
		val b = ptr.offset(4).readI32()
		val d = ptr.readF64(8)
		a + b + (d * 10.0).toInt
	})

	val cstrLen = Ffi.withCString("native-c-str", p => {
		val s = p.readCString()
		s.length
	})

	Ok(s"$n1|$n2|${r.toInt}|$cmp|$bufSum|$cstrLen")

println(runFfi())
`)
		testing.expect_value(t, strings.trim_space(ffi_out), "Ok(9|42|9|0|445|12)")
	}
}

@(test)
test_generic_trait_and_enum_owner_type_substitution :: proc(t: ^testing.T) {
	h := init_test_harness(t)
	defer destroy_test_harness(&h)

	src := `trait Stage[A, B]:
	def apply(x: A): B
	def firstItem(xs: List[A]): List[B] = List(apply(xs.head))
	def tagPair[C](x: A, tag: C): (B, C) = (apply(x), tag)

trait EndoStage[T] extends Stage[T, T]:
	def twice(x: T): T = apply(apply(x))

trait BoxLike[T]:
	def unbox: T

class ListBox[T](val items: List[T]) extends BoxLike[List[T]]:
	def unbox: List[T] = items
	def defaultViaSelf(): List[T] = this.unbox

enum MaybeVal[A]:
	case Present(v: A)
	case Absent
	def fallback(defaultVal: A): A = this match
		case Present(v) => v
		case Absent     => defaultVal
	def singletonList: List[A] = this match
		case Present(v) => List(v)
		case Absent     => Nil

case class Job(id: Int, cost: Int)

class JobScorer(val bonus: Int) extends Stage[Job, MaybeVal[(Int, Int)]]:
	def apply(j: Job): MaybeVal[(Int, Int)] =
		if j.cost > 0 then MaybeVal.Present((j.id, j.cost + bonus)) else MaybeVal.Absent

object Doubler extends EndoStage[Int]:
	def apply(x: Int): Int = x * 2

def consumeOutcomes(xs: List[MaybeVal[(Int, Int)]]): Int =
	xs.head match
		case MaybeVal.Present((id, score)) => id * 100 + score
		case MaybeVal.Absent               => -1

def runStageGeneric[X, Y](s: Stage[X, Y], x: X): Y = s.apply(x)

@main def run(): Unit = {
	val s: Stage[Job, MaybeVal[(Int, Int)]] = JobScorer(5)
	val viaTrait = consumeOutcomes(s.firstItem(List(Job(3, 20))))
	val viaConcrete = consumeOutcomes(JobScorer(7).firstItem(List(Job(4, 10))))
	val tagged: (MaybeVal[(Int, Int)], String) = s.tagPair(Job(2, 15), "ok")
	val tagScore = tagged._1.fallback((0, 0))._2
	val lb = ListBox(List(10, 20, 30))
	val bRef: BoxLike[List[Int]] = lb
	val boxSum = bRef.unbox.head + lb.defaultViaSelf().tail.head
	val endoVal: Int = Doubler.firstItem(List(6)).head + Doubler.twice(3)
	val mv = MaybeVal.Present(9)
	val mvCheck: Int = mv.fallback(0) + mv.singletonList.head
	val genOut: MaybeVal[(Int, Int)] = runStageGeneric(JobScorer(8), Job(1, 12))
	val genScore = genOut.fallback((0, 0))._2
	println(s"$viaTrait|$viaConcrete|$tagScore|${tagged._2}|$boxSum|$endoVal|$mvCheck|$genScore")
}
`
	expected := "325|417|20|ok|30|24|18|20"
	out_st := strings.trim_space(run_stock_snippet(t, &h, "gen_trait_subst.st", src, via_star = false))
	testing.expect_value(t, out_st, expected)
	out_star := strings.trim_space(run_stock_snippet(t, &h, "gen_trait_subst_star.st", src, via_star = true))
	testing.expect_value(t, out_star, expected)

	// Negative checks: wrong argument type to generic trait receiver & incompatible trait specialization
	BadCase :: struct {
		name: string,
		code: string,
		frag: string,
	}
	bad_cases := []BadCase{
		{
			name = "bad_trait_arg.st",
			code = `trait Stage[A, B]:
	def apply(x: A): B
class IntToStr extends Stage[Int, String]:
	def apply(x: Int): String = s"$x"
@main def run(): Unit =
	val s: Stage[Int, String] = IntToStr()
	println(s.apply("not-an-int"))
`,
			frag = "expected 'Int', got 'String'",
		},
		{
			name = "bad_trait_assign.st",
			code = `trait Stage[A, B]:
	def apply(x: A): B
class IntToStr extends Stage[Int, String]:
	def apply(x: Int): String = s"$x"
@main def run(): Unit =
	val s: Stage[String, Int] = IntToStr()
	println(s)
`,
			frag = "expected 'Stage[String, Int]', got 'IntToStr'",
		},
	}
	for bc in bad_cases {
		p, _ := filepath.join({h.tmp_dir, bc.name}, h.alloc)
		_ = os.write_entire_file_from_string(p, bc.code)
		snap := compile.analyze_entry_for_lsp(p, h.alloc)
		diags := snap.diagnostics[p]
		testing.expectf(t, len(diags) > 0, "Expected diagnostic for %s, got 0", bc.name)
		matched := false
		for d in diags {
			if strings.contains(d.message, bc.frag) {
				matched = true
				break
			}
		}
		testing.expectf(t, matched, "Expected diagnostic containing '%s' for %s, got: %v", bc.frag, bc.name, diags)
	}
}

@(test)
test_error_showcase_examples_rejected_leak_free :: proc(t: ^testing.T) {
	h := init_test_harness(t)
	defer destroy_test_harness(&h)

	// Compile-time error showcase files (`01`..`12`): verify each produces >= 1 captured error
	// diagnostic without leaking memory or crashing under diagnostic capture mode.
	compile_err_files := []string{
		"examples/errors/01_lexer_indentation.st",
		"examples/errors/02_lexer_unterminated_interp.st",
		"examples/errors/03_parser_python_if_colon.st",
		"examples/errors/04_parser_unclosed_paren.st",
		"examples/errors/05_undefined_ident_typo.st",
		"examples/errors/06_type_mismatch_and_arity.st",
		"examples/errors/07_try_operator_mismatch.st",
		"examples/errors/08_type_bound_violation.st",
		"examples/errors/09_non_exhaustive_match.st",
		"examples/errors/10_immutability_and_privacy.st",
		"examples/errors/11_missing_import.st",
		"examples/errors/12_comptime_io_error.st",
	}
	for rel in compile_err_files {
		testing.expectf(t, os.exists(rel), "Missing error showcase file '%s'", rel)
		snap := compile.analyze_entry_for_lsp(rel, h.alloc)
		err_count := 0
		for _, dlist in snap.diagnostics {
			for d in dlist {
				if d.severity == .Error {
					err_count += 1
				}
			}
		}
		testing.expectf(t, err_count > 0, "Expected '%s' to produce at least 1 compile error diagnostic, got 0", rel)
	}

	// Runtime error showcase (`13`): speculative comptime folding must abort cleanly without
	// calling os.exit(1) or emitting bogus static compile errors.
	rt_rel := "examples/errors/13_runtime_errors_and_backtrace.st"
	testing.expectf(t, os.exists(rt_rel), "Missing runtime error showcase '%s'", rt_rel)
	rt_snap := compile.analyze_entry_for_lsp(rt_rel, h.alloc)
	rt_errs := 0
	for _, dlist in rt_snap.diagnostics {
		for d in dlist {
			if d.severity == .Error do rt_errs += 1
		}
	}
	testing.expect_value(t, rt_errs, 0)

	// Verify key diagnostic precision improvements (line numbers, suggestions, syntax hints).
	DiagExpect :: struct {
		rel:      string,
		min_line: int,
		max_line: int,
		substr:   string,
	}
	precise_cases := []DiagExpect{
		{"examples/errors/02_lexer_unterminated_interp.st", 10, 10, "Unterminated '${...}'"},
		{"examples/errors/03_parser_python_if_colon.st", 10, 10, "Expected 'then' after 'if' condition"},
		{"examples/errors/05_undefined_ident_typo.st", 9, 9, "did you mean 'lineTotal'?"},
		{"examples/errors/07_try_operator_mismatch.st", 7, 7, "'?' on 'Option' requires enclosing function to return 'Option[...]'"},
		{"examples/errors/10_immutability_and_privacy.st", 13, 13, "declared as immutable 'val' at line 10"},
		{"examples/errors/11_missing_import.st", 4, 4, "Cannot find imported package"},
		{"examples/errors/12_comptime_io_error.st", 8, 8, "Comptime evaluation error: performs runtime I/O ('Fs')"},
	}
	for pc in precise_cases {
		snap := compile.analyze_entry_for_lsp(pc.rel, h.alloc)
		found := false
		for _, dlist in snap.diagnostics {
			for d in dlist {
				dline := d.range.start.line + 1
				if dline >= pc.min_line && dline <= pc.max_line && strings.contains(d.message, pc.substr) {
					found = true
					break
				}
			}
		}
		testing.expectf(
			t,
			found,
			"Expected '%s' diagnostic on lines %d..%d containing '%s', got: %v",
			pc.rel,
			pc.min_line,
			pc.max_line,
			pc.substr,
			snap.diagnostics,
		)
	}
}

@(test)
test_stdlib_direct_constructors_imports_and_creation_diagnostics :: proc(t: ^testing.T) {
	h := init_test_harness(t)
	defer destroy_test_harness(&h)

	tmp_txt, _ := filepath.join({h.tmp_dir, "direct_file_ctor.txt"}, h.alloc)
	escaped_txt, _ := strings.replace_all(tmp_txt, "\\", "/", h.alloc)

	src_tmpl := `import std.fs.File
import std.fs.{File as MyFile, FileStat, readString}
import std.cli.CliSpec
import std.ffi.CPtr
import std.time.Duration
import std.collections.Ordering

def openAndWrite(p: String): Result[String, IoError] =
	val wf: MyFile = File(p, "w")?
	wf.writeLine("direct-ctor-ok")?
	wf.close()?
	val rf: File = MyFile.open(p)?
	val _ = rf.seek(SeekFrom.Start(0))?
	val line = rf.readText()?
	rf.close()?
	val st: FileStat = Fs.stat(p)?
	assert(st.size > 0)
	Ok(line.trim + ":" + readString(p)?.trim)

@main def run(): Unit =
	val res = openAndWrite("__TMP_TXT__")
	res match
		case Ok(s) => println(s)
		case Err(e) => println(s"ERR:${e.message}")

	val spec: CliSpec = CliSpec("tool", "Tool desc").flag("verbose", "v", "Verbose")
	spec.parse(List("-v")) match
		case Ok(parsed) => println(s"cli:${parsed.hasFlag("verbose")}")
		case Err(e) => println(s"cli-err:$e")

	val nullP: CPtr = CPtr()
	val addrP: CPtr = CPtr(4096)
	println(s"ptr:${nullP.isNull}:${addrP.address}:${CPtr.nullPtr.isNull}")

	val d0: Duration = Duration()
	val d1: Duration = Duration(2500)
	println(s"dur:${d0.toNanos}:${d1.toNanos}")

	val ord0: Ordering = Ordering()
	val ordDesc: Ordering = Ordering((a: Int, b: Int) => a > b)
	println(s"ord:${List(3, 1, 2).sorted(ord0)}:${List(3, 1, 2).sorted(ordDesc)}")
`
	src, _ := strings.replace_all(src_tmpl, "__TMP_TXT__", escaped_txt, h.alloc)

	out := run_stock_snippet(t, &h, "stdlib_direct_ctors.st", src)
	testing.expectf(t, strings.contains(out, "direct-ctor-ok:direct-ctor-ok"), "Expected File(...) & selective std.fs imports to work, got:\n%s", out)
	testing.expectf(t, strings.contains(out, "cli:true"), "Expected CliSpec(...) constructor to work, got:\n%s", out)
	testing.expectf(t, strings.contains(out, "ptr:true:4096:true"), "Expected CPtr() / CPtr(addr) / CPtr.nullPtr to work, got:\n%s", out)
	testing.expectf(t, strings.contains(out, "dur:0:2500"), "Expected Duration() / Duration(nanos) to work, got:\n%s", out)
	testing.expectf(t, strings.contains(out, "ord:List(1, 2, 3):List(3, 2, 1)"), "Expected Ordering() / Ordering(lt) to work, got:\n%s", out)

	// Negative diagnostic checks: helpful guidance for wrong arity, non-constructible types, `std.` expressions, and invalid std.* imports.
	NegCase :: struct {
		name: string,
		code: string,
		frag: string,
	}
	neg_cases := []NegCase{
		{
			name = "neg_file_zero_args.st",
			code = "@main def run(): Unit =\n\tval f = File()\n",
			frag = "'File' expects 1 or 2 arguments (path: String, mode: String = \"r\"), got 0",
		},
		{
			name = "neg_tcpstream_direct.st",
			code = "@main def run(): Unit =\n\tval s = TcpStream(\"127.0.0.1\", 80)\n",
			frag = "create a 'TcpStream' via Net.connect(host, port)",
		},
		{
			name = "neg_filestat_direct.st",
			code = "import std.fs.FileStat\n@main def run(): Unit =\n\tval s = FileStat(\"README.md\")\n",
			frag = "create a 'FileStat' via Fs.stat(path)",
		},
		{
			name = "neg_dynlib_ident.st",
			code = "@main def run(): Unit =\n\tval x = DynLib\n",
			frag = "'DynLib' is a type name, not a runtime value; create instances via Ffi.open(path)",
		},
		{
			name = "neg_option_call.st",
			code = "@main def run(): Unit =\n\tval x = Option(1)\n",
			frag = "construct 'Option' using its variants: Some(value) or None",
		},
		{
			name = "neg_fs_singleton_call.st",
			code = "@main def run(): Unit =\n\tval x = Fs(\"README.md\")\n",
			frag = "'Fs' is a standard library module object, not a constructor",
		},
		{
			name = "neg_fs_dot_file_ctor.st",
			code = "import std.fs\n@main def run(): Unit =\n\tval x = fs.File(\"README.md\")\n",
			frag = "'File' is a top-level type/constructor, not a method on 'fs'",
		},
		{
			name = "neg_std_expr_prefix.st",
			code = "@main def run(): Unit =\n\tval x = std.fs.File(\"README.md\")\n",
			frag = "'std' is a documentation/import namespace, not a runtime value",
		},
		{
			name = "neg_std_unknown_symbol.st",
			code = "import std.fs.NonExistentThing\n@main def run(): Unit =\n\tprintln(1)\n",
			frag = "Cannot find 'NonExistentThing' in standard library module 'std.fs'",
		},
		{
			name = "neg_std_unknown_module.st",
			code = "import std.nonexistentmod\n@main def run(): Unit =\n\tprintln(1)\n",
			frag = "Unknown standard library module 'std.nonexistentmod'",
		},
	}
	for nc in neg_cases {
		p, _ := filepath.join({h.tmp_dir, nc.name}, h.alloc)
		_ = os.write_entire_file_from_string(p, nc.code)
		snap := compile.analyze_entry_for_lsp(p, h.alloc)
		diags := snap.diagnostics[p]
		testing.expectf(t, len(diags) > 0, "Expected diagnostic for %s, got 0", nc.name)
		matched := false
		for d in diags {
			if strings.contains(d.message, nc.frag) {
				matched = true
				break
			}
		}
		testing.expectf(t, matched, "Expected diagnostic containing '%s' for %s, got: %v", nc.frag, nc.name, diags)
	}
}

// ============================================================================
// Architectural Invariant: Strictly Upwards File & Package Dependency DAG
// ============================================================================

@(private = "file")
is_odin_ident_start :: proc(c: u8) -> bool {
	return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c == '_'
}

@(private = "file")
is_odin_ident_char :: proc(c: u8) -> bool {
	return is_odin_ident_start(c) || (c >= '0' && c <= '9')
}

@(private = "file")
strip_odin_comments_and_literals :: proc(src: string, alloc: mem.Allocator) -> string {
	b := strings.builder_make(alloc)
	i := 0
	n := len(src)
	for i < n {
		if i + 1 < n && src[i] == '/' && src[i + 1] == '/' {
			i += 2
			for i < n && src[i] != '\n' {
				i += 1
			}
			continue
		}
		if i + 1 < n && src[i] == '/' && src[i + 1] == '*' {
			depth := 1
			i += 2
			for i < n && depth > 0 {
				if i + 1 < n && src[i] == '/' && src[i + 1] == '*' {
					depth += 1
					i += 2
				} else if i + 1 < n && src[i] == '*' && src[i + 1] == '/' {
					depth -= 1
					i += 2
				} else {
					if src[i] == '\n' do strings.write_byte(&b, '\n')
					i += 1
				}
			}
			continue
		}
		if src[i] == '`' {
			i += 1
			for i < n && src[i] != '`' {
				if src[i] == '\n' do strings.write_byte(&b, '\n')
				i += 1
			}
			if i < n do i += 1
			strings.write_byte(&b, ' ')
			continue
		}
		if src[i] == '"' {
			i += 1
			for i < n && src[i] != '"' {
				if src[i] == '\\' && i + 1 < n {
					i += 2
					continue
				}
				i += 1
			}
			if i < n do i += 1
			strings.write_byte(&b, ' ')
			continue
		}
		if src[i] == '\'' {
			i += 1
			for i < n && src[i] != '\'' {
				if src[i] == '\\' && i + 1 < n {
					i += 2
					continue
				}
				i += 1
			}
			if i < n do i += 1
			strings.write_byte(&b, ' ')
			continue
		}
		strings.write_byte(&b, src[i])
		i += 1
	}
	return strings.to_string(b)
}

@(private = "file")
extract_odin_file_top_defs :: proc(clean: string, alloc: mem.Allocator) -> map[string]bool {
	defs := make(map[string]bool, allocator = alloc)
	when_depths := make(map[int]bool, allocator = alloc)
	brace_depth := 0
	paren_depth := 0
	pending_top_block := false
	next_is_file_private := false
	line_start := true

	i := 0
	n := len(clean)
	for i < n {
		ch := clean[i]
		if ch == '\n' {
			line_start = true
			i += 1
			continue
		}
		if ch == '(' || ch == '[' {
			paren_depth += 1
			i += 1
			continue
		}
		if ch == ')' || ch == ']' {
			if paren_depth > 0 do paren_depth -= 1
			i += 1
			continue
		}
		if ch == '{' {
			brace_depth += 1
			if pending_top_block && paren_depth == 0 {
				when_depths[brace_depth] = true
			}
			pending_top_block = false
			i += 1
			continue
		}
		if ch == '}' {
			delete_key(&when_depths, brace_depth)
			if brace_depth > 0 do brace_depth -= 1
			pending_top_block = false
			i += 1
			continue
		}

		if line_start {
			line_start = false
			eol := i
			for eol < n && clean[eol] != '\n' {
				eol += 1
			}
			line := strings.trim_space(clean[i:eol])
			is_top := paren_depth == 0 && (brace_depth == 0 || when_depths[brace_depth])
			if is_top && len(line) > 0 {
				// Check for `@(private = "file")` / `@(private="file")` attribute on previous/same line
				// Note: string literal `"file"` was stripped to `' '`, leaving `@(private =  )` or `@(private)`
				if strings.has_prefix(line, "@(") {
					close_attr := strings.index_byte(line, ')')
					if close_attr > 0 {
						attr_head := line[:close_attr + 1]
						if strings.contains(attr_head, "private") && strings.contains(attr_head, "=") {
							next_is_file_private = true
						}
						rest := strings.trim_space(line[close_attr + 1:])
						if len(rest) == 0 {
							i += 1
							continue
						}
						line = rest
					}
				}

				if strings.has_prefix(line, "when ") || strings.has_prefix(line, "else when ") ||
				   strings.has_prefix(line, "} else when ") || strings.has_prefix(line, "foreign ") {
					pending_top_block = true
					next_is_file_private = false
				} else if is_odin_ident_start(line[0]) {
					id_end := 1
					for id_end < len(line) && is_odin_ident_char(line[id_end]) {
						id_end += 1
					}
					ident := line[0:id_end]
					after := strings.trim_left_space(line[id_end:])
					is_decl := strings.has_prefix(after, "::") || strings.has_prefix(after, ":=") ||
					           (strings.has_prefix(after, ":") && !strings.has_prefix(after, "::"))
					if is_decl && ident != "package" && ident != "import" && ident != "foreign" && ident != "when" && ident != "else" {
						if !next_is_file_private {
							defs[ident] = true
						}
					}
					next_is_file_private = false
				} else {
					next_is_file_private = false
				}
			}
		}
		i += 1
	}
	return defs
}

@(test)
test_codebase_strict_upwards_file_dependency_dag :: proc(t: ^testing.T) {
	h := init_test_harness(t)
	defer destroy_test_harness(&h)

	repo_root := "."
	if !os.is_file("main.odin") && os.is_file("../main.odin") {
		repo_root = ".."
	}
	testing.expect(t, os.is_file(utils.path_join(repo_root, "main.odin", h.alloc)), "Expected to locate repository root main.odin")

	pkg_dirs := [?]string{
		".", "ast", "compile", "format", "heap", "instructions", "lsp",
		"ops", "parser", "repl", "testrunner", "tests", "tokens", "types", "utils", "vm",
	}

	all_files := make([dynamic]string, 0, 96, h.alloc)
	pkg_to_files := make(map[string][dynamic]string, allocator = h.alloc)
	file_to_pkg := make(map[string]string, allocator = h.alloc)
	cleaned_src := make(map[string]string, allocator = h.alloc)
	file_defs := make(map[string]map[string]bool, allocator = h.alloc)
	pkg_sym_owners := make(map[string]map[string][dynamic]string, allocator = h.alloc)
	file_imports := make(map[string]map[string]string, allocator = h.alloc) // file -> alias -> target pkg_dir

	for pd in pkg_dirs {
		dir_path := repo_root if pd == "." else utils.path_join(repo_root, pd, h.alloc)
		fd, oerr := os.open(dir_path)
		testing.expectf(t, oerr == nil, "Failed to open package dir '%s': %v", dir_path, oerr)
		if oerr != nil do continue
		entries, rerr := os.read_dir(fd, -1, h.alloc)
		os.close(fd)
		testing.expectf(t, rerr == nil, "Failed to read package dir '%s': %v", dir_path, rerr)

		flist := make([dynamic]string, 0, 16, h.alloc)
		sym_map := make(map[string][dynamic]string, allocator = h.alloc)

		for e in entries {
			if e.type == .Directory || !strings.has_suffix(e.name, ".odin") || strings.has_suffix(e.name, "_test.odin") {
				continue
			}
			rel_id := e.name if pd == "." else strings.concatenate({pd, "/", e.name}, h.alloc)
			disk_path := utils.path_join(dir_path, e.name, h.alloc)
			raw_bytes, ferr := os.read_entire_file(disk_path, h.alloc)
			testing.expectf(t, ferr == nil, "Failed to read '%s': %v", disk_path, ferr)
			if ferr != nil do continue
			raw := string(raw_bytes)

			// Parse project `import [alias] "<rel>"` lines
			imps := make(map[string]string, allocator = h.alloc)
			for ln in strings.split_lines(raw, h.alloc) {
				tl := strings.trim_space(ln)
				if !strings.has_prefix(tl, "import ") do continue
				q1 := strings.index_byte(tl, '"')
				q2 := strings.last_index_byte(tl, '"')
				if q1 < 0 || q2 <= q1 do continue
				imp_path := tl[q1 + 1 : q2]
				if strings.contains_rune(imp_path, ':') do continue
				between := strings.trim_space(tl[len("import"):q1])
				target_pkg := utils.path_clean(imp_path if pd == "." else strings.concatenate({pd, "/", imp_path}, h.alloc), h.alloc)
				alias := between if len(between) > 0 else filepath.base(target_pkg)
				if alias != "_" {
					imps[alias] = target_pkg
				}
			}
			file_imports[rel_id] = imps

			clean := strip_odin_comments_and_literals(raw, h.alloc)
			cleaned_src[rel_id] = clean
			defs := extract_odin_file_top_defs(clean, h.alloc)
			file_defs[rel_id] = defs
			for sym in defs {
				owners, has_o := sym_map[sym]
				if !has_o {
					owners = make([dynamic]string, 0, 2, h.alloc)
				}
				append(&owners, rel_id)
				sym_map[sym] = owners
			}

			append(&flist, rel_id)
			append(&all_files, rel_id)
			file_to_pkg[rel_id] = pd
		}
		pkg_to_files[pd] = flist
		pkg_sym_owners[pd] = sym_map
	}

	global_deps := make(map[string]map[string]string, allocator = h.alloc) // file -> dep_file -> witness_symbol
	intra_deps := make(map[string]map[string]string, allocator = h.alloc)

	for f in all_files {
		pd := file_to_pkg[f]
		clean := cleaned_src[f]
		own_defs := file_defs[f]
		pkg_syms := pkg_sym_owners[pd]
		imps := file_imports[f]

		gset := make(map[string]string, allocator = h.alloc)
		iset := make(map[string]string, allocator = h.alloc)

		for ln in strings.split_lines(clean, h.alloc) {
			tl := strings.trim_space(ln)
			if strings.has_prefix(tl, "package ") || strings.has_prefix(tl, "import ") {
				continue
			}
			i := 0
			for i < len(ln) {
				if !is_odin_ident_start(ln[i]) {
					i += 1
					continue
				}
				start := i
				i += 1
				for i < len(ln) && is_odin_ident_char(ln[i]) {
					i += 1
				}
				ident := ln[start:i]
				prev_non_ws := start - 1
				for prev_non_ws >= 0 && (ln[prev_non_ws] == ' ' || ln[prev_non_ws] == '\t') {
					prev_non_ws -= 1
				}
				if prev_non_ws >= 0 && ln[prev_non_ws] == '.' {
					continue
				}

				after := strings.trim_left_space(ln[i:])
				// Cross-package `alias.Sym` reference
				if target_pkg, is_imp := imps[ident]; is_imp && strings.has_prefix(after, ".") {
					rest := strings.trim_left_space(after[1:])
					if len(rest) > 0 && is_odin_ident_start(rest[0]) {
						me := 1
						for me < len(rest) && is_odin_ident_char(rest[me]) {
							me += 1
						}
						msym := rest[:me]
						if tmap, ok_tm := pkg_sym_owners[target_pkg]; ok_tm {
							for tf in tmap[msym] {
								if _, exists := gset[tf]; !exists {
									gset[tf] = strings.concatenate({ident, ".", msym}, h.alloc)
								}
							}
						}
					}
					continue
				}

				// Ignore parameter/struct-field declarations `name: Type` (single `:`)
				if strings.has_prefix(after, ":") && !strings.has_prefix(after, "::") {
					continue
				}
				if own_defs[ident] {
					continue
				}
				if owners, has_sym := pkg_syms[ident]; has_sym {
					for tf in owners {
						if tf != f {
							if _, exists := iset[tf]; !exists {
								iset[tf] = ident
							}
							if _, exists := gset[tf]; !exists {
								gset[tf] = ident
							}
						}
					}
				}
			}
		}

		// Ensure any imported package (e.g. implicit `.EnumLiteral` usage) contributes to global file dependencies
		for alias, target_pkg in imps {
			has_from_pkg := false
			for dep_f in gset {
				if file_to_pkg[dep_f] == target_pkg {
					has_from_pkg = true
					break
				}
			}
			if !has_from_pkg {
				for tf in pkg_to_files[target_pkg] {
					gset[tf] = alias
				}
			}
		}

		intra_deps[f] = iset
		global_deps[f] = gset
	}

	compute_strict_level :: proc(
		t: ^testing.T,
		f: string,
		deps_map: map[string]map[string]string,
		levels: ^map[string]int,
		state: ^map[string]int,
		label: string,
	) -> int {
		if st := state[f]; st == 2 {
			return levels[f]
		} else if st == 1 {
			testing.expectf(t, false, "[%s] Dependency cycle detected involving '%s'", label, f)
			return 1
		}
		state[f] = 1
		max_dep := 0
		for dep_f, witness in deps_map[f] {
			dl := compute_strict_level(t, dep_f, deps_map, levels, state, label)
			if dl > max_dep do max_dep = dl
			_ = witness
		}
		lv := 1 + max_dep
		levels[f] = lv
		state[f] = 2
		return lv
	}

	// 1. Verify strictly upwards intra-package file levels in every package
	intra_levels := make(map[string]int, allocator = h.alloc)
	intra_state := make(map[string]int, allocator = h.alloc)
	for f in all_files {
		_ = compute_strict_level(t, f, intra_deps, &intra_levels, &intra_state, "intra-package")
	}
	for f in all_files {
		lf := intra_levels[f]
		for dep_f, witness in intra_deps[f] {
			ld := intra_levels[dep_f]
			testing.expectf(
				t,
				lf > ld,
				"Intra-package dependency '%s' (L%d) -> '%s' (L%d) via '%s' violates strict upwards layering",
				f, lf, dep_f, ld, witness,
			)
		}
	}

	// 2. Verify strictly upwards global file levels across all packages (and L1 files only use Odin language/core primitives)
	global_levels := make(map[string]int, allocator = h.alloc)
	global_state := make(map[string]int, allocator = h.alloc)
	for f in all_files {
		_ = compute_strict_level(t, f, global_deps, &global_levels, &global_state, "global")
	}
	for f in all_files {
		lf := global_levels[f]
		if lf == 1 {
			testing.expectf(t, len(file_imports[f]) == 0, "Global Level-1 file '%s' must only import Odin language/core primitives", f)
		}
		for dep_f, witness in global_deps[f] {
			ld := global_levels[dep_f]
			testing.expectf(
				t,
				lf > ld,
				"Global file dependency '%s' (L%d) -> '%s' (L%d) via '%s' violates strict upwards layering",
				f, lf, dep_f, ld, witness,
			)
		}
	}
}

expect_compile_diag_substr :: proc(t: ^testing.T, h: ^TestHarness, label: string, src: string, expected_substr: string) {
	bundle, _, diags, ok := compile.try_compile_repl_source(src, "", false, h.alloc)
	if bundle.methods != nil {
		delete(bundle.methods)
	}
	testing.expectf(t, !ok, "[%s] Expected compile failure containing '%s', but compilation succeeded", label, expected_substr)
	found := false
	joined := strings.builder_make(h.alloc)
	for d, idx in diags {
		if idx > 0 do strings.write_string(&joined, " | ")
		strings.write_string(&joined, d.message)
		if strings.contains(d.message, expected_substr) {
			found = true
		}
	}
	testing.expectf(t, found, "[%s] Expected diagnostic containing '%s', got: %s", label, expected_substr, strings.to_string(joined))
}

@(test)
test_docs_html_embedded_json_in_sync :: proc(t: ^testing.T) {
	h := init_test_harness(t)
	defer destroy_test_harness(&h)

	repo_root := "."
	if !os.is_file("main.odin") && os.is_file("../main.odin") {
		repo_root = ".."
	}
	html_path := utils.path_join(repo_root, "docs/index.html", h.alloc)
	raw_bytes, rerr := os.read_entire_file(html_path, h.alloc)
	testing.expectf(t, rerr == nil, "Failed to read '%s': %v", html_path, rerr)
	if rerr != nil do return

	html := string(raw_bytes)
	marker := "<script id=\"stock-api-json\" type=\"application/json\">"
	m_idx := strings.index(html, marker)
	testing.expect(t, m_idx >= 0, "Expected <script id=\"stock-api-json\"> in docs/index.html")
	if m_idx < 0 do return
	after := html[m_idx + len(marker):]
	end_idx := strings.index(after, "</script>")
	testing.expect(t, end_idx >= 0, "Expected closing </script> after #stock-api-json")
	if end_idx < 0 do return

	embedded := strings.trim_space(after[:end_idx])
	expected := strings.trim_space(compile.format_compiler_docs_json(h.alloc))
	testing.expectf(
		t,
		embedded == expected,
		"docs/index.html #stock-api-json drifted from compile.format_compiler_docs_json (embedded %d bytes vs expected %d bytes)",
		len(embedded),
		len(expected),
	)
}

@(test)
test_silent_syntax_rejections_block_spans_and_cycles :: proc(t: ^testing.T) {
	h := init_test_harness(t)
	defer destroy_test_harness(&h)

	// 1. Silent syntax discards now produce located diagnostics
	expect_compile_diag_substr(t, &h, "unknown-annotation", "@tests\ndef foo(): Unit = ()\n", "unknown annotation '@tests'")
	expect_compile_diag_substr(t, &h, "main-with-args", "@main(1)\ndef run(): Unit = ()\n", "'@main' does not take arguments")
	expect_compile_diag_substr(t, &h, "tailrec-with-args", "@tailrec(true)\ndef f(n: Int): Int = if n <= 0 then 0 else f(n - 1)\n", "'@tailrec' does not take arguments")
	expect_compile_diag_substr(t, &h, "ann-on-class", "@main\nclass App\n", "can only be applied to 'def' declarations")
	expect_compile_diag_substr(t, &h, "main-on-member", "object App:\n\t@main def run(): Unit = ()\n", "'@main' can only annotate a top-level 'def'")
	expect_compile_diag_substr(t, &h, "main-on-local", "def outer(): Unit =\n\t@main def inner(): Unit = ()\n\tinner()\n", "cannot be applied to local 'def'")
	expect_compile_diag_substr(t, &h, "variance-plus", "class Box[+T](val v: T)\n", "variance annotation '+'")
	expect_compile_diag_substr(t, &h, "variance-minus", "trait Sink[-T]\n", "variance annotation '-'")
	expect_compile_diag_substr(t, &h, "extends-args", "trait Base\nclass Sub extends Base(1, 2)\n", "cannot take constructor arguments in 'extends'")
	expect_compile_diag_substr(t, &h, "member-type-alias", "object Holder:\n\ttype Id = Int\n", "type alias declarations are only supported at top level")
	expect_compile_diag_substr(t, &h, "enum-case-gadt-tparam", "enum Expr[T]:\n\tcase Lit[U](v: U)\n", "GADT type parameters on individual enum cases are not supported")
	expect_compile_diag_substr(t, &h, "enum-case-gadt-extends", "enum Expr:\n\tcase Lit(v: Int) extends Expr\n", "GADT 'extends' clauses on individual enum cases are not supported")
	expect_compile_diag_substr(t, &h, "sealed-non-trait", "sealed class Foo\n", "'sealed' modifier can only be applied to a 'trait'")
	expect_compile_diag_substr(t, &h, "for-gen-type-mismatch", "val xs = for x: String <- List(1, 2) yield x\n", "Type error in for generator: element type 'Int' is not assignable to declared type 'String'")
	expect_compile_diag_substr(t, &h, "for-val-type-mismatch", "val xs = for x <- List(1, 2); y: String = x + 1 yield y\n", "Type error in for binding: expected 'String', got 'Int'")

	// 2. `StBlock` source spans cover from the start of the block through its end (not collapsing to `.Dedent`)
	blk_src := "def demo(x: Int): Int =\n\tval a = x + 1\n\ta * 2\n"
	prog := parser.parse_source(blk_src, "span_check.st", h.alloc)
	testing.expect(t, len(prog.Decls) == 1, "Expected 1 top-level method decl")
	if len(prog.Decls) == 1 {
		md, is_md := prog.Decls[0].(ast.StMethodDecl)
		testing.expect(t, is_md && md.Body != nil, "Expected method with StBlock body")
		if is_md && md.Body != nil {
			bpos, ok_p := ast.node_pos(md.Body)
			bspan, ok_s := ast.node_full_span(md.Body)
			testing.expectf(t, ok_p && bpos.line == 2, "Expected StBlock start line 2, got line %d", bpos.line)
			val_idx := strings.index(blk_src, "val a")
			end_idx := strings.index(blk_src, "a * 2") + len("a * 2")
			testing.expectf(t, ok_s && bspan.start == val_idx && bspan.end == end_idx, "Expected StBlock span [%d..%d], got [%d..%d]", val_idx, end_idx, bspan.start, bspan.end)
		}
	}

	// 3. Cyclic mutable containers & cyclic `case class` graphs format, compare, and hash without StackOverflowError
	cycle_out := run_stock_snippet(
		t, &h, "cycles.st",
		`case class CNode(id: Int, var next: Option[CNode])
val a = CNode(1, None)
val b = CNode(1, None)
a.next = Some(a)
b.next = Some(b)
println(a.toString)
println(a == b)

val arr = Array[Any](0)
arr(0) = arr
println(arr.toString)
`,
	)
	testing.expect_value(t, strings.trim_space(cycle_out), "CNode(1, Some(<...>))\ntrue\nArray(<...>)")
}

@(test)
test_sealed_tailrec_varargs_formatter_and_star_roundtrip :: proc(t: ^testing.T) {
	h := init_test_harness(t)
	defer destroy_test_harness(&h)

	// 1. Formatter idempotency across `sealed trait`, `@tailrec`, variadic `T*`, spread `xs*`, and binary `*`
	raw_fmt_src := `sealed trait Expr
case class Num(v: Int) extends Expr
case class Sum(items: List[Expr]) extends Expr

@tailrec
def foldInts(acc: Int, rem: List[Int]): Int =
	rem match
		case Nil => acc
		case h :: t => foldInts(acc + h * 2, t)

def combine(scale: Int, nums: Int*): Int =
	foldInts(0, nums) * scale

val base = List(1, 2, 3)
val total = combine(10, 0, base*, 4)
`
	f1, ferr1, fok1 := format.format_source(raw_fmt_src, "fmt_check.st", h.alloc)
	testing.expectf(t, fok1, "Expected formatter pass 1 to succeed, got: %s", ferr1)
	f2, ferr2, fok2 := format.format_source(f1, "fmt_check.st", h.alloc)
	testing.expectf(t, fok2 && f1 == f2, "Expected formatter idempotency: err=%s\nf1:\n%s\nf2:\n%s", ferr2, f1, f2)
	testing.expect(t, strings.contains(f1, "nums: Int*)"), "Expected no space before postfix vararg '*'")
	testing.expect(t, strings.contains(f1, "base*, 4)"), "Expected no space before postfix spread '*'")
	testing.expect(t, strings.contains(f1, "h * 2"), "Expected spaces preserved around binary '*'")

	// 2. `.star` library archive round-trip: `sealed trait` exhaustiveness + cross-package sealing + variadic functions
	lib_dir, _ := filepath.join({h.tmp_dir, "shapeslib"}, h.alloc)
	_ = os.make_directory(lib_dir)
	lib_src_path, _ := filepath.join({lib_dir, "shapes.st"}, h.alloc)
	lib_src := `package shapes

sealed trait Shape
case class Circle(r: Int) extends Shape
case class Rect(w: Int, h: Int) extends Shape
case object OriginDot extends Shape

@tailrec
def repeatTag(tag: String, n: Int, acc: String = ""): String =
	if n <= 0 then acc else repeatTag(tag, n - 1, acc + tag)

def joinTags(sep: String, tags: String*): String =
	tags.mkString(sep)
`
	_ = os.write_entire_file_from_string(lib_src_path, lib_src)
	star_out, _ := filepath.join({h.tmp_dir, "shapes.star"}, h.alloc)
	_ = compile.compile_to_star(lib_dir, star_out, h.alloc)
	star_slash := utils.path_normalize_slashes(star_out, h.alloc)

	app_src := strings.concatenate({
		"import shapes \"", star_slash, "\"\n",
		`def area(s: shapes.Shape): Int =
	s match
		case shapes.Circle(r)  => r * r * 3
		case shapes.Rect(w, h) => w * h
		case shapes.OriginDot  => 0

val extra = List("b", "c")
println(area(shapes.Rect(4, 5)))
println(area(shapes.OriginDot))
println(shapes.repeatTag("xo", 3))
println(shapes.joinTags("-", "a", extra*, "d"))
`,
	}, h.alloc)
	out := run_stock_snippet(t, &h, "use_shapes.st", app_src)
	testing.expect_value(t, strings.trim_space(out), "20\n0\nxoxoxo\na-b-c-d")

	// Cross-file extension of `sealed trait` imported from `.star` library must fail
	bad_ext_path, _ := filepath.join({h.tmp_dir, "bad_ext.st"}, h.alloc)
	bad_ext_src := strings.concatenate({
		"import shapes \"", star_slash, "\"\n",
		"case class Triangle(b: Int, h: Int) extends shapes.Shape\n",
	}, h.alloc)
	_ = os.write_entire_file_from_string(bad_ext_path, bad_ext_src)
	snap := compile.analyze_entry_for_lsp(bad_ext_path, h.alloc)
	found_sealed_err := false
	for _, dlist in snap.diagnostics {
		for d in dlist {
			if strings.contains(d.message, "cannot extend sealed trait 'Shape' outside of its defining file") {
				found_sealed_err = true
			}
		}
	}
	testing.expect(t, found_sealed_err, "Expected cross-package extension of sealed trait from .star to be rejected")
}

@(test)
test_stdlib_docs_in_sync_with_compiler_and_vm_dispatch :: proc(t: ^testing.T) {
	h := init_test_harness(t)
	defer destroy_test_harness(&h)

	repo_root := "."
	if !os.is_file("main.odin") && os.is_file("../main.odin") {
		repo_root = ".."
	}
	vm_dir := utils.path_join(repo_root, "vm", h.alloc)
	fd, oerr := os.open(vm_dir)
	testing.expectf(t, oerr == nil, "Failed to open vm directory '%s': %v", vm_dir, oerr)
	if oerr != nil do return
	entries, rerr := os.read_dir(fd, -1, h.alloc)
	os.close(fd)
	testing.expectf(t, rerr == nil, "Failed to read vm directory: %v", rerr)
	if rerr != nil do return

	vm_literals := make(map[string]bool, allocator = h.alloc)
	// Compiler-lowered built-in intrinsics (`emit_expr.odin` lowers these directly to opcodes/calls)
	vm_literals["decode"] = true
	vm_literals["eprintln"] = true
	vm_literals["eprint"] = true
	vm_literals["assert"] = true
	vm_literals["println"] = true
	vm_literals["print"] = true
	vm_literals["printf"] = true
	vm_literals["eprintf"] = true
	vm_literals["readLine"] = true

	for entry in entries {
		if !strings.has_suffix(entry.name, ".odin") do continue
		fpath := utils.path_join(vm_dir, entry.name, h.alloc)
		raw, ferr := os.read_entire_file(fpath, h.alloc)
		testing.expectf(t, ferr == nil, "Failed to read '%s': %v", fpath, ferr)
		if ferr != nil do continue
		src := string(raw)
		i := 0
		for i < len(src) {
			if src[i] == '/' && i + 1 < len(src) && src[i + 1] == '/' {
				i += 2
				for i < len(src) && src[i] != '\n' do i += 1
			} else if src[i] == '/' && i + 1 < len(src) && src[i + 1] == '*' {
				i += 2
				for i + 1 < len(src) && !(src[i] == '*' && src[i + 1] == '/') do i += 1
				i += 2
			} else if src[i] == '\'' {
				i += 1
				for i < len(src) && src[i] != '\'' {
					if src[i] == '\\' && i + 1 < len(src) {
						i += 2
					} else {
						i += 1
					}
				}
				if i < len(src) do i += 1
			} else if src[i] == '`' {
				i += 1
				for i < len(src) && src[i] != '`' do i += 1
				if i < len(src) do i += 1
			} else if src[i] == '"' {
				i += 1
				start := i
				has_escape := false
				for i < len(src) && src[i] != '"' {
					if src[i] == '\\' && i + 1 < len(src) {
						has_escape = true
						i += 2
					} else {
						i += 1
					}
				}
				if i < len(src) && !has_escape && i > start {
					vm_literals[src[start:i]] = true
				}
				if i < len(src) do i += 1
			} else {
				i += 1
			}
		}
	}

	// 1. Every prelude function in `:doc` must exist in VM / compiler intrinsics
	for pf in compile.PRELUDE_FUNCTIONS {
		testing.expectf(t, vm_literals[pf.name], "PRELUDE_FUNCTIONS entry '%s' missing from VM/compiler dispatch", pf.name)
	}

	// 2. Every module member listed in `:doc` (`compile.STDLIB_IMPORT_OVERVIEWS` & `STDLIB_MODULE_DOCS`)
	//    must be accepted by `compile.is_known_stdlib_member` AND dispatched by the VM!
	mod_names := [?]string{
		"Fs", "File", "Path", "Math", "Sys", "Process", "Time", "DateTime", "Duration",
		"ULong", "Crypto", "Base64", "Url", "Json", "Csv", "Toml", "Cli", "Args", "CliSpec",
		"Net", "Http", "HttpResponse", "Gzip", "Zlib", "Deflate", "Tar", "TarEntry",
		"Zip", "ZipEntry", "Task", "Future", "Channel", "Mutex", "AtomicInt", "Poll",
		"Signal", "Ffi", "CPtr", "Regex", "Bytes", "StringBuilder", "Assert",
		"StdIn", "StdOut", "StdErr", "Console", "SeekFrom", "IoError", "NetError",
		"Iterator", "View", "Ordering",
		"List", "Array", "ArrayBuffer", "Deque", "PriorityQueue", "Map", "MutableMap", "Set", "MutableSet",
	}
	for mod in mod_names {
		btag := ""
		switch mod {
		case "StdIn", "StdOut", "StdErr", "Console":
			btag = strings.concatenate({"IO#", mod}, h.alloc)
		case "View":
			btag = "Iterator#Module"
		case:
			btag = strings.concatenate({mod, "#Module"}, h.alloc)
		}
		for m in compile.get_stdlib_module_members(mod) {
			testing.expectf(
				t,
				compile.is_known_stdlib_member(btag, m.name),
				":doc module member '%s.%s' is rejected by compile.is_known_stdlib_member(%q)",
				mod, m.name, btag,
			)
			if mod != "IoError" && mod != "NetError" {
				testing.expectf(
					t,
					vm_literals[m.name],
					":doc module member '%s.%s' never appears in VM dispatch tables",
					mod, m.name,
				)
			}
		}
	}

	// 3. Every instance member listed in `:doc` must be accepted by `compile.is_known_builtin_instance_member`
	//    AND dispatched by the VM!
	inst_heads := [?]string{
		"String", "Char", "Int", "Long", "Short", "Byte", "UInt", "ULong", "Double", "Float",
		"List", "Array", "Seq", "ArrayBuffer", "Deque", "PriorityQueue",
		"Option", "Iterator", "View", "Ordering", "Result", "IoError", "NetError",
		"Map", "MutableMap", "Set", "MutableSet", "Bytes", "StringBuilder",
		"File", "FileStat", "DirEntry", "Regex", "RegexMatch", "DateTime", "Duration",
		"ParsedUrl", "Json", "CliSpec", "ParsedArgs",
		"TcpStream", "TcpListener", "UdpSocket", "UnixStream", "UnixListener",
		"HttpRequest", "HttpResponse", "HttpServer", "TarEntry", "ZipEntry",
		"Future", "Task", "Channel", "Mutex", "AtomicInt",
		"DynLib", "FfiFn", "CPtr", "ProcessResult", "ChildProcess",
	}
	for head in inst_heads {
		canon_head := head
		if head == "View" do canon_head = "Iterator"
		if head == "Task" do canon_head = "Future"
		for m in compile.get_stdlib_instance_members(head) {
			known_mem, is_builtin := compile.is_known_builtin_instance_member(canon_head, m.name)
			testing.expectf(
				t,
				is_builtin && known_mem,
				":doc instance member '%s.%s' is rejected by compile.is_known_builtin_instance_member(%q)",
				head, m.name, canon_head,
			)
			testing.expectf(
				t,
				vm_literals[m.name],
				":doc instance member '%s.%s' never appears in VM dispatch tables",
				head, m.name,
			)
		}
		for m in compile.get_stdlib_extra_instance_members(head) {
			known_mem, is_builtin := compile.is_known_builtin_instance_member(canon_head, m.name)
			testing.expectf(
				t,
				is_builtin && known_mem,
				":doc extra instance member '%s.%s' is rejected by compile.is_known_builtin_instance_member(%q)",
				head, m.name, canon_head,
			)
			testing.expectf(
				t,
				vm_literals[m.name],
				":doc extra instance member '%s.%s' never appears in VM dispatch tables",
				head, m.name,
			)
		}
	}

	// 4. Bidirectional verification of `stock docs --json` against compiler symbol tables, lexer keywords, and VM dispatch
	raw_json := compile.format_compiler_docs_json(h.alloc)
	parsed_json, jerr := json.parse(transmute([]u8)raw_json, allocator = h.alloc)
	testing.expectf(t, jerr == .None, "Expected valid JSON from format_compiler_docs_json, got: %v", jerr)
	if root_obj, is_root := parsed_json.(json.Object); is_root {
		// 4a. Lexer keywords <-> JSON `lexer.keywords` (including `end`, `elif`, `let`)
		json_kw_set := make(map[string]bool, allocator = h.alloc)
		if lex_obj, ok_lo := root_obj["lexer"].(json.Object); ok_lo {
			if kw_arr, ok_ka := lex_obj["keywords"].(json.Array); ok_ka {
				for kv in kw_arr {
					if ks, ok_ks := kv.(json.String); ok_ks {
						json_kw_set[ks] = true
						testing.expectf(t, tokens.keyword_or_ident(ks) != .Ident, "JSON keyword '%s' is not reserved in lexer", ks)
					}
				}
			}
		}
		for akw in tokens.collect_active_keywords(h.alloc) {
			testing.expectf(t, json_kw_set[akw], "Active lexer keyword '%s' missing from stock docs --json", akw)
		}
		testing.expect(t, json_kw_set["end"] && json_kw_set["elif"] && json_kw_set["let"], "Expected 'end', 'elif', and 'let' in JSON lexer.keywords")

		// 4b. Prelude <-> JSON `prelude`
		json_pre_set := make(map[string]bool, allocator = h.alloc)
		if pre_arr, ok_pa := root_obj["prelude"].(json.Array); ok_pa {
			for pv in pre_arr {
				if po, ok_po := pv.(json.Object); ok_po {
					pname, _ := po["name"].(json.String)
					json_pre_set[pname] = true
					_, in_cat := compile.lookup_prelude_function(pname)
					testing.expectf(t, in_cat && vm_literals[pname], "JSON prelude '%s' missing from compiler/VM", pname)
				}
			}
		}
		for pf in compile.PRELUDE_FUNCTIONS {
			testing.expectf(t, json_pre_set[pf.name], "Compiler prelude '%s' missing from stock docs --json", pf.name)
		}

		// 4c. Imports <-> JSON `imports`
		json_imp_set := make(map[string]bool, allocator = h.alloc)
		if imp_arr, ok_ia := root_obj["imports"].(json.Array); ok_ia {
			for iv in imp_arr {
				if io, ok_io := iv.(json.Object); ok_io {
					iname, _ := io["name"].(json.String)
					json_imp_set[iname] = true
					_, ok_ov := compile.lookup_stdlib_import_overview(iname)
					testing.expectf(t, ok_ov, "JSON import '%s' missing from compiler import overviews", iname)
				}
			}
		}
		for sm in compile.STDLIB_IMPORT_MODULES {
			testing.expectf(t, json_imp_set[sm.name], "Compiler stdlib module '%s' missing from stock docs --json", sm.name)
		}

		// 4d. Primitives + Symbols <-> compiler symbol tables & VM dispatch
		json_sym_set := make(map[string]bool, allocator = h.alloc)
		sections := [2]string{"primitives", "symbols"}
		for sec_key in sections {
			sec_arr, ok_sa := root_obj[sec_key].(json.Array)
			if !ok_sa do continue
			for sv in sec_arr {
				so, ok_so := sv.(json.Object)
				if !ok_so do continue
				sname, _ := so["name"].(json.String)
				json_sym_set[sname] = true

				if mm_arr, ok_mm := so["module_members"].(json.Array); ok_mm && len(mm_arr) > 0 {
					btag := ""
					switch sname {
					case "StdIn", "StdOut", "StdErr", "Console":
						btag = strings.concatenate({"IO#", sname}, h.alloc)
					case "View":
						btag = "Iterator#Module"
					case:
						btag = strings.concatenate({sname, "#Module"}, h.alloc)
					}
					for mv in mm_arr {
						if mo, ok_mo := mv.(json.Object); ok_mo {
							mname, _ := mo["name"].(json.String)
							testing.expectf(
								t,
								compile.is_known_stdlib_member(btag, mname),
								"JSON module_member '%s.%s' missing from compile.is_known_stdlib_member(%q)",
								sname, mname, btag,
							)
							if sname != "IoError" && sname != "NetError" {
								testing.expectf(t, vm_literals[mname], "JSON module_member '%s.%s' missing from VM dispatch", sname, mname)
							}
						}
					}
				}

				canon_head := sname
				if canon_head == "View" do canon_head = "Iterator"
				if canon_head == "Task" do canon_head = "Future"
				inst_keys := [2]string{"instance_members", "extra_instance_members"}
				for ik in inst_keys {
					im_arr, ok_im := so[ik].(json.Array)
					if !ok_im do continue
					for iv2 in im_arr {
						if io2, ok_io2 := iv2.(json.Object); ok_io2 {
							mname, _ := io2["name"].(json.String)
							mret, _ := io2["return_type"].(json.String)
							msig, _ := io2["signature"].(json.String)
							known_mem, is_bi := compile.is_known_builtin_instance_member(canon_head, mname)
							testing.expectf(
								t,
								is_bi && known_mem,
								"JSON %s '%s.%s' missing from compile.is_known_builtin_instance_member(%q)",
								ik, sname, mname, canon_head,
							)
							testing.expectf(t, vm_literals[mname], "JSON %s '%s.%s' missing from VM dispatch", ik, sname, mname)

							if sname == "ArrayBuffer" {
								switch mname {
								case "map", "flatMap", "filter", "filterNot", "distinct", "sorted", "sortBy", "sortWith",
								     "reverse", "tail", "take", "drop", "slice", "zip", "zipWithIndex", "partition", "concat":
									testing.expectf(
										t,
										strings.contains(mret, "ArrayBuffer") && strings.contains(msig, "ArrayBuffer"),
										"Expected JSON ArrayBuffer.%s to document ArrayBuffer return type, got ret=%q sig=%q",
										mname, mret, msig,
									)
								case "pop":
									testing.expectf(t, mret == "Option[T]", "Expected JSON ArrayBuffer.pop return_type 'Option[T]', got %q", mret)
								}
							}
						}
					}
				}

				if sname == "Time" {
					time_mems := make(map[string]bool, allocator = h.alloc)
					if mm_arr, ok_mm := so["module_members"].(json.Array); ok_mm {
						for mv in mm_arr {
							if mo, ok_mo := mv.(json.Object); ok_mo {
								mn, _ := mo["name"].(json.String)
								time_mems[mn] = true
							}
						}
					}
					testing.expect(
						t,
						time_mems["unixMillis"] && time_mems["monoMillis"] && time_mems["nowUtc"] && !time_mems["nowMillis"],
						"Expected JSON Time module_members to list unixMillis/monoMillis/nowUtc and not nowMillis",
					)
				}
				if sname == "CliSpec" {
					cs_mems := make(map[string]bool, allocator = h.alloc)
					if im_arr, ok_im := so["instance_members"].(json.Array); ok_im {
						for mv in im_arr {
							if mo, ok_mo := mv.(json.Object); ok_mo {
								mn, _ := mo["name"].(json.String)
								cs_mems[mn] = true
							}
						}
					}
					testing.expect(t, cs_mems["alias"] && cs_mems["aliases"], "Expected JSON CliSpec instance_members to include alias & aliases")
				}
			}
		}
		for md in compile.STDLIB_MODULE_DOCS {
			testing.expectf(t, json_sym_set[md.name], "Compiler module doc '%s' missing from stock docs --json", md.name)
		}
		for td in compile.STDLIB_BUILTIN_TYPE_DOCS {
			testing.expectf(t, json_sym_set[td.name], "Compiler builtin type doc '%s' missing from stock docs --json", td.name)
		}
	}

	str_len_doc, ok_sl := compile.lookup_stdlib_instance_member("String", "length")
	_, ok_rc := compile.lookup_stdlib_instance_member("String", "runeCount")
	testing.expect(t, ok_sl && ok_rc && strings.contains(str_len_doc.doc, "UTF-8 byte"), "Expected String.length :doc to clarify UTF-8 byte length vs runeCount")

	try_doc, ok_try := compile.lookup_language_construct_doc("?")
	testing.expect(t, ok_try && strings.contains(try_doc.summary, "lambda"), "Expected :doc ? to clarify lambda early-return scoping")

	end_doc, ok_end := compile.lookup_language_construct_doc("end")
	kw_doc, ok_kw_doc := compile.lookup_language_construct_doc("keywords")
	testing.expect(t, ok_end && ok_kw_doc && end_doc.topic == kw_doc.topic && strings.contains(end_doc.syntax, "end"), "Expected :doc end / keywords to list reserved keywords")
}

@(test)
test_plan_static_member_checks_math_ascription_printf_cli_and_test_siblings :: proc(t: ^testing.T) {
	h := init_test_harness(t)
	defer destroy_test_harness(&h)

	// 1. Unknown methods/members on statically known receivers fail at compile time
	expect_compile_diag_substr(t, &h, "time-unknown-call", "val t = Time.nowMillis()\n", "unknown method 'nowMillis' on 'Time'")
	expect_compile_diag_substr(t, &h, "time-unknown-prop", "val t = Time.nowMillis\n", "unknown member 'nowMillis' on 'Time'")
	expect_compile_diag_substr(t, &h, "string-unknown-call", "val s = \"hello\".substr(0, 2)\n", "unknown method 'substr' on 'String'")
	expect_compile_diag_substr(t, &h, "string-unknown-prop", "val n = \"hello\".lenght\n", "unknown member 'lenght' on 'String'; did you mean 'length'?")
	expect_compile_diag_substr(t, &h, "clispec-unknown-call", "val sp = Cli.spec(\"app\").subcmd(\"x\")\n", "unknown method 'subcmd' on 'CliSpec'")
	expect_compile_diag_substr(t, &h, "list-unknown-call", "val xs = List(1, 2).append(3)\n", "unknown method 'append' on 'List[Int]'")
	expect_compile_diag_substr(t, &h, "user-class-unknown-call", "case class Entry(cents: Int)\nval e = Entry(100)\nval x = e.formatCents()\n", "unknown method 'formatCents' on 'Entry'")
	expect_compile_diag_substr(t, &h, "user-class-unknown-prop", "case class Entry(cents: Int)\nval e = Entry(100)\nval x = e.amount\n", "unknown member 'amount' on 'Entry'")
	expect_compile_diag_substr(t, &h, "user-obj-unknown-call", "object Money:\n\tdef format(c: Int): String = c.toString\nval s = Money.parse(\"10\")\n", "unknown method 'parse' on object 'Money'")
	expect_compile_diag_substr(t, &h, "user-enum-unknown-case", "enum Kind:\n\tcase Debit, Credit\nval k = Kind.Transfer\n", "unknown case 'Transfer' on enum 'Kind'")
	expect_compile_diag_substr(t, &h, "tuple-oob-field", "val p = (10, \"hi\")\nval z = p._3\n", "tuple field '_3' out of bounds on 2-tuple")
	expect_compile_diag_substr(t, &h, "ascription-mismatch", "val x = (\"hello\": Int)\n", "Type error in type ascription: expected 'Int', got 'String'")
	expect_compile_diag_substr(t, &h, "math-double-to-int", "val x: Int = Math.abs(-2.5)\n", "expected 'Int', got 'Double'")

	// 2. Polymorphic Math, String.slice, printf `%,d` / `%,f`, CliSpec aliases & unknown-subcommand rejection, and `(expr: Type)` ascriptions
	feature_src := `import std.math.*

def formatCents(cents: Int): String =
	val whole = cents / 100
	val rem = cents % 100
	StdOut.format("$%,d.%02d", whole, rem)

def acceptLong(v: Long): Long = v
def sumList(xs: List[Int]): Int = xs.sum
def greetOpt(o: Option[String]): String = o.getOrElse("anon")
def applyFn(f: Int => Int, x: Int): Int = f(x)

val a1: Int = Math.abs(-320075)
val a2: Int = abs(-125)
val a3: Int = Math.min(400, 1200)
val a4: Int = Math.max(400, 1200)
val a5: Int = Math.clamp(9999, 0, 5000)
val a6: Long = acceptLong(Math.abs((-9000000000: Long)))
val a7: Double = Math.abs(-42.25)

println(formatCents(a1))
println(s"$a2,$a3,$a4,$a5,$a6,$a7")
println(StdOut.format("%,d | %+,d | %,.2f", -1234567, 9876543, 1728.7))

val s = "ledger-2026.csv"
println(s.slice(0, 6) + ":" + s.slice(7, 11) + ":" + s.slice(12))

println(sumList((Nil: List[Int])))
println(greetOpt((None: Option[String])))
println(applyFn((_ * 3: Int => Int), 7))

val ab0 = ArrayBuffer(3, 1, 2, 1)
val abChain: ArrayBuffer[Int] = ab0.distinct.sorted.map(_ * 10)
val abPop: Option[Int] = abChain.pop()
println(s"${abChain.toList}:${abPop.getOrElse(-1)}")

val addSpec = Cli.spec("add", "Record transaction")
	.alias("a", "new")
	.positional("amount", "Amount")
val listSpec = Cli.spec("list", "List transactions")
	.aliases(List("ls", "l"))
val appSpec = Cli.spec("ledger", "Double-entry ledger")
	.subcommand(addSpec)
	.subcommand(listSpec)

val pAlias = appSpec.parse(List("a", "42.10")).unwrap
println(pAlias.subcommand.unwrap + ":" + pAlias.subArgs.unwrap.positional(0).unwrap)
val pList = appSpec.parse(List("ls")).unwrap
println(pList.subcommand.unwrap)
println(appSpec.helpText.contains("add (a, new)"))
val badSub = appSpec.parse(List("bogus"))
println(badSub.isErr && badSub.unwrapErr.contains("Unknown subcommand 'bogus'"))
`
	f_fmt, ferr, fok := format.format_source(feature_src, "plan_features.st", h.alloc)
	testing.expectf(t, fok, "Expected formatter to succeed on parenthesized type ascriptions, got: %s", ferr)
	f_fmt2, _, fok2 := format.format_source(f_fmt, "plan_features.st", h.alloc)
	testing.expect(t, fok2 && f_fmt == f_fmt2, "Expected formatter idempotency on (expr: Type)")

	out := run_stock_snippet(t, &h, "plan_features.st", feature_src)
	expected_lines := strings.join([]string{
		"$3,200.75",
		"125,400,1200,5000,9000000000,42.25",
		"-1,234,567 | +9,876,543 | 1,728.70",
		"ledger:2026:csv",
		"0",
		"anon",
		"21",
		"List(10, 20):30",
		"add:42.10",
		"list",
		"true",
		"true",
	}, "\n", h.alloc)
	testing.expect_value(t, strings.trim_space(out), expected_lines)

	// 3. `stock test` resolves sibling package files automatically (same-dir `package`, multi-file `<pkg>.st` + `<other>.st`, and nested `tests/unit/` without `../`)
	pkg_dir, _ := filepath.join({h.tmp_dir, "ledgerpkg"}, h.alloc)
	_ = os.make_directory(pkg_dir)
	sub_tests_dir, _ := filepath.join({pkg_dir, "tests"}, h.alloc)
	_ = os.make_directory(sub_tests_dir)
	nested_tests_dir, _ := filepath.join({sub_tests_dir, "unit"}, h.alloc)
	_ = os.make_directory(nested_tests_dir)

	money_path, _ := filepath.join({pkg_dir, "money.st"}, h.alloc)
	pkg_named_path, _ := filepath.join({pkg_dir, "ledgerpkg.st"}, h.alloc)
	main_path, _ := filepath.join({pkg_dir, "main.st"}, h.alloc)
	same_dir_test, _ := filepath.join({pkg_dir, "money_test.st"}, h.alloc)
	subdir_test, _ := filepath.join({sub_tests_dir, "sub_ledger_test.st"}, h.alloc)
	nested_test, _ := filepath.join({nested_tests_dir, "nested_ledger_test.st"}, h.alloc)
	subdir_same_pkg_test, _ := filepath.join({sub_tests_dir, "internal_pkg_test.st"}, h.alloc)

	_ = os.write_entire_file_from_string(money_path, `package ledgerpkg

private def secretFeeCents(): Int = 25

object Money:
	def centsToDollars(c: Int): String = StdOut.format("%,.2f", c.toDouble / 100.0)
`)
	_ = os.write_entire_file_from_string(pkg_named_path, `package ledgerpkg

object LedgerFormat:
	def tag(amountCents: Int): String = "$" + Money.centsToDollars(amountCents)
`)
	_ = os.write_entire_file_from_string(main_path, `package ledgerpkg

@main def run(args: List[String]): Unit =
	println(LedgerFormat.tag(100))
`)
	_ = os.write_entire_file_from_string(same_dir_test, `package ledgerpkg

import std.test.*

@test("same-directory test resolves sibling package files automatically")
def testSameDirSibling(): Unit =
	assertEq(Money.centsToDollars(172870), "1,728.70")
	assertEq(secretFeeCents(), 25)
`)
	_ = os.write_entire_file_from_string(subdir_test, `import std.test.*
import "ledgerpkg"

@test("tests/ subdirectory resolves multi-file parent package without relative ../ import")
def testSubdirParentImport(): Unit =
	assertEq(ledgerpkg.Money.centsToDollars(345000), "3,450.00")
	assertEq(ledgerpkg.LedgerFormat.tag(1250), "$12.50")
`)
	_ = os.write_entire_file_from_string(nested_test, `import std.test.*
import ledger "ledgerpkg"

@test("nested tests/unit/ subdirectory resolves project root package without ../")
def testNestedUnitImport(): Unit =
	assertEq(ledger.LedgerFormat.tag(4210), "$42.10")
`)
	_ = os.write_entire_file_from_string(subdir_same_pkg_test, `package ledgerpkg

import std.test.*

@test("tests/ file declaring same package sees package-private declarations")
def testSubdirSamePackageVisibility(): Unit =
	assertEq(secretFeeCents(), 25)
	assertEq(LedgerFormat.tag(500), "$5.00")
`)

	// Compiling `pkg_dir` as an application skips `money_test.st` cleanly
	app_bundle := compile.load_or_compile_target(pkg_dir, h.alloc)
	delete(app_bundle.methods)

	targets := [1]string{sub_tests_dir}
	sum_sub_only, ok_sub_only := testrunner.run_stock_test_suites(testrunner.StockTestOptions{
		targets  = targets[:],
		via_star = false,
		quiet    = true,
	})
	testing.expectf(t, ok_sub_only && sum_sub_only.tests_passed == 3 && sum_sub_only.tests_failed == 0, "Expected 3/3 tests when targeting tests/ directory directly, got %v", sum_sub_only)

	all_targets := [1]string{pkg_dir}
	sum_st, ok_st := testrunner.run_stock_test_suites(testrunner.StockTestOptions{
		targets  = all_targets[:],
		via_star = false,
		quiet    = true,
	})
	testing.expectf(t, ok_st && sum_st.tests_passed == 4 && sum_st.tests_failed == 0, "Expected 4/4 sibling package tests in .st mode, got %v", sum_st)

	sum_star, ok_star := testrunner.run_stock_test_suites(testrunner.StockTestOptions{
		targets  = all_targets[:],
		via_star = true,
		quiet    = true,
	})
	testing.expectf(t, ok_star && sum_star.tests_passed == 4 && sum_star.tests_failed == 0, "Expected 4/4 sibling package tests in .star mode, got %v", sum_star)
}

@(test)
test_match_and_if_branch_type_unification_and_diverging_arms :: proc(t: ^testing.T) {
	h := init_test_harness(t)
	defer destroy_test_harness(&h)

	// 1. Both bugs from `bugs.md` plus related branch/or-pattern/prelude/enum/singleton mismatches fail cleanly
	expect_compile_diag_substr(
		t, &h, "match-unwrapped-result",
		`import std.cli.{Cli, CliSpec, ParsedArgs}
def spec(): CliSpec = Cli.spec("demo").positional("file", "Input file")
def parseArgs(): Result[ParsedArgs, String] =
	spec().parseSys() match
		case Ok(args) => args
		case Err(e) => e
`,
		"Type error in return type of 'parseArgs': expected 'Result[ParsedArgs, String]', got 'ParsedArgs'",
	)
	expect_compile_diag_substr(
		t, &h, "match-println-unit-arm",
		`sealed trait CliAction
case class RunFile(path: String) extends CliAction
case object ShowHelp extends CliAction

def parseCli(res: Result[String, String]): CliAction =
	res match
		case Ok("help") => ShowHelp
		case Ok(path)   => RunFile(path)
		case other      => println(other)
`,
		"Type error in return type of 'parseCli': expected 'CliAction', got 'Unit'",
	)
	expect_compile_diag_substr(
		t, &h, "unannotated-match-union-mismatch",
		`def choose(flag: Boolean) =
	if flag then 42 else "oops"
val n: Int = choose(true)
`,
		"Type error in declaration of 'n': expected 'Int', got 'Int | String'",
	)
	expect_compile_diag_substr(
		t, &h, "or-pattern-heterogeneous-binding",
		`def badOr(r: Result[Int, String]): Int =
	r match
		case Ok(x) | Err(x) => x
`,
		"Type error in return type of 'badOr': expected 'Int', got 'Int | String'",
	)
	expect_compile_diag_substr(
		t, &h, "generic-wrapper-branch-mismatch",
		`case class Box[T](item: T)
def badBox(flag: Boolean): Box[Int] =
	Box(if flag then 1 else "nope")
`,
		"Type error in return type of 'badBox': expected 'Box[Int]', got 'Box[Int | String]'",
	)
	expect_compile_diag_substr(
		t, &h, "enum-unit-case-type-mismatch",
		`enum Mode:
	case Fast, Safe
def badMode(): Int = Mode.Fast
`,
		"Type error in return type of 'badMode': expected 'Int', got 'Mode'",
	)
	expect_compile_diag_substr(
		t, &h, "singleton-obj-type-mismatch",
		`object EmptyMarker
def badMarker(): Int = EmptyMarker
`,
		"Type error in return type of 'badMarker': expected 'Int', got 'EmptyMarker'",
	)

	// 2. Valid sealed-trait multi-subtype branches, common-trait LUB, diverging `Sys.exit` / `return` arms, and `Any` targets compile and execute cleanly
	valid_src := `sealed trait CliAction:
	def label: String

case class RunFile(path: String) extends CliAction:
	override def label: String = s"run:$path"

case object ShowHelp extends CliAction:
	override def label: String = "help"

def parseCli(res: Result[String, String]): CliAction =
	res match
		case Ok("help") => ShowHelp
		case Ok(path)   => RunFile(path)
		case Err(msg)   =>
			eprintln(msg)
			Sys.exit(2)

def parseWithEarlyReturn(opt: Option[String]): CliAction =
	val chosen = opt match
		case Some("help") => ShowHelp
		case Some(p)      => RunFile(p)
		case None         => return ShowHelp
	chosen

val inferredTraitVal = if true then RunFile("app.st") else ShowHelp
val widenedAny: Any = if false then 123 else "fallback"

println(parseCli(Ok("main.st")).label)
println(parseWithEarlyReturn(None).label)
println(inferredTraitVal.label)
println(widenedAny)
`
	out := run_stock_snippet(t, &h, "valid_branch_types.st", valid_src, via_star = true)
	expected_out := "run:main.st\nhelp\nrun:app.st\nfallback"
	testing.expect_value(t, strings.trim_space(out), expected_out)
}

@(test)
test_list_slice_views_branching_cons_and_posix_spawn :: proc(t: ^testing.T) {
	h := init_test_harness(t)
	defer destroy_test_harness(&h)

	src := `@tailrec
def walkSum(xs: List[Int], acc: Long = 0L): Long =
	xs match
		case Nil => acc
		case h :: tl => walkSum(tl, acc + h)

@main def run(): Unit =
	// 1. Branching persistence across shared ListBacking headroom (prepend, append, and interior slice views)
	val base = 2 :: 3 :: Nil
	val branchA = 1 :: base
	val branchB = 99 :: base
	assert(base == List(2, 3))
	assert(branchA == List(1, 2, 3))
	assert(branchB == List(99, 2, 3))

	val tailView = branchA.tail
	val prepOnTail = 77 :: tailView
	assert(tailView == List(2, 3))
	assert(prepOnTail == List(77, 2, 3))
	assert(branchA == List(1, 2, 3))

	val appBase = List.empty[Int].appended(10).appended(20)
	val appA = appBase.appended(30)
	val appB = appBase.appended(99)
	val initView = appA.init
	val appOnInit = initView.appended(88)
	assert(appBase == List(10, 20))
	assert(appA == List(10, 20, 30))
	assert(appB == List(10, 20, 99))
	assert(initView == List(10, 20))
	assert(appOnInit == List(10, 20, 88))

	// 2. O(1) tail/slice views + GC churn across 5,000-element list
	val big = (1 to 5000).toList
	assert(walkSum(big) == 12502500L)
	assert(walkSum(big.drop(1000).take(3000)) == (1001 to 4000).toList.foldLeft(0L)(_ + _))

	// 3. Process.run via posix_spawn with cwd, custom env, stdin pipe, and missing binary
	val tmp = Fs.createTempDir("stock-spawn-test-") match
		case Ok(d) => d
		case Err(e) =>
			println(e.message)
			""
	defer Fs.removeAll(tmp)

	val envMap = Some(Map("STOCK_SPAWN_KEY" -> "ok_42"))
	val res = Process.run(List("sh", "-c", "printf '%s|%s|' \"$STOCK_SPAWN_KEY\" \"$(basename \"$(pwd)\")\"; cat"), cwd = tmp, env = envMap, stdin = "piped")
	res match
		case Ok(r) =>
			assert(r.exitCode == 0)
			assert(r.stdout.startsWith("ok_42|stock-spawn-test-"))
			assert(r.stdout.endsWith("|piped"))
		case Err(e) => assert(false)

	val missing = Process.run(List(Path.join(tmp, "definitely_missing_bin")))
	assert(missing.isErr)
	println("ALL_OK")
`
	out := run_stock_snippet(t, &h, "perf_opts_regression.st", src, via_star = false)
	testing.expect_value(t, strings.trim_space(out), "ALL_OK")

	out_star := run_stock_snippet(t, &h, "perf_opts_regression_star.st", src, via_star = true)
	testing.expect_value(t, strings.trim_space(out_star), "ALL_OK")
}

@(test)
test_all_stdlib_available_at_top_level_without_imports :: proc(t: ^testing.T) {
	h := init_test_harness(t)
	defer destroy_test_harness(&h)

	// Zero `import` declarations: exercises built-in types, module objects, direct constructors,
	// built-in ADT destructuring, runtime `: Type` tests, I/O stream value types, and `@test` assertions.
	src := `
def inspectIoErr(r: Result[FileStat, IoError]): String =
	r match
		case Ok(st) => s"stat:${st.isFile}"
		case Err(IoError.NotFound(msg)) => msg.trim.toUpperCase
		case Err(e) => e.kind

def inspectSeek(s: SeekFrom): Int =
	s match
		case SeekFrom.Start(pos) => pos + 1
		case SeekFrom.Current(d) => d
		case SeekFrom.End(d)     => -d

def inspectRuntimeType(x: Any): String =
	x match
		case st: FileStat     => s"filestat:${st.isFile}"
		case xs: Seq[Int]     => s"seq:${xs.length}"
		case sc: StdIn        => s"stdin:${sc.readInt()}"
		case p: CPtr          => s"cptr:${p.isNull}"
		case resp: HttpResponse => s"http:${resp.status}"
		case _                => "other"

def readFromScanner(sc: StdIn): Int =
	sc.readInt() + sc.readInt()

def writeToStream(out: StdOut, msg: String): Unit =
	out.print(msg)

@main def run(): Unit =
	assertEq(inspectIoErr(Err(IoError.NotFound("  missing file  "))), "MISSING FILE")
	assertEq(inspectSeek(SeekFrom.Start(41)), 42)

	val opt1: Option[Int] = Option.Some(99)
	val opt2: Option[Int] = Option.None
	val res1: Result[String, NetError] = Result.Ok("connected")
	val res2: Result[String, NetError] = Result.Err(NetError.TimedOut("5s"))
	assertEq(assertSome(opt1), 99)
	assertNone(opt2)
	assertEq(assertOk(res1), "connected")
	assertEq(assertErr(res2).kind, "TimedOut")

	val spec: CliSpec = CliSpec("tool", "desc").flag("verbose", "v", "Verbose")
	val parsed: ParsedArgs = assertOk(spec.parse(List("-v", "pos1")))
	assertTrue(parsed.hasFlag("verbose"))
	assertEq(assertSome(parsed.positional(0)), "pos1")

	val te: TarEntry = TarEntry.file("hello.txt", Bytes.fromUtf8("tar-body"))
	val ze: ZipEntry = ZipEntry.file("hello.txt", Bytes.fromUtf8("zip-body"))
	val tarBytes: Bytes = Tar.create(List(te))
	val zipBytes: Bytes = Zip.create(List(ze))
	assertEq(assertOk(Tar.read(tarBytes)).head.text, "tar-body")
	assertEq(assertOk(Zip.read(zipBytes)).head.text, "zip-body")

	val gz: Bytes = Gzip.compress("packed")
	assertEq(assertOk(Gzip.decompressString(gz)), "packed")
	assertEq(Base64.decodeString(Base64.encode("stock")).unwrap, "stock")
	val purl: ParsedUrl = assertOk(Url.parse("https://example.com:8443/api?q=1"))
	assertEq(purl.effectivePort, 8443)

	val j: Json = assertOk(Json.parse("{\"k\":\"val\"}"))
	val jStr = j match
		case Json.Obj(m) => m("k") match
			case Json.Str(s) => s.toUpperCase
			case _ => ""
		case _ => ""
	assertEq(jStr, "VAL")

	val fut: Future[Int] = Task.spawn(() => 21 * 2)
	val ch: Channel[Int] = Channel.bounded[Int](2)
	val mtx: Mutex = Mutex()
	val atom: AtomicInt = AtomicInt(10)
	mtx.withLock(() => atom.addAndGet(fut.await()))
	assertOk(ch.send(atom.get()))
	assertEq(assertSome(ch.recv()), 52)
	ch.close()

	val sc: StdIn = StdIn.fromString("17\n25")
	assertEq(readFromScanner(sc), 42)
	val bufOut: StdOut = StdOut.buffer()
	writeToStream(bufOut, "buffered-ok")
	assertEq(bufOut.output, "buffered-ok")

	val st: FileStat = assertOk(Fs.stat("README.md"))
	assertEq(inspectRuntimeType(st), "filestat:true")
	assertEq(inspectRuntimeType(ArrayBuffer(10, 20, 30)), "seq:3")
	assertEq(inspectRuntimeType(StdIn.fromString("77")), "stdin:77")
	assertEq(inspectRuntimeType(CPtr()), "cptr:true")
	assertEq(inspectRuntimeType(HttpResponse.ok("hi")), "http:200")

	// Built-in stdlib case class destructuring & nested constructor exhaustiveness
	val reHit: String = Regex("([a-z]+)=([0-9]+)", "i").findFirst("user Name=99!") match
		case Some(RegexMatch(matched, startIdx, endIdx, groups)) =>
			s"${matched.toLower}:${endIdx - startIdx}:${groups.mkString(",")}"
		case None => "none"
	assertEq(reHit, "name=99:7:Name,99")

	val statCheck: Boolean = Fs.stat("README.md") match
		case Ok(FileStat(name, _, sz, _, isD, isF, _, _)) => name == "README.md" && sz > 0 && !isD && isF
		case Err(_) => false
	assertTrue(statCheck)

	println("TOPLEVEL_STDLIB_OK")
`
	out := run_stock_snippet(t, &h, "toplevel_stdlib.st", src, via_star = false)
	testing.expect_value(t, strings.trim_space(out), "TOPLEVEL_STDLIB_OK")

	out_star := run_stock_snippet(t, &h, "toplevel_stdlib_star.st", src, via_star = true)
	testing.expect_value(t, strings.trim_space(out_star), "TOPLEVEL_STDLIB_OK")

	// Also verify `stock test` runner executes `@test` files without `import std.test.*`
	test_file, _ := filepath.join({h.tmp_dir, "zero_import_test.st"}, h.alloc)
	_ = os.write_entire_file_from_string(test_file, `
@test("assertions and stdlib types work in @test without any imports")
def testZeroImports(): Unit =
	val d: Duration = Duration.ofMillis(250)
	val re: Regex = Regex("([a-z]+)-([0-9]+)")
	val m: RegexMatch = assertSome(re.findFirst("pkg-42"))
	assertEq(d.toMillis, 250)
	assertEq(m.groups, List("pkg", "42"))
`)
	targets := [1]string{test_file}
	summary, ok_run := testrunner.run_stock_test_suites(testrunner.StockTestOptions{
		targets  = targets[:],
		via_star = false,
		quiet    = true,
	})
	testing.expect(t, ok_run && summary.tests_passed == 1 && summary.tests_failed == 0, "Expected zero-import @test file to pass")
}
