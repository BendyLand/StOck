package compile

import "core:mem"

import "../ast"

// ============================================================================
// Free-Variable, Pattern-Binding, and Captured-Var Analysis Helpers
// ============================================================================

clone_bool_map :: proc(src: map[string]bool, arena: mem.Allocator) -> map[string]bool {
	dst := make(map[string]bool, allocator = arena)
	for k, v in src {
		dst[k] = v
	}
	return dst
}

collect_pattern_bindings :: proc(pat: ast.StPattern, out: ^map[string]bool) {
	switch p in pat {
	case ast.StWildcardPattern:
		if p.Name != "_" && p.Name != "" {
			out[p.Name] = true
		}
	case ast.StLitPattern:
		return
	case ast.StTuplePattern:
		for el in p.Elems {
			collect_pattern_bindings(el, out)
		}
	case ast.StConsPattern:
		collect_pattern_bindings(p.Head^, out)
		collect_pattern_bindings(p.Tail^, out)
	case ast.StListPattern:
		for el in p.Elems {
			collect_pattern_bindings(el, out)
		}
	case ast.StOrPattern:
		collect_pattern_bindings(p.Left^, out)
		collect_pattern_bindings(p.Right^, out)
	case ast.StVariantPattern:
		for sub in p.SubPatterns {
			collect_pattern_bindings(sub, out)
		}
	}
}

collect_pattern_free_mentions :: proc(pat: ast.StPattern, bound: map[string]bool, out: ^map[string]bool, arena: mem.Allocator) {
	switch p in pat {
	case ast.StWildcardPattern:
		return
	case ast.StLitPattern:
		collect_free_mentions(p.Lit, bound, out, arena)
	case ast.StTuplePattern:
		for el in p.Elems {
			collect_pattern_free_mentions(el, bound, out, arena)
		}
	case ast.StConsPattern:
		collect_pattern_free_mentions(p.Head^, bound, out, arena)
		collect_pattern_free_mentions(p.Tail^, bound, out, arena)
	case ast.StListPattern:
		for el in p.Elems {
			collect_pattern_free_mentions(el, bound, out, arena)
		}
	case ast.StOrPattern:
		collect_pattern_free_mentions(p.Left^, bound, out, arena)
		collect_pattern_free_mentions(p.Right^, bound, out, arena)
	case ast.StVariantPattern:
		for sub in p.SubPatterns {
			collect_pattern_free_mentions(sub, bound, out, arena)
		}
	}
}

