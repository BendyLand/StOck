package lsp

import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:mem/virtual"
import "core:os"
import "core:strings"

import "../compile"
import tok "../tokens"
import "../utils"

// ============================================================================
// StOck Language Server State & Request Dispatcher
// ============================================================================

LspServer :: struct {
	transport:            Transport,
	initialized:          bool,
	shutdown_requested:   bool,
	should_exit:          bool,
	exit_code:            int,
	root_path:            string,
	open_docs:            map[string]int,
	published_diag_files: map[string]bool,
	active_arena:         ^virtual.Arena,
	active_snap:          ^compile.AnalysisSnapshot,
}

init_server_with_transport :: proc(transport: Transport) -> LspServer {
	return LspServer{
		transport            = transport,
		open_docs            = make(map[string]int),
		published_diag_files = make(map[string]bool),
	}
}

destroy_server :: proc(s: ^LspServer) {
	if s.active_arena != nil {
		virtual.arena_free_all(s.active_arena)
		virtual.arena_destroy(s.active_arena)
		free(s.active_arena)
		s.active_arena = nil
		s.active_snap = nil
	}
	for k in s.open_docs {
		delete(k)
	}
	delete(s.open_docs)

	for k in s.published_diag_files {
		delete(k)
	}
	delete(s.published_diag_files)

	if s.root_path != "" {
		delete(s.root_path)
		s.root_path = ""
	}
	tok.clear_source_overlay()
	destroy_transport(&s.transport)
}

// Entrypoint invoked by `./stock lsp [--stdio]`.
run_stdio_cli :: proc(args: []string) -> int {
	for arg in args {
		if arg == "--stdio" {
			continue
		}
		if arg == "-h" || arg == "--help" {
			fmt.eprintln("Usage: stock lsp [--stdio]")
			return 0
		}
		fmt.eprintfln("Unknown 'stock lsp' option: %s (expected '--stdio')", arg)
		return 1
	}

	server := init_server_with_transport(make_stdio_transport())
	defer destroy_server(&server)
	run_server_loop(&server)
	return server.exit_code
}

run_server_loop :: proc(s: ^LspServer) {
	req_arena := utils.make_arena()
	defer {
		virtual.arena_free_all(req_arena)
		virtual.arena_destroy(req_arena)
		free(req_arena)
	}
	req_alloc := virtual.arena_allocator(req_arena)

	for !s.should_exit {
		virtual.arena_free_all(req_arena)
		free_all(context.temp_allocator)

		msg_val, ok := read_rpc_message(&s.transport, req_alloc)
		if !ok {
			break
		}
		handle_rpc_message(s, msg_val, req_alloc)
	}
}

handle_rpc_message :: proc(s: ^LspServer, msg_val: json.Value, alloc: mem.Allocator) {
	obj, is_obj := msg_val.(json.Object)
	if !is_obj {
		return
	}

	id := extract_rpc_id(obj)
	method, has_method := json_get_str(obj, "method")
	if !has_method {
		return
	}
	params, _ := json_get_obj(obj, "params")

	if method == "exit" {
		s.should_exit = true
		s.exit_code = 0 if s.shutdown_requested else 1
		return
	}

	if s.shutdown_requested {
		if id.kind != .None {
			send_rpc_error(&s.transport, id, -32600, "Invalid Request: server has already shut down", alloc)
		}
		return
	}

	switch method {
	case "initialize":
		handle_initialize(s, id, params, alloc)
	case "initialized", "$/setTrace", "$/cancelRequest":
		// Notifications requiring no response
	case "shutdown":
		s.shutdown_requested = true
		send_rpc_result(&s.transport, id, "null", alloc)

	case "textDocument/didOpen":
		handle_did_open(s, params, alloc)
	case "textDocument/didChange":
		handle_did_change(s, params, alloc)
	case "textDocument/didSave":
		handle_did_save(s, params, alloc)
	case "textDocument/didClose":
		handle_did_close(s, params, alloc)

	case "textDocument/documentSymbol":
		handle_document_symbol(s, id, params, alloc)
	case "textDocument/hover":
		handle_hover(s, id, params, alloc)
	case "textDocument/definition":
		handle_definition(s, id, params, alloc)
	case "textDocument/completion":
		handle_completion(s, id, params, alloc)
	case "textDocument/signatureHelp":
		handle_signature_help(s, id, params, alloc)

	case:
		// Per JSON-RPC 2.0 & LSP 3.17: respond with MethodNotFound for requests, ignore unknown notifications
		if id.kind != .None {
			send_rpc_error(&s.transport, id, -32601, fmt.tprintf("Method not found: %s", method), alloc)
		}
	}
}

// ============================================================================
// Lifecycle & Document Sync Handlers
// ============================================================================

