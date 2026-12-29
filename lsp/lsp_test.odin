package lsp

import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:testing"

import "../compile"
import "../utils"

frame_rpc :: proc(b: ^strings.Builder, payload: string) {
	strings.write_string(b, fmt.tprintf("Content-Length: %d\r\n\r\n%s", len(payload), payload))
}

json_escape_for_test :: proc(s: string, alloc: mem.Allocator) -> string {
	b := strings.builder_make(alloc)
	write_json_escaped_string(&b, s)
	return strings.to_string(b)
}

run_test_session :: proc(transcript: string, alloc: mem.Allocator) -> ([]json.Value, int) {
	server := init_server_with_transport(make_memory_transport(transcript))
	defer destroy_server(&server)
	run_server_loop(&server)
	msgs := parse_captured_rpc_messages(&server.transport, alloc)
	return msgs, server.exit_code
}

find_rpc_response :: proc(msgs: []json.Value, target_id: i64) -> (json.Object, bool) {
	for m in msgs {
		if obj, is_o := m.(json.Object); is_o {
			id := extract_rpc_id(obj)
			if id.kind == .Int && id.int_val == target_id {
				return obj, true
			}
		}
	}
	return nil, false
}

@(test)
test_lsp_uri_and_utf16_line_index :: proc(t: ^testing.T) {
	arena := utils.make_arena()
	defer {
		virtual.arena_free_all(arena)
		virtual.arena_destroy(arena)
		free(arena)
	}
	alloc := virtual.arena_allocator(arena)

	// 1. Percent-encoded URI <-> path round-trip
	uri := "file:///tmp/stock%20workspace/sub%20dir/hello%20world.st"
	decoded := file_uri_to_path(uri, alloc)
	testing.expect_value(t, decoded, "/tmp/stock workspace/sub dir/hello world.st")
	re_encoded := path_to_file_uri(decoded, alloc)
	testing.expect_value(t, re_encoded, uri)

	// 2. Leading tabs (1 UTF-16 code unit vs 4 visual columns) + non-BMP emoji (2 UTF-16 code units)
	// Line 1: "\tval msg = \"🚀\" + x"
	// `\t` = 1 byte, 1 UTF-16 unit (visual col 1..4 -> `val` starts at visual col 5, UTF-16 char 1)
	// `"🚀"` = 4 UTF-8 bytes, 2 UTF-16 units
	src := "package demo\n\tval msg = \"🚀\" + x\n"
	li := compile.build_line_index(src, alloc)

	v_byte := compile.visual_line_col_to_byte_offset(li, 2, 5) // `val` at visual col 5
	v_pos := compile.byte_offset_to_lsp_pos(li, v_byte)
	testing.expect_value(t, v_pos.line, 1)
	testing.expect_value(t, v_pos.character, 1)

	x_idx := strings.last_index_byte(src, 'x')
	x_pos := compile.byte_offset_to_lsp_pos(li, x_idx)
	// "\tval msg = \"" (12 UTF-16) + "🚀" (2 UTF-16) + "\" + " (4 UTF-16) = 18
	testing.expect_value(t, x_pos.line, 1)
	testing.expect_value(t, x_pos.character, 18)
	testing.expect_value(t, compile.lsp_pos_to_byte_offset(li, x_pos), x_idx)
}

@(test)
test_lsp_lifecycle_and_malformed_diagnostics_recovery :: proc(t: ^testing.T) {
	arena := utils.make_arena()
	defer {
		virtual.arena_free_all(arena)
		virtual.arena_destroy(arena)
		free(arena)
	}
	alloc := virtual.arena_allocator(arena)

	broken_src := strings.concatenate({
		"def broken(): Unit =\n",
		"\tval missing =\n",
		"\tval badType: Int = \"not_an_int\"\n",
		"\tprintln(noSuchVar)\n",
	}, alloc)

	fixed_src := strings.concatenate({
		"def broken(): Unit =\n",
		"\tval okVal = 42\n",
		"\tval goodType: Int = okVal\n",
		"\tprintln(goodType)\n",
	}, alloc)

	doc_uri := "file:///tmp/stock_lsp_diag_test.st"
	stream := strings.builder_make(alloc)
	frame_rpc(&stream, `{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"rootUri":"file:///tmp"}}`)
	frame_rpc(&stream, `{"jsonrpc":"2.0","method":"initialized","params":{}}`)
	frame_rpc(&stream, fmt.aprintf(
		`{{"jsonrpc":"2.0","method":"textDocument/didOpen","params":{{"textDocument":{{"uri":"%s","languageId":"stock","version":1,"text":%s}}}}}}`,
		doc_uri, json_escape_for_test(broken_src, alloc), allocator = alloc,
	))
	frame_rpc(&stream, fmt.aprintf(
		`{{"jsonrpc":"2.0","method":"textDocument/didChange","params":{{"textDocument":{{"uri":"%s","version":2}},"contentChanges":[{{"text":%s}}]}}}}`,
		doc_uri, json_escape_for_test(fixed_src, alloc), allocator = alloc,
	))
	frame_rpc(&stream, `{"jsonrpc":"2.0","id":2,"method":"shutdown","params":null}`)
	frame_rpc(&stream, `{"jsonrpc":"2.0","id":3,"method":"textDocument/hover","params":{}}`)
	frame_rpc(&stream, `{"jsonrpc":"2.0","method":"exit","params":null}`)

	msgs, exit_code := run_test_session(strings.to_string(stream), alloc)
	testing.expect_value(t, exit_code, 0)

	// Verify `initialize` capabilities
	init_resp, ok_init := find_rpc_response(msgs, 1)
	testing.expect(t, ok_init, "Expected initialize response")
	if ok_init {
		res_obj, _ := json_get_obj(init_resp, "result")
		caps, has_caps := json_get_obj(res_obj, "capabilities")
		testing.expect(t, has_caps, "Expected capabilities object")
	}

	// Collect publishDiagnostics notifications: first should have multiple errors, second should clear to 0!
	diag_counts := make([dynamic]int, 0, alloc)
	for m in msgs {
		if obj, is_o := m.(json.Object); is_o {
			if mname, _ := json_get_str(obj, "method"); mname == "textDocument/publishDiagnostics" {
				p, _ := json_get_obj(obj, "params")
				if u, _ := json_get_str(p, "uri"); u == doc_uri {
					darr, _ := json_get_arr(p, "diagnostics")
					append(&diag_counts, len(darr))
				}
			}
		}
	}
	testing.expect(t, len(diag_counts) == 2, "Expected 2 publishDiagnostics notifications (broken -> fixed)")
	if len(diag_counts) == 2 {
		testing.expect(t, diag_counts[0] >= 2, "Expected diagnostics on malformed + type-invalid buffer")
		testing.expect_value(t, diag_counts[1], 0)
	}

	// Request sent after `shutdown` should receive JSON-RPC error -32600
	post_shutdown, ok_ps := find_rpc_response(msgs, 3)
	testing.expect(t, ok_ps, "Expected error response after shutdown")
	if ok_ps {
		err_obj, has_err := json_get_obj(post_shutdown, "error")
		testing.expect(t, has_err, "Expected error object after shutdown")
		code, _ := json_get_int(err_obj, "code")
		testing.expect_value(t, code, -32600)
	}
}

