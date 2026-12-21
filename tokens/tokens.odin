package tokens

import "base:builtin"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:unicode/utf8"

@(thread_local) current_lex_filepath: string

// Prints `file:line:col: msg` followed by the offending source line and a caret, then exits
// (or records into `captured_diagnostics` when diagnostic capture mode is active).
lex_error :: proc(filepath: string, line, col: int, msg: string, byte_offset: int = -1, byte_len: int = 0) {
	if diagnostic_capture_enabled {
		record_diagnostic(filepath, line, col, msg, byte_offset, byte_len, .Error)
		return
	}
	if lsp_non_fatal_mode {
		return
	}
	if col > 0 {
		fmt.eprintfln("%s:%d:%d: %s", filepath, line, col, msg)
	} else {
		fmt.eprintfln("%s:%d: %s", filepath, line, msg)
	}
	print_source_excerpt(filepath, line, col, byte_offset, byte_len)
	os.exit(1)
}

// Best-effort excerpt of `filepath` at `line`, with a caret (or multi-character `^^^` underline)
// under `col` (1-based) and an optional secondary `= help:` / `= note:` line.
// Leading indentation counts tabs as 4 columns, matching the lexer's column numbering.
print_source_excerpt :: proc(
	filepath: string,
	line: int,
	col: int,
	byte_offset: int = -1,
	byte_len: int = 0,
	note: string = "",
) {
	if filepath == "" || filepath == "<input>" || line <= 0 {
		return
	}
	src, ok := read_source_file(filepath, context.temp_allocator)
	if !ok {
		return
	}
	cur := 1
	start := 0
	for idx := 0; idx < len(src) && cur < line; idx += 1 {
		if src[idx] == '\n' {
			cur += 1
			start = idx + 1
		}
	}
	if cur != line {
		return
	}
	end := start
	for end < len(src) && src[end] != '\n' && src[end] != '\r' {
		end += 1
	}
	b := strings.builder_make(context.temp_allocator)
	leading := true
	for ch in transmute([]u8)src[start:end] {
		if leading && ch == '\t' {
			strings.write_string(&b, "    ")
			continue
		}
		if ch != ' ' do leading = false
		strings.write_byte(&b, ' ' if ch == '\t' else ch)
	}
	text := strings.to_string(b)
	if len(strings.trim_space(text)) == 0 {
		return
	}
	gutter := fmt.tprintf("%d", line)
	pad := strings.repeat(" ", len(gutter), context.temp_allocator)
	fmt.eprintfln(" %s | %s", gutter, text)
	if col > 0 {
		caret_start := min(col - 1, len(text))
		max_avail := max(1, len(text) - caret_start)
		span_cols := 1
		if byte_offset >= start && byte_offset < end && byte_len > 1 {
			span_end := min(byte_offset + byte_len, end)
			span_cols = clamp(utf8.rune_count_in_string(src[byte_offset:span_end]), 1, max_avail)
		} else if byte_len > 1 {
			span_cols = clamp(byte_len, 1, max_avail)
		}
		caret_pad := strings.repeat(" ", caret_start, context.temp_allocator)
		carets := strings.repeat("^", span_cols, context.temp_allocator)
		fmt.eprintfln(" %s | %s%s", pad, caret_pad, carets)
	}
	if len(note) > 0 {
		fmt.eprintfln(" %s = %s", pad, note)
	}
}

TokenKind :: enum {
	Ident,
	IntLit,
	FloatLit,
	StringLit,
	CharLit,
	Newline,
	Indent,
	Dedent,

	// Keywords
	KwPackage,
	KwImport,
	KwUsing,
	KwComptime,
	KwClass,
	KwObject,
	KwEnum,
	KwCase,
	KwMatch,
	KwDef,
	KwVal,
	KwVar,
	KwPrivate,
	KwNew,
	KwIf,
	KwThen,
	KwElse,
	KwWhile,
	KwDo,
	KwFor,
	KwReturn,
	KwTrue,
	KwFalse,
	KwNil,
	KwNull,
	KwSealed,
	KwTrait,
	KwExtends,
	KwWith,
	KwOverride,
	KwType,
	KwYield,
	KwBreak,
	KwContinue,
	KwDefer,
	KwExtension,

	// Legacy keywords kept for compatibility if needed
	KeywordLet,
	KeywordElif,
	KeywordEnd,

	// Delimiters & punctuation
	LParen,
	RParen,
	LBracket,
	RBracket,
	LBrace,
	RBrace,
	Colon,
	ColonColon,
	Comma,
	Dot,
	Semicolon,
	At,
	Question,
	FatArrow,   // =>
	LeftArrow,  // <-
	RightArrow, // ->
	Subtype,    // <:
	CustomOp,   // ++, **, |>, ~>, <->

	// Operators
	Plus,
	Minus,
	Star,
	Slash,
	Percent,
	PlusEq,
	MinusEq,
	StarEq,
	SlashEq,
	PercentEq,
	Amp,
	AmpEq,
	Pipe,
	PipeEq,
	Caret,
	CaretEq,
	Tilde,
	Shl,
	ShlEq,
	Shr,
	ShrEq,
	UShr,
	UShrEq,
	Eq,
	EqEq,
	NotEq,
	Lt,
	Le,
	Gt,
	Ge,
	Bang,
	AndAnd,
	OrOr,

	Eof,
}

Token :: struct {
	kind:        TokenKind,
	lexeme:      string,
	rune_val:    rune,
	is_backtick: bool,
	line:        int,
	col:         int,
	byte_offset: int,
	byte_len:    int,
}

// Caller must free returned slice pointer with free(toks)
lex :: proc(source: string, arena: mem.Allocator, filepath: string = "<input>") -> ^[]Token {
	tokens := make([dynamic]Token, 0, arena)
	lex_into(source, arena, &tokens, true, filepath)
	result := new([]Token)
	result^ = tokens[:]
	return result
}

// Reads `filepath` (from overlay or disk) and lexes its contents. Caller must free returned slice pointer.
lex_file :: proc(filepath: string, arena: mem.Allocator) -> ^[]Token {
	src, ok := read_source_file(filepath, arena)
	if !ok {
		if diagnostic_capture_enabled {
			record_diagnostic(filepath, 1, 1, fmt.tprintf("Failed to read file '%s'", filepath))
			return lex("", arena, filepath)
		}
		if lsp_non_fatal_mode {
			return lex("", arena, filepath)
		}
		fmt.eprintfln("Failed to read file '%s'", filepath)
		os.exit(1)
	}
	return lex(src, arena, filepath)
}

is_indent_opener :: proc(kind: TokenKind) -> bool {
	#partial switch kind {
	case .Colon, .Eq, .FatArrow, .KwThen, .KwElse, .KwDo, .KwYield, .KwFor, .KwMatch, .KwComptime, .KwDefer:
		return true
	}
	return false
}

is_line_continuation_end :: proc(kind: TokenKind) -> bool {
	#partial switch kind {
	case .ColonColon, .RightArrow, .CustomOp, .Plus, .Minus, .Star, .Slash, .Percent,
	     .Amp, .Pipe, .Caret, .Shl, .Shr, .UShr,
	     .AndAnd, .OrOr, .EqEq, .NotEq, .Lt, .Le, .Gt, .Ge,
	     .Comma, .Dot:
		return true
	}
	return false
}

