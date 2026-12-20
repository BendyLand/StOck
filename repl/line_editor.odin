package repl

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:unicode/utf8"

// ============================================================================
// Layer-2 Pure-Odin Interactive Line Editor, History & Tab Completion Driver
// (Depends only on `term_*.odin`)
// ============================================================================

MAX_REPL_HISTORY :: 1000

ReplCompletionCandidate :: struct {
	insert_text: string,
	display:     string,
	detail:      string,
}

ReplCompleteProc :: #type proc(
	user_ctx: rawptr,
	line: string,
	cursor_byte: int,
	alloc: mem.Allocator,
) -> (
	replace_start: int,
	candidates: []ReplCompletionCandidate,
)

LineReadStatus :: enum {
	Line,
	LineForceContinue,
	PastedLine,
	Interrupt,
	Eof,
}

KeyAction :: enum {
	None,
	Char,
	Enter,
	ForceContinueEnter,
	Tab,
	BackTab,
	PasteStart,
	Backspace,
	Delete,
	Left,
	Right,
	Home,
	End,
	WordLeft,
	WordRight,
	DeleteWordBack,
	DeleteWordForward,
	KillToStart,
	KillToEnd,
	Transpose,
	ClearScreen,
	Up,
	Down,
	PrefixUp,
	PrefixDown,
	ReverseSearch,
	Interrupt,
	EofOrDelete,
}

LineReadOptions :: struct {
	is_continuation:    bool,
	disable_auto_edit:  bool,
	initial_indent:     string,
	indent_unit:        string,
	paren_dedent_cols:  int,
	brack_dedent_cols:  int,
	brace_dedent_cols:  int,
	allow_else_dedent:  bool,
	allow_case_dedent:  bool,
	allow_yield_dedent: bool,
}

default_line_read_options :: proc(is_continuation: bool = false) -> LineReadOptions {
	return LineReadOptions{
		is_continuation   = is_continuation,
		indent_unit       = "    ",
		paren_dedent_cols = -1,
		brack_dedent_cols = -1,
		brace_dedent_cols = -1,
	}
}

LineEditor :: struct {
	buf:                 [dynamic]u8,
	cursor:              int,
	history:             [dynamic]string,
	history_idx:         int,
	saved_draft:         string,
	has_saved_draft:     bool,
	history_path:        string,
	last_was_tab:        bool,
	auto_indented:       bool,
	cur_opts:            LineReadOptions,
	pending_paste_lines: [dynamic]string,
	use_color:           bool,
	complete_fn:         ReplCompleteProc,
	complete_ctx:        rawptr,
}

init_line_editor :: proc(ed: ^LineEditor, history_path: string = "") {
	ed^ = LineEditor {
		buf                 = make([dynamic]u8, 0, 256),
		history             = make([dynamic]string, 0, 64),
		pending_paste_lines = make([dynamic]string, 0, 16),
		history_idx         = 0,
		cur_opts            = default_line_read_options(false),
		use_color           = term_colors_enabled(),
	}
	if len(history_path) > 0 {
		ed.history_path = strings.clone(history_path)
	}
}

editor_clear_pending_paste :: proc(ed: ^LineEditor) {
	for s in ed.pending_paste_lines {
		delete(s)
	}
	clear(&ed.pending_paste_lines)
}

destroy_line_editor :: proc(ed: ^LineEditor) {
	delete(ed.buf)
	for h in ed.history {
		delete(h)
	}
	delete(ed.history)
	editor_clear_pending_paste(ed)
	delete(ed.pending_paste_lines)
	if ed.has_saved_draft {
		delete(ed.saved_draft)
		ed.saved_draft = ""
		ed.has_saved_draft = false
	}
	if len(ed.history_path) > 0 {
		delete(ed.history_path)
		ed.history_path = ""
	}
}

default_history_filepath :: proc(alloc: mem.Allocator) -> string {
	if custom, ok := os.lookup_env("STOCK_REPL_HISTORY", context.temp_allocator); ok && len(strings.trim_space(custom)) > 0 {
		return strings.clone(strings.trim_space(custom), alloc)
	}
	if home, ok := os.lookup_env("HOME", context.temp_allocator); ok && len(home) > 0 {
		return fmt.aprintf("%s/.stock_history", strings.trim_right(home, "/\\"), allocator = alloc)
	}
	if up, ok := os.lookup_env("USERPROFILE", context.temp_allocator); ok && len(up) > 0 {
		return fmt.aprintf("%s\\.stock_history", strings.trim_right(up, "/\\"), allocator = alloc)
	}
	return ""
}

// ============================================================================
// Persistent History Load / Save & Navigation
// ============================================================================

encode_history_line :: proc(line: string, alloc: mem.Allocator) -> string {
	b := strings.builder_make(alloc)
	for i := 0; i < len(line); i += 1 {
		ch := line[i]
		switch ch {
		case '\\':
			strings.write_string(&b, "\\\\")
		case '\n':
			strings.write_string(&b, "\\n")
		case '\r':
			// skip bare CR
		case:
			strings.write_byte(&b, ch)
		}
	}
	return strings.to_string(b)
}

decode_history_line :: proc(encoded: string, alloc: mem.Allocator) -> string {
	b := strings.builder_make(alloc)
	i := 0
	for i < len(encoded) {
		if encoded[i] == '\\' && i + 1 < len(encoded) {
			next := encoded[i + 1]
			if next == 'n' {
				strings.write_byte(&b, '\n')
				i += 2
				continue
			} else if next == '\\' {
				strings.write_byte(&b, '\\')
				i += 2
				continue
			}
		}
		strings.write_byte(&b, encoded[i])
		i += 1
	}
	return strings.to_string(b)
}

editor_add_history :: proc(ed: ^LineEditor, entry: string) -> bool {
	cleaned := strings.trim_right(entry, " \t\r\n")
	if len(strings.trim_space(cleaned)) == 0 {
		ed.history_idx = len(ed.history)
		return false
	}
	if len(ed.history) > 0 && ed.history[len(ed.history) - 1] == cleaned {
		ed.history_idx = len(ed.history)
		return false
	}
	if len(ed.history) >= MAX_REPL_HISTORY {
		delete(ed.history[0])
		ordered_remove(&ed.history, 0)
	}
	append(&ed.history, strings.clone(cleaned))
	ed.history_idx = len(ed.history)
	return true
}