@(test)
test_lsp_symbols_hover_completion_and_signature_help :: proc(t: ^testing.T) {
	arena := utils.make_arena()
	defer {
		virtual.arena_free_all(arena)
		virtual.arena_destroy(arena)
		free(arena)
	}
	alloc := virtual.arena_allocator(arena)

	// Buffer includes doc comments, private method, trailing-dot expressions, lambda param inference, and import completion!
	src := strings.concatenate({
		"import std.\n",                                            // line 0: `import std.` (char 11)
		"// 2D Euclidean vector.\n",                                // line 1
		"case class Vec2(x: Double, y: Double):\n",                 // line 2
		"\tprivate def secretKey: Int = 7\n",                       // line 3
		"\t// Computes dot product with another vector.\n",         // line 4
		"\tdef dot(other: Vec2, scale: Double = 1.0): Double =\n",  // line 5
		"\t\tthis.\n",                                              // line 6: inside Vec2 (`this.` at char 7)
		"\t\t(x * other.x + y * other.y) * scale\n",                // line 7
		"\n",                                                       // line 8
		"@test(\"vector dot check\")\n",                            // line 9
		"def checkVec(): Unit =\n",                                 // line 10
		"\tval v = Vec2(3.0, 4.0)\n",                               // line 11
		"\tval d = v.dot(v, 2.0)\n",                                // line 12: `dot` at char 12, arg2 after `, ` at char 19
		"\tv.\n",                                                   // line 13: outside Vec2 (`v.` at char 3)
		"\tval xs = List(v)\n",                                     // line 14
		"\tval mapped = xs.map(item => item.)\n",                   // line 15: `item.` inside lambda at char 34
		"\tFs.\n",                                                  // line 16: `Fs.` at char 4
	}, alloc)

	doc_uri := "file:///tmp/stock_lsp_intel_test.st"
	stream := strings.builder_make(alloc)
	frame_rpc(&stream, `{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"rootUri":"file:///tmp"}}`)
	frame_rpc(&stream, fmt.aprintf(
		`{{"jsonrpc":"2.0","method":"textDocument/didOpen","params":{{"textDocument":{{"uri":"%s","languageId":"stock","version":1,"text":%s}}}}}}`,
		doc_uri, json_escape_for_test(src, alloc), allocator = alloc,
	))
	// id 10: documentSymbol
	frame_rpc(&stream, fmt.aprintf(`{{"jsonrpc":"2.0","id":10,"method":"textDocument/documentSymbol","params":{{"textDocument":{{"uri":"%s"}}}}}}`, doc_uri, allocator = alloc))
	// id 11: hover on `dot` in `v.dot(v, 2.0)` (line 12, char 13)
	frame_rpc(&stream, fmt.aprintf(`{{"jsonrpc":"2.0","id":11,"method":"textDocument/hover","params":{{"textDocument":{{"uri":"%s"}},"position":{{"line":12,"character":13}}}}}}`, doc_uri, allocator = alloc))
	// id 12: signatureHelp on 2nd arg of `v.dot(v, 2.0)` (line 12, char 19)
	frame_rpc(&stream, fmt.aprintf(`{{"jsonrpc":"2.0","id":12,"method":"textDocument/signatureHelp","params":{{"textDocument":{{"uri":"%s"}},"position":{{"line":12,"character":19}}}}}}`, doc_uri, allocator = alloc))
	// id 13: dot completion on `v.` outside Vec2 (line 13, char 3) -> must have `dot`, `x`, `copy`, NOT `secretKey`
	frame_rpc(&stream, fmt.aprintf(`{{"jsonrpc":"2.0","id":13,"method":"textDocument/completion","params":{{"textDocument":{{"uri":"%s"}},"position":{{"line":13,"character":3}}}}}}`, doc_uri, allocator = alloc))
	// id 14: dot completion on `this.` inside Vec2 (line 6, char 7) -> MUST include `secretKey`
	frame_rpc(&stream, fmt.aprintf(`{{"jsonrpc":"2.0","id":14,"method":"textDocument/completion","params":{{"textDocument":{{"uri":"%s"}},"position":{{"line":6,"character":7}}}}}}`, doc_uri, allocator = alloc))
	// id 15: dot completion on `item.` inside `xs.map(item => item.)` (line 15, char 34) -> inferred `Vec2`!
	frame_rpc(&stream, fmt.aprintf(`{{"jsonrpc":"2.0","id":15,"method":"textDocument/completion","params":{{"textDocument":{{"uri":"%s"}},"position":{{"line":15,"character":34}}}}}}`, doc_uri, allocator = alloc))
	// id 16: dot completion on `Fs.` (line 16, char 4) -> stdlib Fs methods
	frame_rpc(&stream, fmt.aprintf(`{{"jsonrpc":"2.0","id":16,"method":"textDocument/completion","params":{{"textDocument":{{"uri":"%s"}},"position":{{"line":16,"character":4}}}}}}`, doc_uri, allocator = alloc))
	// id 17: import completion on `import std.` (line 0, char 11) -> `fs`, `collections`, etc.
	frame_rpc(&stream, fmt.aprintf(`{{"jsonrpc":"2.0","id":17,"method":"textDocument/completion","params":{{"textDocument":{{"uri":"%s"}},"position":{{"line":0,"character":11}}}}}}`, doc_uri, allocator = alloc))
	frame_rpc(&stream, `{"jsonrpc":"2.0","id":99,"method":"shutdown","params":null}`)
	frame_rpc(&stream, `{"jsonrpc":"2.0","method":"exit","params":null}`)

	msgs, exit_code := run_test_session(strings.to_string(stream), alloc)
	testing.expect_value(t, exit_code, 0)

	// Verify documentSymbol (id 10)
	sym_resp, ok_sym := find_rpc_response(msgs, 10)
	testing.expect(t, ok_sym, "Expected documentSymbol response")
	if ok_sym {
		syms, is_arr := sym_resp["result"].(json.Array)
		testing.expect(t, is_arr && len(syms) >= 2, "Expected Vec2 and checkVec document symbols")
	}

	// Verify hover on `v.dot` includes signature + doc comment (id 11)
	hov_resp, ok_hov := find_rpc_response(msgs, 11)
	testing.expect(t, ok_hov, "Expected hover response")
	if ok_hov {
		res_obj, _ := json_get_obj(hov_resp, "result")
		contents, _ := json_get_obj(res_obj, "contents")
		md, _ := json_get_str(contents, "value")
		testing.expect(t, strings.contains(md, "def dot(other: Vec2"), "Expected dot signature in hover")
		testing.expect(t, strings.contains(md, "Computes dot product"), "Expected leading // doc comment in hover")
	}

	// Verify signatureHelp activeParameter == 1 (id 12)
	sh_resp, ok_sh := find_rpc_response(msgs, 12)
	testing.expect(t, ok_sh, "Expected signatureHelp response")
	if ok_sh {
		res_obj, has_sh := json_get_obj(sh_resp, "result")
		testing.expect(t, has_sh, "Expected non-null signatureHelp result")
		active_p, _ := json_get_int(res_obj, "activeParameter")
		testing.expect_value(t, active_p, 1)
	}

	// Helper to check labels in a CompletionList response
	has_comp_label :: proc(msgs: []json.Value, req_id: i64, target: string) -> bool {
		resp, ok := find_rpc_response(msgs, req_id)
		if !ok do return false
		res_obj, ok_r := json_get_obj(resp, "result")
		if !ok_r do return false
		items, ok_i := json_get_arr(res_obj, "items")
		if !ok_i do return false
		for it in items {
			if io, is_o := it.(json.Object); is_o {
				if lbl, _ := json_get_str(io, "label"); lbl == target {
					return true
				}
			}
		}
		return false
	}

	// `v.` outside Vec2: public members + case class `.copy`, NO private `secretKey`
	testing.expect(t, has_comp_label(msgs, 13, "dot"), "Expected 'dot' on v.")
	testing.expect(t, has_comp_label(msgs, 13, "x"), "Expected 'x' on v.")
	testing.expect(t, has_comp_label(msgs, 13, "copy"), "Expected 'copy' on case class v.")
	testing.expect(t, !has_comp_label(msgs, 13, "secretKey"), "Private 'secretKey' must be hidden outside Vec2")

	// `this.` inside Vec2: includes `secretKey`
	testing.expect(t, has_comp_label(msgs, 14, "secretKey"), "Private 'secretKey' must be visible on this. inside Vec2")

	// `xs.map(item => item.)`: lambda parameter `item` inferred as `Vec2`
	testing.expect(t, has_comp_label(msgs, 15, "dot"), "Expected lambda param 'item.' to infer Vec2 and suggest 'dot'")

	// `Fs.`: built-in stdlib module completion
	testing.expect(t, has_comp_label(msgs, 16, "readText"), "Expected 'readText' on Fs.")
	testing.expect(t, has_comp_label(msgs, 16, "open"), "Expected 'open' on Fs.")

	// `import std.`: stdlib sub-module completion
	testing.expect(t, has_comp_label(msgs, 17, "fs"), "Expected 'fs' on 'import std.'")
	testing.expect(t, has_comp_label(msgs, 17, "collections"), "Expected 'collections' on 'import std.'")
}

