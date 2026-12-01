package parser

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strconv"
import "core:strings"

import "../ast"
import tok "../tokens"

allocated_dyn_arrs: [dynamic]^[dynamic]^ast.Expr

Parser :: struct {
	tokens:   ^[]tok.Token,
	current:  int,
	arena:    mem.Allocator,
	filepath: string,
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

// ============================================================================
// Top-level Scala-3-style (.st) Parser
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
		if check(p, .KwImport) || (check(p, .KwUsing) && peek_offset(p, 1).kind == .KwImport) {
			parse_import_decls(p, &imports)
			skip_newlines(p)
			continue
		}
		decl := parse_top_decl(p)
		append(&decls, decl)
		skip_newlines(p)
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

parse_single_import_spec :: proc(p: ^Parser, is_using: bool) -> ast.StImportDecl {
	imp_line := peek(p).line
	// `import "path"`
	if check(p, .StringLit) {
		path := advance(p).lexeme
		return ast.StImportDecl{Path = path, Alias = "", IsUsing = is_using, Line = imp_line}
	}
	// `import alias "path"` or `import alias pkg` or `import pkg.sub`
	first_id := consume(p, .Ident, "Expected package name or string path after 'import'").lexeme
	if check(p, .StringLit) {
		path := advance(p).lexeme
		return ast.StImportDecl{Path = path, Alias = first_id, IsUsing = is_using, Line = imp_line}
	}
	if check(p, .Ident) {
		target := parse_dotted_ident(p, "Expected package path after import alias")
		return ast.StImportDecl{Path = target, Alias = first_id, IsUsing = is_using, Line = imp_line}
	}
	if match(p, .Dot) {
		// Support `import pkg.*` / `import pkg._` wildcard as `using import`
		if match(p, .Star) {
			return ast.StImportDecl{Path = first_id, Alias = "", IsUsing = true, Line = imp_line}
		}
		if check(p, .Ident) && peek(p).lexeme == "_" {
			advance(p)
			return ast.StImportDecl{Path = first_id, Alias = "", IsUsing = true, Line = imp_line}
		}
		b := strings.builder_make(p.arena)
		strings.write_string(&b, first_id)
		strings.write_byte(&b, '/')
		seg := consume(p, .Ident, "Expected identifier after '.' in import").lexeme
		strings.write_string(&b, seg)
		for match(p, .Dot) {
			if match(p, .Star) {
				return ast.StImportDecl{Path = strings.to_string(b), Alias = "", IsUsing = true, Line = imp_line}
			}
			if check(p, .Ident) && peek(p).lexeme == "_" {
				advance(p)
				return ast.StImportDecl{Path = strings.to_string(b), Alias = "", IsUsing = true, Line = imp_line}
			}
			next_seg := consume(p, .Ident, "Expected identifier after '.' in import").lexeme
			strings.write_byte(&b, '/')
			strings.write_string(&b, next_seg)
		}
		return ast.StImportDecl{Path = strings.to_string(b), Alias = "", IsUsing = is_using, Line = imp_line}
	}
	return ast.StImportDecl{Path = first_id, Alias = "", IsUsing = is_using, Line = imp_line}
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
	append(imports, parse_single_import_spec(p, is_using))
}

parse_top_decl :: proc(p: ^Parser) -> ast.StTopDecl {
	is_main := false
	if match(p, .At) {
		ann := consume(p, .Ident, "Expected annotation name after '@'").lexeme
		if ann == "main" {
			is_main = true
		}
		skip_newlines(p)
	}
	is_private := match(p, .KwPrivate)

	#partial switch peek(p).kind {
	case .KwClass:
		cls := parse_class_decl(p)
		cls.IsPrivate = is_private
		return cls
	case .KwObject:
		obj := parse_object_decl(p)
		obj.IsPrivate = is_private
		return obj
	case .KwEnum:
		en := parse_enum_decl(p)
		en.IsPrivate = is_private
		return en
	case .KwDef:
		return parse_method_decl(p, is_private, is_main)
	case .KwVal, .KwVar, .KeywordLet:
		return parse_field_decl(p, is_private)
	case:
		return ast.StTopExpr{Expr = parse_st_expr(p)}
	}
}

