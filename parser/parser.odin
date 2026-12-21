package parser

import "core:fmt"
import "core:mem"
import "core:strconv"
import "core:strings"

import "../ast"
import tok "../tokens"

Parser :: struct {
	tokens:             ^[]tok.Token,
	current:            int,
	arena:              mem.Allocator,
	filepath:           string,
	placeholder_seen:   int,
	ph_counter:         int,
	panic_mode:         bool,
	panic_line:         int,
	disallow_colon_arg: bool,
	in_call_arg:        bool,
	in_paren_group:     bool,
}

tok_span :: proc(t: tok.Token) -> ast.ByteSpan {
	return ast.ByteSpan{start = t.byte_offset, end = t.byte_offset + t.byte_len}
}

decl_full_span :: proc(p: ^Parser, start_byte: int, name_span: ast.ByteSpan = {}) -> ast.ByteSpan {
	s := start_byte
	e := start_byte
	if p.current > 0 {
		for idx := p.current - 1; idx >= 0; idx -= 1 {
			t := p.tokens[idx]
			#partial switch t.kind {
			case .Newline, .Indent, .Dedent, .Eof:
				continue
			}
			e = max(e, t.byte_offset + t.byte_len)
			break
		}
	}
	if name_span.end > name_span.start {
		s = min(s, name_span.start)
		e = max(e, name_span.end)
	}
	return ast.ByteSpan{start = s, end = max(e, s)}
}

init_parser :: proc(tokens: ^[]tok.Token, arena: mem.Allocator, filepath: string = "<input>") -> ^Parser {
	p := new(Parser, arena)
	p^ = Parser {
		tokens   = tokens,
		current  = 0,
		arena    = arena,
		filepath = filepath,
	}
	return p
}

// Lexes and parses the source file at `filepath` into an AST program.
parse_file :: proc(filepath: string, arena: mem.Allocator) -> ^ast.StProgram {
	toks := tok.lex_file(filepath, arena)
	defer free(toks)
	p := init_parser(toks, arena, filepath)
	return parse_st_program(p)
}

// Lexes and parses an in-memory StOck source string (e.g. a `.star` interface stub).
parse_source :: proc(src: string, filepath: string, arena: mem.Allocator) -> ^ast.StProgram {
	toks := tok.lex(src, arena, filepath)
	defer free(toks)
	p := init_parser(toks, arena, filepath)
	return parse_st_program(p)
}

// ============================================================================
// Top-level StOck (.st) Parser
// ============================================================================

parse_st_program :: proc(p: ^Parser) -> ^ast.StProgram {
	pkg_name := ""
	imports := make([dynamic]ast.StImportDecl, 0, p.arena)
	decls := make([dynamic]ast.StTopDecl, 0, p.arena)

	skip_newlines(p)
	if match(p, .KwPackage) {
		pkg_name = parse_dotted_ident(p, "Expected package name after 'package'")
		skip_newlines(p)
	}

	for !is_at_end(p) {
		iter_before := p.current
		p.panic_mode = false
		if check(p, .KwImport) || (check(p, .KwUsing) && peek_offset(p, 1).kind == .KwImport) {
			parse_import_decls(p, &imports)
			if p.panic_mode {
				synchronize_stmt(p)
			}
			skip_newlines(p)
			if p.current == iter_before && !is_at_end(p) {
				_ = advance(p)
			}
			continue
		}
		decl := parse_top_decl(p)
		append(&decls, decl)
		if p.panic_mode {
			synchronize_stmt(p)
		}
		skip_newlines(p)
		if p.current == iter_before && !is_at_end(p) {
			_ = advance(p)
		}
	}

	prog := new(ast.StProgram, p.arena)
	prog.Filepath = p.filepath
	prog.PackageName = pkg_name
	prog.Imports = imports[:]
	prog.Decls = decls[:]
	return prog
}

parse_dotted_ident :: proc(p: ^Parser, err_msg: string) -> string {
	first := consume(p, .Ident, err_msg).lexeme
	if !check(p, .Dot) {
		return first
	}
	b := strings.builder_make(p.arena)
	strings.write_string(&b, first)
	for match(p, .Dot) {
		seg := consume(p, .Ident, "Expected identifier after '.'").lexeme
		strings.write_byte(&b, '/')
		strings.write_string(&b, seg)
	}
	return strings.to_string(b)
}

parse_import_selector_brace :: proc(p: ^Parser) -> ([]ast.StImportSelector, bool) {
	sels := make([dynamic]ast.StImportSelector, 0, p.arena)
	has_wildcard := false
	skip_newlines(p)
	for !check(p, .RBrace) && !is_at_end(p) {
		if match(p, .Star) {
			has_wildcard = true
			append(&sels, ast.StImportSelector{IsWildcard = true})
		} else if check(p, .Ident) && peek(p).lexeme == "_" {
			advance(p)
			has_wildcard = true
			append(&sels, ast.StImportSelector{IsWildcard = true})
		} else {
			orig_tok := consume(p, .Ident, "Expected imported symbol name in '{...}'")
			orig := orig_tok.lexeme
			sel_span := tok_span(orig_tok)
			local := orig
			if check(p, .Ident) && peek(p).lexeme == "as" {
				advance(p)
				if match(p, .Star) {
					local = "_"
				} else {
					local = consume(p, .Ident, "Expected alias after 'as'").lexeme
				}
			} else if match(p, .FatArrow) {
				local = consume(p, .Ident, "Expected alias after '=>'").lexeme
			}
			append(&sels, ast.StImportSelector{OrigName = orig, LocalName = local, Span = sel_span})
		}
		if p.panic_mode do break
		if !match(p, .Comma) {
			skip_newlines(p)
			break
		}
		skip_newlines(p)
	}
	consume(p, .RBrace, "Expected '}' after selective import list")
	return sels[:], has_wildcard
}

parse_single_import_spec :: proc(p: ^Parser, is_using: bool) -> ast.StImportDecl {
	start_tok := peek(p)
	imp_line := start_tok.line
	imp_col := start_tok.col
	spec_start := start_tok.byte_offset
	// `import "path"`
	if check(p, .StringLit) {
		ptok := advance(p)
		ps := tok_span(ptok)
		return ast.StImportDecl{Path = ptok.lexeme, Alias = "", IsUsing = is_using, Line = imp_line, Col = ptok.col, PathSpan = ps, Span = decl_full_span(p, spec_start, ps)}
	}
	// `import alias "path"` or `import alias pkg` or `import pkg.sub.{A, B}`
	first_tok := consume(p, .Ident, "Expected package name or string path after 'import'")
	first_id := first_tok.lexeme
	imp_col = first_tok.col
	path_span := tok_span(first_tok)
	if p.panic_mode {
		return ast.StImportDecl{Path = first_id, IsUsing = is_using, Line = imp_line, Col = imp_col, PathSpan = path_span, Span = decl_full_span(p, spec_start, path_span)}
	}
	if check(p, .StringLit) {
		ptok := advance(p)
		ps := tok_span(ptok)
		return ast.StImportDecl{Path = ptok.lexeme, Alias = first_id, IsUsing = is_using, Line = imp_line, Col = ptok.col, PathSpan = ps, Span = decl_full_span(p, spec_start, ps)}
	}
	if check(p, .Ident) && peek(p).lexeme == "as" {
		advance(p)
		alias_name := consume(p, .Ident, "Expected alias name after 'as'").lexeme
		return ast.StImportDecl{Path = first_id, Alias = alias_name, IsUsing = is_using, Line = imp_line, Col = imp_col, PathSpan = path_span, Span = decl_full_span(p, spec_start, path_span)}
	}
	if check(p, .Ident) {
		t_tok := peek(p)
		t_start := t_tok.byte_offset
		target := parse_dotted_ident(p, "Expected package path after import alias")
		ps := ast.ByteSpan{start = t_start, end = current_token_end(p, t_start)}
		return ast.StImportDecl{Path = target, Alias = first_id, IsUsing = is_using, Line = imp_line, Col = t_tok.col, PathSpan = ps, Span = decl_full_span(p, spec_start, ps)}
	}
	if match(p, .Dot) {
		if match(p, .Star) {
			return ast.StImportDecl{Path = first_id, Alias = "", IsUsing = true, Line = imp_line, Col = imp_col, PathSpan = path_span, Span = decl_full_span(p, spec_start, path_span)}
		}
		if check(p, .Ident) && peek(p).lexeme == "_" {
			advance(p)
			return ast.StImportDecl{Path = first_id, Alias = "", IsUsing = true, Line = imp_line, Col = imp_col, PathSpan = path_span, Span = decl_full_span(p, spec_start, path_span)}
		}
		if match(p, .LBrace) {
			sels, has_wild := parse_import_selector_brace(p)
			return ast.StImportDecl{
				Path      = first_id,
				IsUsing   = is_using || has_wild,
				Selectors = sels,
				Line      = imp_line,
				Col       = imp_col,
				PathSpan  = path_span,
				Span      = decl_full_span(p, spec_start, path_span),
			}
		}
		if tok.is_diagnostic_capture_mode() && (!check(p, .Ident) || peek(p).line > imp_line) {
			syntax_error(p, "Expected identifier, '*', or '{' after '.' in import")
			p.panic_mode = false
			return ast.StImportDecl{Path = first_id, Alias = "", IsUsing = is_using, Line = imp_line, Col = imp_col, PathSpan = path_span, Span = decl_full_span(p, spec_start, path_span)}
		}

		b := strings.builder_make(p.arena)
		strings.write_string(&b, first_id)
		strings.write_byte(&b, '/')
		seg_tok := consume(p, .Ident, "Expected identifier after '.' in import")
		strings.write_string(&b, seg_tok.lexeme)
		path_span.end = max(path_span.end, seg_tok.byte_offset + seg_tok.byte_len)
		for match(p, .Dot) {
			if match(p, .Star) {
				return ast.StImportDecl{Path = strings.to_string(b), Alias = "", IsUsing = true, Line = imp_line, Col = imp_col, PathSpan = path_span, Span = decl_full_span(p, spec_start, path_span)}
			}
			if check(p, .Ident) && peek(p).lexeme == "_" {
				advance(p)
				return ast.StImportDecl{Path = strings.to_string(b), Alias = "", IsUsing = true, Line = imp_line, Col = imp_col, PathSpan = path_span, Span = decl_full_span(p, spec_start, path_span)}
			}
			if match(p, .LBrace) {
				sels, has_wild := parse_import_selector_brace(p)
				return ast.StImportDecl{
					Path      = strings.to_string(b),
					IsUsing   = is_using || has_wild,
					Selectors = sels,
					Line      = imp_line,
					Col       = imp_col,
					PathSpan  = path_span,
					Span      = decl_full_span(p, spec_start, path_span),
				}
			}
			if tok.is_diagnostic_capture_mode() && (!check(p, .Ident) || peek(p).line > imp_line) {
				syntax_error(p, "Expected identifier, '*', or '{' after '.' in import")
				p.panic_mode = false
				break
			}
			next_tok := consume(p, .Ident, "Expected identifier after '.' in import")
			strings.write_byte(&b, '/')
			strings.write_string(&b, next_tok.lexeme)
			path_span.end = max(path_span.end, next_tok.byte_offset + next_tok.byte_len)
		}
		alias_override := ""
		if check(p, .Ident) && peek(p).lexeme == "as" {
			advance(p)
			alias_override = consume(p, .Ident, "Expected alias after 'as'").lexeme
		}
		return ast.StImportDecl{Path = strings.to_string(b), Alias = alias_override, IsUsing = is_using, Line = imp_line, Col = imp_col, PathSpan = path_span, Span = decl_full_span(p, spec_start, path_span)}
	}
	return ast.StImportDecl{Path = first_id, Alias = "", IsUsing = is_using, Line = imp_line, Col = imp_col, PathSpan = path_span, Span = decl_full_span(p, spec_start, path_span)}
}

current_token_end :: proc(p: ^Parser, fallback: int) -> int {
	if p.current > 0 {
		prev := p.tokens[p.current - 1]
		return max(fallback, prev.byte_offset + prev.byte_len)
	}
	return fallback
}

parse_import_decls :: proc(p: ^Parser, imports: ^[dynamic]ast.StImportDecl) {
	is_using := match(p, .KwUsing)
	consume(p, .KwImport, "Expected 'import'")
	// Go-style grouped `import ( ... )`
	if match(p, .LParen) {
		skip_newlines(p)
		for !check(p, .RParen) && !is_at_end(p) {
			item_using := is_using || match(p, .KwUsing)
			append(imports, parse_single_import_spec(p, item_using))
			_ = match(p, .Comma)
			skip_newlines(p)
		}
		consume(p, .RParen, "Expected ')' after import group")
		return
	}
	for {
		append(imports, parse_single_import_spec(p, is_using))
		if !match(p, .Comma) do break
	}
}

parse_type_params :: proc(p: ^Parser) -> []string {
	tparams, _ := parse_type_params_with_bounds(p)
	return tparams
}