editor_load_history :: proc(ed: ^LineEditor) -> bool {
	if len(ed.history_path) == 0 {
		return false
	}
	raw, err := os.read_entire_file(ed.history_path, context.temp_allocator)
	if err != nil {
		return false
	}
	lines := strings.split_lines(string(raw), context.temp_allocator)
	for l in lines {
		trimmed := strings.trim_right(l, "\r\n")
		if len(strings.trim_space(trimmed)) == 0 {
			continue
		}
		decoded := decode_history_line(trimmed, context.temp_allocator)
		// Sanitize single-line storage (replace any legacy embedded newlines with spaces)
		if strings.contains_rune(decoded, '\n') {
			decoded, _ = strings.replace_all(decoded, "\n", "; ", context.temp_allocator)
		}
		editor_add_history(ed, decoded)
	}
	ed.history_idx = len(ed.history)
	return true
}

editor_save_history :: proc(ed: ^LineEditor) -> bool {
	if len(ed.history_path) == 0 {
		return false
	}
	b := strings.builder_make(context.temp_allocator)
	start := max(0, len(ed.history) - MAX_REPL_HISTORY)
	for i := start; i < len(ed.history); i += 1 {
		enc := encode_history_line(ed.history[i], context.temp_allocator)
		strings.write_string(&b, enc)
		strings.write_byte(&b, '\n')
	}
	err := os.write_entire_file(ed.history_path, transmute([]u8)strings.to_string(b))
	return err == nil
}

// ============================================================================
// Pure UTF-8 Buffer & Cursor Editing Operations
// ============================================================================

editor_line :: proc(ed: ^LineEditor) -> string {
	return string(ed.buf[:])
}

editor_set_line :: proc(ed: ^LineEditor, text: string) {
	clear(&ed.buf)
	if len(text) > 0 {
		append(&ed.buf, ..transmute([]u8)text)
	}
	ed.cursor = len(ed.buf)
}

editor_clear_draft :: proc(ed: ^LineEditor) {
	if ed.has_saved_draft {
		delete(ed.saved_draft)
		ed.saved_draft = ""
		ed.has_saved_draft = false
	}
}

editor_reset_line :: proc(ed: ^LineEditor) {
	clear(&ed.buf)
	ed.cursor = 0
	ed.history_idx = len(ed.history)
	ed.last_was_tab = false
	ed.auto_indented = false
	ed.cur_opts = default_line_read_options(false)
	editor_clear_draft(ed)
}

editor_prepare_line :: proc(ed: ^LineEditor, opts: LineReadOptions) {
	editor_reset_line(ed)
	ed.cur_opts = opts
	if len(ed.cur_opts.indent_unit) == 0 {
		ed.cur_opts.indent_unit = "    "
	}
	if !opts.disable_auto_edit && len(opts.initial_indent) > 0 {
		editor_insert_str(ed, opts.initial_indent)
		ed.auto_indented = true
	}
}

leading_ws_info :: proc(s: string) -> (cols: int, byte_len: int) {
	for i := 0; i < len(s); i += 1 {
		if s[i] == ' ' {
			cols += 1
			byte_len += 1
		} else if s[i] == '\t' {
			cols += 4
			byte_len += 1
		} else {
			break
		}
	}
	return cols, byte_len
}

make_ws_indent :: proc(cols: int, indent_unit: string, alloc: mem.Allocator) -> string {
	if cols <= 0 {
		return ""
	}
	if indent_unit == "\t" {
		tabs := cols / 4
		rem := cols % 4
		b := strings.builder_make(alloc)
		for _ in 0 ..< tabs {
			strings.write_byte(&b, '\t')
		}
		for _ in 0 ..< rem {
			strings.write_byte(&b, ' ')
		}
		return strings.to_string(b)
	}
	return strings.repeat(" ", cols, alloc)
}

replace_leading_indent_cols :: proc(ed: ^LineEditor, target_cols: int) {
	_, ws_bytes := leading_ws_info(editor_line(ed))
	new_ws := make_ws_indent(max(0, target_cols), ed.cur_opts.indent_unit, context.temp_allocator)
	old_cursor := ed.cursor
	tail_offset := max(0, old_cursor - ws_bytes)
	editor_delete_range(ed, 0, ws_bytes)
	ed.cursor = 0
	editor_insert_str(ed, new_ws)
	ed.cursor = min(len(new_ws) + tail_offset, len(ed.buf))
	ed.auto_indented = false
}

prev_utf8_boundary :: proc(buf: []u8, pos: int) -> int {
	if pos <= 0 {
		return 0
	}
	i := min(pos, len(buf)) - 1
	for i > 0 && (buf[i] & 0xC0) == 0x80 {
		i -= 1
	}
	return i
}

next_utf8_boundary :: proc(buf: []u8, pos: int) -> int {
	n := len(buf)
	if pos >= n {
		return n
	}
	_, w := utf8.decode_rune_in_bytes(buf[pos:])
	step := max(w, 1)
	return min(pos + step, n)
}

is_word_byte :: proc(c: u8) -> bool {
	return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_' || c >= 0x80
}

editor_insert_bytes :: proc(ed: ^LineEditor, data: []u8) {
	if len(data) == 0 {
		return
	}
	old_len := len(ed.buf)
	dlen := len(data)
	resize(&ed.buf, old_len + dlen)
	if ed.cursor < old_len {
		copy(ed.buf[ed.cursor + dlen:], ed.buf[ed.cursor:old_len])
	}
	copy(ed.buf[ed.cursor:ed.cursor + dlen], data)
	ed.cursor += dlen
}

editor_insert_str :: proc(ed: ^LineEditor, s: string) {
	editor_insert_bytes(ed, transmute([]u8)s)
}

editor_delete_range :: proc(ed: ^LineEditor, start_byte: int, end_byte: int) {
	lo := clamp(start_byte, 0, len(ed.buf))
	hi := clamp(end_byte, lo, len(ed.buf))
	if hi <= lo {
		return
	}
	rem := hi - lo
	if hi < len(ed.buf) {
		copy(ed.buf[lo:], ed.buf[hi:])
	}
	resize(&ed.buf, len(ed.buf) - rem)
	if ed.cursor > hi {
		ed.cursor -= rem
	} else if ed.cursor > lo {
		ed.cursor = lo
	}
}

editor_move_left :: proc(ed: ^LineEditor) -> bool {
	if ed.cursor <= 0 {
		return false
	}
	ed.cursor = prev_utf8_boundary(ed.buf[:], ed.cursor)
	return true
}

editor_move_right :: proc(ed: ^LineEditor) -> bool {
	if ed.cursor >= len(ed.buf) {
		return false
	}
	ed.cursor = next_utf8_boundary(ed.buf[:], ed.cursor)
	return true
}

editor_move_home :: proc(ed: ^LineEditor) {
	ed.cursor = 0
}

editor_move_end :: proc(ed: ^LineEditor) {
	ed.cursor = len(ed.buf)
}

