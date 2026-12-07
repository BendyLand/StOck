package compile

import "core:mem"
import "core:strings"
import "core:unicode/utf8"

import "../ast"

// ============================================================================
// Per-File Line Offset & UTF-16 Coordinate Mapper
// ============================================================================

LspPos :: struct {
	line:      int, // 0-based line index
	character: int, // 0-based UTF-16 code unit offset within line
}

LspRange :: struct {
	start: LspPos,
	end:   LspPos,
}

LineIndex :: struct {
	source:      string,
	line_starts: []int,
}

build_line_index :: proc(source: string, arena: mem.Allocator) -> LineIndex {
	starts := make([dynamic]int, 0, max(len(source) / 32, 8), arena)
	append(&starts, 0)
	for i := 0; i < len(source); i += 1 {
		if source[i] == '\n' {
			append(&starts, i + 1)
		}
	}
	return LineIndex{
		source      = source,
		line_starts = starts[:],
	}
}

line_bounds :: proc(li: LineIndex, line_0based: int) -> (start_byte: int, end_byte: int) {
	if len(li.line_starts) == 0 {
		return 0, 0
	}
	line := clamp(line_0based, 0, len(li.line_starts) - 1)
	start_byte = li.line_starts[line]
	end_byte = li.line_starts[line + 1] if line + 1 < len(li.line_starts) else len(li.source)
	for end_byte > start_byte && (li.source[end_byte - 1] == '\n' || li.source[end_byte - 1] == '\r') {
		end_byte -= 1
	}
	return start_byte, end_byte
}

byte_offset_to_line :: proc(li: LineIndex, byte_off: int) -> int {
	if len(li.line_starts) <= 1 {
		return 0
	}
	off := clamp(byte_off, 0, len(li.source))
	lo := 0
	hi := len(li.line_starts) - 1
	for lo < hi {
		mid := lo + (hi - lo + 1) / 2
		if li.line_starts[mid] <= off {
			lo = mid
		} else {
			hi = mid - 1
		}
	}
	return lo
}

byte_offset_to_lsp_pos :: proc(li: LineIndex, byte_off: int) -> LspPos {
	if len(li.line_starts) == 0 {
		return LspPos{0, 0}
	}
	off := clamp(byte_off, 0, len(li.source))
	line := byte_offset_to_line(li, off)
	lstart, lend := line_bounds(li, line)
	target := min(off, lend)

	u16_col := 0
	cur := lstart
	for cur < target {
		r, width := utf8.decode_rune_in_string(li.source[cur:target])
		if width <= 0 {
			cur += 1
			u16_col += 1
			continue
		}
		u16_col += 2 if r >= 0x10000 else 1
		cur += width
	}
	return LspPos{line = line, character = u16_col}
}

byte_span_to_lsp_range :: proc(li: LineIndex, span: ast.ByteSpan) -> LspRange {
	s := max(span.start, 0)
	e := max(span.end, s)
	return LspRange{
		start = byte_offset_to_lsp_pos(li, s),
		end   = byte_offset_to_lsp_pos(li, e),
	}
}

lsp_pos_to_byte_offset :: proc(li: LineIndex, pos: LspPos) -> int {
	if len(li.line_starts) == 0 {
		return 0
	}
	if pos.line < 0 {
		return 0
	}
	if pos.line >= len(li.line_starts) {
		return len(li.source)
	}
	lstart, lend := line_bounds(li, pos.line)
	if pos.character <= 0 {
		return lstart
	}
	u16_col := 0
	cur := lstart
	for cur < lend && u16_col < pos.character {
		r, width := utf8.decode_rune_in_string(li.source[cur:lend])
		if width <= 0 {
			cur += 1
			u16_col += 1
			continue
		}
		step := 2 if r >= 0x10000 else 1
		if u16_col + step > pos.character {
			break
		}
		u16_col += step
		cur += width
	}
	return cur
}

// Converts 1-based `(line, visual_col)` (where leading `\t` counts as 4 columns in the lexer)
// into a raw byte offset in `li.source`.
visual_line_col_to_byte_offset :: proc(li: LineIndex, line_1based: int, visual_col_1based: int) -> int {
	line0 := max(line_1based - 1, 0)
	lstart, lend := line_bounds(li, line0)
	if visual_col_1based <= 1 {
		return lstart
	}
	vcol := 1
	leading := true
	cur := lstart
	for cur < lend && vcol < visual_col_1based {
		ch := li.source[cur]
		if leading && ch == '\t' {
			if vcol + 4 > visual_col_1based {
				break
			}
			vcol += 4
			cur += 1
			continue
		}
		if ch != ' ' {
			leading = false
		}
		_, width := utf8.decode_rune_in_string(li.source[cur:lend])
		step_w := max(width, 1)
		vcol += 1
		cur += step_w
	}
	return cur
}

// Extracts contiguous leading `//` or `///` doc comments immediately above the declaration
// starting at `decl_start_byte` (skipping `@...` annotation lines).
extract_leading_doc_comment :: proc(li: LineIndex, decl_start_byte: int, arena: mem.Allocator) -> string {
	if len(li.line_starts) == 0 || decl_start_byte < 0 {
		return ""
	}
	line := byte_offset_to_line(li, decl_start_byte)
	comment_lines := make([dynamic]string, 0, 4, context.temp_allocator)

	for prev := line - 1; prev >= 0; prev -= 1 {
		ls, le := line_bounds(li, prev)
		trimmed := strings.trim_space(li.source[ls:le])
		if len(trimmed) == 0 {
			break
		}
		if len(comment_lines) == 0 && strings.has_prefix(trimmed, "@") {
			continue
		}
		if strings.has_prefix(trimmed, "///") {
			body := trimmed[3:]
			if len(body) > 0 && body[0] == ' ' do body = body[1:]
			append(&comment_lines, body)
		} else if strings.has_prefix(trimmed, "//") {
			body := trimmed[2:]
			if len(body) > 0 && body[0] == ' ' do body = body[1:]
			append(&comment_lines, body)
		} else {
			break
		}
	}

	if len(comment_lines) == 0 {
		return ""
	}
	b := strings.builder_make(arena)
	for idx := len(comment_lines) - 1; idx >= 0; idx -= 1 {
		if idx < len(comment_lines) - 1 {
			strings.write_byte(&b, '\n')
		}
		strings.write_string(&b, comment_lines[idx])
	}
	return strings.to_string(b)
}