parse_type_params_with_bounds :: proc(p: ^Parser) -> ([]string, []ast.StTypeBound) {
	if !match(p, .LBracket) {
		return nil, nil
	}
	tparams := make([dynamic]string, 0, p.arena)
	tbounds := make([dynamic]ast.StTypeBound, 0, p.arena)
	if !check(p, .RBracket) {
		for {
			if check(p, .Plus) || check(p, .Minus) {
				vtok := advance(p)
				syntax_error_token(p, vtok, fmt.tprintf("variance annotation '%s' on type parameter is not supported; generic type parameters are invariant", vtok.lexeme))
			}
			tp := consume(p, .Ident, "Expected type parameter name").lexeme
			// Optional upper/context bound `<: Bound` or `: ContextBound`
			if match(p, .Subtype) {
				bt := parse_type(p)
				append(&tbounds, ast.StTypeBound{Param = tp, Bound = bt})
			} else if check(p, .Lt) && peek_offset(p, 1).kind == .Colon {
				advance(p)
				advance(p)
				bt := parse_type(p)
				append(&tbounds, ast.StTypeBound{Param = tp, Bound = bt})
			} else if match(p, .Colon) {
				bt := parse_type(p)
				append(&tbounds, ast.StTypeBound{Param = tp, Bound = bt})
			}
			append(&tparams, tp)
			if !match(p, .Comma) do break
		}
	}
	consume(p, .RBracket, "Expected ']' after type parameters")
	return tparams[:], tbounds[:]
}

parse_extends_parent_name :: proc(p: ^Parser) -> (string, ^ast.StType) {
	first := consume(p, .Ident, "Expected parent trait/type name after 'extends'").lexeme
	name := first
	for match(p, .Dot) {
		sub := consume(p, .Ident, "Expected type name after '.'").lexeme
		name = fmt.aprintf("%s.%s", name, sub, allocator = p.arena)
	}
	var_targs: []^ast.StType = nil
	if match(p, .LBracket) {
		targs := make([dynamic]^ast.StType, 0, p.arena)
		if !check(p, .RBracket) {
			for {
				append(&targs, parse_type(p))
				if !match(p, .Comma) do break
			}
		}
		consume(p, .RBracket, "Expected ']' after parent type arguments")
		var_targs = targs[:]
	}
	if match(p, .LParen) {
		lp_tok := previous(p)
		if !check(p, .RParen) {
			for {
				_ = parse_st_expr(p)
				if !match(p, .Comma) || p.panic_mode do break
			}
		}
		consume(p, .RParen, "Expected ')' after parent arguments")
		syntax_error_token(p, lp_tok, fmt.tprintf("parent trait '%s' cannot take constructor arguments in 'extends'", name))
	}
	pt := new(ast.StType, p.arena)
	pt^ = ast.StNamedType{Name = name, TypeArgs = var_targs}
	return name, pt
}

parse_extends_clause :: proc(p: ^Parser) -> ([]string, []^ast.StType) {
	if !match(p, .KwExtends) {
		return nil, nil
	}
	parents := make([dynamic]string, 0, p.arena)
	ptypes := make([dynamic]^ast.StType, 0, p.arena)
	nm, pt := parse_extends_parent_name(p)
	append(&parents, nm)
	append(&ptypes, pt)
	for match(p, .Comma, .KwWith) {
		nm2, pt2 := parse_extends_parent_name(p)
		append(&parents, nm2)
		append(&ptypes, pt2)
	}
	return parents[:], ptypes[:]
}

DeclAnnotations :: struct {
	is_main:     bool,
	is_test:     bool,
	is_tailrec:  bool,
	test_label:  string,
	first_tok:   tok.Token,
	has_any:     bool,
}

parse_decl_annotations :: proc(p: ^Parser) -> (anns: DeclAnnotations) {
	for match(p, .At) {
		at_tok := previous(p)
		ann_tok := consume(p, .Ident, "Expected annotation name after '@'")
		ann := ann_tok.lexeme
		if !anns.has_any {
			anns.first_tok = at_tok
			anns.has_any = true
		}
		switch ann {
		case "main":
			anns.is_main = true
			if match(p, .LParen) {
				lp := previous(p)
				for !check(p, .RParen) && !is_at_end(p) {
					_ = advance(p)
				}
				consume(p, .RParen, "Expected ')' after '@main' arguments")
				syntax_error_token(p, lp, "'@main' does not take arguments")
			}
		case "tailrec":
			anns.is_tailrec = true
			if match(p, .LParen) {
				lp := previous(p)
				for !check(p, .RParen) && !is_at_end(p) {
					_ = advance(p)
				}
				consume(p, .RParen, "Expected ')' after '@tailrec' arguments")
				syntax_error_token(p, lp, "'@tailrec' does not take arguments")
			}
		case "test":
			anns.is_test = true
			if match(p, .LParen) {
				if check(p, .StringLit) {
					anns.test_label = advance(p).lexeme
				} else {
					syntax_error(p, "Expected string literal description inside @test(\"...\")")
				}
				consume(p, .RParen, "Expected ')' after @test argument")
			}
		case:
			if match(p, .LParen) {
				for !check(p, .RParen) && !is_at_end(p) {
					_ = advance(p)
				}
				consume(p, .RParen, "Expected ')' after annotation arguments")
			}
			if ann != "$error" {
				syntax_error_token(p, ann_tok, fmt.tprintf("unknown annotation '@%s' (supported annotations: @main, @test, @tailrec)", ann))
			}
		}
		skip_newlines(p)
	}
	return
}

reject_non_def_annotations :: proc(p: ^Parser, anns: DeclAnnotations, target_desc: string) {
	if anns.is_main || anns.is_test || anns.is_tailrec {
		syntax_error_token(p, anns.first_tok, fmt.tprintf("annotations (@main, @test, @tailrec) can only be applied to 'def' declarations, not %s", target_desc))
	}
}

parse_top_decl :: proc(p: ^Parser) -> ast.StTopDecl {
	decl_start := peek(p).byte_offset
	anns := parse_decl_annotations(p)
	is_private := false
	is_override := false
	is_sealed := false
	sealed_tok: tok.Token
	for {
		if !is_private && match(p, .KwPrivate) {
			is_private = true
			continue
		}
		if !is_override && match(p, .KwOverride) {
			is_override = true
			continue
		}
		if !is_sealed && match(p, .KwSealed) {
			is_sealed = true
			sealed_tok = previous(p)
			continue
		}
		break
	}
	is_case := false
	if check(p, .KwCase) && (peek_offset(p, 1).kind == .KwClass || peek_offset(p, 1).kind == .KwObject) {
		advance(p)
		is_case = true
	}
	if is_sealed && peek(p).kind != .KwTrait {
		syntax_error_token(p, sealed_tok, "'sealed' modifier can only be applied to a 'trait' declaration")
	}

	#partial switch peek(p).kind {
	case .KwClass:
		reject_non_def_annotations(p, anns, "a class declaration")
		cls := parse_class_decl(p, is_case)
		cls.IsPrivate = is_private
		cls.Span.start = min(cls.Span.start, decl_start)
		return cls
	case .KwTrait:
		reject_non_def_annotations(p, anns, "a trait declaration")
		tr := parse_trait_decl(p)
		tr.IsPrivate = is_private
		tr.IsSealed = is_sealed
		tr.Span.start = min(tr.Span.start, decl_start)
		return tr
	case .KwObject:
		reject_non_def_annotations(p, anns, "an object declaration")
		obj := parse_object_decl(p)
		obj.IsPrivate = is_private
		obj.Span.start = min(obj.Span.start, decl_start)
		return obj
	case .KwEnum:
		reject_non_def_annotations(p, anns, "an enum declaration")
		en := parse_enum_decl(p)
		en.IsPrivate = is_private
		en.Span.start = min(en.Span.start, decl_start)
		return en
	case .KwType:
		reject_non_def_annotations(p, anns, "a type alias")
		ta := parse_type_alias_decl(p, is_private)
		ta.Span.start = min(ta.Span.start, decl_start)
		return ta
	case .KwExtension:
		reject_non_def_annotations(p, anns, "an extension block (annotate individual 'def' methods instead)")
		ext := parse_extension_decl(p, is_private)
		ext.Span.start = min(ext.Span.start, decl_start)
		return ext
	case .KwDef:
		md := parse_method_decl(p, is_private, is_override, anns.is_main, false, anns.is_test, anns.test_label, anns.is_tailrec)
		md.Span.start = min(md.Span.start, decl_start)
		return md
	case .KwVal, .KwVar, .KeywordLet:
		reject_non_def_annotations(p, anns, "a 'val'/'var' declaration")
		fd := parse_field_decl(p, is_private)
		fd.Span.start = min(fd.Span.start, decl_start)
		return fd
	case:
		reject_non_def_annotations(p, anns, "an expression")
		return ast.StTopExpr{Expr = parse_expr_with_placeholders(p)}
	}
}

parse_type_alias_decl :: proc(p: ^Parser, is_private: bool) -> ast.StTypeAliasDecl {
	start_byte := peek(p).byte_offset
	consume(p, .KwType, "Expected 'type'")
	name_tok := consume(p, .Ident, "Expected type alias name")
	ns := tok_span(name_tok)
	tparams, tbounds := parse_type_params_with_bounds(p)
	consume(p, .Eq, "Expected '=' in type alias declaration")
	target := parse_type(p)
	return ast.StTypeAliasDecl {
		Name       = name_tok.lexeme,
		IsPrivate  = is_private,
		TypeParams = tparams,
		TypeBounds = tbounds,
		Target     = target,
		NameSpan   = ns,
		Span       = decl_full_span(p, start_byte, ns),
	}
}

parse_extension_decl :: proc(p: ^Parser, is_private: bool) -> ast.StExtensionDecl {
	start_byte := peek(p).byte_offset
	consume(p, .KwExtension, "Expected 'extension'")
	tparams, tbounds := parse_type_params_with_bounds(p)
	consume(p, .LParen, "Expected '(' for extension receiver parameter")
	self_param := parse_param(p, false)
	if self_param.IsVararg {
		tok.lex_error(p.filepath, 1, 1, fmt.tprintf("Syntax error: extension receiver parameter '%s' cannot be variadic ('*')", self_param.Name), self_param.Span.start, max(self_param.Span.end - self_param.Span.start, 1))
		self_param.IsVararg = false
	}
	consume(p, .RParen, "Expected ')' after extension receiver parameter")

	fields := make([dynamic]ast.StFieldDecl, 0, p.arena)
	aux_ctors := make([dynamic]ast.StMethodDecl, 0, p.arena)
	methods := make([dynamic]ast.StMethodDecl, 0, p.arena)

	if match(p, .Colon) {
		parse_member_suite(p, &fields, &aux_ctors, &methods, false, false)
	} else if match(p, .LBrace) {
		parse_member_brace_suite(p, &fields, &aux_ctors, &methods, false, false)
	} else {
		skip_newlines(p)
		m_anns := parse_decl_annotations(p)
		if m_anns.is_main {
			syntax_error_token(p, m_anns.first_tok, "'@main' can only annotate a top-level 'def' function")
		}
		m_priv := match(p, .KwPrivate)
		m_over := match(p, .KwOverride)
		append(&methods, parse_method_decl(p, m_priv, m_over, false, false, m_anns.is_test, m_anns.test_label, m_anns.is_tailrec))
	}

	return ast.StExtensionDecl {
		IsPrivate  = is_private,
		TypeParams = tparams,
		TypeBounds = tbounds,
		SelfParam  = self_param,
		Methods    = methods[:],
		Span       = decl_full_span(p, start_byte, self_param.NameSpan),
	}
}

parse_class_decl :: proc(p: ^Parser, is_case: bool) -> ast.StClassDecl {
	start_byte := peek(p).byte_offset
	consume(p, .KwClass, "Expected 'class'")
	name_tok := consume(p, .Ident, "Expected class name")
	ns := tok_span(name_tok)
	tparams, tbounds := parse_type_params_with_bounds(p)

	had_parens := false
	params := make([dynamic]ast.StParam, 0, p.arena)
	if match(p, .LParen) {
		had_parens = true
		if !check(p, .RParen) {
			for !is_at_end(p) && !check(p, .RParen) {
				param := parse_param(p, true)
				if is_case && !param.IsVar {
					param.IsVal = true
				}
				append(&params, param)
				if !match(p, .Comma) || p.panic_mode do break
			}
		}
		consume(p, .RParen, "Expected ')' after class parameters")
		validate_param_list_varargs(p, params[:])
	}

	extends_list, extend_types := parse_extends_clause(p)

	fields := make([dynamic]ast.StFieldDecl, 0, p.arena)
	aux_ctors := make([dynamic]ast.StMethodDecl, 0, p.arena)
	methods := make([dynamic]ast.StMethodDecl, 0, p.arena)

	if match(p, .Colon) {
		parse_member_suite(p, &fields, &aux_ctors, &methods, true, false)
	} else if match(p, .LBrace) {
		parse_member_brace_suite(p, &fields, &aux_ctors, &methods, true, false)
	}

	return ast.StClassDecl {
		Name           = name_tok.lexeme,
		IsCase         = is_case,
		HasPrimaryCtor = had_parens || len(aux_ctors) == 0,
		TypeParams     = tparams,
		TypeBounds     = tbounds,
		Extends        = extends_list,
		ExtendTypes    = extend_types,
		Params         = params[:],
		Fields         = fields[:],
		AuxCtors       = aux_ctors[:],
		Methods        = methods[:],
		NameSpan       = ns,
		Span           = decl_full_span(p, start_byte, ns),
	}
}