editor_move_word_left :: proc(ed: ^LineEditor) {
	i := ed.cursor
	for i > 0 && !is_word_byte(ed.buf[i - 1]) {
		i -= 1
	}
	for i > 0 && is_word_byte(ed.buf[i - 1]) {
		i -= 1
	}
	ed.cursor = i
}

editor_move_word_right :: proc(ed: ^LineEditor) {
	n := len(ed.buf)
	i := ed.cursor
	for i < n && !is_word_byte(ed.buf[i]) {
		i += 1
	}
	for i < n && is_word_byte(ed.buf[i]) {
		i += 1
	}
	ed.cursor = i
}

editor_backspace :: proc(ed: ^LineEditor) -> bool {
	if ed.cursor <= 0 {
		return false
	}
	// Soft-tab Backspace: when cursor sits inside pure leading spaces, snap back to the previous 4-col stop
	all_leading_spaces := true
	for i := 0; i < ed.cursor; i += 1 {
		if ed.buf[i] != ' ' {
			all_leading_spaces = false
			break
		}
	}
	if all_leading_spaces {
		rem := ed.cursor % 4
		if rem == 0 {
			rem = 4
		}
		editor_delete_range(ed, ed.cursor - rem, ed.cursor)
		ed.auto_indented = false
		return true
	}
	if is_only_leading_whitespace(ed.buf[:], ed.cursor) {
		ed.auto_indented = false
	}
	prev := prev_utf8_boundary(ed.buf[:], ed.cursor)
	editor_delete_range(ed, prev, ed.cursor)
	return true
}

// Dedents the current line by one 4-column tab stop (`Shift+Tab`).
editor_dedent_line :: proc(ed: ^LineEditor) -> bool {
	if len(ed.buf) == 0 {
		return false
	}
	if ed.buf[0] == '\t' {
		editor_delete_range(ed, 0, 1)
		ed.auto_indented = false
		return true
	}
	sp := 0
	for sp < len(ed.buf) && ed.buf[sp] == ' ' {
		sp += 1
	}
	if sp == 0 {
		return false
	}
	rem := sp % 4
	if rem == 0 {
		rem = 4
	}
	editor_delete_range(ed, 0, rem)
	ed.auto_indented = false
	return true
}

// Inserts character bytes while applying live auto-dedent for closing delimiters and branch keywords.
editor_insert_char_with_smart_dedent :: proc(ed: ^LineEditor, data: []u8) {
	if len(data) == 1 && ed.auto_indented && !ed.cur_opts.disable_auto_edit && ed.cursor == len(ed.buf) {
		ch := data[0]
		cur_cols, ws_bytes := leading_ws_info(editor_line(ed))
		if ws_bytes == len(ed.buf) && (ch == ')' || ch == ']' || ch == '}') {
			target := -1
			switch ch {
			case ')': target = ed.cur_opts.paren_dedent_cols
			case ']': target = ed.cur_opts.brack_dedent_cols
			case '}': target = ed.cur_opts.brace_dedent_cols
			}
			if target >= 0 && target < cur_cols {
				replace_leading_indent_cols(ed, target)
			}
		} else if ch == ' ' && cur_cols >= 4 && ws_bytes < len(ed.buf) {
			word := editor_line(ed)[ws_bytes:]
			if (word == "else" && ed.cur_opts.allow_else_dedent) ||
			   (word == "case" && ed.cur_opts.allow_case_dedent) ||
			   (word == "yield" && ed.cur_opts.allow_yield_dedent) {
				replace_leading_indent_cols(ed, cur_cols - 4)
			}
		}
	}
	editor_insert_bytes(ed, data)
}

// Auto-dedents standalone `else` or `yield` lines right when `<Enter>` is pressed.
editor_apply_enter_smart_dedent :: proc(ed: ^LineEditor) -> bool {
	if !ed.auto_indented || ed.cur_opts.disable_auto_edit {
		return false
	}
	cur_cols, ws_bytes := leading_ws_info(editor_line(ed))
	if cur_cols < 4 || ws_bytes >= len(ed.buf) {
		return false
	}
	word := strings.trim_right(editor_line(ed)[ws_bytes:], " \t")
	if (word == "else" && ed.cur_opts.allow_else_dedent) ||
	   (word == "yield" && ed.cur_opts.allow_yield_dedent) {
		replace_leading_indent_cols(ed, cur_cols - 4)
		return true
	}
	return false
}

editor_delete_char :: proc(ed: ^LineEditor) -> bool {
	if ed.cursor >= len(ed.buf) {
		return false
	}
	nxt := next_utf8_boundary(ed.buf[:], ed.cursor)
	editor_delete_range(ed, ed.cursor, nxt)
	return true
}

editor_delete_word_back :: proc(ed: ^LineEditor) -> bool {
	if ed.cursor <= 0 {
		return false
	}
	old := ed.cursor
	i := old
	for i > 0 && (ed.buf[i - 1] == ' ' || ed.buf[i - 1] == '\t') {
		i -= 1
	}
	if i > 0 && is_word_byte(ed.buf[i - 1]) {
		for i > 0 && is_word_byte(ed.buf[i - 1]) {
			i -= 1
		}
	} else {
		for i > 0 && !is_word_byte(ed.buf[i - 1]) && ed.buf[i - 1] != ' ' && ed.buf[i - 1] != '\t' {
			i -= 1
		}
	}
	editor_delete_range(ed, i, old)
	return old != ed.cursor
}

editor_delete_word_forward :: proc(ed: ^LineEditor) -> bool {
	if ed.cursor >= len(ed.buf) {
		return false
	}
	old := ed.cursor
	n := len(ed.buf)
	i := old
	for i < n && !is_word_byte(ed.buf[i]) {
		i += 1
	}
	for i < n && is_word_byte(ed.buf[i]) {
		i += 1
	}
	editor_delete_range(ed, old, i)
	return i > old
}

editor_kill_to_start :: proc(ed: ^LineEditor) {
	if ed.cursor > 0 {
		editor_delete_range(ed, 0, ed.cursor)
	}
}

editor_kill_to_end :: proc(ed: ^LineEditor) {
	if ed.cursor < len(ed.buf) {
		editor_delete_range(ed, ed.cursor, len(ed.buf))
	}
}

editor_transpose :: proc(ed: ^LineEditor) {
	if len(ed.buf) < 2 || ed.cursor == 0 {
		return
	}
	pos := ed.cursor
	if pos == len(ed.buf) {
		pos = prev_utf8_boundary(ed.buf[:], pos)
	}
	if pos == 0 {
		return
	}
	p0 := prev_utf8_boundary(ed.buf[:], pos)
	p2 := next_utf8_boundary(ed.buf[:], pos)
	first := strings.clone(string(ed.buf[p0:pos]), context.temp_allocator)
	second := strings.clone(string(ed.buf[pos:p2]), context.temp_allocator)
	copy(ed.buf[p0 : p0 + len(second)], transmute([]u8)second)
	copy(ed.buf[p0 + len(second) : p2], transmute([]u8)first)
	ed.cursor = p2
}