@(test)
test_lsp_cross_file_go_to_definition :: proc(t: ^testing.T) {
	arena := utils.make_arena()
	defer {
		virtual.arena_free_all(arena)
		virtual.arena_destroy(arena)
		free(arena)
	}
	alloc := virtual.arena_allocator(arena)

	tmp_dir := fmt.aprintf("/tmp/stock_lsp_xfile_%d", os.get_pid(), allocator = alloc)
	_ = os.make_directory(tmp_dir)
	defer {
		_ = os.remove(fmt.aprintf("%s/geom.st", tmp_dir, allocator = alloc))
		_ = os.remove(fmt.aprintf("%s/app.st", tmp_dir, allocator = alloc))
		_ = os.remove(tmp_dir)
	}

	geom_path := fmt.aprintf("%s/geom.st", tmp_dir, allocator = alloc)
	app_path := fmt.aprintf("%s/app.st", tmp_dir, allocator = alloc)

	geom_src := strings.concatenate({
		"package geom\n",                              // line 0
		"case class Point(x: Int, y: Int):\n",         // line 1 (`Point` at col 11..16)
		"\tdef shifted(dx: Int): Point =\n",           // line 2 (`shifted` at UTF-16 char 5..12)
		"\t\tPoint(x + dx, y)\n",                      // line 3
	}, alloc)
	_ = os.write_entire_file(geom_path, transmute([]u8)geom_src)

	app_src := strings.concatenate({
		"import geom\n",                               // line 0
		"def run(): Unit =\n",                         // line 1
		"\tval p = geom.Point(1, 2)\n",                // line 2 (`Point` at UTF-16 char 14..19)
		"\tval q = p.shifted(5)\n",                    // line 3 (`shifted` at UTF-16 char 11..18)
	}, alloc)

	app_uri := path_to_file_uri(app_path, alloc)
	geom_uri := path_to_file_uri(geom_path, alloc)
	root_uri := path_to_file_uri(tmp_dir, alloc)

	stream := strings.builder_make(alloc)
	frame_rpc(&stream, fmt.aprintf(`{{"jsonrpc":"2.0","id":1,"method":"initialize","params":{{"rootUri":"%s"}}}}`, root_uri, allocator = alloc))
	frame_rpc(&stream, fmt.aprintf(
		`{{"jsonrpc":"2.0","method":"textDocument/didOpen","params":{{"textDocument":{{"uri":"%s","languageId":"stock","version":1,"text":%s}}}}}}`,
		app_uri, json_escape_for_test(app_src, alloc), allocator = alloc,
	))
	// id 20: Go-to-Definition on `Point` in `geom.Point(1, 2)` (line 2, char 15)
	frame_rpc(&stream, fmt.aprintf(`{{"jsonrpc":"2.0","id":20,"method":"textDocument/definition","params":{{"textDocument":{{"uri":"%s"}},"position":{{"line":2,"character":15}}}}}}`, app_uri, allocator = alloc))
	// id 21: Go-to-Definition on `shifted` in `p.shifted(5)` (line 3, char 13)
	frame_rpc(&stream, fmt.aprintf(`{{"jsonrpc":"2.0","id":21,"method":"textDocument/definition","params":{{"textDocument":{{"uri":"%s"}},"position":{{"line":3,"character":13}}}}}}`, app_uri, allocator = alloc))
	frame_rpc(&stream, `{"jsonrpc":"2.0","id":99,"method":"shutdown","params":null}`)
	frame_rpc(&stream, `{"jsonrpc":"2.0","method":"exit","params":null}`)

	msgs, exit_code := run_test_session(strings.to_string(stream), alloc)
	testing.expect_value(t, exit_code, 0)

	// Verify id 20 jumps to `geom.st` line 1, char 11 (`Point`)
	def1, ok1 := find_rpc_response(msgs, 20)
	testing.expect(t, ok1, "Expected definition response for geom.Point")
	if ok1 {
		loc, has_loc := json_get_obj(def1, "result")
		testing.expect(t, has_loc, "Expected Location object for geom.Point")
		u, _ := json_get_str(loc, "uri")
		testing.expect_value(t, u, geom_uri)
		rng, _ := json_get_obj(loc, "range")
		st, _ := json_get_obj(rng, "start")
		ln, _ := json_get_int(st, "line")
		ch, _ := json_get_int(st, "character")
		testing.expect_value(t, ln, 1)
		testing.expect_value(t, ch, 11)
	}

	// Verify id 21 jumps to `geom.st` line 2, char 5 (`shifted`, after 1 leading `\t` + `def `)
	def2, ok2 := find_rpc_response(msgs, 21)
	testing.expect(t, ok2, "Expected definition response for p.shifted")
	if ok2 {
		loc, has_loc := json_get_obj(def2, "result")
		testing.expect(t, has_loc, "Expected Location object for p.shifted")
		u, _ := json_get_str(loc, "uri")
		testing.expect_value(t, u, geom_uri)
		rng, _ := json_get_obj(loc, "range")
		st, _ := json_get_obj(rng, "start")
		ln, _ := json_get_int(st, "line")
		ch, _ := json_get_int(st, "character")
		testing.expect_value(t, ln, 2)
		testing.expect_value(t, ch, 5)
	}
}