parse_trait_decl :: proc(p: ^Parser) -> ast.StTraitDecl {
	start_byte := peek(p).byte_offset
	consume(p, .KwTrait, "Expected 'trait'")
	name_tok := consume(p, .Ident, "Expected trait name")
	ns := tok_span(name_tok)
	tparams, tbounds := parse_type_params_with_bounds(p)
	extends_list, extend_types := parse_extends_clause(p)

	fields := make([dynamic]ast.StFieldDecl, 0, p.arena)
	aux_ctors := make([dynamic]ast.StMethodDecl, 0, p.arena)
	methods := make([dynamic]ast.StMethodDecl, 0, p.arena)

	if match(p, .Colon) {
		parse_member_suite(p, &fields, &aux_ctors, &methods, false, true)
	} else if match(p, .LBrace) {
		parse_member_brace_suite(p, &fields, &aux_ctors, &methods, false, true)
	}

	return ast.StTraitDecl {
		Name        = name_tok.lexeme,
		TypeParams  = tparams,
		TypeBounds  = tbounds,
		Extends     = extends_list,
		ExtendTypes = extend_types,
		Fields      = fields[:],
		Methods    = methods[:],
		NameSpan   = ns,
		Span       = decl_full_span(p, start_byte, ns),
	}
}

parse_object_decl :: proc(p: ^Parser) -> ast.StObjectDecl {
	start_byte := peek(p).byte_offset
	consume(p, .KwObject, "Expected 'object'")
	name_tok := consume(p, .Ident, "Expected object name")
	ns := tok_span(name_tok)
	extends_list, extend_types := parse_extends_clause(p)
	fields := make([dynamic]ast.StFieldDecl, 0, p.arena)
	aux_ctors := make([dynamic]ast.StMethodDecl, 0, p.arena)
	methods := make([dynamic]ast.StMethodDecl, 0, p.arena)
	if match(p, .Colon) {
		parse_member_suite(p, &fields, &aux_ctors, &methods, false, false)
	} else if match(p, .LBrace) {
		parse_member_brace_suite(p, &fields, &aux_ctors, &methods, false, false)
	}
	return ast.StObjectDecl {
		Name        = name_tok.lexeme,
		Extends     = extends_list,
		ExtendTypes = extend_types,
		Fields      = fields[:],
		Methods  = methods[:],
		NameSpan = ns,
		Span     = decl_full_span(p, start_byte, ns),
	}
}

parse_member_item :: proc(
	p: ^Parser,
	fields: ^[dynamic]ast.StFieldDecl,
	aux_ctors: ^[dynamic]ast.StMethodDecl,
	methods: ^[dynamic]ast.StMethodDecl,
	in_class: bool,
	allow_abstract: bool,
) {
	item_start := peek(p).byte_offset
	anns := parse_decl_annotations(p)
	if anns.is_main {
		syntax_error_token(p, anns.first_tok, "'@main' can only annotate a top-level 'def' function")
	}
	is_private := match(p, .KwPrivate)
	is_override := match(p, .KwOverride)
	if !is_private {
		is_private = match(p, .KwPrivate)
	}
	if check(p, .KwDef) {
		if in_class && peek_offset(p, 1).kind == .Ident && peek_offset(p, 1).lexeme == "this" {
			if anns.is_test || anns.is_tailrec {
				syntax_error_token(p, anns.first_tok, "annotations cannot be applied to auxiliary constructors ('def this')")
			}
			md := parse_method_decl(p, is_private, is_override, false, false)
			md.Span.start = min(md.Span.start, item_start)
			append(aux_ctors, md)
		} else {
			md := parse_method_decl(p, is_private, is_override, false, allow_abstract, anns.is_test, anns.test_label, anns.is_tailrec)
			md.Span.start = min(md.Span.start, item_start)
			append(methods, md)
		}
	} else if check(p, .KwVal) || check(p, .KwVar) {
		reject_non_def_annotations(p, anns, "a field declaration")
		fd := parse_field_decl(p, is_private, in_class || allow_abstract)
		fd.Span.start = min(fd.Span.start, item_start)
		append(fields, fd)
	} else if check(p, .KwType) {
		kw_tok := peek(p)
		_ = parse_type_alias_decl(p, is_private)
		syntax_error_token(p, kw_tok, "type alias declarations are only supported at top level or inside block scopes")
	} else {
		syntax_error(p, "Expected field ('val'/'var') or method ('def') in body")
	}
}

parse_member_items_until :: proc(
	p: ^Parser,
	closer: tok.TokenKind,
	close_err: string,
	fields: ^[dynamic]ast.StFieldDecl,
	aux_ctors: ^[dynamic]ast.StMethodDecl,
	methods: ^[dynamic]ast.StMethodDecl,
	in_class: bool,
	allow_abstract: bool,
) {
	skip_newlines(p)
	for !check(p, closer) && !is_at_end(p) {
		iter_before := p.current
		p.panic_mode = false
		parse_member_item(p, fields, aux_ctors, methods, in_class, allow_abstract)
		if p.panic_mode {
			synchronize_stmt(p)
		}
		skip_newlines(p)
		if p.current == iter_before && !check(p, closer) && !is_at_end(p) {
			_ = advance(p)
		}
	}
	consume(p, closer, close_err)
}

parse_member_suite :: proc(
	p: ^Parser,
	fields: ^[dynamic]ast.StFieldDecl,
	aux_ctors: ^[dynamic]ast.StMethodDecl,
	methods: ^[dynamic]ast.StMethodDecl,
	in_class: bool,
	allow_abstract: bool,
) {
	if !check(p, .Indent) {
		consume(p, .Indent, "Expected indented body")
		return
	}
	advance(p)
	parse_member_items_until(p, .Dedent, "Expected dedent to close body", fields, aux_ctors, methods, in_class, allow_abstract)
}

parse_member_brace_suite :: proc(
	p: ^Parser,
	fields: ^[dynamic]ast.StFieldDecl,
	aux_ctors: ^[dynamic]ast.StMethodDecl,
	methods: ^[dynamic]ast.StMethodDecl,
	in_class: bool,
	allow_abstract: bool,
) {
	parse_member_items_until(p, .RBrace, "Expected '}' to close body", fields, aux_ctors, methods, in_class, allow_abstract)
}

parse_enum_decl :: proc(p: ^Parser) -> ast.StEnumDecl {
	start_byte := peek(p).byte_offset
	consume(p, .KwEnum, "Expected 'enum'")
	name_tok := consume(p, .Ident, "Expected enum name")
	ns := tok_span(name_tok)
	tparams, tbounds := parse_type_params_with_bounds(p)
	extends_list, extend_types := parse_extends_clause(p)
	consume(p, .Colon, "Expected ':' after enum header")

	cases := make([dynamic]ast.StEnumCase, 0, p.arena)
	fields := make([dynamic]ast.StFieldDecl, 0, p.arena)
	aux_ctors := make([dynamic]ast.StMethodDecl, 0, p.arena)
	methods := make([dynamic]ast.StMethodDecl, 0, p.arena)

	if !check(p, .Indent) {
		consume(p, .Indent, "Expected indented enum body")
		return ast.StEnumDecl{
			Name        = name_tok.lexeme,
			TypeParams  = tparams,
			TypeBounds  = tbounds,
			Extends     = extends_list,
			ExtendTypes = extend_types,
			NameSpan    = ns,
			Span        = decl_full_span(p, start_byte, ns),
		}
	}
	advance(p)

	skip_newlines(p)
	for !check(p, .Dedent) && !is_at_end(p) {
		iter_before := p.current
		p.panic_mode = false
		if match(p, .KwCase) {
			case_kw_start := previous(p).byte_offset
			for !is_at_end(p) {
				ctok := consume(p, .Ident, "Expected enum case name")
				cns := tok_span(ctok)
				cstart := case_kw_start if len(cases) == 0 || case_kw_start > 0 else cns.start
				case_kw_start = 0
				if check(p, .LBracket) {
					lb_tok := peek(p)
					_ = parse_type_params(p)
					syntax_error_token(p, lb_tok, "GADT type parameters on individual enum cases are not supported; declare type parameters on the enum itself")
				}
				has_parens := false
				cparams := make([dynamic]ast.StParam, 0, p.arena)
				if match(p, .LParen) {
					has_parens = true
					if !check(p, .RParen) {
						for !is_at_end(p) && !check(p, .RParen) {
							append(&cparams, parse_param(p, true))
							if !match(p, .Comma) || p.panic_mode do break
						}
					}
					consume(p, .RParen, "Expected ')' after enum case parameters")
					validate_param_list_varargs(p, cparams[:])
				}
				if match(p, .KwExtends) {
					ext_tok := previous(p)
					_, _ = parse_extends_parent_name(p)
					syntax_error_token(p, ext_tok, "GADT 'extends' clauses on individual enum cases are not supported")
				}
				append(&cases, ast.StEnumCase{
					Name      = ctok.lexeme,
					Params    = cparams[:],
					HasParens = has_parens,
					NameSpan  = cns,
					Span      = decl_full_span(p, cstart if cstart > 0 else cns.start, cns),
				})
				if !match(p, .Comma) || p.panic_mode do break
			}
		} else {
			parse_member_item(p, &fields, &aux_ctors, &methods, false, false)
		}
		if p.panic_mode {
			synchronize_stmt(p)
		}
		skip_newlines(p)
		if p.current == iter_before && !check(p, .Dedent) && !is_at_end(p) {
			_ = advance(p)
		}
	}
	consume(p, .Dedent, "Expected dedent after enum body")
	return ast.StEnumDecl {
		Name        = name_tok.lexeme,
		TypeParams  = tparams,
		TypeBounds  = tbounds,
		Extends     = extends_list,
		ExtendTypes = extend_types,
		Cases       = cases[:],
		Fields     = fields[:],
		Methods    = methods[:],
		NameSpan   = ns,
		Span       = decl_full_span(p, start_byte, ns),
	}
}

validate_param_list_varargs :: proc(p: ^Parser, params: []ast.StParam) {
	for idx := 0; idx + 1 < len(params); idx += 1 {
		if params[idx].IsVararg {
			sp := params[idx].Span
			line, col := 1, 1
			for t in p.tokens^ {
				if t.byte_offset >= sp.start {
					line, col = t.line, t.col
					break
				}
			}
			tok.lex_error(
				p.filepath,
				line,
				col,
				fmt.tprintf("Syntax error: variadic parameter '%s' must be the last parameter", params[idx].Name),
				sp.start,
				max(sp.end - sp.start, 1),
			)
		}
	}
}

parse_param :: proc(p: ^Parser, allow_val_var: bool) -> ast.StParam {
	start_byte := peek(p).byte_offset
	is_val := false
	is_var := false
	if allow_val_var {
		if match(p, .KwVal) {
			is_val = true
		} else if match(p, .KwVar) {
			is_var = true
		}
	}
	name_tok := consume(p, .Ident, "Expected parameter name")
	ns := tok_span(name_tok)
	var_type: ^ast.StType = nil
	if match(p, .Colon) {
		var_type = parse_type(p)
	}
	is_vararg := match(p, .Star)
	default_expr: ^ast.StExpr = nil
	if match(p, .Eq) {
		eq_tok := previous(p)
		default_expr = parse_expr_with_placeholders(p)
		if is_vararg {
			syntax_error_token(p, eq_tok, fmt.tprintf("variadic parameter '%s' cannot have a default value", name_tok.lexeme))
			default_expr = nil
		}
	}
	return ast.StParam {
		Name     = name_tok.lexeme,
		Type     = var_type,
		Default  = default_expr,
		IsVal    = is_val,
		IsVar    = is_var,
		IsVararg = is_vararg,
		NameSpan = ns,
		Span     = decl_full_span(p, start_byte, ns),
	}
}

is_pattern_val_decl_ahead :: proc(p: ^Parser) -> bool {
	if check(p, .LParen) {
		return true
	}
	if check(p, .Ident) {
		nk := peek_offset(p, 1).kind
		if nk == .LParen || nk == .Dot || nk == .ColonColon {
			return true
		}
	}
	return false
}

