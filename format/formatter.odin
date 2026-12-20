package format

import "base:builtin"
import "core:fmt"
import "core:mem"
import "core:mem/virtual"
import "core:os"
import "core:slice"
import "core:strings"

import "../ast"
import "../parser"
import tok "../tokens"
import "../utils"

// ============================================================================
// Canonical, Comment-Preserving StOck Source Formatter (`stock fmt` & LSP)
// ============================================================================

FormatOptions :: struct {
	use_spaces: bool, // false (default) = canonical tab indentation; true = spaces (`tab_size` per level)
	tab_size:   int,  // spaces per indent level when `use_spaces == true` (default 4)
}

FmtItemKind :: enum {
	Word,
	Punct,
	LineComment,
	BlockComment,
}

FmtItem :: struct {
	kind:     FmtItemKind,
	tok_kind: tok.TokenKind,
	text:     string,
}

FmtLine :: struct {
	orig_indent: int, // visual leading column (`\t` = 4, `' '` = 1)
	is_blank:    bool,
	items:       [dynamic]FmtItem,
}

FmtRegion :: struct {
	kind:         tok.RegionKind,
	orig_indent:  int,
	opener_level: int,
	out_level:    int,
}

peek_ch :: #force_inline proc(s: string, idx: int) -> u8 {
	if idx < 0 || idx >= len(s) do return 0
	return s[idx]
}

is_alpha_ch :: #force_inline proc(c: u8) -> bool {
	return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c == '_'
}

is_digit_ch :: #force_inline proc(c: u8) -> bool {
	return c >= '0' && c <= '9'
}

is_hex_ch :: #force_inline proc(c: u8) -> bool {
	return is_digit_ch(c) || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F')
}

is_alnum_ch :: #force_inline proc(c: u8) -> bool {
	return is_alpha_ch(c) || is_digit_ch(c)
}

scan_interp_braces :: proc(src: string, pos: ^int) {
	depth := 1
	for pos^ < len(src) && depth > 0 {
		c := src[pos^]
		if c == '/' && peek_ch(src, pos^ + 1) == '/' {
			pos^ += 2
			for pos^ < len(src) && src[pos^] != '\n' {
				pos^ += 1
			}
			continue
		}
		if c == '/' && peek_ch(src, pos^ + 1) == '*' {
			pos^ += 2
			bdepth := 1
			for pos^ < len(src) && bdepth > 0 {
				if src[pos^] == '/' && peek_ch(src, pos^ + 1) == '*' {
					bdepth += 1
					pos^ += 2
				} else if src[pos^] == '*' && peek_ch(src, pos^ + 1) == '/' {
					bdepth -= 1
					pos^ += 2
				} else {
					pos^ += 1
				}
			}
			continue
		}
		if c == '\'' {
			pos^ += 1
			for pos^ < len(src) && src[pos^] != '\'' {
				if src[pos^] == '\\' && pos^ + 1 < len(src) {
					pos^ += 2
				} else {
					pos^ += 1
				}
			}
			if pos^ < len(src) do pos^ += 1
			continue
		}
		if c == '"' || (c == 's' && peek_ch(src, pos^ + 1) == '"' && (pos^ == 0 || !is_alnum_ch(src[pos^ - 1]))) {
			is_s := c == 's'
			if is_s do pos^ += 1
			if peek_ch(src, pos^) == '"' && peek_ch(src, pos^ + 1) == '"' && peek_ch(src, pos^ + 2) == '"' {
				pos^ += 3
				for pos^ < len(src) {
					if is_s && src[pos^] == '$' && peek_ch(src, pos^ + 1) == '{' {
						pos^ += 2
						scan_interp_braces(src, pos)
						continue
					}
					if src[pos^] == '"' && peek_ch(src, pos^ + 1) == '"' && peek_ch(src, pos^ + 2) == '"' {
						for peek_ch(src, pos^ + 3) == '"' {
							pos^ += 1
						}
						pos^ += 3
						break
					}
					pos^ += 1
				}
				continue
			}
			pos^ += 1
			for pos^ < len(src) && src[pos^] != '"' {
				if src[pos^] == '\\' && pos^ + 1 < len(src) {
					pos^ += 2
					continue
				}
				if is_s && src[pos^] == '$' && peek_ch(src, pos^ + 1) == '{' {
					pos^ += 2
					scan_interp_braces(src, pos)
					continue
				}
				pos^ += 1
			}
			if pos^ < len(src) do pos^ += 1
			continue
		}
		if c == '{' {
			depth += 1
			pos^ += 1
			continue
		}
		if c == '}' {
			depth -= 1
			pos^ += 1
			continue
		}
		pos^ += 1
	}
}

normalize_crlf :: proc(raw: string, alloc: mem.Allocator) -> string {
	if !strings.contains_rune(raw, '\r') {
		return raw
	}
	b := strings.builder_make(alloc)
	for i := 0; i < len(raw); i += 1 {
		if raw[i] == '\r' {
			if i + 1 < len(raw) && raw[i + 1] == '\n' {
				continue
			}
			strings.write_byte(&b, '\n')
		} else {
			strings.write_byte(&b, raw[i])
		}
	}
	return strings.to_string(b)
}

