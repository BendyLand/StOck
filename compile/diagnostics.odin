package compile

import "core:fmt"
import "core:os"

import "../ast"
import tok "../tokens"

// ============================================================================
// Located Compiler Diagnostics
// ============================================================================
//
// `current_src_pos` tracks the innermost AST node currently being compiled or
// type-checked (see `enter_node`). Error sites report via `compile_error`,
// which in CLI mode prints `file:line:col: msg` with a caret excerpt and exits,
// and in LSP capture mode records structured diagnostics without exiting.

@(thread_local) current_src_pos: ast.SrcPos

// Makes `node` the current diagnostic position (if the parser recorded one) and
// returns the previous position so callers can restore it with `defer`.
enter_node :: proc(node: rawptr) -> ast.SrcPos {
	saved := current_src_pos
	if p, ok := ast.node_pos(node); ok {
		current_src_pos = p
	}
	return saved
}

src_loc :: proc(filepath: string) -> string {
	if current_src_pos.line > 0 {
		return fmt.tprintf("%s:%d:%d", filepath, current_src_pos.line, current_src_pos.col)
	}
	return filepath
}

compile_error :: proc(filepath: string, format: string, args: ..any) {
	msg := fmt.tprintf(format, ..args)
	if tok.is_diagnostic_capture_mode() {
		line := current_src_pos.line if current_src_pos.line > 0 else 1
		col := current_src_pos.col if current_src_pos.col > 0 else 1
		boff := current_src_pos.byte_offset if current_src_pos.line > 0 else -1
		blen := current_src_pos.byte_len if current_src_pos.line > 0 else 0
		tok.record_diagnostic(filepath, line, col, msg, boff, blen, .Error)
		return
	}
	fmt.eprintfln("%s: %s", src_loc(filepath), msg)
	if current_src_pos.line > 0 {
		tok.print_source_excerpt(filepath, current_src_pos.line, current_src_pos.col)
	}
	os.exit(1)
}

loader_error :: proc(filepath: string, line: int, col: int, format: string, args: ..any) {
	msg := fmt.tprintf(format, ..args)
	if tok.is_diagnostic_capture_mode() {
		tok.record_diagnostic(filepath, max(line, 1), max(col, 1), msg, -1, 0, .Error)
		return
	}
	if filepath != "" {
		if col > 0 {
			fmt.eprintfln("%s:%d:%d: %s", filepath, line, col, msg)
		} else if line > 0 {
			fmt.eprintfln("%s:%d: %s", filepath, line, msg)
		} else {
			fmt.eprintfln("%s: %s", filepath, msg)
		}
	} else {
		fmt.eprintfln("%s", msg)
	}
	os.exit(1)
}