parse_field_decl :: proc(p: ^Parser, is_private: bool, allow_uninitialized: bool = false) -> ast.StFieldDecl {
	start_byte := peek(p).byte_offset
	is_var := false
	if match(p, .KwVar, .KeywordLet) {
		is_var = true
	} else {
		consume(p, .KwVal, "Expected 'val' or 'var'")
	}

	if is_pattern_val_decl_ahead(p) {
		pat_start := peek(p).byte_offset
		pat := parse_cons_pattern(p)
		pat_end := current_token_end(p, pat_start)
		pns := ast.ByteSpan{start = pat_start, end = pat_end}
		var_type: ^ast.StType = nil
		if match(p, .Colon) {
			var_type = parse_type(p)
		}
		consume(p, .Eq, "Expected '=' in pattern destructuring declaration")
		init := parse_suite_or_expr(p)
		return ast.StFieldDecl {
			Pattern   = ast.box_st_pattern(pat, p.arena),
			IsVar     = is_var,
			IsPrivate = is_private,
			Type      = var_type,
			Init      = init,
			NameSpan  = pns,
			Span      = decl_full_span(p, start_byte, pns),
		}
	}

	name_tok := consume(p, .Ident, "Expected variable/field name")
	ns := tok_span(name_tok)
	var_type: ^ast.StType = nil
	if match(p, .Colon) {
		var_type = parse_type(p)
	}
	init: ^ast.StExpr = nil
	if allow_uninitialized {
		if match(p, .Eq) {
			init = parse_suite_or_expr(p)
		}
	} else {
		consume(p, .Eq, "Expected '=' in field/variable declaration")
		if p.panic_mode {
			init = ast.box_st_expr(ast.StIdent{Name = "$error"}, p.arena)
		} else {
			init = parse_suite_or_expr(p)
		}
	}
	return ast.StFieldDecl {
		Name      = name_tok.lexeme,
		IsVar     = is_var,
		IsPrivate = is_private,
		Type      = var_type,
		Init      = init,
		NameSpan  = ns,
		Span      = decl_full_span(p, start_byte, ns),
	}
}

is_operator_method_token :: proc(kind: tok.TokenKind) -> bool {
	#partial switch kind {
	case .RightArrow, .CustomOp, .Plus, .Minus, .Star, .Slash, .Percent:
		return true
	}
	return false
}

parse_method_decl :: proc(
	p: ^Parser,
	is_private: bool,
	is_override: bool,
	is_main: bool,
	allow_abstract: bool,
	is_test: bool = false,
	test_label: string = "",
	is_tailrec: bool = false,
) -> ast.StMethodDecl {
	start_byte := peek(p).byte_offset
	consume(p, .KwDef, "Expected 'def'")
	name_tok: tok.Token
	if is_operator_method_token(peek(p).kind) {
		name_tok = advance(p)
	} else {
		name_tok = consume(p, .Ident, "Expected method/function name")
	}
	ns := tok_span(name_tok)
	tparams, tbounds := parse_type_params_with_bounds(p)
	has_parens := false
	params := make([dynamic]ast.StParam, 0, p.arena)
	if match(p, .LParen) {
		has_parens = true
		if !check(p, .RParen) {
			for !is_at_end(p) && !check(p, .RParen) {
				append(&params, parse_param(p, false))
				if !match(p, .Comma) || p.panic_mode do break
			}
		}
		consume(p, .RParen, "Expected ')' after method parameters")
		validate_param_list_varargs(p, params[:])
	}
	ret_type: ^ast.StType = nil
	if match(p, .Colon) {
		ret_type = parse_type(p)
	}
	body: ^ast.StExpr = nil
	if allow_abstract {
		if match(p, .Eq) {
			body = parse_suite_or_expr(p)
		}
	} else {
		consume(p, .Eq, "Expected '=' before method body")
		if p.panic_mode {
			body = ast.box_st_expr(ast.StIdent{Name = "$error"}, p.arena)
		} else {
			body = parse_suite_or_expr(p)
		}
	}
	return ast.StMethodDecl {
		Name       = name_tok.lexeme,
		IsPrivate  = is_private,
		IsOverride = is_override,
		IsMain     = is_main,
		IsTest     = is_test,
		IsTailRec  = is_tailrec,
		TestLabel  = test_label,
		HasParens  = has_parens,
		TypeParams = tparams,
		TypeBounds = tbounds,
		Params     = params[:],
		ReturnType = ret_type,
		Body       = body,
		NameSpan   = ns,
		Span       = decl_full_span(p, start_byte, ns),
	}
}

parse_type :: proc(p: ^Parser, allow_func_arrow: bool = true) -> ^ast.StType {
	if match(p, .LParen) {
		ptypes := make([dynamic]^ast.StType, 0, p.arena)
		if !check(p, .RParen) {
			for !is_at_end(p) && !check(p, .RParen) {
				pt := parse_type(p, true)
				if match(p, .Star) {
					targs := make([]^ast.StType, 1, p.arena)
					targs[0] = pt
					pt = ast.box_st_type(ast.StNamedType{Name = "List", TypeArgs = targs}, p.arena)
				}
				append(&ptypes, pt)
				if !match(p, .Comma) || p.panic_mode do break
			}
		}
		consume(p, .RParen, "Expected ')' in type")
		if allow_func_arrow && match(p, .FatArrow) {
			ret := parse_type(p, true)
			return ast.box_st_type(ast.StFuncType{ParamTypes = ptypes[:], ReturnType = ret}, p.arena)
		}
		if len(ptypes) == 0 {
			return ast.box_st_type(ast.StNamedType{Name = "Unit"}, p.arena)
		}
		if len(ptypes) == 1 {
			return ptypes[0]
		}
		return ast.box_st_type(ast.StTupleType{ElemTypes = ptypes[:]}, p.arena)
	}

	if !check(p, .Ident) && !check(p, .KwNil) {
		syntax_error(p, "Expected type name")
		return ast.box_st_type(ast.StNamedType{Name = "Any"}, p.arena)
	}
	name_tok := advance(p)
	ns := tok_span(name_tok)
	tname := name_tok.lexeme
	for match(p, .Dot) {
		if tok.is_diagnostic_capture_mode() && !check(p, .Ident) {
			syntax_error(p, "Expected type name after '.'")
			break
		}
		sub_tok := consume(p, .Ident, "Expected type name after '.'")
		tname = fmt.aprintf("%s.%s", tname, sub_tok.lexeme, allocator = p.arena)
		ns.end = max(ns.end, sub_tok.byte_offset + sub_tok.byte_len)
	}
	targs := make([dynamic]^ast.StType, 0, p.arena)
	if match(p, .LBracket) {
		if !check(p, .RBracket) {
			for !is_at_end(p) && !check(p, .RBracket) {
				append(&targs, parse_type(p, true))
				if !match(p, .Comma) || p.panic_mode do break
			}
		}
		consume(p, .RBracket, "Expected ']' after type arguments")
	}
	base := ast.box_st_type(ast.StNamedType{Name = tname, TypeArgs = targs[:], NameSpan = ns}, p.arena)
	if allow_func_arrow && match(p, .FatArrow) {
		ret := parse_type(p, true)
		params := make([]^ast.StType, 1, p.arena)
		params[0] = base
		return ast.box_st_type(ast.StFuncType{ParamTypes = params, ReturnType = ret}, p.arena)
	}
	return base
}

// ============================================================================
// Placeholder Lambda Desugaring (`_ * 2`, `_ + _`, `add(_, 10)`)
// ============================================================================

new_placeholder_param :: proc(p: ^Parser) -> string {
	name := fmt.aprintf("$ph%d", p.ph_counter, allocator = p.arena)
	p.ph_counter += 1
	return name
}

rewrite_placeholders_in_expr :: proc(p: ^Parser, expr: ^ast.StExpr, params: ^[dynamic]string) -> ^ast.StExpr {
	if expr == nil do return nil
	#partial switch e in expr^ {
	case ast.StIdent:
		if e.Name == "_" {
			pname := new_placeholder_param(p)
			append(params, pname)
			return ast.box_st_expr(ast.StIdent{Name = pname}, p.arena)
		}
		return expr
	case ast.StUnary:
		opnd := rewrite_placeholders_in_expr(p, e.Operand, params)
		return ast.box_st_expr(ast.StUnary{Op = e.Op, Operand = opnd}, p.arena)
	case ast.StTry:
		opnd := rewrite_placeholders_in_expr(p, e.Operand, params)
		return ast.box_st_expr(ast.StTry{Operand = opnd}, p.arena)
	case ast.StBinary:
		l := rewrite_placeholders_in_expr(p, e.Left, params)
		r := rewrite_placeholders_in_expr(p, e.Right, params)
		return ast.box_st_expr(ast.StBinary{Op = e.Op, Left = l, Right = r}, p.arena)
	case ast.StRange:
		s := rewrite_placeholders_in_expr(p, e.Start, params)
		en := rewrite_placeholders_in_expr(p, e.End, params)
		st := rewrite_placeholders_in_expr(p, e.Step, params)
		return ast.box_st_expr(ast.StRange{Start = s, End = en, Step = st, Inclusive = e.Inclusive}, p.arena)
	case ast.StTupleExpr:
		elems := make([]^ast.StExpr, len(e.Elems), p.arena)
		for el, idx in e.Elems {
			elems[idx] = rewrite_placeholders_in_expr(p, el, params)
		}
		return ast.box_st_expr(ast.StTupleExpr{Elems = elems}, p.arena)
	case ast.StTypeAscription:
		inner := rewrite_placeholders_in_expr(p, e.Expr, params)
		return ast.box_st_expr(ast.StTypeAscription{Expr = inner, Type = e.Type}, p.arena)
	case ast.StMember:
		obj := rewrite_placeholders_in_expr(p, e.Object, params)
		return ast.box_st_expr(ast.StMember{Object = obj, Member = e.Member, MemberSpan = e.MemberSpan}, p.arena)
	case ast.StCall:
		callee := rewrite_placeholders_in_expr(p, e.Callee, params)
		args := make([]^ast.StExpr, len(e.Args), p.arena)
		for arg, idx in e.Args {
			args[idx] = rewrite_placeholders_in_expr(p, arg, params)
		}
		return ast.box_st_expr(ast.StCall{
			Callee   = callee,
			TypeArgs = e.TypeArgs,
			Args     = args,
			ArgNames = e.ArgNames,
		}, p.arena)
	case ast.StIf:
		cond := rewrite_placeholders_in_expr(p, e.Cond, params)
		th := rewrite_placeholders_in_expr(p, e.ThenBranch, params)
		el := rewrite_placeholders_in_expr(p, e.ElseBranch, params)
		return ast.box_st_expr(ast.StIf{Cond = cond, ThenBranch = th, ElseBranch = el}, p.arena)
	case ast.StMatch:
		sc := rewrite_placeholders_in_expr(p, e.Scrutinee, params)
		return ast.box_st_expr(ast.StMatch{Scrutinee = sc, Cases = e.Cases}, p.arena)
	case ast.StLambda:
		// Nested lambdas already bound their own parameters
		return expr
	}
	return expr
}

wrap_placeholder_lambda :: proc(p: ^Parser, expr: ^ast.StExpr, saved_ph_seen: int) -> ^ast.StExpr {
	if expr == nil || p.placeholder_seen == saved_ph_seen {
		return expr
	}
	if id, is_id := expr^.(ast.StIdent); is_id && id.Name == "_" {
		pname := new_placeholder_param(p)
		params := make([]string, 1, p.arena)
		params[0] = pname
		return ast.box_st_expr(ast.StLambda{
			Params = params,
			Body   = ast.box_st_expr(ast.StIdent{Name = pname}, p.arena),
		}, p.arena)
	}
	params := make([dynamic]string, 0, p.arena)
	rewritten := rewrite_placeholders_in_expr(p, expr, &params)
	if len(params) == 0 {
		return expr
	}
	return ast.box_st_expr(ast.StLambda{Params = params[:], Body = rewritten}, p.arena)
}

parse_expr_with_placeholders :: proc(p: ^Parser) -> ^ast.StExpr {
	saved := p.placeholder_seen
	e := parse_st_expr(p)
	return wrap_placeholder_lambda(p, e, saved)
}

// ============================================================================
// Statements, Blocks, and Expressions
// ============================================================================

parse_stmt_block_until :: proc(p: ^Parser, closer: tok.TokenKind, close_err: string) -> ^ast.StExpr {
	opener_tok := previous(p)
	stmts := make([dynamic]ast.StStmt, 0, p.arena)
	skip_newlines(p)
	first_tok := peek(p)
	for !check(p, closer) && !is_at_end(p) {
		iter_before := p.current
		p.panic_mode = false
		append(&stmts, parse_st_stmt(p))
		if p.panic_mode {
			synchronize_stmt(p)
		}
		skip_newlines(p)
		if p.current == iter_before && !check(p, closer) && !is_at_end(p) {
			_ = advance(p)
		}
	}
	start_tok := opener_tok if closer == .RBrace && opener_tok.kind == .LBrace else (first_tok if len(stmts) > 0 else opener_tok)
	body_end := decl_full_span(p, start_tok.byte_offset).end
	consume(p, closer, close_err)
	if closer == .RBrace && previous(p).kind == .RBrace {
		body_end = max(body_end, previous(p).byte_offset + previous(p).byte_len)
	}
	blk := ast.box_st_expr(ast.StBlock{Stmts = stmts[:]}, p.arena)
	if start_tok.line > 0 {
		ast.record_node_pos(blk, ast.SrcPos{
			line        = start_tok.line,
			col         = start_tok.col,
			byte_offset = start_tok.byte_offset,
			byte_len    = max(start_tok.byte_len, 1),
		})
	}
	ast.record_node_full_span(blk, ast.ByteSpan{
		start = start_tok.byte_offset,
		end   = max(body_end, start_tok.byte_offset),
	})
	return blk
}

