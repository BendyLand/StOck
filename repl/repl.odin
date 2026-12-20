package repl

import "core:fmt"
import "core:mem"
import "core:mem/virtual"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:time"
import "core:unicode/utf8"

import "../ast"
import "../compile"
import "../format"
import "../parser"
import tok "../tokens"
import "../types"
import "../utils"
import "../vm"

// ============================================================================
// Layer-4 StOck Interactive & Scriptable REPL Engine (`stock repl`)
// (Depends on `complete_inspect.odin`, `line_editor.odin`, and `term_*.odin`)
// ============================================================================

ReplSession :: struct {
	arena:            ^virtual.Arena,
	alloc:            mem.Allocator,
	vm_sess:          vm.ReplVmSession,
	imports:          [dynamic]string,
	decls:            [dynamic]ReplDeclEntry,
	vars:             [dynamic]ReplVarEntry,
	turn_counter:     int,
	res_counter:      int,
	ext_counter:      int,
	capture_mode:     bool,
	use_color:        bool,
	in_paste_mode:    bool,
	had_turn_error:   bool,
	last_loaded_file: string,
	pending_chunk:    string,
	last_compile_dur: time.Duration,
	last_exec_dur:    time.Duration,
	editor:           ^LineEditor,
	paste_builder:    strings.Builder,
	out_builder:      strings.Builder,
}

init_session :: proc(s: ^ReplSession, capture_mode: bool = false) {
	arena := utils.make_arena()
	alloc := virtual.arena_allocator(arena)
	use_col := false if capture_mode else term_colors_enabled()
	s^ = ReplSession {
		arena         = arena,
		alloc         = alloc,
		imports       = make([dynamic]string, 0, alloc),
		decls         = make([dynamic]ReplDeclEntry, 0, alloc),
		vars          = make([dynamic]ReplVarEntry, 0, alloc),
		capture_mode  = capture_mode,
		use_color     = use_col,
		paste_builder = strings.builder_make(alloc),
	}
	if capture_mode {
		s.out_builder = strings.builder_make(alloc)
	}
	vm.init_repl_vm_session(&s.vm_sess, nil, capture_mode)
}

destroy_session :: proc(s: ^ReplSession) {
	vm.destroy_repl_vm_session(&s.vm_sess)
	if s.arena != nil {
		ast.free_node_positions()
		utils.destroy_arena(s.arena)
		s.arena = nil
	}
}

reset_session :: proc(s: ^ReplSession) {
	cap_mode := s.capture_mode
	ed_ptr := s.editor
	use_col := s.use_color
	prev_out := ""
	if cap_mode {
		prev_out = strings.clone(strings.to_string(s.out_builder))
	}
	destroy_session(s)
	init_session(s, cap_mode)
	s.editor = ed_ptr
	s.use_color = use_col
	if cap_mode && len(prev_out) > 0 {
		strings.write_string(&s.out_builder, prev_out)
		delete(prev_out)
	}
}

session_state_snapshot :: proc(s: ^ReplSession) -> ReplStateSnapshot {
	return ReplStateSnapshot{
		imports       = s.imports[:],
		decls         = s.decls[:],
		vars          = s.vars[:],
		pending_chunk = s.pending_chunk,
	}
}

repl_print :: proc(s: ^ReplSession, text: string) {
	if s.capture_mode {
		strings.write_string(&s.out_builder, text)
	} else {
		fmt.print(text)
	}
}

repl_println :: proc(s: ^ReplSession, text: string) {
	if s.capture_mode {
		strings.write_string(&s.out_builder, text)
		strings.write_byte(&s.out_builder, '\n')
	} else {
		fmt.println(text)
	}
}

repl_print_error :: proc(s: ^ReplSession, prefix: string, msg: string) {
	if s.use_color && !s.capture_mode {
		repl_println(s, fmt.aprintf("\x1b[1;31m%s:\x1b[0m %s", prefix, msg, allocator = s.alloc))
	} else {
		repl_println(s, fmt.aprintf("%s: %s", prefix, msg, allocator = s.alloc))
	}
}

repl_print_binding :: proc(s: ^ReplSession, name: string, type_str: string, val_str: string) {
	if s.use_color && !s.capture_mode {
		repl_println(s, fmt.aprintf("\x1b[1;36m%s\x1b[0m: \x1b[2m%s\x1b[0m = %s", name, type_str, val_str, allocator = s.alloc))
	} else {
		repl_println(s, fmt.aprintf("%s: %s = %s", name, type_str, val_str, allocator = s.alloc))
	}
}

repl_print_decl_summary :: proc(s: ^ReplSession, summary: string) {
	if s.use_color && !s.capture_mode {
		repl_println(s, fmt.aprintf("\x1b[32m%s\x1b[0m", summary, allocator = s.alloc))
	} else {
		repl_println(s, summary)
	}
}

// ============================================================================
// Lexical Chunk Analyzer, Smart Continuation Detection & Auto-Indentation
// ============================================================================

ReplOpenDelim :: struct {
	open_ch:          u8,
	line_idx:         int,
	line_indent_cols: int,
}

ReplLineScan :: struct {
	indent_cols:              int,
	closed_outer_indent_cols: int,
	net_opened_on_line:       int,
	has_code:                 bool,
	starts_with_at:           bool,
	has_decl_kw_after_at:     bool,
	starts_with_closer:       bool,
	has_if_kw:                bool,
	has_then_kw:              bool,
	has_do_or_yield_kw:       bool,
	first_word:               string,
	last_token:               string,
}

ReplChunkScan :: struct {
	lines:                        []ReplLineScan,
	delim_stack:                  []ReplOpenDelim,
	block_comment_depth:          int,
	in_triple_str:                bool,
	in_str:                       bool,
	uses_tabs:                    bool,
	has_top_level_unbraced_suite: bool,
}

is_block_opener_token :: proc(t: string) -> bool {
	switch t {
	case ":", "=", "=>", "+=", "-=", "*=", "/=", "%=", "&=", "|=", "^=", "<<=", ">>=", ">>>=",
	     "then", "else", "do", "yield", "match", "comptime", "defer", "for":
		return true
	}
	return false
}

is_continuation_op_token :: proc(t: string) -> bool {
	switch t {
	case ".", ",", "::", "->", "<-", "|>", "~>", "<->", "++", "**",
	     "+", "-", "*", "/", "%", "&", "|", "^", "<<", ">>", ">>>",
	     "&&", "||", "==", "!=", "<", "<=", ">", ">=",
	     "import", "using", "def", "val", "var", "class", "trait", "object", "enum", "type", "extension", "case":
		return true
	}
	return false
}

scan_multi_char_operator :: proc(buf: string, i: int) -> (string, int) {
	rem := len(buf) - i
	if rem >= 4 && buf[i : i + 4] == ">>>=" {
		return ">>>=", 4
	}
	if rem >= 3 {
		s3 := buf[i : i + 3]
		switch s3 {
		case "<<=", ">>=", ">>>", "<->":
			return s3, 3
		}
	}
	if rem >= 2 {
		s2 := buf[i : i + 2]
		switch s2 {
		case "::", "<:", "=>", "<-", "->", "|>", "~>", "++", "**",
		     "&&", "||", "==", "!=", "<=", ">=",
		     "+=", "-=", "*=", "/=", "%=", "&=", "|=", "^=", "<<", ">>":
			return s2, 2
		}
	}
	return buf[i : i + 1], 1
}