// ============================================================================
// History Navigation & Reverse Incremental Search
// ============================================================================

save_draft_if_at_bottom :: proc(ed: ^LineEditor) {
	if ed.history_idx == len(ed.history) {
		editor_clear_draft(ed)
		ed.saved_draft = strings.clone(editor_line(ed))
		ed.has_saved_draft = true
	}
}

editor_history_prev :: proc(ed: ^LineEditor) -> bool {
	if len(ed.history) == 0 || ed.history_idx <= 0 {
		return false
	}
	save_draft_if_at_bottom(ed)
	ed.history_idx -= 1
	editor_set_line(ed, ed.history[ed.history_idx])
	return true
}

editor_history_next :: proc(ed: ^LineEditor) -> bool {
	if ed.history_idx >= len(ed.history) {
		return false
	}
	ed.history_idx += 1
	if ed.history_idx == len(ed.history) {
		editor_set_line(ed, ed.saved_draft if ed.has_saved_draft else "")
	} else {
		editor_set_line(ed, ed.history[ed.history_idx])
	}
	return true
}

editor_history_prefix_prev :: proc(ed: ^LineEditor) -> bool {
	prefix := editor_line(ed)[:ed.cursor]
	for idx := ed.history_idx - 1; idx >= 0; idx -= 1 {
		if strings.has_prefix(ed.history[idx], prefix) && ed.history[idx] != editor_line(ed) {
			save_draft_if_at_bottom(ed)
			cur := ed.cursor
			ed.history_idx = idx
			editor_set_line(ed, ed.history[idx])
			ed.cursor = min(cur, len(ed.buf))
			return true
		}
	}
	return false
}

editor_history_prefix_next :: proc(ed: ^LineEditor) -> bool {
	if ed.history_idx >= len(ed.history) {
		return false
	}
	prefix := editor_line(ed)[:ed.cursor]
	for idx := ed.history_idx + 1; idx < len(ed.history); idx += 1 {
		if strings.has_prefix(ed.history[idx], prefix) && ed.history[idx] != editor_line(ed) {
			cur := ed.cursor
			ed.history_idx = idx
			editor_set_line(ed, ed.history[idx])
			ed.cursor = min(cur, len(ed.buf))
			return true
		}
	}
	cur := ed.cursor
	ed.history_idx = len(ed.history)
	draft := ed.saved_draft if ed.has_saved_draft else ""
	if strings.has_prefix(draft, prefix) {
		editor_set_line(ed, draft)
		ed.cursor = min(cur, len(ed.buf))
		return true
	}
	return false
}

editor_find_reverse_history :: proc(ed: ^LineEditor, query: string, from_idx: int) -> (matched_idx: int, found: bool) {
	if len(ed.history) == 0 {
		return -1, false
	}
	if len(query) == 0 {
		idx := clamp(from_idx, 0, len(ed.history) - 1)
		return idx, true
	}
	start := min(from_idx, len(ed.history) - 1)
	for i := start; i >= 0; i -= 1 {
		if strings.contains(ed.history[i], query) {
			return i, true
		}
	}
	return -1, false
}

// ============================================================================
// Tab Completion Resolution (Single Match, LCP Extension & Grid Formatting)
// ============================================================================

longest_common_candidate_prefix :: proc(cands: []ReplCompletionCandidate) -> string {
	if len(cands) == 0 {
		return ""
	}
	first := cands[0].insert_text
	max_len := len(first)
	for c in cands[1:] {
		limit := min(max_len, len(c.insert_text))
		j := 0
		for j < limit && first[j] == c.insert_text[j] {
			j += 1
		}
		max_len = j
		if max_len == 0 {
			break
		}
	}
	return first[:max_len]
}

is_only_leading_whitespace :: proc(buf: []u8, cursor: int) -> bool {
	if cursor == 0 {
		return true
	}
	for i := 0; i < min(cursor, len(buf)); i += 1 {
		if buf[i] != ' ' && buf[i] != '\t' {
			return false
		}
	}
	return true
}

// Applies `<Tab>` completion on `ed.buf` using `ed.complete_fn`.
// Returns `(changed_buffer, menu_candidates)` where `len(menu_candidates) > 1` indicates
// the caller should print a completion menu below the prompt.
editor_apply_tab_completion :: proc(
	ed: ^LineEditor,
	allow_leading_indent: bool,
	alloc: mem.Allocator,
) -> (
	changed: bool,
	menu: []ReplCompletionCandidate,
) {
	if (allow_leading_indent || ed.cursor > 0) && is_only_leading_whitespace(ed.buf[:], ed.cursor) {
		if ed.cur_opts.indent_unit == "\t" {
			editor_insert_str(ed, "\t")
		} else {
			cols, _ := leading_ws_info(string(ed.buf[:ed.cursor]))
			step := 4 - (cols % 4)
			editor_insert_str(ed, strings.repeat(" ", step, context.temp_allocator))
		}
		ed.auto_indented = false
		ed.last_was_tab = false
		return true, nil
	}
	if ed.complete_fn == nil {
		return false, nil
	}

	rep_start, cands := ed.complete_fn(ed.complete_ctx, editor_line(ed), ed.cursor, alloc)
	if len(cands) == 0 {
		ed.last_was_tab = false
		return false, nil
	}
	rep_lo := clamp(rep_start, 0, ed.cursor)
	cur_span := editor_line(ed)[rep_lo:ed.cursor]

	if len(cands) == 1 {
		ins := cands[0].insert_text
		if ins != cur_span {
			editor_delete_range(ed, rep_lo, ed.cursor)
			editor_insert_str(ed, ins)
			ed.last_was_tab = false
			return true, nil
		}
		ed.last_was_tab = false
		return false, nil
	}

	lcp := longest_common_candidate_prefix(cands)
	if len(lcp) > len(cur_span) && strings.has_prefix(lcp, cur_span) {
		editor_delete_range(ed, rep_lo, ed.cursor)
		editor_insert_str(ed, lcp)
		ed.last_was_tab = true
		return true, nil
	}

	ed.last_was_tab = true
	return false, cands
}

// ============================================================================
// Inline History Ghost Autosuggestions & Bracketed Paste Ingestion
// ============================================================================

editor_find_autosuggestion :: proc(ed: ^LineEditor) -> string {
	if len(ed.buf) == 0 || ed.cursor != len(ed.buf) || ed.cur_opts.disable_auto_edit {
		return ""
	}
	line := editor_line(ed)
	if len(strings.trim_space(line)) == 0 {
		return ""
	}
	for i := len(ed.history) - 1; i >= 0; i -= 1 {
		h := ed.history[i]
		if len(h) > len(line) && strings.has_prefix(h, line) {
			return h[len(line):]
		}
	}
	return ""
}

