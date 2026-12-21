package lsp

import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:mem/virtual"
import "core:os"
import "core:strings"

import tok "../tokens"
import "../utils"

// ============================================================================
// StOck Language Server Loop, Request Dispatcher & Lifecycle Handlers
// ============================================================================

// Entrypoint invoked by `./stock lsp [--stdio]`.
run_stdio_cli :: proc() -> int {
	server := init_server_with_transport(make_stdio_transport())
	defer destroy_server(&server)
	run_server_loop(&server)
	return server.exit_code
}

run_server_loop :: proc(s: ^LspServer) {
	prev_lsp_mode := tok.is_lsp_non_fatal_mode()
	tok.set_lsp_non_fatal_mode(true)
	defer tok.set_lsp_non_fatal_mode(prev_lsp_mode)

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
	case "textDocument/references":
		handle_references(s, id, params, alloc)
	case "textDocument/prepareRename":
		handle_prepare_rename(s, id, params, alloc)
	case "textDocument/rename":
		handle_rename(s, id, params, alloc)
	case "textDocument/formatting":
		handle_formatting(s, id, params, alloc)
	case "workspace/symbol":
		handle_workspace_symbol(s, id, params, alloc)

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
	strings.write_string(&res, "\"referencesProvider\":true,")
	strings.write_string(&res, "\"renameProvider\":{\"prepareProvider\":true},")
	strings.write_string(&res, "\"documentSymbolProvider\":true,")
	strings.write_string(&res, "\"workspaceSymbolProvider\":true,")
	strings.write_string(&res, "\"documentFormattingProvider\":true,")
	strings.write_string(&res, "\"completionProvider\":{\"triggerCharacters\":[\".\",\"/\",\"\\\"\"]},")
	strings.write_string(&res, "\"signatureHelpProvider\":{\"triggerCharacters\":[\"(\",\",\"]}")
	strings.write_string(&res, "},\"serverInfo\":{\"name\":\"stock-lsp\",\"version\":\"" + utils.STOCK_VERSION + "\"}}")
	send_rpc_result(&s.transport, id, strings.to_string(res), alloc)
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