scan_surface_lines :: proc(
	src: string,
	alloc: mem.Allocator,
) -> (
	shebang: string,
	lines: []FmtLine,
) {
	pos := 0
	if len(src) >= 3 && src[0] == 0xEF && src[1] == 0xBB && src[2] == 0xBF {
		pos = 3
	}
	if pos + 1 < len(src) && src[pos] == '#' && src[pos + 1] == '!' {
		sb_start := pos
		for pos < len(src) && src[pos] != '\n' {
			pos += 1
		}
		shebang = strings.trim_right(src[sb_start:pos], " \t\r")
		if pos < len(src) && src[pos] == '\n' {
			pos += 1
		}
	}

	out := make([dynamic]FmtLine, 0, 64, alloc)

	for pos < len(src) {
		// Measure leading horizontal whitespace at start of physical line
		col_indent := 0
		for pos < len(src) {
			if src[pos] == ' ' {
				col_indent += 1
				pos += 1
			} else if src[pos] == '\t' {
				col_indent += 4
				pos += 1
			} else {
				break
			}
		}

		if pos >= len(src) {
			break
		}
		if src[pos] == '\n' {
			append(&out, FmtLine{orig_indent = 0, is_blank = true})
			pos += 1
			continue
		}

		fl := FmtLine {
			orig_indent = col_indent,
			is_blank    = false,
			items       = make([dynamic]FmtItem, 0, 8, alloc),
		}

		for pos < len(src) && src[pos] != '\n' {
			c := src[pos]
			if c == ' ' || c == '\t' {
				pos += 1
				continue
			}

			// Line comment `// ...`
			if c == '/' && peek_ch(src, pos + 1) == '/' {
				c_start := pos
				for pos < len(src) && src[pos] != '\n' {
					pos += 1
				}
				ctext := strings.trim_right(src[c_start:pos], " \t")
				append(&fl.items, FmtItem{kind = .LineComment, tok_kind = .Eof, text = ctext})
				break
			}

			// Nested block comment `/* ... */`
			if c == '/' && peek_ch(src, pos + 1) == '*' {
				c_start := pos
				pos += 2
				bdepth := 1
				for pos < len(src) && bdepth > 0 {
					if src[pos] == '/' && peek_ch(src, pos + 1) == '*' {
						bdepth += 1
						pos += 2
					} else if src[pos] == '*' && peek_ch(src, pos + 1) == '/' {
						bdepth -= 1
						pos += 2
					} else {
						pos += 1
					}
				}
				append(&fl.items, FmtItem{kind = .BlockComment, tok_kind = .Eof, text = src[c_start:pos]})
				continue
			}

			// Backtick identifier
			if c == '`' {
				t_start := pos
				pos += 1
				for pos < len(src) && src[pos] != '`' && src[pos] != '\n' {
					pos += 1
				}
				if pos < len(src) && src[pos] == '`' {
					pos += 1
				}
				append(&fl.items, FmtItem{kind = .Word, tok_kind = .Ident, text = src[t_start:pos]})
				continue
			}

			// Character literal
			if c == '\'' {
				t_start := pos
				pos += 1
				for pos < len(src) && src[pos] != '\'' && src[pos] != '\n' {
					if src[pos] == '\\' && pos + 1 < len(src) {
						pos += 2
					} else {
						pos += 1
					}
				}
				if pos < len(src) && src[pos] == '\'' {
					pos += 1
				}
				append(&fl.items, FmtItem{kind = .Word, tok_kind = .CharLit, text = src[t_start:pos]})
				continue
			}

			// String literal (`"..."` or `"""..."""`)
			if c == '"' {
				t_start := pos
				if peek_ch(src, pos + 1) == '"' && peek_ch(src, pos + 2) == '"' {
					pos += 3
					for pos < len(src) {
						if src[pos] == '"' && peek_ch(src, pos + 1) == '"' && peek_ch(src, pos + 2) == '"' {
							for peek_ch(src, pos + 3) == '"' {
								pos += 1
							}
							pos += 3
							break
						}
						pos += 1
					}
				} else {
					pos += 1
					for pos < len(src) && src[pos] != '"' {
						if src[pos] == '\\' && pos + 1 < len(src) {
							pos += 2
						} else {
							pos += 1
						}
					}
					if pos < len(src) && src[pos] == '"' {
						pos += 1
					}
				}
				append(&fl.items, FmtItem{kind = .Word, tok_kind = .StringLit, text = src[t_start:pos]})
				continue
			}

			// Identifier, keyword, or `s"..."` / `s"""..."""` interpolated string
			if is_alpha_ch(c) {
				t_start := pos
				pos += 1
				for is_alnum_ch(peek_ch(src, pos)) {
					pos += 1
				}
				word := src[t_start:pos]
				if word == "s" && peek_ch(src, pos) == '"' {
					if peek_ch(src, pos + 1) == '"' && peek_ch(src, pos + 2) == '"' {
						pos += 3
						for pos < len(src) {
							if src[pos] == '$' && peek_ch(src, pos + 1) == '$' {
								pos += 2
								continue
							}
							if src[pos] == '$' && peek_ch(src, pos + 1) == '{' {
								pos += 2
								scan_interp_braces(src, &pos)
								continue
							}
							if src[pos] == '"' && peek_ch(src, pos + 1) == '"' && peek_ch(src, pos + 2) == '"' {
								for peek_ch(src, pos + 3) == '"' {
									pos += 1
								}
								pos += 3
								break
							}
							pos += 1
						}
					} else {
						pos += 1
						for pos < len(src) && src[pos] != '"' {
							if src[pos] == '\\' && pos + 1 < len(src) {
								pos += 2
								continue
							}
							if src[pos] == '$' && peek_ch(src, pos + 1) == '$' {
								pos += 2
								continue
							}
							if src[pos] == '$' && peek_ch(src, pos + 1) == '{' {
								pos += 2
								scan_interp_braces(src, &pos)
								continue
							}
							pos += 1
						}
						if pos < len(src) && src[pos] == '"' {
							pos += 1
						}
					}
					append(&fl.items, FmtItem{kind = .Word, tok_kind = .StringLit, text = src[t_start:pos]})
					continue
				}
				append(&fl.items, FmtItem{kind = .Word, tok_kind = tok.keyword_or_ident(word), text = word})
				continue
			}

			// Numeric literal (int, hex, binary, float, scientific exponent, `u`/`L` suffix)
			if is_digit_ch(c) {
				t_start := pos
				pos += 1
				is_flt := false
				if c == '0' && (peek_ch(src, pos) == 'x' || peek_ch(src, pos) == 'X') {
					pos += 1
					for is_hex_ch(peek_ch(src, pos)) || peek_ch(src, pos) == '_' {
						pos += 1
					}
					if (peek_ch(src, pos) == 'u' || peek_ch(src, pos) == 'U') &&
					   (!is_alnum_ch(peek_ch(src, pos + 1)) || ((peek_ch(src, pos + 1) == 'L' || peek_ch(src, pos + 1) == 'l') && !is_alnum_ch(peek_ch(src, pos + 2)))) {
						pos += 1
					}
					if peek_ch(src, pos) == 'L' || peek_ch(src, pos) == 'l' {
						pos += 1
					}
				} else if c == '0' && (peek_ch(src, pos) == 'b' || peek_ch(src, pos) == 'B') {
					pos += 1
					for peek_ch(src, pos) == '0' || peek_ch(src, pos) == '1' || peek_ch(src, pos) == '_' {
						pos += 1
					}
					if (peek_ch(src, pos) == 'u' || peek_ch(src, pos) == 'U') &&
					   (!is_alnum_ch(peek_ch(src, pos + 1)) || ((peek_ch(src, pos + 1) == 'L' || peek_ch(src, pos + 1) == 'l') && !is_alnum_ch(peek_ch(src, pos + 2)))) {
						pos += 1
					}
					if peek_ch(src, pos) == 'L' || peek_ch(src, pos) == 'l' {
						pos += 1
					}
				} else if c == '0' && (peek_ch(src, pos) == 'o' || peek_ch(src, pos) == 'O') {
					pos += 1
					for (peek_ch(src, pos) >= '0' && peek_ch(src, pos) <= '7') || peek_ch(src, pos) == '_' {
						pos += 1
					}
					if (peek_ch(src, pos) == 'u' || peek_ch(src, pos) == 'U') &&
					   (!is_alnum_ch(peek_ch(src, pos + 1)) || ((peek_ch(src, pos + 1) == 'L' || peek_ch(src, pos + 1) == 'l') && !is_alnum_ch(peek_ch(src, pos + 2)))) {
						pos += 1
					}
					if peek_ch(src, pos) == 'L' || peek_ch(src, pos) == 'l' {
						pos += 1
					}
				} else {
					for is_digit_ch(peek_ch(src, pos)) || peek_ch(src, pos) == '_' {
						pos += 1
					}
					if peek_ch(src, pos) == '.' && is_digit_ch(peek_ch(src, pos + 1)) {
						is_flt = true
						pos += 1
						for is_digit_ch(peek_ch(src, pos)) || peek_ch(src, pos) == '_' {
							pos += 1
						}
					}
					if peek_ch(src, pos) == 'e' || peek_ch(src, pos) == 'E' {
						ne := peek_ch(src, pos + 1)
						if is_digit_ch(ne) || ((ne == '+' || ne == '-') && is_digit_ch(peek_ch(src, pos + 2))) {
							is_flt = true
							pos += 1
							if peek_ch(src, pos) == '+' || peek_ch(src, pos) == '-' {
								pos += 1
							}
							for is_digit_ch(peek_ch(src, pos)) || peek_ch(src, pos) == '_' {
								pos += 1
							}
						}
					}
					if !is_flt {
						if (peek_ch(src, pos) == 'u' || peek_ch(src, pos) == 'U') &&
						   (!is_alnum_ch(peek_ch(src, pos + 1)) || ((peek_ch(src, pos + 1) == 'L' || peek_ch(src, pos + 1) == 'l') && !is_alnum_ch(peek_ch(src, pos + 2)))) {
							pos += 1
						}
						if peek_ch(src, pos) == 'L' || peek_ch(src, pos) == 'l' {
							pos += 1
						}
					}
				}
				tk: tok.TokenKind = .FloatLit if is_flt else .IntLit
				append(&fl.items, FmtItem{kind = .Word, tok_kind = tk, text = src[t_start:pos]})
				continue
			}

			// Punctuation & operators (matching `tokens/tokens.odin` 1-for-1)
			t_start := pos
			pos += 1
			tk: tok.TokenKind = .Eof
			switch c {
			case '(': tk = .LParen
			case ')': tk = .RParen
			case '[': tk = .LBracket
			case ']': tk = .RBracket
			case '{': tk = .LBrace
			case '}': tk = .RBrace
			case ',': tk = .Comma
			case '.': tk = .Dot
			case ';': tk = .Semicolon
			case '@': tk = .At
			case '?': tk = .Question
			case ':':
				if peek_ch(src, pos) == ':' { pos += 1; tk = .ColonColon } else { tk = .Colon }
			case '+':
				if peek_ch(src, pos) == '=' { pos += 1; tk = .PlusEq } else if peek_ch(src, pos) == '+' { pos += 1; tk = .CustomOp } else { tk = .Plus }
			case '-':
				if peek_ch(src, pos) == '=' { pos += 1; tk = .MinusEq } else if peek_ch(src, pos) == '>' { pos += 1; tk = .RightArrow } else { tk = .Minus }
			case '*':
				if peek_ch(src, pos) == '=' { pos += 1; tk = .StarEq } else if peek_ch(src, pos) == '*' { pos += 1; tk = .CustomOp } else { tk = .Star }
			case '/':
				if peek_ch(src, pos) == '=' { pos += 1; tk = .SlashEq } else { tk = .Slash }
			case '%':
				if peek_ch(src, pos) == '=' { pos += 1; tk = .PercentEq } else { tk = .Percent }
			case '^':
				if peek_ch(src, pos) == '=' { pos += 1; tk = .CaretEq } else { tk = .Caret }
			case '~':
				if peek_ch(src, pos) == '>' { pos += 1; tk = .CustomOp } else { tk = .Tilde }
			case '=':
				if peek_ch(src, pos) == '=' { pos += 1; tk = .EqEq } else if peek_ch(src, pos) == '>' { pos += 1; tk = .FatArrow } else { tk = .Eq }
			case '!':
				if peek_ch(src, pos) == '=' { pos += 1; tk = .NotEq } else { tk = .Bang }
			case '<':
				if peek_ch(src, pos) == '<' {
					pos += 1
					if peek_ch(src, pos) == '=' { pos += 1; tk = .ShlEq } else { tk = .Shl }
				} else if peek_ch(src, pos) == '=' {
					pos += 1
					tk = .Le
				} else if peek_ch(src, pos) == ':' {
					pos += 1
					tk = .Subtype
				} else if peek_ch(src, pos) == '-' {
					pos += 1
					if peek_ch(src, pos) == '>' { pos += 1; tk = .CustomOp } else { tk = .LeftArrow }
				} else if peek_ch(src, pos) == '+' && peek_ch(src, pos + 1) == '>' {
					pos += 2
					tk = .CustomOp
				} else if peek_ch(src, pos) == '|' && peek_ch(src, pos + 1) == '>' {
					pos += 2
					tk = .CustomOp
				} else {
					tk = .Lt
				}
			case '>':
				if peek_ch(src, pos) == '>' {
					pos += 1
					if peek_ch(src, pos) == '>' {
						pos += 1
						if peek_ch(src, pos) == '=' { pos += 1; tk = .UShrEq } else { tk = .UShr }
					} else if peek_ch(src, pos) == '=' {
						pos += 1
						tk = .ShrEq
					} else {
						tk = .Shr
					}
				} else if peek_ch(src, pos) == '=' {
					pos += 1
					tk = .Ge
				} else {
					tk = .Gt
				}
			case '&':
				if peek_ch(src, pos) == '&' { pos += 1; tk = .AndAnd } else if peek_ch(src, pos) == '=' { pos += 1; tk = .AmpEq } else { tk = .Amp }
			case '|':
				if peek_ch(src, pos) == '|' { pos += 1; tk = .OrOr } else if peek_ch(src, pos) == '=' { pos += 1; tk = .PipeEq } else if peek_ch(src, pos) == '>' { pos += 1; tk = .CustomOp } else { tk = .Pipe }
			}
			append(&fl.items, FmtItem{kind = .Punct, tok_kind = tk, text = src[t_start:pos]})
		}

		if len(fl.items) == 0 {
			fl.is_blank = true
		}
		append(&out, fl)
		if pos < len(src) && src[pos] == '\n' {
			pos += 1
		}
	}

	return shebang, out[:]
}