@(test)
test_lsp_references_rename_workspace_symbols_and_formatting :: proc(t: ^testing.T) {
	arena := utils.make_arena()
	defer {
		virtual.arena_free_all(arena)
		virtual.arena_destroy(arena)
		free(arena)
	}
	alloc := virtual.arena_allocator(arena)

	tmp_dir := fmt.aprintf("/tmp/stock_lsp_refactor_%d", os.get_pid(), allocator = alloc)
	_ = os.make_directory(tmp_dir)
	geom_path := fmt.aprintf("%s/geom.st", tmp_dir, allocator = alloc)
	app_path := fmt.aprintf("%s/app.st", tmp_dir, allocator = alloc)
	messy_path := fmt.aprintf("%s/messy.st", tmp_dir, allocator = alloc)
	defer {
		_ = os.remove(geom_path)
		_ = os.remove(app_path)
		_ = os.remove(messy_path)
		_ = os.remove(tmp_dir)
	}

	geom_src := strings.concatenate({
		"package geom\n",                              // line 0
		"case class Point(x: Int, y: Int):\n",         // line 1
		"\tdef shifted(dx: Int): Point =\n",           // line 2 (`shifted` at char 5..12)
		"\t\tPoint(x + dx, y)\n",                      // line 3
	}, alloc)
	_ = os.write_entire_file(geom_path, transmute([]u8)geom_src)

	app_src := strings.concatenate({
		"import geom\n",                               // line 0
		"def run(): Int =\n",                          // line 1
		"\tval p = geom.Point(1, 2)\n",                // line 2
		"\tval q = p.shifted(5)\n",                    // line 3 (`shifted` at char 11..18)
		"\tq.shifted(1).x\n",                          // line 4 (`shifted` at char 3..10)
	}, alloc)
	_ = os.write_entire_file(app_path, transmute([]u8)app_src)

	messy_src := "// header comment\ndef calc(a:Int,b:Int):Int=\n\tval s=a+b*2 // inline\n\ts\n"
	_ = os.write_entire_file(messy_path, transmute([]u8)messy_src)

	geom_uri := path_to_file_uri(geom_path, alloc)
	app_uri := path_to_file_uri(app_path, alloc)
	messy_uri := path_to_file_uri(messy_path, alloc)
	root_uri := path_to_file_uri(tmp_dir, alloc)

	stream := strings.builder_make(alloc)
	frame_rpc(&stream, fmt.aprintf(`{{"jsonrpc":"2.0","id":1,"method":"initialize","params":{{"rootUri":"%s"}}}}`, root_uri, allocator = alloc))
	// Notice we ONLY didOpen `geom.st` (NOT `app.st`) to verify workspace scanning finds references in `app.st`!
	frame_rpc(&stream, fmt.aprintf(
		`{{"jsonrpc":"2.0","method":"textDocument/didOpen","params":{{"textDocument":{{"uri":"%s","languageId":"stock","version":1,"text":%s}}}}}}`,
		geom_uri, json_escape_for_test(geom_src, alloc), allocator = alloc,
	))
	frame_rpc(&stream, fmt.aprintf(
		`{{"jsonrpc":"2.0","method":"textDocument/didOpen","params":{{"textDocument":{{"uri":"%s","languageId":"stock","version":1,"text":%s}}}}}}`,
		messy_uri, json_escape_for_test(messy_src, alloc), allocator = alloc,
	))

	// id 30: Find references on `shifted` in `geom.st` (line 2, char 6) WITH declaration
	frame_rpc(&stream, fmt.aprintf(
		`{{"jsonrpc":"2.0","id":30,"method":"textDocument/references","params":{{"textDocument":{{"uri":"%s"}},"position":{{"line":2,"character":6}},"context":{{"includeDeclaration":true}}}}}}`,
		geom_uri, allocator = alloc,
	))
	// id 31: Find references on `shifted` WITHOUT declaration
	frame_rpc(&stream, fmt.aprintf(
		`{{"jsonrpc":"2.0","id":31,"method":"textDocument/references","params":{{"textDocument":{{"uri":"%s"}},"position":{{"line":2,"character":6}},"context":{{"includeDeclaration":false}}}}}}`,
		geom_uri, allocator = alloc,
	))
	// id 32: prepareRename on `shifted`
	frame_rpc(&stream, fmt.aprintf(
		`{{"jsonrpc":"2.0","id":32,"method":"textDocument/prepareRename","params":{{"textDocument":{{"uri":"%s"}},"position":{{"line":2,"character":6}}}}}}`,
		geom_uri, allocator = alloc,
	))
	// id 33: rename `shifted` -> `translated` across `geom.st` and `app.st`
	frame_rpc(&stream, fmt.aprintf(
		`{{"jsonrpc":"2.0","id":33,"method":"textDocument/rename","params":{{"textDocument":{{"uri":"%s"}},"position":{{"line":2,"character":6}},"newName":"translated"}}}}`,
		geom_uri, allocator = alloc,
	))
	// id 34: invalid rename to reserved keyword `match` -> expect JSON-RPC error
	frame_rpc(&stream, fmt.aprintf(
		`{{"jsonrpc":"2.0","id":34,"method":"textDocument/rename","params":{{"textDocument":{{"uri":"%s"}},"position":{{"line":2,"character":6}},"newName":"match"}}}}`,
		geom_uri, allocator = alloc,
	))
	// id 35: workspace/symbol query `"shift"`
	frame_rpc(&stream, `{"jsonrpc":"2.0","id":35,"method":"workspace/symbol","params":{"query":"shift"}}`)
	// id 36: textDocument/formatting on `messy.st`
	frame_rpc(&stream, fmt.aprintf(
		`{{"jsonrpc":"2.0","id":36,"method":"textDocument/formatting","params":{{"textDocument":{{"uri":"%s"}},"options":{{"tabSize":4,"insertSpaces":false}}}}}}`,
		messy_uri, allocator = alloc,
	))
	frame_rpc(&stream, `{"jsonrpc":"2.0","id":99,"method":"shutdown","params":null}`)
	frame_rpc(&stream, `{"jsonrpc":"2.0","method":"exit","params":null}`)

	msgs, exit_code := run_test_session(strings.to_string(stream), alloc)
	testing.expect_value(t, exit_code, 0)

	// Verify capabilities advertised in `initialize` (id 1)
	if init_resp, ok_i := find_rpc_response(msgs, 1); ok_i {
		res_obj, _ := json_get_obj(init_resp, "result")
		caps, _ := json_get_obj(res_obj, "capabilities")
		refs_p, _ := json_get_bool(caps, "referencesProvider")
		ws_p, _ := json_get_bool(caps, "workspaceSymbolProvider")
		fmt_p, _ := json_get_bool(caps, "documentFormattingProvider")
		_, has_ren := json_get_obj(caps, "renameProvider")
		testing.expect(t, refs_p && ws_p && fmt_p && has_ren, "Expected refactoring & formatting providers in initialize capabilities")
	}

	// id 30: 3 locations (1 decl in geom.st + 2 calls in app.st); id 31: 2 locations (2 calls in app.st)
	if r30, ok30 := find_rpc_response(msgs, 30); ok30 {
		arr30, has30 := json_get_arr(r30, "result")
		testing.expectf(t, has30 && len(arr30) == 3, "Expected 3 references (with decl), got %d", len(arr30))
	}
	if r31, ok31 := find_rpc_response(msgs, 31); ok31 {
		arr31, has31 := json_get_arr(r31, "result")
		testing.expectf(t, has31 && len(arr31) == 2, "Expected 2 references (without decl), got %d", len(arr31))
	}

	// id 32: prepareRename returns placeholder == "shifted"
	if r32, ok32 := find_rpc_response(msgs, 32); ok32 {
		obj32, has32 := json_get_obj(r32, "result")
		testing.expect(t, has32, "Expected prepareRename object")
		ph, _ := json_get_str(obj32, "placeholder")
		testing.expect_value(t, ph, "shifted")
	}

	// id 33: WorkspaceEdit modifies BOTH `geom_uri` (1 edit) and `app_uri` (2 edits)
	if r33, ok33 := find_rpc_response(msgs, 33); ok33 {
		we, _ := json_get_obj(r33, "result")
		changes, _ := json_get_obj(we, "changes")
		geom_edits, has_g := json_get_arr(changes, geom_uri)
		app_edits, has_a := json_get_arr(changes, app_uri)
		testing.expectf(t, has_g && len(geom_edits) == 1, "Expected 1 rename edit in geom.st, got %d", len(geom_edits))
		testing.expectf(t, has_a && len(app_edits) == 2, "Expected 2 rename edits in app.st, got %d", len(app_edits))
	}

	// id 34: keyword rename rejected with JSON-RPC error
	if r34, ok34 := find_rpc_response(msgs, 34); ok34 {
		_, has_err := json_get_obj(r34, "error")
		testing.expect(t, has_err, "Expected RPC error when renaming to reserved keyword 'match'")
	}

	// id 35: workspace/symbol finds `shifted`
	if r35, ok35 := find_rpc_response(msgs, 35); ok35 {
		syms, has_s := json_get_arr(r35, "result")
		testing.expect(t, has_s && len(syms) >= 1, "Expected workspace/symbol to find 'shifted'")
		if len(syms) >= 1 {
			s0, _ := syms[0].(json.Object)
			sname, _ := json_get_str(s0, "name")
			testing.expect_value(t, sname, "shifted")
		}
	}

	// id 36: formatting canonicalizes `messy.st` while preserving comments
	if r36, ok36 := find_rpc_response(msgs, 36); ok36 {
		fedits, has_f := json_get_arr(r36, "result")
		testing.expect(t, has_f && len(fedits) == 1, "Expected 1 full-document formatting edit")
		if len(fedits) == 1 {
			e0, _ := fedits[0].(json.Object)
			nt, _ := json_get_str(e0, "newText")
			want_fmt := "// header comment\ndef calc(a: Int, b: Int): Int =\n\tval s = a + b * 2 // inline\n\ts\n"
			testing.expect_value(t, nt, want_fmt)
		}
	}
}

