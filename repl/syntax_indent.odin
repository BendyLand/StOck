package repl

import "core:mem"
import "core:strings"

// ============================================================================
// Layer-3 StOck Lexical Chunk Scanner, Smart Auto-Indent & Syntax Highlighter
// (Depends only on Layer-2 `line_editor.odin`; 0 sibling Layer-3/4 or VM deps)
// ============================================================================

is_highlight_keyword :: proc(w: string) -> bool {
	switch w {
	case "def", "val", "var", "class", "case", "sealed", "trait", "object", "enum", "type", "extension",
	     "import", "using", "package", "private", "override", "extends", "with",
	     "match", "if", "then", "else", "for", "yield", "while", "do",
	     "return", "break", "continue", "defer", "comptime", "new":
		return true
	}
	return false
}

is_highlight_bool_or_nil :: proc(w: string) -> bool {
	return w == "true" || w == "false" || w == "Nil" || w == "null" || w == "this"
}

matching_open_for_close :: proc(ch: u8) -> u8 {
	switch ch {
	case ')': return '('
	case ']': return '['
	case '}': return '{'
	}
	return 0
}

matching_close_for_open :: proc(ch: u8) -> u8 {
	switch ch {
	case '(': return ')'
	case '[': return ']'
	case '{': return '}'
	}
	return 0
}

// Locates matching `()`, `[]`, `{}` pair around `cursor` (skipping strings and comments).
find_matching_delimiter :: proc(
	line: string,
	cursor: int,
	highlight_unmatched_close: bool,
) -> (
	match_a: int,
	match_b: int,
	err_pos: int,
) {
	if len(line) == 0 {
		return -1, -1, -1
	}
	code_mask := make([]bool, len(line), context.temp_allocator)
	in_str := false
	in_chr := false
	for i := 0; i < len(line); i += 1 {
		c := line[i]
		if in_str {
			if c == '\\' && i + 1 < len(line) {
				i += 1
				continue
			}
			if c == '"' do in_str = false
			continue
		}
		if in_chr {
			if c == '\\' && i + 1 < len(line) {
				i += 1
				continue
			}
			if c == '\'' do in_chr = false
			continue
		}
		if c == '/' && i + 1 < len(line) && line[i + 1] == '/' {
			break
		}
		if c == '"' {
			in_str = true
			continue
		}
		if c == '\'' {
			in_chr = true
			continue
		}
		code_mask[i] = true
	}

	focus := -1
	if cursor < len(line) && code_mask[cursor] {
		ch := line[cursor]
		if matching_close_for_open(ch) != 0 || matching_open_for_close(ch) != 0 {
			focus = cursor
		}
	}
	if focus < 0 && cursor > 0 && cursor - 1 < len(line) && code_mask[cursor - 1] {
		ch := line[cursor - 1]
		if matching_close_for_open(ch) != 0 || matching_open_for_close(ch) != 0 {
			focus = cursor - 1
		}
	}
	if focus < 0 {
		return -1, -1, -1
	}

	fch := line[focus]
	if target_close := matching_close_for_open(fch); target_close != 0 {
		depth := 0
		for j := focus; j < len(line); j += 1 {
			if !code_mask[j] do continue
			if line[j] == fch {
				depth += 1
			} else if line[j] == target_close {
				depth -= 1
				if depth == 0 {
					return focus, j, -1
				}
			}
		}
		return -1, -1, -1
	}

	if target_open := matching_open_for_close(fch); target_open != 0 {
		depth := 0
		for j := focus; j >= 0; j -= 1 {
			if !code_mask[j] do continue
			if line[j] == fch {
				depth += 1
			} else if line[j] == target_open {
				depth -= 1
				if depth == 0 {
					return j, focus, -1
				}
			}
		}
		if highlight_unmatched_close {
			return -1, -1, focus
		}
	}
	return -1, -1, -1
}

write_syntax_highlighted_line :: proc(
	b: ^strings.Builder,
	line: string,
	match_a: int,
	match_b: int,
	err_pos: int,
) {
	n := len(line)
	if n == 0 {
		return
	}

	// REPL `:meta` command at start of line
	ws := 0
	for ws < n && (line[ws] == ' ' || line[ws] == '\t') {
		write_expanded_byte(b, line[ws])
		ws += 1
	}
	if ws < n && line[ws] == ':' && (ws + 1 >= n || line[ws + 1] != ':') {
		cmd_end := ws + 1
		for cmd_end < n && line[cmd_end] != ' ' && line[cmd_end] != '\t' {
			cmd_end += 1
		}
		strings.write_string(b, "\x1b[1;36m")
		write_expanded_slice(b, line[ws:cmd_end])
		strings.write_string(b, "\x1b[0m")
		write_syntax_highlighted_code_span(b, line, cmd_end, n, match_a, match_b, err_pos)
		return
	}
	write_syntax_highlighted_code_span(b, line, ws, n, match_a, match_b, err_pos)
}

