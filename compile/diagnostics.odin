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
// type-checked (see `enter_node`). Error sites format their location with
// `src_loc(filepath)` and terminate through `compile_exit(filepath)`, which
// prints the offending source line with a caret.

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

compile_exit :: proc(filepath: string) -> ! {
	if current_src_pos.line > 0 {
		tok.print_source_excerpt(filepath, current_src_pos.line, current_src_pos.col)
	}
	os.exit(1)
}