is_unary_prefix_context :: proc(has_prev: bool, prev: FmtItem) -> bool {
	if !has_prev {
		return true
	}
	#partial switch prev.tok_kind {
	case .LParen, .LBracket, .LBrace, .Comma, .Colon, .Semicolon,
	     .Eq, .PlusEq, .MinusEq, .StarEq, .SlashEq, .PercentEq,
	     .AmpEq, .PipeEq, .CaretEq, .ShlEq, .ShrEq, .UShrEq,
	     .FatArrow, .LeftArrow, .RightArrow, .ColonColon, .Subtype, .CustomOp,
	     .Plus, .Minus, .Star, .Slash, .Percent,
	     .Amp, .Pipe, .Caret, .Shl, .Shr, .UShr,
	     .EqEq, .NotEq, .Lt, .Le, .Gt, .Ge, .AndAnd, .OrOr, .Bang, .Tilde,
	     .KwReturn, .KwYield, .KwIf, .KwThen, .KwElse, .KwWhile, .KwDo,
	     .KwCase, .KwFor, .KwMatch, .KwDefer, .KwComptime:
		return true
	}
	return false
}

is_item_unary_prefix :: proc(item: FmtItem, has_prev: bool, prev: FmtItem) -> bool {
	#partial switch item.tok_kind {
	case .Bang, .Tilde:
		return true
	case .Plus, .Minus:
		return is_unary_prefix_context(has_prev, prev)
	}
	return false
}