scan_repl_chunk :: proc(buf: string, alloc: mem.Allocator) -> ReplChunkScan {
	lines := make([dynamic]ReplLineScan, 0, 8, alloc)
	dstack := make([dynamic]ReplOpenDelim, 0, 8, alloc)

	make_empty_line :: proc() -> ReplLineScan {
		return ReplLineScan{closed_outer_indent_cols = -1}
	}
	append(&lines, make_empty_line())

	in_line_comment := false
	block_comment_depth := 0
	in_str := false
	in_triple_str := false
	in_char := false
	at_line_start := true
	uses_tabs := false
	seen_spaces_indent := false
	has_top_unbraced_suite := false

	finalize_line_flags :: proc(ls: ^ReplLineScan, dstack_len: int, has_top_suite: ^bool) {
		if dstack_len == 0 && ls.indent_cols == 0 && ls.has_code {
			if is_block_opener_token(ls.last_token) || (ls.starts_with_at && !ls.has_decl_kw_after_at) {
				has_top_suite^ = true
			}
		}
	}

	i := 0
	for i < len(buf) {
		cur_line_idx := len(lines) - 1
		ch := buf[i]

		if ch == '\r' {
			i += 1
			continue
		}
		if ch == '\n' {
			finalize_line_flags(&lines[cur_line_idx], len(dstack), &has_top_unbraced_suite)
			in_line_comment = false
			in_str = false
			in_char = false
			at_line_start = true
			append(&lines, make_empty_line())
			i += 1
			continue
		}

		if at_line_start {
			at_line_start = false
			if block_comment_depth == 0 && !in_triple_str {
				cols := 0
				has_tab := false
				has_sp := false
				for i < len(buf) && (buf[i] == ' ' || buf[i] == '\t') {
					if buf[i] == '\t' {
						cols += 4
						has_tab = true
					} else {
						cols += 1
						has_sp = true
					}
					i += 1
				}
				lines[cur_line_idx].indent_cols = cols
				if has_tab && !has_sp && !seen_spaces_indent {
					uses_tabs = true
				} else if has_sp && !has_tab {
					seen_spaces_indent = true
				}
				continue
			}
		}

		if in_line_comment {
			i += 1
			continue
		}
		if block_comment_depth > 0 {
			if ch == '/' && i + 1 < len(buf) && buf[i + 1] == '*' {
				block_comment_depth += 1
				i += 2
				continue
			}
			if ch == '*' && i + 1 < len(buf) && buf[i + 1] == '/' {
				block_comment_depth -= 1
				i += 2
				continue
			}
			i += 1
			continue
		}
		if in_triple_str {
			if ch == '"' && i + 2 < len(buf) && buf[i + 1] == '"' && buf[i + 2] == '"' {
				in_triple_str = false
				lines[cur_line_idx].has_code = true
				lines[cur_line_idx].last_token = "\"\"\""
				i += 3
				continue
			}
			i += 1
			continue
		}
		if in_str {
			if ch == '\\' && i + 1 < len(buf) {
				i += 2
				continue
			}
			if ch == '"' {
				in_str = false
				lines[cur_line_idx].last_token = "\"<str>\""
			}
			i += 1
			continue
		}
		if in_char {
			if ch == '\\' && i + 1 < len(buf) {
				i += 2
				continue
			}
			if ch == '\'' {
				in_char = false
				lines[cur_line_idx].last_token = "'<chr>'"
			}
			i += 1
			continue
		}

		if ch == ' ' || ch == '\t' {
			i += 1
			continue
		}
		if ch == '/' && i + 1 < len(buf) && buf[i + 1] == '/' {
			in_line_comment = true
			i += 2
			continue
		}
		if ch == '/' && i + 1 < len(buf) && buf[i + 1] == '*' {
			block_comment_depth += 1
			i += 2
			continue
		}

		ls := &lines[cur_line_idx]
		if !ls.has_code {
			if ch == '@' {
				ls.starts_with_at = true
			}
			if ch == ')' || ch == ']' || ch == '}' {
				ls.starts_with_closer = true
			}
		}
		ls.has_code = true

		// String literals (`s"..."`, `"..."`, `"""..."""`, `s"""..."""`)
		if ch == '"' || (ch == 's' && i + 1 < len(buf) && buf[i + 1] == '"') {
			if ch == 's' {
				i += 1
			}
			if i + 2 < len(buf) && buf[i + 1] == '"' && buf[i + 2] == '"' {
				in_triple_str = true
				ls.last_token = "\"\"\""
				i += 3
				continue
			}
			in_str = true
			ls.last_token = "\"<str>\""
			i += 1
			continue
		}
		if ch == '\'' {
			in_char = true
			ls.last_token = "'<chr>'"
			i += 1
			continue
		}

		// Backticked identifier
		if ch == '`' {
			j := i + 1
			for j < len(buf) && buf[j] != '`' && buf[j] != '\n' {
				j += 1
			}
			if j < len(buf) && buf[j] == '`' {
				j += 1
			}
			ls.last_token = buf[i:j]
			if len(ls.first_word) == 0 {
				ls.first_word = ls.last_token
			}
			i = j
			continue
		}

		// Identifier or keyword
		if (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') || ch == '_' {
			j := i + 1
			for j < len(buf) && ((buf[j] >= 'a' && buf[j] <= 'z') || (buf[j] >= 'A' && buf[j] <= 'Z') || (buf[j] >= '0' && buf[j] <= '9') || buf[j] == '_') {
				j += 1
			}
			word := buf[i:j]
			if len(ls.first_word) == 0 && !ls.starts_with_at {
				ls.first_word = word
			}
			switch word {
			case "def", "class", "trait", "object", "enum", "val", "var", "type", "extension":
				if ls.starts_with_at {
					ls.has_decl_kw_after_at = true
				}
			case "if":
				ls.has_if_kw = true
			case "then":
				ls.has_then_kw = true
			case "do", "yield":
				ls.has_do_or_yield_kw = true
			}
			ls.last_token = word
			i = j
			continue
		}

		// Numeric literal
		if ch >= '0' && ch <= '9' {
			j := i + 1
			for j < len(buf) && ((buf[j] >= '0' && buf[j] <= '9') || (buf[j] >= 'a' && buf[j] <= 'z') || (buf[j] >= 'A' && buf[j] <= 'Z') || buf[j] == '_' || (buf[j] == '.' && j + 1 < len(buf) && buf[j + 1] >= '0' && buf[j + 1] <= '9')) {
				j += 1
			}
			ls.last_token = buf[i:j]
			i = j
			continue
		}

		// Delimiters
		switch ch {
		case '(', '[', '{':
			append(&dstack, ReplOpenDelim{
				open_ch          = ch,
				line_idx         = cur_line_idx,
				line_indent_cols = ls.indent_cols,
			})
			ls.net_opened_on_line += 1
			ls.last_token = buf[i : i + 1]
			i += 1
			continue
		case ')', ']', '}':
			want_open := matching_open_for_close(ch)
			matched := -1
			for k := len(dstack) - 1; k >= 0; k -= 1 {
				if dstack[k].open_ch == want_open {
					matched = k
					break
				}
			}
			if matched >= 0 {
				opener := dstack[matched]
				if opener.line_idx == cur_line_idx && ls.net_opened_on_line > 0 {
					ls.net_opened_on_line -= 1
				} else if opener.line_idx < cur_line_idx {
					ls.closed_outer_indent_cols = opener.line_indent_cols
				}
				resize(&dstack, matched)
			}
			ls.last_token = buf[i : i + 1]
			i += 1
			continue
		}

		op_tok, op_len := scan_multi_char_operator(buf, i)
		ls.last_token = op_tok
		i += op_len
	}

	if len(lines) > 0 {
		finalize_line_flags(&lines[len(lines) - 1], len(dstack), &has_top_unbraced_suite)
	}

	return ReplChunkScan{
		lines                        = lines[:],
		delim_stack                  = dstack[:],
		block_comment_depth          = block_comment_depth,
		in_triple_str                = in_triple_str,
		in_str                       = in_str,
		uses_tabs                    = uses_tabs,
		has_top_level_unbraced_suite = has_top_unbraced_suite,
	}
}

// Determines whether an interactive input buffer requires continuation lines.
needs_more_input :: proc(buf: string, last_line: string, line_count: int) -> bool {
	trimmed_all := strings.trim_space(buf)
	if len(trimmed_all) == 0 || (line_count <= 1 && trimmed_all[0] == ':') {
		return false
	}

	scan := scan_repl_chunk(buf, context.temp_allocator)
	if scan.block_comment_depth > 0 || scan.in_triple_str || scan.in_str || len(scan.delim_stack) > 0 {
		return true
	}

	if line_count > 1 {
		if len(strings.trim_space(last_line)) == 0 {
			return false
		}
		last_ls := scan.lines[len(scan.lines) - 1]
		if is_block_opener_token(last_ls.last_token) || is_continuation_op_token(last_ls.last_token) ||
		   (last_ls.starts_with_at && !last_ls.has_decl_kw_after_at) {
			return true
		}
		// If multi-line mode was entered solely due to unclosed `()`, `[]`, `{}`, `"""..."""`, or `/*...*/`
		// (no top-level unbraced indentation block is open) and the closing line is back at column 0, evaluate immediately!
		if !scan.has_top_level_unbraced_suite && last_ls.indent_cols == 0 {
			return false
		}
		return true
	}

	if len(scan.lines) == 0 || !scan.lines[0].has_code {
		return false
	}
	l0 := scan.lines[0]
	if is_block_opener_token(l0.last_token) || is_continuation_op_token(l0.last_token) {
		return true
	}
	if l0.starts_with_at && !l0.has_decl_kw_after_at {
		return true
	}
	return false
}

// Computes smart auto-indentation and live auto-dedent hints for the next continuation line.
compute_continuation_read_options :: proc(buf: string, alloc: mem.Allocator = context.temp_allocator) -> LineReadOptions {
	opts := default_line_read_options(true)
	if len(strings.trim_space(buf)) == 0 {
		return opts
	}

	scan := scan_repl_chunk(buf, context.temp_allocator)
	opts.indent_unit = "\t" if scan.uses_tabs else "    "

	if scan.in_triple_str || scan.in_str {
		opts.initial_indent = ""
		return opts
	}
	if scan.block_comment_depth > 0 {
		cols := scan.lines[len(scan.lines) - 1].indent_cols if len(scan.lines) > 0 else 0
		opts.initial_indent = make_ws_indent(cols, opts.indent_unit, alloc)
		return opts
	}

	last_code_idx := -1
	for idx := len(scan.lines) - 1; idx >= 0; idx -= 1 {
		if scan.lines[idx].has_code {
			last_code_idx = idx
			break
		}
	}

	target_cols := 0
	if last_code_idx >= 0 {
		li := scan.lines[last_code_idx]
		base_cols := li.closed_outer_indent_cols if li.closed_outer_indent_cols >= 0 else li.indent_cols

		if li.net_opened_on_line > 0 {
			target_cols = base_cols + 4
		} else if is_block_opener_token(li.last_token) {
			target_cols = base_cols + 4
		} else if is_continuation_op_token(li.last_token) {
			target_cols = (base_cols + 4) if last_code_idx == 0 else base_cols
		} else if len(scan.delim_stack) == 0 && base_cols >= 4 &&
		          (li.first_word == "return" || li.first_word == "break" || li.first_word == "continue") {
			target_cols = max(0, base_cols - 4)
		} else if len(scan.delim_stack) > 0 {
			top_d := scan.delim_stack[len(scan.delim_stack) - 1]
			target_cols = max(base_cols, top_d.line_indent_cols + 4)
		} else {
			target_cols = base_cols
		}
	}

	opts.initial_indent = make_ws_indent(target_cols, opts.indent_unit, alloc)

	if len(scan.delim_stack) > 0 {
		top_d := scan.delim_stack[len(scan.delim_stack) - 1]
		switch top_d.open_ch {
		case '(': opts.paren_dedent_cols = top_d.line_indent_cols
		case '[': opts.brack_dedent_cols = top_d.line_indent_cols
		case '{': opts.brace_dedent_cols = top_d.line_indent_cols
		}
	}

	// Enable live keyword auto-dedent (`else`, `case`, `yield`) once inside a branch/case/for body
	if len(scan.delim_stack) == 0 && target_cols >= 4 && last_code_idx >= 0 {
		li := scan.lines[last_code_idx]
		has_body_line := li.indent_cols >= target_cols && !is_block_opener_token(li.last_token)
		if has_body_line {
			parent_cols := target_cols - 4
			for idx := last_code_idx - 1; idx >= 0; idx -= 1 {
				pl := scan.lines[idx]
				if !pl.has_code do continue
				if pl.indent_cols < parent_cols {
					break
				}
				if pl.indent_cols == parent_cols {
					if pl.first_word == "if" || (pl.first_word == "else" && pl.has_if_kw) {
						opts.allow_else_dedent = true
					}
					if pl.first_word == "case" && pl.last_token == "=>" {
						opts.allow_case_dedent = true
					}
					if pl.first_word == "for" && !pl.has_do_or_yield_kw {
						opts.allow_yield_dedent = true
					}
					break
				}
			}
		}
	}

	return opts
}