handle_initialize :: proc(s: ^LspServer, id: RpcId, params: json.Object, alloc: mem.Allocator) {
	s.initialized = true

	root := ""
	if ruri, ok := json_get_str(params, "rootUri"); ok && ruri != "" {
		root = file_uri_to_path(ruri, alloc)
	} else if rpath, ok2 := json_get_str(params, "rootPath"); ok2 && rpath != "" {
		root = tok.normalize_overlay_path(rpath, alloc)
	} else if folders, ok3 := json_get_arr(params, "workspaceFolders"); ok3 && len(folders) > 0 {
		if f0, is_o := folders[0].(json.Object); is_o {
			if furi, ok_u := json_get_str(f0, "uri"); ok_u && furi != "" {
				root = file_uri_to_path(furi, alloc)
			}
		}
	}

	if root != "" {
		if s.root_path != "" do delete(s.root_path)
		s.root_path = strings.clone(root)
		tok.set_workspace_root_override(root)
	}

	res := strings.builder_make(alloc)
	strings.write_string(&res, "{\"capabilities\":{")
	strings.write_string(&res, "\"positionEncoding\":\"utf-16\",")
	strings.write_string(&res, "\"textDocumentSync\":{\"openClose\":true,\"change\":1,\"save\":{\"includeText\":true}},")
	strings.write_string(&res, "\"hoverProvider\":true,")
	strings.write_string(&res, "\"definitionProvider\":true,")
	strings.write_string(&res, "\"documentSymbolProvider\":true,")
	strings.write_string(&res, "\"completionProvider\":{\"triggerCharacters\":[\".\",\"/\",\"\\\"\"]},")
	strings.write_string(&res, "\"signatureHelpProvider\":{\"triggerCharacters\":[\"(\",\",\"]}")
	strings.write_string(&res, "},\"serverInfo\":{\"name\":\"stock-lsp\",\"version\":\"0.1.0\"}}")
	send_rpc_result(&s.transport, id, strings.to_string(res), alloc)
}

set_open_doc_version :: proc(s: ^LspServer, canon_path: string, version: int) {
	if canon_path in s.open_docs {
		s.open_docs[canon_path] = version
	} else {
		s.open_docs[strings.clone(canon_path)] = version
	}
}

remove_open_doc :: proc(s: ^LspServer, canon_path: string) {
	for k in s.open_docs {
		if k == canon_path {
			delete_key(&s.open_docs, canon_path)
			delete(k)
			return
		}
	}
}

mark_diag_file_published :: proc(s: ^LspServer, canon_path: string) {
	if !(canon_path in s.published_diag_files) {
		s.published_diag_files[strings.clone(canon_path)] = true
	}
}

unmark_diag_file_published :: proc(s: ^LspServer, canon_path: string) {
	for k in s.published_diag_files {
		if k == canon_path {
			delete_key(&s.published_diag_files, canon_path)
			delete(k)
			return
		}
	}
}

handle_did_open :: proc(s: ^LspServer, params: json.Object, alloc: mem.Allocator) {
	td, ok := json_get_obj(params, "textDocument")
	if !ok do return
	uri, ok_u := json_get_str(td, "uri")
	if !ok_u do return
	text, _ := json_get_str(td, "text")
	version, _ := json_get_int(td, "version")

	path := file_uri_to_path(uri, alloc)
	set_open_doc_version(s, path, version)
	tok.set_source_overlay(path, text)
	analyze_and_publish_diagnostics(s, path, alloc)
}

handle_did_change :: proc(s: ^LspServer, params: json.Object, alloc: mem.Allocator) {
	td, ok := json_get_obj(params, "textDocument")
	if !ok do return
	uri, ok_u := json_get_str(td, "uri")
	if !ok_u do return
	version, _ := json_get_int(td, "version")

	changes, ok_c := json_get_arr(params, "contentChanges")
	if !ok_c || len(changes) == 0 do return

	// With TextDocumentSyncKind.Full (1), the final entry contains the full updated document text.
	last_obj, is_o := changes[len(changes) - 1].(json.Object)
	if !is_o do return
	text, ok_t := json_get_str(last_obj, "text")
	if !ok_t do return

	path := file_uri_to_path(uri, alloc)
	set_open_doc_version(s, path, version)
	tok.set_source_overlay(path, text)
	analyze_and_publish_diagnostics(s, path, alloc)
}

handle_did_save :: proc(s: ^LspServer, params: json.Object, alloc: mem.Allocator) {
	td, ok := json_get_obj(params, "textDocument")
	if !ok do return
	uri, ok_u := json_get_str(td, "uri")
	if !ok_u do return
	path := file_uri_to_path(uri, alloc)

	if text, has_text := json_get_str(params, "text"); has_text {
		tok.set_source_overlay(path, text)
	}
	analyze_and_publish_diagnostics(s, path, alloc)
}