is_binary_or_assign_op :: proc(tk: tok.TokenKind) -> bool {
	#partial switch tk {
	case .Eq, .PlusEq, .MinusEq, .StarEq, .SlashEq, .PercentEq,
	     .AmpEq, .PipeEq, .CaretEq, .ShlEq, .ShrEq, .UShrEq,
	     .FatArrow, .LeftArrow, .RightArrow, .ColonColon, .Subtype, .CustomOp,
	     .Plus, .Minus, .Star, .Slash, .Percent,
	     .Amp, .Pipe, .Caret, .Shl, .Shr, .UShr,
	     .EqEq, .NotEq, .Lt, .Le, .Gt, .Ge, .AndAnd, .OrOr:
		return true
	}
	return false
}

needs_space_between :: proc(
	prev: FmtItem,
	curr: FmtItem,
	prev_was_unary: bool,
	in_import_line: bool,
	import_brace_depth: int,
	curr_is_postfix_star: bool = false,
) -> bool {
	if curr_is_postfix_star {
		return false
	}
	if curr.kind == .LineComment {
		return true
	}
	if prev.kind == .BlockComment {
		#partial switch curr.tok_kind {
		case .Comma, .Semicolon, .RParen, .RBracket:
			return false
		}
		return true
	}
	if curr.kind == .BlockComment {
		#partial switch prev.tok_kind {
		case .LParen, .LBracket:
			return false
		}
		return true
	}

	if prev_was_unary {
		// Prevent `-` followed by `-x` from collapsing into `--`
		if (prev.tok_kind == .Minus && curr.tok_kind == .Minus) ||
		   (prev.tok_kind == .Plus && curr.tok_kind == .Plus) {
			return true
		}
		return false
	}

	if prev.tok_kind == .At || prev.tok_kind == .Dot || curr.tok_kind == .Dot {
		return false
	}
	if curr.tok_kind == .Question {
		return false
	}
	if curr.tok_kind == .Comma || curr.tok_kind == .Semicolon || curr.tok_kind == .Colon {
		return false
	}
	if prev.tok_kind == .LParen || prev.tok_kind == .LBracket {
		return false
	}
	if curr.tok_kind == .RParen || curr.tok_kind == .RBracket {
		return false
	}

	// Braces `{` and `}`
	if prev.tok_kind == .LBrace && curr.tok_kind == .RBrace {
		return false
	}
	if in_import_line {
		if prev.tok_kind == .LBrace && import_brace_depth > 0 {
			return false
		}
		if curr.tok_kind == .RBrace && import_brace_depth > 0 {
			return false
		}
	}
	if prev.tok_kind == .LBrace {
		return true
	}
	if curr.tok_kind == .RBrace {
		return true
	}
	if curr.tok_kind == .LBrace {
		return true
	}

	if prev.tok_kind == .Comma || prev.tok_kind == .Semicolon || prev.tok_kind == .Colon {
		return true
	}

	// Attached call/type arguments `foo(x)`, `List[Int](1)`, `arr(0)(1)`, `tryOp()?(x)`
	if curr.tok_kind == .LParen || curr.tok_kind == .LBracket {
		#partial switch prev.tok_kind {
		case .Ident, .RParen, .RBracket, .RBrace, .Question, .StringLit:
			return false
		}
		return true
	}

	if is_binary_or_assign_op(prev.tok_kind) {
		return true
	}
	// Note: if `curr` is unary `+`/`-`/`!`/`~`, e.g. `return -1` or `a + -1`, we DO want a space BEFORE `curr`!
	// (And the cases where we DON'T want a space before unary `-`, like `(-1)`, `[-1]`, `!!x`, `@x`, `.x`, were already handled above!)
	if is_binary_or_assign_op(curr.tok_kind) {
		return true
	}

	return true
}