compute_next_line_indent :: proc(buf: string, alloc: mem.Allocator = context.temp_allocator) -> string {
	return compute_continuation_read_options(buf, alloc).initial_indent
}

build_session_preamble :: proc(s: ^ReplSession, skip_var_name: string, skip_decl_key: string, alloc: mem.Allocator) -> string {
	return build_preamble_text(s.imports[:], s.decls[:], s.vars[:], skip_var_name, skip_decl_key, alloc)
}

upsert_repl_decl :: proc(s: ^ReplSession, key: string, code: string) {
	norm := code
	if fsrc, _, fok := format.format_source(code, "<repl_decl>", s.alloc); fok {
		norm = strings.trim_right(fsrc, "\n")
	}
	cloned_key := strings.clone(key, s.alloc)
	cloned_code := strings.clone(norm, s.alloc)
	for &d in s.decls {
		if d.key == key {
			d.code = cloned_code
			return
		}
	}
	append(&s.decls, ReplDeclEntry{key = cloned_key, code = cloned_code})
}

upsert_repl_var :: proc(s: ^ReplSession, name: string, type_str: string, is_var: bool, def_code: string = "") {
	safe_type := type_str if len(type_str) > 0 && type_str != "<unknown>" else "Any"
	cloned_name := strings.clone(name, s.alloc)
	cloned_type := strings.clone(safe_type, s.alloc)
	cloned_code := ""
	if len(def_code) > 0 {
		norm := def_code
		if fsrc, _, fok := format.format_source(def_code, "<repl_var>", s.alloc); fok {
			norm = strings.trim_right(fsrc, "\n")
		}
		cloned_code = strings.clone(norm, s.alloc)
	}
	for &v in s.vars {
		if v.name == name {
			v.type_str = cloned_type
			v.is_var = is_var
			v.def_code = cloned_code
			return
		}
	}
	append(&s.vars, ReplVarEntry{name = cloned_name, type_str = cloned_type, is_var = is_var, def_code = cloned_code})
}

has_repl_var :: proc(s: ^ReplSession, name: string) -> bool {
	for v in s.vars {
		if v.name == name {
			return true
		}
	}
	return false
}

collect_repl_pattern_names :: proc(pat: ast.StPattern, out: ^[dynamic]string, seen: ^map[string]bool) {
	switch p in pat {
	case ast.StWildcardPattern:
		if p.Name != "" && p.Name != "_" && !seen[p.Name] {
			seen[p.Name] = true
			append(out, p.Name)
		}
	case ast.StVariantPattern:
		for sp in p.SubPatterns {
			collect_repl_pattern_names(sp, out, seen)
		}
	case ast.StTuplePattern:
		for el in p.Elems {
			collect_repl_pattern_names(el, out, seen)
		}
	case ast.StConsPattern:
		if p.Head != nil do collect_repl_pattern_names(p.Head^, out, seen)
		if p.Tail != nil do collect_repl_pattern_names(p.Tail^, out, seen)
	case ast.StListPattern:
		for el in p.Elems {
			collect_repl_pattern_names(el, out, seen)
		}
	case ast.StOrPattern:
		if p.Left != nil do collect_repl_pattern_names(p.Left^, out, seen)
	case ast.StLitPattern:
	}
}

format_repl_var_preview :: proc(s: ^ReplSession, var_name: string, max_runes: int = 72) -> (string, bool) {
	gkey := fmt.aprintf("topvar$%s", var_name, allocator = s.alloc)
	gval, ok := s.vm_sess.saved_globals[gkey]
	if !ok {
		if slot, has_slot := s.vm_sess.state.symbols[gkey]; has_slot && slot >= 0 && slot < len(s.vm_sess.state.memory) {
			gval = s.vm_sess.state.memory[slot]
			ok = true
		}
	}
	if !ok {
		return "", false
	}
	raw := vm.format_repl_display_value(&s.vm_sess.state, gval, s.alloc)
	if strings.contains_any(raw, "\r\n") {
		raw, _ = strings.replace_all(raw, "\r\n", "\\n", s.alloc)
		raw, _ = strings.replace_all(raw, "\n", "\\n", s.alloc)
	}
	if utf8.rune_count_in_string(raw) <= max_runes {
		return raw, true
	}
	rcount := 0
	cut := 0
	for cut < len(raw) && rcount < max_runes {
		_, w := utf8.decode_rune_in_string(raw[cut:])
		cut += max(w, 1)
		rcount += 1
	}
	return fmt.aprintf("%s...", raw[:cut], allocator = s.alloc), true
}

contains_ci_substr :: proc(haystack: string, needle: string) -> bool {
	if len(needle) == 0 {
		return true
	}
	if len(haystack) < len(needle) {
		return false
	}
	hl := strings.to_lower(haystack, context.temp_allocator)
	nl := strings.to_lower(needle, context.temp_allocator)
	return strings.contains(hl, nl)
}

report_repl_diags :: proc(s: ^ReplSession, diags: []tok.CapturedDiagnostic) {
	for d in diags {
		if d.severity == .Error {
			repl_print_error(s, "Error", d.message)
		}
	}
}

extract_field_init_slice :: proc(chunk: string, span: ast.ByteSpan) -> (string, bool) {
	start := max(span.start, 0)
	end := min(span.end, len(chunk))
	if end <= start {
		start = 0
		end = len(chunk)
	}
	sub := chunk[start:end]
	paren_d, brack_d, brace_d := 0, 0, 0
	in_q := false
	for i := 0; i < len(sub); i += 1 {
		c := sub[i]
		if in_q {
			if c == '\\' && i + 1 < len(sub) {
				i += 1
				continue
			}
			if c == '"' do in_q = false
			continue
		}
		if c == '"' {
			in_q = true
			continue
		}
		switch c {
		case '(': paren_d += 1
		case ')': if paren_d > 0 do paren_d -= 1
		case '[': brack_d += 1
		case ']': if brack_d > 0 do brack_d -= 1
		case '{': brace_d += 1
		case '}': if brace_d > 0 do brace_d -= 1
		case '=':
			if paren_d == 0 && brack_d == 0 && brace_d == 0 {
				prev := sub[i - 1] if i > 0 else ' '
				next := sub[i + 1] if i + 1 < len(sub) else ' '
				if prev != '=' && prev != '!' && prev != '<' && prev != '>' && next != '=' && next != '>' {
					return strings.trim_space(sub[i + 1:]), true
				}
			}
		}
	}
	return "", false
}

decl_key_and_summary :: proc(s: ^ReplSession, decl: ast.StTopDecl) -> (key: string, summary: string, is_object: bool) {
	#partial switch d in decl {
	case ast.StMethodDecl:
		return fmt.aprintf("def:%s", d.Name, allocator = s.alloc), fmt.aprintf("defined function %s", d.Name, allocator = s.alloc), false
	case ast.StClassDecl:
		kind_lbl := "case class" if d.IsCase else "class"
		return fmt.aprintf("type:%s", d.Name, allocator = s.alloc), fmt.aprintf("defined %s %s", kind_lbl, d.Name, allocator = s.alloc), false
	case ast.StTraitDecl:
		return fmt.aprintf("type:%s", d.Name, allocator = s.alloc), fmt.aprintf("defined trait %s", d.Name, allocator = s.alloc), false
	case ast.StEnumDecl:
		return fmt.aprintf("type:%s", d.Name, allocator = s.alloc), fmt.aprintf("defined enum %s", d.Name, allocator = s.alloc), false
	case ast.StObjectDecl:
		return fmt.aprintf("obj:%s", d.Name, allocator = s.alloc), fmt.aprintf("defined object %s", d.Name, allocator = s.alloc), true
	case ast.StTypeAliasDecl:
		return fmt.aprintf("type:%s", d.Name, allocator = s.alloc), fmt.aprintf("defined type alias %s", d.Name, allocator = s.alloc), false
	case ast.StExtensionDecl:
		idx := s.ext_counter
		s.ext_counter += 1
		return fmt.aprintf("ext:%d", idx, allocator = s.alloc), "defined extension", false
	}
	return "", "", false
}

top_decl_span :: proc(decl: ast.StTopDecl) -> (ast.ByteSpan, bool) {
	switch d in decl {
	case ast.StMethodDecl:    return d.Span, true
	case ast.StClassDecl:     return d.Span, true
	case ast.StTraitDecl:     return d.Span, true
	case ast.StEnumDecl:      return d.Span, true
	case ast.StObjectDecl:    return d.Span, true
	case ast.StTypeAliasDecl: return d.Span, true
	case ast.StExtensionDecl: return d.Span, true
	case ast.StFieldDecl:     return d.Span, true
	case ast.StTopExpr:
		if d.Expr != nil {
			return ast.node_full_span(d.Expr)
		}
	}
	return {}, false
}

// ============================================================================
// `:load <file.st>` File Loader into Active REPL Session
// ============================================================================