handle_did_close :: proc(s: ^LspServer, params: json.Object, alloc: mem.Allocator) {
	td, ok := json_get_obj(params, "textDocument")
	if !ok do return
	uri, ok_u := json_get_str(td, "uri")
	if !ok_u do return
	path := file_uri_to_path(uri, alloc)

	remove_open_doc(s, path)
	tok.remove_source_overlay(path)

	if !os.exists(path) {
		publish_file_diagnostics(s, path, nil, alloc)
		unmark_diag_file_published(s, path)
	} else {
		analyze_and_publish_diagnostics(s, path, alloc)
	}
}

// ============================================================================
// Snapshot Refresh & `textDocument/publishDiagnostics`
// ============================================================================

refresh_snapshot :: proc(s: ^LspServer, entry_path: string) -> ^compile.AnalysisSnapshot {
	new_arena := utils.make_arena()
	new_alloc := virtual.arena_allocator(new_arena)
	new_snap := compile.analyze_entry_for_lsp(entry_path, new_alloc)

	if s.active_arena != nil {
		virtual.arena_free_all(s.active_arena)
		virtual.arena_destroy(s.active_arena)
		free(s.active_arena)
	}
	s.active_arena = new_arena
	s.active_snap = new_snap
	return new_snap
}

ensure_file_in_snapshot :: proc(s: ^LspServer, filepath: string) -> (^compile.AnalysisSnapshot, ^compile.IndexedFile) {
	if s.active_snap != nil {
		if ifile, ok := s.active_snap.files[filepath]; ok {
			return s.active_snap, ifile
		}
	}
	if !tok.source_file_exists(filepath) {
		return s.active_snap, nil
	}
	snap := refresh_snapshot(s, filepath)
	if snap != nil {
		if ifile, ok := snap.files[filepath]; ok {
			return snap, ifile
		}
	}
	return snap, nil
}

analyze_and_publish_diagnostics :: proc(s: ^LspServer, entry_path: string, alloc: mem.Allocator) {
	snap := refresh_snapshot(s, entry_path)
	if snap == nil do return

	published_now := make(map[string]bool, allocator = alloc)
	for fp, diags in snap.diagnostics {
		publish_file_diagnostics(s, fp, diags[:], alloc)
		published_now[fp] = true
		if len(diags) > 0 {
			mark_diag_file_published(s, fp)
		} else {
			unmark_diag_file_published(s, fp)
		}
	}

	// Clear stale diagnostics on any previously-reported files not in the current snapshot's map
	stale := make([dynamic]string, 0, alloc)
	for prev_fp in s.published_diag_files {
		if !published_now[prev_fp] {
			append(&stale, strings.clone(prev_fp, alloc))
		}
	}
	for stale_fp in stale {
		publish_file_diagnostics(s, stale_fp, nil, alloc)
		unmark_diag_file_published(s, stale_fp)
	}
}

write_lsp_pos_json :: proc(b: ^strings.Builder, pos: compile.LspPos) {
	strings.write_string(b, "{\"line\":")
	strings.write_int(b, max(pos.line, 0))
	strings.write_string(b, ",\"character\":")
	strings.write_int(b, max(pos.character, 0))
	strings.write_byte(b, '}')
}

write_lsp_range_json :: proc(b: ^strings.Builder, rng: compile.LspRange) {
	strings.write_string(b, "{\"start\":")
	write_lsp_pos_json(b, rng.start)
	strings.write_string(b, ",\"end\":")
	write_lsp_pos_json(b, rng.end)
	strings.write_byte(b, '}')
}

publish_file_diagnostics :: proc(
	s: ^LspServer,
	filepath: string,
	diags: []compile.ResolvedDiagnostic,
	alloc: mem.Allocator,
) {
	uri := path_to_file_uri(filepath, alloc)
	b := strings.builder_make(alloc)
	strings.write_string(&b, "{\"uri\":")
	write_json_escaped_string(&b, uri)
	strings.write_string(&b, ",\"diagnostics\":[")
	for d, idx in diags {
		if idx > 0 do strings.write_byte(&b, ',')
		strings.write_string(&b, "{\"range\":")
		write_lsp_range_json(&b, d.range)
		strings.write_string(&b, ",\"severity\":")
		strings.write_int(&b, int(d.severity))
		strings.write_string(&b, ",\"source\":\"stock\",\"message\":")
		write_json_escaped_string(&b, d.message)
		strings.write_byte(&b, '}')
	}
	strings.write_string(&b, "]}")
	send_rpc_notification(&s.transport, "textDocument/publishDiagnostics", strings.to_string(b), alloc)
}