first_code_item :: proc(items: []FmtItem) -> (FmtItem, bool) {
	for it in items {
		if it.kind == .Word || it.kind == .Punct {
			return it, true
		}
	}
	return FmtItem{}, false
}

find_matching_delimiter_opener_level :: proc(stack: []FmtRegion, target: tok.RegionKind) -> int {
	for idx := len(stack) - 1; idx >= 1; idx -= 1 {
		if stack[idx].kind == target {
			return stack[idx].opener_level
		}
		if target == .Parens && stack[idx].kind == .Braces {
			break
		}
	}
	return stack[len(stack) - 1].out_level
}

has_region_kind :: proc(stack: []FmtRegion, target: tok.RegionKind) -> bool {
	for idx := len(stack) - 1; idx >= 1; idx -= 1 {
		if stack[idx].kind == target {
			return true
		}
	}
	return false
}

pop_indented_fmt_regions :: proc(stack: ^[dynamic]FmtRegion) {
	for len(stack^) > 1 && stack[len(stack^) - 1].kind == .Indented {
		_ = builtin.pop(stack)
	}
}

has_parens_without_braces_fmt :: proc(stack: []FmtRegion) -> bool {
	for idx := len(stack) - 1; idx >= 1; idx -= 1 {
		switch stack[idx].kind {
		case .Parens:   return true
		case .Braces:   return false
		case .Indented: continue
		}
	}
	return false
}