load_file_into_repl :: proc(s: ^ReplSession, raw_arg: string) {
	path := strings.trim_space(raw_arg)
	if len(path) >= 2 && ((path[0] == '"' && path[len(path) - 1] == '"') || (path[0] == '\'' && path[len(path) - 1] == '\'')) {
		path = path[1 : len(path) - 1]
	}
	if len(path) == 0 {
		repl_println(s, "Usage: :load <path/to/file.st>")
		return
	}

	raw_bytes, err := os.read_entire_file(path, s.alloc)
	if err != nil {
		repl_print_error(s, "Error", fmt.aprintf("could not read '%s'", path, allocator = s.alloc))
		return
	}
	src := string(raw_bytes)

	// Strip optional `#!` shebang and `package <name>` header line so declarations merge into the REPL root scope
	lines := strings.split_lines(src, s.alloc)
	clean_b := strings.builder_make(s.alloc)
	for l, idx in lines {
		tl := strings.trim_space(l)
		if idx == 0 && strings.has_prefix(tl, "#!") {
			strings.write_byte(&clean_b, '\n')
			continue
		}
		if strings.has_prefix(tl, "package ") {
			strings.write_byte(&clean_b, '\n')
			continue
		}
		if idx > 0 {
			strings.write_byte(&clean_b, '\n')
		}
		strings.write_string(&clean_b, l)
	}
	clean_src := strings.to_string(clean_b)

	tok.begin_diagnostic_capture(s.alloc)
	prog := parser.parse_source(clean_src, path, s.alloc)
	pdiags := tok.get_captured_diagnostics()
	has_perr := false
	for pd in pdiags {
		if pd.severity == .Error {
			has_perr = true
			break
		}
	}
	var_saved: []tok.CapturedDiagnostic
	if has_perr {
		var_saved = make([]tok.CapturedDiagnostic, len(pdiags), s.alloc)
		copy(var_saved, pdiags)
	}
	tok.end_diagnostic_capture()

	if has_perr {
		report_repl_diags(s, var_saved)
		return
	}

	// 1. Register top-level `import` lines
	for l in strings.split_lines(clean_src, s.alloc) {
		tl := strings.trim_space(l)
		if strings.has_prefix(tl, "import ") || strings.has_prefix(tl, "using import ") {
			_ = eval_chunk(s, tl)
		}
	}

	// 2. Evaluate declarations & top-level statements in order, grouping consecutive type/def declarations
	// together so companion classes/objects and mutually recursive functions compile as a unit.
	decl_batch := strings.builder_make(s.alloc)
	flush_decl_batch :: proc(s: ^ReplSession, b: ^strings.Builder) {
		if strings.builder_len(b^) == 0 {
			return
		}
		txt := strings.to_string(b^)
		strings.builder_reset(b)
		_ = eval_chunk(s, txt)
	}

	for decl in prog.Decls {
		span, ok_sp := top_decl_span(decl)
		if !ok_sp || span.end <= span.start {
			continue
		}
		s0 := clamp(span.start, 0, len(clean_src))
		// Expand `s0` backward to line start so indentation/annotations on the first line stay intact
		for s0 > 0 && clean_src[s0 - 1] != '\n' {
			s0 -= 1
		}
		e0 := clamp(span.end, s0, len(clean_src))
		slice_src := strings.trim_right(clean_src[s0:e0], " \t\r\n")
		if len(strings.trim_space(slice_src)) == 0 {
			continue
		}

		dk, _, _ := decl_key_and_summary(s, decl)
		if dk != "" {
			if strings.builder_len(decl_batch) > 0 {
				strings.write_string(&decl_batch, "\n\n")
			}
			strings.write_string(&decl_batch, slice_src)
		} else {
			flush_decl_batch(s, &decl_batch)
			_ = eval_chunk(s, slice_src)
		}
	}
	flush_decl_batch(s, &decl_batch)
	s.last_loaded_file = strings.clone(path, s.alloc)
	repl_print_decl_summary(s, fmt.aprintf("loaded %s", path, allocator = s.alloc))
}

is_valid_repl_expr_syntax :: proc(expr_src: string, alloc: mem.Allocator) -> bool {
	if len(strings.trim_space(expr_src)) == 0 || strings.has_prefix(expr_src, "<") {
		return false
	}
	probe := fmt.aprintf("val __save_probe = %s\n", expr_src, allocator = alloc)
	tok.begin_diagnostic_capture(alloc)
	_ = parser.parse_source(probe, "<save_probe>", alloc)
	diags := tok.get_captured_diagnostics()
	has_err := false
	for d in diags {
		if d.severity == .Error {
			has_err = true
			break
		}
	}
	tok.end_diagnostic_capture()
	return !has_err
}

save_session_to_file :: proc(s: ^ReplSession, raw_arg: string) {
	path := strings.trim_space(raw_arg)
	if len(path) >= 2 && ((path[0] == '"' && path[len(path) - 1] == '"') || (path[0] == '\'' && path[len(path) - 1] == '\'')) {
		path = path[1 : len(path) - 1]
	}
	if len(path) == 0 {
		repl_println(s, "Usage: :save <path/to/file.st>")
		return
	}

	b := strings.builder_make(s.alloc)
	for imp in s.imports {
		strings.write_string(&b, imp)
		strings.write_byte(&b, '\n')
	}
	if len(s.imports) > 0 && (len(s.decls) > 0 || len(s.vars) > 0) {
		strings.write_byte(&b, '\n')
	}
	for d, idx in s.decls {
		if idx > 0 {
			strings.write_string(&b, "\n\n")
		}
		strings.write_string(&b, d.code)
	}

	seen_defs := make(map[string]bool, allocator = context.temp_allocator)
	wrote_var := false
	for v in s.vars {
		if len(v.def_code) == 0 {
			continue
		}
		line_to_write := ""
		gkey := fmt.aprintf("topvar$%s", v.name, allocator = s.alloc)
		if gval, has_g := s.vm_sess.saved_globals[gkey]; has_g {
			val_lit := vm.format_repl_display_value(&s.vm_sess.state, gval, s.alloc)
			if is_valid_repl_expr_syntax(val_lit, s.alloc) {
				kw := "var" if v.is_var else "val"
				cand_line := fmt.aprintf("%s %s: %s = %s", kw, v.name, v.type_str, val_lit, allocator = s.alloc)
				probe_saved := fmt.aprintf("%s\n\n%s\n", strings.to_string(b), cand_line, allocator = s.alloc)
				if _, _, _, cok := compile.try_compile_repl_source(probe_saved, "", false, s.alloc); cok {
					line_to_write = cand_line
				}
			}
		}
		if len(line_to_write) == 0 {
			if seen_defs[v.def_code] {
				continue
			}
			seen_defs[v.def_code] = true
			line_to_write = v.def_code
		}
		if !wrote_var && len(s.decls) > 0 {
			strings.write_string(&b, "\n\n")
		} else if wrote_var {
			strings.write_byte(&b, '\n')
		}
		strings.write_string(&b, line_to_write)
		wrote_var = true
	}
	if strings.builder_len(b) > 0 {
		strings.write_byte(&b, '\n')
	}

	content := strings.to_string(b)
	if fsrc, _, fok := format.format_source(content, path, s.alloc); fok {
		content = fsrc
	}
	if werr := os.write_entire_file_from_string(path, content); werr != nil {
		repl_print_error(s, "Error", fmt.aprintf("could not write '%s'", path, allocator = s.alloc))
		return
	}
	repl_print_decl_summary(s, fmt.aprintf("saved session to %s", path, allocator = s.alloc))
}

undef_session_symbol :: proc(s: ^ReplSession, raw_arg: string) {
	target := strings.trim_space(raw_arg)
	if len(target) == 0 {
		repl_println(s, "Usage: :undef <name | import_line>")
		return
	}
	removed := false

	for i := len(s.vars) - 1; i >= 0; i -= 1 {
		if s.vars[i].name == target {
			ordered_remove(&s.vars, i)
			gkey := fmt.tprintf("topvar$%s", target)
			delete_key(&s.vm_sess.saved_globals, gkey)
			removed = true
		}
	}
	for i := len(s.decls) - 1; i >= 0; i -= 1 {
		sym := decl_entry_symbol_name(s.decls[i].key)
		if sym == target || s.decls[i].key == target {
			ordered_remove(&s.decls, i)
			removed = true
		}
	}
	for i := len(s.imports) - 1; i >= 0; i -= 1 {
		if s.imports[i] == target {
			ordered_remove(&s.imports, i)
			removed = true
		}
	}

	if removed {
		repl_print_decl_summary(s, fmt.aprintf("undefined %s", target, allocator = s.alloc))
	} else {
		repl_print_error(s, "Error", fmt.aprintf("no active binding, declaration, or import named '%s'", target, allocator = s.alloc))
	}
}

// ============================================================================
// REPL Meta-Commands (`:help`, `:type`, `:doc`, `:disasm`, `:load`, `:history`, ...)
// ============================================================================

split_meta_cmd_arg :: proc(trimmed: string) -> (cmd: string, arg: string) {
	sp := strings.index_any(trimmed, " \t")
	if sp < 0 {
		return trimmed, ""
	}
	return trimmed[:sp], strings.trim_space(trimmed[sp + 1:])
}