write_syntax_highlighted_code_span :: proc(
	b: ^strings.Builder,
	line: string,
	start_idx: int,
	n: int,
	match_a: int,
	match_b: int,
	err_pos: int,
) {
	i := start_idx
	for i < n {
		if i == err_pos {
			strings.write_string(b, "\x1b[1;31m")
			write_expanded_byte(b, line[i])
			strings.write_string(b, "\x1b[0m")
			i += 1
			continue
		}
		if i == match_a || i == match_b {
			strings.write_string(b, "\x1b[1;4;33m")
			write_expanded_byte(b, line[i])
			strings.write_string(b, "\x1b[0m")
			i += 1
			continue
		}

		c := line[i]

		// Line comment `//...`
		if c == '/' && i + 1 < n && line[i + 1] == '/' {
			strings.write_string(b, "\x1b[2m")
			write_expanded_slice(b, line[i:n])
			strings.write_string(b, "\x1b[0m")
			break
		}
		// Block comment `/*...*/`
		if c == '/' && i + 1 < n && line[i + 1] == '*' {
			j := i + 2
			for j < n {
				if line[j] == '*' && j + 1 < n && line[j + 1] == '/' {
					j += 2
					break
				}
				j += 1
			}
			strings.write_string(b, "\x1b[2m")
			write_expanded_slice(b, line[i:j])
			strings.write_string(b, "\x1b[0m")
			i = j
			continue
		}

		// Interpolated `s"..."` or regular `"..."` / `"""..."""` string literal
		is_s_str := c == 's' && i + 1 < n && line[i + 1] == '"'
		if c == '"' || is_s_str {
			j := i
			if is_s_str do j += 1
			is_triple := j + 2 < n && line[j + 1] == '"' && line[j + 2] == '"'
			j += 3 if is_triple else 1
			for j < n {
				if is_triple {
					if j + 2 < n && line[j] == '"' && line[j + 1] == '"' && line[j + 2] == '"' {
						j += 3
						break
					}
					j += 1
				} else {
					if line[j] == '\\' && j + 1 < n {
						j += 2
						continue
					}
					if line[j] == '"' {
						j += 1
						break
					}
					j += 1
				}
			}
			strings.write_string(b, "\x1b[32m")
			write_expanded_slice(b, line[i:j])
			strings.write_string(b, "\x1b[0m")
			i = j
			continue
		}

		// Character literal `'a'`
		if c == '\'' {
			j := i + 1
			for j < n {
				if line[j] == '\\' && j + 1 < n {
					j += 2
					continue
				}
				if line[j] == '\'' {
					j += 1
					break
				}
				j += 1
			}
			strings.write_string(b, "\x1b[32m")
			write_expanded_slice(b, line[i:j])
			strings.write_string(b, "\x1b[0m")
			i = j
			continue
		}

		// `@annotation`
		if c == '@' && i + 1 < n && ((line[i + 1] >= 'a' && line[i + 1] <= 'z') || (line[i + 1] >= 'A' && line[i + 1] <= 'Z') || line[i + 1] == '_') {
			j := i + 1
			for j < n && is_word_byte(line[j]) && line[j] < 0x80 {
				j += 1
			}
			strings.write_string(b, "\x1b[1;35m")
			write_expanded_slice(b, line[i:j])
			strings.write_string(b, "\x1b[0m")
			i = j
			continue
		}

		// Numeric literal
		if c >= '0' && c <= '9' {
			j := i + 1
			for j < n && ((line[j] >= '0' && line[j] <= '9') || (line[j] >= 'a' && line[j] <= 'z') || (line[j] >= 'A' && line[j] <= 'Z') || line[j] == '_' || (line[j] == '.' && j + 1 < n && line[j + 1] >= '0' && line[j + 1] <= '9')) {
				j += 1
			}
			strings.write_string(b, "\x1b[33m")
			write_expanded_slice(b, line[i:j])
			strings.write_string(b, "\x1b[0m")
			i = j
			continue
		}

		// Identifier / keyword / type name
		if (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c == '_' {
			j := i + 1
			for j < n && ((line[j] >= 'a' && line[j] <= 'z') || (line[j] >= 'A' && line[j] <= 'Z') || (line[j] >= '0' && line[j] <= '9') || line[j] == '_') {
				j += 1
			}
			word := line[i:j]
			if is_highlight_keyword(word) {
				strings.write_string(b, "\x1b[1;35m")
				write_expanded_slice(b, word)
				strings.write_string(b, "\x1b[0m")
			} else if is_highlight_bool_or_nil(word) {
				strings.write_string(b, "\x1b[33m")
				write_expanded_slice(b, word)
				strings.write_string(b, "\x1b[0m")
			} else if c >= 'A' && c <= 'Z' {
				strings.write_string(b, "\x1b[36m")
				write_expanded_slice(b, word)
				strings.write_string(b, "\x1b[0m")
			} else {
				write_expanded_slice(b, word)
			}
			i = j
			continue
		}

		write_expanded_byte(b, c)
		i += 1
	}
}

repl_render_highlighted_line :: proc(
	b: ^strings.Builder,
	line: string,
	cursor_byte: int,
	is_continuation: bool,
) {
	ma, mb, epos := find_matching_delimiter(line, cursor_byte, !is_continuation)
	write_syntax_highlighted_line(b, line, ma, mb, epos)
}

// ============================================================================
// Multi-Line Chunk Scanner, Continuation Detection & Auto-Indentation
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