verify_formatted_output :: proc(orig_src: string, formatted_src: string, filepath: string, arena: mem.Allocator) -> (string, bool) {
	// 1. Check whether `orig_src` already lexed cleanly (if not, e.g. mixed tabs/spaces healed by `fmt`,
	//    we still require `formatted_src` to lex AND parse with 0 errors!).
	tok.begin_diagnostic_capture(arena)
	orig_toks := tok.lex(orig_src, arena, filepath)
	orig_had_lex_err := tok.has_captured_diagnostics()
	tok.end_diagnostic_capture()
	defer free(orig_toks)

	// 2. Formatted output MUST lex and parse with 0 diagnostics.
	tok.begin_diagnostic_capture(arena)
	fmt_toks := tok.lex(formatted_src, arena, filepath)
	defer free(fmt_toks)
	p := parser.init_parser(fmt_toks, arena, filepath)
	_ = parser.parse_st_program(p)
	diags := tok.get_captured_diagnostics()
	has_fmt_err := false
	first_err := ""
	for d in diags {
		if d.severity == .Error {
			has_fmt_err = true
			first_err = strings.clone(d.message, arena)
			break
		}
	}
	tok.end_diagnostic_capture()

	if has_fmt_err {
		return fmt.aprintf("Formatter safety check failed on '%s': %s", filepath, first_err, allocator = arena), false
	}

	// 3. When `orig_src` had 0 lex errors, verify exact non-trivia token-stream equivalence
	//    (including every `.Indent`, `.Dedent`, and `.Newline`!).
	if !orig_had_lex_err {
		if len(orig_toks^) != len(fmt_toks^) {
			return fmt.aprintf(
				"Formatter token-stream mismatch on '%s' (original %d tokens vs formatted %d tokens)",
				filepath, len(orig_toks^), len(fmt_toks^), allocator = arena,
			), false
		}
		for i in 0 ..< len(orig_toks^) {
			a := orig_toks[i]
			b := fmt_toks[i]
			if a.kind != b.kind || a.lexeme != b.lexeme || a.rune_val != b.rune_val || a.is_backtick != b.is_backtick {
				return fmt.aprintf(
					"Formatter token mismatch on '%s' at token %d (line %d): got %v(%q), expected %v(%q)",
					filepath, i, b.line, b.kind, b.lexeme, a.kind, a.lexeme, allocator = arena,
				), false
			}
		}
	}
	return "", true
}