parse_suite_or_expr :: proc(p: ^Parser) -> ^ast.StExpr {
	if match(p, .Indent) {
		return parse_stmt_block_until(p, .Dedent, "Expected dedent to close block")
	}
	if match(p, .LBrace) {
		return parse_stmt_block_until(p, .RBrace, "Expected '}' to close block")
	}
	return parse_expr_with_placeholders(p)
}

parse_st_stmt :: proc(p: ^Parser) -> ast.StStmt {
	anns: DeclAnnotations
	if check(p, .At) {
		anns = parse_decl_annotations(p)
	}
	is_private := match(p, .KwPrivate)
	is_override := match(p, .KwOverride)
	if check(p, .KwVal) || check(p, .KwVar) || check(p, .KeywordLet) {
		reject_non_def_annotations(p, anns, "a local 'val'/'var' statement")
		kw_line := peek(p).line
		fd := parse_field_decl(p, is_private)
		return ast.StValVarStmt {
			Name     = fd.Name,
			Pattern  = fd.Pattern,
			IsVar    = fd.IsVar,
			Type     = fd.Type,
			Init     = fd.Init,
			Line     = kw_line,
			NameSpan = fd.NameSpan,
			Span     = fd.Span,
		}
	}
	if check(p, .KwDef) {
		if anns.is_main || anns.is_test {
			syntax_error_token(p, anns.first_tok, "'@main' and '@test' cannot be applied to local 'def' declarations")
		}
		md := parse_method_decl(p, is_private, is_override, false, false, false, "", anns.is_tailrec)
		return ast.StLocalDefStmt{Method = md}
	}
	if check(p, .KwType) {
		reject_non_def_annotations(p, anns, "a local type alias")
		ta := parse_type_alias_decl(p, is_private)
		return ast.StTypeAliasStmt{Alias = ta}
	}
	if match(p, .KwDefer) {
		reject_non_def_annotations(p, anns, "a 'defer' statement")
		_ = match(p, .Colon)
		return ast.StDeferStmt{Body = parse_suite_or_expr(p)}
	}
	reject_non_def_annotations(p, anns, "an expression statement")
	return ast.StExprStmt{Expr = parse_expr_with_placeholders(p)}
}

parse_st_expr :: proc(p: ^Parser) -> ^ast.StExpr {
	// Single-param lambda: `ident => suite_or_expr` (including `_ => suite_or_expr`)
	if check(p, .Ident) && peek_offset(p, 1).kind == .FatArrow {
		param := advance(p).lexeme
		if param == "_" {
			param = new_placeholder_param(p)
		}
		consume(p, .FatArrow, "Expected '=>'")
		body := parse_suite_or_expr(p)
		params := make([]string, 1, p.arena)
		params[0] = param
		return ast.box_st_expr(ast.StLambda{Params = params, Body = body}, p.arena)
	}
	// Parenthesized lambda: `() => ...` or `(a, b) => ...` or `(a: T, b: T) => ...`
	if check(p, .LParen) && is_paren_lambda_ahead(p) {
		consume(p, .LParen, "Expected '('")
		params := make([dynamic]string, 0, p.arena)
		param_types := make([dynamic]^ast.StType, 0, p.arena)
		has_any_ptype := false
		if !check(p, .RParen) {
			for {
				pname := consume(p, .Ident, "Expected lambda parameter name").lexeme
				if pname == "_" {
					pname = new_placeholder_param(p)
				}
				var_pt: ^ast.StType = nil
				if match(p, .Colon) {
					var_pt = parse_type(p)
					if var_pt != nil do has_any_ptype = true
				}
				append(&params, pname)
				append(&param_types, var_pt)
				if !match(p, .Comma) do break
			}
		}
		consume(p, .RParen, "Expected ')' after lambda parameters")
		consume(p, .FatArrow, "Expected '=>'")
		body := parse_suite_or_expr(p)
		return ast.box_st_expr(ast.StLambda{
			Params     = params[:],
			ParamTypes = param_types[:] if has_any_ptype else nil,
			Body       = body,
		}, p.arena)
	}
	if match(p, .KwComptime) {
		ct_tok := previous(p)
		_ = match(p, .Colon)
		body := parse_suite_or_expr(p)
		res := ast.box_st_expr(ast.StComptime{Body = body}, p.arena)
		ast.record_node_pos(res, ast.SrcPos{
			line        = ct_tok.line,
			col         = ct_tok.col,
			byte_offset = ct_tok.byte_offset,
			byte_len    = ct_tok.byte_len,
		})
		return res
	}
	if match(p, .KwIf) {
		return parse_if_expr(p)
	}
	if match(p, .KwWhile) {
		saved_no_colon := p.disallow_colon_arg
		p.disallow_colon_arg = true
		cond := parse_st_expr(p)
		p.disallow_colon_arg = saved_no_colon
		if check(p, .Colon) {
			syntax_error(p, "Expected 'do' after 'while' condition; use 'while <cond> do'")
			advance(p)
		} else {
			consume(p, .KwDo, "Expected 'do' after while condition")
		}
		body := parse_suite_or_expr(p)
		return ast.box_st_expr(ast.StWhile{Cond = cond, Body = body}, p.arena)
	}
	if match(p, .KwFor) {
		return parse_for_expr(p)
	}
	if match(p, .KwReturn) {
		if check(p, .Newline) || check(p, .Dedent) || check(p, .RBrace) ||
		   check(p, .RParen) || check(p, .Semicolon) || check(p, .KwElse) ||
		   check(p, .KwCase) || check(p, .Eof) {
			return ast.box_st_expr(ast.StReturn{Value = nil}, p.arena)
		}
		return ast.box_st_expr(ast.StReturn{Value = parse_expr_with_placeholders(p)}, p.arena)
	}
	if match(p, .KwBreak) {
		return ast.box_st_expr(ast.StBreak{}, p.arena)
	}
	if match(p, .KwContinue) {
		return ast.box_st_expr(ast.StContinue{}, p.arena)
	}
	return parse_st_assign(p)
}

parse_for_clause_item :: proc(p: ^Parser, clauses: ^[dynamic]ast.StForClause) {
	if match(p, .KwIf) {
		cond := parse_st_or(p)
		append(clauses, ast.StForClause{Kind = .Guard, Expr = cond})
		return
	}
	_ = match(p, .KwVal)
	// Simple `ident <- expr` or `ident = expr` vs pattern `(a, b) <- expr`
	if check(p, .Ident) && (peek_offset(p, 1).kind == .LeftArrow || peek_offset(p, 1).kind == .Colon || peek_offset(p, 1).kind == .Eq) {
		vtok := advance(p)
		vname := vtok.lexeme
		vns := tok_span(vtok)
		cl_type: ^ast.StType = nil
		if match(p, .Colon) {
			cl_type = parse_type(p)
		}
		if match(p, .Eq) {
			rhs := parse_st_expr(p)
			append(clauses, ast.StForClause{Kind = .ValBind, VarName = vname, Type = cl_type, Expr = rhs, NameSpan = vns})
		} else {
			consume(p, .LeftArrow, "Expected '<-' in for generator")
			coll := parse_st_expr(p)
			append(clauses, ast.StForClause{Kind = .Generator, VarName = vname, Type = cl_type, Expr = coll, NameSpan = vns})
		}
	} else {
		pat := parse_cons_pattern(p)
		cl_type: ^ast.StType = nil
		if match(p, .Colon) {
			cl_type = parse_type(p)
		}
		if match(p, .Eq) {
			rhs := parse_st_expr(p)
			append(clauses, ast.StForClause{
				Kind    = .ValBind,
				Pattern = ast.box_st_pattern(pat, p.arena),
				Type    = cl_type,
				Expr    = rhs,
			})
		} else {
			consume(p, .LeftArrow, "Expected '<-' in for pattern generator")
			coll := parse_st_expr(p)
			append(clauses, ast.StForClause{
				Kind    = .Generator,
				Pattern = ast.box_st_pattern(pat, p.arena),
				Type    = cl_type,
				Expr    = coll,
			})
		}
	}
	// Trailing inline `if guard` on the same generator (`for x <- xs if x > 0 do ...`)
	for match(p, .KwIf) {
		gcond := parse_st_or(p)
		append(clauses, ast.StForClause{Kind = .Guard, Expr = gcond})
	}
}

parse_for_expr :: proc(p: ^Parser) -> ^ast.StExpr {
	clauses := make([dynamic]ast.StForClause, 0, p.arena)
	if match(p, .Indent) {
		skip_newlines(p)
		for !check(p, .Dedent) && !check(p, .KwDo) && !check(p, .KwYield) && !is_at_end(p) {
			parse_for_clause_item(p, &clauses)
			skip_newlines(p)
		}
		_ = match(p, .Dedent)
		skip_newlines(p)
	} else if match(p, .LBrace) {
		skip_newlines(p)
		for !check(p, .RBrace) && !is_at_end(p) {
			parse_for_clause_item(p, &clauses)
			skip_newlines(p)
		}
		consume(p, .RBrace, "Expected '}' after for clauses")
		skip_newlines(p)
	} else if check(p, .LParen) && is_for_paren_clauses_ahead(p) {
		consume(p, .LParen, "Expected '('")
		skip_newlines(p)
		for !check(p, .RParen) && !is_at_end(p) {
			parse_for_clause_item(p, &clauses)
			skip_newlines(p)
		}
		consume(p, .RParen, "Expected ')' after for clauses")
		skip_newlines(p)
	} else {
		for {
			parse_for_clause_item(p, &clauses)
			if !match(p, .Semicolon) do break
		}
		if check(p, .Newline) && (peek_offset(p, 1).kind == .KwDo || peek_offset(p, 1).kind == .KwYield) {
			advance(p)
		}
	}

	is_yield := false
	if match(p, .KwYield) {
		is_yield = true
	} else if match(p, .KwDo) {
		is_yield = false
	} else {
		// Brace/paren `for (...) body` without `do`
		is_yield = false
	}
	body := parse_suite_or_expr(p)
	return ast.box_st_expr(ast.StFor{
		Clauses = clauses[:],
		IsYield = is_yield,
		Body    = body,
	}, p.arena)
}

is_for_paren_clauses_ahead :: proc(p: ^Parser) -> bool {
	// Distinguish `for (i <- 0 until n) ...` from `for (a, b) <- pairs do ...`!
	// Scan to matching `)`: if immediately followed by `<-`, it's a tuple pattern!
	depth := 0
	idx := p.current
	for idx < len(p.tokens^) {
		k := p.tokens[idx].kind
		if k == .LParen {
			depth += 1
		} else if k == .RParen {
			depth -= 1
			if depth == 0 {
				next_k := p.tokens[idx + 1].kind if idx + 1 < len(p.tokens^) else .Eof
				return next_k != .LeftArrow && next_k != .Colon
			}
		} else if k == .Eof {
			return false
		}
		idx += 1
	}
	return false
}

parse_if_expr :: proc(p: ^Parser) -> ^ast.StExpr {
	had_lparen := check(p, .LParen)
	saved_no_colon := p.disallow_colon_arg
	p.disallow_colon_arg = true
	cond := parse_st_expr(p)
	p.disallow_colon_arg = saved_no_colon
	then_br: ^ast.StExpr = nil
	if match(p, .KwThen) {
		then_br = parse_suite_or_expr(p)
	} else if check(p, .Colon) {
		syntax_error(p, "Expected 'then' after 'if' condition; use 'if <cond> then'")
		advance(p)
		then_br = parse_suite_or_expr(p)
	} else if had_lparen {
		// Also accept parenthesized `if (cond) expr`
		then_br = parse_suite_or_expr(p)
	} else {
		consume(p, .KwThen, "Expected 'then' after 'if' condition")
		then_br = parse_suite_or_expr(p)
	}
	else_br: ^ast.StExpr = nil
	if check(p, .KwElse) {
		advance(p)
		else_br = parse_suite_or_expr(p)
	} else if check(p, .Newline) && peek_offset(p, 1).kind == .KwElse {
		advance(p) // consume Newline
		advance(p) // consume else
		else_br = parse_suite_or_expr(p)
	}
	return ast.box_st_expr(ast.StIf{Cond = cond, ThenBranch = then_br, ElseBranch = else_br}, p.arena)
}

parse_st_assign :: proc(p: ^Parser) -> ^ast.StExpr {
	expr := parse_st_match(p)
	if match(
		p,
		.Eq,
		.PlusEq,
		.MinusEq,
		.StarEq,
		.SlashEq,
		.PercentEq,
		.AmpEq,
		.PipeEq,
		.CaretEq,
		.ShlEq,
		.ShrEq,
		.UShrEq,
	) {
		op := previous(p).lexeme
		rhs := parse_suite_or_expr(p)
		return ast.box_st_expr(ast.StAssign{Target = expr, Op = op, Value = rhs}, p.arena)
	}
	return expr
}