RegionKind :: enum {
	Indented,
	Parens,
	Braces,
}

Region :: struct {
	kind:   RegionKind,
	indent: int,
}

has_enclosing_parens_without_braces :: proc(stack: []Region) -> bool {
	for idx := len(stack) - 1; idx >= 0; idx -= 1 {
		switch stack[idx].kind {
		case .Parens:
			return true
		case .Braces:
			return false
		case .Indented:
			continue
		}
	}
	return false
}

has_enclosing_region :: proc(stack: []Region, target: RegionKind) -> bool {
	for idx := len(stack) - 1; idx >= 0; idx -= 1 {
		if stack[idx].kind == target {
			return true
		}
	}
	return false
}

pop_indented_until_delimiter :: proc(stack: ^[dynamic]Region, tokens: ^[dynamic]Token, line, col: int) {
	for len(stack^) > 1 && stack[len(stack^) - 1].kind == .Indented {
		_ = builtin.pop(stack)
		append(tokens, Token{kind = .Dedent, lexeme = "", line = line, col = col})
	}
}

skip_nested_block_comment :: proc(source: string, i: ^int, line: ^int, col: ^int, filepath: string) {
	start_line := line^
	start_col := col^ - 2
	depth := 1
	for i^ < len(source) && depth > 0 {
		ch := source[i^]
		if ch == '/' && peek(source, i^ + 1) == '*' {
			i^ += 2
			col^ += 2
			depth += 1
		} else if ch == '*' && peek(source, i^ + 1) == '/' {
			i^ += 2
			col^ += 2
			depth -= 1
		} else if ch == '\r' {
			i^ += 1
			if i^ < len(source) && source[i^] == '\n' {
				i^ += 1
			}
			line^ += 1
			col^ = 1
		} else if ch == '\n' {
			i^ += 1
			line^ += 1
			col^ = 1
		} else {
			i^ += 1
			col^ += 1
		}
	}
	if depth != 0 {
		lex_error(filepath, start_line, start_col, "Unterminated block comment (missing '*/')")
	}
}