editor_accept_autosuggestion :: proc(ed: ^LineEditor, word_only: bool = false) -> bool {
	ghost := editor_find_autosuggestion(ed)
	if len(ghost) == 0 {
		return false
	}
	if !word_only {
		editor_insert_str(ed, ghost)
		ed.auto_indented = false
		return true
	}
	n := len(ghost)
	i := 0
	for i < n && !is_word_byte(ghost[i]) {
		i += 1
	}
	for i < n && is_word_byte(ghost[i]) {
		i += 1
	}
	if i == 0 {
		i = n
	}
	editor_insert_str(ed, ghost[:i])
	ed.auto_indented = false
	return true
}

editor_ingest_bracketed_paste :: proc(ed: ^LineEditor, raw_pasted: string) -> (submit_line_now: bool) {
	if len(raw_pasted) == 0 {
		return false
	}
	b := strings.builder_make(context.temp_allocator)
	for i := 0; i < len(raw_pasted); i += 1 {
		ch := raw_pasted[i]
		if ch == '\r' {
			if i + 1 < len(raw_pasted) && raw_pasted[i + 1] == '\n' {
				i += 1
			}
			strings.write_byte(&b, '\n')
		} else {
			strings.write_byte(&b, ch)
		}
	}
	norm := strings.to_string(b)

	if !strings.contains_rune(norm, '\n') {
		if ed.auto_indented && is_only_leading_whitespace(ed.buf[:], len(ed.buf)) &&
		   len(norm) > 0 && (norm[0] == ' ' || norm[0] == '\t') {
			editor_delete_range(ed, 0, len(ed.buf))
		}
		ed.auto_indented = false
		editor_insert_str(ed, norm)
		return false
	}

	parts := strings.split(norm, "\n", context.temp_allocator)
	// Strip a single trailing newline terminator (`"a\nb\n"` -> `["a", "b"]`, while `"a\nb\n\n"` -> `["a", "b", ""]`)
	if len(parts) > 1 && len(parts[len(parts) - 1]) == 0 {
		parts = parts[:len(parts) - 1]
	}
	if len(parts) == 1 {
		if ed.auto_indented && is_only_leading_whitespace(ed.buf[:], len(ed.buf)) &&
		   len(parts[0]) > 0 && (parts[0][0] == ' ' || parts[0][0] == '\t') {
			editor_delete_range(ed, 0, len(ed.buf))
		}
		ed.auto_indented = false
		editor_insert_str(ed, parts[0])
		return true
	}

	if ed.auto_indented && is_only_leading_whitespace(ed.buf[:], len(ed.buf)) {
		has_own_indent := (len(parts[0]) > 0 && (parts[0][0] == ' ' || parts[0][0] == '\t'))
		if !has_own_indent {
			for p in parts[1:] {
				if len(p) > 0 && p[0] == '\t' {
					has_own_indent = true
					break
				}
			}
		}
		if has_own_indent && len(parts[0]) > 0 && (parts[0][0] == ' ' || parts[0][0] == '\t') {
			editor_delete_range(ed, 0, len(ed.buf))
		}
	}
	ed.auto_indented = false

	tail := ""
	if ed.cursor < len(ed.buf) {
		tail = strings.clone(string(ed.buf[ed.cursor:]), context.temp_allocator)
		editor_delete_range(ed, ed.cursor, len(ed.buf))
	}
	editor_insert_str(ed, parts[0])

	for mid in parts[1 : len(parts) - 1] {
		append(&ed.pending_paste_lines, strings.clone(mid))
	}
	last_line := parts[len(parts) - 1]
	if len(tail) > 0 {
		append(&ed.pending_paste_lines, fmt.aprintf("%s%s", last_line, tail))
	} else {
		append(&ed.pending_paste_lines, strings.clone(last_line))
	}
	return true
}

editor_pop_pending_paste_line :: proc(ed: ^LineEditor, alloc: mem.Allocator) -> (string, bool) {
	if len(ed.pending_paste_lines) == 0 {
		return "", false
	}
	front := ed.pending_paste_lines[0]
	ordered_remove(&ed.pending_paste_lines, 0)
	out := strings.clone(front, alloc)
	delete(front)
	return out, true
}

// ============================================================================
// ANSI Terminal Rendering, Live Syntax Highlighting & VT100 Keystroke Reader
// ============================================================================

display_col_width :: proc(s: string) -> int {
	cols := 0
	i := 0
	for i < len(s) {
		// Skip ANSI CSI escape sequences `\x1b[...m`
		if s[i] == 0x1b && i + 1 < len(s) && s[i + 1] == '[' {
			i += 2
			for i < len(s) && !((s[i] >= 'A' && s[i] <= 'Z') || (s[i] >= 'a' && s[i] <= 'z')) {
				i += 1
			}
			if i < len(s) {
				i += 1
			}
			continue
		}
		if s[i] == '\t' {
			cols += 4
			i += 1
			continue
		}
		_, w := utf8.decode_rune_in_string(s[i:])
		cols += 1
		i += max(w, 1)
	}
	return cols
}