parse_st_match :: proc(p: ^Parser) -> ^ast.StExpr {
	expr := parse_st_or(p)
	if match(p, .KwMatch) {
		cases := make([dynamic]ast.StMatchCase, 0, p.arena)
		is_braced := match(p, .LBrace)
		if !is_braced {
			if !check(p, .Indent) {
				consume(p, .Indent, "Expected indented 'case' arms after 'match'")
				return ast.box_st_expr(ast.StMatch{Scrutinee = expr, Cases = nil}, p.arena)
			}
			advance(p)
		}
		skip_newlines(p)
		for !(check(p, .RBrace) if is_braced else check(p, .Dedent)) && !is_at_end(p) {
			iter_before := p.current
			p.panic_mode = false
			consume(p, .KwCase, "Expected 'case' in match expression")
			pat_tok := peek(p)
			pat := parse_pattern(p)
			guard: ^ast.StExpr = nil
			if match(p, .KwIf) {
				guard = parse_st_or(p)
			}
			consume(p, .FatArrow, "Expected '=>' after match pattern")
			body := ast.box_st_expr(ast.StIdent{Name = "$error"}, p.arena) if p.panic_mode else parse_suite_or_expr(p)
			append(&cases, ast.StMatchCase{Pattern = pat, Guard = guard, Body = body, Pos = ast.SrcPos{line = pat_tok.line, col = pat_tok.col, byte_offset = pat_tok.byte_offset, byte_len = pat_tok.byte_len}})
			if p.panic_mode {
				synchronize_stmt(p)
			}
			skip_newlines(p)
			closer_hit := check(p, .RBrace) if is_braced else check(p, .Dedent)
			if p.current == iter_before && !closer_hit && !is_at_end(p) {
				_ = advance(p)
			}
		}
		if is_braced {
			consume(p, .RBrace, "Expected '}' after match cases")
		} else {
			consume(p, .Dedent, "Expected dedent after match cases")
		}
		return ast.box_st_expr(ast.StMatch{Scrutinee = expr, Cases = cases[:]}, p.arena)
	}
	return expr
}

// ============================================================================
// Recursive Pattern Grammar (`|`, `::`, tuples, nested ADTs/case classes, literals)
// ============================================================================

parse_pattern :: proc(p: ^Parser) -> ast.StPattern {
	left := parse_cons_pattern(p)
	for match(p, .Pipe) {
		right := parse_cons_pattern(p)
		left = ast.StOrPattern {
			Left  = ast.box_st_pattern(left, p.arena),
			Right = ast.box_st_pattern(right, p.arena),
		}
	}
	return left
}

parse_cons_pattern :: proc(p: ^Parser) -> ast.StPattern {
	head := parse_primary_pattern(p)
	if match(p, .ColonColon) {
		tail := parse_cons_pattern(p)
		return ast.StConsPattern {
			Head = ast.box_st_pattern(head, p.arena),
			Tail = ast.box_st_pattern(tail, p.arena),
		}
	}
	return head
}

parse_sub_pattern_list :: proc(p: ^Parser) -> []ast.StPattern {
	subs := make([dynamic]ast.StPattern, 0, p.arena)
	if !check(p, .RParen) {
		for {
			append(&subs, parse_pattern(p))
			if !match(p, .Comma) do break
		}
	}
	consume(p, .RParen, "Expected ')' after sub-patterns")
	return subs[:]
}

parse_primary_pattern :: proc(p: ^Parser) -> ast.StPattern {
	if match(p, .LParen) {
		if match(p, .RParen) {
			return ast.StLitPattern{Lit = ast.box_st_expr(ast.StBlock{Stmts = nil}, p.arena)}
		}
		first := parse_pattern(p)
		if match(p, .Comma) {
			elems := make([dynamic]ast.StPattern, 0, p.arena)
			append(&elems, first)
			if !check(p, .RParen) {
				for {
					append(&elems, parse_pattern(p))
					if !match(p, .Comma) do break
				}
			}
			consume(p, .RParen, "Expected ')' after tuple pattern")
			return ast.StTuplePattern{Elems = elems[:]}
		}
		consume(p, .RParen, "Expected ')' after grouped pattern")
		return first
	}

	if check(p, .Ident) {
		id_tok := advance(p)
		id1 := id_tok.lexeme
		id1_span := tok_span(id_tok)
		if id1 == "_" {
			tfilter: ^ast.StType = nil
			if match(p, .Colon) {
				tfilter = parse_type(p, false)
			}
			return ast.StWildcardPattern{Name = "_", TypeFilter = tfilter, NameSpan = id1_span}
		}
		if match(p, .Dot) {
			enum_qual := id1
			tag_tok := consume(p, .Ident, "Expected variant or member name after '.'")
			tag := tag_tok.lexeme
			tag_span := tok_span(tag_tok)
			for match(p, .Dot) {
				enum_qual = fmt.aprintf("%s.%s", enum_qual, tag, allocator = p.arena)
				tag_tok = consume(p, .Ident, "Expected variant name after '.'")
				tag = tag_tok.lexeme
				tag_span = tok_span(tag_tok)
			}
			has_parens := false
			var_subs: []ast.StPattern = nil
			if match(p, .LParen) {
				has_parens = true
				var_subs = parse_sub_pattern_list(p)
			}
			return ast.StVariantPattern {
				EnumName    = enum_qual,
				TagName     = tag,
				SubPatterns = var_subs,
				HasParens   = has_parens,
				TagSpan     = tag_span,
			}
		}
		if match(p, .LParen) {
			subs := parse_sub_pattern_list(p)
			if id1 == "List" {
				return ast.StListPattern{Elems = subs}
			}
			return ast.StVariantPattern {
				TagName     = id1,
				SubPatterns = subs,
				HasParens   = true,
				TagSpan     = id1_span,
			}
		}
		if match(p, .Colon) {
			tfilter := parse_type(p, false)
			return ast.StWildcardPattern{Name = id1, TypeFilter = tfilter, NameSpan = id1_span}
		}
		if len(id1) > 0 && id1[0] >= 'A' && id1[0] <= 'Z' {
			return ast.StVariantPattern{TagName = id1, TagSpan = id1_span}
		}
		return ast.StWildcardPattern{Name = id1, NameSpan = id1_span}
	}

	lit := parse_st_unary(p)
	return ast.StLitPattern{Lit = lit}
}

// ============================================================================
// Expression Precedence Hierarchy
// ============================================================================

parse_st_or :: proc(p: ^Parser) -> ^ast.StExpr {
	expr := parse_st_and(p)
	for match(p, .OrOr) {
		right := parse_st_and(p)
		expr = ast.box_st_expr(ast.StBinary{Op = "||", Left = expr, Right = right}, p.arena)
	}
	return expr
}

parse_st_and :: proc(p: ^Parser) -> ^ast.StExpr {
	expr := parse_st_bit_or(p)
	for match(p, .AndAnd) {
		right := parse_st_bit_or(p)
		expr = ast.box_st_expr(ast.StBinary{Op = "&&", Left = expr, Right = right}, p.arena)
	}
	return expr
}

parse_st_bit_or :: proc(p: ^Parser) -> ^ast.StExpr {
	expr := parse_st_bit_xor(p)
	for match(p, .Pipe) {
		right := parse_st_bit_xor(p)
		expr = ast.box_st_expr(ast.StBinary{Op = "|", Left = expr, Right = right}, p.arena)
	}
	return expr
}

parse_st_bit_xor :: proc(p: ^Parser) -> ^ast.StExpr {
	expr := parse_st_bit_and(p)
	for match(p, .Caret) {
		right := parse_st_bit_and(p)
		expr = ast.box_st_expr(ast.StBinary{Op = "^", Left = expr, Right = right}, p.arena)
	}
	return expr
}

parse_st_bit_and :: proc(p: ^Parser) -> ^ast.StExpr {
	expr := parse_st_equality(p)
	for match(p, .Amp) {
		right := parse_st_equality(p)
		expr = ast.box_st_expr(ast.StBinary{Op = "&", Left = expr, Right = right}, p.arena)
	}
	return expr
}

parse_st_equality :: proc(p: ^Parser) -> ^ast.StExpr {
	expr := parse_st_comparison(p)
	for match(p, .EqEq, .NotEq) {
		op := previous(p).lexeme
		right := parse_st_comparison(p)
		expr = ast.box_st_expr(ast.StBinary{Op = op, Left = expr, Right = right}, p.arena)
	}
	return expr
}

parse_st_comparison :: proc(p: ^Parser) -> ^ast.StExpr {
	expr := parse_st_infix(p)
	for match(p, .Lt, .Le, .Gt, .Ge) {
		op := previous(p).lexeme
		right := parse_st_infix(p)
		expr = ast.box_st_expr(ast.StBinary{Op = op, Left = expr, Right = right}, p.arena)
	}
	return expr
}

can_start_same_line_infix_rhs :: proc(t: tok.Token, op_line: int) -> bool {
	if t.line != op_line do return false
	#partial switch t.kind {
	case .Ident, .IntLit, .FloatLit, .StringLit, .CharLit,
	     .KwTrue, .KwFalse, .KwNull, .KwNil, .KwNew,
	     .LParen, .Minus, .Bang, .Tilde:
		return true
	}
	return false
}

// Pair builder `->`, custom symbolic operators (`++`, `**`, `|>`, `~>`, `<->`),
// and same-line Scala-style alphanumeric infix method calls (`a dot b` -> `a.dot(b)`).
parse_st_infix :: proc(p: ^Parser) -> ^ast.StExpr {
	expr := parse_st_range(p)
	for {
		if match(p, .RightArrow) {
			op := previous(p).lexeme
			right := parse_st_range(p)
			expr = ast.box_st_expr(ast.StBinary{Op = op, Left = expr, Right = right}, p.arena)
		} else if check(p, .CustomOp) && peek(p).lexeme != "**" {
			op := advance(p).lexeme
			right := parse_st_range(p)
			expr = ast.box_st_expr(ast.StBinary{Op = op, Left = expr, Right = right}, p.arena)
		} else if check(p, .Ident) &&
		          previous(p).kind != .Dedent &&
		          previous(p).kind != .Newline &&
		          previous(p).kind != .Indent &&
		          previous(p).kind != .Semicolon &&
		          peek(p).line == previous(p).line &&
		          peek(p).lexeme != "to" &&
		          peek(p).lexeme != "until" &&
		          peek(p).lexeme != "by" &&
		          peek(p).lexeme != "as" &&
		          can_start_same_line_infix_rhs(peek_offset(p, 1), peek(p).line) {
			op_tok := advance(p)
			rhs := parse_st_range(p)
			mem_expr := ast.box_st_expr(ast.StMember{
				Object     = expr,
				Member     = op_tok.lexeme,
				MemberSpan = tok_span(op_tok),
			}, p.arena)
			args := make([]^ast.StExpr, 1, p.arena)
			args[0] = rhs
			expr = ast.box_st_expr(ast.StCall{
				Callee = mem_expr,
				Args   = args,
			}, p.arena)
		} else {
			break
		}
	}
	return expr
}

// Contextual infix `0 until n [by step]` and `0 to n [by step]`
parse_st_range :: proc(p: ^Parser) -> ^ast.StExpr {
	expr := parse_st_cons(p)
	if check(p, .Ident) && (peek(p).lexeme == "until" || peek(p).lexeme == "to") {
		inclusive := advance(p).lexeme == "to"
		end_expr := parse_st_cons(p)
		step_expr: ^ast.StExpr = nil
		if check(p, .Ident) && peek(p).lexeme == "by" {
			advance(p)
			step_expr = parse_st_cons(p)
		}
		return ast.box_st_expr(ast.StRange{
			Start     = expr,
			End       = end_expr,
			Step      = step_expr,
			Inclusive = inclusive,
		}, p.arena)
	}
	return expr
}

// Right-associative `::` cons operator
parse_st_cons :: proc(p: ^Parser) -> ^ast.StExpr {
	expr := parse_st_shift(p)
	if match(p, .ColonColon) {
		right := parse_st_cons(p)
		return ast.box_st_expr(ast.StBinary{Op = "::", Left = expr, Right = right}, p.arena)
	}
	return expr
}

parse_st_shift :: proc(p: ^Parser) -> ^ast.StExpr {
	expr := parse_st_term(p)
	for match(p, .Shl, .Shr, .UShr) {
		op := previous(p).lexeme
		right := parse_st_term(p)
		expr = ast.box_st_expr(ast.StBinary{Op = op, Left = expr, Right = right}, p.arena)
	}
	return expr
}

parse_st_term :: proc(p: ^Parser) -> ^ast.StExpr {
	expr := parse_st_factor(p)
	for match(p, .Plus, .Minus) {
		op := previous(p).lexeme
		right := parse_st_factor(p)
		expr = ast.box_st_expr(ast.StBinary{Op = op, Left = expr, Right = right}, p.arena)
	}
	return expr
}