collect_free_mentions :: proc(
	expr: ^ast.StExpr,
	bound: map[string]bool,
	out: ^map[string]bool,
	arena: mem.Allocator,
	out_nodes: ^map[string]^ast.StExpr = nil,
) {
	if expr == nil do return
	switch e in expr^ {
	case ast.StIntLit, ast.StFloatLit, ast.StBoolLit, ast.StCharLit, ast.StStringLit, ast.StNilLit, ast.StNullLit, ast.StBreak, ast.StContinue:
		return
	case ast.StTupleExpr:
		for el in e.Elems {
			collect_free_mentions(el, bound, out, arena, out_nodes)
		}
	case ast.StTypeAscription:
		collect_free_mentions(e.Expr, bound, out, arena, out_nodes)
	case ast.StRange:
		collect_free_mentions(e.Start, bound, out, arena, out_nodes)
		collect_free_mentions(e.End, bound, out, arena, out_nodes)
		collect_free_mentions(e.Step, bound, out, arena, out_nodes)
	case ast.StIdent:
		if !bound[e.Name] {
			out[e.Name] = true
			if out_nodes != nil {
				if _, exists := out_nodes[e.Name]; !exists {
					out_nodes[e.Name] = expr
				}
			}
		}
	case ast.StUnary:
		collect_free_mentions(e.Operand, bound, out, arena, out_nodes)
	case ast.StTry:
		collect_free_mentions(e.Operand, bound, out, arena, out_nodes)
	case ast.StBinary:
		collect_free_mentions(e.Left, bound, out, arena, out_nodes)
		collect_free_mentions(e.Right, bound, out, arena, out_nodes)
	case ast.StAssign:
		collect_free_mentions(e.Target, bound, out, arena, out_nodes)
		collect_free_mentions(e.Value, bound, out, arena, out_nodes)
	case ast.StMember:
		collect_free_mentions(e.Object, bound, out, arena, out_nodes)
	case ast.StCall:
		collect_free_mentions(e.Callee, bound, out, arena, out_nodes)
		for arg in e.Args {
			collect_free_mentions(arg, bound, out, arena, out_nodes)
		}
	case ast.StNewArray:
		collect_free_mentions(e.Size, bound, out, arena, out_nodes)
	case ast.StIf:
		collect_free_mentions(e.Cond, bound, out, arena, out_nodes)
		collect_free_mentions(e.ThenBranch, bound, out, arena, out_nodes)
		collect_free_mentions(e.ElseBranch, bound, out, arena, out_nodes)
	case ast.StWhile:
		collect_free_mentions(e.Cond, bound, out, arena, out_nodes)
		collect_free_mentions(e.Body, bound, out, arena, out_nodes)
	case ast.StFor:
		inner := clone_bool_map(bound, arena)
		for cl in e.Clauses {
			if cl.Pattern != nil {
				collect_pattern_free_mentions(cl.Pattern^, inner, out, arena)
			}
			collect_free_mentions(cl.Expr, inner, out, arena, out_nodes)
			if cl.VarName != "" {
				inner[cl.VarName] = true
			}
			if cl.Pattern != nil {
				collect_pattern_bindings(cl.Pattern^, &inner)
			}
		}
		collect_free_mentions(e.Body, inner, out, arena, out_nodes)
	case ast.StMatch:
		collect_free_mentions(e.Scrutinee, bound, out, arena, out_nodes)
		for mc in e.Cases {
			collect_pattern_free_mentions(mc.Pattern, bound, out, arena)
			inner := clone_bool_map(bound, arena)
			collect_pattern_bindings(mc.Pattern, &inner)
			collect_free_mentions(mc.Guard, inner, out, arena, out_nodes)
			collect_free_mentions(mc.Body, inner, out, arena, out_nodes)
		}
	case ast.StLambda:
		inner := clone_bool_map(bound, arena)
		for p in e.Params {
			inner[p] = true
		}
		collect_free_mentions(e.Body, inner, out, arena, out_nodes)
	case ast.StComptime:
		collect_free_mentions(e.Body, bound, out, arena, out_nodes)
	case ast.StReturn:
		collect_free_mentions(e.Value, bound, out, arena, out_nodes)
	case ast.StBlock:
		inner := clone_bool_map(bound, arena)
		for stmt in e.Stmts {
			if ld, is_ld := stmt.(ast.StLocalDefStmt); is_ld {
				inner[ld.Method.Name] = true
			}
		}
		for stmt in e.Stmts {
			switch s in stmt {
			case ast.StValVarStmt:
				collect_free_mentions(s.Init, inner, out, arena, out_nodes)
				if s.Pattern != nil {
					collect_pattern_free_mentions(s.Pattern^, inner, out, arena)
					collect_pattern_bindings(s.Pattern^, &inner)
				} else {
					inner[s.Name] = true
				}
			case ast.StLocalDefStmt:
				def_inner := clone_bool_map(inner, arena)
				for p in s.Method.Params {
					collect_free_mentions(p.Default, def_inner, out, arena, out_nodes)
					def_inner[p.Name] = true
				}
				collect_free_mentions(s.Method.Body, def_inner, out, arena, out_nodes)
			case ast.StTypeAliasStmt:
			case ast.StDeferStmt:
				collect_free_mentions(s.Body, inner, out, arena, out_nodes)
			case ast.StExprStmt:
				collect_free_mentions(s.Expr, inner, out, arena, out_nodes)
			}
		}
	}
}