lex_into :: proc(source: string, arena: mem.Allocator, tokens: ^[dynamic]Token, emit_eof: bool = true, filepath: string = "<input>") {
	saved_lex_filepath := current_lex_filepath
	current_lex_filepath = filepath
	defer current_lex_filepath = saved_lex_filepath

	region_stack := make([dynamic]Region, 0, 16)
	defer delete(region_stack)
	append(&region_stack, Region{kind = .Indented, indent = 0})

	i := 0
	line := 1
	col := 1
	current_line_indent := 0
	at_line_start := true
	// Indentation style of significant (block-structuring) lines: 0 = unknown, 1 = tabs, 2 = spaces
	indent_style := 0
	indent_style_line := 0

	if emit_eof {
		// Optional UTF-8 BOM at start of file
		if len(source) >= 3 && source[0] == 0xEF && source[1] == 0xBB && source[2] == 0xBF {
			i = 3
		}
		// Optional Unix shebang (`#!...`) at start of file
		if i + 1 < len(source) && source[i] == '#' && source[i + 1] == '!' {
			i += 2
			for i < len(source) && source[i] != '\n' && source[i] != '\r' {
				i += 1
			}
			if i < len(source) {
				if source[i] == '\r' {
					i += 1
				}
				if i < len(source) && source[i] == '\n' {
					i += 1
				}
				line += 1
				col = 1
				at_line_start = true
			}
		}
	}

	for i < len(source) {
		if at_line_start {
			col_indent := 0
			ws_tabs, ws_spaces := false, false
			scan := i
			for scan < len(source) {
				ch := source[scan]
				if ch == ' ' {
					col_indent += 1
					ws_spaces = true
					scan += 1
				} else if ch == '\t' {
					col_indent += 4
					ws_tabs = true
					scan += 1
				} else if ch == '/' && scan + 1 < len(source) && source[scan + 1] == '*' {
					i = scan + 2
					col = col_indent + 3
					skip_nested_block_comment(source, &i, &line, &col, filepath)
					scan = i
					col_indent = col - 1
					ws_tabs, ws_spaces = false, false
				} else {
					break
				}
			}
			if scan >= len(source) {
				i = scan
				break
			}
			if source[scan] == '\r' {
				i = scan + 1
				if i < len(source) && source[i] == '\n' {
					i += 1
				}
				line += 1
				col = 1
				continue
			}
			if source[scan] == '\n' {
				i = scan + 1
				line += 1
				col = 1
				continue
			}
			if source[scan] == '/' && scan + 1 < len(source) && source[scan + 1] == '/' {
				scan += 2
				for scan < len(source) && source[scan] != '\n' {
					scan += 1
				}
				i = scan
				continue
			}

			i = scan
			col = col_indent + 1
			current_line_indent = col_indent
			at_line_start = false

			next_ch := source[i]
			top_region := region_stack[len(region_stack) - 1]

			// Indentation is only significant (and so only validated) outside (), [] and {}.
			if top_region.kind == .Indented && emit_eof && (ws_tabs || ws_spaces) {
				if ws_tabs && ws_spaces {
					lex_error(filepath, line, 1, "Mixed tabs and spaces in indentation")
				}
				style := 1 if ws_tabs else 2
				if indent_style == 0 {
					indent_style = style
					indent_style_line = line
				} else if style != indent_style {
					lex_error(filepath, line, 1, fmt.tprintf(
						"Inconsistent indentation: this line is indented with %s, but line %d is indented with %s",
						"tabs" if style == 1 else "spaces",
						indent_style_line,
						"tabs" if indent_style == 1 else "spaces",
					))
				}
			}

			switch top_region.kind {
			case .Indented:
				if next_ch == ')' || next_ch == ']' || next_ch == '}' {
					// Closing delimiter handling below will pop indented regions cleanly
				} else if next_ch == '.' && len(tokens) > 0 {
					for len(region_stack) > 1 &&
					    region_stack[len(region_stack) - 1].kind == .Indented &&
					    region_stack[len(region_stack) - 1].indent > col_indent {
						_ = builtin.pop(&region_stack)
						append(tokens, Token{kind = .Dedent, lexeme = "", line = line, col = col})
					}
				} else if col_indent > top_region.indent {
					if len(tokens) > 0 && is_indent_opener(tokens[len(tokens) - 1].kind) {
						append(&region_stack, Region{kind = .Indented, indent = col_indent})
						append(tokens, Token{kind = .Indent, lexeme = "", line = line, col = col})
					}
				} else if col_indent < top_region.indent {
					if len(tokens) > 0 {
						last_k := tokens[len(tokens) - 1].kind
						if last_k != .Newline && last_k != .Indent && last_k != .Dedent {
							append(tokens, Token{kind = .Newline, lexeme = "\n", line = line, col = col})
						}
					}
					for len(region_stack) > 1 &&
					    region_stack[len(region_stack) - 1].kind == .Indented &&
					    region_stack[len(region_stack) - 1].indent > col_indent {
						_ = builtin.pop(&region_stack)
						append(tokens, Token{kind = .Dedent, lexeme = "", line = line, col = col})
					}
					if region_stack[len(region_stack) - 1].kind != .Indented {
						region_stack[len(region_stack) - 1].indent = col_indent
					} else if emit_eof && region_stack[len(region_stack) - 1].indent < col_indent {
						lex_error(filepath, line, col, "Unindent does not match any outer indentation level")
					}
				} else {
					if len(tokens) > 0 {
						last_k := tokens[len(tokens) - 1].kind
						if last_k != .Newline && last_k != .Indent && last_k != .Dedent && !is_line_continuation_end(last_k) {
							append(tokens, Token{kind = .Newline, lexeme = "\n", line = line, col = col})
						}
					}
				}

			case .Parens:
				if next_ch != ')' && next_ch != ']' &&
				   len(tokens) > 0 && is_indent_opener(tokens[len(tokens) - 1].kind) &&
				   col_indent > top_region.indent {
					append(&region_stack, Region{kind = .Indented, indent = col_indent})
					append(tokens, Token{kind = .Indent, lexeme = "", line = line, col = col})
				} else {
					region_stack[len(region_stack) - 1].indent = col_indent
				}

			case .Braces:
				if next_ch == '}' || next_ch == '.' {
					region_stack[len(region_stack) - 1].indent = col_indent
				} else if len(tokens) > 0 && is_indent_opener(tokens[len(tokens) - 1].kind) &&
				          col_indent > top_region.indent {
					append(&region_stack, Region{kind = .Indented, indent = col_indent})
					append(tokens, Token{kind = .Indent, lexeme = "", line = line, col = col})
				} else {
					region_stack[len(region_stack) - 1].indent = col_indent
					if len(tokens) > 0 {
						last_k := tokens[len(tokens) - 1].kind
						if last_k != .LBrace && last_k != .Newline && last_k != .Indent &&
						   last_k != .Dedent && !is_line_continuation_end(last_k) {
							append(tokens, Token{kind = .Newline, lexeme = "\n", line = line, col = col})
						}
					}
				}
			}
		}

		if i >= len(source) {
			break
		}

		start_col := col
		tok_start := i
		len_before := len(tokens^)
		c := source[i]
		i += 1
		col += 1

		if c == ' ' || c == '\t' {
			continue
		}
		if c == '\r' {
			if i < len(source) && source[i] == '\n' {
				i += 1
			}
			line += 1
			col = 1
			at_line_start = true
			continue
		}
		if c == '\n' {
			line += 1
			col = 1
			at_line_start = true
			continue
		}

		// Line comments `// ...` and nested block comments `/* ... */`
		if c == '/' && peek(source, i) == '/' {
			for i < len(source) && source[i] != '\n' {
				i += 1
			}
			continue
		}
		if c == '/' && peek(source, i) == '*' {
			i += 1
			col += 1
			skip_nested_block_comment(source, &i, &line, &col, filepath)
			continue
		}

		switch c {
		case '(':
			append(&region_stack, Region{kind = .Parens, indent = current_line_indent})
			append(tokens, Token{kind = .LParen, lexeme = "(", line = line, col = start_col})
		case ')':
			if has_enclosing_region(region_stack[:], .Parens) {
				pop_indented_until_delimiter(&region_stack, tokens, line, start_col)
				if len(region_stack) > 1 && region_stack[len(region_stack) - 1].kind == .Parens {
					_ = builtin.pop(&region_stack)
				}
			}
			append(tokens, Token{kind = .RParen, lexeme = ")", line = line, col = start_col})
		case '[':
			append(&region_stack, Region{kind = .Parens, indent = current_line_indent})
			append(tokens, Token{kind = .LBracket, lexeme = "[", line = line, col = start_col})
		case ']':
			if has_enclosing_region(region_stack[:], .Parens) {
				pop_indented_until_delimiter(&region_stack, tokens, line, start_col)
				if len(region_stack) > 1 && region_stack[len(region_stack) - 1].kind == .Parens {
					_ = builtin.pop(&region_stack)
				}
			}
			append(tokens, Token{kind = .RBracket, lexeme = "]", line = line, col = start_col})
		case '{':
			append(&region_stack, Region{kind = .Braces, indent = current_line_indent})
			append(tokens, Token{kind = .LBrace, lexeme = "{", line = line, col = start_col})
		case '}':
			if has_enclosing_region(region_stack[:], .Braces) {
				pop_indented_until_delimiter(&region_stack, tokens, line, start_col)
				if len(region_stack) > 1 && region_stack[len(region_stack) - 1].kind == .Braces {
					_ = builtin.pop(&region_stack)
				}
			}
			append(tokens, Token{kind = .RBrace, lexeme = "}", line = line, col = start_col})
		case ':':
			if match_char(':', source, &i, &col) {
				append(tokens, Token{kind = .ColonColon, lexeme = "::", line = line, col = start_col})
			} else {
				append(tokens, Token{kind = .Colon, lexeme = ":", line = line, col = start_col})
			}
		case ',':
			if region_stack[len(region_stack) - 1].kind == .Indented &&
			   has_enclosing_parens_without_braces(region_stack[:]) {
				pop_indented_until_delimiter(&region_stack, tokens, line, start_col)
			}
			append(tokens, Token{kind = .Comma, lexeme = ",", line = line, col = start_col})
		case '.':
			append(tokens, Token{kind = .Dot, lexeme = ".", line = line, col = start_col})
		case ';':
			append(tokens, Token{kind = .Semicolon, lexeme = ";", line = line, col = start_col})
		case '@':
			append(tokens, Token{kind = .At, lexeme = "@", line = line, col = start_col})
		case '?':
			append(tokens, Token{kind = .Question, lexeme = "?", line = line, col = start_col})
		case '+':
			if match_char('=', source, &i, &col) {
				append(tokens, Token{kind = .PlusEq, lexeme = "+=", line = line, col = start_col})
			} else if match_char('+', source, &i, &col) {
				append(tokens, Token{kind = .CustomOp, lexeme = "++", line = line, col = start_col})
			} else {
				append(tokens, Token{kind = .Plus, lexeme = "+", line = line, col = start_col})
			}
		case '-':
			if match_char('=', source, &i, &col) {
				append(tokens, Token{kind = .MinusEq, lexeme = "-=", line = line, col = start_col})
			} else if match_char('>', source, &i, &col) {
				append(tokens, Token{kind = .RightArrow, lexeme = "->", line = line, col = start_col})
			} else {
				append(tokens, Token{kind = .Minus, lexeme = "-", line = line, col = start_col})
			}
		case '*':
			if match_char('=', source, &i, &col) {
				append(tokens, Token{kind = .StarEq, lexeme = "*=", line = line, col = start_col})
			} else if match_char('*', source, &i, &col) {
				append(tokens, Token{kind = .CustomOp, lexeme = "**", line = line, col = start_col})
			} else {
				append(tokens, Token{kind = .Star, lexeme = "*", line = line, col = start_col})
			}
		case '/':
			if match_char('=', source, &i, &col) {
				append(tokens, Token{kind = .SlashEq, lexeme = "/=", line = line, col = start_col})
			} else {
				append(tokens, Token{kind = .Slash, lexeme = "/", line = line, col = start_col})
			}
		case '%':
			if match_char('=', source, &i, &col) {
				append(tokens, Token{kind = .PercentEq, lexeme = "%=", line = line, col = start_col})
			} else {
				append(tokens, Token{kind = .Percent, lexeme = "%", line = line, col = start_col})
			}
		case '^':
			if match_char('=', source, &i, &col) {
				append(tokens, Token{kind = .CaretEq, lexeme = "^=", line = line, col = start_col})
			} else {
				append(tokens, Token{kind = .Caret, lexeme = "^", line = line, col = start_col})
			}
		case '~':
			if match_char('>', source, &i, &col) {
				append(tokens, Token{kind = .CustomOp, lexeme = "~>", line = line, col = start_col})
			} else {
				append(tokens, Token{kind = .Tilde, lexeme = "~", line = line, col = start_col})
			}
		case '=':
			if match_char('=', source, &i, &col) {
				append(tokens, Token{kind = .EqEq, lexeme = "==", line = line, col = start_col})
			} else if match_char('>', source, &i, &col) {
				append(tokens, Token{kind = .FatArrow, lexeme = "=>", line = line, col = start_col})
			} else {
				append(tokens, Token{kind = .Eq, lexeme = "=", line = line, col = start_col})
			}
		case '!':
			if match_char('=', source, &i, &col) {
				append(tokens, Token{kind = .NotEq, lexeme = "!=", line = line, col = start_col})
			} else {
				append(tokens, Token{kind = .Bang, lexeme = "!", line = line, col = start_col})
			}
		case '<':
			if match_char('<', source, &i, &col) {
				if match_char('=', source, &i, &col) {
					append(tokens, Token{kind = .ShlEq, lexeme = "<<=", line = line, col = start_col})
				} else {
					append(tokens, Token{kind = .Shl, lexeme = "<<", line = line, col = start_col})
				}
			} else if match_char('=', source, &i, &col) {
				append(tokens, Token{kind = .Le, lexeme = "<=", line = line, col = start_col})
			} else if match_char(':', source, &i, &col) {
				append(tokens, Token{kind = .Subtype, lexeme = "<:", line = line, col = start_col})
			} else if match_char('-', source, &i, &col) {
				if match_char('>', source, &i, &col) {
					append(tokens, Token{kind = .CustomOp, lexeme = "<->", line = line, col = start_col})
				} else {
					append(tokens, Token{kind = .LeftArrow, lexeme = "<-", line = line, col = start_col})
				}
			} else if peek(source, i) == '+' && peek(source, i + 1) == '>' {
				i += 2
				col += 2
				append(tokens, Token{kind = .CustomOp, lexeme = "<+>", line = line, col = start_col})
			} else if peek(source, i) == '|' && peek(source, i + 1) == '>' {
				i += 2
				col += 2
				append(tokens, Token{kind = .CustomOp, lexeme = "<|>", line = line, col = start_col})
			} else {
				append(tokens, Token{kind = .Lt, lexeme = "<", line = line, col = start_col})
			}
		case '>':
			if match_char('>', source, &i, &col) {
				if match_char('>', source, &i, &col) {
					if match_char('=', source, &i, &col) {
						append(tokens, Token{kind = .UShrEq, lexeme = ">>>=", line = line, col = start_col})
					} else {
						append(tokens, Token{kind = .UShr, lexeme = ">>>", line = line, col = start_col})
					}
				} else if match_char('=', source, &i, &col) {
					append(tokens, Token{kind = .ShrEq, lexeme = ">>=", line = line, col = start_col})
				} else {
					append(tokens, Token{kind = .Shr, lexeme = ">>", line = line, col = start_col})
				}
			} else if match_char('=', source, &i, &col) {
				append(tokens, Token{kind = .Ge, lexeme = ">=", line = line, col = start_col})
			} else {
				append(tokens, Token{kind = .Gt, lexeme = ">", line = line, col = start_col})
			}
		case '&':
			if match_char('&', source, &i, &col) {
				append(tokens, Token{kind = .AndAnd, lexeme = "&&", line = line, col = start_col})
			} else if match_char('=', source, &i, &col) {
				append(tokens, Token{kind = .AmpEq, lexeme = "&=", line = line, col = start_col})
			} else {
				append(tokens, Token{kind = .Amp, lexeme = "&", line = line, col = start_col})
			}
		case '|':
			if match_char('|', source, &i, &col) {
				append(tokens, Token{kind = .OrOr, lexeme = "||", line = line, col = start_col})
			} else if match_char('=', source, &i, &col) {
				append(tokens, Token{kind = .PipeEq, lexeme = "|=", line = line, col = start_col})
			} else if match_char('>', source, &i, &col) {
				append(tokens, Token{kind = .CustomOp, lexeme = "|>", line = line, col = start_col})
			} else {
				append(tokens, Token{kind = .Pipe, lexeme = "|", line = line, col = start_col})
			}
		case '`':
			bt_start := i
			for i < len(source) && source[i] != '`' && source[i] != '\n' && source[i] != '\r' {
				i += 1
				col += 1
			}
			if i >= len(source) || source[i] != '`' || i == bt_start {
				if i < len(source) && source[i] == '`' {
					i += 1
					col += 1
				}
				lex_error(filepath, line, start_col, "Unterminated or empty backtick identifier", tok_start, max(i - tok_start, 1))
				append(tokens, Token{kind = .Ident, lexeme = "$error", is_backtick = true, line = line, col = start_col, byte_offset = tok_start, byte_len = max(i - tok_start, 1)})
			} else {
				bt_lex := source[bt_start:i]
				i += 1
				col += 1
				append(tokens, Token{kind = .Ident, lexeme = bt_lex, is_backtick = true, line = line, col = start_col, byte_offset = tok_start, byte_len = i - tok_start})
			}
		case '"':
			if peek(source, i) == '"' && peek(source, i + 1) == '"' {
				i += 2
				col += 2
				str_val := lex_raw_triple_string(source, &i, &line, &col, start_col, tok_start, arena, filepath)
				append(tokens, Token{kind = .StringLit, lexeme = str_val, line = line, col = start_col, byte_offset = tok_start, byte_len = i - tok_start})
			} else {
				str_val := lex_string_literal(source, &i, &line, &col, arena, start_col)
				append(tokens, Token{kind = .StringLit, lexeme = str_val, line = line, col = start_col, byte_offset = tok_start, byte_len = i - tok_start})
			}
		case '\'':
			r := lex_char_literal(source, &i, line, &col, start_col)
			append(tokens, Token{kind = .CharLit, rune_val = r, line = line, col = start_col, byte_offset = tok_start, byte_len = i - tok_start})
		case:
			if is_alpha(c) {
				start := i - 1
				for is_alnum(peek(source, i)) {
					i += 1
					col += 1
				}
				lexeme := source[start:i]
				// `s"..."` and `s"""..."""` string interpolation
				if lexeme == "s" && peek(source, i) == '"' {
					if peek(source, i + 1) == '"' && peek(source, i + 2) == '"' {
						i += 3
						col += 3
						lex_interpolated_string(source, &i, &line, &col, start_col, arena, tokens, filepath, true)
					} else {
						i += 1 // consume opening '"'
						col += 1
						lex_interpolated_string(source, &i, &line, &col, start_col, arena, tokens, filepath, false)
					}
					continue
				}
				kind := keyword_or_ident(lexeme)
				append(tokens, Token{kind = kind, lexeme = lexeme, line = line, col = start_col, byte_offset = start, byte_len = i - start})
				continue
			}
			if is_digit(c) {
				start := i - 1
				is_float := false
				if c == '0' && (peek(source, i) == 'x' || peek(source, i) == 'X') {
					i += 1
					col += 1
					for is_hex_digit(peek(source, i)) || peek(source, i) == '_' {
						i += 1
						col += 1
					}
					if (peek(source, i) == 'u' || peek(source, i) == 'U') &&
					   (!is_alnum(peek(source, i + 1)) || ((peek(source, i + 1) == 'L' || peek(source, i + 1) == 'l') && !is_alnum(peek(source, i + 2)))) {
						i += 1
						col += 1
					}
					if peek(source, i) == 'L' || peek(source, i) == 'l' {
						i += 1
						col += 1
					}
				} else if c == '0' && (peek(source, i) == 'b' || peek(source, i) == 'B') {
					i += 1
					col += 1
					for peek(source, i) == '0' || peek(source, i) == '1' || peek(source, i) == '_' {
						i += 1
						col += 1
					}
					if (peek(source, i) == 'u' || peek(source, i) == 'U') &&
					   (!is_alnum(peek(source, i + 1)) || ((peek(source, i + 1) == 'L' || peek(source, i + 1) == 'l') && !is_alnum(peek(source, i + 2)))) {
						i += 1
						col += 1
					}
					if peek(source, i) == 'L' || peek(source, i) == 'l' {
						i += 1
						col += 1
					}
				} else if c == '0' && (peek(source, i) == 'o' || peek(source, i) == 'O') {
					i += 1
					col += 1
					for (peek(source, i) >= '0' && peek(source, i) <= '7') || peek(source, i) == '_' {
						i += 1
						col += 1
					}
					if (peek(source, i) == 'u' || peek(source, i) == 'U') &&
					   (!is_alnum(peek(source, i + 1)) || ((peek(source, i + 1) == 'L' || peek(source, i + 1) == 'l') && !is_alnum(peek(source, i + 2)))) {
						i += 1
						col += 1
					}
					if peek(source, i) == 'L' || peek(source, i) == 'l' {
						i += 1
						col += 1
					}
				} else {
					for is_digit(peek(source, i)) || peek(source, i) == '_' {
						i += 1
						col += 1
					}
					if peek(source, i) == '.' && is_digit(peek(source, i + 1)) {
						is_float = true
						i += 1
						col += 1
						for is_digit(peek(source, i)) || peek(source, i) == '_' {
							i += 1
							col += 1
						}
					}
					if peek(source, i) == 'e' || peek(source, i) == 'E' {
						next_e := peek(source, i + 1)
						has_exp := is_digit(next_e) || ((next_e == '+' || next_e == '-') && is_digit(peek(source, i + 2)))
						if has_exp {
							is_float = true
							i += 1
							col += 1
							if peek(source, i) == '+' || peek(source, i) == '-' {
								i += 1
								col += 1
							}
							for is_digit(peek(source, i)) || peek(source, i) == '_' {
								i += 1
								col += 1
							}
						}
					}
					if !is_float {
						if (peek(source, i) == 'u' || peek(source, i) == 'U') &&
						   (!is_alnum(peek(source, i + 1)) || ((peek(source, i + 1) == 'L' || peek(source, i + 1) == 'l') && !is_alnum(peek(source, i + 2)))) {
							i += 1
							col += 1
						}
						if peek(source, i) == 'L' || peek(source, i) == 'l' {
							i += 1
							col += 1
						}
					}
				}
				lexeme := source[start:i]
				kind: TokenKind = .FloatLit if is_float else .IntLit
				append(tokens, Token{kind = kind, lexeme = lexeme, line = line, col = start_col, byte_offset = start, byte_len = i - start})
				continue
			}
			if c < 0x20 || c == 0x7f {
				lex_error(filepath, line, start_col, fmt.tprintf("Unexpected control character (byte 0x%02x)", c), tok_start, 1)
			} else {
				lex_error(filepath, line, start_col, fmt.tprintf("Unexpected character '%c'", c), tok_start, 1)
			}
		}

		// Record exact byte span on punctuation/operator tokens appended in `switch c`
		for tidx := len_before; tidx < len(tokens^); tidx += 1 {
			if tokens[tidx].byte_len == 0 {
				#partial switch tokens[tidx].kind {
				case .Indent, .Dedent, .Newline, .Eof:
					tokens[tidx].byte_offset = tok_start
				case:
					tokens[tidx].byte_offset = tok_start
					tokens[tidx].byte_len = i - tok_start
				}
			}
		}
	}

	if emit_eof {
		if len(tokens) > 0 {
			last_k := tokens[len(tokens) - 1].kind
			if last_k != .Newline && last_k != .Indent && last_k != .Dedent {
				append(tokens, Token{kind = .Newline, lexeme = "\n", line = line, col = col, byte_offset = len(source), byte_len = 0})
			}
		}
		for len(region_stack) > 1 {
			r := builtin.pop(&region_stack)
			if r.kind == .Indented {
				append(tokens, Token{kind = .Dedent, lexeme = "", line = line, col = col, byte_offset = len(source), byte_len = 0})
			}
		}
		append(tokens, Token{kind = .Eof, lexeme = "", line = line, col = col, byte_offset = len(source), byte_len = 0})
	}
}