parse_st_factor :: proc(p: ^Parser) -> ^ast.StExpr {
	expr := parse_st_unary(p)
	for {
		if p.in_call_arg && check(p, .Star) && (peek_offset(p, 1).kind == .Comma || peek_offset(p, 1).kind == .RParen) {
			break
		}
		if !match(p, .Star, .Slash, .Percent) {
			break
		}
		op := previous(p).lexeme
		right := parse_st_unary(p)
		expr = ast.box_st_expr(ast.StBinary{Op = op, Left = expr, Right = right}, p.arena)
	}
	return expr
}

parse_st_unary :: proc(p: ^Parser) -> ^ast.StExpr {
	if match(p, .Minus, .Bang, .Tilde) {
		op := previous(p).lexeme
		operand := parse_st_unary(p)
		return ast.box_st_expr(ast.StUnary{Op = op, Operand = operand}, p.arena)
	}
	return parse_st_pow(p)
}

// Right-associative power operator `**` (binds tighter than `*`/`+` and looser than postfix;
// right-hand side allows unary minus so `2.0 ** -3.0` works without parens).
parse_st_pow :: proc(p: ^Parser) -> ^ast.StExpr {
	expr := parse_st_postfix(p)
	if check(p, .CustomOp) && peek(p).lexeme == "**" {
		advance(p)
		rhs := parse_st_unary(p)
		return ast.box_st_expr(ast.StBinary{Op = "**", Left = expr, Right = rhs}, p.arena)
	}
	return expr
}

parse_call_arguments :: proc(p: ^Parser, callee: ^ast.StExpr, targs: []^ast.StType) -> ^ast.StExpr {
	saved_no_colon := p.disallow_colon_arg
	saved_in_arg := p.in_call_arg
	saved_in_paren := p.in_paren_group
	p.disallow_colon_arg = false
	p.in_paren_group = false
	defer {
		p.disallow_colon_arg = saved_no_colon
		p.in_call_arg = saved_in_arg
		p.in_paren_group = saved_in_paren
	}

	args := make([dynamic]^ast.StExpr, 0, p.arena)
	arg_names := make([dynamic]string, 0, p.arena)
	arg_spreads := make([dynamic]bool, 0, p.arena)
	has_named := false
	has_spread := false
	has_bare_placeholder := false

	if !check(p, .RParen) {
		for !is_at_end(p) {
			if tok.is_diagnostic_capture_mode() && (check(p, .RParen) || check(p, .Dedent) || check(p, .RBrace)) {
				break
			}
			aname := ""
			if check(p, .Ident) && peek(p).lexeme != "_" && peek_offset(p, 1).kind == .Eq {
				aname = advance(p).lexeme
				advance(p) // consume '='
				has_named = true
			}
			saved_ph := p.placeholder_seen
			p.in_call_arg = true
			arg_expr := parse_st_expr(p)
			p.in_call_arg = false
			is_spread := match(p, .Star)
			if is_spread {
				has_spread = true
			}
			if id, is_id := arg_expr^.(ast.StIdent); is_id && id.Name == "_" {
				has_bare_placeholder = true
			} else {
				arg_expr = wrap_placeholder_lambda(p, arg_expr, saved_ph)
			}
			append(&args, arg_expr)
			append(&arg_names, aname)
			append(&arg_spreads, is_spread)
			if !match(p, .Comma) || p.panic_mode do break
			if tok.is_diagnostic_capture_mode() && (check(p, .RParen) || check(p, .Dedent) || check(p, .RBrace) || is_at_end(p)) {
				if check(p, .RParen) {
					syntax_error(p, "Expected argument expression after ','")
				}
				break
			}
		}
	}
	consume(p, .RParen, "Expected ')' after arguments")

	names_slice: []string = arg_names[:] if has_named else nil
	spreads_slice: []bool = arg_spreads[:] if has_spread else nil
	call_node := ast.box_st_expr(ast.StCall{
		Callee     = callee,
		TypeArgs   = targs,
		Args       = args[:],
		ArgNames   = names_slice,
		ArgSpreads = spreads_slice,
	}, p.arena)

	// Rule A: Partial application `add(_, 10)` or `_.add(_)` wraps the `StCall` itself into a lambda!
	if has_bare_placeholder {
		params := make([dynamic]string, 0, p.arena)
		rewritten := rewrite_placeholders_in_expr(p, call_node, &params)
		return ast.box_st_expr(ast.StLambda{Params = params[:], Body = rewritten}, p.arena)
	}
	return call_node
}

parse_st_postfix :: proc(p: ^Parser) -> ^ast.StExpr {
	start_tok := peek(p)
	expr := parse_st_primary(p)
	for {
		if match(p, .Dot) {
			dot_tok := previous(p)
			same_or_indented_member := peek(p).line == dot_tok.line || peek(p).col > start_tok.col
			if match(p, .KwMatch) {
				mt := previous(p)
				expr = ast.box_st_expr(ast.StMember{Object = expr, Member = "match", MemberSpan = tok_span(mt)}, p.arena)
			} else if is_operator_method_token(peek(p).kind) && (!tok.is_diagnostic_capture_mode() || same_or_indented_member) {
				mt := advance(p)
				expr = ast.box_st_expr(ast.StMember{Object = expr, Member = mt.lexeme, MemberSpan = tok_span(mt)}, p.arena)
			} else if check(p, .Ident) && (!tok.is_diagnostic_capture_mode() || same_or_indented_member) {
				mt := advance(p)
				expr = ast.box_st_expr(ast.StMember{Object = expr, Member = mt.lexeme, MemberSpan = tok_span(mt)}, p.arena)
			} else if tok.is_diagnostic_capture_mode() {
				syntax_error(p, "Expected member name after '.'")
				p.panic_mode = false
				dot_end := dot_tok.byte_offset + dot_tok.byte_len
				expr = ast.box_st_expr(ast.StMember{Object = expr, Member = "", MemberSpan = ast.ByteSpan{start = dot_end, end = dot_end}}, p.arena)
				break
			} else {
				mt := consume(p, .Ident, "Expected member name after '.'")
				expr = ast.box_st_expr(ast.StMember{Object = expr, Member = mt.lexeme, MemberSpan = tok_span(mt)}, p.arena)
			}
		} else if match(p, .LBracket) {
			targs := make([dynamic]^ast.StType, 0, p.arena)
			if !check(p, .RBracket) {
				for !is_at_end(p) && !check(p, .RBracket) {
					append(&targs, parse_type(p))
					if !match(p, .Comma) || p.panic_mode do break
				}
			}
			consume(p, .RBracket, "Expected ']' after type arguments")
			if match(p, .LParen) {
				expr = parse_call_arguments(p, expr, targs[:])
			} else if !p.disallow_colon_arg && can_take_colon_arg(expr) && check(p, .Colon) && is_colon_arg_ahead(p) {
				advance(p)
				arg := parse_suite_or_expr(p)
				args := make([]^ast.StExpr, 1, p.arena)
				args[0] = arg
				expr = ast.box_st_expr(ast.StCall{Callee = expr, TypeArgs = targs[:], Args = args}, p.arena)
			}
		} else if match(p, .LParen) {
			expr = parse_call_arguments(p, expr, nil)
		} else if !p.disallow_colon_arg && can_take_colon_arg(expr) && check(p, .Colon) && is_colon_arg_ahead(p) {
			advance(p) // consume ':'
			arg := parse_suite_or_expr(p)
			args := make([]^ast.StExpr, 1, p.arena)
			args[0] = arg
			expr = ast.box_st_expr(ast.StCall{Callee = expr, Args = args}, p.arena)
		} else if match(p, .Question) {
			expr = ast.box_st_expr(ast.StTry{Operand = expr}, p.arena)
		} else {
			break
		}
	}
	return expr
}

strip_numeric_underscores :: proc(raw: string, strip_long_suffix: bool, arena: mem.Allocator) -> string {
	s := raw
	if strip_long_suffix {
		if len(s) > 0 && (s[len(s) - 1] == 'L' || s[len(s) - 1] == 'l') {
			s = s[:len(s) - 1]
		}
		if len(s) > 0 && (s[len(s) - 1] == 'u' || s[len(s) - 1] == 'U') {
			s = s[:len(s) - 1]
		}
	}
	if strings.index_byte(s, '_') < 0 {
		return s
	}
	b := strings.builder_make(arena)
	for i in 0 ..< len(s) {
		if s[i] != '_' {
			strings.write_byte(&b, s[i])
		}
	}
	return strings.to_string(b)
}

parse_int_lexeme :: proc(p: ^Parser, lexeme: string) -> i64 {
	clean := strip_numeric_underscores(lexeme, true, p.arena)
	if strings.has_prefix(clean, "0x") || strings.has_prefix(clean, "0X") {
		uval, ok := strconv.parse_u64_of_base(clean[2:], 16)
		if !ok do literal_error(p, fmt.tprintf("Invalid hexadecimal integer literal '%s' (empty or out of 64-bit range)", lexeme))
		return transmute(i64)uval
	}
	if strings.has_prefix(clean, "0b") || strings.has_prefix(clean, "0B") {
		uval, ok := strconv.parse_u64_of_base(clean[2:], 2)
		if !ok do literal_error(p, fmt.tprintf("Invalid binary integer literal '%s' (empty or out of 64-bit range)", lexeme))
		return transmute(i64)uval
	}
	if strings.has_prefix(clean, "0o") || strings.has_prefix(clean, "0O") {
		uval, ok := strconv.parse_u64_of_base(clean[2:], 8)
		if !ok do literal_error(p, fmt.tprintf("Invalid octal integer literal '%s' (empty or out of 64-bit range)", lexeme))
		return transmute(i64)uval
	}
	val, ok := strconv.parse_i64_of_base(clean, 10)
	if !ok {
		// Allow unsigned 64-bit decimal literals with L suffix if needed
		uval, ok_u := strconv.parse_u64_of_base(clean, 10)
		if !ok_u do literal_error(p, fmt.tprintf("Integer literal '%s' is out of 64-bit range", lexeme))
		return transmute(i64)uval
	}
	return val
}

parse_float_lexeme :: proc(p: ^Parser, lexeme: string) -> f64 {
	clean := strip_numeric_underscores(lexeme, false, p.arena)
	val, ok := strconv.parse_f64(clean)
	if !ok do literal_error(p, fmt.tprintf("Invalid float literal '%s'", lexeme))
	return val
}