handle_meta_command :: proc(s: ^ReplSession, cmd_line: string) -> (should_quit: bool) {
	trimmed := strings.trim_space(cmd_line)
	cmd, arg := split_meta_cmd_arg(trimmed)

	switch cmd {
	case ":q", ":quit", ":exit":
		return true

	case ":h", ":help", ":?":
		repl_println(s, "StOck REPL commands:")
		repl_println(s, "  :help, :h              Show this help summary")
		repl_println(s, "  :type <expr>, :t       Infer and display the static type of <expr>")
		repl_println(s, "  :doc, :docs, :d <sym>  Show docs for a language construct, import, module, type, or symbol")
		repl_println(s, "  :disasm <expr|fn>, :bc Disassemble VM bytecode for an expression or session declaration")
		repl_println(s, "  :fmt <code|name>       Format StOck code or inspect a session declaration's formatted source")
		repl_println(s, "  :time <expr>           Evaluate <expr> and display compile & execution timing")
		repl_println(s, "  :paste, :p             Enter multi-line paste mode (:end or Ctrl+D to run, Ctrl+C to cancel)")
		repl_println(s, "  :load <file.st>, :l    Evaluate a .st source file into the current REPL session")
		repl_println(s, "  :reload, :r            Reload the most recently :load'ed .st file")
		repl_println(s, "  :save <file.st>        Save active session imports, declarations, and bindings to a .st file")
		repl_println(s, "  :imports               List active session imports")
		repl_println(s, "  :vars [filter]         List bound session values (with live values) and declarations")
		repl_println(s, "  :decls [filter]        List active session function and type declarations")
		repl_println(s, "  :undef <name>, :del    Remove a variable, declaration, or import from the session")
		repl_println(s, "  :history [N], :hist    Show recent command history (default last 25 entries)")
		repl_println(s, "  :reset, :clear         Clear all definitions, imports, and VM state")
		repl_println(s, "  :quit, :q              Exit the REPL")
		repl_println(s, "Interactive shortcuts:")
		repl_println(s, "  Tab / Shift+Tab        Context-aware completion (or indent / dedent by 4 spaces)")
		repl_println(s, "  Right / End / Alt+F    Accept full (or next word of) inline history ghost suggestion")
		repl_println(s, "  Alt+Enter              Force multi-line continuation on the current line")
		repl_println(s, "  Up / Down              Navigate persistent command history (~/.stock_history)")
		repl_println(s, "  Alt+P / Alt+N          Cycle history matching current prefix (also PageUp / PageDown)")
		repl_println(s, "  Ctrl+R                 Incremental reverse history search")
		repl_println(s, "  Ctrl+A / E / W / K / L Line start/end, delete word, kill to end, clear screen")
		repl_println(s, "  Ctrl+C / Ctrl+D        Cancel current input buffer / exit on empty prompt")
		return false

	case ":reset", ":clear":
		reset_session(s)
		repl_println(s, "Session reset.")
		return false

	case ":paste", ":p":
		s.in_paste_mode = true
		strings.builder_reset(&s.paste_builder)
		if !s.capture_mode {
			repl_println(s, "// Entering paste mode (:end or Ctrl+D to finish, Ctrl+C to cancel)")
		}
		return false

	case ":imports":
		if len(s.imports) == 0 {
			repl_println(s, "(no imports)")
		} else {
			for imp in s.imports {
				repl_println(s, imp)
			}
		}
		return false

	case ":decls":
		if len(s.decls) == 0 {
			repl_println(s, "(no declarations)")
			return false
		}
		shown := 0
		for d in s.decls {
			hdr := decl_entry_header_summary(d)
			if len(arg) > 0 && !contains_ci_substr(hdr, arg) && !contains_ci_substr(d.key, arg) {
				continue
			}
			repl_println(s, hdr)
			shown += 1
		}
		if shown == 0 {
			repl_println(s, "(no matching declarations)")
		}
		return false

	case ":vars":
		if len(s.vars) == 0 && len(s.decls) == 0 {
			repl_println(s, "(empty session)")
		} else {
			shown := 0
			for d in s.decls {
				hdr := decl_entry_header_summary(d)
				if len(arg) > 0 && !contains_ci_substr(hdr, arg) && !contains_ci_substr(d.key, arg) {
					continue
				}
				repl_println(s, hdr)
				shown += 1
			}
			for v in s.vars {
				if len(arg) > 0 && !contains_ci_substr(v.name, arg) && !contains_ci_substr(v.type_str, arg) {
					continue
				}
				kw := "var" if v.is_var else "val"
				if preview, has_pv := format_repl_var_preview(s, v.name); has_pv {
					repl_println(s, fmt.aprintf("%s %s: %s = %s", kw, v.name, v.type_str, preview, allocator = s.alloc))
				} else {
					repl_println(s, fmt.aprintf("%s %s: %s", kw, v.name, v.type_str, allocator = s.alloc))
				}
				shown += 1
			}
			if shown == 0 {
				repl_println(s, "(no matching bindings)")
			}
		}
		return false

	case ":history", ":hist":
		if s.editor == nil || len(s.editor.history) == 0 {
			repl_println(s, "(no history)")
			return false
		}
		count := 25
		if len(arg) > 0 {
			if parsed, ok_p := strconv.parse_int(arg); ok_p && parsed > 0 {
				count = parsed
			}
		}
		total := len(s.editor.history)
		start := max(0, total - count)
		for i := start; i < total; i += 1 {
			repl_println(s, fmt.aprintf("%4d  %s", i + 1, s.editor.history[i], allocator = s.alloc))
		}
		return false

	case ":type", ":t":
		if len(arg) == 0 {
			repl_println(s, "Usage: :type <expression>")
			return false
		}
		preamble := build_session_preamble(s, "", "", s.alloc)
		indented := indent_code_block(arg, "\t", s.alloc)
		probe_src := fmt.aprintf("%sval __repl_type_probe = {{\n%s\n}}\n", preamble, indented, allocator = s.alloc)
		_, inferred_t, diags, ok := compile.try_compile_repl_source(probe_src, "__repl_type_probe", false, s.alloc)
		if !ok {
			report_repl_diags(s, diags)
			return false
		}
		repl_println(s, inferred_t)
		return false

	case ":doc", ":docs", ":d":
		if len(arg) == 0 {
			repl_println(s, "Usage: :doc <construct | symbol | std.<module> | \"pkg_path\" | Type.member | expression>")
			return false
		}
		out, _ := format_repl_doc_query(session_state_snapshot(s), arg, s.use_color && !s.capture_mode, s.alloc)
		repl_println(s, out)
		return false

	case ":disasm", ":bc":
		if len(arg) == 0 {
			repl_println(s, "Usage: :disasm <expression | function_or_type_name>")
			return false
		}
		out, _ := format_repl_disasm_query(session_state_snapshot(s), arg, s.use_color && !s.capture_mode, s.alloc)
		repl_println(s, out)
		return false

	case ":fmt", ":format":
		if len(arg) == 0 {
			repl_println(s, "Usage: :fmt <expression | declaration_name>")
			return false
		}
		for d in s.decls {
			if decl_entry_symbol_name(d.key) == arg || d.key == arg {
				repl_println(s, d.code)
				return false
			}
		}
		for v in s.vars {
			if v.name == arg && len(v.def_code) > 0 {
				repl_println(s, v.def_code)
				return false
			}
		}
		fsrc, ferr, fok := format.format_source(arg, "<repl_fmt>", s.alloc)
		if !fok {
			repl_print_error(s, "Error", ferr)
			return false
		}
		repl_println(s, strings.trim_right(fsrc, "\n"))
		return false

	case ":time":
		if len(arg) == 0 {
			repl_println(s, "Usage: :time <expression | statement>")
			return false
		}
		s.last_compile_dur = 0
		s.last_exec_dur = 0
		t0 := time.tick_now()
		quit := eval_chunk(s, arg)
		total_dur := time.tick_since(t0)
		if !s.had_turn_error {
			total_ms := f64(total_dur) / f64(time.Millisecond)
			comp_ms := f64(s.last_compile_dur) / f64(time.Millisecond)
			exec_ms := f64(s.last_exec_dur) / f64(time.Millisecond)
			if s.use_color && !s.capture_mode {
				repl_println(s, fmt.aprintf("\x1b[2mElapsed: %.2f ms (compile: %.2f ms, run: %.2f ms)\x1b[0m", total_ms, comp_ms, exec_ms, allocator = s.alloc))
			} else {
				repl_println(s, fmt.aprintf("Elapsed: %.2f ms (compile: %.2f ms, run: %.2f ms)", total_ms, comp_ms, exec_ms, allocator = s.alloc))
			}
		}
		return quit

	case ":load", ":l":
		load_file_into_repl(s, arg)
		return false

	case ":reload", ":r":
		if len(s.last_loaded_file) == 0 {
			repl_println(s, "No file loaded yet (use :load <path/to/file.st>)")
			return false
		}
		load_file_into_repl(s, s.last_loaded_file)
		return false

	case ":save":
		save_session_to_file(s, arg)
		return false

	case ":undef", ":del":
		undef_session_symbol(s, arg)
		return false
	}

	repl_println(s, fmt.aprintf("Unknown REPL command '%s' (type :help for available commands)", trimmed, allocator = s.alloc))
	return false
}