parse_escape_rune :: proc(source: string, i: ^int, col: ^int, line: int) -> rune {
	if i^ >= len(source) {
		lex_error(current_lex_filepath, line, col^, "Unterminated escape sequence")
		return 0
	}
	esc := source[i^]
	i^ += 1
	col^ += 1
	switch esc {
	case 'n':  return '\n'
	case 't':  return '\t'
	case 'r':  return '\r'
	case '\\': return '\\'
	case '"':  return '"'
	case '\'': return '\''
	case '0':  return 0
	case 'u':
		esc_col := col^ - 2
		hex_ok := i^ + 4 <= len(source)
		if hex_ok {
			for k in 0 ..< 4 {
				if !is_hex_digit(source[i^ + k]) {
					hex_ok = false
					break
				}
			}
		}
		if !hex_ok {
			lex_error(current_lex_filepath, line, esc_col, "Invalid unicode escape: expected '\\u' followed by exactly 4 hex digits")
			return '?'
		}
		hex := source[i^ : i^ + 4]
		i^ += 4
		col^ += 4
		val, _ := strconv.parse_u64_of_base(hex, 16)
		return rune(val)
	case:
		return rune(esc)
	}
}

lex_string_literal :: proc(source: string, i: ^int, line: ^int, col: ^int, arena: mem.Allocator, start_col: int = 0) -> string {
	start_line := line^
	b := strings.builder_make(arena)
	for i^ < len(source) {
		ch := source[i^]
		i^ += 1
		col^ += 1
		if ch == '"' {
			return strings.to_string(b)
		}
		if ch == '\\' {
			r := parse_escape_rune(source, i, col, line^)
			strings.write_rune(&b, r)
		} else {
			if ch == '\r' && peek(source, i^) == '\n' {
				continue
			}
			if ch == '\n' {
				line^ += 1
				col^ = 1
			}
			strings.write_byte(&b, ch)
		}
	}
	lex_error(current_lex_filepath, start_line, start_col, "Unterminated string literal")
	return strings.to_string(b)
}