@(test)
test_lsp_comptime_shadowing_and_nonfatal_resilience :: proc(t: ^testing.T) {
	arena := utils.make_arena()
	defer {
		virtual.arena_free_all(arena)
		virtual.arena_destroy(arena)
		free(arena)
	}
	alloc := virtual.arena_allocator(arena)

	// 1. Regression for `import std.cli.*` + `object App { def spec(): CliSpec; def run() = { val cli = spec() } }`
	// (`spec` on `this` must shadow `Cli#Module.spec` during comptime eligibility checks and never abort LSP).
	shadow_src := strings.concatenate({
		"import std.cli.*\n",                                       // line 0
		"object App:\n",                                            // line 1
		"\tval version: String = \"0.1.0\"\n",                      // line 2
		"\tdef spec(): CliSpec =\n",                                // line 3
		"\t\tCliSpec(\"ledger\", \"finance tracker\").version(version)\n", // line 4
		"\tdef run(argv: List[String]): String =\n",                // line 5
		"\t\tval cli = spec()\n",                                   // line 6 (`spec` at char 12..16)
		"\t\tcli.helpText\n",                                       // line 7
	}, alloc)

	// 2. Regression for speculative/explicit comptime VM runtime errors & unknown parent trait completions:
	// - `(1: Any)(2)` (CallValue on non-ref i64)
	// - `Bytes.alloc(-1)` (negative allocation assertion)
	// - `class Broken extends MissingTrait` + `this.` completion + `import ""` definition query
	hazard_src := strings.concatenate({
		"import \"\"\n",                                            // line 0 (`""` at char 7..9)
		"import std.bytes.*\n",                                     // line 1
		"val badCall = (1: Any)(2)\n",                              // line 2
		"val badBytes = Bytes.alloc(-1)\n",                         // line 3
		"class Broken extends MissingTrait:\n",                     // line 4
		"\tval knownField: Int = 7\n",                              // line 5
		"\tdef probe(): Unit =\n",                                  // line 6
		"\t\tthis.\n",                                              // line 7 (`this.` at char 7)
	}, alloc)

	shadow_uri := "file:///tmp/stock_lsp_cli_shadow.st"
	hazard_uri := "file:///tmp/stock_lsp_comptime_hazard.st"

	stream := strings.builder_make(alloc)
	frame_rpc(&stream, `{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"rootUri":"file:///tmp"}}`)
	frame_rpc(&stream, fmt.aprintf(
		`{{"jsonrpc":"2.0","method":"textDocument/didOpen","params":{{"textDocument":{{"uri":"%s","languageId":"stock","version":1,"text":%s}}}}}}`,
		shadow_uri, json_escape_for_test(shadow_src, alloc), allocator = alloc,
	))
	// id 40: Go-to-Definition on `spec()` inside `App.run` -> must resolve to `App.spec` at line 3
	frame_rpc(&stream, fmt.aprintf(
		`{{"jsonrpc":"2.0","id":40,"method":"textDocument/definition","params":{{"textDocument":{{"uri":"%s"}},"position":{{"line":6,"character":13}}}}}}`,
		shadow_uri, allocator = alloc,
	))
	frame_rpc(&stream, fmt.aprintf(
		`{{"jsonrpc":"2.0","method":"textDocument/didOpen","params":{{"textDocument":{{"uri":"%s","languageId":"stock","version":1,"text":%s}}}}}}`,
		hazard_uri, json_escape_for_test(hazard_src, alloc), allocator = alloc,
	))
	// id 41: Completion on `this.` inside `class Broken extends MissingTrait` -> must not exit on unknown parent trait
	frame_rpc(&stream, fmt.aprintf(
		`{{"jsonrpc":"2.0","id":41,"method":"textDocument/completion","params":{{"textDocument":{{"uri":"%s"}},"position":{{"line":7,"character":7}}}}}}`,
		hazard_uri, allocator = alloc,
	))
	// id 42: Definition on empty `import ""` -> must not exit via loader_error
	frame_rpc(&stream, fmt.aprintf(
		`{{"jsonrpc":"2.0","id":42,"method":"textDocument/definition","params":{{"textDocument":{{"uri":"%s"}},"position":{{"line":0,"character":8}}}}}}`,
		hazard_uri, allocator = alloc,
	))
	frame_rpc(&stream, `{"jsonrpc":"2.0","id":99,"method":"shutdown","params":null}`)
	frame_rpc(&stream, `{"jsonrpc":"2.0","method":"exit","params":null}`)

	msgs, exit_code := run_test_session(strings.to_string(stream), alloc)
	testing.expect_value(t, exit_code, 0)

	// Verify `shadow_uri` produced 0 diagnostics
	found_shadow_diag := false
	for m in msgs {
		if obj, is_o := m.(json.Object); is_o {
			if mname, _ := json_get_str(obj, "method"); mname == "textDocument/publishDiagnostics" {
				p, _ := json_get_obj(obj, "params")
				if u, _ := json_get_str(p, "uri"); u == shadow_uri {
					darr, _ := json_get_arr(p, "diagnostics")
					found_shadow_diag = true
					testing.expect_value(t, len(darr), 0)
				}
			}
		}
	}
	testing.expect(t, found_shadow_diag, "Expected publishDiagnostics for shadow_uri")

	// Verify id 40 jumps to `def spec()` on line 3
	if r40, ok40 := find_rpc_response(msgs, 40); ok40 {
		loc, has_loc := json_get_obj(r40, "result")
		testing.expect(t, has_loc, "Expected definition Location for spec()")
		rng, _ := json_get_obj(loc, "range")
		st, _ := json_get_obj(rng, "start")
		ln, _ := json_get_int(st, "line")
		testing.expect_value(t, ln, 3)
	} else {
		testing.expect(t, false, "Missing definition response for spec()")
	}

	// Verify id 41 returned `knownField` in completion items without crashing
	if r41, ok41 := find_rpc_response(msgs, 41); ok41 {
		res_obj, ok_r := json_get_obj(r41, "result")
		items, ok_i := json_get_arr(res_obj, "items")
		testing.expect(t, ok_r && ok_i, "Expected completion list on Broken.this.")
		saw_field := false
		for it in items {
			if io, is_o := it.(json.Object); is_o {
				if lbl, _ := json_get_str(io, "label"); lbl == "knownField" {
					saw_field = true
				}
			}
		}
		testing.expect(t, saw_field, "Expected 'knownField' in Broken.this. completions")
	} else {
		testing.expect(t, false, "Missing completion response for Broken.this.")
	}

	// Verify id 42 returned cleanly (null) without crashing
	_, ok42 := find_rpc_response(msgs, 42)
	testing.expect(t, ok42, "Expected clean response for definition on empty import")
}