parse_class_decl :: proc(p: ^Parser) -> ast.StClassDecl {
	consume(p, .KwClass, "Expected 'class'")
	name := consume(p, .Ident, "Expected class name").lexeme

	params := make([dynamic]ast.StParam, 0, p.arena)
	if match(p, .LParen) {
		if !check(p, .RParen) {
			for {
				append(&params, parse_param(p, true))
				if !match(p, .Comma) do break
			}
		}
		consume(p, .RParen, "Expected ')' after class parameters")
	}

	fields := make([dynamic]ast.StFieldDecl, 0, p.arena)
	methods := make([dynamic]ast.StMethodDecl, 0, p.arena)

	if match(p, .Colon) {
		parse_member_suite(p, &fields, &methods)
	}

	return ast.StClassDecl {
		Name    = name,
		Params  = params[:],
		Fields  = fields[:],
		Methods = methods[:],
	}
}

parse_object_decl :: proc(p: ^Parser) -> ast.StObjectDecl {
	consume(p, .KwObject, "Expected 'object'")
	name := consume(p, .Ident, "Expected object name").lexeme
	fields := make([dynamic]ast.StFieldDecl, 0, p.arena)
	methods := make([dynamic]ast.StMethodDecl, 0, p.arena)
	if match(p, .Colon) {
		parse_member_suite(p, &fields, &methods)
	}
	return ast.StObjectDecl {
		Name    = name,
		Fields  = fields[:],
		Methods = methods[:],
	}
}

parse_member_suite :: proc(
	p: ^Parser,
	fields: ^[dynamic]ast.StFieldDecl,
	methods: ^[dynamic]ast.StMethodDecl,
) {
	consume(p, .Indent, "Expected indented body")
	skip_newlines(p)
	for !check(p, .Dedent) && !is_at_end(p) {
		is_private := match(p, .KwPrivate)
		if check(p, .KwDef) {
			append(methods, parse_method_decl(p, is_private, false))
		} else if check(p, .KwVal) || check(p, .KwVar) {
			append(fields, parse_field_decl(p, is_private))
		} else {
			syntax_error(p, "Expected field ('val'/'var') or method ('def') in body")
		}
		skip_newlines(p)
	}
	consume(p, .Dedent, "Expected dedent to close body")
}

parse_enum_decl :: proc(p: ^Parser) -> ast.StEnumDecl {
	consume(p, .KwEnum, "Expected 'enum'")
	name := consume(p, .Ident, "Expected enum name").lexeme
	consume(p, .Colon, "Expected ':' after enum name")
	consume(p, .Indent, "Expected indented enum cases")
	cases := make([dynamic]ast.StEnumCase, 0, p.arena)
	skip_newlines(p)
	for !check(p, .Dedent) && !is_at_end(p) {
		consume(p, .KwCase, "Expected 'case' in enum")
		for {
			case_name := consume(p, .Ident, "Expected enum case name").lexeme
			has_parens := false
			cparams := make([dynamic]ast.StParam, 0, p.arena)
			if match(p, .LParen) {
				has_parens = true
				if !check(p, .RParen) {
					for {
						append(&cparams, parse_param(p, true))
						if !match(p, .Comma) do break
					}
				}
				consume(p, .RParen, "Expected ')' after enum case parameters")
			}
			append(&cases, ast.StEnumCase{
				Name      = case_name,
				Params    = cparams[:],
				HasParens = has_parens,
			})
			if !match(p, .Comma) do break
		}
		skip_newlines(p)
	}
	consume(p, .Dedent, "Expected dedent after enum cases")
	return ast.StEnumDecl {
		Name  = name,
		Cases = cases[:],
	}
}

parse_param :: proc(p: ^Parser, allow_val_var: bool) -> ast.StParam {
	is_val := false
	is_var := false
	if allow_val_var {
		if match(p, .KwVal) {
			is_val = true
		} else if match(p, .KwVar) {
			is_var = true
		}
	}
	name := consume(p, .Ident, "Expected parameter name").lexeme
	var_type: ^ast.StType = nil
	if match(p, .Colon) {
		var_type = parse_type(p)
	}
	return ast.StParam {
		Name  = name,
		Type  = var_type,
		IsVal = is_val,
		IsVar = is_var,
	}
}

parse_field_decl :: proc(p: ^Parser, is_private: bool) -> ast.StFieldDecl {
	is_var := false
	if match(p, .KwVar, .KeywordLet) {
		is_var = true
	} else {
		consume(p, .KwVal, "Expected 'val' or 'var'")
	}
	name := consume(p, .Ident, "Expected variable/field name").lexeme
	var_type: ^ast.StType = nil
	if match(p, .Colon) {
		var_type = parse_type(p)
	}
	consume(p, .Eq, "Expected '=' in field/variable declaration")
	init := parse_suite_or_expr(p)
	return ast.StFieldDecl {
		Name      = name,
		IsVar     = is_var,
		IsPrivate = is_private,
		Type      = var_type,
		Init      = init,
	}
}