lex_char_literal :: proc(source: string, i: ^int, line: int, col: ^int, start_col: int = 0) -> rune {
	if i^ >= len(source) || source[i^] == '\n' || source[i^] == '\r' {
		lex_error(current_lex_filepath, line, start_col, "Unterminated char literal")
		return 0
	}
	if source[i^] == '\'' {
		i^ += 1
		col^ += 1
		lex_error(current_lex_filepath, line, start_col, "Empty char literal")
		return 0
	}
	ch := source[i^]
	i^ += 1
	col^ += 1
	r: rune
	if ch == '\\' {
		r = parse_escape_rune(source, i, col, line)
	} else {
		decoded, width := utf8.decode_rune_in_string(source[i^ - 1:])
		r = decoded
		if width > 1 {
			i^ += width - 1
			col^ += width - 1
		}
	}
	if i^ >= len(source) || source[i^] != '\'' {
		lex_error(current_lex_filepath, line, start_col, "Unterminated char literal (expected closing ')")
		return r
	}
	i^ += 1
	col^ += 1
	return r
}

lex_raw_triple_string :: proc(
	source: string,
	i: ^int,
	line: ^int,
	col: ^int,
	start_col: int,
	start_byte: int,
	arena: mem.Allocator,
	filepath: string,
) -> string {
	start_line := line^
	b := strings.builder_make(arena)
	for i^ < len(source) {
		if source[i^] == '"' && peek(source, i^ + 1) == '"' && peek(source, i^ + 2) == '"' {
			// If >3 consecutive quotes appear (`""""`), leading quotes belong to the string
			for peek(source, i^ + 3) == '"' {
				strings.write_byte(&b, '"')
				i^ += 1
				col^ += 1
			}
			i^ += 3
			col^ += 3
			return strings.to_string(b)
		}
		ch := source[i^]
		i^ += 1
		col^ += 1
		if ch == '\r' && peek(source, i^) == '\n' {
			continue
		}
		if ch == '\n' {
			line^ += 1
			col^ = 1
		}
		strings.write_byte(&b, ch)
	}
	lex_error(filepath, start_line, max(start_col, 1), "Unterminated triple-quoted string literal (missing closing \"\"\")", start_byte, 3)
	return strings.to_string(b)
}

