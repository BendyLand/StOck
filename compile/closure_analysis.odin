package compile

import "core:mem"
import "core:slice"
import "core:strings"

import "../ast"
import "../types"

emit_lambda :: proc(c: ^StCompiler, fs: ^FuncScope, lam: ast.StLambda) {
	mentions := make(map[string]bool, allocator = c.arena)
	bound := make(map[string]bool, allocator = c.arena)
	for p in lam.Params {
		bound[p] = true
	}
	collect_free_mentions(lam.Body, bound, &mentions, c.arena)

	captures := make([dynamic]string, 0, c.arena)
	boxed_uv := make(map[string]bool, allocator = c.arena)
	needs_this := false

	for name in mentions {
		if b, ok := lookup_local(fs, name); ok {
			append(&captures, name)
			if b.boxed {
				boxed_uv[name] = true
			}
		} else if _, is_ct := lookup_comptime_local(fs, name); is_ct {
			append(&captures, name)
		} else if _, ok := fs.upvalues[name]; ok {
			append(&captures, name)
			if fs.boxed_upvalues[name] {
				boxed_uv[name] = true
			}
		} else if fs.has_this {
			if name == "this" || owner_has_field(c, fs, name) {
				needs_this = true
			} else if _, _, has_m := owner_find_method(c, fs, name); has_m {
				needs_this = true
			}
		}
	}
	if needs_this && !slice.contains(captures[:], "this") {
		append(&captures, "this")
	}

	lbl := st_new_lambda_label(c)
	append(&c.pending_lambdas, DeferredLambda{
		label            = lbl,
		params           = lam.Params,
		body             = lam.Body,
		captures         = captures[:],
		boxed_upvalues   = boxed_uv,
		enclosing_class  = fs.enclosing_class if needs_this else "",
		enclosing_object = fs.enclosing_object if needs_this else "",
		enclosing_enum   = fs.enclosing_enum if needs_this else "",
		has_this         = needs_this,
		pkg_id           = fs.pkg_id,
		filepath         = fs.filepath,
		file_imports     = fs.file_imports,
	})

	for cap_name in captures {
		if cap_name == "this" {
			emit_load_this(c, fs)
		} else if b, ok := lookup_local(fs, cap_name); ok {
			st_emit(c, .LoadLocal, types.data(i64(b.slot), nil))
		} else if cidx, is_ct := lookup_comptime_local(fs, cap_name); is_ct {
			st_emit(c, .PushConst, types.data(i64(cidx), nil))
		} else if uv_idx, ok := fs.upvalues[cap_name]; ok {
			st_emit(c, .LoadUpvalue, types.data(i64(uv_idx), nil))
		}
	}
	st_emit(c, .Push, types.data(i64(len(captures)), nil))
	st_emit_jump(c, .MakeClosure, lbl)
}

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
) {
	if expr == nil do return
	switch e in expr^ {
	case ast.StIntLit, ast.StFloatLit, ast.StBoolLit, ast.StCharLit, ast.StStringLit, ast.StNilLit, ast.StNullLit, ast.StBreak, ast.StContinue:
		return
	case ast.StTupleExpr:
		for el in e.Elems {
			collect_free_mentions(el, bound, out, arena)
		}
	case ast.StRange:
		collect_free_mentions(e.Start, bound, out, arena)
		collect_free_mentions(e.End, bound, out, arena)
		collect_free_mentions(e.Step, bound, out, arena)
	case ast.StIdent:
		if !bound[e.Name] {
			out[e.Name] = true
		}
	case ast.StUnary:
		collect_free_mentions(e.Operand, bound, out, arena)
	case ast.StBinary:
		collect_free_mentions(e.Left, bound, out, arena)
		collect_free_mentions(e.Right, bound, out, arena)
	case ast.StAssign:
		collect_free_mentions(e.Target, bound, out, arena)
		collect_free_mentions(e.Value, bound, out, arena)
	case ast.StMember:
		collect_free_mentions(e.Object, bound, out, arena)
	case ast.StCall:
		collect_free_mentions(e.Callee, bound, out, arena)
		for arg in e.Args {
			collect_free_mentions(arg, bound, out, arena)
		}
	case ast.StNewArray:
		collect_free_mentions(e.Size, bound, out, arena)
	case ast.StIf:
		collect_free_mentions(e.Cond, bound, out, arena)
		collect_free_mentions(e.ThenBranch, bound, out, arena)
		collect_free_mentions(e.ElseBranch, bound, out, arena)
	case ast.StWhile:
		collect_free_mentions(e.Cond, bound, out, arena)
		collect_free_mentions(e.Body, bound, out, arena)
	case ast.StFor:
		inner := clone_bool_map(bound, arena)
		for cl in e.Clauses {
			if cl.Pattern != nil {
				collect_pattern_free_mentions(cl.Pattern^, inner, out, arena)
			}
			collect_free_mentions(cl.Expr, inner, out, arena)
			if cl.VarName != "" {
				inner[cl.VarName] = true
			}
			if cl.Pattern != nil {
				collect_pattern_bindings(cl.Pattern^, &inner)
			}
		}
		collect_free_mentions(e.Body, inner, out, arena)
	case ast.StMatch:
		collect_free_mentions(e.Scrutinee, bound, out, arena)
		for mc in e.Cases {
			collect_pattern_free_mentions(mc.Pattern, bound, out, arena)
			inner := clone_bool_map(bound, arena)
			collect_pattern_bindings(mc.Pattern, &inner)
			collect_free_mentions(mc.Guard, inner, out, arena)
			collect_free_mentions(mc.Body, inner, out, arena)
		}
	case ast.StLambda:
		inner := clone_bool_map(bound, arena)
		for p in e.Params {
			inner[p] = true
		}
		collect_free_mentions(e.Body, inner, out, arena)
	case ast.StComptime:
		collect_free_mentions(e.Body, bound, out, arena)
	case ast.StReturn:
		collect_free_mentions(e.Value, bound, out, arena)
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
				collect_free_mentions(s.Init, inner, out, arena)
				if s.Pattern != nil {
					collect_pattern_free_mentions(s.Pattern^, inner, out, arena)
					collect_pattern_bindings(s.Pattern^, &inner)
				} else {
					inner[s.Name] = true
				}
			case ast.StLocalDefStmt:
				def_inner := clone_bool_map(inner, arena)
				for p in s.Method.Params {
					collect_free_mentions(p.Default, def_inner, out, arena)
					def_inner[p.Name] = true
				}
				collect_free_mentions(s.Method.Body, def_inner, out, arena)
			case ast.StTypeAliasStmt:
			case ast.StDeferStmt:
				collect_free_mentions(s.Body, inner, out, arena)
			case ast.StExprStmt:
				collect_free_mentions(s.Expr, inner, out, arena)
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
	case ast.StRange:
		scan_captured_vars_in_expr(e.Start, captured, arena)
		scan_captured_vars_in_expr(e.End, captured, arena)
		scan_captured_vars_in_expr(e.Step, captured, arena)
	case ast.StUnary:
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

