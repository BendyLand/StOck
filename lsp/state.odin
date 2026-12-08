package lsp

import "core:mem"
import "core:mem/virtual"
import "core:strings"

import "../compile"
import tok "../tokens"
import "../utils"

// ============================================================================
// StOck Language Server State, Snapshot Cache & Diagnostics Publisher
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