// Evaluates one complete single-line or multi-line input chunk inside `s`.
eval_chunk :: proc(s: ^ReplSession, raw_chunk: string) -> (should_quit: bool) {
	s.had_turn_error = false
	trimmed := strings.trim_space(raw_chunk)
	if len(trimmed) == 0 {
		return false
	}
	if trimmed[0] == ':' {
		return handle_meta_command(s, trimmed)
	}

	// Step 1: Parse the standalone chunk under diagnostic capture to inspect its structure.
	t_parse := time.tick_now()
	tok.begin_diagnostic_capture(s.alloc)
	chunk_prog := parser.parse_source(raw_chunk, "<repl>", s.alloc)
	parse_diags := tok.get_captured_diagnostics()
	has_parse_err := false
	for pd in parse_diags {
		if pd.severity == .Error {
			has_parse_err = true
			break
		}
	}
	saved_parse_diags: []tok.CapturedDiagnostic
	if has_parse_err {
		saved_parse_diags = make([]tok.CapturedDiagnostic, len(parse_diags), s.alloc)
		copy(saved_parse_diags, parse_diags)
	}
	tok.end_diagnostic_capture()
	s.last_compile_dur += time.tick_since(t_parse)

	if has_parse_err {
		s.had_turn_error = true
		report_repl_diags(s, saved_parse_diags)
		return false
	}

	// Step 2: Handle pure `import ...` chunks
	if len(chunk_prog.Imports) > 0 && len(chunk_prog.Decls) == 0 {
		lines := strings.split_lines(trimmed, s.alloc)
		added := make([dynamic]string, 0, s.alloc)
		for l in lines {
			tl := strings.trim_space(l)
			if len(tl) > 0 {
				append(&added, tl)
			}
		}
		old_len := len(s.imports)
		for imp_line in added {
			exists := false
			for prev in s.imports {
				if prev == imp_line {
					exists = true
					break
				}
			}
			if !exists {
				append(&s.imports, strings.clone(imp_line, s.alloc))
			}
		}
		probe_src := build_session_preamble(s, "", "", s.alloc)
		tc := time.tick_now()
		_, _, diags, ok := compile.try_compile_repl_source(probe_src, "", false, s.alloc)
		s.last_compile_dur += time.tick_since(tc)
		if !ok {
			resize(&s.imports, old_len)
			s.had_turn_error = true
			report_repl_diags(s, diags)
			return false
		}
		return false
	}

	// If chunk begins with imports alongside declarations, register valid imports first
	if len(chunk_prog.Imports) > 0 {
		lines := strings.split_lines(raw_chunk, s.alloc)
		rem_b := strings.builder_make(s.alloc)
		for l in lines {
			tl := strings.trim_space(l)
			if strings.has_prefix(tl, "import ") || strings.has_prefix(tl, "using import ") {
				_ = eval_chunk(s, tl)
				if s.had_turn_error {
					return false
				}
			} else {
				strings.write_string(&rem_b, l)
				strings.write_byte(&rem_b, '\n')
			}
		}
		return eval_chunk(s, strings.to_string(rem_b))
	}

	// Step 3: Single `val`/`var` binding (including pattern destructuring & type-changing rebindings!)
	if len(chunk_prog.Decls) == 1 {
		if fd, is_fd := chunk_prog.Decls[0].(ast.StFieldDecl); is_fd {
			// 3a. Pattern destructuring (`val (a, b) = (10, "hi")`, `val Some(x) = opt`, `val h :: t = xs`)
			if fd.Pattern != nil {
				pat_names := make([dynamic]string, 0, 4, s.alloc)
				seen_pat := make(map[string]bool, allocator = context.temp_allocator)
				collect_repl_pattern_names(fd.Pattern^, &pat_names, &seen_pat)
				if len(pat_names) > 0 {
					full_preamble := build_session_preamble(s, "", "", s.alloc)
					indented_chunk := indent_code_block(raw_chunk, "\t", s.alloc)
					inferred_types := make([]string, len(pat_names), s.alloc)
					for nm, idx in pat_names {
						probe_var := fmt.aprintf("__repl_pat_probe_%d", idx, allocator = s.alloc)
						probe_src := fmt.aprintf("%sval %s = {{\n%s\n\t%s\n}}\n", full_preamble, probe_var, indented_chunk, nm, allocator = s.alloc)
						tc := time.tick_now()
						_, inf_t, diags, ok := compile.try_compile_repl_source(probe_src, probe_var, false, s.alloc)
						s.last_compile_dur += time.tick_since(tc)
						if !ok {
							s.had_turn_error = true
							report_repl_diags(s, diags)
							return false
						}
						inferred_types[idx] = inf_t if len(inf_t) > 0 && inf_t != "<unknown>" else "Any"
					}

					turn_id := s.turn_counter
					s.turn_counter += 1
					turn_fn := fmt.aprintf("__repl_turn_%d", turn_id, allocator = s.alloc)
					exec_b := strings.builder_make(s.alloc)
					strings.write_string(&exec_b, full_preamble)
					tmp_vars := make([]string, len(pat_names), s.alloc)
					for _, idx in pat_names {
						tv := fmt.aprintf("__repl_pbind_%d_%d", turn_id, idx, allocator = s.alloc)
						tmp_vars[idx] = tv
						fmt.sbprintf(&exec_b, "var %s: %s = %s\n", tv, inferred_types[idx], tv)
					}
					fmt.sbprintf(&exec_b, "def %s(): Unit = {{\n%s\n", turn_fn, indented_chunk)
					for nm, idx in pat_names {
						fmt.sbprintf(&exec_b, "\t%s = %s\n", tmp_vars[idx], nm)
					}
					strings.write_string(&exec_b, "}\n")

					tc_exec := time.tick_now()
					bundle, _, ediags, eok := compile.try_compile_repl_source(strings.to_string(exec_b), "", true, s.alloc)
					s.last_compile_dur += time.tick_since(tc_exec)
					if !eok {
						s.had_turn_error = true
						report_repl_diags(s, ediags)
						return false
					}
					defer delete(bundle.methods)

					for _, idx in pat_names {
						tmp_gkey := fmt.aprintf("topvar$%s", tmp_vars[idx], allocator = s.alloc)
						vm.ensure_repl_global_slot(&s.vm_sess.state, tmp_gkey, types.data(nil, nil))
					}
					tr := time.tick_now()
					_, rerr, cap_out, rok := vm.run_repl_vm_turn(
						&s.vm_sess, bundle.bytecode[:], bundle.methods, bundle.consts, turn_fn, "", s.alloc,
					)
					s.last_exec_dur += time.tick_since(tr)
					if len(cap_out) > 0 do repl_print(s, cap_out)
					if !rok {
						s.had_turn_error = true
						repl_print_error(s, "Runtime error", rerr)
						return false
					}

					for nm, idx in pat_names {
						tmp_gkey := fmt.aprintf("topvar$%s", tmp_vars[idx], allocator = s.alloc)
						dst_gkey := fmt.aprintf("topvar$%s", nm, allocator = s.alloc)
						gval := s.vm_sess.saved_globals[tmp_gkey]
						vm.ensure_repl_global_slot(&s.vm_sess.state, dst_gkey, gval)
						s.vm_sess.saved_globals[dst_gkey] = gval
						val_str := vm.format_repl_display_value(&s.vm_sess.state, gval, s.alloc)
						upsert_repl_var(s, nm, inferred_types[idx], fd.IsVar, trimmed)
						repl_print_binding(s, nm, inferred_types[idx], val_str)
					}
					return false
				}
			}

			// 3b. Single identifier `val x = ...` / `var x: T = ...`
			if fd.Pattern == nil && fd.Name != "" && fd.Name != "_" {
				init_expr_src, has_init := extract_field_init_slice(raw_chunk, fd.Span)
				if has_init {
					already_bound := has_repl_var(s, fd.Name)
					if already_bound {
						type_annot := ""
						if fd.Type != nil && fd.NameSpan.end >= 0 && fd.NameSpan.end <= len(raw_chunk) {
							eq_rel, _ := strings.index(raw_chunk[fd.NameSpan.end:], "="), true
							if eq_rel >= 0 {
								mid := strings.trim_space(raw_chunk[fd.NameSpan.end : fd.NameSpan.end + eq_rel])
								if strings.has_prefix(mid, ":") {
									type_annot = fmt.aprintf(" %s", mid, allocator = s.alloc)
								}
							}
						}
						full_preamble := build_session_preamble(s, "", "", s.alloc)
						indented_probe := indent_code_block(init_expr_src, "\t", s.alloc)
						probe_src := fmt.aprintf("%sval __repl_rebind_probe%s = {{\n%s\n}}\n", full_preamble, type_annot, indented_probe, allocator = s.alloc)
						tc0 := time.tick_now()
						_, inf_rebind, _, rebind_ok := compile.try_compile_repl_source(probe_src, "__repl_rebind_probe", false, s.alloc)
						s.last_compile_dur += time.tick_since(tc0)
						if rebind_ok {
							safe_t := inf_rebind if len(inf_rebind) > 0 && inf_rebind != "<unknown>" else "Any"
							turn_id := s.turn_counter
							s.turn_counter += 1
							turn_fn := fmt.aprintf("__repl_turn_%d", turn_id, allocator = s.alloc)
							tmp_var := fmt.aprintf("__repl_bind_%d", turn_id, allocator = s.alloc)
							indented_init := indent_code_block(init_expr_src, "\t\t", s.alloc)
							exec_src := fmt.aprintf(
								"%svar %s: %s = %s\ndef %s(): Unit = {{\n\t%s = {{\n%s\n\t}}\n}}\n",
								full_preamble, tmp_var, safe_t, tmp_var, turn_fn, tmp_var, indented_init,
								allocator = s.alloc,
							)
							tc1 := time.tick_now()
							bundle, _, _, eok := compile.try_compile_repl_source(exec_src, "", true, s.alloc)
							s.last_compile_dur += time.tick_since(tc1)
							if eok {
								defer delete(bundle.methods)
								tmp_gkey := fmt.aprintf("topvar$%s", tmp_var, allocator = s.alloc)
								tr := time.tick_now()
								val_str, rerr, cap_out, rok := vm.run_repl_vm_turn(
									&s.vm_sess, bundle.bytecode[:], bundle.methods, bundle.consts, turn_fn, tmp_gkey, s.alloc,
								)
								s.last_exec_dur += time.tick_since(tr)
								if len(cap_out) > 0 do repl_print(s, cap_out)
								if !rok {
									s.had_turn_error = true
									repl_print_error(s, "Runtime error", rerr)
									return false
								}
								dst_gkey := fmt.aprintf("topvar$%s", fd.Name, allocator = s.alloc)
								gval := s.vm_sess.saved_globals[tmp_gkey]
								vm.ensure_repl_global_slot(&s.vm_sess.state, dst_gkey, gval)
								s.vm_sess.saved_globals[dst_gkey] = gval
								upsert_repl_var(s, fd.Name, safe_t, fd.IsVar, trimmed)
								repl_print_binding(s, fd.Name, safe_t, val_str)
								return false
							}
						}
					}

					preamble := build_session_preamble(s, fd.Name, "", s.alloc)
					probe_src := fmt.aprintf("%s%s\n", preamble, raw_chunk, allocator = s.alloc)
					tc := time.tick_now()
					_, inferred_t, diags, ok := compile.try_compile_repl_source(probe_src, fd.Name, false, s.alloc)
					s.last_compile_dur += time.tick_since(tc)
					if !ok {
						s.had_turn_error = true
						report_repl_diags(s, diags)
						return false
					}
					safe_t := inferred_t if len(inferred_t) > 0 && inferred_t != "<unknown>" else "Any"
					turn_id := s.turn_counter
					s.turn_counter += 1
					turn_fn := fmt.aprintf("__repl_turn_%d", turn_id, allocator = s.alloc)
					indented_init := indent_code_block(init_expr_src, "\t\t", s.alloc)
					exec_src := fmt.aprintf(
						"%svar %s: %s = %s\ndef %s(): Unit = {{\n\t%s = {{\n%s\n\t}}\n}}\n",
						preamble, fd.Name, safe_t, fd.Name, turn_fn, fd.Name, indented_init,
						allocator = s.alloc,
					)
					tc2 := time.tick_now()
					bundle, _, ediags, eok := compile.try_compile_repl_source(exec_src, "", true, s.alloc)
					s.last_compile_dur += time.tick_since(tc2)
					if !eok {
						safe_t = "Any"
						exec_src = fmt.aprintf(
							"%svar %s: Any = %s\ndef %s(): Unit = {{\n\t%s = {{\n%s\n\t}}\n}}\n",
							preamble, fd.Name, fd.Name, turn_fn, fd.Name, indented_init,
							allocator = s.alloc,
						)
						tc3 := time.tick_now()
						bundle, _, ediags, eok = compile.try_compile_repl_source(exec_src, "", true, s.alloc)
						s.last_compile_dur += time.tick_since(tc3)
						if !eok {
							s.had_turn_error = true
							report_repl_diags(s, ediags)
							return false
						}
					}
					defer delete(bundle.methods)
					gkey := fmt.aprintf("topvar$%s", fd.Name, allocator = s.alloc)
					tr := time.tick_now()
					val_str, rerr, cap_out, rok := vm.run_repl_vm_turn(
						&s.vm_sess, bundle.bytecode[:], bundle.methods, bundle.consts, turn_fn, gkey, s.alloc,
					)
					s.last_exec_dur += time.tick_since(tr)
					if len(cap_out) > 0 {
						repl_print(s, cap_out)
					}
					if !rok {
						s.had_turn_error = true
						repl_print_error(s, "Runtime error", rerr)
						return false
					}
					upsert_repl_var(s, fd.Name, safe_t, fd.IsVar, trimmed)
					repl_print_binding(s, fd.Name, safe_t, val_str)
					return false
				}
			}
		}

		// Step 4: Single top-level type / function / object / extension declaration
		dkey, dsum, is_obj := decl_key_and_summary(s, chunk_prog.Decls[0])
		if dkey != "" {
			norm_chunk := raw_chunk
			if fsrc, _, fok := format.format_source(raw_chunk, "<repl_decl>", s.alloc); fok {
				norm_chunk = strings.trim_right(fsrc, "\n")
			}
			preamble := build_session_preamble(s, "", dkey, s.alloc)
			full_src := fmt.aprintf("%s%s\n", preamble, norm_chunk, allocator = s.alloc)
			tc := time.tick_now()
			bundle, _, diags, ok := compile.try_compile_repl_source(full_src, "", is_obj, s.alloc)
			s.last_compile_dur += time.tick_since(tc)
			if !ok {
				s.had_turn_error = true
				report_repl_diags(s, diags)
				return false
			}
			if is_obj {
				defer delete(bundle.methods)
				tr := time.tick_now()
				_, rerr, cap_out, rok := vm.run_repl_vm_turn(
					&s.vm_sess, bundle.bytecode[:], bundle.methods, bundle.consts, "", "", s.alloc,
				)
				s.last_exec_dur += time.tick_since(tr)
				if len(cap_out) > 0 do repl_print(s, cap_out)
				if !rok {
					s.had_turn_error = true
					repl_print_error(s, "Runtime error", rerr)
					return false
				}
			}
			upsert_repl_decl(s, dkey, trimmed)
			repl_print_decl_summary(s, dsum)
			return false
		}

		// Step 5: Single expression or statement (`StTopExpr`)
		if te, is_te := chunk_prog.Decls[0].(ast.StTopExpr); is_te && te.Expr != nil {
			is_stmt_only := false
			#partial switch ex in te.Expr^ {
			case ast.StAssign, ast.StWhile, ast.StReturn:
				is_stmt_only = true
			case ast.StFor:
				if !ex.IsYield do is_stmt_only = true
			}
			preamble := build_session_preamble(s, "", "", s.alloc)
			res_name := fmt.aprintf("res%d", s.res_counter, allocator = s.alloc)
			indented_probe := indent_code_block(raw_chunk, "\t", s.alloc)
			probe_src := fmt.aprintf("%sval %s = {{\n%s\n}}\n", preamble, res_name, indented_probe, allocator = s.alloc)
			inferred_t := ""
			expr_ok := false
			if !is_stmt_only {
				tc := time.tick_now()
				_, inferred_t, _, expr_ok = compile.try_compile_repl_source(probe_src, res_name, false, s.alloc)
				s.last_compile_dur += time.tick_since(tc)
			}

			if !is_stmt_only && expr_ok && inferred_t != "" && inferred_t != "Unit" {
				safe_t := inferred_t if inferred_t != "<unknown>" else "Any"
				turn_id := s.turn_counter
				s.turn_counter += 1
				turn_fn := fmt.aprintf("__repl_turn_%d", turn_id, allocator = s.alloc)
				indented_exec := indent_code_block(raw_chunk, "\t\t", s.alloc)
				exec_src := fmt.aprintf(
					"%svar %s: %s = %s\ndef %s(): Unit = {{\n\t%s = {{\n%s\n\t}}\n}}\n",
					preamble, res_name, safe_t, res_name, turn_fn, res_name, indented_exec,
					allocator = s.alloc,
				)
				tc1 := time.tick_now()
				bundle, _, _, eok := compile.try_compile_repl_source(exec_src, "", true, s.alloc)
				s.last_compile_dur += time.tick_since(tc1)
				if !eok {
					safe_t = "Any"
					exec_src = fmt.aprintf(
						"%svar %s: Any = %s\ndef %s(): Unit = {{\n\t%s = {{\n%s\n\t}}\n}}\n",
						preamble, res_name, res_name, turn_fn, res_name, indented_exec,
						allocator = s.alloc,
					)
					tc2 := time.tick_now()
					bundle, _, _, eok = compile.try_compile_repl_source(exec_src, "", true, s.alloc)
					s.last_compile_dur += time.tick_since(tc2)
				}
				if eok {
					defer delete(bundle.methods)
					gkey := fmt.aprintf("topvar$%s", res_name, allocator = s.alloc)
					tr := time.tick_now()
					val_str, rerr, cap_out, rok := vm.run_repl_vm_turn(
						&s.vm_sess, bundle.bytecode[:], bundle.methods, bundle.consts, turn_fn, gkey, s.alloc,
					)
					s.last_exec_dur += time.tick_since(tr)
					if len(cap_out) > 0 do repl_print(s, cap_out)
					if !rok {
						s.had_turn_error = true
						repl_print_error(s, "Runtime error", rerr)
						return false
					}
					if val_str != "()" {
						s.res_counter += 1
						upsert_repl_var(s, res_name, safe_t, false, "")
						repl_print_binding(s, res_name, safe_t, val_str)
					}
					return false
				}
			}
		}
	}

	// Step 6: Multi-declaration / multi-statement chunk (e.g. from bracketed paste or `:paste`)
	if len(chunk_prog.Decls) > 1 {
		all_decls := true
		for decl in chunk_prog.Decls {
			dk, _, _ := decl_key_and_summary(s, decl)
			if dk == "" {
				all_decls = false
				break
			}
		}
		if all_decls {
			norm_all := raw_chunk
			if fsrc, _, fok := format.format_source(raw_chunk, "<repl_decls>", s.alloc); fok {
				norm_all = strings.trim_right(fsrc, "\n")
			}
			preamble := build_session_preamble(s, "", "", s.alloc)
			full_src := fmt.aprintf("%s%s\n", preamble, norm_all, allocator = s.alloc)
			tc := time.tick_now()
			bundle, _, diags, ok := compile.try_compile_repl_source(full_src, "", true, s.alloc)
			s.last_compile_dur += time.tick_since(tc)
			if !ok {
				s.had_turn_error = true
				report_repl_diags(s, diags)
				return false
			}
			defer delete(bundle.methods)
			tr := time.tick_now()
			_, rerr, cap_out, rok := vm.run_repl_vm_turn(
				&s.vm_sess, bundle.bytecode[:], bundle.methods, bundle.consts, "", "", s.alloc,
			)
			s.last_exec_dur += time.tick_since(tr)
			if len(cap_out) > 0 do repl_print(s, cap_out)
			if !rok {
				s.had_turn_error = true
				repl_print_error(s, "Runtime error", rerr)
				return false
			}
			for decl in chunk_prog.Decls {
				dk, dsum, _ := decl_key_and_summary(s, decl)
				if dk != "" {
					span, _ := top_decl_span(decl)
					s0 := clamp(span.start, 0, len(raw_chunk))
					for s0 > 0 && raw_chunk[s0 - 1] != '\n' {
						s0 -= 1
					}
					e0 := clamp(span.end, s0, len(raw_chunk))
					slice_txt := strings.trim_space(raw_chunk[s0:e0]) if e0 > s0 else trimmed
					upsert_repl_decl(s, dk, slice_txt)
					repl_print_decl_summary(s, dsum)
				}
			}
			return false
		}

		// Mixed multi-statement chunk (e.g. `val a = 1\nval b = 2\na + b` or declarations + bindings):
		// Batch consecutive type/function declarations so companion objects & mutually recursive defs compile together,
		// while evaluating top-level `val`/`var` bindings and expressions sequentially so bindings persist!
		has_any_persistent_item := false
		for decl in chunk_prog.Decls {
			if _, is_fd := decl.(ast.StFieldDecl); is_fd {
				has_any_persistent_item = true
				break
			}
			if dk, _, _ := decl_key_and_summary(s, decl); dk != "" {
				has_any_persistent_item = true
				break
			}
		}
		if has_any_persistent_item {
			decl_batch := strings.builder_make(s.alloc)
			for decl in chunk_prog.Decls {
				span, ok_sp := top_decl_span(decl)
				if !ok_sp || span.end <= span.start {
					continue
				}
				s0 := clamp(span.start, 0, len(raw_chunk))
				for s0 > 0 && raw_chunk[s0 - 1] != '\n' {
					s0 -= 1
				}
				e0 := clamp(span.end, s0, len(raw_chunk))
				// If statement is on a semicolon-separated single line, slice by exact AST span instead of full line
				slice_src := strings.trim_right(raw_chunk[s0:e0], " \t\r\n")
				if strings.index_byte(slice_src, ';') >= 0 {
					cs0 := clamp(span.start, 0, len(raw_chunk))
					slice_src = strings.trim_space(raw_chunk[cs0:e0])
				}
				if len(strings.trim_space(slice_src)) == 0 {
					continue
				}

				dk, _, _ := decl_key_and_summary(s, decl)
				if dk != "" {
					if strings.builder_len(decl_batch) > 0 {
						strings.write_string(&decl_batch, "\n\n")
					}
					strings.write_string(&decl_batch, slice_src)
				} else {
					if strings.builder_len(decl_batch) > 0 {
						btxt := strings.to_string(decl_batch)
						strings.builder_reset(&decl_batch)
						_ = eval_chunk(s, btxt)
						if s.had_turn_error do return false
					}
					_ = eval_chunk(s, slice_src)
					if s.had_turn_error do return false
				}
			}
			if strings.builder_len(decl_batch) > 0 {
				btxt := strings.to_string(decl_batch)
				strings.builder_reset(&decl_batch)
				_ = eval_chunk(s, btxt)
			}
			return false
		}
	}

	// General statement execution inside isolated `__repl_turn_N`
	preamble := build_session_preamble(s, "", "", s.alloc)
	turn_id := s.turn_counter
	s.turn_counter += 1
	turn_fn := fmt.aprintf("__repl_turn_%d", turn_id, allocator = s.alloc)
	indented_stmt := indent_code_block(raw_chunk, "\t", s.alloc)
	stmt_src := fmt.aprintf("%sdef %s(): Unit = {{\n%s\n}}\n", preamble, turn_fn, indented_stmt, allocator = s.alloc)
	tc := time.tick_now()
	bundle, _, diags, ok := compile.try_compile_repl_source(stmt_src, "", true, s.alloc)
	s.last_compile_dur += time.tick_since(tc)
	if !ok {
		s.had_turn_error = true
		report_repl_diags(s, diags)
		return false
	}
	defer delete(bundle.methods)
	tr := time.tick_now()
	_, rerr, cap_out, rok := vm.run_repl_vm_turn(
		&s.vm_sess, bundle.bytecode[:], bundle.methods, bundle.consts, turn_fn, "", s.alloc,
	)
	s.last_exec_dur += time.tick_since(tr)
	if len(cap_out) > 0 do repl_print(s, cap_out)
	if !rok {
		s.had_turn_error = true
		repl_print_error(s, "Runtime error", rerr)
	}
	return false
}