// Formats a StOck `.st` source string canonically and idempotently.
format_source :: proc(
	raw_source: string,
	filepath: string = "<input>",
	out_alloc: mem.Allocator = context.allocator,
	opts: FormatOptions = {},
) -> (
	formatted: string,
	err_msg: string,
	ok: bool,
) {
	scratch_arena := utils.make_arena()
	scratch := virtual.arena_allocator(scratch_arena)
	defer {
		ast.free_node_positions()
		utils.destroy_arena(scratch_arena)
	}

	// Pre-validate that input doesn't have syntax errors (excluding inconsistent tab/space indent errors
	// which `stock fmt` is explicitly allowed to heal!).
	tok.begin_diagnostic_capture(scratch)
	pre_toks := tok.lex(raw_source, scratch, filepath)
	defer free(pre_toks)
	pre_p := parser.init_parser(pre_toks, scratch, filepath)
	_ = parser.parse_st_program(pre_p)
	pre_diags := tok.get_captured_diagnostics()
	for d in pre_diags {
		if d.severity == .Error &&
		   !strings.has_prefix(d.message, "Inconsistent indentation:") &&
		   d.message != "Mixed tabs and spaces in indentation" {
			msg := fmt.aprintf("%s:%d:%d: %s", filepath, d.line, d.col, d.message, allocator = out_alloc)
			tok.end_diagnostic_capture()
			return "", msg, false
		}
	}
	tok.end_diagnostic_capture()

	src := normalize_crlf(raw_source, scratch)
	shebang, lines := scan_surface_lines(src, scratch)

	indent_unit := "\t"
	if opts.use_spaces {
		ts := clamp(opts.tab_size if opts.tab_size > 0 else 4, 1, 16)
		indent_unit = strings.repeat(" ", ts, scratch)
	}

	out := strings.builder_make(scratch)
	wrote_any_line := false
	if len(shebang) > 0 {
		strings.write_string(&out, shebang)
		strings.write_byte(&out, '\n')
		wrote_any_line = true
	}

	stack := make([dynamic]FmtRegion, 0, 16, scratch)
	append(&stack, FmtRegion{kind = .Indented, orig_indent = 0, opener_level = 0, out_level = 0})

	last_code_tok: tok.TokenKind = .Eof
	pending_blank := false

	for fl, line_idx in lines {
		if fl.is_blank {
			if wrote_any_line {
				pending_blank = true
			}
			continue
		}

		first_code, has_code := first_code_item(fl.items[:])
		line_level := 0

		if !has_code {
			// Comment-only line: align with matching block level without mutating region stack
			col_in := fl.orig_indent
			top := stack[len(stack) - 1]
			if col_in > top.orig_indent {
				line_level = top.out_level + (1 if tok.is_indent_opener(last_code_tok) else 0)
			} else {
				matched_lvl := 0
				for ridx := len(stack) - 1; ridx >= 0; ridx -= 1 {
					if stack[ridx].orig_indent <= col_in {
						matched_lvl = stack[ridx].out_level
						break
					}
				}
				line_level = matched_lvl
			}
		} else {
			col_in := fl.orig_indent
			top := stack[len(stack) - 1]
			first_ch := first_code.text[0] if len(first_code.text) > 0 else 0

			switch top.kind {
			case .Indented:
				if first_ch == ')' || first_ch == ']' {
					line_level = find_matching_delimiter_opener_level(stack[:], .Parens)
				} else if first_ch == '}' {
					line_level = find_matching_delimiter_opener_level(stack[:], .Braces)
				} else if first_ch == '.' && last_code_tok != .Eof {
					for len(stack) > 1 && stack[len(stack) - 1].kind == .Indented && stack[len(stack) - 1].orig_indent > col_in {
						_ = builtin.pop(&stack)
					}
					cur_top := stack[len(stack) - 1]
					line_level = cur_top.out_level + (1 if col_in > cur_top.orig_indent else 0)
				} else if col_in > top.orig_indent {
					if last_code_tok != .Eof && tok.is_indent_opener(last_code_tok) {
						new_lvl := top.out_level + 1
						append(&stack, FmtRegion{
							kind         = .Indented,
							orig_indent  = col_in,
							opener_level = top.out_level,
							out_level    = new_lvl,
						})
						line_level = new_lvl
					} else {
						line_level = top.out_level + 1
					}
				} else if col_in < top.orig_indent {
					for len(stack) > 1 && stack[len(stack) - 1].kind == .Indented && stack[len(stack) - 1].orig_indent > col_in {
						_ = builtin.pop(&stack)
					}
					if stack[len(stack) - 1].kind != .Indented {
						stack[len(stack) - 1].orig_indent = col_in
					}
					line_level = stack[len(stack) - 1].out_level
				} else {
					line_level = top.out_level
				}

			case .Parens:
				if first_ch == ')' || first_ch == ']' {
					line_level = top.opener_level
				} else if last_code_tok != .Eof && tok.is_indent_opener(last_code_tok) && col_in > top.orig_indent {
					new_lvl := top.out_level + 1
					append(&stack, FmtRegion{
						kind         = .Indented,
						orig_indent  = col_in,
						opener_level = top.out_level,
						out_level    = new_lvl,
					})
					line_level = new_lvl
				} else {
					stack[len(stack) - 1].orig_indent = col_in
					line_level = top.out_level
				}

			case .Braces:
				if first_ch == '}' {
					line_level = top.opener_level
				} else if first_ch == '.' {
					stack[len(stack) - 1].orig_indent = col_in
					line_level = top.out_level
				} else if last_code_tok != .Eof && tok.is_indent_opener(last_code_tok) && col_in > top.orig_indent {
					new_lvl := top.out_level + 1
					append(&stack, FmtRegion{
						kind         = .Indented,
						orig_indent  = col_in,
						opener_level = top.out_level,
						out_level    = new_lvl,
					})
					line_level = new_lvl
				} else {
					stack[len(stack) - 1].orig_indent = col_in
					line_level = top.out_level
				}
			}
		}

		if pending_blank && wrote_any_line {
			// Suppress blank line immediately after `{` / `(` / `[` or immediately before `}` / `)` / `]`?
			// Keeping at most 1 blank line preserves intentional visual grouping cleanly.
			strings.write_byte(&out, '\n')
			pending_blank = false
		}

		for _ in 0 ..< max(line_level, 0) {
			strings.write_string(&out, indent_unit)
		}

		in_import_line := has_code && (first_code.tok_kind == .KwImport || first_code.tok_kind == .KwUsing)
		import_brace_depth := 0
		has_prev := false
		prev_item := FmtItem{}
		prev_was_unary := false

		for it, item_idx in fl.items {
			curr_is_postfix_star := false
			if it.tok_kind == .Star && has_prev {
				next_code_tok: tok.TokenKind = .Eof
				found_next := false
				for ni := item_idx + 1; ni < len(fl.items); ni += 1 {
					nit := fl.items[ni]
					if nit.kind == .Word || nit.kind == .Punct {
						next_code_tok = nit.tok_kind
						found_next = true
						break
					}
				}
				if !found_next {
					for nl_idx := line_idx + 1; nl_idx < len(lines); nl_idx += 1 {
						if lines[nl_idx].is_blank do continue
						if fci, has_fci := first_code_item(lines[nl_idx].items[:]); has_fci {
							next_code_tok = fci.tok_kind
						}
						break
					}
				}
				if next_code_tok == .RParen || next_code_tok == .Comma {
					curr_is_postfix_star = true
				}
			}
			if has_prev {
				if needs_space_between(prev_item, it, prev_was_unary, in_import_line, import_brace_depth, curr_is_postfix_star) {
					strings.write_byte(&out, ' ')
				}
			}
			strings.write_string(&out, it.text)

			if it.kind == .Word || it.kind == .Punct {
				cur_is_unary := is_item_unary_prefix(it, has_prev, prev_item)

				if in_import_line {
					if it.tok_kind == .LBrace {
						import_brace_depth += 1
					} else if it.tok_kind == .RBrace && import_brace_depth > 0 {
						import_brace_depth -= 1
					}
				}

				// Mirror `tokens.odin` region stack transitions across delimiters on this line
				#partial switch it.tok_kind {
				case .LParen, .LBracket:
					cur_top := stack[len(stack) - 1]
					// Multiple `(` on the same line keep `out_level = line_level + 1`
					child_lvl := line_level + 1
					if cur_top.kind == .Parens && cur_top.opener_level == line_level {
						child_lvl = cur_top.out_level
					}
					append(&stack, FmtRegion{
						kind         = .Parens,
						orig_indent  = fl.orig_indent,
						opener_level = line_level,
						out_level    = child_lvl,
					})
				case .RParen, .RBracket:
					if has_region_kind(stack[:], .Parens) {
						pop_indented_fmt_regions(&stack)
						if len(stack) > 1 && stack[len(stack) - 1].kind == .Parens {
							_ = builtin.pop(&stack)
						}
					}
				case .LBrace:
					cur_top := stack[len(stack) - 1]
					child_lvl := line_level + 1
					if cur_top.kind == .Braces && cur_top.opener_level == line_level {
						child_lvl = cur_top.out_level
					}
					append(&stack, FmtRegion{
						kind         = .Braces,
						orig_indent  = fl.orig_indent,
						opener_level = line_level,
						out_level    = child_lvl,
					})
				case .RBrace:
					if has_region_kind(stack[:], .Braces) {
						pop_indented_fmt_regions(&stack)
						if len(stack) > 1 && stack[len(stack) - 1].kind == .Braces {
							_ = builtin.pop(&stack)
						}
					}
				case .Comma:
					if stack[len(stack) - 1].kind == .Indented && has_parens_without_braces_fmt(stack[:]) {
						pop_indented_fmt_regions(&stack)
					}
				}

				last_code_tok = it.tok_kind
				prev_was_unary = cur_is_unary
			} else {
				prev_was_unary = false
			}
			prev_item = it
			has_prev = true
		}

		strings.write_byte(&out, '\n')
		wrote_any_line = true
	}

	candidate := strings.to_string(out)
	if verr, vok := verify_formatted_output(raw_source, candidate, filepath, scratch); !vok {
		return "", strings.clone(verr, out_alloc), false
	}

	return strings.clone(candidate, out_alloc), "", true
}