scan_interpolation_expr :: proc(
	source: string,
	i: ^int,
	line: ^int,
	col: ^int,
	open_col: int,
	open_byte: int,
	filepath: string,
) -> (string, bool) {
	start_line := line^
	expr_start := i^
	brace_depth := 1

	for i^ < len(source) && brace_depth > 0 {
		ec := source[i^]
		if ec == '/' && peek(source, i^ + 1) == '/' {
			i^ += 2
			col^ += 2
			for i^ < len(source) && source[i^] != '\n' {
				i^ += 1
				col^ += 1
			}
			continue
		}
		if ec == '/' && peek(source, i^ + 1) == '*' {
			i^ += 2
			col^ += 2
			skip_nested_block_comment(source, i, line, col, filepath)
			continue
		}
		if ec == '`' {
			i^ += 1
			col^ += 1
			for i^ < len(source) && source[i^] != '`' && source[i^] != '\n' {
				i^ += 1
				col^ += 1
			}
			if i^ < len(source) && source[i^] == '`' {
				i^ += 1
				col^ += 1
			}
			continue
		}
		if ec == '\'' {
			i^ += 1
			col^ += 1
			if i^ < len(source) && source[i^] == '\\' {
				i^ += 2
				col^ += 2
			} else if i^ < len(source) {
				i^ += 1
				col^ += 1
			}
			if i^ < len(source) && source[i^] == '\'' {
				i^ += 1
				col^ += 1
			}
			continue
		}
		if ec == '"' {
			is_interp := i^ > expr_start && source[i^ - 1] == 's' && (i^ - 1 == expr_start || !is_alnum(source[i^ - 2]))
			if peek(source, i^ + 1) == '"' && peek(source, i^ + 2) == '"' {
				i^ += 3
				col^ += 3
				for i^ < len(source) {
					if source[i^] == '"' && peek(source, i^ + 1) == '"' && peek(source, i^ + 2) == '"' && peek(source, i^ + 3) != '"' {
						i^ += 3
						col^ += 3
						break
					}
					if is_interp && source[i^] == '$' {
						if peek(source, i^ + 1) == '$' {
							i^ += 2
							col^ += 2
							continue
						}
						if peek(source, i^ + 1) == '{' {
							nested_col := col^
							nested_byte := i^
							i^ += 2
							col^ += 2
							_, _ = scan_interpolation_expr(source, i, line, col, nested_col, nested_byte, filepath)
							continue
						}
					}
					if source[i^] == '\n' {
						line^ += 1
						col^ = 0
					}
					i^ += 1
					col^ += 1
				}
				continue
			}
			i^ += 1
			col^ += 1
			for i^ < len(source) && source[i^] != '"' && source[i^] != '\n' {
				if source[i^] == '\\' {
					i^ += 2
					col^ += 2
					continue
				}
				if is_interp && source[i^] == '$' {
					if peek(source, i^ + 1) == '$' {
						i^ += 2
						col^ += 2
						continue
					}
					if peek(source, i^ + 1) == '{' {
						nested_col := col^
						nested_byte := i^
						i^ += 2
						col^ += 2
						_, _ = scan_interpolation_expr(source, i, line, col, nested_col, nested_byte, filepath)
						continue
					}
				}
				i^ += 1
				col^ += 1
			}
			if i^ < len(source) && source[i^] == '"' {
				i^ += 1
				col^ += 1
			}
			continue
		}
		if ec == '{' {
			brace_depth += 1
			i^ += 1
			col^ += 1
			continue
		}
		if ec == '}' {
			brace_depth -= 1
			if brace_depth == 0 {
				res := source[expr_start:i^]
				i^ += 1 // consume closing '}'
				col^ += 1
				return res, true
			}
			i^ += 1
			col^ += 1
			continue
		}
		if ec == '\n' {
			line^ += 1
			col^ = 1
			i^ += 1
			continue
		}
		i^ += 1
		col^ += 1
	}

	lex_error(filepath, start_line, max(open_col, 1), "Unterminated '${...}' in string interpolation (missing '}')", open_byte, 2)
	return source[expr_start:i^], false
}