parse_method_decl :: proc(p: ^Parser, is_private: bool, is_main: bool) -> ast.StMethodDecl {
	consume(p, .KwDef, "Expected 'def'")
	name := consume(p, .Ident, "Expected method/function name").lexeme
	has_parens := false
	params := make([dynamic]ast.StParam, 0, p.arena)
	if match(p, .LParen) {
		has_parens = true
		if !check(p, .RParen) {
			for {
				append(&params, parse_param(p, false))
				if !match(p, .Comma) do break
			}
		}
		consume(p, .RParen, "Expected ')' after method parameters")
	}
	ret_type: ^ast.StType = nil
	if match(p, .Colon) {
		ret_type = parse_type(p)
	}
	consume(p, .Eq, "Expected '=' before method body")
	body := parse_suite_or_expr(p)
	return ast.StMethodDecl {
		Name       = name,
		IsPrivate  = is_private,
		IsMain     = is_main,
		HasParens  = has_parens,
		Params     = params[:],
		ReturnType = ret_type,
		Body       = body,
	}
}

parse_type :: proc(p: ^Parser) -> ^ast.StType {
	if match(p, .LParen) {
		ptypes := make([dynamic]^ast.StType, 0, p.arena)
		if !check(p, .RParen) {
			for {
				append(&ptypes, parse_type(p))
				if !match(p, .Comma) do break
			}
		}
		consume(p, .RParen, "Expected ')' in type")
		if match(p, .FatArrow) {
			ret := parse_type(p)
			return ast.box_st_type(ast.StFuncType{ParamTypes = ptypes[:], ReturnType = ret}, p.arena)
		}
		if len(ptypes) == 1 {
			return ptypes[0]
		}
		syntax_error(p, "Expected '=>' after tuple parameter types")
	}

	name_tok := advance(p)
	if name_tok.kind != .Ident && name_tok.kind != .KwNil {
		syntax_error(p, "Expected type name")
	}
	tname := name_tok.lexeme
	if match(p, .Dot) {
		sub := consume(p, .Ident, "Expected type name after '.'").lexeme
		tname = fmt.aprintf("%s.%s", tname, sub, allocator = p.arena)
	}
	targs := make([dynamic]^ast.StType, 0, p.arena)
	if match(p, .LBracket) {
		if !check(p, .RBracket) {
			for {
				append(&targs, parse_type(p))
				if !match(p, .Comma) do break
			}
		}
		consume(p, .RBracket, "Expected ']' after type arguments")
	}
	base := ast.box_st_type(ast.StNamedType{Name = tname, TypeArgs = targs[:]}, p.arena)
	if match(p, .FatArrow) {
		ret := parse_type(p)
		params := make([]^ast.StType, 1, p.arena)
		params[0] = base
		return ast.box_st_type(ast.StFuncType{ParamTypes = params, ReturnType = ret}, p.arena)
	}
	return base
}

// ============================================================================
// Statements, Blocks, and Expressions
// ============================================================================

parse_suite_or_expr :: proc(p: ^Parser) -> ^ast.StExpr {
	if match(p, .Indent) {
		stmts := make([dynamic]ast.StStmt, 0, p.arena)
		skip_newlines(p)
		for !check(p, .Dedent) && !is_at_end(p) {
			append(&stmts, parse_st_stmt(p))
			skip_newlines(p)
		}
		consume(p, .Dedent, "Expected dedent to close block")
		return ast.box_st_expr(ast.StBlock{Stmts = stmts[:]}, p.arena)
	}
	if match(p, .LBrace) {
		stmts := make([dynamic]ast.StStmt, 0, p.arena)
		skip_newlines(p)
		for !check(p, .RBrace) && !is_at_end(p) {
			append(&stmts, parse_st_stmt(p))
			skip_newlines(p)
		}
		consume(p, .RBrace, "Expected '}' to close block")
		return ast.box_st_expr(ast.StBlock{Stmts = stmts[:]}, p.arena)
	}
	return parse_st_expr(p)
}