@(test)
test_lsp_toplevel_stdlib_without_imports :: proc(t: ^testing.T) {
	arena := utils.make_arena()
	defer {
		virtual.arena_free_all(arena)
		virtual.arena_destroy(arena)
		free(arena)
	}
	alloc := virtual.arena_allocator(arena)

	// Zero imports! Uses top-level built-in types, direct constructors, test assertions, and ADT pattern matching.
	src := strings.concatenate({
		"def check(res: Result[FileStat, IoError]): Int =\n", // line 0
		"\tval st = assertOk(res)\n",                         // line 1
		"\tst.\n",                                            // line 2 (`st.` at char 4)
		"\tval sp = CliSpec(\"demo\", \"desc\")\n",           // line 3 (`CliSpec(` open paren at char 17)
		"\tsp.\n",                                            // line 4 (`sp.` at char 4)
		"\tres match\n",                                      // line 5
		"\t\tcase Ok(fs) => fs.size\n",                       // line 6
		"\t\tcase Err(IoError.NotFound(msg)) => msg.\n",      // line 7 (`msg.` at char 41)
		"\t\tcase Err(e) => e.message.length\n",              // line 8
		"@test def t1(): Unit =\n",                           // line 9
		"\tassertE\n",                                        // line 10 (`assertE` at char 8)
	}, alloc)

	uri := "file:///tmp/stock_lsp_no_import_stdlib.st"
	stream := strings.builder_make(alloc)
	frame_rpc(&stream, `{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"rootUri":"file:///tmp"}}`)
	frame_rpc(&stream, fmt.aprintf(
		`{{"jsonrpc":"2.0","method":"textDocument/didOpen","params":{{"textDocument":{{"uri":"%s","languageId":"stock","version":1,"text":%s}}}}}}`,
		uri, json_escape_for_test(src, alloc), allocator = alloc,
	))
	// id 50: Top-level type completion on `FileS` prefix at line 0, char 27
	frame_rpc(&stream, fmt.aprintf(
		`{{"jsonrpc":"2.0","id":50,"method":"textDocument/completion","params":{{"textDocument":{{"uri":"%s"}},"position":{{"line":0,"character":27}}}}}}`,
		uri, allocator = alloc,
	))
	// id 51: Dot completion on `st.` (inferred `FileStat` via `assertOk(res)`) at line 2, char 4
	frame_rpc(&stream, fmt.aprintf(
		`{{"jsonrpc":"2.0","id":51,"method":"textDocument/completion","params":{{"textDocument":{{"uri":"%s"}},"position":{{"line":2,"character":4}}}}}}`,
		uri, allocator = alloc,
	))
	// id 52: Signature help inside `CliSpec("demo", "desc")` at line 3, char 19
	frame_rpc(&stream, fmt.aprintf(
		`{{"jsonrpc":"2.0","id":52,"method":"textDocument/signatureHelp","params":{{"textDocument":{{"uri":"%s"}},"position":{{"line":3,"character":19}}}}}}`,
		uri, allocator = alloc,
	))
	// id 53: Dot completion on `sp.` (inferred `CliSpec` via direct constructor) at line 4, char 4
	frame_rpc(&stream, fmt.aprintf(
		`{{"jsonrpc":"2.0","id":53,"method":"textDocument/completion","params":{{"textDocument":{{"uri":"%s"}},"position":{{"line":4,"character":4}}}}}}`,
		uri, allocator = alloc,
	))
	// id 54: Dot completion on `msg.` inside `case Err(IoError.NotFound(msg))` (`String`) at line 7, char 41
	frame_rpc(&stream, fmt.aprintf(
		`{{"jsonrpc":"2.0","id":54,"method":"textDocument/completion","params":{{"textDocument":{{"uri":"%s"}},"position":{{"line":7,"character":41}}}}}}`,
		uri, allocator = alloc,
	))
	// id 55: Top-level prelude assertion completion on `assertE` at line 10, char 8
	frame_rpc(&stream, fmt.aprintf(
		`{{"jsonrpc":"2.0","id":55,"method":"textDocument/completion","params":{{"textDocument":{{"uri":"%s"}},"position":{{"line":10,"character":8}}}}}}`,
		uri, allocator = alloc,
	))
	frame_rpc(&stream, `{"jsonrpc":"2.0","id":99,"method":"shutdown","params":null}`)
	frame_rpc(&stream, `{"jsonrpc":"2.0","method":"exit","params":null}`)

	msgs, exit_code := run_test_session(strings.to_string(stream), alloc)
	testing.expect_value(t, exit_code, 0)

	has_comp_label :: proc(msgs: []json.Value, id: i64, target: string) -> bool {
		resp, ok := find_rpc_response(msgs, id)
		if !ok do return false
		res_obj, ok_r := json_get_obj(resp, "result")
		if !ok_r do return false
		items, ok_i := json_get_arr(res_obj, "items")
		if !ok_i do return false
		for it in items {
			if io, is_o := it.(json.Object); is_o {
				if lbl, _ := json_get_str(io, "label"); lbl == target {
					return true
				}
			}
		}
		return false
	}

	testing.expect(t, has_comp_label(msgs, 50, "FileStat"), "Expected built-in 'FileStat' in top-level LSP completions without import")
	testing.expect(t, has_comp_label(msgs, 51, "modifiedUnixMs"), "Expected FileStat member 'modifiedUnixMs' after assertOk(res)")
	testing.expect(t, has_comp_label(msgs, 53, "subcommand"), "Expected CliSpec member 'subcommand' after CliSpec(...)")
	testing.expect(t, has_comp_label(msgs, 54, "toUpper"), "Expected String member 'toUpper' on IoError.NotFound(msg) binding")
	testing.expect(t, has_comp_label(msgs, 55, "assertEq") && has_comp_label(msgs, 55, "assertErr"), "Expected built-in 'assertEq'/'assertErr' in top-level completions without import")

	if r52, ok52 := find_rpc_response(msgs, 52); ok52 {
		res_obj, ok_r := json_get_obj(r52, "result")
		sigs, ok_s := json_get_arr(res_obj, "signatures")
		testing.expect(t, ok_r && ok_s && len(sigs) > 0, "Expected signature help for direct constructor CliSpec(...)")
	} else {
		testing.expect(t, false, "Missing signatureHelp response for CliSpec(...)")
	}
}