lex_interpolated_string :: proc(
	source: string,
	i: ^int,
	line: ^int,
	col: ^int,
	start_col: int,
	arena: mem.Allocator,
	tokens: ^[dynamic]Token,
	filepath: string = "<input>",
	is_raw_triple: bool = false,
) {
	start_line := line^
	append(tokens, Token{kind = .LParen, lexeme = "(", line = line^, col = start_col})
	lit := strings.builder_make(arena)
	part_count := 0
	reported_unclosed_interp := false

	flush_lit :: proc(
		lit: ^strings.Builder,
		part_count: ^int,
		line: int,
		col: int,
		arena: mem.Allocator,
		tokens: ^[dynamic]Token,
	) {
		if strings.builder_len(lit^) > 0 {
			if part_count^ > 0 {
				append(tokens, Token{kind = .Plus, lexeme = "+", line = line, col = col})
			}
			s := strings.clone(strings.to_string(lit^), arena)
			append(tokens, Token{kind = .StringLit, lexeme = s, line = line, col = col})
			strings.builder_reset(lit)
			part_count^ += 1
		}
	}

	for i^ < len(source) {
		if is_raw_triple {
			if source[i^] == '"' && peek(source, i^ + 1) == '"' && peek(source, i^ + 2) == '"' {
				for peek(source, i^ + 3) == '"' {
					strings.write_byte(&lit, '"')
					i^ += 1
					col^ += 1
				}
				i^ += 3
				col^ += 3
				flush_lit(&lit, &part_count, line^, col^, arena, tokens)
				if part_count == 0 {
					append(tokens, Token{kind = .StringLit, lexeme = "", line = line^, col = col^})
				}
				append(tokens, Token{kind = .RParen, lexeme = ")", line = line^, col = col^, byte_offset = i^})
				return
			}
		}

		ch := source[i^]
		i^ += 1
		col^ += 1
		if !is_raw_triple && ch == '"' {
			flush_lit(&lit, &part_count, line^, col^, arena, tokens)
			if part_count == 0 {
				append(tokens, Token{kind = .StringLit, lexeme = "", line = line^, col = col^, byte_offset = i^})
			}
			append(tokens, Token{kind = .RParen, lexeme = ")", line = line^, col = col^, byte_offset = i^})
			return
		}
		if !is_raw_triple && ch == '\\' {
			r := parse_escape_rune(source, i, col, line^)
			strings.write_rune(&lit, r)
			continue
		}
		if ch == '$' {
			if peek(source, i^) == '$' {
				i^ += 1
				col^ += 1
				strings.write_byte(&lit, '$')
				continue
			}
			if peek(source, i^) == '{' {
				flush_lit(&lit, &part_count, line^, col^, arena, tokens)
				open_interp_col := max(col^ - 1, 1)
				open_interp_byte := max(i^ - 1, 0)
				i^ += 1 // skip '{'
				col^ += 1
				expr_byte_start := i^
				expr_line, expr_col := line^, col^
				inner_src, interp_closed := scan_interpolation_expr(source, i, line, col, open_interp_col, open_interp_byte, filepath)
				if !interp_closed {
					reported_unclosed_interp = true
					break
				}
				if part_count > 0 {
					append(tokens, Token{kind = .Plus, lexeme = "+", line = line^, col = col^})
				}

				append(tokens, Token{kind = .Ident, lexeme = "__str", line = line^, col = col^})
				append(tokens, Token{kind = .LParen, lexeme = "(", line = line^, col = col^})
				wrapped_src := strings.concatenate({"{", inner_src, "}"}, arena)
				sub_toks := make([dynamic]Token, 0, 16)
				defer delete(sub_toks)
				lex_into(wrapped_src, arena, &sub_toks, false, filepath)
				for st in sub_toks {
					// Re-base sub-lexer positions (relative to the synthetic `{...}` snippet) onto the file
					adj := st
					if adj.line == 1 {
						adj.col += expr_col - 2
					}
					adj.line += expr_line - 1
					adj.byte_offset += expr_byte_start - 1
					append(tokens, adj)
				}
				append(tokens, Token{kind = .RParen, lexeme = ")", line = line^, col = col^})
				part_count += 1
				continue
			}
			if is_alpha(peek(source, i^)) {
				flush_lit(&lit, &part_count, line^, col^, arena, tokens)
				if part_count > 0 {
					append(tokens, Token{kind = .Plus, lexeme = "+", line = line^, col = col^})
				}
				id_start := i^
				id_col := col^
				for is_alnum(peek(source, i^)) {
					i^ += 1
					col^ += 1
				}
				id_lex := source[id_start:i^]
				append(tokens, Token{kind = .Ident, lexeme = "__str", line = line^, col = col^})
				append(tokens, Token{kind = .LParen, lexeme = "(", line = line^, col = col^})
				append(tokens, Token{kind = .Ident, lexeme = id_lex, line = line^, col = id_col, byte_offset = id_start, byte_len = i^ - id_start})
				append(tokens, Token{kind = .RParen, lexeme = ")", line = line^, col = col^})
				part_count += 1
				continue
			}
		}
		if ch == '\r' && peek(source, i^) == '\n' {
			continue
		}
		if ch == '\n' {
			line^ += 1
			col^ = 1
		}
		strings.write_byte(&lit, ch)
	}
	if !reported_unclosed_interp {
		lex_error(filepath, start_line, start_col, "Unterminated interpolated string")
	}
	flush_lit(&lit, &part_count, line^, col^, arena, tokens)
	if part_count == 0 {
		append(tokens, Token{kind = .StringLit, lexeme = "", line = line^, col = col^})
	}
	append(tokens, Token{kind = .RParen, lexeme = ")", line = line^, col = col^, byte_offset = i^})
}

is_alpha :: proc(c: u8) -> bool {
	return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c == '_'
}

is_digit :: proc(c: u8) -> bool {
	return c >= '0' && c <= '9'
}

is_hex_digit :: proc(c: u8) -> bool {
	return is_digit(c) || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F')
}

is_alnum :: proc(c: u8) -> bool {
	return is_alpha(c) || is_digit(c)
}

keyword_or_ident :: proc(s: string) -> TokenKind {
	switch s {
	case "package":  return .KwPackage
	case "import":   return .KwImport
	case "using":    return .KwUsing
	case "comptime": return .KwComptime
	case "class":    return .KwClass
	case "object":   return .KwObject
	case "enum":     return .KwEnum
	case "sealed":   return .KwSealed
	case "trait":    return .KwTrait
	case "extends":  return .KwExtends
	case "with":     return .KwWith
	case "override": return .KwOverride
	case "type":     return .KwType
	case "case":     return .KwCase
	case "match":    return .KwMatch
	case "def":      return .KwDef
	case "val":      return .KwVal
	case "var":      return .KwVar
	case "private":  return .KwPrivate
	case "new":      return .KwNew
	case "if":       return .KwIf
	case "then":     return .KwThen
	case "else":     return .KwElse
	case "while":    return .KwWhile
	case "do":       return .KwDo
	case "for":      return .KwFor
	case "yield":    return .KwYield
	case "return":   return .KwReturn
	case "break":    return .KwBreak
	case "continue":  return .KwContinue
	case "defer":     return .KwDefer
	case "extension": return .KwExtension
	case "true":     return .KwTrue
	case "false":    return .KwFalse
	case "Nil":      return .KwNil
	case "null":     return .KwNull
	case "let":      return .KeywordLet
	case "elif":     return .KeywordElif
	case "end":      return .KeywordEnd
	case:            return .Ident
	}
}