// ============================================================================
// Recursive `.st` File Discovery for `stock fmt [file_or_dir...]`
// ============================================================================

collect_st_files_rec :: proc(dir_path: string, out: ^[dynamic]string, alloc: mem.Allocator) {
	fd, err := os.open(dir_path)
	if err != nil {
		return
	}
	entries, rerr := os.read_dir(fd, -1, alloc)
	os.close(fd)
	if rerr != nil {
		return
	}

	names := make([dynamic]string, 0, len(entries), alloc)
	for e in entries {
		append(&names, e.name)
	}
	slice.sort(names[:])

	for name in names {
		if len(name) == 0 || name[0] == '.' || name == "dist" || name == "node_modules" || name == "target" {
			continue
		}
		full := utils.path_join(dir_path, name, alloc)
		if os.is_dir(full) {
			collect_st_files_rec(full, out, alloc)
		} else if strings.has_suffix(name, ".st") {
			append(out, full)
		}
	}
}

collect_format_targets :: proc(targets: []string, alloc: mem.Allocator) -> (files: []string, err_msg: string, ok: bool) {
	if len(targets) == 0 {
		return nil, "Missing file or directory path for 'stock fmt'", false
	}
	out := make([dynamic]string, 0, 16, alloc)
	for t in targets {
		if !os.exists(t) {
			return nil, fmt.aprintf("Path does not exist: '%s'", t, allocator = alloc), false
		}
		if os.is_dir(t) {
			collect_st_files_rec(t, &out, alloc)
		} else {
			append(&out, strings.clone(t, alloc))
		}
	}
	return out[:], "", true
}