scan_captured_vars_in_expr :: proc(expr: ^ast.StExpr, captured: ^map[string]bool, arena: mem.Allocator) {
	if expr == nil do return
	#partial switch e in expr^ {
	case ast.StTupleExpr:
		for el in e.Elems {
			scan_captured_vars_in_expr(el, captured, arena)
		}
	case ast.StTypeAscription:
		scan_captured_vars_in_expr(e.Expr, captured, arena)
	case ast.StRange:
		scan_captured_vars_in_expr(e.Start, captured, arena)
		scan_captured_vars_in_expr(e.End, captured, arena)
		scan_captured_vars_in_expr(e.Step, captured, arena)
	case ast.StUnary:
		scan_captured_vars_in_expr(e.Operand, captured, arena)
	case ast.StTry:
		scan_captured_vars_in_expr(e.Operand, captured, arena)
	case ast.StBinary:
		scan_captured_vars_in_expr(e.Left, captured, arena)
		scan_captured_vars_in_expr(e.Right, captured, arena)
	case ast.StAssign:
		scan_captured_vars_in_expr(e.Target, captured, arena)
		scan_captured_vars_in_expr(e.Value, captured, arena)
	case ast.StMember:
		scan_captured_vars_in_expr(e.Object, captured, arena)
	case ast.StCall:
		scan_captured_vars_in_expr(e.Callee, captured, arena)
		for arg in e.Args {
			scan_captured_vars_in_expr(arg, captured, arena)
		}
	case ast.StNewArray:
		scan_captured_vars_in_expr(e.Size, captured, arena)
	case ast.StIf:
		scan_captured_vars_in_expr(e.Cond, captured, arena)
		scan_captured_vars_in_expr(e.ThenBranch, captured, arena)
		scan_captured_vars_in_expr(e.ElseBranch, captured, arena)
	case ast.StWhile:
		scan_captured_vars_in_expr(e.Cond, captured, arena)
		scan_captured_vars_in_expr(e.Body, captured, arena)
	case ast.StFor:
		for cl in e.Clauses {
			scan_captured_vars_in_expr(cl.Expr, captured, arena)
		}
		scan_captured_vars_in_expr(e.Body, captured, arena)
	case ast.StMatch:
		scan_captured_vars_in_expr(e.Scrutinee, captured, arena)
		for mc in e.Cases {
			scan_captured_vars_in_expr(mc.Guard, captured, arena)
			scan_captured_vars_in_expr(mc.Body, captured, arena)
		}
	case ast.StLambda:
		bound := make(map[string]bool, allocator = arena)
		for p in e.Params {
			bound[p] = true
		}
		collect_free_mentions(e.Body, bound, captured, arena)
		scan_captured_vars_in_expr(e.Body, captured, arena)
	case ast.StComptime:
		scan_captured_vars_in_expr(e.Body, captured, arena)
	case ast.StReturn:
		scan_captured_vars_in_expr(e.Value, captured, arena)
	case ast.StBlock:
		for stmt in e.Stmts {
			switch s in stmt {
			case ast.StValVarStmt:
				scan_captured_vars_in_expr(s.Init, captured, arena)
			case ast.StLocalDefStmt:
				bound := make(map[string]bool, allocator = arena)
				bound[s.Method.Name] = true
				for p in s.Method.Params {
					scan_captured_vars_in_expr(p.Default, captured, arena)
					bound[p.Name] = true
				}
				collect_free_mentions(s.Method.Body, bound, captured, arena)
				scan_captured_vars_in_expr(s.Method.Body, captured, arena)
			case ast.StTypeAliasStmt:
			case ast.StDeferStmt:
				scan_captured_vars_in_expr(s.Body, captured, arena)
			case ast.StExprStmt:
				scan_captured_vars_in_expr(s.Expr, captured, arena)
			}
		}
	}
}