// Exhaustive over `TokenKind` so adding a new keyword `TokenKind` fails compilation until classified here.
token_kind_active_keyword :: proc(k: TokenKind) -> (string, bool) {
	switch k {
	case .KwPackage:   return "package", true
	case .KwImport:    return "import", true
	case .KwUsing:     return "using", true
	case .KwComptime:  return "comptime", true
	case .KwClass:     return "class", true
	case .KwObject:    return "object", true
	case .KwEnum:      return "enum", true
	case .KwCase:      return "case", true
	case .KwMatch:     return "match", true
	case .KwDef:       return "def", true
	case .KwVal:       return "val", true
	case .KwVar:       return "var", true
	case .KwPrivate:   return "private", true
	case .KwNew:       return "new", true
	case .KwIf:        return "if", true
	case .KwThen:      return "then", true
	case .KwElse:      return "else", true
	case .KwWhile:     return "while", true
	case .KwDo:        return "do", true
	case .KwFor:       return "for", true
	case .KwReturn:    return "return", true
	case .KwTrue:      return "true", true
	case .KwFalse:     return "false", true
	case .KwNil:       return "Nil", true
	case .KwNull:      return "null", true
	case .KwSealed:    return "sealed", true
	case .KwTrait:     return "trait", true
	case .KwExtends:   return "extends", true
	case .KwWith:      return "with", true
	case .KwOverride:  return "override", true
	case .KwType:      return "type", true
	case .KwYield:     return "yield", true
	case .KwBreak:     return "break", true
	case .KwContinue:  return "continue", true
	case .KwDefer:     return "defer", true
	case .KwExtension: return "extension", true
	case .KeywordLet:  return "let", true
	case .KeywordElif: return "elif", true
	case .KeywordEnd:  return "end", true
	case .Ident, .IntLit, .FloatLit, .StringLit, .CharLit, .Newline, .Indent, .Dedent,
	     .LParen, .RParen, .LBracket, .RBracket, .LBrace, .RBrace,
	     .Colon, .ColonColon, .Comma, .Dot, .Semicolon, .At, .Question,
	     .FatArrow, .LeftArrow, .RightArrow, .Subtype, .CustomOp,
	     .Plus, .Minus, .Star, .Slash, .Percent,
	     .PlusEq, .MinusEq, .StarEq, .SlashEq, .PercentEq,
	     .Amp, .AmpEq, .Pipe, .PipeEq, .Caret, .CaretEq, .Tilde,
	     .Shl, .ShlEq, .Shr, .ShrEq, .UShr, .UShrEq,
	     .Eq, .EqEq, .NotEq, .Lt, .Le, .Gt, .Ge, .Bang, .AndAnd, .OrOr,
	     .Eof:
		return "", false
	}
	return "", false
}

collect_active_keywords :: proc(alloc: mem.Allocator) -> []string {
	out := make([dynamic]string, 0, 36, alloc)
	for tk in TokenKind {
		if kw, ok := token_kind_active_keyword(tk); ok {
			append(&out, kw)
		}
	}
	return out[:]
}

// Exhaustive over `TokenKind` so adding a new operator `TokenKind` fails compilation until classified here.
collect_active_operators :: proc(alloc: mem.Allocator) -> []string {
	out := make([dynamic]string, 0, 44, alloc)
	for tk in TokenKind {
		switch tk {
		case .ColonColon: append(&out, "::")
		case .At:         append(&out, "@")
		case .Question:   append(&out, "?")
		case .FatArrow:   append(&out, "=>")
		case .LeftArrow:  append(&out, "<-")
		case .RightArrow: append(&out, "->")
		case .Subtype:    append(&out, "<:")
		case .CustomOp:   append(&out, "++", "**", "|>", "~>", "<->", "<+>", "<|>")
		case .Plus:       append(&out, "+")
		case .Minus:      append(&out, "-")
		case .Star:       append(&out, "*")
		case .Slash:      append(&out, "/")
		case .Percent:    append(&out, "%")
		case .PlusEq:     append(&out, "+=")
		case .MinusEq:    append(&out, "-=")
		case .StarEq:     append(&out, "*=")
		case .SlashEq:    append(&out, "/=")
		case .PercentEq:  append(&out, "%=")
		case .Amp:        append(&out, "&")
		case .AmpEq:      append(&out, "&=")
		case .Pipe:       append(&out, "|")
		case .PipeEq:     append(&out, "|=")
		case .Caret:      append(&out, "^")
		case .CaretEq:    append(&out, "^=")
		case .Tilde:      append(&out, "~")
		case .Shl:        append(&out, "<<")
		case .ShlEq:      append(&out, "<<=")
		case .Shr:        append(&out, ">>")
		case .ShrEq:      append(&out, ">>=")
		case .UShr:       append(&out, ">>>")
		case .UShrEq:     append(&out, ">>>=")
		case .Eq:         append(&out, "=")
		case .EqEq:       append(&out, "==")
		case .NotEq:      append(&out, "!=")
		case .Lt:         append(&out, "<")
		case .Le:         append(&out, "<=")
		case .Gt:         append(&out, ">")
		case .Ge:         append(&out, ">=")
		case .Bang:       append(&out, "!")
		case .AndAnd:     append(&out, "&&")
		case .OrOr:       append(&out, "||")
		case .Ident, .IntLit, .FloatLit, .StringLit, .CharLit, .Newline, .Indent, .Dedent,
		     .KwPackage, .KwImport, .KwUsing, .KwComptime, .KwClass, .KwObject, .KwEnum, .KwCase,
		     .KwMatch, .KwDef, .KwVal, .KwVar, .KwPrivate, .KwNew, .KwIf, .KwThen, .KwElse,
		     .KwWhile, .KwDo, .KwFor, .KwReturn, .KwTrue, .KwFalse, .KwNil, .KwNull, .KwSealed, .KwTrait,
		     .KwExtends, .KwWith, .KwOverride, .KwType, .KwYield, .KwBreak, .KwContinue,
		     .KwDefer, .KwExtension, .KeywordLet, .KeywordElif, .KeywordEnd,
		     .LParen, .RParen, .LBracket, .RBracket, .LBrace, .RBrace,
		     .Colon, .Comma, .Dot, .Semicolon, .Eof:
			// Not an operator token
		}
	}
	return out[:]
}

peek :: proc(source: string, i: int) -> u8 {
	if i >= len(source) do return 0
	return source[i]
}

match_char :: proc(expected: u8, source: string, i_ptr: ^int, col_ptr: ^int) -> bool {
	if peek(source, i_ptr^) == expected {
		i_ptr^ += 1
		col_ptr^ += 1
		return true
	}
	return false
}
