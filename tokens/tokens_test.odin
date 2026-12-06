package tokens

import "core:mem/virtual"
import "core:testing"

import "../utils"

@(test)
test_keywords_and_operators :: proc(t: ^testing.T) {
	arena := utils.make_arena()
	alloc := virtual.arena_allocator(arena)
	defer {
		free_allocated_dyn_arrs()
		virtual.arena_free_all(arena)
		virtual.arena_destroy(arena)
		free(arena)
	}

	src := `val x = 0x10 + 0b11
var y = x << 2
defer cleanup()
`
	toks := lex(src, alloc, "unit_tok.st")
	defer free(toks)

	testing.expect(t, len(toks^) >= 12, "Expected token stream for declarations")
	testing.expect_value(t, toks[0].kind, TokenKind.KwVal)
	testing.expect_value(t, toks[1].lexeme, "x")
	testing.expect_value(t, toks[3].kind, TokenKind.IntLit)
	testing.expect_value(t, toks[4].kind, TokenKind.Plus)
	testing.expect_value(t, toks[5].kind, TokenKind.IntLit)

	found_shl := false
	found_defer := false
	for tk in toks^ {
		if tk.kind == .Shl do found_shl = true
		if tk.kind == .KwDefer do found_defer = true
	}
	testing.expect(t, found_shl, "Expected '<<' Shl token")
	testing.expect(t, found_defer, "Expected 'defer' KwDefer token")
}

@(test)
test_string_escapes_and_raw_literals :: proc(t: ^testing.T) {
	arena := utils.make_arena()
	alloc := virtual.arena_allocator(arena)
	defer {
		free_allocated_dyn_arrs()
		virtual.arena_free_all(arena)
		virtual.arena_destroy(arena)
		free(arena)
	}

	src := "\"a\\nb\\t\\u03bb\" \"\"\"raw\\nline\"\"\""
	toks := lex(src, alloc, "str_tok.st")
	defer free(toks)

	str_count := 0
	for tk in toks^ {
		if tk.kind == .StringLit {
			if str_count == 0 {
				testing.expect_value(t, tk.lexeme, "a\nb\t\u03bb")
			} else if str_count == 1 {
				testing.expect_value(t, tk.lexeme, "raw\\nline")
			}
			str_count += 1
		}
	}
	testing.expect_value(t, str_count, 2)
}

@(test)
test_shebang_and_utf8_bom_at_file_start :: proc(t: ^testing.T) {
	arena := utils.make_arena()
	alloc := virtual.arena_allocator(arena)
	defer {
		free_allocated_dyn_arrs()
		virtual.arena_free_all(arena)
		virtual.arena_destroy(arena)
		free(arena)
	}

	// Standard LF shebang preserves 1-based line numbers on subsequent lines
	src_lf := "#!/usr/bin/env stock\nval answer = 42\n"
	toks_lf := lex(src_lf, alloc, "script.st")
	defer free(toks_lf)
	testing.expect(t, len(toks_lf^) >= 5, "Expected tokens after LF shebang")
	testing.expect_value(t, toks_lf[0].kind, TokenKind.KwVal)
	testing.expect_value(t, toks_lf[0].line, 2)
	testing.expect_value(t, toks_lf[0].col, 1)

	// UTF-8 BOM + CRLF shebang
	src_bom_crlf := "\xef\xbb\xbf#!/usr/bin/env stock\r\ndef greet(): Int =\r\n\t7\r\n"
	toks_crlf := lex(src_bom_crlf, alloc, "bom_script.st")
	defer free(toks_crlf)
	testing.expect(t, len(toks_crlf^) >= 7, "Expected tokens after BOM + CRLF shebang")
	testing.expect_value(t, toks_crlf[0].kind, TokenKind.KwDef)
	testing.expect_value(t, toks_crlf[0].line, 2)
	testing.expect_value(t, toks_crlf[0].col, 1)

	// Shebang-only file without trailing newline produces clean Eof
	toks_only := lex("#!/usr/bin/env stock", alloc, "empty_script.st")
	defer free(toks_only)
	testing.expect_value(t, len(toks_only^), 1)
	testing.expect_value(t, toks_only[0].kind, TokenKind.Eof)
}