parse_st_stmt :: proc(p: ^Parser) -> ast.StStmt {
	is_private := match(p, .KwPrivate)
	if check(p, .KwVal) || check(p, .KwVar) || check(p, .KeywordLet) {
		fd := parse_field_decl(p, is_private)
		return ast.StValVarStmt {
			Name  = fd.Name,
			IsVar = fd.IsVar,
			Type  = fd.Type,
			Init  = fd.Init,
		}
	}
	if check(p, .KwDef) {
		md := parse_method_decl(p, is_private, false)
		return ast.StLocalDefStmt{Method = md}
	}
	return ast.StExprStmt{Expr = parse_st_expr(p)}
}

parse_st_expr :: proc(p: ^Parser) -> ^ast.StExpr {
	// Single-param lambda: `ident => suite_or_expr`
	if check(p, .Ident) && peek_offset(p, 1).kind == .FatArrow {
		param := advance(p).lexeme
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
		if !check(p, .RParen) {
			for {
				pname := consume(p, .Ident, "Expected lambda parameter name").lexeme
				if match(p, .Colon) {
					_ = parse_type(p)
				}
				append(&params, pname)
				if !match(p, .Comma) do break
			}
		}
		consume(p, .RParen, "Expected ')' after lambda parameters")
		consume(p, .FatArrow, "Expected '=>'")
		body := parse_suite_or_expr(p)
		return ast.box_st_expr(ast.StLambda{Params = params[:], Body = body}, p.arena)
	}
	if match(p, .KwComptime) {
		_ = match(p, .Colon)
		body := parse_suite_or_expr(p)
		return ast.box_st_expr(ast.StComptime{Body = body}, p.arena)
	}
	if match(p, .KwIf) {
		return parse_if_expr(p)
	}
	if match(p, .KwWhile) {
		cond := parse_st_expr(p)
		consume(p, .KwDo, "Expected 'do' after while condition")
		body := parse_suite_or_expr(p)
		return ast.box_st_expr(ast.StWhile{Cond = cond, Body = body}, p.arena)
	}
	if match(p, .KwFor) {
		var_name := consume(p, .Ident, "Expected loop variable after 'for'").lexeme
		consume(p, .LeftArrow, "Expected '<-' in for loop")
		coll := parse_st_expr(p)
		consume(p, .KwDo, "Expected 'do' after for generator")
		body := parse_suite_or_expr(p)
		return ast.box_st_expr(ast.StFor{VarName = var_name, Collection = coll, Body = body}, p.arena)
	}
	if match(p, .KwReturn) {
		if check(p, .Newline) || check(p, .Dedent) || check(p, .Eof) {
			return ast.box_st_expr(ast.StReturn{Value = nil}, p.arena)
		}
		return ast.box_st_expr(ast.StReturn{Value = parse_st_expr(p)}, p.arena)
	}
	return parse_st_assign(p)
}

parse_if_expr :: proc(p: ^Parser) -> ^ast.StExpr {
	cond := parse_st_expr(p)
	consume(p, .KwThen, "Expected 'then' after if condition")
	then_br := parse_suite_or_expr(p)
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
	if match(p, .Eq, .PlusEq, .MinusEq) {
		op := previous(p).lexeme
		rhs := parse_suite_or_expr(p)
		return ast.box_st_expr(ast.StAssign{Target = expr, Op = op, Value = rhs}, p.arena)
	}
	return expr
}

parse_st_match :: proc(p: ^Parser) -> ^ast.StExpr {
	expr := parse_st_or(p)
	if match(p, .KwMatch) {
		consume(p, .Indent, "Expected indented 'case' arms after 'match'")
		cases := make([dynamic]ast.StMatchCase, 0, p.arena)
		skip_newlines(p)
		for !check(p, .Dedent) && !is_at_end(p) {
			consume(p, .KwCase, "Expected 'case' in match expression")
			pat := parse_pattern(p)
			consume(p, .FatArrow, "Expected '=>' after match pattern")
			body := parse_suite_or_expr(p)
			append(&cases, ast.StMatchCase{Pattern = pat, Body = body})
			skip_newlines(p)
		}
		consume(p, .Dedent, "Expected dedent after match cases")
		return ast.box_st_expr(ast.StMatch{Scrutinee = expr, Cases = cases[:]}, p.arena)
	}
	return expr
}