repl_editor_complete_bridge :: proc(
	user_ctx: rawptr,
	line: string,
	cursor_byte: int,
	alloc: mem.Allocator,
) -> (
	replace_start: int,
	candidates: []ReplCompletionCandidate,
) {
	if user_ctx == nil {
		return cursor_byte, nil
	}
	s := (^ReplSession)(user_ctx)
	return compute_repl_completions(session_state_snapshot(s), line, cursor_byte, alloc)
}

// Runs an interactive REPL session reading from `os.stdin` and writing to `os.stdout`.
run_interactive_repl :: proc(preload_files: []string = nil) -> int {
	sess: ReplSession
	init_session(&sess, false)
	defer destroy_session(&sess)

	hist_path := default_history_filepath(context.temp_allocator)
	ed: LineEditor
	init_line_editor(&ed, hist_path)
	defer {
		_ = editor_save_history(&ed)
		destroy_line_editor(&ed)
	}
	_ = editor_load_history(&ed)

	ed.complete_fn = repl_editor_complete_bridge
	ed.complete_ctx = &sess
	sess.editor = &ed

	if sess.use_color {
		fmt.printfln("\x1b[1;36mStOck %s\x1b[0m Interactive REPL \x1b[2m(:help for commands, Tab to complete, :quit to exit)\x1b[0m", utils.STOCK_VERSION)
	} else {
		fmt.printfln("StOck %s Interactive REPL (:help for commands, Tab to complete, :quit to exit)", utils.STOCK_VERSION)
	}

	for fp in preload_files {
		load_file_into_repl(&sess, fp)
	}

	chunk_buf := strings.builder_make()
	defer strings.builder_destroy(&chunk_buf)
	line_count := 0

	primary_prompt := "\x1b[1;36mstock>\x1b[0m " if sess.use_color else "stock> "
	cont_prompt := "\x1b[2m   ...\x1b[0m " if sess.use_color else "   ... "
	paste_prompt := "\x1b[35mpaste|\x1b[0m " if sess.use_color else "paste| "

	for {
		if sess.in_paste_mode {
			paste_opts := default_line_read_options(true)
			paste_opts.disable_auto_edit = true
			pline, pstatus := editor_read_line(&ed, paste_prompt, true, paste_opts)
			switch pstatus {
			case .Interrupt:
				sess.in_paste_mode = false
				strings.builder_reset(&sess.paste_builder)
				repl_println(&sess, "// Paste cancelled.")
				continue
			case .Eof:
				sess.in_paste_mode = false
				pasted_src := strings.to_string(sess.paste_builder)
				strings.builder_reset(&sess.paste_builder)
				if len(strings.trim_space(pasted_src)) > 0 {
					quit := eval_chunk(&sess, pasted_src)
					if quit do return 0
				}
				continue
			case .Line, .LineForceContinue, .PastedLine:
				if strings.trim_space(pline) == ":end" {
					sess.in_paste_mode = false
					pasted_src := strings.to_string(sess.paste_builder)
					strings.builder_reset(&sess.paste_builder)
					if len(strings.trim_space(pasted_src)) > 0 {
						quit := eval_chunk(&sess, pasted_src)
						if quit do return 0
					}
					continue
				}
				if strings.builder_len(sess.paste_builder) > 0 {
					strings.write_byte(&sess.paste_builder, '\n')
				}
				strings.write_string(&sess.paste_builder, pline)
				continue
			}
		}

		sess.pending_chunk = strings.to_string(chunk_buf)
		prompt := primary_prompt if line_count == 0 else cont_prompt
		read_opts := default_line_read_options(false)
		if line_count > 0 {
			read_opts = compute_continuation_read_options(sess.pending_chunk, context.temp_allocator)
		}

		line, status := editor_read_line(&ed, prompt, line_count > 0, read_opts)
		switch status {
		case .Interrupt:
			if line_count > 0 {
				strings.builder_reset(&chunk_buf)
				line_count = 0
				sess.pending_chunk = ""
			} else {
				fmt.println("(press Ctrl+D or type :quit to exit)")
			}
			continue

		case .Eof:
			if strings.builder_len(chunk_buf) > 0 {
				sess.pending_chunk = ""
				_ = eval_chunk(&sess, strings.to_string(chunk_buf))
			}
			return 0

		case .Line, .LineForceContinue, .PastedLine:
			if len(strings.trim_space(line)) > 0 {
				if editor_add_history(&ed, line) {
					_ = editor_save_history(&ed)
				}
			}
			if line_count > 0 {
				strings.write_byte(&chunk_buf, '\n')
			}
			// Keep blank-line submission clean by not appending trailing auto-indent spaces on empty final line
			effective_line := "" if (line_count > 0 && status == .Line && len(strings.trim_space(line)) == 0) else line
			strings.write_string(&chunk_buf, effective_line)
			line_count += 1

			cur_chunk := strings.to_string(chunk_buf)
			if status == .LineForceContinue {
				continue
			}
			if status == .PastedLine && len(ed.pending_paste_lines) > 0 {
				continue
			}
			if needs_more_input(cur_chunk, effective_line, line_count) {
				continue
			}

			sess.pending_chunk = ""
			quit := eval_chunk(&sess, cur_chunk)
			strings.builder_reset(&chunk_buf)
			line_count = 0
			if quit {
				return 0
			}
		}
	}
}