is_highlight_keyword :: proc(w: string) -> bool {
	switch w {
	case "def", "val", "var", "class", "case", "trait", "object", "enum", "type", "extension",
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

write_expanded_byte :: proc(b: ^strings.Builder, ch: u8) {
	if ch == '\t' {
		strings.write_string(b, "    ")
	} else {
		strings.write_byte(b, ch)
	}
}

write_expanded_slice :: proc(b: ^strings.Builder, s: string) {
	for i := 0; i < len(s); i += 1 {
		write_expanded_byte(b, s[i])
	}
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

clamp_ghost_to_columns :: proc(ghost: string, max_cols: int, alloc: mem.Allocator) -> (string, int) {
	if max_cols <= 0 || len(ghost) == 0 {
		return "", 0
	}
	b := strings.builder_make(alloc)
	cols := 0
	i := 0
	for i < len(ghost) {
		if ghost[i] == '\n' || ghost[i] == '\r' {
			break
		}
		if ghost[i] == '\t' {
			if cols + 4 > max_cols {
				break
			}
			strings.write_string(&b, "    ")
			cols += 4
			i += 1
			continue
		}
		_, w := utf8.decode_rune_in_string(ghost[i:])
		step := max(w, 1)
		if cols + 1 > max_cols {
			break
		}
		strings.write_string(&b, ghost[i : i + step])
		cols += 1
		i += step
	}
	return strings.to_string(b), cols
}

redraw_prompt_line :: proc(ed: ^LineEditor, prompt: string, show_ghost: bool = true) {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, "\r\x1b[K")
	strings.write_string(&b, prompt)
	line := editor_line(ed)

	if ed.use_color && !ed.cur_opts.disable_auto_edit {
		ma, mb, epos := find_matching_delimiter(line, ed.cursor, !ed.cur_opts.is_continuation)
		write_syntax_highlighted_line(&b, line, ma, mb, epos)
	} else {
		write_expanded_slice(&b, line)
	}

	back_cols := 0
	if ed.use_color && show_ghost && ed.cursor == len(ed.buf) {
		ghost := editor_find_autosuggestion(ed)
		if len(ghost) > 0 {
			avail := term_get_columns() - 1 - display_col_width(prompt) - display_col_width(line)
			gtext, gcols := clamp_ghost_to_columns(ghost, avail, context.temp_allocator)
			if gcols > 0 {
				strings.write_string(&b, "\x1b[2m")
				strings.write_string(&b, gtext)
				strings.write_string(&b, "\x1b[0m")
				back_cols += gcols
			}
		}
	}

	if ed.cursor < len(ed.buf) {
		back_cols += display_col_width(line[ed.cursor:])
	}
	if back_cols > 0 {
		fmt.sbprintf(&b, "\x1b[%dD", back_cols)
	}
	fmt.print(strings.to_string(b))
}

print_completion_menu :: proc(ed: ^LineEditor, cands: []ReplCompletionCandidate) {
	if len(cands) == 0 {
		return
	}
	fmt.print("\r\n")
	term_w := max(term_get_columns(), 40)

	// Detailed single-column view when <= 10 candidates have rich type details
	has_details := false
	for c in cands {
		if len(c.detail) > 0 {
			has_details = true
			break
		}
	}
	if has_details && len(cands) <= 10 {
		max_lbl := 0
		for c in cands {
			lbl := c.display if len(c.display) > 0 else c.insert_text
			max_lbl = max(max_lbl, len(lbl))
		}
		for c in cands {
			lbl := c.display if len(c.display) > 0 else c.insert_text
			pad := strings.repeat(" ", max(1, max_lbl - len(lbl) + 2), context.temp_allocator)
			if len(c.detail) > 0 {
				if ed.use_color {
					fmt.printf("  \x1b[1;36m%s\x1b[0m%s\x1b[2m%s\x1b[0m\r\n", lbl, pad, c.detail)
				} else {
					fmt.printf("  %s%s%s\r\n", lbl, pad, c.detail)
				}
			} else {
				fmt.printf("  %s\r\n", lbl)
			}
		}
		return
	}

	// Compact multi-column grid
	limit := min(len(cands), 80)
	max_w := 0
	for c in cands[:limit] {
		lbl := c.display if len(c.display) > 0 else c.insert_text
		max_w = max(max_w, len(lbl))
	}
	col_w := min(max_w + 3, term_w)
	num_cols := max(1, (term_w - 2) / max(col_w, 1))
	num_rows := (limit + num_cols - 1) / num_cols

	for r := 0; r < num_rows; r += 1 {
		b := strings.builder_make(context.temp_allocator)
		strings.write_string(&b, "  ")
		for col := 0; col < num_cols; col += 1 {
			idx := col * num_rows + r
			if idx >= limit {
				continue
			}
			lbl := cands[idx].display if len(cands[idx].display) > 0 else cands[idx].insert_text
			if ed.use_color {
				strings.write_string(&b, "\x1b[36m")
				strings.write_string(&b, lbl)
				strings.write_string(&b, "\x1b[0m")
			} else {
				strings.write_string(&b, lbl)
			}
			if col + 1 < num_cols && col_w > len(lbl) {
				strings.write_string(&b, strings.repeat(" ", col_w - len(lbl), context.temp_allocator))
			}
		}
		fmt.printf("%s\r\n", strings.to_string(b))
	}
	if len(cands) > limit {
		fmt.printf("  ... (%d more matches)\r\n", len(cands) - limit)
	}
}

read_raw_byte :: proc() -> (u8, bool) {
	b: [1]u8
	n, err := os.read(os.stdin, b[:])
	if n <= 0 || err != nil {
		return 0, false
	}
	return b[0], true
}

read_key_event :: proc(utf8_out: ^[4]u8) -> (action: KeyAction, utf8_len: int, ok: bool) {
	b0, ok0 := read_raw_byte()
	if !ok0 {
		return .EofOrDelete, 0, false
	}

	switch b0 {
	case 1:  return .Home, 0, true           // Ctrl+A
	case 2:  return .Left, 0, true           // Ctrl+B
	case 3:  return .Interrupt, 0, true      // Ctrl+C
	case 4:  return .EofOrDelete, 0, true    // Ctrl+D
	case 5:  return .End, 0, true            // Ctrl+E
	case 6:  return .Right, 0, true          // Ctrl+F
	case 8, 127: return .Backspace, 0, true  // Ctrl+H / Backspace
	case 9:  return .Tab, 0, true            // Tab
	case 10, 13: return .Enter, 0, true      // LF / CR
	case 11: return .KillToEnd, 0, true      // Ctrl+K
	case 12: return .ClearScreen, 0, true    // Ctrl+L
	case 14: return .Down, 0, true           // Ctrl+N
	case 16: return .Up, 0, true             // Ctrl+P
	case 18: return .ReverseSearch, 0, true  // Ctrl+R
	case 20: return .Transpose, 0, true      // Ctrl+T
	case 21: return .KillToStart, 0, true    // Ctrl+U
	case 23: return .DeleteWordBack, 0, true // Ctrl+W
	case 27: // ESC sequence
		b1, ok1 := read_raw_byte()
		if !ok1 {
			return .None, 0, true
		}
		if b1 == '[' {
			seq: [12]u8
			slen := 0
			for slen < len(seq) {
				bx, okx := read_raw_byte()
				if !okx do break
				seq[slen] = bx
				slen += 1
				if (bx >= 'A' && bx <= 'Z') || (bx >= 'a' && bx <= 'z') || bx == '~' {
					break
				}
			}
			s := string(seq[:slen])
			switch s {
			case "A": return .Up, 0, true
			case "B": return .Down, 0, true
			case "C": return .Right, 0, true
			case "D": return .Left, 0, true
			case "Z": return .BackTab, 0, true
			case "200~": return .PasteStart, 0, true
			case "H", "1~", "7~": return .Home, 0, true
			case "F", "4~", "8~": return .End, 0, true
			case "3~": return .Delete, 0, true
			case "5~": return .PrefixUp, 0, true
			case "6~": return .PrefixDown, 0, true
			case "1;5C", "5C", "1;3C": return .WordRight, 0, true
			case "1;5D", "5D", "1;3D": return .WordLeft, 0, true
			case "3;5~", "3;3~": return .DeleteWordForward, 0, true
			}
			return .None, 0, true
		} else if b1 == 'O' {
			b2, ok2 := read_raw_byte()
			if !ok2 do return .None, 0, true
			switch b2 {
			case 'A': return .Up, 0, true
			case 'B': return .Down, 0, true
			case 'C': return .Right, 0, true
			case 'D': return .Left, 0, true
			case 'H': return .Home, 0, true
			case 'F': return .End, 0, true
			}
			return .None, 0, true
		} else {
			// Alt+<key>
			switch b1 {
			case 10, 13:   return .ForceContinueEnter, 0, true
			case 'b', 'B': return .WordLeft, 0, true
			case 'f', 'F': return .WordRight, 0, true
			case 'd', 'D': return .DeleteWordForward, 0, true
			case 'p', 'P': return .PrefixUp, 0, true
			case 'n', 'N': return .PrefixDown, 0, true
			case 127, 8:   return .DeleteWordBack, 0, true
			}
			return .None, 0, true
		}
	}

	if b0 < 32 {
		return .None, 0, true
	}

	// Printable ASCII or multi-byte UTF-8 sequence
	utf8_out[0] = b0
	need := 1
	if (b0 & 0xE0) == 0xC0 {
		need = 2
	} else if (b0 & 0xF0) == 0xE0 {
		need = 3
	} else if (b0 & 0xF8) == 0xF0 {
		need = 4
	}
	for k := 1; k < need; k += 1 {
		bk, okk := read_raw_byte()
		if !okk {
			return .Char, k, true
		}
		utf8_out[k] = bk
	}
	return .Char, need, true
}

run_interactive_reverse_search :: proc(ed: ^LineEditor, orig_prompt: string) -> (submit_immediately: bool, cancelled: bool) {
	query := make([dynamic]u8, 0, 64, context.temp_allocator)
	orig_line := strings.clone(editor_line(ed), context.temp_allocator)
	search_from := len(ed.history) - 1
	matched_idx := -1
	matched_text := orig_line

	render_search :: proc(ed: ^LineEditor, q: string, matched: string, has_hit: bool) {
		lbl := "reverse-i-search" if (len(q) == 0 || has_hit) else "failing reverse-i-search"
		b := strings.builder_make(context.temp_allocator)
		strings.write_string(&b, "\r\x1b[K")
		if ed.use_color {
			fmt.sbprintf(&b, "\x1b[2m(%s)\x1b[0m'\x1b[1;33m%s\x1b[0m': %s", lbl, q, matched)
		} else {
			fmt.sbprintf(&b, "(%s)'%s': %s", lbl, q, matched)
		}
		fmt.print(strings.to_string(b))
	}

	if idx, ok := editor_find_reverse_history(ed, "", search_from); ok {
		matched_idx = idx
		matched_text = ed.history[idx]
	}
	render_search(ed, "", matched_text, matched_idx >= 0)

	char_buf: [4]u8
	for {
		act, ulen, ok := read_key_event(&char_buf)
		if !ok {
			editor_set_line(ed, orig_line)
			redraw_prompt_line(ed, orig_prompt)
			return false, true
		}
		switch act {
		case .Char:
			append(&query, ..char_buf[:ulen])
			from := matched_idx if matched_idx >= 0 else len(ed.history) - 1
			if idx, hit := editor_find_reverse_history(ed, string(query[:]), from); hit {
				matched_idx = idx
				matched_text = ed.history[idx]
			} else {
				matched_idx = -1
			}
			render_search(ed, string(query[:]), matched_text, matched_idx >= 0)
		case .Backspace:
			if len(query) > 0 {
				prev := prev_utf8_boundary(query[:], len(query))
				resize(&query, prev)
			}
			if idx, hit := editor_find_reverse_history(ed, string(query[:]), len(ed.history) - 1); hit {
				matched_idx = idx
				matched_text = ed.history[idx]
			} else {
				matched_idx = -1
				matched_text = orig_line
			}
			render_search(ed, string(query[:]), matched_text, matched_idx >= 0)
		case .ReverseSearch:
			next_from := (matched_idx - 1) if matched_idx > 0 else (len(ed.history) - 1)
			if next_from >= 0 {
				if idx, hit := editor_find_reverse_history(ed, string(query[:]), next_from); hit {
					matched_idx = idx
					matched_text = ed.history[idx]
				}
			}
			render_search(ed, string(query[:]), matched_text, matched_idx >= 0)
		case .Enter, .ForceContinueEnter:
			editor_set_line(ed, matched_text)
			redraw_prompt_line(ed, orig_prompt, false)
			return true, false
		case .Interrupt:
			editor_set_line(ed, orig_line)
			redraw_prompt_line(ed, orig_prompt)
			return false, true
		case .Left, .Right, .Home, .End, .Tab, .BackTab, .PasteStart, .None, .Up, .Down, .PrefixUp, .PrefixDown,
		     .WordLeft, .WordRight, .Delete, .DeleteWordBack, .DeleteWordForward,
		     .KillToStart, .KillToEnd, .Transpose, .ClearScreen, .EofOrDelete:
			editor_set_line(ed, matched_text)
			redraw_prompt_line(ed, orig_prompt)
			return false, false
		}
	}
}

read_bracketed_paste_payload :: proc(alloc: mem.Allocator) -> string {
	buf := make([dynamic]u8, 0, 256, alloc)
	for {
		bx, ok := read_raw_byte()
		if !ok {
			break
		}
		append(&buf, bx)
		n := len(buf)
		if n >= 6 &&
		   buf[n - 6] == 0x1b && buf[n - 5] == '[' &&
		   buf[n - 4] == '2' && buf[n - 3] == '0' && buf[n - 2] == '1' && buf[n - 1] == '~' {
			return string(buf[:n - 6])
		}
	}
	return string(buf[:])
}

// Cooked-stdin fallback reader when `stdin` is piped or not a TTY.
read_cooked_stdin_line :: proc(ed: ^LineEditor) -> (string, LineReadStatus) {
	clear(&ed.buf)
	b: [1]u8
	for {
		n, err := os.read(os.stdin, b[:])
		if n <= 0 || err != nil {
			if len(ed.buf) == 0 {
				return "", .Eof
			}
			break
		}
		ch := b[0]
		if ch == '\n' {
			break
		}
		if ch != '\r' {
			append(&ed.buf, ch)
		}
	}
	return editor_line(ed), .Line
}

// Reads one line interactively (enabling raw mode & bracketed paste only during prompt editing so user code runs in normal cooked mode).
editor_read_line :: proc(ed: ^LineEditor, prompt: string, is_continuation: bool, opts_override: Maybe(LineReadOptions) = nil) -> (line: string, status: LineReadStatus) {
	opts := opts_override.? or_else default_line_read_options(is_continuation)

	if queued, has_queued := editor_pop_pending_paste_line(ed, context.temp_allocator); has_queued {
		editor_reset_line(ed)
		ed.cur_opts = opts
		editor_set_line(ed, queued)
		if term_stdout_is_tty() {
			redraw_prompt_line(ed, prompt, false)
			fmt.print("\r\n")
		}
		return editor_line(ed), .PastedLine
	}

	if !term_stdin_is_tty() {
		editor_reset_line(ed)
		fmt.print(prompt)
		return read_cooked_stdin_line(ed)
	}

	editor_prepare_line(ed, opts)

	raw_state: TermRawState
	if !term_enable_raw(&raw_state) {
		editor_reset_line(ed)
		fmt.print(prompt)
		return read_cooked_stdin_line(ed)
	}
	defer term_disable_raw(&raw_state)

	bp_active := term_stdout_is_tty()
	if bp_active {
		fmt.print("\x1b[?2004h")
	}
	defer if bp_active {
		fmt.print("\x1b[?2004l")
	}

	redraw_prompt_line(ed, prompt)

	char_buf: [4]u8
	for {
		act, ulen, ok := read_key_event(&char_buf)
		if !ok {
			if len(ed.buf) == 0 {
				fmt.print("\r\n")
				return "", .Eof
			}
			redraw_prompt_line(ed, prompt, false)
			fmt.print("\r\n")
			return editor_line(ed), .Line
		}

		if act != .Tab {
			ed.last_was_tab = false
		}

		switch act {
		case .None:
			continue
		case .Char:
			editor_insert_char_with_smart_dedent(ed, char_buf[:ulen])
			redraw_prompt_line(ed, prompt)
		case .PasteStart:
			payload := read_bracketed_paste_payload(context.temp_allocator)
			submit_now := editor_ingest_bracketed_paste(ed, payload)
			if submit_now {
				ed.cursor = len(ed.buf)
				redraw_prompt_line(ed, prompt, false)
				fmt.print("\r\n")
				return editor_line(ed), .PastedLine
			}
			redraw_prompt_line(ed, prompt)
		case .Enter:
			_ = editor_apply_enter_smart_dedent(ed)
			ed.cursor = len(ed.buf)
			redraw_prompt_line(ed, prompt, false)
			fmt.print("\r\n")
			return editor_line(ed), .Line
		case .ForceContinueEnter:
			_ = editor_apply_enter_smart_dedent(ed)
			ed.cursor = len(ed.buf)
			redraw_prompt_line(ed, prompt, false)
			fmt.print("\r\n")
			return editor_line(ed), .LineForceContinue
		case .Interrupt:
			fmt.print("^C\r\n")
			editor_clear_pending_paste(ed)
			editor_reset_line(ed)
			return "", .Interrupt
		case .EofOrDelete:
			if len(ed.buf) == 0 || (ed.auto_indented && is_only_leading_whitespace(ed.buf[:], len(ed.buf))) {
				editor_reset_line(ed)
				redraw_prompt_line(ed, prompt, false)
				fmt.print("\r\n")
				return "", .Eof
			}
			if editor_delete_char(ed) {
				redraw_prompt_line(ed, prompt)
			}
		case .Backspace:
			if editor_backspace(ed) {
				redraw_prompt_line(ed, prompt)
			}
		case .Delete:
			if editor_delete_char(ed) {
				redraw_prompt_line(ed, prompt)
			}
		case .Left:
			if editor_move_left(ed) {
				redraw_prompt_line(ed, prompt)
			}
		case .Right:
			if ed.cursor == len(ed.buf) && editor_accept_autosuggestion(ed, false) {
				redraw_prompt_line(ed, prompt)
			} else if editor_move_right(ed) {
				redraw_prompt_line(ed, prompt)
			}
		case .Home:
			ed.auto_indented = false
			editor_move_home(ed)
			redraw_prompt_line(ed, prompt)
		case .End:
			if ed.cursor == len(ed.buf) {
				_ = editor_accept_autosuggestion(ed, false)
			} else {
				editor_move_end(ed)
			}
			redraw_prompt_line(ed, prompt)
		case .WordLeft:
			editor_move_word_left(ed)
			redraw_prompt_line(ed, prompt)
		case .WordRight:
			if ed.cursor == len(ed.buf) && editor_accept_autosuggestion(ed, true) {
				redraw_prompt_line(ed, prompt)
			} else {
				editor_move_word_right(ed)
				redraw_prompt_line(ed, prompt)
			}
		case .DeleteWordBack:
			ed.auto_indented = false
			if editor_delete_word_back(ed) {
				redraw_prompt_line(ed, prompt)
			}
		case .DeleteWordForward:
			if editor_delete_word_forward(ed) {
				redraw_prompt_line(ed, prompt)
			}
		case .KillToStart:
			ed.auto_indented = false
			editor_kill_to_start(ed)
			redraw_prompt_line(ed, prompt)
		case .KillToEnd:
			editor_kill_to_end(ed)
			redraw_prompt_line(ed, prompt)
		case .Transpose:
			editor_transpose(ed)
			redraw_prompt_line(ed, prompt)
		case .ClearScreen:
			fmt.print("\x1b[H\x1b[2J")
			redraw_prompt_line(ed, prompt)
		case .Up:
			if editor_history_prev(ed) {
				ed.auto_indented = false
				redraw_prompt_line(ed, prompt)
			}
		case .Down:
			if editor_history_next(ed) {
				ed.auto_indented = false
				redraw_prompt_line(ed, prompt)
			}
		case .PrefixUp:
			if editor_history_prefix_prev(ed) {
				ed.auto_indented = false
				redraw_prompt_line(ed, prompt)
			}
		case .PrefixDown:
			if editor_history_prefix_next(ed) {
				ed.auto_indented = false
				redraw_prompt_line(ed, prompt)
			}
		case .ReverseSearch:
			submit_now, _ := run_interactive_reverse_search(ed, prompt)
			if submit_now {
				ed.cursor = len(ed.buf)
				redraw_prompt_line(ed, prompt, false)
				fmt.print("\r\n")
				return editor_line(ed), .Line
			}
		case .BackTab:
			if editor_dedent_line(ed) {
				redraw_prompt_line(ed, prompt)
			}
		case .Tab:
			changed, menu := editor_apply_tab_completion(ed, opts.is_continuation, context.temp_allocator)
			if len(menu) > 1 {
				print_completion_menu(ed, menu)
			}
			if changed || len(menu) > 1 {
				redraw_prompt_line(ed, prompt)
			}
		}
	}
}