parse_st_primary :: proc(p: ^Parser) -> ^ast.StExpr {
	if match(p, .KwNew) {
		tname := consume(p, .Ident, "Expected type name after 'new'").lexeme
		if tname == "Array" {
			consume(p, .LBracket, "Expected '[' after 'new Array'")
			elem_type := parse_type(p)
			consume(p, .RBracket, "Expected ']' after array element type")
			consume(p, .LParen, "Expected '(' for array size")
			size_expr := parse_expr_with_placeholders(p)
			consume(p, .RParen, "Expected ')' after array size")
			return ast.box_st_expr(ast.StNewArray{ElemType = elem_type, Size = size_expr}, p.arena)
		}
		callee_tok := previous(p)
		callee: ^ast.StExpr = ast.box_st_expr(ast.StIdent{Name = tname}, p.arena)
		_ = callee_tok
		for match(p, .Dot) {
			sub_tok := consume(p, .Ident, "Expected type name after '.'")
			callee = ast.box_st_expr(ast.StMember{Object = callee, Member = sub_tok.lexeme, MemberSpan = tok_span(sub_tok)}, p.arena)
		}
		targs: []^ast.StType = nil
		if match(p, .LBracket) {
			ta_dyn := make([dynamic]^ast.StType, 0, p.arena)
			if !check(p, .RBracket) {
				for {
					append(&ta_dyn, parse_type(p))
					if !match(p, .Comma) do break
				}
			}
			consume(p, .RBracket, "Expected ']' after constructor type arguments")
			targs = ta_dyn[:]
		}
		if match(p, .LParen) {
			return parse_call_arguments(p, callee, targs)
		}
		return ast.box_st_expr(ast.StCall{Callee = callee, TypeArgs = targs, Args = nil}, p.arena)
	}

	if tok.is_diagnostic_capture_mode() {
		pk := peek(p)
		#partial switch pk.kind {
		case .Newline, .Dedent, .RBrace, .RParen, .RBracket, .Semicolon, .Eof,
		     .KwDef, .KwVal, .KwVar, .KwClass, .KwSealed, .KwTrait, .KwObject, .KwEnum, .KwImport, .KwPackage:
			err_line, err_col, err_boff, err_blen := diagnostic_anchor(p, pk)
			if !p.panic_mode {
				p.panic_mode = true
				p.panic_line = err_line
				tok.lex_error(p.filepath, err_line, err_col, fmt.tprintf("Syntax error: unexpected %s", describe_token(pk)), err_boff, err_blen)
			}
			return ast.box_st_expr(ast.StIdent{Name = "$error"}, p.arena)
		}
	}

	tok_cur := advance(p)
	#partial switch tok_cur.kind {
	case .IntLit:
		is_u := len(tok_cur.lexeme) >= 2 && (strings.has_suffix(tok_cur.lexeme, "u") ||
			strings.has_suffix(tok_cur.lexeme, "U") ||
			strings.has_suffix(tok_cur.lexeme, "uL") ||
			strings.has_suffix(tok_cur.lexeme, "UL") ||
			strings.has_suffix(tok_cur.lexeme, "ul") ||
			strings.has_suffix(tok_cur.lexeme, "Ul"))
		return ast.box_st_expr(ast.StIntLit{Value = parse_int_lexeme(p, tok_cur.lexeme), IsUnsigned = is_u}, p.arena)
	case .FloatLit:
		return ast.box_st_expr(ast.StFloatLit{Value = parse_float_lexeme(p, tok_cur.lexeme)}, p.arena)
	case .StringLit:
		return ast.box_st_expr(ast.StStringLit{Value = tok_cur.lexeme}, p.arena)
	case .CharLit:
		return ast.box_st_expr(ast.StCharLit{Value = tok_cur.rune_val}, p.arena)
	case .KwTrue:
		return ast.box_st_expr(ast.StBoolLit{Value = true}, p.arena)
	case .KwFalse:
		return ast.box_st_expr(ast.StBoolLit{Value = false}, p.arena)
	case .KwNil:
		return ast.box_st_expr(ast.StNilLit{}, p.arena)
	case .KwNull:
		return ast.box_st_expr(ast.StNullLit{}, p.arena)
	case .Ident:
		if tok_cur.lexeme == "_" && !tok_cur.is_backtick {
			p.placeholder_seen += 1
		}
		return ast.box_st_expr(ast.StIdent{Name = tok_cur.lexeme}, p.arena)
	case .LBrace:
		saved_no_colon := p.disallow_colon_arg
		saved_in_arg := p.in_call_arg
		saved_in_paren := p.in_paren_group
		p.disallow_colon_arg = false
		p.in_call_arg = false
		p.in_paren_group = false
		defer {
			p.disallow_colon_arg = saved_no_colon
			p.in_call_arg = saved_in_arg
			p.in_paren_group = saved_in_paren
		}
		return parse_stmt_block_until(p, .RBrace, "Expected '}' to close block expression")
	case .LParen:
		saved_no_colon := p.disallow_colon_arg
		saved_in_arg := p.in_call_arg
		saved_in_paren := p.in_paren_group
		p.disallow_colon_arg = false
		p.in_call_arg = false
		p.in_paren_group = true
		defer {
			p.disallow_colon_arg = saved_no_colon
			p.in_call_arg = saved_in_arg
			p.in_paren_group = saved_in_paren
		}
		if match(p, .RParen) {
			return ast.box_st_expr(ast.StBlock{Stmts = nil}, p.arena)
		}
		saved_ph := p.placeholder_seen
		first := parse_st_expr(p)
		if match(p, .Colon) {
			p.in_paren_group = false
			ascribed_expr := wrap_placeholder_lambda(p, first, saved_ph)
			ascribed_type := parse_type(p)
			consume(p, .RParen, "Expected ')' after type ascription")
			return ast.box_st_expr(ast.StTypeAscription{Expr = ascribed_expr, Type = ascribed_type}, p.arena)
		}
		if match(p, .Comma) {
			elems := make([dynamic]^ast.StExpr, 0, p.arena)
			append(&elems, wrap_placeholder_lambda(p, first, saved_ph))
			if !check(p, .RParen) {
				for !is_at_end(p) && !check(p, .RParen) {
					el_ph := p.placeholder_seen
					el_expr := parse_st_expr(p)
					append(&elems, wrap_placeholder_lambda(p, el_expr, el_ph))
					if !match(p, .Comma) || p.panic_mode do break
				}
			}
			consume(p, .RParen, "Expected ')' after tuple elements")
			return ast.box_st_expr(ast.StTupleExpr{Elems = elems[:]}, p.arena)
		}
		consume(p, .RParen, "Expected ')' after grouped expression")
		return wrap_placeholder_lambda(p, first, saved_ph)
	case:
		err_line, err_col, err_boff, err_blen := diagnostic_anchor(p, tok_cur)
		if !p.panic_mode {
			p.panic_mode = true
			p.panic_line = err_line
			tok.lex_error(p.filepath, err_line, err_col, fmt.tprintf("Syntax error: unexpected %s", describe_token(tok_cur)), err_boff, err_blen)
		}
		return ast.box_st_expr(ast.StIdent{Name = "$error"}, p.arena)
	}
	return ast.box_st_expr(ast.StIdent{Name = "$error"}, p.arena)
}

// ============================================================================
// Lookahead & Utility Helpers
// ============================================================================

is_paren_lambda_ahead :: proc(p: ^Parser) -> bool {
	// Current token is LParen; verify contents look like a parameter list `()` or `(a[: T], ...)`
	// AND matching RParen is immediately followed by `=>`!
	if peek_offset(p, 1).kind == .RParen {
		return peek_offset(p, 2).kind == .FatArrow
	}
	// Check that first token inside `(` is `Ident` followed by `,`, `:`, or `)`
	first_in := peek_offset(p, 1)
	second_in := peek_offset(p, 2)
	if first_in.kind != .Ident || (second_in.kind != .Comma && second_in.kind != .Colon && second_in.kind != .RParen) {
		return false
	}
	depth := 0
	idx := p.current
	for idx < len(p.tokens^) {
		k := p.tokens[idx].kind
		if k == .LParen {
			depth += 1
		} else if k == .RParen {
			depth -= 1
			if depth == 0 {
				return idx + 1 < len(p.tokens^) && p.tokens[idx + 1].kind == .FatArrow
			}
		} else if k == .Eof {
			return false
		}
		idx += 1
	}
	return false
}

can_take_colon_arg :: proc(expr: ^ast.StExpr) -> bool {
	if expr == nil do return false
	#partial switch _ in expr^ {
	case ast.StIdent, ast.StMember, ast.StCall:
		return true
	}
	return false
}

is_colon_arg_ahead :: proc(p: ^Parser) -> bool {
	// Current token is Colon; check if followed by Indent or a lambda
	next := peek_offset(p, 1)
	if next.kind == .Indent {
		return true
	}
	if p.in_paren_group {
		return false
	}
	if next.kind == .Ident && peek_offset(p, 2).kind == .FatArrow {
		return true
	}
	if next.kind == .LParen {
		saved := p.current
		p.current += 1
		res := is_paren_lambda_ahead(p)
		p.current = saved
		return res
	}
	return false
}

skip_newlines :: proc(p: ^Parser) {
	for match(p, .Newline, .Semicolon) {}
}

match :: proc(p: ^Parser, kinds: ..tok.TokenKind) -> bool {
	for kind in kinds {
		if check(p, kind) {
			_ = advance(p)
			return true
		}
	}
	return false
}

check :: proc(p: ^Parser, kind: tok.TokenKind) -> bool {
	if is_at_end(p) do return false
	return peek(p).kind == kind
}

// Skips remaining tokens on a malformed statement up to the next statement/block boundary.
synchronize_stmt :: proc(p: ^Parser) {
	indent_depth := 0
	brace_depth := 0
	for !is_at_end(p) {
		pk := peek(p)
		k := pk.kind
		if indent_depth == 0 && brace_depth == 0 {
			if k == .Newline || k == .Semicolon {
				_ = advance(p)
				break
			}
			if k == .Dedent || k == .RBrace {
				break
			}
			if p.panic_line > 0 && pk.line > p.panic_line {
				break
			}
		}
		if k == .Indent {
			indent_depth += 1
		} else if k == .Dedent && indent_depth > 0 {
			indent_depth -= 1
		} else if k == .LBrace {
			brace_depth += 1
		} else if k == .RBrace && brace_depth > 0 {
			brace_depth -= 1
		}
		_ = advance(p)
	}
	p.panic_mode = false
}

advance :: proc(p: ^Parser) -> tok.Token {
	if !is_at_end(p) {
		p.current += 1
	}
	prev := previous(p)
	ast.last_token_pos = ast.SrcPos{
		line        = prev.line,
		col         = prev.col,
		byte_offset = prev.byte_offset,
		byte_len    = prev.byte_len,
	}
	return prev
}

consume :: proc(p: ^Parser, kind: tok.TokenKind, msg: string) -> tok.Token {
	if check(p, kind) do return advance(p)
	syntax_error(p, msg)
	pk := peek(p)
	return tok.Token{kind = kind, lexeme = "$error", line = pk.line, col = pk.col, byte_offset = pk.byte_offset, byte_len = 0}
}

literal_error :: proc(p: ^Parser, msg: string) {
	t := previous(p)
	tok.lex_error(p.filepath, t.line, t.col, fmt.tprintf("Syntax error: %s", msg), t.byte_offset, max(t.byte_len, 1))
}

syntax_error_token :: proc(p: ^Parser, t: tok.Token, msg: string) {
	if tok.is_diagnostic_capture_mode() && p.panic_mode {
		return
	}
	line, col, boff, blen := diagnostic_anchor(p, t)
	tok.lex_error(p.filepath, line, col, fmt.tprintf("Syntax error: %s", msg), boff, max(blen, 1))
}

syntax_error :: proc(p: ^Parser, msg: string) {
	syntax_error_at(p, peek(p), msg)
}

// For layout tokens (end of line / file / block) report the position just past the last
// real token instead, so the diagnostic points at the line that is actually incomplete.
diagnostic_anchor :: proc(p: ^Parser, t: tok.Token) -> (line: int, col: int, byte_offset: int, byte_len: int) {
	#partial switch t.kind {
	case .Newline, .Eof, .Dedent, .Indent:
		for idx := min(p.current, len(p.tokens) - 1) - 1; idx >= 0; idx -= 1 {
			prev := p.tokens[idx]
			#partial switch prev.kind {
			case .Newline, .Eof, .Dedent, .Indent:
				continue
			}
			width := len(prev.lexeme) if prev.kind != .StringLit && prev.kind != .CharLit else 1
			return prev.line, prev.col + max(width, 1), prev.byte_offset + prev.byte_len, 0
		}
	}
	return t.line, t.col, t.byte_offset, max(t.byte_len, 1)
}

syntax_error_at :: proc(p: ^Parser, t: tok.Token, msg: string) {
	if tok.is_diagnostic_capture_mode() && p.panic_mode {
		return
	}
	full := fmt.tprintf("Syntax error: %s (found %s)", msg, describe_token(t))
	// Point at the unmatched opening delimiter for "Expected ')'"-style errors.
	closers := [3]struct{ open, close: tok.TokenKind, text: string }{
		{.LParen, .RParen, "')'"},
		{.LBracket, .RBracket, "']'"},
		{.LBrace, .RBrace, "'}'"},
	}
	for cl in closers {
		if !strings.contains(msg, fmt.tprintf("Expected %s", cl.text)) do continue
		depth := 0
		for idx := min(p.current, len(p.tokens) - 1) - 1; idx >= 0; idx -= 1 {
			k := p.tokens[idx].kind
			if k == cl.close {
				depth += 1
			} else if k == cl.open {
				if depth == 0 {
					o := p.tokens[idx]
					full = fmt.tprintf("%s; unclosed '%s' opened at line %d, column %d", full, o.lexeme, o.line, o.col)
					break
				}
				depth -= 1
			}
		}
		break
	}
	line, col, boff, blen := diagnostic_anchor(p, t)
	if tok.is_diagnostic_capture_mode() {
		p.panic_mode = true
		p.panic_line = line
	}
	tok.lex_error(p.filepath, line, col, full, boff, blen)
}

// Human-readable description of a token for diagnostics (never embeds raw newlines).
describe_token :: proc(t: tok.Token) -> string {
	#partial switch t.kind {
	case .Newline:
		return "end of line"
	case .Indent:
		return "an indented block"
	case .Dedent:
		return "end of indented block"
	case .Eof:
		return "end of file"
	case .StringLit:
		text := t.lexeme
		if len(text) > 24 do text = fmt.tprintf("%s...", text[:24])
		esc, _ := strings.replace_all(text, "\n", "\\n", context.temp_allocator)
		return fmt.tprintf("string literal \"%s\"", esc)
	case .CharLit:
		return "char literal"
	case .IntLit, .FloatLit:
		return fmt.tprintf("number '%s'", t.lexeme)
	case .Ident:
		return fmt.tprintf("identifier '%s'", t.lexeme)
	}
	if t.kind >= .KwPackage && t.kind <= .KeywordEnd {
		return fmt.tprintf("keyword '%s'", t.lexeme)
	}
	return fmt.tprintf("'%s'", t.lexeme)
}

peek :: proc(p: ^Parser) -> tok.Token {
	return p.tokens[p.current]
}

peek_offset :: proc(p: ^Parser, offset: int) -> tok.Token {
	idx := p.current + offset
	if idx >= len(p.tokens^) {
		return p.tokens[len(p.tokens^) - 1]
	}
	return p.tokens[idx]
}

previous :: proc(p: ^Parser) -> tok.Token {
	return p.tokens[p.current - 1]
}

is_at_end :: proc(p: ^Parser) -> bool {
	return peek(p).kind == .Eof
}
