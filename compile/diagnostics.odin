package compile

import "core:fmt"
import "core:os"
import "core:strings"

import "../ast"
import tok "../tokens"

// ============================================================================
// Located Compiler Diagnostics & Fuzzy Symbol Suggestions
// ============================================================================
//
// `current_src_pos` tracks the innermost AST node currently being compiled or
// type-checked (see `enter_node`). Error sites report via `compile_error` /
// `compile_error_with_note`, which in CLI mode prints `file:line:col: msg`
// with a multi-character caret excerpt + optional `= help:` note and exits,
// and in LSP capture mode records structured diagnostics without exiting.

@(thread_local) current_src_pos: ast.SrcPos
@(thread_local) current_src_file: string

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
	compile_error_with_note(filepath, "", format, ..args)
}

compile_error_with_note :: proc(filepath: string, note: string, format: string, args: ..any) {
	msg := fmt.tprintf(format, ..args)
	if tok.is_diagnostic_capture_mode() {
		line := current_src_pos.line if current_src_pos.line > 0 else 1
		col := current_src_pos.col if current_src_pos.col > 0 else 1
		boff := current_src_pos.byte_offset if current_src_pos.line > 0 else -1
		blen := current_src_pos.byte_len if current_src_pos.line > 0 else 0
		full_msg := fmt.tprintf("%s (%s)", msg, note) if len(note) > 0 else msg
		tok.record_diagnostic(filepath, line, col, full_msg, boff, blen, .Error)
		return
	}
	if tok.is_lsp_non_fatal_mode() {
		return
	}
	fmt.eprintfln("%s: %s", src_loc(filepath), msg)
	if current_src_pos.line > 0 {
		tok.print_source_excerpt(
			filepath,
			current_src_pos.line,
			current_src_pos.col,
			current_src_pos.byte_offset,
			current_src_pos.byte_len,
			note,
		)
	} else if len(note) > 0 {
		fmt.eprintfln("   = %s", note)
	}
	os.exit(1)
}

loader_error :: proc(filepath: string, line: int, col: int, format: string, args: ..any) {
	loader_error_span(filepath, line, col, -1, 0, "", format, ..args)
}

loader_error_span :: proc(
	filepath: string,
	line: int,
	col: int,
	byte_offset: int,
	byte_len: int,
	note: string,
	format: string,
	args: ..any,
) {
	msg := fmt.tprintf(format, ..args)
	if tok.is_diagnostic_capture_mode() {
		full_msg := fmt.tprintf("%s (%s)", msg, note) if len(note) > 0 else msg
		tok.record_diagnostic(filepath, max(line, 1), max(col, 1), full_msg, byte_offset, byte_len, .Error)
		return
	}
	if tok.is_lsp_non_fatal_mode() {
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
		if line > 0 {
			tok.print_source_excerpt(filepath, line, col, byte_offset, byte_len, note)
		} else if len(note) > 0 {
			fmt.eprintfln("   = %s", note)
		}
	} else {
		fmt.eprintfln("%s", msg)
		if len(note) > 0 {
			fmt.eprintfln("   = %s", note)
		}
	}
	os.exit(1)
}

// Computes optimal string alignment (Damerau-Levenshtein) distance with adjacent transpositions.
damerau_levenshtein :: proc(a: string, b: string) -> int {
	la := len(a)
	lb := len(b)
	if la == 0 do return lb
	if lb == 0 do return la
	if la > 64 || lb > 64 {
		return abs(la - lb) + 64
	}

	prev2: [65]int
	prev1: [65]int
	curr:  [65]int
	for j in 0 ..= lb {
		prev1[j] = j
	}
	for i in 1 ..= la {
		curr[0] = i
		ca := a[i - 1]
		for j in 1 ..= lb {
			cb := b[j - 1]
			cost := 0 if ca == cb else 1
			d := min(min(prev1[j] + 1, curr[j - 1] + 1), prev1[j - 1] + cost)
			if i > 1 && j > 1 && ca == b[j - 2] && a[i - 2] == cb {
				d = min(d, prev2[j - 2] + 1)
			}
			curr[j] = d
		}
		prev2 = prev1
		prev1 = curr
	}
	return prev1[lb]
}

ascii_lower_byte :: #force_inline proc(c: u8) -> u8 {
	return c + 32 if (c >= 'A' && c <= 'Z') else c
}

equals_ignore_ascii_case :: proc(a: string, b: string) -> bool {
	if len(a) != len(b) do return false
	for i in 0 ..< len(a) {
		if ascii_lower_byte(a[i]) != ascii_lower_byte(b[i]) do return false
	}
	return true
}

best_fuzzy_suggestion :: proc(target: string, candidates: []string) -> (string, bool) {
	if len(target) <= 2 || target[0] == '$' || strings.has_prefix(target, "__") {
		return "", false
	}
	max_dist := 1 if len(target) <= 4 else (2 if len(target) <= 8 else 3)
	best := ""
	best_dist := max_dist + 1
	best_len_diff := 999

	for cand in candidates {
		if len(cand) == 0 || cand == target || cand[0] == '$' || strings.has_prefix(cand, "__") {
			continue
		}
		if equals_ignore_ascii_case(target, cand) {
			return cand, true
		}
		if abs(len(target) - len(cand)) > max_dist {
			continue
		}
		d := damerau_levenshtein(target, cand)
		if d > max_dist {
			continue
		}
		ld := abs(len(target) - len(cand))
		if d < best_dist || (d == best_dist && (ld < best_len_diff || (ld == best_len_diff && cand < best))) {
			best = cand
			best_dist = d
			best_len_diff = ld
		}
	}
	return best, best != ""
}
