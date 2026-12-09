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
	Interrupt,
	Eof,
}

KeyAction :: enum {
	None,
	Char,
	Enter,
	Tab,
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

LineEditor :: struct {
	buf:               [dynamic]u8,
	cursor:            int,
	history:           [dynamic]string,
	history_idx:       int,
	saved_draft:       string,
	has_saved_draft:   bool,
	history_path:      string,
	last_was_tab:      bool,
	use_color:         bool,
	complete_fn:       ReplCompleteProc,
	complete_ctx:      rawptr,
}

init_line_editor :: proc(ed: ^LineEditor, history_path: string = "") {
	ed^ = LineEditor {
		buf          = make([dynamic]u8, 0, 256),
		history      = make([dynamic]string, 0, 64),
		history_idx  = 0,
		use_color    = term_colors_enabled(),
	}
	if len(history_path) > 0 {
		ed.history_path = strings.clone(history_path)
	}
}

destroy_line_editor :: proc(ed: ^LineEditor) {
	delete(ed.buf)
	for h in ed.history {
		delete(h)
	}
	delete(ed.history)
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
	editor_clear_draft(ed)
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
	prev := prev_utf8_boundary(ed.buf[:], ed.cursor)
	editor_delete_range(ed, prev, ed.cursor)
	return true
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
	if allow_leading_indent && is_only_leading_whitespace(ed.buf[:], ed.cursor) {
		editor_insert_str(ed, "    ")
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
// ANSI Terminal Rendering & VT100 Keystroke Reader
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

redraw_prompt_line :: proc(ed: ^LineEditor, prompt: string) {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, "\r\x1b[K")
	strings.write_string(&b, prompt)
	line := editor_line(ed)
	for i := 0; i < len(line); i += 1 {
		if line[i] == '\t' {
			strings.write_string(&b, "    ")
		} else {
			strings.write_byte(&b, line[i])
		}
	}
	if ed.cursor < len(ed.buf) {
		tail_cols := display_col_width(line[ed.cursor:])
		if tail_cols > 0 {
			fmt.sbprintf(&b, "\x1b[%dD", tail_cols)
		}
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
		case .Enter:
			editor_set_line(ed, matched_text)
			redraw_prompt_line(ed, orig_prompt)
			return true, false
		case .Interrupt:
			editor_set_line(ed, orig_line)
			redraw_prompt_line(ed, orig_prompt)
			return false, true
		case .Left, .Right, .Home, .End, .Tab, .None, .Up, .Down, .PrefixUp, .PrefixDown,
		     .WordLeft, .WordRight, .Delete, .DeleteWordBack, .DeleteWordForward,
		     .KillToStart, .KillToEnd, .Transpose, .ClearScreen, .EofOrDelete:
			editor_set_line(ed, matched_text)
			redraw_prompt_line(ed, orig_prompt)
			return false, false
		}
	}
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

// Reads one line interactively (enabling raw mode only during prompt editing so user code runs in normal cooked mode).
editor_read_line :: proc(ed: ^LineEditor, prompt: string, is_continuation: bool) -> (line: string, status: LineReadStatus) {
	editor_reset_line(ed)

	if !term_stdin_is_tty() {
		fmt.print(prompt)
		return read_cooked_stdin_line(ed)
	}

	raw_state: TermRawState
	if !term_enable_raw(&raw_state) {
		fmt.print(prompt)
		return read_cooked_stdin_line(ed)
	}
	defer term_disable_raw(&raw_state)

	redraw_prompt_line(ed, prompt)

	char_buf: [4]u8
	for {
		act, ulen, ok := read_key_event(&char_buf)
		if !ok {
			if len(ed.buf) == 0 {
				fmt.print("\r\n")
				return "", .Eof
			}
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
			editor_insert_bytes(ed, char_buf[:ulen])
			redraw_prompt_line(ed, prompt)
		case .Enter:
			ed.cursor = len(ed.buf)
			redraw_prompt_line(ed, prompt)
			fmt.print("\r\n")
			return editor_line(ed), .Line
		case .Interrupt:
			fmt.print("^C\r\n")
			editor_reset_line(ed)
			return "", .Interrupt
		case .EofOrDelete:
			if len(ed.buf) == 0 {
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
			if editor_move_right(ed) {
				redraw_prompt_line(ed, prompt)
			}
		case .Home:
			editor_move_home(ed)
			redraw_prompt_line(ed, prompt)
		case .End:
			editor_move_end(ed)
			redraw_prompt_line(ed, prompt)
		case .WordLeft:
			editor_move_word_left(ed)
			redraw_prompt_line(ed, prompt)
		case .WordRight:
			editor_move_word_right(ed)
			redraw_prompt_line(ed, prompt)
		case .DeleteWordBack:
			if editor_delete_word_back(ed) {
				redraw_prompt_line(ed, prompt)
			}
		case .DeleteWordForward:
			if editor_delete_word_forward(ed) {
				redraw_prompt_line(ed, prompt)
			}
		case .KillToStart:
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
				redraw_prompt_line(ed, prompt)
			}
		case .Down:
			if editor_history_next(ed) {
				redraw_prompt_line(ed, prompt)
			}
		case .PrefixUp:
			if editor_history_prefix_prev(ed) {
				redraw_prompt_line(ed, prompt)
			}
		case .PrefixDown:
			if editor_history_prefix_next(ed) {
				redraw_prompt_line(ed, prompt)
			}
		case .ReverseSearch:
			submit_now, _ := run_interactive_reverse_search(ed, prompt)
			if submit_now {
				ed.cursor = len(ed.buf)
				redraw_prompt_line(ed, prompt)
				fmt.print("\r\n")
				return editor_line(ed), .Line
			}
		case .Tab:
			changed, menu := editor_apply_tab_completion(ed, is_continuation, context.temp_allocator)
			if len(menu) > 1 {
				print_completion_menu(ed, menu)
			}
			if changed || len(menu) > 1 {
				redraw_prompt_line(ed, prompt)
			}
		}
	}
}