// Scripted in-memory REPL driver used for deterministic leak-tracked testing.
run_scripted_repl :: proc(script_input: string, out_alloc: mem.Allocator) -> string {
	sess: ReplSession
	init_session(&sess, true)
	defer destroy_session(&sess)

	ed: LineEditor
	init_line_editor(&ed, "")
	defer destroy_line_editor(&ed)
	ed.complete_fn = repl_editor_complete_bridge
	ed.complete_ctx = &sess
	sess.editor = &ed

	chunk_buf := strings.builder_make()
	defer strings.builder_destroy(&chunk_buf)
	line_count := 0

	lines := strings.split_lines(script_input, context.temp_allocator)
	for line in lines {
		if sess.in_paste_mode {
			if strings.trim_space(line) == ":end" {
				sess.in_paste_mode = false
				pasted_src := strings.to_string(sess.paste_builder)
				strings.builder_reset(&sess.paste_builder)
				if len(strings.trim_space(pasted_src)) > 0 {
					quit := eval_chunk(&sess, pasted_src)
					if quit do break
				}
			} else {
				if strings.builder_len(sess.paste_builder) > 0 {
					strings.write_byte(&sess.paste_builder, '\n')
				}
				strings.write_string(&sess.paste_builder, line)
			}
			continue
		}

		if len(strings.trim_space(line)) > 0 {
			editor_add_history(&ed, line)
		}
		if line_count > 0 {
			strings.write_byte(&chunk_buf, '\n')
		}
		strings.write_string(&chunk_buf, line)
		line_count += 1

		cur_chunk := strings.to_string(chunk_buf)
		if needs_more_input(cur_chunk, line, line_count) {
			continue
		}
		quit := eval_chunk(&sess, cur_chunk)
		strings.builder_reset(&chunk_buf)
		line_count = 0
		if quit {
			break
		}
	}
	if sess.in_paste_mode && strings.builder_len(sess.paste_builder) > 0 {
		sess.in_paste_mode = false
		_ = eval_chunk(&sess, strings.to_string(sess.paste_builder))
		strings.builder_reset(&sess.paste_builder)
	}
	if strings.builder_len(chunk_buf) > 0 {
		_ = eval_chunk(&sess, strings.to_string(chunk_buf))
	}
	return strings.clone(strings.to_string(sess.out_builder), out_alloc)
}

// Standalone CLI driver for `stock docs <query>` reusing the REPL documentation engine.
run_cli_docs_query :: proc(raw_query: string, force_no_color: bool = false) -> int {
	arena := utils.make_arena()
	alloc := virtual.arena_allocator(arena)
	defer {
		ast.free_node_positions()
		utils.destroy_arena(arena)
	}

	use_color := !force_no_color && term_colors_enabled()
	out, ok := format_repl_doc_query(ReplStateSnapshot{}, raw_query, use_color, alloc)
	if !ok {
		fmt.eprintfln("Error: %s", out)
		return 1
	}
	fmt.println(out)
	return 0
}