parse_pattern :: proc(p: ^Parser) -> ast.StPattern {
	if check(p, .Ident) {
		id1 := advance(p).lexeme
		if id1 == "_" {
			return ast.StWildcardPattern{Name = "_"}
		}
		if match(p, .Dot) {
			enum_qual := id1
			tag := consume(p, .Ident, "Expected variant name after '.'").lexeme
			if match(p, .Dot) {
				enum_qual = fmt.aprintf("%s.%s", id1, tag, allocator = p.arena)
				tag = consume(p, .Ident, "Expected variant name after '.'").lexeme
			}
			has_parens := false
			bindings := make([dynamic]string, 0, p.arena)
			if match(p, .LParen) {
				has_parens = true
				if !check(p, .RParen) {
					for {
						b := consume(p, .Ident, "Expected pattern variable").lexeme
						append(&bindings, b)
						if !match(p, .Comma) do break
					}
				}
				consume(p, .RParen, "Expected ')' after pattern bindings")
			}
			return ast.StVariantPattern {
				EnumName  = enum_qual,
				TagName   = tag,
				Bindings  = bindings[:],
				HasParens = has_parens,
			}
		}
		if match(p, .LParen) {
			bindings := make([dynamic]string, 0, p.arena)
			if !check(p, .RParen) {
				for {
					b := consume(p, .Ident, "Expected pattern variable").lexeme
					append(&bindings, b)
					if !match(p, .Comma) do break
				}
			}
			consume(p, .RParen, "Expected ')' after pattern bindings")
			return ast.StVariantPattern {
				TagName   = id1,
				Bindings  = bindings[:],
				HasParens = true,
			}
		}
		if len(id1) > 0 && id1[0] >= 'A' && id1[0] <= 'Z' {
			return ast.StVariantPattern{TagName = id1}
		}
		return ast.StWildcardPattern{Name = id1}
	}
	lit := parse_st_unary(p)
	return ast.StLitPattern{Lit = lit}
}

parse_st_or :: proc(p: ^Parser) -> ^ast.StExpr {
	expr := parse_st_and(p)
	for match(p, .OrOr) {
		right := parse_st_and(p)
		expr = ast.box_st_expr(ast.StBinary{Op = "||", Left = expr, Right = right}, p.arena)
	}
	return expr
}

parse_st_and :: proc(p: ^Parser) -> ^ast.StExpr {
	expr := parse_st_equality(p)
	for match(p, .AndAnd) {
		right := parse_st_equality(p)
		expr = ast.box_st_expr(ast.StBinary{Op = "&&", Left = expr, Right = right}, p.arena)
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
	expr := parse_st_cons(p)
	for match(p, .Lt, .Le, .Gt, .Ge) {
		op := previous(p).lexeme
		right := parse_st_cons(p)
		expr = ast.box_st_expr(ast.StBinary{Op = op, Left = expr, Right = right}, p.arena)
	}
	return expr
}

// Right-associative `::` cons operator
parse_st_cons :: proc(p: ^Parser) -> ^ast.StExpr {
	expr := parse_st_term(p)
	if match(p, .ColonColon) {
		right := parse_st_cons(p)
		return ast.box_st_expr(ast.StBinary{Op = "::", Left = expr, Right = right}, p.arena)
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
	for match(p, .Star, .Slash, .Percent) {
		op := previous(p).lexeme
		right := parse_st_unary(p)
		expr = ast.box_st_expr(ast.StBinary{Op = op, Left = expr, Right = right}, p.arena)
	}
	return expr
}

parse_st_unary :: proc(p: ^Parser) -> ^ast.StExpr {
	if match(p, .Minus, .Bang) {
		op := previous(p).lexeme
		operand := parse_st_unary(p)
		return ast.box_st_expr(ast.StUnary{Op = op, Operand = operand}, p.arena)
	}
	return parse_st_postfix(p)
}

parse_st_postfix :: proc(p: ^Parser) -> ^ast.StExpr {
	expr := parse_st_primary(p)
	for {
		if match(p, .Dot) {
			member := consume(p, .Ident, "Expected member name after '.'").lexeme
			expr = ast.box_st_expr(ast.StMember{Object = expr, Member = member}, p.arena)
		} else if match(p, .LParen) {
			args := make([dynamic]^ast.StExpr, 0, p.arena)
			if !check(p, .RParen) {
				for {
					append(&args, parse_st_expr(p))
					if !match(p, .Comma) do break
				}
			}
			consume(p, .RParen, "Expected ')' after arguments")
			expr = ast.box_st_expr(ast.StCall{Callee = expr, Args = args[:]}, p.arena)
		} else if check(p, .Colon) && is_colon_arg_ahead(p) {
			advance(p) // consume ':'
			arg := parse_suite_or_expr(p)
			args := make([]^ast.StExpr, 1, p.arena)
			args[0] = arg
			expr = ast.box_st_expr(ast.StCall{Callee = expr, Args = args}, p.arena)
		} else {
			break
		}
	}
	return expr
}

parse_st_primary :: proc(p: ^Parser) -> ^ast.StExpr {
	if match(p, .KwNew) {
		tname := consume(p, .Ident, "Expected type name after 'new'").lexeme
		if tname == "Array" {
			consume(p, .LBracket, "Expected '[' after 'new Array'")
			elem_type := parse_type(p)
			consume(p, .RBracket, "Expected ']' after array element type")
			consume(p, .LParen, "Expected '(' for array size")
			size_expr := parse_st_expr(p)
			consume(p, .RParen, "Expected ')' after array size")
			return ast.box_st_expr(ast.StNewArray{ElemType = elem_type, Size = size_expr}, p.arena)
		}
		callee: ^ast.StExpr = ast.box_st_expr(ast.StIdent{Name = tname}, p.arena)
		for match(p, .Dot) {
			sub := consume(p, .Ident, "Expected type name after '.'").lexeme
			callee = ast.box_st_expr(ast.StMember{Object = callee, Member = sub}, p.arena)
		}
		args := make([dynamic]^ast.StExpr, 0, p.arena)
		if match(p, .LParen) {
			if !check(p, .RParen) {
				for {
					append(&args, parse_st_expr(p))
					if !match(p, .Comma) do break
				}
			}
			consume(p, .RParen, "Expected ')' after constructor arguments")
		}
		return ast.box_st_expr(ast.StCall{Callee = callee, Args = args[:]}, p.arena)
	}

	tok_cur := advance(p)
	#partial switch tok_cur.kind {
	case .IntLit:
		val, ok := strconv.parse_i64(tok_cur.lexeme)
		if !ok do syntax_error(p, "Invalid integer literal")
		return ast.box_st_expr(ast.StIntLit{Value = val}, p.arena)
	case .FloatLit:
		val, ok := strconv.parse_f64(tok_cur.lexeme)
		if !ok do syntax_error(p, "Invalid float literal")
		return ast.box_st_expr(ast.StFloatLit{Value = val}, p.arena)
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
	case .Ident:
		return ast.box_st_expr(ast.StIdent{Name = tok_cur.lexeme}, p.arena)
	case .LBrace:
		stmts := make([dynamic]ast.StStmt, 0, p.arena)
		skip_newlines(p)
		for !check(p, .RBrace) && !is_at_end(p) {
			append(&stmts, parse_st_stmt(p))
			skip_newlines(p)
		}
		consume(p, .RBrace, "Expected '}' to close block expression")
		return ast.box_st_expr(ast.StBlock{Stmts = stmts[:]}, p.arena)
	case .LParen:
		if match(p, .RParen) {
			return ast.box_st_expr(ast.StBlock{Stmts = nil}, p.arena)
		}
		inner := parse_st_expr(p)
		consume(p, .RParen, "Expected ')' after grouped expression")
		return inner
	case:
		fmt.eprintfln("%s:%d:%d: Unexpected token %v ('%s')", p.filepath, tok_cur.line, tok_cur.col, tok_cur.kind, tok_cur.lexeme)
		os.exit(1)
	}
	return nil
}

// ============================================================================
// Lookahead & Utility Helpers
// ============================================================================

is_paren_lambda_ahead :: proc(p: ^Parser) -> bool {
	// Current token is LParen; scan for matching RParen and check if FatArrow follows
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

is_colon_arg_ahead :: proc(p: ^Parser) -> bool {
	// Current token is Colon; check if followed by Indent or a lambda
	next := peek_offset(p, 1)
	if next.kind == .Indent {
		return true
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

advance :: proc(p: ^Parser) -> tok.Token {
	if !is_at_end(p) {
		p.current += 1
	}
	return previous(p)
}

consume :: proc(p: ^Parser, kind: tok.TokenKind, msg: string) -> tok.Token {
	if check(p, kind) do return advance(p)
	syntax_error(p, msg)
	return tok.Token{}
}

syntax_error :: proc(p: ^Parser, msg: string) {
	t := peek(p)
	fmt.eprintfln("%s:%d:%d: Syntax error (found %v '%s'): %s", p.filepath, t.line, t.col, t.kind, t.lexeme, msg)
	os.exit(1)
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

free_allocated_dyn_arrs :: proc() {
	for arr in allocated_dyn_arrs {
		delete(arr^)
		free(arr)
	}
	delete(allocated_dyn_arrs)
	allocated_dyn_arrs = {}
}
