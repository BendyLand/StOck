package compile

import "base:builtin"
import "core:fmt"
import "core:mem"
import "core:slice"
import "core:strings"

import "../ast"
import "../types"

// ============================================================================
// Expression, Statement, Lambda & Pattern Codegen
// ============================================================================

has_active_defers :: proc(fs: ^FuncScope, from_depth: int) -> bool {
	for i := len(fs.defer_scopes) - 1; i >= from_depth && i >= 0; i -= 1 {
		if len(fs.defer_scopes[i]) > 0 {
			return true
		}
	}
	return false
}

emit_unwind_defers :: proc(c: ^StCompiler, fs: ^FuncScope, from_depth: int) {
	if !has_active_defers(fs, from_depth) {
		return
	}
	orig_outer := make([][]^ast.StExpr, len(fs.defer_scopes), c.arena)
	for sc, idx in fs.defer_scopes {
		snap := make([]^ast.StExpr, len(sc), c.arena)
		copy(snap, sc[:])
		orig_outer[idx] = snap
	}

	for sc_idx := len(orig_outer) - 1; sc_idx >= from_depth && sc_idx >= 0; sc_idx -= 1 {
		snap := orig_outer[sc_idx]
		for d_idx := len(snap) - 1; d_idx >= 0; d_idx -= 1 {
			clear(&fs.defer_scopes)
			for k in 0 ..= sc_idx {
				sub := make([dynamic]^ast.StExpr, 0, c.arena)
				limit := d_idx if k == sc_idx else len(orig_outer[k])
				for m in 0 ..< limit {
					append(&sub, orig_outer[k][m])
				}
				append(&fs.defer_scopes, sub)
			}
			emit_st_void_expr(c, fs, snap[d_idx])
		}
	}

	clear(&fs.defer_scopes)
	for snap in orig_outer {
		restored := make([dynamic]^ast.StExpr, len(snap), c.arena)
		copy(restored[:], snap)
		append(&fs.defer_scopes, restored)
	}
}

emit_lambda :: proc(c: ^StCompiler, fs: ^FuncScope, lam: ast.StLambda, local_def_md: Maybe(ast.StMethodDecl) = nil) {
	mentions := make(map[string]bool, allocator = c.arena)
	bound := make(map[string]bool, allocator = c.arena)
	for p in lam.Params {
		bound[p] = true
	}
	collect_free_mentions(lam.Body, bound, &mentions, c.arena)

	if local_def_md == nil && fs.tco.is_tailrec_ann && fs.tco.method_name != "" {
		dummy_tc := 0
		ast_scan_tailrec_calls(
			lam.Body,
			fs.tco.method_name,
			bound,
			false,
			false,
			&dummy_tc,
			&fs.tco.nontail_call_count,
			&fs.tco.first_nontail_pos,
			&fs.tco.nontail_has_defer,
			c.arena,
		)
	}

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
		local_def        = local_def_md,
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

emit_st_block :: proc(c: ^StCompiler, fs: ^FuncScope, stmts: []ast.StStmt, discard_result: bool = false) {
	at_tail := fs.tco.in_tail_pos
	fs.tco.in_tail_pos = false
	defer fs.tco.in_tail_pos = at_tail

	if len(stmts) == 0 {
		if !discard_result {
			st_emit(c, .Push, types.data(nil, nil))
		}
		return
	}
	push_block_scope(fs, c.arena)
	defer pop_block_scope(fs)

	block_has_defer := false
	// Pre-bind all local `def`s in this block into boxed cells so mutual recursion works
	for stmt in stmts {
		if _, is_df := stmt.(ast.StDeferStmt); is_df {
			block_has_defer = true
		}
		if ld, is_ld := stmt.(ast.StLocalDefStmt); is_ld {
			st_emit(c, .Push, types.data(nil, nil))
			st_emit(c, .MakeCell, nil)
			slot := bind_local(fs, ld.Method.Name, false, true)
			st_emit(c, .StoreLocal, types.data(i64(slot), nil))
			fs.local_defs[len(fs.local_defs) - 1][ld.Method.Name] = ld.Method
		}
	}

	for stmt, idx in stmts {
		is_last := idx == len(stmts) - 1
		push_unit := is_last && !discard_result
		switch s in stmt {
		case ast.StValVarStmt:
			if s.Pattern != nil {
				if s.Type != nil {
					check_type_assignable(c, fs, s.Type, s.Init, "pattern declaration")
				}
				pat_exp_t := s.Type if s.Type != nil else infer_concrete_expr_type(c, fs, s.Init, false)
				val_slot := alloc_slot(fs)
				emit_st_expr(c, fs, s.Init)
				st_emit(c, .StoreLocal, types.data(i64(val_slot), nil))

				fail_lbl := st_new_label(c)
				ok_lbl := st_new_label(c)
				emit_pattern_match(c, fs, s.Pattern^, val_slot, fail_lbl, s.IsVar, pat_exp_t)
				st_emit_jump(c, .Jump, ok_lbl)
				st_emit_label(c, fail_lbl)
				st_emit(c, .Push, types.data(false, nil))
				st_emit(c, .Assert, types.data("Pattern destructuring in val/var failed to match", c.arena))
				st_emit_label(c, ok_lbl)

				if push_unit {
					st_emit(c, .Push, types.data(nil, nil))
				}
				continue
			}

			dline := s.Line if s.Line > 0 else current_src_pos.line
			if s.Line <= 0 && s.Init != nil {
				if ip, has_ip := ast.node_pos(s.Init); has_ip && ip.line > 0 {
					dline = ip.line
				}
			}
			if s.Type != nil {
				check_type_assignable(c, fs, s.Type, s.Init, fmt.aprintf("declaration of '%s'", s.Name, allocator = c.arena))
			}
			eff_type := s.Type if s.Type != nil else infer_concrete_expr_type(c, fs, s.Init)
			inferred_tq := infer_static_type_qkey(c, fs, eff_type, s.Init)
			if !s.IsVar && !c.in_comptime_eval && c.eval_comptime_fn != nil {
				if cidx, ok := c.eval_comptime_fn(c, fs, s.Init, false); ok {
					st_emit(c, .PushConst, types.data(i64(cidx), nil))
					slot := bind_local(fs, s.Name, false, false, inferred_tq, eff_type, dline)
					st_emit(c, .StoreLocal, types.data(i64(slot), nil))
					if is_const_deeply_immutable(c, cidx) {
						bind_comptime_local(fs, s.Name, cidx)
					}
					if push_unit {
						st_emit(c, .Push, types.data(nil, nil))
					}
					continue
				}
			}
			boxed := s.IsVar && fs.captured_vars[s.Name]
			emit_st_expr(c, fs, s.Init)
			if boxed {
				st_emit(c, .MakeCell, nil)
			}
			slot := bind_local(fs, s.Name, s.IsVar, boxed, inferred_tq, eff_type, dline)
			st_emit(c, .StoreLocal, types.data(i64(slot), nil))
			if push_unit {
				st_emit(c, .Push, types.data(nil, nil))
			}

		case ast.StLocalDefStmt:
			pnames := make([]string, len(s.Method.Params), c.arena)
			for p, pi in s.Method.Params {
				pnames[pi] = p.Name
			}
			b, _ := lookup_local(fs, s.Method.Name)
			st_emit(c, .LoadLocal, types.data(i64(b.slot), nil))
			lam := ast.StLambda{Params = pnames, Body = s.Method.Body}
			emit_lambda(c, fs, lam, s.Method)
			st_emit(c, .SetCell, nil)
			if push_unit {
				st_emit(c, .Push, types.data(nil, nil))
			}

		case ast.StTypeAliasStmt:
			q := pkg_qual(fs.pkg_id, s.Alias.Name, c.arena)
			c.type_aliases[q] = s.Alias.Target
			c.type_alias_decls[q] = s.Alias
			if push_unit {
				st_emit(c, .Push, types.data(nil, nil))
			}

		case ast.StDeferStmt:
			if len(fs.defer_scopes) > 0 {
				append(&fs.defer_scopes[len(fs.defer_scopes) - 1], s.Body)
			}
			if push_unit {
				st_emit(c, .Push, types.data(nil, nil))
			}

		case ast.StExprStmt:
			last_tail := is_last && at_tail && !block_has_defer && !has_active_defers(fs, 0)
			if !is_last || discard_result {
				fs.tco.in_tail_pos = last_tail
				emit_st_void_expr(c, fs, s.Expr)
				fs.tco.in_tail_pos = false
			} else {
				fs.tco.in_tail_pos = last_tail
				emit_st_expr(c, fs, s.Expr)
				fs.tco.in_tail_pos = false
			}
		}
	}

	cur_depth := len(fs.defer_scopes) - 1
	if cur_depth >= 0 && len(fs.defer_scopes[cur_depth]) > 0 {
		if discard_result {
			emit_unwind_defers(c, fs, cur_depth)
		} else {
			res_slot := alloc_slot(fs)
			st_emit(c, .StoreLocal, types.data(i64(res_slot), nil))
			emit_unwind_defers(c, fs, cur_depth)
			st_emit(c, .LoadLocal, types.data(i64(res_slot), nil))
		}
	}
}

emit_range_as_list :: proc(c: ^StCompiler, fs: ^FuncScope, r: ast.StRange) {
	if r.Step == nil {
		emit_st_expr(c, fs, r.Start)
		emit_st_expr(c, fs, r.End)
		st_emit(c, .InvokeMethod, types.data("to:1" if r.Inclusive else "until:1", c.arena))
		return
	}

	cur_slot := alloc_slot(fs)
	end_slot := alloc_slot(fs)
	step_slot := alloc_slot(fs)
	acc_slot := alloc_slot(fs)

	emit_st_expr(c, fs, r.Start)
	st_emit(c, .StoreLocal, types.data(i64(cur_slot), nil))
	emit_st_expr(c, fs, r.End)
	st_emit(c, .StoreLocal, types.data(i64(end_slot), nil))
	if r.Step != nil {
		emit_st_expr(c, fs, r.Step)
	} else {
		st_emit(c, .Push, types.data(i64(1), nil))
	}
	st_emit(c, .StoreLocal, types.data(i64(step_slot), nil))

	st_emit(c, .Push, types.data(i64(0), nil))
	st_emit(c, .MakeList, nil)
	st_emit(c, .StoreLocal, types.data(i64(acc_slot), nil))

	loop_lbl := st_new_label(c)
	neg_step_lbl := st_new_label(c)
	body_lbl := st_new_label(c)
	done_lbl := st_new_label(c)

	st_emit_label(c, loop_lbl)
	st_emit(c, .LoadLocal, types.data(i64(step_slot), nil))
	st_emit(c, .Push, types.data(i64(0), nil))
	st_emit(c, .Gt, nil)
	st_emit_jump(c, .JumpIfNot, neg_step_lbl)

	st_emit(c, .LoadLocal, types.data(i64(cur_slot), nil))
	st_emit(c, .LoadLocal, types.data(i64(end_slot), nil))
	st_emit(c, .Le if r.Inclusive else .Lt, nil)
	st_emit_jump(c, .JumpIfNot, done_lbl)
	st_emit_jump(c, .Jump, body_lbl)

	st_emit_label(c, neg_step_lbl)
	st_emit(c, .LoadLocal, types.data(i64(step_slot), nil))
	st_emit(c, .Push, types.data(i64(0), nil))
	st_emit(c, .Lt, nil)
	st_emit_jump(c, .JumpIfNot, done_lbl)
	st_emit(c, .LoadLocal, types.data(i64(cur_slot), nil))
	st_emit(c, .LoadLocal, types.data(i64(end_slot), nil))
	st_emit(c, .Ge if r.Inclusive else .Gt, nil)
	st_emit_jump(c, .JumpIfNot, done_lbl)

	st_emit_label(c, body_lbl)
	st_emit(c, .LoadLocal, types.data(i64(cur_slot), nil))
	st_emit(c, .LoadLocal, types.data(i64(acc_slot), nil))
	st_emit(c, .ListCons, nil)
	st_emit(c, .StoreLocal, types.data(i64(acc_slot), nil))

	st_emit(c, .LoadLocal, types.data(i64(cur_slot), nil))
	st_emit(c, .LoadLocal, types.data(i64(step_slot), nil))
	st_emit(c, .Add, nil)
	st_emit(c, .StoreLocal, types.data(i64(cur_slot), nil))
	st_emit_jump(c, .Jump, loop_lbl)

	st_emit_label(c, done_lbl)
	st_emit(c, .LoadLocal, types.data(i64(acc_slot), nil))
	st_emit(c, .ListReverse, nil)
}

emit_for_clauses :: proc(
	c: ^StCompiler,
	fs: ^FuncScope,
	clauses: []ast.StForClause,
	clause_idx: int,
	is_yield: bool,
	yield_slot: int,
	body: ^ast.StExpr,
	current_continue_lbl: string,
	outer_break_lbl: string,
) {
	if clause_idx >= len(clauses) {
		append(&fs.loop_break_labels, outer_break_lbl)
		append(&fs.loop_continue_labels, current_continue_lbl)
		append(&fs.loop_defer_depths, len(fs.defer_scopes))
		if is_yield {
			emit_st_expr(c, fs, body)
		} else {
			emit_st_void_expr(c, fs, body)
		}
		_ = builtin.pop(&fs.loop_defer_depths)
		_ = builtin.pop(&fs.loop_break_labels)
		_ = builtin.pop(&fs.loop_continue_labels)

		if is_yield {
			st_emit(c, .LoadLocal, types.data(i64(yield_slot), nil))
			st_emit(c, .ListCons, nil)
			st_emit(c, .StoreLocal, types.data(i64(yield_slot), nil))
		}
		return
	}

	cl := clauses[clause_idx]
	switch cl.Kind {
	case .Guard:
		emit_st_expr(c, fs, cl.Expr)
		st_emit_jump(c, .JumpIfNot, current_continue_lbl)
		emit_for_clauses(c, fs, clauses, clause_idx + 1, is_yield, yield_slot, body, current_continue_lbl, outer_break_lbl)

	case .ValBind:
		push_block_scope(fs, c.arena)
		inferred_vt := infer_concrete_expr_type(c, fs, cl.Expr, false)
		vt := resolve_for_clause_bind_type(c, fs, cl, inferred_vt, true)
		if cl.Pattern != nil {
			val_slot := alloc_slot(fs)
			emit_st_expr(c, fs, cl.Expr)
			st_emit(c, .StoreLocal, types.data(i64(val_slot), nil))
			emit_pattern_match(c, fs, cl.Pattern^, val_slot, current_continue_lbl, false)
		} else {
			boxed := fs.captured_vars[cl.VarName]
			vq := infer_static_type_qkey(c, fs, vt, cl.Expr)
			emit_st_expr(c, fs, cl.Expr)
			if boxed {
				st_emit(c, .MakeCell, nil)
			}
			slot := bind_local(fs, cl.VarName, false, boxed, vq, vt)
			st_emit(c, .StoreLocal, types.data(i64(slot), nil))
		}
		emit_for_clauses(c, fs, clauses, clause_idx + 1, is_yield, yield_slot, body, current_continue_lbl, outer_break_lbl)
		pop_block_scope(fs)

	case .Generator:
		// Fast zero-allocation integer loop when generator is `i <- start until/to end [by step]`!
		if cl.Pattern == nil && cl.Expr != nil {
			if rng, is_rng := cl.Expr^.(ast.StRange); is_rng {
				push_block_scope(fs, c.arena)
				int_t := resolve_for_clause_bind_type(c, fs, cl, make_named_type("Int", nil, c.arena), true)
				cur_slot := alloc_slot(fs)
				end_slot := alloc_slot(fs)
				step_slot := alloc_slot(fs)
				boxed := fs.captured_vars[cl.VarName]
				var_slot := bind_local(fs, cl.VarName, false, boxed, "", int_t)

				emit_st_expr(c, fs, rng.Start)
				st_emit(c, .StoreLocal, types.data(i64(cur_slot), nil))
				emit_st_expr(c, fs, rng.End)
				st_emit(c, .StoreLocal, types.data(i64(end_slot), nil))
				if rng.Step != nil {
					emit_st_expr(c, fs, rng.Step)
				} else {
					st_emit(c, .Push, types.data(i64(1), nil))
				}
				st_emit(c, .StoreLocal, types.data(i64(step_slot), nil))

				start_lbl := st_new_label(c)
				neg_lbl := st_new_label(c)
				body_entry_lbl := st_new_label(c)
				step_lbl := st_new_label(c)
				end_lbl := st_new_label(c)
				target_break := outer_break_lbl if outer_break_lbl != "" else end_lbl

				st_emit_label(c, start_lbl)
				if rng.Step == nil {
					st_emit(c, .LoadLocal, types.data(i64(cur_slot), nil))
					st_emit(c, .LoadLocal, types.data(i64(end_slot), nil))
					st_emit(c, .Le if rng.Inclusive else .Lt, nil)
					st_emit_jump(c, .JumpIfNot, end_lbl)
				} else {
					st_emit(c, .LoadLocal, types.data(i64(step_slot), nil))
					st_emit(c, .Push, types.data(i64(0), nil))
					st_emit(c, .Gt, nil)
					st_emit_jump(c, .JumpIfNot, neg_lbl)
					st_emit(c, .LoadLocal, types.data(i64(cur_slot), nil))
					st_emit(c, .LoadLocal, types.data(i64(end_slot), nil))
					st_emit(c, .Le if rng.Inclusive else .Lt, nil)
					st_emit_jump(c, .JumpIfNot, end_lbl)
					st_emit_jump(c, .Jump, body_entry_lbl)

					st_emit_label(c, neg_lbl)
					st_emit(c, .LoadLocal, types.data(i64(step_slot), nil))
					st_emit(c, .Push, types.data(i64(0), nil))
					st_emit(c, .Lt, nil)
					st_emit_jump(c, .JumpIfNot, end_lbl)
					st_emit(c, .LoadLocal, types.data(i64(cur_slot), nil))
					st_emit(c, .LoadLocal, types.data(i64(end_slot), nil))
					st_emit(c, .Ge if rng.Inclusive else .Gt, nil)
					st_emit_jump(c, .JumpIfNot, end_lbl)
				}

				st_emit_label(c, body_entry_lbl)
				st_emit(c, .LoadLocal, types.data(i64(cur_slot), nil))
				if boxed {
					st_emit(c, .MakeCell, nil)
				}
				st_emit(c, .StoreLocal, types.data(i64(var_slot), nil))

				emit_for_clauses(c, fs, clauses, clause_idx + 1, is_yield, yield_slot, body, step_lbl, target_break)

				st_emit_label(c, step_lbl)
				st_emit(c, .LoadLocal, types.data(i64(cur_slot), nil))
				st_emit(c, .LoadLocal, types.data(i64(step_slot), nil))
				st_emit(c, .Add, nil)
				st_emit(c, .StoreLocal, types.data(i64(cur_slot), nil))
				st_emit_jump(c, .Jump, start_lbl)

				st_emit_label(c, end_lbl)
				pop_block_scope(fs)
				return
			}
		}

		// Pull-iterator generator when source is `Iterator`, `Set`, `Map`, `Deque`, `Option`, or a user `Iterable`
		coll_t := infer_concrete_expr_type(c, fs, cl.Expr, false)
		elem_t := resolve_for_clause_bind_type(c, fs, cl, infer_for_clause_elem_type(c, fs, coll_t), true)
		elem_q := infer_static_type_qkey(c, fs, elem_t, nil)
		if should_use_iterator_for_generator(c, fs, coll_t, cl.Expr) {
			push_block_scope(fs, c.arena)
			iter_slot := alloc_slot(fs)
			elem_slot := alloc_slot(fs)

			emit_st_expr(c, fs, cl.Expr)
			st_emit(c, .InvokeMethod, types.data("iterator:0", c.arena))
			st_emit(c, .StoreLocal, types.data(i64(iter_slot), nil))

			start_lbl := st_new_label(c)
			end_lbl := st_new_label(c)
			target_break := outer_break_lbl if outer_break_lbl != "" else end_lbl

			st_emit_label(c, start_lbl)
			st_emit(c, .LoadLocal, types.data(i64(iter_slot), nil))
			st_emit(c, .InvokeMethod, types.data("hasNext:0", c.arena))
			st_emit_jump(c, .JumpIfNot, end_lbl)

			st_emit(c, .LoadLocal, types.data(i64(iter_slot), nil))
			st_emit(c, .InvokeMethod, types.data("next:0", c.arena))
			st_emit(c, .StoreLocal, types.data(i64(elem_slot), nil))

			push_block_scope(fs, c.arena)
			if cl.Pattern != nil {
				emit_pattern_match(c, fs, cl.Pattern^, elem_slot, start_lbl, false)
			} else {
				boxed := fs.captured_vars[cl.VarName]
				var_slot := bind_local(fs, cl.VarName, false, boxed, elem_q, elem_t)
				st_emit(c, .LoadLocal, types.data(i64(elem_slot), nil))
				if boxed {
					st_emit(c, .MakeCell, nil)
				}
				st_emit(c, .StoreLocal, types.data(i64(var_slot), nil))
			}

			emit_for_clauses(c, fs, clauses, clause_idx + 1, is_yield, yield_slot, body, start_lbl, target_break)
			pop_block_scope(fs)

			st_emit_jump(c, .Jump, start_lbl)
			st_emit_label(c, end_lbl)
			pop_block_scope(fs)
			return
		}

		// Indexed sequence generator (`List`, `Array`, `String`, `ArrayBuffer`, `Bytes`) with runtime iterator fallback when untyped
		push_block_scope(fs, c.arena)
		coll_slot := alloc_slot(fs)
		len_slot := alloc_slot(fs)
		idx_slot := alloc_slot(fs)
		elem_slot := alloc_slot(fs)

		emit_st_expr(c, fs, cl.Expr)
		st_emit(c, .StoreLocal, types.data(i64(coll_slot), nil))

		if coll_t == nil {
			// Untyped expression: if it is NOT a `List`, `Array`, or `String` at runtime, pull via `.iterator:0`!
			use_idx_lbl := st_new_label(c)
			it_start_lbl := st_new_label(c)
			all_end_lbl := st_new_label(c)
			target_break_dyn := outer_break_lbl if outer_break_lbl != "" else all_end_lbl

			st_emit(c, .LoadLocal, types.data(i64(coll_slot), nil))
			st_emit(c, .IsType, types.data("List", c.arena))
			st_emit_jump(c, .JumpIf, use_idx_lbl)
			st_emit(c, .LoadLocal, types.data(i64(coll_slot), nil))
			st_emit(c, .IsType, types.data("Array", c.arena))
			st_emit_jump(c, .JumpIf, use_idx_lbl)
			st_emit(c, .LoadLocal, types.data(i64(coll_slot), nil))
			st_emit(c, .IsType, types.data("String", c.arena))
			st_emit_jump(c, .JumpIf, use_idx_lbl)

			// Iterator path
			st_emit(c, .LoadLocal, types.data(i64(coll_slot), nil))
			st_emit(c, .InvokeMethod, types.data("iterator:0", c.arena))
			st_emit(c, .StoreLocal, types.data(i64(coll_slot), nil))
			st_emit_label(c, it_start_lbl)
			st_emit(c, .LoadLocal, types.data(i64(coll_slot), nil))
			st_emit(c, .InvokeMethod, types.data("hasNext:0", c.arena))
			st_emit_jump(c, .JumpIfNot, all_end_lbl)
			st_emit(c, .LoadLocal, types.data(i64(coll_slot), nil))
			st_emit(c, .InvokeMethod, types.data("next:0", c.arena))
			st_emit(c, .StoreLocal, types.data(i64(elem_slot), nil))

			push_block_scope(fs, c.arena)
			if cl.Pattern != nil {
				emit_pattern_match(c, fs, cl.Pattern^, elem_slot, it_start_lbl, false)
			} else {
				boxed := fs.captured_vars[cl.VarName]
				var_slot := bind_local(fs, cl.VarName, false, boxed)
				st_emit(c, .LoadLocal, types.data(i64(elem_slot), nil))
				if boxed do st_emit(c, .MakeCell, nil)
				st_emit(c, .StoreLocal, types.data(i64(var_slot), nil))
			}
			emit_for_clauses(c, fs, clauses, clause_idx + 1, is_yield, yield_slot, body, it_start_lbl, target_break_dyn)
			pop_block_scope(fs)
			st_emit_jump(c, .Jump, it_start_lbl)

			// Fast indexed path (`List`, `Array`, `String`)
			st_emit_label(c, use_idx_lbl)
			st_emit(c, .LoadLocal, types.data(i64(coll_slot), nil))
			st_emit(c, .Len, nil)
			st_emit(c, .StoreLocal, types.data(i64(len_slot), nil))
			st_emit(c, .Push, types.data(i64(0), nil))
			st_emit(c, .StoreLocal, types.data(i64(idx_slot), nil))

			idx_start_lbl := st_new_label(c)
			idx_step_lbl := st_new_label(c)
			st_emit_label(c, idx_start_lbl)
			st_emit(c, .LoadLocal, types.data(i64(idx_slot), nil))
			st_emit(c, .LoadLocal, types.data(i64(len_slot), nil))
			st_emit(c, .Lt, nil)
			st_emit_jump(c, .JumpIfNot, all_end_lbl)

			st_emit(c, .LoadLocal, types.data(i64(coll_slot), nil))
			st_emit(c, .LoadLocal, types.data(i64(idx_slot), nil))
			st_emit(c, .GetIndex, nil)
			st_emit(c, .StoreLocal, types.data(i64(elem_slot), nil))

			push_block_scope(fs, c.arena)
			if cl.Pattern != nil {
				emit_pattern_match(c, fs, cl.Pattern^, elem_slot, idx_step_lbl, false)
			} else {
				boxed := fs.captured_vars[cl.VarName]
				var_slot := bind_local(fs, cl.VarName, false, boxed)
				st_emit(c, .LoadLocal, types.data(i64(elem_slot), nil))
				if boxed do st_emit(c, .MakeCell, nil)
				st_emit(c, .StoreLocal, types.data(i64(var_slot), nil))
			}
			emit_for_clauses(c, fs, clauses, clause_idx + 1, is_yield, yield_slot, body, idx_step_lbl, target_break_dyn)
			pop_block_scope(fs)

			st_emit_label(c, idx_step_lbl)
			st_emit(c, .LoadLocal, types.data(i64(idx_slot), nil))
			st_emit(c, .Push, types.data(i64(1), nil))
			st_emit(c, .Add, nil)
			st_emit(c, .StoreLocal, types.data(i64(idx_slot), nil))
			st_emit_jump(c, .Jump, idx_start_lbl)

			st_emit_label(c, all_end_lbl)
			pop_block_scope(fs)
			return
		}

		st_emit(c, .LoadLocal, types.data(i64(coll_slot), nil))
		st_emit(c, .Len, nil)
		st_emit(c, .StoreLocal, types.data(i64(len_slot), nil))
		st_emit(c, .Push, types.data(i64(0), nil))
		st_emit(c, .StoreLocal, types.data(i64(idx_slot), nil))

		start_lbl := st_new_label(c)
		step_lbl := st_new_label(c)
		end_lbl := st_new_label(c)
		target_break := outer_break_lbl if outer_break_lbl != "" else end_lbl

		st_emit_label(c, start_lbl)
		st_emit(c, .LoadLocal, types.data(i64(idx_slot), nil))
		st_emit(c, .LoadLocal, types.data(i64(len_slot), nil))
		st_emit(c, .Lt, nil)
		st_emit_jump(c, .JumpIfNot, end_lbl)

		st_emit(c, .LoadLocal, types.data(i64(coll_slot), nil))
		st_emit(c, .LoadLocal, types.data(i64(idx_slot), nil))
		st_emit(c, .GetIndex, nil)
		st_emit(c, .StoreLocal, types.data(i64(elem_slot), nil))

		push_block_scope(fs, c.arena)
		if cl.Pattern != nil {
			emit_pattern_match(c, fs, cl.Pattern^, elem_slot, step_lbl, false)
		} else {
			boxed := fs.captured_vars[cl.VarName]
			var_slot := bind_local(fs, cl.VarName, false, boxed, elem_q, elem_t)
			st_emit(c, .LoadLocal, types.data(i64(elem_slot), nil))
			if boxed {
				st_emit(c, .MakeCell, nil)
			}
			st_emit(c, .StoreLocal, types.data(i64(var_slot), nil))
		}

		emit_for_clauses(c, fs, clauses, clause_idx + 1, is_yield, yield_slot, body, step_lbl, target_break)
		pop_block_scope(fs)

		st_emit_label(c, step_lbl)
		st_emit(c, .LoadLocal, types.data(i64(idx_slot), nil))
		st_emit(c, .Push, types.data(i64(1), nil))
		st_emit(c, .Add, nil)
		st_emit(c, .StoreLocal, types.data(i64(idx_slot), nil))
		st_emit_jump(c, .Jump, start_lbl)

		st_emit_label(c, end_lbl)
		pop_block_scope(fs)
	}
}

emit_st_expr :: proc(c: ^StCompiler, fs: ^FuncScope, expr: ^ast.StExpr) {
	at_tail := fs.tco.in_tail_pos
	fs.tco.in_tail_pos = false
	defer fs.tco.in_tail_pos = at_tail

	if expr == nil {
		st_emit(c, .Push, types.data(nil, nil))
		return
	}
	saved_file := current_src_file
	if fs != nil && fs.filepath != "" {
		current_src_file = fs.filepath
	}
	defer current_src_file = saved_file
	saved_pos := enter_node(expr)
	defer current_src_pos = saved_pos
	switch e in expr^ {
	case ast.StIntLit:
		st_emit(c, .Push, types.data(e.Value, nil))
	case ast.StFloatLit:
		st_emit(c, .Push, types.data(e.Value, nil))
	case ast.StBoolLit:
		st_emit(c, .Push, types.data(e.Value, nil))
	case ast.StCharLit:
		st_emit(c, .Push, types.data(e.Value, nil))
	case ast.StStringLit:
		st_emit(c, .Push, types.data(e.Value, c.arena))
	case ast.StNilLit:
		st_emit(c, .Push, types.data(i64(0), nil))
		st_emit(c, .MakeList, nil)
	case ast.StNullLit:
		st_emit(c, .Push, types.data(nil, nil))
	case ast.StTupleExpr:
		for el in e.Elems {
			emit_st_expr(c, fs, el)
		}
		st_emit(c, .Push, types.data(i64(len(e.Elems)), nil))
		st_emit(c, .MakeVariant, types.data("$Tuple", c.arena))
	case ast.StTypeAscription:
		check_type_assignable(c, fs, e.Type, e.Expr, "type ascription")
		fs.tco.in_tail_pos = at_tail
		emit_st_expr(c, fs, e.Expr)
		fs.tco.in_tail_pos = false
	case ast.StRange:
		emit_range_as_list(c, fs, e)
	case ast.StIdent:
		emit_ident_read(c, fs, e.Name)
	case ast.StUnary:
		emit_st_expr(c, fs, e.Operand)
		switch e.Op {
		case "-":
			st_emit(c, .Neg, nil)
		case "!":
			st_emit(c, .Not, nil)
		case "~":
			st_emit(c, .BitNot, nil)
		case:
			compile_error(fs.filepath, "Unsupported unary operator: %s", e.Op)
		}
	case ast.StBinary:
		if e.Op == "&&" {
			false_lbl := st_new_label(c)
			end_lbl := st_new_label(c)
			emit_st_expr(c, fs, e.Left)
			st_emit_jump(c, .JumpIfNot, false_lbl)
			fs.tco.in_tail_pos = at_tail
			emit_st_expr(c, fs, e.Right)
			fs.tco.in_tail_pos = false
			st_emit_jump(c, .Jump, end_lbl)
			st_emit_label(c, false_lbl)
			st_emit(c, .Push, types.data(false, nil))
			st_emit_label(c, end_lbl)
			return
		}
		if e.Op == "||" {
			true_lbl := st_new_label(c)
			end_lbl := st_new_label(c)
			emit_st_expr(c, fs, e.Left)
			st_emit_jump(c, .JumpIf, true_lbl)
			fs.tco.in_tail_pos = at_tail
			emit_st_expr(c, fs, e.Right)
			fs.tco.in_tail_pos = false
			st_emit_jump(c, .Jump, end_lbl)
			st_emit_label(c, true_lbl)
			st_emit(c, .Push, types.data(true, nil))
			st_emit_label(c, end_lbl)
			return
		}
		// 1. User-defined member operator method on static receiver (`class Vec2 { def +(other: Vec2) }`)
		if e.Op != "==" && e.Op != "!=" {
			qleft := infer_static_type_qkey(c, fs, nil, e.Left)
			if qleft == "" {
				qleft = infer_static_type_qkey(c, fs, infer_concrete_expr_type(c, fs, e.Left, false), e.Left)
			}
			if qleft != "" {
				if md, msite, ok_m := find_method_on_qtype(c, qleft, e.Op); ok_m && len(md.Params) == 1 {
					check_member_visibility(c, fs, qleft, e.Op)
					own_cls := qleft if (qleft in c.classes || qleft in c.traits) else ""
					own_obj := qleft if (qleft in c.objects) else ""
					own_en := qleft if (qleft in c.enum_decls) else ""
					op_call := ast.StCall{Args = []^ast.StExpr{e.Right}}
					emit_st_expr(c, fs, e.Left)
					emit_resolved_args(c, fs, op_call, md.Params, msite, e.Op, own_cls, own_obj, own_en)
					spec := fmt.aprintf("%s:1", e.Op, allocator = c.arena)
					st_emit(c, .InvokeMethod, types.data(spec, c.arena))
					return
				}
			}
			// 2. Extension operator method (`extension (a: Vec) def +(b: Vec)`)
			if ext, ok_ext := find_extension_for_expr(c, fs, e.Left, e.Op); ok_ext && len(ext.method.Params) == 1 {
				// Do not override built-in primitive arithmetic unless receiver matches extension concretely
				is_builtin_arith := e.Op == "+" || e.Op == "-" || e.Op == "*" || e.Op == "/" || e.Op == "%"
				if !is_builtin_arith || (ext.recv_head != "*" && ext.recv_head != "Int" && ext.recv_head != "Double" && ext.recv_head != "String") {
					emit_extension_call(c, fs, ext, e.Left, []^ast.StExpr{e.Right}, nil, nil, at_tail)
					return
				}
			}
		}
		if e.Op == "->" {
			emit_st_expr(c, fs, e.Left)
			emit_st_expr(c, fs, e.Right)
			st_emit(c, .Push, types.data(i64(2), nil))
			st_emit(c, .MakeVariant, types.data("$Tuple", c.arena))
			return
		}
		if e.Op == "|>" {
			if rid, is_rid := e.Right^.(ast.StIdent); is_rid && !is_shadowed(c, fs, rid.Name) {
				if _, _, is_tf := resolve_pkg_func(c, fs, rid.Name); is_tf {
					pcall := ast.StCall{Callee = e.Right, Args = []^ast.StExpr{e.Left}}
					emit_call(c, fs, pcall, at_tail)
					return
				}
			}
			pipe_slot := alloc_slot(fs)
			emit_st_expr(c, fs, e.Left)
			st_emit(c, .StoreLocal, types.data(i64(pipe_slot), nil))
			emit_st_expr(c, fs, e.Right)
			st_emit(c, .LoadLocal, types.data(i64(pipe_slot), nil))
			st_emit(c, .CallValue, types.data(i64(1), nil))
			return
		}
		if e.Op == "++" {
			emit_st_expr(c, fs, e.Left)
			emit_st_expr(c, fs, e.Right)
			st_emit(c, .InvokeMethod, types.data("concat:1", c.arena))
			return
		}
		if e.Op == "**" {
			st_emit(c, .Push, types.data(i64(0), nil))
			st_emit(c, .MakeVariant, types.data("Math#Module", c.arena))
			emit_st_expr(c, fs, e.Left)
			emit_st_expr(c, fs, e.Right)
			st_emit(c, .InvokeMethod, types.data("powOp:2", c.arena))
			return
		}
		emit_st_expr(c, fs, e.Left)
		emit_st_expr(c, fs, e.Right)
		switch e.Op {
		case "+":   st_emit(c, .Add, nil)
		case "-":   st_emit(c, .Sub, nil)
		case "*":   st_emit(c, .Mult, nil)
		case "/":   st_emit(c, .Div, nil)
		case "%":   st_emit(c, .Mod, nil)
		case "&":   st_emit(c, .BitAnd, nil)
		case "|":   st_emit(c, .BitOr, nil)
		case "^":   st_emit(c, .BitXor, nil)
		case "<<":  st_emit(c, .Shl, nil)
		case ">>":  st_emit(c, .Shr, nil)
		case ">>>": st_emit(c, .UShr, nil)
		case "==":  st_emit(c, .Eq, nil)
		case "!=":  st_emit(c, .Neq, nil)
		case "<":   st_emit(c, .Lt, nil)
		case "<=":  st_emit(c, .Le, nil)
		case ">":   st_emit(c, .Gt, nil)
		case ">=":  st_emit(c, .Ge, nil)
		case "::":  st_emit(c, .ListCons, nil)
		case "~>", "<->":
			spec := fmt.aprintf("%s:1", e.Op, allocator = c.arena)
			st_emit(c, .InvokeMethod, types.data(spec, c.arena))
		case:
			compile_error(fs.filepath, "Unsupported binary operator: %s", e.Op)
		}
	case ast.StAssign:
		emit_assign(c, fs, e)
	case ast.StMember:
		emit_member_read(c, fs, e)
	case ast.StCall:
		if merged, ok := flatten_curried_fold_call(c, fs, e); ok {
			emit_call(c, fs, merged, at_tail)
		} else {
			emit_call(c, fs, e, at_tail)
		}
	case ast.StNewArray:
		emit_st_expr(c, fs, e.Size)
		resolved_t := resolve_type_alias(c, fs.pkg_id, fs.file_imports, e.ElemType)
		def_val := default_data_for_type(resolved_t, c.arena)
		st_emit(c, .Push, def_val)
		st_emit(c, .NewArray, nil)
	case ast.StIf:
		if e.ElseBranch == nil {
			skip_lbl := st_new_label(c)
			emit_st_expr(c, fs, e.Cond)
			st_emit_jump(c, .JumpIfNot, skip_lbl)
			fs.tco.in_tail_pos = at_tail
			emit_st_void_expr(c, fs, e.ThenBranch)
			fs.tco.in_tail_pos = false
			st_emit_label(c, skip_lbl)
			st_emit(c, .Push, types.data(nil, nil))
		} else {
			else_lbl := st_new_label(c)
			end_lbl := st_new_label(c)
			emit_st_expr(c, fs, e.Cond)
			st_emit_jump(c, .JumpIfNot, else_lbl)
			fs.tco.in_tail_pos = at_tail
			emit_st_expr(c, fs, e.ThenBranch)
			fs.tco.in_tail_pos = false
			st_emit_jump(c, .Jump, end_lbl)
			st_emit_label(c, else_lbl)
			fs.tco.in_tail_pos = at_tail
			emit_st_expr(c, fs, e.ElseBranch)
			fs.tco.in_tail_pos = false
			st_emit_label(c, end_lbl)
		}
	case ast.StWhile:
		start_lbl := st_new_label(c)
		end_lbl := st_new_label(c)
		st_emit_label(c, start_lbl)
		emit_st_expr(c, fs, e.Cond)
		st_emit_jump(c, .JumpIfNot, end_lbl)
		append(&fs.loop_break_labels, end_lbl)
		append(&fs.loop_continue_labels, start_lbl)
		append(&fs.loop_defer_depths, len(fs.defer_scopes))
		emit_st_void_expr(c, fs, e.Body)
		_ = builtin.pop(&fs.loop_defer_depths)
		_ = builtin.pop(&fs.loop_break_labels)
		_ = builtin.pop(&fs.loop_continue_labels)
		st_emit_jump(c, .Jump, start_lbl)
		st_emit_label(c, end_lbl)
		st_emit(c, .Push, types.data(nil, nil))
	case ast.StFor:
		if try_emit_monadic_for(c, fs, e, false) {
			return
		}
		for_break_lbl := st_new_label(c)
		yield_slot := -1
		if e.IsYield {
			yield_slot = alloc_slot(fs)
			st_emit(c, .Push, types.data(i64(0), nil))
			st_emit(c, .MakeList, nil)
			st_emit(c, .StoreLocal, types.data(i64(yield_slot), nil))
		}
		emit_for_clauses(c, fs, e.Clauses, 0, e.IsYield, yield_slot, e.Body, "", for_break_lbl)
		st_emit_label(c, for_break_lbl)
		if e.IsYield {
			st_emit(c, .LoadLocal, types.data(i64(yield_slot), nil))
			st_emit(c, .ListReverse, nil)
		} else {
			st_emit(c, .Push, types.data(nil, nil))
		}
	case ast.StTry:
		_ = infer_concrete_expr_type(c, fs, expr, true)
		if !fs.in_callable {
			compile_error(fs.filepath, "Compile error: '?' operator can only be used inside a function, method, or lambda")
			emit_st_expr(c, fs, e.Operand)
			return
		}
		try_slot := alloc_slot(fs)
		emit_st_expr(c, fs, e.Operand)
		st_emit(c, .StoreLocal, types.data(i64(try_slot), nil))

		unwrap_lbl := st_new_label(c)
		early_lbl := st_new_label(c)

		st_emit(c, .LoadLocal, types.data(i64(try_slot), nil))
		st_emit(c, .MatchTag, types.data("Result#Ok", c.arena))
		st_emit_jump(c, .JumpIf, unwrap_lbl)

		st_emit(c, .LoadLocal, types.data(i64(try_slot), nil))
		st_emit(c, .MatchTag, types.data("Option#Some", c.arena))
		st_emit_jump(c, .JumpIf, unwrap_lbl)

		st_emit(c, .LoadLocal, types.data(i64(try_slot), nil))
		st_emit(c, .MatchTag, types.data("Result#Err", c.arena))
		st_emit_jump(c, .JumpIf, early_lbl)

		st_emit(c, .LoadLocal, types.data(i64(try_slot), nil))
		st_emit(c, .MatchTag, types.data("Option#None", c.arena))
		st_emit_jump(c, .JumpIf, early_lbl)

		st_emit(c, .Push, types.data(false, nil))
		st_emit(c, .Assert, types.data("TypeError: '?' operator expected Result or Option value", c.arena))

		st_emit_label(c, early_lbl)
		if has_active_defers(fs, 0) {
			emit_unwind_defers(c, fs, 0)
		}
		st_emit(c, .LoadLocal, types.data(i64(try_slot), nil))
		st_emit(c, .Return, nil)

		st_emit_label(c, unwrap_lbl)
		st_emit(c, .LoadLocal, types.data(i64(try_slot), nil))
		st_emit(c, .GetVariantField, types.data(i64(0), nil))
	case ast.StMatch:
		emit_match(c, fs, e, false, at_tail)
	case ast.StLambda:
		emit_lambda(c, fs, e)
	case ast.StComptime:
		if c.in_comptime_eval {
			emit_st_expr(c, fs, e.Body)
		} else if c.eval_comptime_fn != nil {
			if cidx, ok := c.eval_comptime_fn(c, fs, e.Body, true); ok {
				st_emit(c, .PushConst, types.data(i64(cidx), nil))
			} else {
				st_emit(c, .Push, types.data(nil, nil))
			}
		} else {
			st_emit(c, .Push, types.data(nil, nil))
		}
	case ast.StReturn:
		has_defers := has_active_defers(fs, 0)
		if e.Value != nil {
			if fs.return_type != nil {
				check_type_assignable(c, fs, fs.return_type, e.Value, "return statement")
			}
			fs.tco.in_tail_pos = !has_defers
			emit_st_expr(c, fs, e.Value)
			fs.tco.in_tail_pos = false
		} else {
			st_emit(c, .Push, types.data(nil, nil))
		}
		if has_defers {
			ret_slot := alloc_slot(fs)
			st_emit(c, .StoreLocal, types.data(i64(ret_slot), nil))
			emit_unwind_defers(c, fs, 0)
			st_emit(c, .LoadLocal, types.data(i64(ret_slot), nil))
		}
		st_emit(c, .Return, nil)
	case ast.StBreak:
		if len(fs.loop_break_labels) == 0 {
			compile_error(fs.filepath, "Compile error: 'break' outside of a loop")
			st_emit(c, .Push, types.data(nil, nil))
			return
		}
		if len(fs.loop_defer_depths) > 0 {
			emit_unwind_defers(c, fs, fs.loop_defer_depths[len(fs.loop_defer_depths) - 1])
		}
		st_emit_jump(c, .Jump, fs.loop_break_labels[len(fs.loop_break_labels) - 1])
		st_emit(c, .Push, types.data(nil, nil))
	case ast.StContinue:
		if len(fs.loop_continue_labels) == 0 {
			compile_error(fs.filepath, "Compile error: 'continue' outside of a loop")
			st_emit(c, .Push, types.data(nil, nil))
			return
		}
		if len(fs.loop_defer_depths) > 0 {
			emit_unwind_defers(c, fs, fs.loop_defer_depths[len(fs.loop_defer_depths) - 1])
		}
		st_emit_jump(c, .Jump, fs.loop_continue_labels[len(fs.loop_continue_labels) - 1])
		st_emit(c, .Push, types.data(nil, nil))
	case ast.StBlock:
		fs.tco.in_tail_pos = at_tail
		emit_st_block(c, fs, e.Stmts, false)
	}
}

// Emits `expr` for its side effects only, leaving net 0 values on the operand stack
// without emitting redundant `Push (nil)` + `Pop` pairs on void statements.
emit_st_void_expr :: proc(c: ^StCompiler, fs: ^FuncScope, expr: ^ast.StExpr) {
	at_tail := fs.tco.in_tail_pos
	fs.tco.in_tail_pos = false
	defer fs.tco.in_tail_pos = at_tail

	if expr == nil {
		return
	}
	saved_file := current_src_file
	if fs != nil && fs.filepath != "" {
		current_src_file = fs.filepath
	}
	defer current_src_file = saved_file
	saved_pos := enter_node(expr)
	defer current_src_pos = saved_pos

	#partial switch e in expr^ {
	case ast.StIntLit, ast.StFloatLit, ast.StBoolLit, ast.StCharLit, ast.StStringLit, ast.StNullLit, ast.StNilLit:
		return
	case ast.StAssign:
		emit_assign(c, fs, e, true)
		return
	case ast.StBlock:
		fs.tco.in_tail_pos = at_tail
		emit_st_block(c, fs, e.Stmts, true)
		return
	case ast.StIf:
		if e.ElseBranch == nil {
			skip_lbl := st_new_label(c)
			emit_st_expr(c, fs, e.Cond)
			st_emit_jump(c, .JumpIfNot, skip_lbl)
			fs.tco.in_tail_pos = at_tail
			emit_st_void_expr(c, fs, e.ThenBranch)
			fs.tco.in_tail_pos = false
			st_emit_label(c, skip_lbl)
		} else {
			else_lbl := st_new_label(c)
			end_lbl := st_new_label(c)
			emit_st_expr(c, fs, e.Cond)
			st_emit_jump(c, .JumpIfNot, else_lbl)
			fs.tco.in_tail_pos = at_tail
			emit_st_void_expr(c, fs, e.ThenBranch)
			fs.tco.in_tail_pos = false
			st_emit_jump(c, .Jump, end_lbl)
			st_emit_label(c, else_lbl)
			fs.tco.in_tail_pos = at_tail
			emit_st_void_expr(c, fs, e.ElseBranch)
			fs.tco.in_tail_pos = false
			st_emit_label(c, end_lbl)
		}
		return
	case ast.StWhile:
		start_lbl := st_new_label(c)
		end_lbl := st_new_label(c)
		st_emit_label(c, start_lbl)
		emit_st_expr(c, fs, e.Cond)
		st_emit_jump(c, .JumpIfNot, end_lbl)
		append(&fs.loop_break_labels, end_lbl)
		append(&fs.loop_continue_labels, start_lbl)
		append(&fs.loop_defer_depths, len(fs.defer_scopes))
		emit_st_void_expr(c, fs, e.Body)
		_ = builtin.pop(&fs.loop_defer_depths)
		_ = builtin.pop(&fs.loop_break_labels)
		_ = builtin.pop(&fs.loop_continue_labels)
		st_emit_jump(c, .Jump, start_lbl)
		st_emit_label(c, end_lbl)
		return
	case ast.StFor:
		if !e.IsYield {
			if try_emit_monadic_for(c, fs, e, true) {
				return
			}
			for_break_lbl := st_new_label(c)
			emit_for_clauses(c, fs, e.Clauses, 0, false, -1, e.Body, "", for_break_lbl)
			st_emit_label(c, for_break_lbl)
			return
		}
	case ast.StMatch:
		emit_match(c, fs, e, true, at_tail)
		return
	case ast.StReturn:
		has_defers := has_active_defers(fs, 0)
		if e.Value != nil {
			if fs.return_type != nil {
				check_type_assignable(c, fs, fs.return_type, e.Value, "return statement")
			}
			fs.tco.in_tail_pos = !has_defers
			emit_st_expr(c, fs, e.Value)
			fs.tco.in_tail_pos = false
		} else {
			st_emit(c, .Push, types.data(nil, nil))
		}
		if has_defers {
			ret_slot := alloc_slot(fs)
			st_emit(c, .StoreLocal, types.data(i64(ret_slot), nil))
			emit_unwind_defers(c, fs, 0)
			st_emit(c, .LoadLocal, types.data(i64(ret_slot), nil))
		}
		st_emit(c, .Return, nil)
		return
	case ast.StBreak:
		if len(fs.loop_break_labels) == 0 {
			compile_error(fs.filepath, "Compile error: 'break' outside of a loop")
			return
		}
		if len(fs.loop_defer_depths) > 0 {
			emit_unwind_defers(c, fs, fs.loop_defer_depths[len(fs.loop_defer_depths) - 1])
		}
		st_emit_jump(c, .Jump, fs.loop_break_labels[len(fs.loop_break_labels) - 1])
		return
	case ast.StContinue:
		if len(fs.loop_continue_labels) == 0 {
			compile_error(fs.filepath, "Compile error: 'continue' outside of a loop")
			return
		}
		if len(fs.loop_defer_depths) > 0 {
			emit_unwind_defers(c, fs, fs.loop_defer_depths[len(fs.loop_defer_depths) - 1])
		}
		st_emit_jump(c, .Jump, fs.loop_continue_labels[len(fs.loop_continue_labels) - 1])
		return
	case ast.StCall:
		if id, is_id := e.Callee^.(ast.StIdent); is_id && !is_shadowed(c, fs, id.Name) {
			if id.Name == "println" && len(e.Args) == 0 {
				st_emit(c, .Push, types.data("", c.arena))
				st_emit(c, .PrintLn, nil)
				return
			}
			if id.Name == "println" && len(e.Args) == 1 {
				emit_st_expr(c, fs, e.Args[0])
				st_emit(c, .PrintLn, nil)
				return
			}
			if id.Name == "print" && len(e.Args) == 1 {
				emit_st_expr(c, fs, e.Args[0])
				st_emit(c, .PrintRaw, nil)
				return
			}
			if id.Name == "assert" && (len(e.Args) == 1 || len(e.Args) == 2) {
				if len(e.Args) == 1 {
					emit_st_expr(c, fs, e.Args[0])
					st_emit(c, .Assert, nil)
					return
				}
				if sl, is_sl := e.Args[1]^.(ast.StStringLit); is_sl {
					emit_st_expr(c, fs, e.Args[0])
					st_emit(c, .Assert, types.data(sl.Value, c.arena))
					return
				}
				ok_lbl := st_new_label(c)
				emit_st_expr(c, fs, e.Args[0])
				st_emit_jump(c, .JumpIf, ok_lbl)
				emit_st_expr(c, fs, e.Args[1])
				st_emit(c, .Push, types.data(false, nil))
				st_emit(c, .Assert, types.data(i64(1), nil))
				st_emit_label(c, ok_lbl)
				return
			}
		}
	}

	fs.tco.in_tail_pos = at_tail
	emit_st_expr(c, fs, expr)
	st_emit(c, .Pop, nil)
}

emit_top_func_eta :: proc(c: ^StCompiler, fs: ^FuncScope, qfunc: string, md: ast.StMethodDecl) {
	if !md.HasParens && len(md.Params) == 0 {
		st_emit_jump(c, .Call, fmt.aprintf("top$%s", qfunc, allocator = c.arena))
		return
	}
	lbl := st_new_lambda_label(c)
	pnames := make([]string, len(md.Params), c.arena)
	for p, pi in md.Params {
		pnames[pi] = p.Name
	}
	append(&c.pending_lambdas, DeferredLambda{
		label        = lbl,
		params       = pnames,
		body         = make_direct_top_call_thunk(qfunc, pnames, c.arena),
		pkg_id       = fs.pkg_id,
		filepath     = fs.filepath,
		file_imports = fs.file_imports,
	})
	st_emit(c, .Push, types.data(i64(0), nil))
	st_emit_jump(c, .MakeClosure, lbl)
}

make_direct_top_call_thunk :: proc(qfunc: string, pnames: []string, arena: mem.Allocator) -> ^ast.StExpr {
	args := make([]^ast.StExpr, len(pnames), arena)
	for p, idx in pnames {
		args[idx] = ast.box_st_expr(ast.StIdent{Name = p}, arena)
	}
	callee_name := fmt.aprintf("__qcall$%s", qfunc, allocator = arena)
	return ast.box_st_expr(ast.StCall{
		Callee = ast.box_st_expr(ast.StIdent{Name = callee_name}, arena),
		Args   = args,
	}, arena)
}

emit_ident_read :: proc(c: ^StCompiler, fs: ^FuncScope, name: string) {
	if name == "this" && fs.has_this {
		emit_load_this(c, fs)
		return
	}
	if b, ok := lookup_local(fs, name); ok {
		st_emit(c, .LoadLocal, types.data(i64(b.slot), nil))
		if b.boxed {
			st_emit(c, .GetCell, nil)
		}
		return
	}
	if cidx, is_ct := lookup_comptime_local(fs, name); is_ct {
		st_emit(c, .PushConst, types.data(i64(cidx), nil))
		return
	}
	if uv_idx, ok := fs.upvalues[name]; ok {
		st_emit(c, .LoadUpvalue, types.data(i64(uv_idx), nil))
		if fs.boxed_upvalues[name] {
			st_emit(c, .GetCell, nil)
		}
		return
	}
	if fs.has_this {
		if owner_has_field(c, fs, name) {
			emit_load_this(c, fs)
			if !fs.in_ctor && fs.enclosing_class != "" {
				if fslot, ok_s := lookup_static_struct_field_slot(c, fs.enclosing_class, name); ok_s {
					st_emit(c, .GetMember, types.data(i64(fslot), nil))
					return
				}
			}
			st_emit(c, .GetMember, types.data(name, c.arena))
			return
		}
		if md, owner_type, ok := owner_find_method(c, fs, name); ok {
			if !md.HasParens && len(md.Params) == 0 {
				emit_load_this(c, fs)
				prop_lbl := fmt.aprintf("%s.$get$%s", owner_type, name, allocator = c.arena)
				st_emit_jump(c, .Call, prop_lbl)
				return
			}
			pnames := make([]string, len(md.Params), c.arena)
			call_args := make([]^ast.StExpr, len(md.Params), c.arena)
			for p, pi in md.Params {
				pnames[pi] = p.Name
				call_args[pi] = ast.box_st_expr(ast.StIdent{Name = p.Name}, c.arena)
			}
			body := ast.box_st_expr(ast.StCall{
				Callee = ast.box_st_expr(ast.StIdent{Name = name}, c.arena),
				Args   = call_args,
			}, c.arena)
			emit_lambda(c, fs, ast.StLambda{Params = pnames, Body = body})
			return
		}
	}
	if qenum, ec, ok := resolve_imported_enum_case(c, fs, name); ok && len(ec.Params) == 0 {
		vtag := fmt.aprintf("%s#%s", qenum, ec.Name, allocator = c.arena)
		st_emit(c, .Push, types.data(i64(0), nil))
		st_emit(c, .MakeVariant, types.data(vtag, c.arena))
		return
	}
	if qowner, orig_m, ok := resolve_imported_obj_member(c, fs, name); ok {
		fkey := fmt.aprintf("%s.%s", qowner, orig_m, allocator = c.arena)
		if cidx, is_ct := c.comptime_obj_fields[fkey]; is_ct {
			st_emit(c, .PushConst, types.data(i64(cidx), nil))
			return
		}
		obj_key := fmt.aprintf("object$%s", qowner, allocator = c.arena)
		st_emit(c, .Load, types.data(obj_key, c.arena))
		st_emit(c, .GetMember, types.data(orig_m, c.arena))
		return
	}
	if qobj, ok := resolve_pkg_object(c, fs, name); ok {
		obj_key := fmt.aprintf("object$%s", qobj, allocator = c.arena)
		st_emit(c, .Load, types.data(obj_key, c.arena))
		return
	}
	if qvar, _, ok := resolve_pkg_var(c, fs, name); ok {
		if cidx, is_ct := c.comptime_vars[qvar]; is_ct {
			st_emit(c, .PushConst, types.data(i64(cidx), nil))
			return
		}
		gname := fmt.aprintf("topvar$%s", qvar, allocator = c.arena)
		st_emit(c, .Load, types.data(gname, c.arena))
		return
	}
	if qfunc, md, ok := resolve_pkg_func(c, fs, name); ok {
		emit_top_func_eta(c, fs, qfunc, md)
		return
	}
	// Built-in `None` singleton option constructor and concrete I/O handles
	if name == "None" {
		st_emit(c, .Push, types.data(i64(0), nil))
		st_emit(c, .MakeVariant, types.data("Option#None", c.arena))
		return
	}
	if io_tag, is_io := resolve_stdlib_module_handle(fs, name); is_io {
		st_emit(c, .Push, types.data(i64(0), nil))
		st_emit(c, .MakeVariant, types.data(io_tag, c.arena))
		return
	}
	if io_owner, io_mem, is_iom := resolve_imported_stdlib_member(fs, name); is_iom {
		st_emit(c, .Push, types.data(i64(0), nil))
		st_emit(c, .MakeVariant, types.data(io_owner, c.arena))
		st_emit(c, .GetMember, types.data(io_mem, c.arena))
		return
	}
	if name == "$error" {
		st_emit(c, .Push, types.data(nil, nil))
		return
	}
	if name == "std" {
		compile_error_with_note(
			fs.filepath,
			"help: all standard library types, modules, and test assertions are built-in at the top level — use them directly without 'std.' qualification or imports (e.g. 'File(\"README.md\")', 'Fs.readString(\"README.md\")', 'Math.PI', 'assertEq(a, b)')",
			"Compile error: undefined identifier 'std' ('std' is a documentation/import namespace, not a runtime value)",
		)
		st_emit(c, .Push, types.data(nil, nil))
		return
	}
	eff_ident_name := name
	if fs.file_imports != nil {
		if sel, ok_s := fs.file_imports.selective_syms[name]; ok_s && sel.pkg_id == "$builtin$" {
			eff_ident_name = sel.orig_name
		}
	}
	if cinfo, has_cinfo := lookup_stdlib_type_creation(eff_ident_name); has_cinfo &&
	   cinfo.kind != .Direct_Ctor && cinfo.kind != .Module_Singleton {
		compile_error_with_note(
			fs.filepath,
			fmt.tprintf("help: '%s' is a type name, not a runtime value; create instances via %s", eff_ident_name, cinfo.how_to_create),
			"Compile error: undefined identifier '%s'",
			name,
		)
		st_emit(c, .Push, types.data(nil, nil))
		return
	}
	if mod_owner, imp_p, is_def_alias := lookup_stdlib_default_alias_module(name); is_def_alias {
		compile_error_with_note(
			fs.filepath,
			fmt.tprintf("help: use built-in '%s' directly, or add 'import %s' to bind '%s'", mod_owner, imp_p, name),
			"Compile error: undefined identifier '%s'",
			name,
		)
		st_emit(c, .Push, types.data(nil, nil))
		return
	}
	if sug, has_sug := suggest_identifier_in_scope(c, fs, name); has_sug {
		compile_error(fs.filepath, "Compile error: undefined identifier '%s'; did you mean '%s'?", name, sug)
	} else {
		compile_error(fs.filepath, "Compile error: undefined identifier '%s'", name)
	}
	st_emit(c, .Push, types.data(nil, nil))
}

emit_member_read :: proc(c: ^StCompiler, fs: ^FuncScope, m: ast.StMember) {
	if m.Member == "" {
		if id, is_id := m.Object^.(ast.StIdent); is_id {
			if _, is_pkg := resolve_import_alias(c, fs, id.Name); is_pkg {
				st_emit(c, .Push, types.data(nil, nil))
				return
			}
			if !is_shadowed(c, fs, id.Name) {
				if _, _, is_enum := resolve_pkg_enum(c, fs, id.Name); is_enum {
					st_emit(c, .Push, types.data(nil, nil))
					return
				}
				if _, is_obj := resolve_pkg_object(c, fs, id.Name); is_obj {
					st_emit(c, .Push, types.data(nil, nil))
					return
				}
			}
		}
		emit_st_expr(c, fs, m.Object)
		return
	}
	// 1. `pkg.Member` (imported package value/object/function)
	if id, is_id := m.Object^.(ast.StIdent); is_id {
		if target_pkg, is_pkg := resolve_import_alias(c, fs, id.Name); is_pkg {
			q := pkg_qual(target_pkg, m.Member, c.arena)
			check_pkg_visibility(c, fs, target_pkg, q, m.Member)
			if _, is_obj := c.objects[q]; is_obj {
				obj_key := fmt.aprintf("object$%s", q, allocator = c.arena)
				st_emit(c, .Load, types.data(obj_key, c.arena))
				return
			}
			if _, is_tv := c.top_vars[q]; is_tv {
				if cidx, is_ct := c.comptime_vars[q]; is_ct {
					st_emit(c, .PushConst, types.data(i64(cidx), nil))
					return
				}
				gname := fmt.aprintf("topvar$%s", q, allocator = c.arena)
				st_emit(c, .Load, types.data(gname, c.arena))
				return
			}
			if md, is_tf := c.top_funcs[q]; is_tf {
				emit_top_func_eta(c, fs, q, md)
				return
			}
			if sug, has_sug := suggest_member_in_package(c, fs.pkg_id, target_pkg, m.Member); has_sug {
				compile_error(fs.filepath, "Compile error: '%s' not found in package '%s'; did you mean '%s'?", m.Member, id.Name, sug)
			} else {
				compile_error(fs.filepath, "Compile error: '%s' not found in package '%s'", m.Member, id.Name)
			}
			st_emit(c, .Push, types.data(nil, nil))
			return
		}
		// Unqualified `Enum.Case` or pure `Object.valField` or stdlib module member
		if !is_shadowed(c, fs, id.Name) {
			if qenum, emap, is_enum := resolve_pkg_enum(c, fs, id.Name); is_enum {
				if ec, has_case := emap[m.Member]; has_case {
					if len(ec.Params) == 0 {
						vtag := fmt.aprintf("%s#%s", qenum, m.Member, allocator = c.arena)
						st_emit(c, .Push, types.data(i64(0), nil))
						st_emit(c, .MakeVariant, types.data(vtag, c.arena))
						return
					}
					compile_error(fs.filepath, "Compile error: enum case '%s.%s' requires %d argument(s)", id.Name, m.Member, len(ec.Params))
					st_emit(c, .Push, types.data(nil, nil))
					return
				}
				if _, has_comp_obj := resolve_pkg_object(c, fs, id.Name); !has_comp_obj {
					report_unknown_enum_case(c, fs, qenum, id.Name, m.Member)
					st_emit(c, .Push, types.data(nil, nil))
					return
				}
			}
			if qobj, is_obj := resolve_pkg_object(c, fs, id.Name); is_obj {
				check_member_visibility(c, fs, qobj, m.Member)
				fkey := fmt.aprintf("%s.%s", qobj, m.Member, allocator = c.arena)
				if cidx, is_ct := c.comptime_obj_fields[fkey]; is_ct {
					st_emit(c, .PushConst, types.data(i64(cidx), nil))
					return
				}
			} else if _, is_cls := resolve_pkg_class(c, fs, id.Name); !is_cls {
				if id.Name == "Option" {
					if m.Member == "None" {
						st_emit(c, .Push, types.data(i64(0), nil))
						st_emit(c, .MakeVariant, types.data("Option#None", c.arena))
						return
					}
					compile_error(fs.filepath, "Compile error: unknown member '%s' on 'Option' (expected 'Some(...)' or 'None')", m.Member)
					st_emit(c, .Push, types.data(nil, nil))
					return
				}
				if id.Name == "Result" {
					compile_error(fs.filepath, "Compile error: unknown member '%s' on 'Result' (expected 'Ok(...)' or 'Err(...)')", m.Member)
					st_emit(c, .Push, types.data(nil, nil))
					return
				}
				if owner_btag, is_obh := resolve_stdlib_module_handle(fs, id.Name); is_obh && !is_known_stdlib_member(owner_btag, m.Member) {
					report_unknown_stdlib_module_member(fs, id.Name, owner_btag, m.Member, false)
					st_emit(c, .Push, types.data(nil, nil))
					return
				}
			}
		}
	}

	// 2. `pkg.Enum.Case` (0-arg variant in imported package) or `pkg.Obj.constField`
	if inner_mem, is_mem := m.Object^.(ast.StMember); is_mem {
		if pkg_id_node, is_id := inner_mem.Object^.(ast.StIdent); is_id {
			if target_pkg, is_pkg := resolve_import_alias(c, fs, pkg_id_node.Name); is_pkg {
				qsub := pkg_qual(target_pkg, inner_mem.Member, c.arena)
				if emap, is_enum := c.enums[qsub]; is_enum {
					check_pkg_visibility(c, fs, target_pkg, qsub, inner_mem.Member)
					if ec, has_case := emap[m.Member]; has_case {
						if len(ec.Params) == 0 {
							vtag := fmt.aprintf("%s#%s", qsub, m.Member, allocator = c.arena)
							st_emit(c, .Push, types.data(i64(0), nil))
							st_emit(c, .MakeVariant, types.data(vtag, c.arena))
							return
						}
						compile_error(fs.filepath, "Compile error: enum case '%s.%s.%s' requires %d argument(s)", pkg_id_node.Name, inner_mem.Member, m.Member, len(ec.Params))
						st_emit(c, .Push, types.data(nil, nil))
						return
					}
					if _, has_comp_obj := c.objects[qsub]; !has_comp_obj {
						disp := fmt.aprintf("%s.%s", pkg_id_node.Name, inner_mem.Member, allocator = c.arena)
						report_unknown_enum_case(c, fs, qsub, disp, m.Member)
						st_emit(c, .Push, types.data(nil, nil))
						return
					}
				}
				if _, is_obj := c.objects[qsub]; is_obj {
					check_pkg_visibility(c, fs, target_pkg, qsub, inner_mem.Member)
					check_member_visibility(c, fs, qsub, m.Member)
					fkey := fmt.aprintf("%s.%s", qsub, m.Member, allocator = c.arena)
					if cidx, is_ct := c.comptime_obj_fields[fkey]; is_ct {
						st_emit(c, .PushConst, types.data(i64(cidx), nil))
						return
					}
				}
			}
		}
	}

	inferred_recv_t := infer_concrete_expr_type(c, fs, m.Object)
	static_qobj, is_static_obj := is_static_object_expr(c, fs, m.Object)
	rec_qtype := static_qobj
	if !is_static_obj {
		rec_qtype = infer_static_type_qkey(c, fs, nil, m.Object)
		if rec_qtype == "" {
			rec_qtype = infer_static_type_qkey(c, fs, inferred_recv_t, m.Object)
		}
	}
	if rec_qtype != "" {
		check_member_visibility(c, fs, rec_qtype, m.Member)
	}
	// Check parenless extension property (`extension (n: Int) def doubled: Int = n * 2`)
	if !is_stdlib_handle_expr(c, fs, m.Object) {
		has_own_member := false
		if is_static_obj {
			has_own_member = object_has_readable_member(c, static_qobj, m.Member)
		} else if rec_qtype != "" {
			has_own_member = qtype_has_readable_member(c, rec_qtype, m.Member)
		}
		if !has_own_member {
			if ext, ok_ext := find_extension_for_expr(c, fs, m.Object, m.Member); ok_ext && !ext.method.HasParens && len(ext.method.Params) == 0 {
				emit_extension_call(c, fs, ext, m.Object, nil, nil, nil)
				return
			}
		}
		if is_static_obj && !has_own_member {
			report_unknown_object_member(c, fs, static_qobj, m.Member, false)
			st_emit(c, .Push, types.data(nil, nil))
			return
		}
		if rec_qtype != "" && !has_own_member {
			report_unknown_qtype_member(c, fs, rec_qtype, m.Member, false)
			st_emit(c, .Push, types.data(nil, nil))
			return
		}
		if rec_qtype == "" && inferred_recv_t != nil {
			if !check_known_builtin_receiver_member(c, fs, inferred_recv_t, m.Member, false) {
				st_emit(c, .Push, types.data(nil, nil))
				return
			}
		}
	}
	emit_st_expr(c, fs, m.Object)
	is_self_ctor := fs.in_ctor && rec_qtype == fs.enclosing_class
	if is_self_ctor {
		if tid, is_tid := m.Object^.(ast.StIdent); !is_tid || tid.Name != "this" {
			is_self_ctor = false
		}
	}
	if rec_qtype != "" && !is_static_obj && !is_self_ctor {
		if fslot, ok_s := lookup_static_struct_field_slot(c, rec_qtype, m.Member); ok_s {
			st_emit(c, .GetMember, types.data(i64(fslot), nil))
			return
		}
	}
	st_emit(c, .GetMember, types.data(m.Member, c.arena))
}

try_emit_self_tail_call :: proc(
	c: ^StCompiler,
	fs: ^FuncScope,
	call: ast.StCall,
	at_tail: bool,
	has_new_recv: bool = false,
	new_recv_expr: ^ast.StExpr = nil,
	owner_class: string = "",
	owner_object: string = "",
	owner_enum: string = "",
) -> bool {
	has_defers := has_active_defers(fs, 0)
	if !at_tail || has_defers {
		fs.tco.nontail_call_count += 1
		if fs.tco.nontail_call_count == 1 {
			fs.tco.first_nontail_pos = current_src_pos
			fs.tco.nontail_has_defer = at_tail && has_defers
		}
		return false
	}

	fs.tco.tail_call_count += 1
	saved_tail := fs.tco.in_tail_pos
	fs.tco.in_tail_pos = false
	defer fs.tco.in_tail_pos = saved_tail

	recv_tmp_slot := fs.tco.this_slot
	if has_new_recv && new_recv_expr != nil {
		recv_tmp_slot = alloc_slot(fs)
		emit_st_expr(c, fs, new_recv_expr)
		st_emit(c, .StoreLocal, types.data(i64(recv_tmp_slot), nil))
	}

	emit_resolved_args(
		c, fs, call, fs.tco.params, fs.tco.def_site, fs.tco.display_name,
		owner_class, owner_object, owner_enum, recv_tmp_slot,
	)

	for i := len(fs.tco.param_slots) - 1; i >= 0; i -= 1 {
		if fs.tco.param_boxed[i] {
			st_emit(c, .MakeCell, nil)
		}
		st_emit(c, .StoreLocal, types.data(i64(fs.tco.param_slots[i]), nil))
	}
	if has_new_recv && new_recv_expr != nil && fs.tco.this_slot >= 0 {
		st_emit(c, .LoadLocal, types.data(i64(recv_tmp_slot), nil))
		st_emit(c, .StoreLocal, types.data(i64(fs.tco.this_slot), nil))
	}
	st_emit_jump(c, .Jump, fs.tco.loop_label)
	return true
}

verify_tailrec_after_body :: proc(c: ^StCompiler, fs: ^FuncScope) {
	if !fs.tco.is_tailrec_ann do return
	saved := current_src_pos
	defer current_src_pos = saved

	if fs.tco.nontail_call_count > 0 {
		if fs.tco.first_nontail_pos.line > 0 {
			current_src_pos = fs.tco.first_nontail_pos
		} else if fs.tco.name_byte_offset > 0 {
			current_src_pos = byte_offset_to_src_pos(fs.filepath, fs.tco.name_byte_offset)
		}
		note := "help: 'defer' executes after the recursive call returns, preventing tail-call optimization" if fs.tco.nontail_has_defer else "help: ensure the recursive call is the final operation returned on every recursive branch, or remove '@tailrec'"
		compile_error_with_note(
			fs.filepath,
			note,
			"Compile error: @tailrec method '%s' contains a recursive call not in tail position",
			fs.tco.display_name,
		)
		return
	}

	if fs.tco.tail_call_count == 0 {
		if fs.tco.name_byte_offset > 0 {
			current_src_pos = byte_offset_to_src_pos(fs.filepath, fs.tco.name_byte_offset)
		}
		compile_error_with_note(
			fs.filepath,
			"help: remove '@tailrec' if this method does not recurse",
			"Compile error: @tailrec method '%s' contains no recursive calls",
			fs.tco.display_name,
		)
	}
}

emit_call :: proc(c: ^StCompiler, fs: ^FuncScope, call: ast.StCall, at_tail: bool = false) {
	// 1. Direct identifier callee
	if id, is_id := call.Callee^.(ast.StIdent); is_id {
		name := id.Name
		// Internal synthesized thunk call `__qcall$<qfunc>`
		if len(name) > 8 && name[:8] == "__qcall$" {
			qfunc := name[8:]
			for arg in call.Args {
				emit_st_expr(c, fs, arg)
			}
			st_emit_jump(c, .Call, fmt.aprintf("top$%s", qfunc, allocator = c.arena))
			return
		}
		if !is_shadowed(c, fs, name) {
			if name == "println" && len(call.Args) == 0 {
				st_emit(c, .Push, types.data("", c.arena))
				st_emit(c, .PrintLn, nil)
				st_emit(c, .Push, types.data(nil, nil))
				return
			}
			if name == "println" && len(call.Args) == 1 {
				emit_st_expr(c, fs, call.Args[0])
				st_emit(c, .PrintLn, nil)
				st_emit(c, .Push, types.data(nil, nil))
				return
			}
			if name == "print" && len(call.Args) == 1 {
				emit_st_expr(c, fs, call.Args[0])
				st_emit(c, .PrintRaw, nil)
				st_emit(c, .Push, types.data(nil, nil))
				return
			}
			if name == "assert" && (len(call.Args) == 1 || len(call.Args) == 2) {
				if len(call.Args) == 1 {
					emit_st_expr(c, fs, call.Args[0])
					st_emit(c, .Assert, nil)
					st_emit(c, .Push, types.data(nil, nil))
					return
				}
				if sl, is_sl := call.Args[1]^.(ast.StStringLit); is_sl {
					emit_st_expr(c, fs, call.Args[0])
					st_emit(c, .Assert, types.data(sl.Value, c.arena))
					st_emit(c, .Push, types.data(nil, nil))
					return
				}
				ok_lbl := st_new_label(c)
				emit_st_expr(c, fs, call.Args[0])
				st_emit_jump(c, .JumpIf, ok_lbl)
				emit_st_expr(c, fs, call.Args[1])
				st_emit(c, .Push, types.data(false, nil))
				st_emit(c, .Assert, types.data(i64(1), nil))
				st_emit_label(c, ok_lbl)
				st_emit(c, .Push, types.data(nil, nil))
				return
			}
		}
		if name == "__str" && len(call.Args) == 1 {
			emit_st_expr(c, fs, call.Args[0])
			st_emit(c, .ToString, nil)
			return
		}
		if name == "this" && fs.in_ctor && fs.enclosing_class != "" {
			cls := c.classes[fs.enclosing_class]
			site := c.decl_sites[fs.enclosing_class]
			cparams, arity := pick_matching_ctor(c, fs, cls, site, call)
			emit_load_this(c, fs)
			emit_resolved_args(c, fs, call, cparams, site, cls.Name)
			init_lbl := fmt.aprintf("init$%s:%d", fs.enclosing_class, arity, allocator = c.arena)
			st_emit_jump(c, .Call, init_lbl)
			return
		}
		if _, ok := lookup_local(fs, name); ok {
			emit_ident_read(c, fs, name)
			if ldef, is_ldef := lookup_local_def(fs, name); is_ldef {
				local_site := DeclSiteInfo{pkg_id = fs.pkg_id, filepath = fs.filepath, file_imports = fs.file_imports}
				self_slot := -1
				if tb, has_tb := lookup_local(fs, "this"); has_tb {
					self_slot = tb.slot
				}
				emit_resolved_args(
					c, fs, call, ldef.Params, local_site, name,
					fs.enclosing_class, fs.enclosing_object, fs.enclosing_enum, self_slot,
				)
				st_emit(c, .CallValue, types.data(i64(len(ldef.Params)), nil))
				return
			}
			for arg in call.Args {
				emit_st_expr(c, fs, arg)
			}
			st_emit(c, .CallValue, types.data(i64(len(call.Args)), nil))
			return
		}
		if _, is_ct := lookup_comptime_local(fs, name); is_ct {
			emit_ident_read(c, fs, name)
			for arg in call.Args {
				emit_st_expr(c, fs, arg)
			}
			st_emit(c, .CallValue, types.data(i64(len(call.Args)), nil))
			return
		}
		if _, ok := fs.upvalues[name]; ok {
			if fs.tco.kind == .LocalDef && name == fs.tco.method_name {
				if try_emit_self_tail_call(c, fs, call, at_tail, false, nil, fs.enclosing_class, fs.enclosing_object, fs.enclosing_enum) {
					return
				}
				emit_ident_read(c, fs, name)
				emit_resolved_args(
					c, fs, call, fs.tco.params, fs.tco.def_site, name,
					fs.enclosing_class, fs.enclosing_object, fs.enclosing_enum, fs.tco.this_slot,
				)
				st_emit(c, .CallValue, types.data(i64(len(fs.tco.params)), nil))
				return
			}
			emit_ident_read(c, fs, name)
			for arg in call.Args {
				emit_st_expr(c, fs, arg)
			}
			st_emit(c, .CallValue, types.data(i64(len(call.Args)), nil))
			return
		}
		if fs.has_this {
			if md, owner_type, has_m := owner_find_method(c, fs, name); has_m {
				if fs.tco.kind == .Member && name == fs.tco.method_name && owner_type == fs.tco.target_qkey {
					if try_emit_self_tail_call(c, fs, call, at_tail, false, nil, fs.enclosing_class, fs.enclosing_object, fs.enclosing_enum) {
						return
					}
				}
				site := DeclSiteInfo{pkg_id = fs.pkg_id, filepath = fs.filepath, file_imports = fs.file_imports}
				self_slot := -1
				if tb, has_tb := lookup_local(fs, "this"); has_tb {
					self_slot = tb.slot
				}
				emit_load_this(c, fs)
				emit_resolved_args(
					c, fs, call, md.Params, site, name,
					fs.enclosing_class, fs.enclosing_object, fs.enclosing_enum, self_slot,
				)
				m_lbl := fmt.aprintf("%s.%s", owner_type, name, allocator = c.arena)
				st_emit_jump(c, .Call, m_lbl)
				return
			}
			if owner_has_field(c, fs, name) {
				emit_load_this(c, fs)
				st_emit(c, .GetMember, types.data(name, c.arena))
				for arg in call.Args {
					emit_st_expr(c, fs, arg)
				}
				st_emit(c, .CallValue, types.data(i64(len(call.Args)), nil))
				return
			}
		}
		// Imported enum case constructor (`import Term.*` -> `Add(a, b)`)
		if qenum, ec, is_ec := resolve_imported_enum_case(c, fs, name); is_ec {
			site := c.decl_sites[qenum]
			emit_resolved_args(c, fs, call, ec.Params, site, ec.Name, owner_enum = qenum)
			st_emit(c, .Push, types.data(i64(len(ec.Params)), nil))
			vtag := fmt.aprintf("%s#%s", qenum, ec.Name, allocator = c.arena)
			st_emit(c, .MakeVariant, types.data(vtag, c.arena))
			return
		}
		// Imported object method (`import MathUtils.*` -> `clamp(x)`)
		if qowner, orig_m, is_om := resolve_imported_obj_member(c, fs, name); is_om {
			if fs.tco.kind == .Member && fs.enclosing_object == qowner && orig_m == fs.tco.method_name {
				if try_emit_self_tail_call(c, fs, call, at_tail, false, nil, "", qowner, "") {
					return
				}
			}
			obj_key := fmt.aprintf("object$%s", qowner, allocator = c.arena)
			st_emit(c, .Load, types.data(obj_key, c.arena))
			if md, site, _, ok_m := find_method_and_owner_on_object(c, qowner, orig_m); ok_m {
				emit_resolved_args(c, fs, call, md.Params, site, orig_m, owner_object = qowner)
				spec := fmt.aprintf("%s:%d", orig_m, len(md.Params), allocator = c.arena)
				st_emit(c, .InvokeMethod, types.data(spec, c.arena))
				return
			}
			for arg in call.Args {
				emit_st_expr(c, fs, arg)
			}
			spec := fmt.aprintf("%s:%d", orig_m, len(call.Args), allocator = c.arena)
			st_emit(c, .InvokeMethod, types.data(spec, c.arena))
			return
		}
		// Companion `object.apply(...)` if defined and matching!
		if qobj, is_obj := resolve_pkg_object(c, fs, name); is_obj {
			if md, site, _, has_apply := find_method_and_owner_on_object(c, qobj, "apply"); has_apply && can_match_params(md.Params, call.Args, call.ArgNames, call.ArgSpreads) {
				if fs.tco.kind == .Member && fs.enclosing_object == qobj && fs.tco.method_name == "apply" {
					if try_emit_self_tail_call(c, fs, call, at_tail, false, nil, "", qobj, "") {
						return
					}
				}
				obj_key := fmt.aprintf("object$%s", qobj, allocator = c.arena)
				st_emit(c, .Load, types.data(obj_key, c.arena))
				emit_resolved_args(c, fs, call, md.Params, site, name, owner_object = qobj)
				spec := fmt.aprintf("apply:%d", len(md.Params), allocator = c.arena)
				st_emit(c, .InvokeMethod, types.data(spec, c.arena))
				return
			}
		}
		if qcls, is_cls := resolve_pkg_class(c, fs, name); is_cls {
			cls := c.classes[qcls]
			site := c.decl_sites[qcls]
			cparams, arity := pick_matching_ctor(c, fs, cls, site, call)
			emit_resolved_args(c, fs, call, cparams, site, name)
			ctor_lbl := fmt.aprintf("ctor$%s:%d", qcls, arity, allocator = c.arena)
			st_emit_jump(c, .Call, ctor_lbl)
			return
		}
		if qfunc, md, is_tf := resolve_pkg_func(c, fs, name); is_tf {
			if fs.tco.kind == .TopFunc && qfunc == fs.tco.target_qkey {
				if try_emit_self_tail_call(c, fs, call, at_tail) {
					return
				}
			}
			site := c.decl_sites[qfunc]
			emit_resolved_args(c, fs, call, md.Params, site, name)
			tf_lbl := fmt.aprintf("top$%s", qfunc, allocator = c.arena)
			st_emit_jump(c, .Call, tf_lbl)
			return
		}
		if qvar, _, is_tv := resolve_pkg_var(c, fs, name); is_tv {
			if cidx, is_ct := c.comptime_vars[qvar]; is_ct {
				st_emit(c, .PushConst, types.data(i64(cidx), nil))
			} else {
				gname := fmt.aprintf("topvar$%s", qvar, allocator = c.arena)
				st_emit(c, .Load, types.data(gname, c.arena))
			}
			for arg in call.Args {
				emit_st_expr(c, fs, arg)
			}
			st_emit(c, .CallValue, types.data(i64(len(call.Args)), nil))
			return
		}
		// Built-in variadic collection & Option factories: `List(...)`, `Array(...)`, `Some(...)`
		if name == "List" {
			emit_packed_varargs_list(c, fs, call.Args, call.ArgSpreads)
			return
		}
		if name == "Array" {
			if call_has_any_spread(call) {
				emit_packed_varargs_list(c, fs, call.Args, call.ArgSpreads)
				st_emit(c, .InvokeMethod, types.data("toArray:0", c.arena))
				return
			}
			for arg in call.Args {
				emit_st_expr(c, fs, arg)
			}
			st_emit(c, .Push, types.data(i64(len(call.Args)), nil))
			st_emit(c, .MakeArray, nil)
			return
		}
		if name == "Some" && len(call.Args) == 1 {
			emit_st_expr(c, fs, call.Args[0])
			st_emit(c, .Push, types.data(i64(1), nil))
			st_emit(c, .MakeVariant, types.data("Option#Some", c.arena))
			return
		}
		if name == "Ok" && len(call.Args) == 1 {
			emit_st_expr(c, fs, call.Args[0])
			st_emit(c, .Push, types.data(i64(1), nil))
			st_emit(c, .MakeVariant, types.data("Result#Ok", c.arena))
			return
		}
		if name == "Err" && len(call.Args) == 1 {
			emit_st_expr(c, fs, call.Args[0])
			st_emit(c, .Push, types.data(i64(1), nil))
			st_emit(c, .MakeVariant, types.data("Result#Err", c.arena))
			return
		}
		if btag, is_bh := resolve_stdlib_module_handle(fs, name); is_bh &&
		   (btag == "List#Module" || btag == "Array#Module" ||
		    btag == "Bytes#Module" || btag == "Map#Module" || btag == "MutableMap#Module" ||
		    btag == "Set#Module" || btag == "MutableSet#Module" || btag == "ArrayBuffer#Module" ||
		    btag == "Deque#Module" || btag == "PriorityQueue#Module" || btag == "Iterator#Module" ||
		    btag == "Ordering#Module" || btag == "StringBuilder#Module" || btag == "Regex#Module" ||
		    btag == "DateTime#Module" || btag == "Duration#Module" || btag == "ULong#Module" ||
		    btag == "Json#Module" || btag == "File#Module" || btag == "CliSpec#Module" ||
		    btag == "CPtr#Module" || btag == "HttpResponse#Module" || btag == "TarEntry#Module" || btag == "ZipEntry#Module" ||
		    btag == "Task#Module" || btag == "Future#Module" ||
		    btag == "Channel#Module" || btag == "Mutex#Module" || btag == "AtomicInt#Module") {
			if btag == "List#Module" {
				emit_packed_varargs_list(c, fs, call.Args, call.ArgSpreads)
				return
			}
			if btag == "Array#Module" {
				if call_has_any_spread(call) {
					emit_packed_varargs_list(c, fs, call.Args, call.ArgSpreads)
					st_emit(c, .InvokeMethod, types.data("toArray:0", c.arena))
					return
				}
				for arg in call.Args {
					emit_st_expr(c, fs, arg)
				}
				st_emit(c, .Push, types.data(i64(len(call.Args)), nil))
				st_emit(c, .MakeArray, nil)
				return
			}
			if call_has_any_spread(call) &&
			   (btag == "Bytes#Module" || btag == "Map#Module" || btag == "MutableMap#Module" ||
			    btag == "Set#Module" || btag == "MutableSet#Module" || btag == "ArrayBuffer#Module" ||
			    btag == "Deque#Module" || btag == "PriorityQueue#Module" || btag == "Iterator#Module") {
				st_emit(c, .Push, types.data(i64(0), nil))
				st_emit(c, .MakeVariant, types.data(btag, c.arena))
				emit_packed_varargs_list(c, fs, call.Args, call.ArgSpreads)
				from_m := "from:1" if btag == "Iterator#Module" else "fromList:1"
				st_emit(c, .InvokeMethod, types.data(from_m, c.arena))
				return
			}
			switch btag {
			case "File#Module":
				if len(call.Args) < 1 || len(call.Args) > 2 {
					compile_error_with_note(
						fs.filepath,
						"help: pass a file path and optional mode, e.g. File(\"README.md\") or File(\"out.txt\", \"w\")",
						"Compile error: '%s' expects 1 or 2 arguments (path: String, mode: String = \"r\"), got %d",
						name, len(call.Args),
					)
				}
			case "CliSpec#Module":
				if len(call.Args) < 1 || len(call.Args) > 2 {
					compile_error_with_note(
						fs.filepath,
						"help: pass a command name and optional description, e.g. CliSpec(\"myapp\", \"My CLI tool\")",
						"Compile error: '%s' expects 1 or 2 arguments (name: String, description: String = \"\"), got %d",
						name, len(call.Args),
					)
				}
			case "CPtr#Module":
				if len(call.Args) > 1 {
					compile_error_with_note(
						fs.filepath,
						"help: use CPtr() for a null pointer or CPtr(address) to wrap a 64-bit integer address",
						"Compile error: '%s' expects 0 or 1 argument (address: Int = 0), got %d",
						name, len(call.Args),
					)
				}
			case "Ordering#Module":
				if len(call.Args) > 1 {
					compile_error_with_note(
						fs.filepath,
						"help: use Ordering() for natural ascending order, Ordering((a, b) => a < b) for a comparator, or Ordering.by(keyFn)",
						"Compile error: '%s' expects 0 or 1 argument, got %d",
						name, len(call.Args),
					)
				}
			case "Duration#Module":
				if len(call.Args) > 1 {
					compile_error_with_note(
						fs.filepath,
						"help: use Duration() for 0ns, Duration(nanos), or Duration.ofMillis(ms) / Duration.ofSeconds(s) / Duration.parse(\"500ms\")",
						"Compile error: '%s' expects 0 or 1 argument (nanos: Int = 0), got %d",
						name, len(call.Args),
					)
				}
			case "DateTime#Module":
				if len(call.Args) < 3 || len(call.Args) > 8 {
					compile_error_with_note(
						fs.filepath,
						"help: pass DateTime(year, month, day, [hour, minute, second, millis, offsetMinutes]), or use DateTime.parseIso8601(str) / DateTime.fromUnixMillis(ms)",
						"Compile error: '%s' expects 3 to 8 arguments, got %d",
						name, len(call.Args),
					)
				}
			case "HttpResponse#Module":
				if len(call.Args) > 4 {
					compile_error(fs.filepath, "Compile error: '%s' expects 0 to 4 arguments, got %d", name, len(call.Args))
				}
			case "TarEntry#Module":
				if len(call.Args) < 1 || len(call.Args) > 5 {
					compile_error(fs.filepath, "Compile error: '%s' expects 1 to 5 arguments, got %d", name, len(call.Args))
				}
			case "ZipEntry#Module":
				if len(call.Args) < 1 || len(call.Args) > 4 {
					compile_error(fs.filepath, "Compile error: '%s' expects 1 to 4 arguments, got %d", name, len(call.Args))
				}
			}
			st_emit(c, .Push, types.data(i64(0), nil))
			st_emit(c, .MakeVariant, types.data(btag, c.arena))
			for arg in call.Args {
				emit_st_expr(c, fs, arg)
			}
			mname := "of"
			if btag == "Json#Module" {
				mname = "from"
			} else if btag == "File#Module" {
				mname = "open"
			} else if btag == "CliSpec#Module" {
				mname = "spec"
			} else if btag == "CPtr#Module" || btag == "Ordering#Module" ||
			          btag == "HttpResponse#Module" || btag == "TarEntry#Module" || btag == "ZipEntry#Module" ||
			          btag == "Task#Module" || btag == "Future#Module" || btag == "Channel#Module" ||
			          btag == "Mutex#Module" || btag == "AtomicInt#Module" {
				mname = "apply"
			}
			spec := fmt.aprintf("%s:%d", mname, len(call.Args), allocator = c.arena)
			st_emit(c, .InvokeMethod, types.data(spec, c.arena))
			return
		}
		// Imported built-in I/O member call (`import StdIn.*` -> `readInt()`)
		if io_owner, io_mem, is_iom := resolve_imported_stdlib_member(fs, name); is_iom {
			st_emit(c, .Push, types.data(i64(0), nil))
			st_emit(c, .MakeVariant, types.data(io_owner, c.arena))
			for arg in call.Args {
				emit_st_expr(c, fs, arg)
			}
			spec := fmt.aprintf("%s:%d", io_mem, len(call.Args), allocator = c.arena)
			st_emit(c, .InvokeMethod, types.data(spec, c.arena))
			return
		}
		// Top-level built-in test assertion helpers (`assertEq`, `assertNe`, `assertApprox`, `assertTrue`, `assertFalse`, `assertSome`, `assertNone`, `assertOk`, `assertErr`, `fail`)
		if is_known_stdlib_member("Assert#Module", name) &&
		   (name == "assertEq" || name == "assertNe" || name == "assertApprox" ||
		    name == "assertTrue" || name == "assertFalse" ||
		    name == "assertSome" || name == "assertNone" ||
		    name == "assertOk" || name == "assertErr" || name == "fail") {
			st_emit(c, .Push, types.data(i64(0), nil))
			st_emit(c, .MakeVariant, types.data("Assert#Module", c.arena))
			for arg in call.Args {
				emit_st_expr(c, fs, arg)
			}
			spec := fmt.aprintf("%s:%d", name, len(call.Args), allocator = c.arena)
			st_emit(c, .InvokeMethod, types.data(spec, c.arena))
			return
		}
		// Top-level built-in I/O convenience functions (`printf`, `eprintln`, `eprint`, `eprintf`, `readLine`)
		if name == "printf" && len(call.Args) >= 1 {
			st_emit(c, .Push, types.data(i64(0), nil))
			st_emit(c, .MakeVariant, types.data("IO#StdOut", c.arena))
			for arg in call.Args {
				emit_st_expr(c, fs, arg)
			}
			spec := fmt.aprintf("printf:%d", len(call.Args), allocator = c.arena)
			st_emit(c, .InvokeMethod, types.data(spec, c.arena))
			return
		}
		if name == "eprintln" && (len(call.Args) == 0 || len(call.Args) == 1) {
			st_emit(c, .Push, types.data(i64(0), nil))
			st_emit(c, .MakeVariant, types.data("IO#StdErr", c.arena))
			for arg in call.Args {
				emit_st_expr(c, fs, arg)
			}
			spec := fmt.aprintf("println:%d", len(call.Args), allocator = c.arena)
			st_emit(c, .InvokeMethod, types.data(spec, c.arena))
			return
		}
		if name == "eprint" && len(call.Args) == 1 {
			st_emit(c, .Push, types.data(i64(0), nil))
			st_emit(c, .MakeVariant, types.data("IO#StdErr", c.arena))
			emit_st_expr(c, fs, call.Args[0])
			st_emit(c, .InvokeMethod, types.data("print:1", c.arena))
			return
		}
		if name == "eprintf" && len(call.Args) >= 1 {
			st_emit(c, .Push, types.data(i64(0), nil))
			st_emit(c, .MakeVariant, types.data("IO#StdErr", c.arena))
			for arg in call.Args {
				emit_st_expr(c, fs, arg)
			}
			spec := fmt.aprintf("printf:%d", len(call.Args), allocator = c.arena)
			st_emit(c, .InvokeMethod, types.data(spec, c.arena))
			return
		}
		if name == "readLine" && (len(call.Args) == 0 || len(call.Args) == 1) {
			st_emit(c, .Push, types.data(i64(0), nil))
			st_emit(c, .MakeVariant, types.data("IO#StdIn", c.arena))
			for arg in call.Args {
				emit_st_expr(c, fs, arg)
			}
			spec := fmt.aprintf("readLineOpt:%d", len(call.Args), allocator = c.arena)
			st_emit(c, .InvokeMethod, types.data(spec, c.arena))
			return
		}
		if name == "$error" {
			for arg in call.Args {
				emit_st_expr(c, fs, arg)
				st_emit(c, .Pop, nil)
			}
			st_emit(c, .Push, types.data(nil, nil))
			return
		}
		eff_call_name := name
		if fs.file_imports != nil {
			if sel, ok_s := fs.file_imports.selective_syms[name]; ok_s && sel.pkg_id == "$builtin$" {
				eff_call_name = sel.orig_name
			}
		}
		if cinfo, has_cinfo := lookup_stdlib_type_creation(eff_call_name); has_cinfo {
			#partial switch cinfo.kind {
			case .Factory_Method:
				compile_error_with_note(
					fs.filepath,
					fmt.tprintf("help: create a '%s' via %s", eff_call_name, cinfo.how_to_create),
					"Compile error: '%s' cannot be constructed directly with '%s(...)'",
					name, name,
				)
			case .Enum_Variants:
				compile_error_with_note(
					fs.filepath,
					fmt.tprintf("help: construct '%s' using its variants: %s", eff_call_name, cinfo.how_to_create),
					"Compile error: '%s' is an enum type and cannot be called directly as '%s(...)'",
					name, name,
				)
			case .Module_Singleton:
				compile_error_with_note(
					fs.filepath,
					fmt.tprintf("help: call a method on '%s', e.g. %s", name, cinfo.how_to_create),
					"Compile error: '%s' is a standard library module object, not a constructor",
					name,
				)
			case .Literal_Or_Primitive:
				compile_error_with_note(
					fs.filepath,
					fmt.tprintf("help: create '%s' values via %s", eff_call_name, cinfo.how_to_create),
					"Compile error: '%s' is a built-in scalar type, not a constructor function",
					name,
				)
			}
			for arg in call.Args {
				emit_st_expr(c, fs, arg)
				st_emit(c, .Pop, nil)
			}
			st_emit(c, .Push, types.data(nil, nil))
			return
		}
		if sug, has_sug := suggest_identifier_in_scope(c, fs, name); has_sug {
			compile_error(fs.filepath, "Compile error: unknown function or constructor '%s'; did you mean '%s'?", name, sug)
		} else {
			compile_error(fs.filepath, "Compile error: unknown function or constructor '%s'", name)
		}
		for arg in call.Args {
			emit_st_expr(c, fs, arg)
			st_emit(c, .Pop, nil)
		}
		st_emit(c, .Push, types.data(nil, nil))
		return
	}

	// 2. Member call `obj.method(args...)` / `pkg.Symbol(args...)` / `pkg.Enum.Case(args...)`
	if mem_callee, is_mem := call.Callee^.(ast.StMember); is_mem {
		if id, is_id := mem_callee.Object^.(ast.StIdent); is_id {
			// 2a. `pkg.Class(...)`, `pkg.func(...)`, `pkg.Obj(...)` (apply), `pkg.closureVar(...)`
			if target_pkg, is_pkg := resolve_import_alias(c, fs, id.Name); is_pkg {
				q := pkg_qual(target_pkg, mem_callee.Member, c.arena)
				check_pkg_visibility(c, fs, target_pkg, q, mem_callee.Member)
				if _, is_obj := c.objects[q]; is_obj {
					if md, site, _, has_apply := find_method_and_owner_on_object(c, q, "apply"); has_apply && can_match_params(md.Params, call.Args, call.ArgNames, call.ArgSpreads) {
						if fs.tco.kind == .Member && fs.enclosing_object == q && fs.tco.method_name == "apply" {
							if try_emit_self_tail_call(c, fs, call, at_tail, false, nil, "", q, "") {
								return
							}
						}
						obj_key := fmt.aprintf("object$%s", q, allocator = c.arena)
						st_emit(c, .Load, types.data(obj_key, c.arena))
						emit_resolved_args(c, fs, call, md.Params, site, mem_callee.Member, owner_object = q)
						spec := fmt.aprintf("apply:%d", len(md.Params), allocator = c.arena)
						st_emit(c, .InvokeMethod, types.data(spec, c.arena))
						return
					}
				}
				if cls, is_cls := c.classes[q]; is_cls {
					site := c.decl_sites[q]
					cparams, arity := pick_matching_ctor(c, fs, cls, site, call)
					emit_resolved_args(c, fs, call, cparams, site, mem_callee.Member, owner_class = q)
					ctor_lbl := fmt.aprintf("ctor$%s:%d", q, arity, allocator = c.arena)
					st_emit_jump(c, .Call, ctor_lbl)
					return
				}
				if md, is_tf := c.top_funcs[q]; is_tf {
					if fs.tco.kind == .TopFunc && q == fs.tco.target_qkey {
						if try_emit_self_tail_call(c, fs, call, at_tail) {
							return
						}
					}
					site := c.decl_sites[q]
					emit_resolved_args(c, fs, call, md.Params, site, mem_callee.Member)
					tf_lbl := fmt.aprintf("top$%s", q, allocator = c.arena)
					st_emit_jump(c, .Call, tf_lbl)
					return
				}
				if _, is_tv := c.top_vars[q]; is_tv {
					if cidx, is_ct := c.comptime_vars[q]; is_ct {
						st_emit(c, .PushConst, types.data(i64(cidx), nil))
					} else {
						gname := fmt.aprintf("topvar$%s", q, allocator = c.arena)
						st_emit(c, .Load, types.data(gname, c.arena))
					}
					for arg in call.Args {
						emit_st_expr(c, fs, arg)
					}
					st_emit(c, .CallValue, types.data(i64(len(call.Args)), nil))
					return
				}
				if sug, has_sug := suggest_member_in_package(c, fs.pkg_id, target_pkg, mem_callee.Member); has_sug {
					compile_error(fs.filepath, "Compile error: unknown function or class '%s' in package '%s'; did you mean '%s'?", mem_callee.Member, id.Name, sug)
				} else {
					compile_error(fs.filepath, "Compile error: unknown function or class '%s' in package '%s'", mem_callee.Member, id.Name)
				}
				for arg in call.Args {
					emit_st_expr(c, fs, arg)
					st_emit(c, .Pop, nil)
				}
				st_emit(c, .Push, types.data(nil, nil))
				return
			}
			// 2b. `Math.sqrt(x)`, `Option.Some(x)`, unqualified `Enum.Case(args...)`, and `Obj.method(...)`
			if !is_shadowed(c, fs, id.Name) {
				if id.Name == "Math" && mem_callee.Member == "sqrt" && len(call.Args) == 1 {
					emit_st_expr(c, fs, call.Args[0])
					st_emit(c, .Sqrt, nil)
					return
				}
				if qenum, emap, is_enum := resolve_pkg_enum(c, fs, id.Name); is_enum {
					if ec, has_case := emap[mem_callee.Member]; has_case {
						site := c.decl_sites[qenum]
						emit_resolved_args(c, fs, call, ec.Params, site, ec.Name, owner_enum = qenum)
						st_emit(c, .Push, types.data(i64(len(ec.Params)), nil))
						vtag := fmt.aprintf("%s#%s", qenum, mem_callee.Member, allocator = c.arena)
						st_emit(c, .MakeVariant, types.data(vtag, c.arena))
						return
					}
					if _, has_comp_obj := resolve_pkg_object(c, fs, id.Name); !has_comp_obj {
						report_unknown_enum_case(c, fs, qenum, id.Name, mem_callee.Member)
						for arg in call.Args {
							emit_st_expr(c, fs, arg)
							st_emit(c, .Pop, nil)
						}
						st_emit(c, .Push, types.data(nil, nil))
						return
					}
				}
				if id.Name == "Option" {
					if mem_callee.Member == "Some" && len(call.Args) == 1 {
						emit_st_expr(c, fs, call.Args[0])
						st_emit(c, .Push, types.data(i64(1), nil))
						st_emit(c, .MakeVariant, types.data("Option#Some", c.arena))
						return
					}
					if _, has_comp_obj := resolve_pkg_object(c, fs, "Option"); !has_comp_obj {
						compile_error(fs.filepath, "Compile error: unknown method '%s' on 'Option' (expected 'Option.Some(value)' or 'Option.None')", mem_callee.Member)
						for arg in call.Args {
							emit_st_expr(c, fs, arg)
							st_emit(c, .Pop, nil)
						}
						st_emit(c, .Push, types.data(nil, nil))
						return
					}
				}
				if id.Name == "Result" {
					if (mem_callee.Member == "Ok" || mem_callee.Member == "Err") && len(call.Args) == 1 {
						emit_st_expr(c, fs, call.Args[0])
						st_emit(c, .Push, types.data(i64(1), nil))
						vtag := fmt.aprintf("Result#%s", mem_callee.Member, allocator = c.arena)
						st_emit(c, .MakeVariant, types.data(vtag, c.arena))
						return
					}
					if _, has_comp_obj := resolve_pkg_object(c, fs, "Result"); !has_comp_obj {
						compile_error(fs.filepath, "Compile error: unknown method '%s' on 'Result' (expected 'Result.Ok(value)' or 'Result.Err(err)')", mem_callee.Member)
						for arg in call.Args {
							emit_st_expr(c, fs, arg)
							st_emit(c, .Pop, nil)
						}
						st_emit(c, .Push, types.data(nil, nil))
						return
					}
				}
				if qobj, is_obj := resolve_pkg_object(c, fs, id.Name); is_obj {
					check_member_visibility(c, fs, qobj, mem_callee.Member)
					if md, site, _, ok_m := find_method_and_owner_on_object(c, qobj, mem_callee.Member); ok_m {
						if fs.tco.kind == .Member && fs.enclosing_object == qobj && mem_callee.Member == fs.tco.method_name {
							if try_emit_self_tail_call(c, fs, call, at_tail, false, nil, "", qobj, "") {
								return
							}
						}
						obj_key := fmt.aprintf("object$%s", qobj, allocator = c.arena)
						st_emit(c, .Load, types.data(obj_key, c.arena))
						emit_resolved_args(c, fs, call, md.Params, site, mem_callee.Member, owner_object = qobj)
						spec := fmt.aprintf("%s:%d", mem_callee.Member, len(md.Params), allocator = c.arena)
						st_emit(c, .InvokeMethod, types.data(spec, c.arena))
						return
					}
				} else if _, is_cls := resolve_pkg_class(c, fs, id.Name); !is_cls {
					if owner_btag, is_obh := resolve_stdlib_module_handle(fs, id.Name); is_obh && !is_known_stdlib_member(owner_btag, mem_callee.Member) {
						if cinfo, has_cinfo := lookup_stdlib_type_creation(mem_callee.Member); has_cinfo {
							#partial switch cinfo.kind {
							case .Direct_Ctor:
								compile_error_with_note(
									fs.filepath,
									fmt.tprintf("help: call '%s(...)' directly — %s", mem_callee.Member, cinfo.how_to_create),
									"Compile error: '%s' is a top-level type/constructor, not a method on '%s'",
									mem_callee.Member, id.Name,
								)
								for arg in call.Args {
									emit_st_expr(c, fs, arg)
									st_emit(c, .Pop, nil)
								}
								st_emit(c, .Push, types.data(nil, nil))
								return
							case .Factory_Method, .Enum_Variants:
								compile_error_with_note(
									fs.filepath,
									fmt.tprintf("help: create '%s' via %s", mem_callee.Member, cinfo.how_to_create),
									"Compile error: '%s' is a type, not a method on '%s'",
									mem_callee.Member, id.Name,
								)
								for arg in call.Args {
									emit_st_expr(c, fs, arg)
									st_emit(c, .Pop, nil)
								}
								st_emit(c, .Push, types.data(nil, nil))
								return
							}
						}
						report_unknown_stdlib_module_member(fs, id.Name, owner_btag, mem_callee.Member, true)
						for arg in call.Args {
							emit_st_expr(c, fs, arg)
							st_emit(c, .Pop, nil)
						}
						st_emit(c, .Push, types.data(nil, nil))
						return
					}
				}
			}
		}

		// 2c. `pkg.Enum.Case(args...)` or `pkg.SingletonObj.method(args...)`
		if inner_mem, is_inner_mem := mem_callee.Object^.(ast.StMember); is_inner_mem {
			if pkg_node, is_id := inner_mem.Object^.(ast.StIdent); is_id {
				if target_pkg, is_pkg := resolve_import_alias(c, fs, pkg_node.Name); is_pkg {
					qsub := pkg_qual(target_pkg, inner_mem.Member, c.arena)
					if emap, is_enum := c.enums[qsub]; is_enum {
						check_pkg_visibility(c, fs, target_pkg, qsub, inner_mem.Member)
						if ec, has_case := emap[mem_callee.Member]; has_case {
							site := c.decl_sites[qsub]
							emit_resolved_args(c, fs, call, ec.Params, site, ec.Name, owner_enum = qsub)
							st_emit(c, .Push, types.data(i64(len(ec.Params)), nil))
							vtag := fmt.aprintf("%s#%s", qsub, mem_callee.Member, allocator = c.arena)
							st_emit(c, .MakeVariant, types.data(vtag, c.arena))
							return
						}
						if _, has_comp_obj := c.objects[qsub]; !has_comp_obj {
							disp := fmt.aprintf("%s.%s", pkg_node.Name, inner_mem.Member, allocator = c.arena)
							report_unknown_enum_case(c, fs, qsub, disp, mem_callee.Member)
							for arg in call.Args {
								emit_st_expr(c, fs, arg)
								st_emit(c, .Pop, nil)
							}
							st_emit(c, .Push, types.data(nil, nil))
							return
						}
					}
					if _, is_obj := c.objects[qsub]; is_obj {
						check_pkg_visibility(c, fs, target_pkg, qsub, inner_mem.Member)
						check_member_visibility(c, fs, qsub, mem_callee.Member)
						if md, site, _, ok_m := find_method_and_owner_on_object(c, qsub, mem_callee.Member); ok_m {
							if fs.tco.kind == .Member && fs.enclosing_object == qsub && mem_callee.Member == fs.tco.method_name {
								if try_emit_self_tail_call(c, fs, call, at_tail, false, nil, "", qsub, "") {
									return
								}
							}
							obj_key := fmt.aprintf("object$%s", qsub, allocator = c.arena)
							st_emit(c, .Load, types.data(obj_key, c.arena))
							emit_resolved_args(c, fs, call, md.Params, site, mem_callee.Member, owner_object = qsub)
							spec := fmt.aprintf("%s:%d", mem_callee.Member, len(md.Params), allocator = c.arena)
							st_emit(c, .InvokeMethod, types.data(spec, c.arena))
							return
						}
					}
				}
			}
		}

		// 2d. `case class` `.copy(...)` (supports named or positional overrides on any case struct!)
		if mem_callee.Member == "copy" {
			rec_qtype := infer_static_type_qkey(c, fs, nil, mem_callee.Object)
			has_user_copy := false
			if obj_id, is_oid := mem_callee.Object^.(ast.StIdent); is_oid && !is_shadowed(c, fs, obj_id.Name) {
				if _, is_bh := resolve_stdlib_module_handle(fs, obj_id.Name); is_bh {
					has_user_copy = true
				}
			}
			if rec_qtype != "" && !has_user_copy {
				_, _, has_user_copy = find_method_on_qtype(c, rec_qtype, "copy")
			}
			if !has_user_copy {
				emit_st_expr(c, fs, mem_callee.Object)
				for arg in call.Args {
					emit_st_expr(c, fs, arg)
				}
				if call.ArgNames != nil {
					b := strings.builder_make(c.arena)
					for an, idx in call.ArgNames {
						if an == "" {
							compile_error(fs.filepath, "Compile error: cannot mix positional and named arguments in .copy(...)")
							return
						}
						if idx > 0 do strings.write_byte(&b, ',')
						strings.write_string(&b, an)
					}
					st_emit(c, .CopyStruct, types.data(strings.to_string(b), c.arena))
				} else {
					spec := fmt.aprintf("$pos:%d", len(call.Args), allocator = c.arena)
					st_emit(c, .CopyStruct, types.data(spec, c.arena))
				}
				return
			}
		}

		// 2e. Receiver method call with static type resolution for default/named arguments
		if fs.tco.kind == .Member && mem_callee.Member == fs.tco.method_name {
			if oid, is_oid := mem_callee.Object^.(ast.StIdent); is_oid && oid.Name == "this" {
				if try_emit_self_tail_call(c, fs, call, at_tail, false, nil, fs.enclosing_class, fs.enclosing_object, fs.enclosing_enum) {
					return
				}
			}
		}
		inferred_recv_t := infer_concrete_expr_type(c, fs, mem_callee.Object, false)
		static_qobj, is_static_obj := is_static_object_expr(c, fs, mem_callee.Object)
		rec_qtype := ""
		if !is_static_obj {
			rec_qtype = infer_static_type_qkey(c, fs, nil, mem_callee.Object)
			if rec_qtype == "" {
				rec_qtype = infer_static_type_qkey(c, fs, inferred_recv_t, mem_callee.Object)
			}
		}
		if rec_qtype != "" {
			check_member_visibility(c, fs, rec_qtype, mem_callee.Member)
			if md, site, ok_m := find_method_on_qtype(c, rec_qtype, mem_callee.Member); ok_m {
				own_cls := rec_qtype if (rec_qtype in c.classes || rec_qtype in c.traits) else ""
				own_obj := rec_qtype if (rec_qtype in c.objects) else ""
				own_en := rec_qtype if (rec_qtype in c.enum_decls) else ""
				is_same_concrete_owner := false
				if fs.tco.kind == .Member && mem_callee.Member == fs.tco.method_name {
					if oid, is_oid := mem_callee.Object^.(ast.StIdent); !(is_oid && oid.Name == "this") {
						if (fs.enclosing_class != "" && rec_qtype == fs.enclosing_class && rec_qtype in c.classes) ||
						   (fs.enclosing_enum != "" && rec_qtype == fs.enclosing_enum) ||
						   (fs.enclosing_object != "" && rec_qtype == fs.enclosing_object) {
							is_same_concrete_owner = true
						}
					}
				}
				if is_same_concrete_owner {
					if try_emit_self_tail_call(c, fs, call, at_tail, true, mem_callee.Object, own_cls, own_obj, own_en) {
						return
					}
				}
				if call.ArgNames == nil && !has_vararg_param(md.Params) && !call_has_any_spread(call) && len(call.Args) == len(md.Params) {
					emit_st_expr(c, fs, mem_callee.Object)
					emit_resolved_args(c, fs, call, md.Params, site, mem_callee.Member, own_cls, own_obj, own_en)
				} else {
					rec_slot := alloc_slot(fs)
					emit_st_expr(c, fs, mem_callee.Object)
					st_emit(c, .StoreLocal, types.data(i64(rec_slot), nil))
					st_emit(c, .LoadLocal, types.data(i64(rec_slot), nil))
					emit_resolved_args(
						c, fs, call, md.Params, site, mem_callee.Member,
						own_cls, own_obj, own_en, rec_slot,
					)
				}
				spec := fmt.aprintf("%s:%d", mem_callee.Member, len(md.Params), allocator = c.arena)
				st_emit(c, .InvokeMethod, types.data(spec, c.arena))
				return
			}
		}

		// 2e.5. Extension method call (`recv.extMethod(args...)` or infix `a dot b`)
		if !is_stdlib_handle_expr(c, fs, mem_callee.Object) {
			if ext, ok_ext := find_extension_for_expr(c, fs, mem_callee.Object, mem_callee.Member); ok_ext {
				emit_extension_call(c, fs, ext, mem_callee.Object, call.Args, call.ArgNames, call.TypeArgs, at_tail, call.ArgSpreads)
				return
			}
		}

		// 2f. General dynamic receiver method call (with built-in Json.decode[T], Process, and Http support)
		if try_emit_json_decode_call(c, fs, mem_callee, call) {
			return
		}
		if try_emit_process_named_call(c, fs, mem_callee, call) {
			return
		}
		if try_emit_http_named_call(c, fs, mem_callee, call) {
			return
		}
		if !is_stdlib_handle_expr(c, fs, mem_callee.Object) {
			if is_static_obj {
				if !object_has_callable_member(c, static_qobj, mem_callee.Member) {
					report_unknown_object_member(c, fs, static_qobj, mem_callee.Member, true)
					for arg in call.Args {
						emit_st_expr(c, fs, arg)
						st_emit(c, .Pop, nil)
					}
					st_emit(c, .Push, types.data(nil, nil))
					return
				}
			} else if rec_qtype != "" {
				if !qtype_has_callable_member(c, rec_qtype, mem_callee.Member) {
					report_unknown_qtype_member(c, fs, rec_qtype, mem_callee.Member, true)
					for arg in call.Args {
						emit_st_expr(c, fs, arg)
						st_emit(c, .Pop, nil)
					}
					st_emit(c, .Push, types.data(nil, nil))
					return
				}
			} else if inferred_recv_t != nil {
				if !check_known_builtin_receiver_member(c, fs, inferred_recv_t, mem_callee.Member, true) {
					for arg in call.Args {
						emit_st_expr(c, fs, arg)
						st_emit(c, .Pop, nil)
					}
					st_emit(c, .Push, types.data(nil, nil))
					return
				}
			}
		}
		emit_st_expr(c, fs, mem_callee.Object)
		for arg in call.Args {
			emit_st_expr(c, fs, arg)
		}
		spec := fmt.aprintf("%s:%d", mem_callee.Member, len(call.Args), allocator = c.arena)
		st_emit(c, .InvokeMethod, types.data(spec, c.arena))
		return
	}

	// 3. General expression call `(fnExpr)(args...)`
	emit_st_expr(c, fs, call.Callee)
	for arg in call.Args {
		emit_st_expr(c, fs, arg)
	}
	st_emit(c, .CallValue, types.data(i64(len(call.Args)), nil))
}

emit_compound_op :: proc(c: ^StCompiler, op: string) {
	switch op {
	case "+=":   st_emit(c, .Add, nil)
	case "-=":   st_emit(c, .Sub, nil)
	case "*=":   st_emit(c, .Mult, nil)
	case "/=":   st_emit(c, .Div, nil)
	case "%=":   st_emit(c, .Mod, nil)
	case "&=":   st_emit(c, .BitAnd, nil)
	case "|=":   st_emit(c, .BitOr, nil)
	case "^=":   st_emit(c, .BitXor, nil)
	case "<<=":  st_emit(c, .Shl, nil)
	case ">>=":  st_emit(c, .Shr, nil)
	case ">>>=": st_emit(c, .UShr, nil)
	case:
		compile_error("", "Unsupported assignment op: %s", op)
	}
}

emit_assign :: proc(c: ^StCompiler, fs: ^FuncScope, a: ast.StAssign, discard_result: bool = false) {
	#partial switch t in a.Target^ {
	case ast.StIdent:
		name := t.Name
		if b, ok := lookup_local(fs, name); ok {
			if !b.is_var {
				note := fmt.tprintf("help: '%s' was declared as immutable 'val' at line %d; change 'val' to 'var' to allow reassignment", name, b.decl_line) if b.decl_line > 0 else fmt.tprintf("help: change 'val %s' to 'var %s' to allow reassignment", name, name)
				compile_error_with_note(fs.filepath, note, "Compile error: cannot reassign immutable 'val' '%s'", name)
			}
			if b.static_type != nil && a.Op == "=" {
				check_type_assignable(c, fs, b.static_type, a.Value, fmt.aprintf("assignment to '%s'", name, allocator = c.arena))
			}
			if b.boxed {
				st_emit(c, .LoadLocal, types.data(i64(b.slot), nil))
				if a.Op == "=" {
					emit_st_expr(c, fs, a.Value)
				} else {
					st_emit(c, .LoadLocal, types.data(i64(b.slot), nil))
					st_emit(c, .GetCell, nil)
					emit_st_expr(c, fs, a.Value)
					emit_compound_op(c, a.Op)
				}
				st_emit(c, .SetCell, nil)
			} else {
				if a.Op == "=" {
					emit_st_expr(c, fs, a.Value)
				} else {
					st_emit(c, .LoadLocal, types.data(i64(b.slot), nil))
					emit_st_expr(c, fs, a.Value)
					emit_compound_op(c, a.Op)
				}
				st_emit(c, .StoreLocal, types.data(i64(b.slot), nil))
			}
			if !discard_result {
				st_emit(c, .Push, types.data(nil, nil))
			}
			return
		}
		if uv_idx, ok := fs.upvalues[name]; ok && fs.boxed_upvalues[name] {
			st_emit(c, .LoadUpvalue, types.data(i64(uv_idx), nil))
			if a.Op == "=" {
				emit_st_expr(c, fs, a.Value)
			} else {
				st_emit(c, .LoadUpvalue, types.data(i64(uv_idx), nil))
				st_emit(c, .GetCell, nil)
				emit_st_expr(c, fs, a.Value)
				emit_compound_op(c, a.Op)
			}
			st_emit(c, .SetCell, nil)
			if !discard_result {
				st_emit(c, .Push, types.data(nil, nil))
			}
			return
		}
		if fs.has_this && owner_has_field(c, fs, name) {
			self_owner := fs.enclosing_class if fs.enclosing_class != "" else fs.enclosing_object
			check_field_mutability(c, fs, self_owner, name, fs.in_ctor)
			fslot := -1
			has_static_slot := false
			if !fs.in_ctor && fs.enclosing_class != "" {
				fslot, has_static_slot = lookup_static_struct_field_slot(c, fs.enclosing_class, name)
			}
			emit_load_this(c, fs)
			if !has_static_slot {
				st_emit(c, .Push, types.data(name, c.arena))
			}
			if a.Op == "=" {
				emit_st_expr(c, fs, a.Value)
			} else {
				emit_load_this(c, fs)
				if has_static_slot {
					st_emit(c, .GetMember, types.data(i64(fslot), nil))
				} else {
					st_emit(c, .GetMember, types.data(name, c.arena))
				}
				emit_st_expr(c, fs, a.Value)
				emit_compound_op(c, a.Op)
			}
			if has_static_slot {
				st_emit(c, .SetField, types.data(i64(fslot), nil))
			} else {
				st_emit(c, .SetField, nil)
			}
			if !discard_result {
				st_emit(c, .Push, types.data(nil, nil))
			}
			return
		}
		if qvar, vd, ok := resolve_pkg_var(c, fs, name); ok {
			if !vd.IsVar {
				compile_error_with_note(
					fs.filepath,
					fmt.tprintf("help: declare 'var %s' instead of 'val %s' to allow reassignment", name, name),
					"Compile error: cannot reassign immutable 'val' '%s'", name,
				)
			}
			gname := fmt.aprintf("topvar$%s", qvar, allocator = c.arena)
			if a.Op == "=" {
				emit_st_expr(c, fs, a.Value)
			} else {
				st_emit(c, .Load, types.data(gname, c.arena))
				emit_st_expr(c, fs, a.Value)
				emit_compound_op(c, a.Op)
			}
			st_emit(c, .Push, types.data(gname, c.arena))
			st_emit(c, .Store, nil)
			if !discard_result {
				st_emit(c, .Push, types.data(nil, nil))
			}
			return
		}
		if name != "$error" {
			compile_error(fs.filepath, "Compile error: invalid assignment to '%s'", name)
		}
		if discard_result {
			emit_st_void_expr(c, fs, a.Value)
		} else {
			emit_st_expr(c, fs, a.Value)
		}
		return

	case ast.StMember:
		if id, is_id := t.Object^.(ast.StIdent); is_id {
			if target_pkg, is_pkg := resolve_import_alias(c, fs, id.Name); is_pkg {
				qvar := pkg_qual(target_pkg, t.Member, c.arena)
				check_pkg_visibility(c, fs, target_pkg, qvar, t.Member)
				if vd_pkg, is_tv := c.top_vars[qvar]; is_tv {
					if !vd_pkg.IsVar {
						compile_error_with_note(
							fs.filepath,
							fmt.tprintf("help: declare 'var %s' instead of 'val %s' in package '%s' to allow reassignment", t.Member, t.Member, id.Name),
							"Compile error: cannot reassign immutable 'val' '%s'", t.Member,
						)
					}
					gname := fmt.aprintf("topvar$%s", qvar, allocator = c.arena)
					if a.Op == "=" {
						emit_st_expr(c, fs, a.Value)
					} else {
						st_emit(c, .Load, types.data(gname, c.arena))
						emit_st_expr(c, fs, a.Value)
						emit_compound_op(c, a.Op)
					}
					st_emit(c, .Push, types.data(gname, c.arena))
					st_emit(c, .Store, nil)
					if !discard_result {
						st_emit(c, .Push, types.data(nil, nil))
					}
					return
				}
			}
		}

		rec_qtype := ""
		is_self_ctor := false
		if id, is_id := t.Object^.(ast.StIdent); is_id && !is_shadowed(c, fs, id.Name) {
			if qobj, is_obj := resolve_pkg_object(c, fs, id.Name); is_obj {
				check_member_visibility(c, fs, qobj, t.Member)
				check_field_mutability(c, fs, qobj, t.Member, false)
			}
		} else {
			rec_qtype = infer_static_type_qkey(c, fs, nil, t.Object)
			if rec_qtype == "" {
				rec_qtype = infer_static_type_qkey(c, fs, infer_concrete_expr_type(c, fs, t.Object), t.Object)
			}
			if rec_qtype != "" {
				is_self_ctor = fs.in_ctor && rec_qtype == fs.enclosing_class
				if tid, is_tid := t.Object^.(ast.StIdent); !is_tid || tid.Name != "this" {
					is_self_ctor = false
				}
				check_member_visibility(c, fs, rec_qtype, t.Member)
				check_field_mutability(c, fs, rec_qtype, t.Member, is_self_ctor)
			}
		}

		fslot := -1
		has_static_slot := false
		if rec_qtype != "" && !is_self_ctor {
			fslot, has_static_slot = lookup_static_struct_field_slot(c, rec_qtype, t.Member)
		}

		if a.Op == "=" {
			emit_st_expr(c, fs, t.Object)
			if !has_static_slot {
				st_emit(c, .Push, types.data(t.Member, c.arena))
			}
			emit_st_expr(c, fs, a.Value)
		} else {
			obj_slot := -1
			if id, is_id := t.Object^.(ast.StIdent); is_id {
				if lb, ok_lb := lookup_local(fs, id.Name); ok_lb && !lb.boxed {
					obj_slot = lb.slot
				}
			}
			if obj_slot < 0 {
				obj_slot = alloc_slot(fs)
				emit_st_expr(c, fs, t.Object)
				st_emit(c, .StoreLocal, types.data(i64(obj_slot), nil))
			}
			st_emit(c, .LoadLocal, types.data(i64(obj_slot), nil))
			if !has_static_slot {
				st_emit(c, .Push, types.data(t.Member, c.arena))
			}
			st_emit(c, .LoadLocal, types.data(i64(obj_slot), nil))
			if has_static_slot {
				st_emit(c, .GetMember, types.data(i64(fslot), nil))
			} else {
				st_emit(c, .GetMember, types.data(t.Member, c.arena))
			}
			emit_st_expr(c, fs, a.Value)
			emit_compound_op(c, a.Op)
		}
		if has_static_slot {
			st_emit(c, .SetField, types.data(i64(fslot), nil))
		} else {
			st_emit(c, .SetField, nil)
		}
		if !discard_result {
			st_emit(c, .Push, types.data(nil, nil))
		}

	case ast.StCall:
		if len(t.Args) == 0 {
			compile_error(fs.filepath, "Compile error: indexed assignment requires at least 1 index")
			if discard_result {
				emit_st_void_expr(c, fs, a.Value)
			} else {
				emit_st_expr(c, fs, a.Value)
			}
			return
		}
		if len(t.Args) > 1 {
			if a.Op == "=" {
				emit_st_expr(c, fs, t.Callee)
				for arg in t.Args {
					emit_st_expr(c, fs, arg)
				}
				emit_st_expr(c, fs, a.Value)
				spec := fmt.aprintf("update:%d", len(t.Args) + 1, allocator = c.arena)
				st_emit(c, .InvokeMethod, types.data(spec, c.arena))
				st_emit(c, .Pop, nil)
			} else {
				callee_slot := alloc_slot(fs)
				arg_slots := make([]int, len(t.Args), c.arena)
				emit_st_expr(c, fs, t.Callee)
				st_emit(c, .StoreLocal, types.data(i64(callee_slot), nil))
				for arg, idx in t.Args {
					arg_slots[idx] = alloc_slot(fs)
					emit_st_expr(c, fs, arg)
					st_emit(c, .StoreLocal, types.data(i64(arg_slots[idx]), nil))
				}
				st_emit(c, .LoadLocal, types.data(i64(callee_slot), nil))
				for s in arg_slots {
					st_emit(c, .LoadLocal, types.data(i64(s), nil))
				}
				st_emit(c, .LoadLocal, types.data(i64(callee_slot), nil))
				for s in arg_slots {
					st_emit(c, .LoadLocal, types.data(i64(s), nil))
				}
				st_emit(c, .CallValue, types.data(i64(len(t.Args)), nil))
				emit_st_expr(c, fs, a.Value)
				emit_compound_op(c, a.Op)
				spec := fmt.aprintf("update:%d", len(t.Args) + 1, allocator = c.arena)
				st_emit(c, .InvokeMethod, types.data(spec, c.arena))
				st_emit(c, .Pop, nil)
			}
			if !discard_result {
				st_emit(c, .Push, types.data(nil, nil))
			}
			return
		}
		if a.Op == "=" {
			emit_st_expr(c, fs, t.Callee)
			emit_st_expr(c, fs, t.Args[0])
			emit_st_expr(c, fs, a.Value)
			st_emit(c, .SetIndex, nil)
		} else {
			arr_slot := alloc_slot(fs)
			idx_slot := alloc_slot(fs)
			emit_st_expr(c, fs, t.Callee)
			st_emit(c, .StoreLocal, types.data(i64(arr_slot), nil))
			emit_st_expr(c, fs, t.Args[0])
			st_emit(c, .StoreLocal, types.data(i64(idx_slot), nil))

			st_emit(c, .LoadLocal, types.data(i64(arr_slot), nil))
			st_emit(c, .LoadLocal, types.data(i64(idx_slot), nil))
			st_emit(c, .LoadLocal, types.data(i64(arr_slot), nil))
			st_emit(c, .LoadLocal, types.data(i64(idx_slot), nil))
			st_emit(c, .CallValue, types.data(i64(1), nil))
			emit_st_expr(c, fs, a.Value)
			emit_compound_op(c, a.Op)
			st_emit(c, .SetIndex, nil)
		}
		if !discard_result {
			st_emit(c, .Push, types.data(nil, nil))
		}

	case:
		compile_error(fs.filepath, "Compile error: unsupported assignment target")
		if discard_result {
			emit_st_void_expr(c, fs, a.Value)
		} else {
			emit_st_expr(c, fs, a.Value)
		}
	}
}


// ============================================================================
// Named Argument Resolution for Built-in `Process.run` / `spawn` / `shell`
// ============================================================================

try_emit_process_named_call :: proc(
	c: ^StCompiler,
	fs: ^FuncScope,
	mem_callee: ast.StMember,
	call: ast.StCall,
) -> bool {
	if call.ArgNames == nil do return false
	obj_id, is_id := mem_callee.Object^.(ast.StIdent)
	if !is_id || is_shadowed(c, fs, obj_id.Name) do return false
	btag, is_bh := resolve_stdlib_module_handle(fs, obj_id.Name)
	if !is_bh || btag != "Process#Module" do return false

	method := mem_callee.Member
	param_names: []string
	switch method {
	case "run":
		param_names = []string{"cmd", "cwd", "env", "stdin"}
	case "spawn":
		param_names = []string{"cmd", "cwd", "env"}
	case "shell":
		param_names = []string{"cmd", "cwd"}
	case:
		return false
	}

	slots := make([]^ast.StExpr, len(param_names), c.arena)
	seen_named := false
	max_filled := -1

	for arg, idx in call.Args {
		aname := call.ArgNames[idx] if idx < len(call.ArgNames) else ""
		if aname == "" {
			if seen_named {
				compile_error(fs.filepath, "Compile error: positional argument cannot follow named argument in Process.%s", method)
				st_emit(c, .Push, types.data(nil, nil))
				return true
			}
			if idx >= len(param_names) {
				compile_error(fs.filepath, "Compile error: too many arguments to Process.%s", method)
				st_emit(c, .Push, types.data(nil, nil))
				return true
			}
			slots[idx] = arg
			if idx > max_filled do max_filled = idx
		} else {
			seen_named = true
			found := -1
			for pn, pi in param_names {
				if pn == aname {
					found = pi
					break
				}
			}
			if found < 0 {
				compile_error(fs.filepath, "Compile error: unknown named parameter '%s' in Process.%s", aname, method)
				st_emit(c, .Push, types.data(nil, nil))
				return true
			}
			if slots[found] != nil {
				compile_error(fs.filepath, "Compile error: duplicate argument for parameter '%s' in Process.%s", aname, method)
				st_emit(c, .Push, types.data(nil, nil))
				return true
			}
			slots[found] = arg
			if found > max_filled do max_filled = found
		}
	}

	if slots[0] == nil {
		compile_error(fs.filepath, "Compile error: missing required 'cmd' argument in Process.%s", method)
		st_emit(c, .Push, types.data(nil, nil))
		return true
	}

	emit_st_expr(c, fs, mem_callee.Object)
	arity := max_filled + 1
	for pi in 0 ..< arity {
		if slots[pi] != nil {
			emit_st_expr(c, fs, slots[pi])
		} else {
			// Default values: cwd = "", env = None, stdin = ""
			if param_names[pi] == "env" {
				st_emit(c, .Push, types.data(i64(0), nil))
				st_emit(c, .MakeVariant, types.data("Option#None", c.arena))
			} else {
				st_emit(c, .Push, types.data("", c.arena))
			}
		}
	}
	spec := fmt.aprintf("%s:%d", method, arity, allocator = c.arena)
	st_emit(c, .InvokeMethod, types.data(spec, c.arena))
	return true
}

build_json_decode_schema :: proc(
	c: ^StCompiler,
	fs: ^FuncScope,
	t: ^ast.StType,
	ctors: ^[dynamic]string,
	enum_tags: ^[dynamic]string,
	visiting: ^map[string]bool,
	codec_name: string = "Json.decode",
) -> (string, bool) {
	resolved := resolve_type_alias(c, fs.pkg_id, fs.file_imports, t)
	if resolved == nil {
		compile_error(fs.filepath, "Compile error: %s requires a concrete target type", codec_name)
		return "Any", false
	}
	switch x in resolved^ {
	case ast.StFuncType:
		compile_error(fs.filepath, "Compile error: %s cannot decode into function type '%s'", codec_name, format_st_type(resolved, c.arena))
		return "Any", false
	case ast.StTupleType:
		b := strings.builder_make(c.arena)
		strings.write_string(&b, "Tuple(")
		all_ok := true
		for el, idx in x.ElemTypes {
			if idx > 0 do strings.write_byte(&b, ',')
			sub, ok := build_json_decode_schema(c, fs, el, ctors, enum_tags, visiting, codec_name)
			if !ok do all_ok = false
			strings.write_string(&b, sub)
		}
		strings.write_byte(&b, ')')
		return strings.to_string(b), all_ok
	case ast.StNamedType:
		head := canonicalize_type_head(c, fs, x.Name)
		switch head {
		case "Any", "Json", "String", "Char", "Boolean", "Double", "Float", "Int", "Long", "Byte", "UInt", "ULong", "DateTime", "Duration", "Bytes":
			return head, true
		case "Option":
			if len(x.TypeArgs) != 1 {
				compile_error(fs.filepath, "Compile error: %s Option[...] requires 1 type argument", codec_name)
				return "Option[Any]", false
			}
			sub, ok := build_json_decode_schema(c, fs, x.TypeArgs[0], ctors, enum_tags, visiting, codec_name)
			return fmt.aprintf("Option[%s]", sub, allocator = c.arena), ok
		case "List", "Seq", "Array", "ArrayBuffer", "Deque", "Set":
			if len(x.TypeArgs) != 1 {
				compile_error(fs.filepath, "Compile error: %s %s[...] requires 1 type argument", codec_name, head)
				return fmt.aprintf("%s[Any]", head, allocator = c.arena), false
			}
			sub, ok := build_json_decode_schema(c, fs, x.TypeArgs[0], ctors, enum_tags, visiting, codec_name)
			return fmt.aprintf("%s[%s]", head, sub, allocator = c.arena), ok
		case "Map":
			if len(x.TypeArgs) != 2 {
				compile_error(fs.filepath, "Compile error: %s Map[K, V] requires 2 type arguments", codec_name)
				return "Map[String,Any]", false
			}
			ks, ok1 := build_json_decode_schema(c, fs, x.TypeArgs[0], ctors, enum_tags, visiting, codec_name)
			vs, ok2 := build_json_decode_schema(c, fs, x.TypeArgs[1], ctors, enum_tags, visiting, codec_name)
			return fmt.aprintf("Map[%s,%s]", ks, vs, allocator = c.arena), ok1 && ok2
		}

		if cls, is_cls := c.classes[head]; is_cls {
			if !cls.HasPrimaryCtor {
				compile_error(fs.filepath, "Compile error: %s requires '%s' to have a primary constructor", codec_name, cls.Name)
				return "Any", false
			}
			if visiting[head] {
				compile_error(fs.filepath, "Compile error: %s does not support recursive self-referential class '%s'", codec_name, cls.Name)
				return "Any", false
			}
			visiting[head] = true
			defer delete_key(visiting, head)

			bindings := make(map[string]^ast.StType, allocator = c.arena)
			if len(cls.TypeParams) > 0 {
				if len(x.TypeArgs) != len(cls.TypeParams) {
					compile_error(fs.filepath, "Compile error: %s '%s' requires %d type argument(s)", codec_name, cls.Name, len(cls.TypeParams))
					return "Any", false
				}
				for tp, idx in cls.TypeParams {
					bindings[tp] = x.TypeArgs[idx]
				}
			}

			site := c.decl_sites[head]
			cls_fs := FuncScope{pkg_id = site.pkg_id, filepath = site.filepath, file_imports = site.file_imports}
			ctor_lbl := fmt.aprintf("ctor$%s:%d", head, len(cls.Params), allocator = c.arena)
			if !slice.contains(ctors[:], ctor_lbl) {
				append(ctors, ctor_lbl)
			}

			fb := strings.builder_make(c.arena)
			fmt.sbprintf(&fb, "Struct:%s(", ctor_lbl)
			all_ok := true
			for p, idx in cls.Params {
				if idx > 0 do strings.write_byte(&fb, ',')
				strings.write_string(&fb, p.Name)
				strings.write_byte(&fb, ':')
				if p.Type == nil {
					strings.write_string(&fb, "Any")
				} else {
					q_pt := qualify_def_site_type(c, site, p.Type)
					inst_pt := substitute_type_params(q_pt, bindings, c.arena)
					use_fs := fs if len(bindings) > 0 else &cls_fs
					sub, ok_f := build_json_decode_schema(c, use_fs, inst_pt, ctors, enum_tags, visiting, codec_name)
					if !ok_f do all_ok = false
					strings.write_string(&fb, sub)
				}
			}
			strings.write_byte(&fb, ')')
			return strings.to_string(fb), all_ok
		}

		if en, is_en := c.enum_decls[head]; is_en {
			if visiting[head] {
				compile_error(fs.filepath, "Compile error: %s does not support recursive self-referential enum '%s'", codec_name, en.Name)
				return "Any", false
			}
			visiting[head] = true
			defer delete_key(visiting, head)

			bindings := make(map[string]^ast.StType, allocator = c.arena)
			if len(en.TypeParams) > 0 {
				if len(x.TypeArgs) != len(en.TypeParams) {
					compile_error(fs.filepath, "Compile error: %s '%s' requires %d type argument(s)", codec_name, en.Name, len(en.TypeParams))
					return "Any", false
				}
				for tp, idx in en.TypeParams {
					bindings[tp] = x.TypeArgs[idx]
				}
			}

			site := c.decl_sites[head]
			en_fs := FuncScope{pkg_id = site.pkg_id, filepath = site.filepath, file_imports = site.file_imports}
			if len(en.Cases) > 0 {
				marker_tag := fmt.aprintf("%s#%s", head, en.Cases[0].Name, allocator = c.arena)
				if !slice.contains(enum_tags[:], marker_tag) {
					append(enum_tags, marker_tag)
				}
			}

			eb := strings.builder_make(c.arena)
			fmt.sbprintf(&eb, "Enum:%s(", head)
			all_ok := true
			for ec, cidx in en.Cases {
				if cidx > 0 do strings.write_byte(&eb, ';')
				strings.write_string(&eb, ec.Name)
				strings.write_byte(&eb, '(')
				for p, pidx in ec.Params {
					if pidx > 0 do strings.write_byte(&eb, ',')
					pname := p.Name if len(p.Name) > 0 else fmt.aprintf("_%d", pidx, allocator = c.arena)
					strings.write_string(&eb, pname)
					strings.write_byte(&eb, ':')
					if p.Type == nil {
						strings.write_string(&eb, "Any")
					} else {
						q_pt := qualify_def_site_type(c, site, p.Type)
						inst_pt := substitute_type_params(q_pt, bindings, c.arena)
						use_fs := fs if len(bindings) > 0 else &en_fs
						sub, ok_p := build_json_decode_schema(c, use_fs, inst_pt, ctors, enum_tags, visiting, codec_name)
						if !ok_p do all_ok = false
						strings.write_string(&eb, sub)
					}
				}
				strings.write_byte(&eb, ')')
			}
			strings.write_byte(&eb, ')')
			return strings.to_string(eb), all_ok
		}

		compile_error(fs.filepath, "Compile error: %s does not support target type '%s'", codec_name, format_st_type(resolved, c.arena))
		return "Any", false
	}
	return "Any", false
}

try_emit_json_decode_call :: proc(
	c: ^StCompiler,
	fs: ^FuncScope,
	mem_callee: ast.StMember,
	call: ast.StCall,
) -> bool {
	if mem_callee.Member != "decode" do return false
	obj_id, is_id := mem_callee.Object^.(ast.StIdent)
	if !is_id || is_shadowed(c, fs, obj_id.Name) do return false
	btag, is_bh := resolve_stdlib_module_handle(fs, obj_id.Name)
	if !is_bh || (btag != "Json#Module" && btag != "Toml#Module") do return false
	codec_name := "Toml.decode" if btag == "Toml#Module" else "Json.decode"

	if len(call.Args) != 1 {
		compile_error(fs.filepath, "Compile error: %s[T](input) expects 1 argument, got %d", codec_name, len(call.Args))
		for arg in call.Args {
			emit_st_expr(c, fs, arg)
			st_emit(c, .Pop, nil)
		}
		st_emit(c, .Push, types.data(nil, nil))
		return true
	}
	if len(call.TypeArgs) != 1 {
		compile_error(fs.filepath, "Compile error: %s[T](input) requires 1 explicit type argument [T]", codec_name)
		emit_st_expr(c, fs, call.Args[0])
		st_emit(c, .Pop, nil)
		st_emit(c, .Push, types.data(nil, nil))
		return true
	}

	ctors := make([dynamic]string, 0, 4, c.arena)
	enum_tags := make([dynamic]string, 0, 4, c.arena)
	visiting := make(map[string]bool, allocator = c.arena)
	schema, _ := build_json_decode_schema(c, fs, call.TypeArgs[0], &ctors, &enum_tags, &visiting, codec_name)

	// Keep every referenced `case class` constructor & `enum` type reachable under Whole-Program RTA pruning!
	if len(ctors) > 0 || len(enum_tags) > 0 {
		skip_lbl := st_new_label(c)
		st_emit_jump(c, .Jump, skip_lbl)
		for clbl in ctors {
			st_emit_jump(c, .Call, clbl)
		}
		for etag in enum_tags {
			st_emit(c, .Push, types.data(i64(0), nil))
			st_emit(c, .MakeVariant, types.data(etag, c.arena))
			st_emit(c, .Pop, nil)
		}
		st_emit_label(c, skip_lbl)
	}

	emit_st_expr(c, fs, mem_callee.Object)
	emit_st_expr(c, fs, call.Args[0])
	st_emit(c, .Push, types.data(schema, c.arena))
	st_emit(c, .InvokeMethod, types.data("decodeSchema:2", c.arena))
	return true
}

try_emit_http_named_call :: proc(
	c: ^StCompiler,
	fs: ^FuncScope,
	mem_callee: ast.StMember,
	call: ast.StCall,
) -> bool {
	if call.ArgNames == nil do return false
	obj_id, is_id := mem_callee.Object^.(ast.StIdent)
	if !is_id || is_shadowed(c, fs, obj_id.Name) do return false
	btag, is_bh := resolve_stdlib_module_handle(fs, obj_id.Name)
	if !is_bh || btag != "Http#Module" do return false

	method := mem_callee.Member
	param_names: []string
	req_count := 1
	switch method {
	case "get", "delete", "head":
		param_names = []string{"url", "headers", "timeoutMs"}
		req_count = 1
	case "post", "put", "patch", "postJson", "putJson":
		param_names = []string{"url", "body", "headers", "timeoutMs"}
		req_count = 2
	case "request":
		param_names = []string{"method", "url", "headers", "body", "timeoutMs", "followRedirects", "verifyTls"}
		req_count = 2
	case:
		return false
	}

	slots := make([]^ast.StExpr, len(param_names), c.arena)
	seen_named := false
	max_filled := -1

	for arg, idx in call.Args {
		aname := call.ArgNames[idx] if idx < len(call.ArgNames) else ""
		if aname == "" {
			if seen_named {
				compile_error(fs.filepath, "Compile error: positional argument cannot follow named argument in Http.%s", method)
				st_emit(c, .Push, types.data(nil, nil))
				return true
			}
			if idx >= len(param_names) {
				compile_error(fs.filepath, "Compile error: too many arguments to Http.%s", method)
				st_emit(c, .Push, types.data(nil, nil))
				return true
			}
			slots[idx] = arg
			if idx > max_filled do max_filled = idx
		} else {
			seen_named = true
			found := -1
			for pn, pi in param_names {
				if pn == aname {
					found = pi
					break
				}
			}
			if found < 0 {
				compile_error(fs.filepath, "Compile error: unknown named parameter '%s' in Http.%s", aname, method)
				st_emit(c, .Push, types.data(nil, nil))
				return true
			}
			if slots[found] != nil {
				compile_error(fs.filepath, "Compile error: duplicate argument for parameter '%s' in Http.%s", aname, method)
				st_emit(c, .Push, types.data(nil, nil))
				return true
			}
			slots[found] = arg
			if found > max_filled do max_filled = found
		}
	}

	for ri in 0 ..< req_count {
		if slots[ri] == nil {
			compile_error(fs.filepath, "Compile error: missing required '%s' argument in Http.%s", param_names[ri], method)
			st_emit(c, .Push, types.data(nil, nil))
			return true
		}
	}

	emit_st_expr(c, fs, mem_callee.Object)
	arity := max_filled + 1
	for pi in 0 ..< arity {
		if slots[pi] != nil {
			emit_st_expr(c, fs, slots[pi])
		} else {
			switch param_names[pi] {
			case "headers":
				st_emit(c, .Push, types.data(nil, nil))
			case "body":
				st_emit(c, .Push, types.data("", c.arena))
			case "timeoutMs":
				st_emit(c, .Push, types.data(i64(30_000), nil))
			case "followRedirects", "verifyTls":
				st_emit(c, .Push, types.data(true, nil))
			case:
				st_emit(c, .Push, types.data("", c.arena))
			}
		}
	}
	spec := fmt.aprintf("%s:%d", method, arity, allocator = c.arena)
	st_emit(c, .InvokeMethod, types.data(spec, c.arena))
	return true
}

// ============================================================================
// Curried Built-in Fold Calls: `xs.foldLeft(z)(f)` -> `xs.foldLeft(z, f)`
// ============================================================================

user_declares_method_named :: proc(c: ^StCompiler, name: string) -> bool {
	for _, cls in c.classes {
		for m in cls.Methods do if m.Name == name do return true
	}
	for _, obj in c.objects {
		for m in obj.Methods do if m.Name == name do return true
	}
	for _, en in c.enum_decls {
		for m in en.Methods do if m.Name == name do return true
	}
	for _, rt in c.traits {
		for m in rt.decl.Methods do if m.Name == name do return true
	}
	return false
}

flatten_curried_fold_call :: proc(c: ^StCompiler, fs: ^FuncScope, outer: ast.StCall) -> (ast.StCall, bool) {
	if outer.Callee == nil || len(outer.Args) != 1 || len(outer.ArgNames) > 0 {
		return {}, false
	}
	inner, is_inner := outer.Callee^.(ast.StCall)
	if !is_inner || inner.Callee == nil || len(inner.Args) != 1 || len(inner.ArgNames) > 0 {
		return {}, false
	}
	mem, is_mem := inner.Callee^.(ast.StMember)
	if !is_mem || (mem.Member != "foldLeft" && mem.Member != "foldRight" && mem.Member != "fold" && mem.Member != "fill" && mem.Member != "unfold") {
		return {}, false
	}
	if user_declares_method_named(c, mem.Member) {
		return {}, false
	}
	merged := make([]^ast.StExpr, 2, c.arena)
	merged[0] = inner.Args[0]
	merged[1] = outer.Args[0]
	return ast.StCall{Callee = inner.Callee, TypeArgs = inner.TypeArgs, Args = merged}, true
}

// ============================================================================
// Named & Default Call Argument Emission
// ============================================================================

// Packs `exprs` (where `spreads[i]` marks `exprs[i]*` sequence unpacking) into a single `List` on the stack.
emit_packed_varargs_list :: proc(
	c: ^StCompiler,
	fs: ^FuncScope,
	exprs: []^ast.StExpr,
	spreads: []bool,
) {
	any_sp := false
	for i in 0 ..< len(exprs) {
		if spreads != nil && i < len(spreads) && spreads[i] {
			any_sp = true
			break
		}
	}
	if !any_sp {
		for ex in exprs {
			emit_st_expr(c, fs, ex)
		}
		st_emit(c, .Push, types.data(i64(len(exprs)), nil))
		st_emit(c, .MakeList, nil)
		return
	}
	if len(exprs) == 1 {
		emit_st_expr(c, fs, exprs[0])
		st_emit(c, .InvokeMethod, types.data("toList:0", c.arena))
		return
	}

	have_acc := false
	i := 0
	for i < len(exprs) {
		is_sp := spreads != nil && i < len(spreads) && spreads[i]
		if is_sp {
			emit_st_expr(c, fs, exprs[i])
			st_emit(c, .InvokeMethod, types.data("toList:0", c.arena))
			if have_acc {
				st_emit(c, .InvokeMethod, types.data("concat:1", c.arena))
			}
			have_acc = true
			i += 1
		} else {
			run_start := i
			for i < len(exprs) && !(spreads != nil && i < len(spreads) && spreads[i]) {
				emit_st_expr(c, fs, exprs[i])
				i += 1
			}
			st_emit(c, .Push, types.data(i64(i - run_start), nil))
			st_emit(c, .MakeList, nil)
			if have_acc {
				st_emit(c, .InvokeMethod, types.data("concat:1", c.arena))
			}
			have_acc = true
		}
	}
	if !have_acc {
		st_emit(c, .Push, types.data(i64(0), nil))
		st_emit(c, .MakeList, nil)
	}
}

emit_resolved_args :: proc(
	c: ^StCompiler,
	caller_fs: ^FuncScope,
	call: ast.StCall,
	params: []ast.StParam,
	def_site: DeclSiteInfo,
	callee_name: string,
	owner_class: string = "",
	owner_object: string = "",
	owner_enum: string = "",
	receiver_slot: int = -1,
) {
	is_vararg := has_vararg_param(params)
	if !is_vararg && call.ArgNames == nil && !call_has_any_spread(call) && len(call.Args) == len(params) {
		check_resolved_call_arg_types(c, caller_fs, call, params, def_site, callee_name, owner_class, owner_object, owner_enum)
		for arg in call.Args {
			emit_st_expr(c, caller_fs, arg)
		}
		return
	}

	if !can_match_params(params, call.Args, call.ArgNames, call.ArgSpreads) {
		// Check first if failure was specifically due to spreading into a non-variadic parameter so the message is crystal clear
		if call_has_any_spread(call) && !is_vararg {
			for sp, idx in call.ArgSpreads {
				if sp && idx < len(call.Args) {
					saved_p := enter_node(call.Args[idx])
					compile_error(caller_fs.filepath, "Compile error: cannot unpack spread argument ('*') into non-variadic function '%s'", callee_name)
					current_src_pos = saved_p
					break
				}
			}
			for arg in call.Args {
				emit_st_expr(c, caller_fs, arg)
				st_emit(c, .Pop, nil)
			}
			for _ in 0 ..< len(params) {
				st_emit(c, .Push, types.data(nil, nil))
			}
			return
		}
		if call_has_any_spread(call) && is_vararg {
			fixed_n := len(params) - 1
			for sp, idx in call.ArgSpreads {
				aname := call.ArgNames[idx] if call.ArgNames != nil && idx < len(call.ArgNames) else ""
				target_pi := map_call_arg_to_param_index(params, idx, aname)
				if sp && target_pi >= 0 && target_pi < fixed_n && idx < len(call.Args) {
					saved_p := enter_node(call.Args[idx])
					compile_error(caller_fs.filepath, "Compile error: cannot unpack spread argument ('*') into non-variadic parameter '%s' of '%s'", params[target_pi].Name, callee_name)
					current_src_pos = saved_p
					for arg in call.Args {
						emit_st_expr(c, caller_fs, arg)
						st_emit(c, .Pop, nil)
					}
					for _ in 0 ..< len(params) {
						st_emit(c, .Push, types.data(nil, nil))
					}
					return
				}
			}
		}

		sig_b := strings.builder_make(c.arena)
		for p, pi in params {
			if pi > 0 do strings.write_string(&sig_b, ", ")
			strings.write_string(&sig_b, p.Name)
			if p.Type != nil {
				strings.write_string(&sig_b, ": ")
				strings.write_string(&sig_b, format_st_type(p.Type, c.arena))
			}
			if p.IsVararg {
				strings.write_byte(&sig_b, '*')
			}
			if p.Default != nil {
				strings.write_string(&sig_b, " = ...")
			}
		}
		if is_vararg {
			compile_error_with_note(
				caller_fs.filepath,
				fmt.tprintf("help: expected parameters (%s)", strings.to_string(sig_b)),
				"Compile error: invalid arguments in call to '%s'",
				callee_name,
			)
		} else {
			compile_error_with_note(
				caller_fs.filepath,
				fmt.tprintf("help: expected parameters (%s)", strings.to_string(sig_b)),
				"Compile error: invalid arguments in call to '%s' (got %d, expected up to %d)",
				callee_name, len(call.Args), len(params),
			)
		}
		for arg in call.Args {
			emit_st_expr(c, caller_fs, arg)
			st_emit(c, .Pop, nil)
		}
		for _ in 0 ..< len(params) {
			st_emit(c, .Push, types.data(nil, nil))
		}
		return
	}
	check_resolved_call_arg_types(c, caller_fs, call, params, def_site, callee_name, owner_class, owner_object, owner_enum)

	// Fast positional variadic path: all fixed args supplied positionally, followed by `0..m` vararg items
	if is_vararg && call.ArgNames == nil {
		fixed_n := len(params) - 1
		if len(call.Args) >= fixed_n {
			for idx in 0 ..< fixed_n {
				emit_st_expr(c, caller_fs, call.Args[idx])
			}
			tail_spreads: []bool = nil
			if call.ArgSpreads != nil && len(call.ArgSpreads) > fixed_n {
				tail_spreads = call.ArgSpreads[fixed_n:]
			}
			emit_packed_varargs_list(c, caller_fs, call.Args[fixed_n:], tail_spreads)
			return
		}
	}

	param_slots := make([]int, len(params), c.arena)
	filled := make([]bool, len(params), c.arena)
	for _, pi in params {
		param_slots[pi] = alloc_slot(caller_fs)
	}

	vararg_pi := len(params) - 1 if is_vararg else -1
	vararg_exprs := make([dynamic]^ast.StExpr, 0, c.arena)
	vararg_spreads := make([dynamic]bool, 0, c.arena)

	for idx in 0 ..< len(call.Args) {
		aname := call.ArgNames[idx] if call.ArgNames != nil && idx < len(call.ArgNames) else ""
		target_pi := map_call_arg_to_param_index(params, idx, aname)
		if is_vararg && target_pi == vararg_pi {
			append(&vararg_exprs, call.Args[idx])
			append(&vararg_spreads, is_call_arg_spread(call, idx))
			continue
		}
		emit_st_expr(c, caller_fs, call.Args[idx])
		st_emit(c, .StoreLocal, types.data(i64(param_slots[target_pi]), nil))
		filled[target_pi] = true
	}

	if is_vararg {
		emit_packed_varargs_list(c, caller_fs, vararg_exprs[:], vararg_spreads[:])
		st_emit(c, .StoreLocal, types.data(i64(param_slots[vararg_pi]), nil))
		filled[vararg_pi] = true
	}

	def_pkg := def_site.pkg_id if def_site.filepath != "" else caller_fs.pkg_id
	def_fp := def_site.filepath if def_site.filepath != "" else caller_fs.filepath
	def_imp := def_site.file_imports if def_site.file_imports != nil else caller_fs.file_imports

	has_owner := owner_class != "" || owner_object != "" || owner_enum != ""
	def_fs := make_func_scope(c.arena, def_pkg, def_fp, def_imp, owner_class, owner_object, owner_enum, has_owner)
	def_fs.next_slot = caller_fs.next_slot
	if has_owner {
		if receiver_slot >= 0 {
			def_fs.scopes[0]["this"] = LocalBinding{
				slot   = receiver_slot,
				is_var = false,
				boxed  = false,
			}
		} else if owner_object != "" {
			this_slot := bind_local(&def_fs, "this", false, false)
			obj_key := fmt.aprintf("object$%s", owner_object, allocator = c.arena)
			st_emit(c, .Load, types.data(obj_key, c.arena))
			st_emit(c, .StoreLocal, types.data(i64(this_slot), nil))
		}
	}

	for p, pi in params {
		def_fs.scopes[0][p.Name] = LocalBinding{
			slot   = param_slots[pi],
			is_var = false,
			boxed  = false,
		}
		if !filled[pi] {
			scan_captured_vars_in_expr(p.Default, &def_fs.captured_vars, c.arena)
			emit_st_expr(c, &def_fs, p.Default)
			st_emit(c, .StoreLocal, types.data(i64(param_slots[pi]), nil))
			filled[pi] = true
		}
	}
	caller_fs.next_slot = max(caller_fs.next_slot, def_fs.next_slot)

	for pi in 0 ..< len(params) {
		st_emit(c, .LoadLocal, types.data(i64(param_slots[pi]), nil))
	}
}

// ============================================================================
// Deep Recursive Pattern Matching Compilation
// ============================================================================

is_trivial_wildcard_pat :: proc(pat: ast.StPattern) -> bool {
	if wp, is_wp := pat.(ast.StWildcardPattern); is_wp {
		return (wp.Name == "_" || wp.Name == "") && wp.TypeFilter == nil
	}
	return false
}

bind_pattern_var :: proc(c: ^StCompiler, fs: ^FuncScope, name: string, val_slot: int, is_var: bool, type_qkey: string = "", static_t: ^ast.StType = nil) {
	if name == "_" || name == "" do return
	cur_scope := &fs.scopes[len(fs.scopes) - 1]
	boxed := is_var && fs.captured_vars[name]
	if existing, already := cur_scope[name]; already {
		st_emit(c, .LoadLocal, types.data(i64(val_slot), nil))
		if existing.boxed {
			st_emit(c, .MakeCell, nil)
		}
		st_emit(c, .StoreLocal, types.data(i64(existing.slot), nil))
		return
	}
	bslot := bind_local(fs, name, is_var, boxed, type_qkey, static_t)
	st_emit(c, .LoadLocal, types.data(i64(val_slot), nil))
	if boxed {
		st_emit(c, .MakeCell, nil)
	}
	st_emit(c, .StoreLocal, types.data(i64(bslot), nil))
}

emit_pattern_match :: proc(
	c: ^StCompiler,
	fs: ^FuncScope,
	pat: ast.StPattern,
	val_slot: int,
	fail_lbl: string,
	bind_as_var: bool,
	expected_t: ^ast.StType = nil,
) {
	exp_r := resolve_type_alias(c, fs.pkg_id, fs.file_imports, expected_t) if expected_t != nil else nil
	switch p in pat {
	case ast.StWildcardPattern:
		eff_t := exp_r
		if p.TypeFilter != nil {
			desc := resolve_is_type_descriptor(c, fs, p.TypeFilter)
			st_emit(c, .LoadLocal, types.data(i64(val_slot), nil))
			st_emit(c, .IsType, types.data(desc, c.arena))
			st_emit_jump(c, .JumpIfNot, fail_lbl)
			eff_t = p.TypeFilter
		}
		inferred_tq := infer_static_type_qkey(c, fs, eff_t, nil)
		bind_pattern_var(c, fs, p.Name, val_slot, bind_as_var, inferred_tq, eff_t)

	case ast.StLitPattern:
		st_emit(c, .LoadLocal, types.data(i64(val_slot), nil))
		emit_st_expr(c, fs, p.Lit)
		st_emit(c, .Eq, nil)
		st_emit_jump(c, .JumpIfNot, fail_lbl)

	case ast.StTuplePattern:
		st_emit(c, .LoadLocal, types.data(i64(val_slot), nil))
		st_emit(c, .MatchTuple, types.data(i64(len(p.Elems)), nil))
		st_emit_jump(c, .JumpIfNot, fail_lbl)
		var_elems: []^ast.StType = nil
		if exp_r != nil {
			if tt, is_tt := exp_r^.(ast.StTupleType); is_tt && len(tt.ElemTypes) == len(p.Elems) {
				var_elems = tt.ElemTypes
			}
		}
		for sub, idx in p.Elems {
			if is_trivial_wildcard_pat(sub) do continue
			elem_slot := alloc_slot(fs)
			st_emit(c, .LoadLocal, types.data(i64(val_slot), nil))
			st_emit(c, .GetVariantField, types.data(i64(idx), nil))
			st_emit(c, .StoreLocal, types.data(i64(elem_slot), nil))
			sub_t: ^ast.StType = var_elems[idx] if var_elems != nil else nil
			emit_pattern_match(c, fs, sub, elem_slot, fail_lbl, bind_as_var, sub_t)
		}

	case ast.StConsPattern:
		st_emit(c, .LoadLocal, types.data(i64(val_slot), nil))
		st_emit(c, .MatchListMinLen, types.data(i64(1), nil))
		st_emit_jump(c, .JumpIfNot, fail_lbl)
		elem_t := infer_for_generator_elem_type(c, fs, exp_r)
		if !is_trivial_wildcard_pat(p.Head^) {
			h_slot := alloc_slot(fs)
			st_emit(c, .LoadLocal, types.data(i64(val_slot), nil))
			st_emit(c, .GetMember, types.data("head", c.arena))
			st_emit(c, .StoreLocal, types.data(i64(h_slot), nil))
			emit_pattern_match(c, fs, p.Head^, h_slot, fail_lbl, bind_as_var, elem_t)
		}
		if !is_trivial_wildcard_pat(p.Tail^) {
			t_slot := alloc_slot(fs)
			st_emit(c, .LoadLocal, types.data(i64(val_slot), nil))
			st_emit(c, .GetMember, types.data("tail", c.arena))
			st_emit(c, .StoreLocal, types.data(i64(t_slot), nil))
			emit_pattern_match(c, fs, p.Tail^, t_slot, fail_lbl, bind_as_var, exp_r)
		}

	case ast.StListPattern:
		st_emit(c, .LoadLocal, types.data(i64(val_slot), nil))
		st_emit(c, .MatchListExact, types.data(i64(len(p.Elems)), nil))
		st_emit_jump(c, .JumpIfNot, fail_lbl)
		elem_t := infer_for_generator_elem_type(c, fs, exp_r)
		for sub, idx in p.Elems {
			if is_trivial_wildcard_pat(sub) do continue
			el_slot := alloc_slot(fs)
			st_emit(c, .LoadLocal, types.data(i64(val_slot), nil))
			st_emit(c, .Push, types.data(i64(idx), nil))
			st_emit(c, .GetIndex, nil)
			st_emit(c, .StoreLocal, types.data(i64(el_slot), nil))
			emit_pattern_match(c, fs, sub, el_slot, fail_lbl, bind_as_var, elem_t)
		}

	case ast.StOrPattern:
		or_vars := make(map[string]bool, allocator = c.arena)
		collect_pattern_bindings(pat, &or_vars)
		cur_scope := &fs.scopes[len(fs.scopes) - 1]
		for vname in or_vars {
			if _, exists := cur_scope[vname]; !exists {
				boxed := bind_as_var && fs.captured_vars[vname]
				_ = bind_local(fs, vname, bind_as_var, boxed)
			}
		}
		try_right_lbl := st_new_label(c)
		or_ok_lbl := st_new_label(c)
		emit_pattern_match(c, fs, p.Left^, val_slot, try_right_lbl, bind_as_var, exp_r)
		st_emit_jump(c, .Jump, or_ok_lbl)
		st_emit_label(c, try_right_lbl)
		emit_pattern_match(c, fs, p.Right^, val_slot, fail_lbl, bind_as_var, exp_r)
		st_emit_label(c, or_ok_lbl)

	case ast.StVariantPattern:
		validate_variant_pattern(c, fs, p)
		if u_qobj, _, is_un := resolve_unapply_extractor(c, fs, p); is_un {
			u_slot := alloc_slot(fs)
			obj_key := fmt.aprintf("object$%s", u_qobj, allocator = c.arena)
			st_emit(c, .Load, types.data(obj_key, c.arena))
			st_emit(c, .LoadLocal, types.data(i64(val_slot), nil))
			st_emit(c, .InvokeMethod, types.data("unapply:1", c.arena))
			st_emit(c, .StoreLocal, types.data(i64(u_slot), nil))

			if len(p.SubPatterns) == 0 {
				ok_un_lbl := st_new_label(c)
				st_emit(c, .LoadLocal, types.data(i64(u_slot), nil))
				st_emit(c, .Push, types.data(true, nil))
				st_emit(c, .Eq, nil)
				st_emit_jump(c, .JumpIf, ok_un_lbl)

				st_emit(c, .LoadLocal, types.data(i64(u_slot), nil))
				st_emit(c, .MatchTag, types.data("Option#Some", c.arena))
				st_emit_jump(c, .JumpIfNot, fail_lbl)
				st_emit_label(c, ok_un_lbl)
				return
			}

			st_emit(c, .LoadLocal, types.data(i64(u_slot), nil))
			st_emit(c, .MatchTag, types.data("Option#Some", c.arena))
			st_emit_jump(c, .JumpIfNot, fail_lbl)

			inner_slot := alloc_slot(fs)
			st_emit(c, .LoadLocal, types.data(i64(u_slot), nil))
			st_emit(c, .GetVariantField, types.data(i64(0), nil))
			st_emit(c, .StoreLocal, types.data(i64(inner_slot), nil))

			if len(p.SubPatterns) == 1 {
				if !is_trivial_wildcard_pat(p.SubPatterns[0]) {
					emit_pattern_match(c, fs, p.SubPatterns[0], inner_slot, fail_lbl, bind_as_var)
				}
				return
			}

			st_emit(c, .LoadLocal, types.data(i64(inner_slot), nil))
			st_emit(c, .MatchTuple, types.data(i64(len(p.SubPatterns)), nil))
			st_emit_jump(c, .JumpIfNot, fail_lbl)
			for sub, bidx in p.SubPatterns {
				if is_trivial_wildcard_pat(sub) do continue
				f_slot := alloc_slot(fs)
				st_emit(c, .LoadLocal, types.data(i64(inner_slot), nil))
				st_emit(c, .GetVariantField, types.data(i64(bidx), nil))
				st_emit(c, .StoreLocal, types.data(i64(f_slot), nil))
				emit_pattern_match(c, fs, sub, f_slot, fail_lbl, bind_as_var)
			}
			return
		}
		mtag, case_cls, is_case_cls, is_const_val := resolve_variant_pattern_target(c, fs, p)
		if is_const_val {
			st_emit(c, .LoadLocal, types.data(i64(val_slot), nil))
			if p.EnumName != "" {
				mem_expr := ast.StMember{
					Object = ast.box_st_expr(ast.StIdent{Name = p.EnumName}, c.arena),
					Member = p.TagName,
				}
				emit_member_read(c, fs, mem_expr)
			} else {
				emit_ident_read(c, fs, p.TagName)
			}
			st_emit(c, .Eq, nil)
			st_emit_jump(c, .JumpIfNot, fail_lbl)
			return
		}

		st_emit(c, .LoadLocal, types.data(i64(val_slot), nil))
		st_emit(c, .MatchTag, types.data(mtag, c.arena))
		st_emit_jump(c, .JumpIfNot, fail_lbl)

		for sub, bidx in p.SubPatterns {
			if is_trivial_wildcard_pat(sub) do continue
			f_slot := alloc_slot(fs)
			st_emit(c, .LoadLocal, types.data(i64(val_slot), nil))
			sub_t: ^ast.StType = nil
			if is_case_cls && bidx < len(case_cls.Params) {
				eff_p := param_effective_type(case_cls.Params[bidx], c.arena)
				if eff_p != nil {
					sub_t = qualify_def_site_type(c, c.decl_sites[mtag], eff_p)
					if exp_r != nil {
						if ent, is_ent := exp_r^.(ast.StNamedType); is_ent && len(ent.TypeArgs) == len(case_cls.TypeParams) && len(case_cls.TypeParams) > 0 {
							subst := make(map[string]^ast.StType, allocator = c.arena)
							for tp, ti in case_cls.TypeParams do subst[tp] = ent.TypeArgs[ti]
							sub_t = substitute_type_params(sub_t, subst, c.arena)
						}
					}
				}
				if fslot, ok_s := lookup_static_struct_field_slot(c, mtag, case_cls.Params[bidx].Name); ok_s {
					st_emit(c, .GetMember, types.data(i64(fslot), nil))
				} else {
					st_emit(c, .GetMember, types.data(case_cls.Params[bidx].Name, c.arena))
				}
			} else {
				if exp_r != nil {
					if ent, is_ent := exp_r^.(ast.StNamedType); is_ent {
						if (mtag == "Some" || mtag == "Option#Some" || mtag == "Ok" || mtag == "Result#Ok") && bidx == 0 && len(ent.TypeArgs) >= 1 {
							sub_t = ent.TypeArgs[0]
						} else if (mtag == "Err" || mtag == "Result#Err") && bidx == 0 && len(ent.TypeArgs) >= 2 {
							sub_t = ent.TypeArgs[1]
						}
					}
				}
				if sub_t == nil {
					if hash := strings.last_index_byte(mtag, '#'); hash > 0 {
						qen := mtag[:hash]
						cname := mtag[hash + 1:]
						if emap, has_en := c.enums[qen]; has_en {
							if ec, has_c := emap[cname]; has_c && bidx < len(ec.Params) {
								eff_ep := param_effective_type(ec.Params[bidx], c.arena)
								if eff_ep != nil {
									sub_t = qualify_def_site_type(c, c.decl_sites[qen], eff_ep)
									en_decl := c.enum_decls[qen]
									if exp_r != nil {
										if ent, is_ent := exp_r^.(ast.StNamedType); is_ent && len(ent.TypeArgs) == len(en_decl.TypeParams) && len(en_decl.TypeParams) > 0 {
											subst := make(map[string]^ast.StType, allocator = c.arena)
											for tp, ti in en_decl.TypeParams do subst[tp] = ent.TypeArgs[ti]
											sub_t = substitute_type_params(sub_t, subst, c.arena)
										}
									}
								}
							}
						}
					}
				}
				if sub_t == nil {
					if bfields, is_bcs := builtin_case_struct_field_types(mtag, c.arena); is_bcs && bidx < len(bfields) {
						sub_t = bfields[bidx]
					}
				}
				if sub_t == nil && bidx == 0 {
					if strings.has_prefix(mtag, "IoError#") || strings.has_prefix(mtag, "NetError#") {
						sub_t = make_named_type("String", nil, c.arena)
					} else if strings.has_prefix(mtag, "SeekFrom#") {
						sub_t = make_named_type("Int", nil, c.arena)
					} else {
						switch mtag {
						case "Json#Bool": sub_t = make_named_type("Boolean", nil, c.arena)
						case "Json#Num":  sub_t = make_named_type("Double", nil, c.arena)
						case "Json#Str":  sub_t = make_named_type("String", nil, c.arena)
						case "Json#Arr":
							la := make([]^ast.StType, 1, c.arena)
							la[0] = make_named_type("Json", nil, c.arena)
							sub_t = make_named_type("List", la, c.arena)
						case "Json#Obj":
							ma := make([]^ast.StType, 2, c.arena)
							ma[0] = make_named_type("String", nil, c.arena)
							ma[1] = make_named_type("Json", nil, c.arena)
							sub_t = make_named_type("Map", ma, c.arena)
						}
					}
				}
				st_emit(c, .GetVariantField, types.data(i64(bidx), nil))
			}
			st_emit(c, .StoreLocal, types.data(i64(f_slot), nil))
			if wp_sub, is_wp := sub.(ast.StWildcardPattern); is_wp && wp_sub.TypeFilter == nil && sub_t != nil {
				bind_pattern_var(c, fs, wp_sub.Name, f_slot, bind_as_var, infer_static_type_qkey(c, fs, sub_t, nil), sub_t)
			} else {
				emit_pattern_match(c, fs, sub, f_slot, fail_lbl, bind_as_var, sub_t)
			}
		}
	}
}

emit_match :: proc(c: ^StCompiler, fs: ^FuncScope, m: ast.StMatch, discard_result: bool = false, at_tail: bool = false) {
	check_match_exhaustiveness(c, fs, m)
	scrut_t := infer_concrete_expr_type(c, fs, m.Scrutinee, false)
	if scrut_t == nil && m.Scrutinee != nil {
		if id, is_this := m.Scrutinee^.(ast.StIdent); is_this && id.Name == "this" {
			if fs.enclosing_enum != "" {
				scrut_t = make_named_type(fs.enclosing_enum, nil, c.arena)
			} else if fs.enclosing_class != "" {
				scrut_t = make_named_type(fs.enclosing_class, nil, c.arena)
			}
		}
	}
	scrut_slot := alloc_slot(fs)
	emit_st_expr(c, fs, m.Scrutinee)
	st_emit(c, .StoreLocal, types.data(i64(scrut_slot), nil))

	end_lbl := st_new_label(c)
	for mc in m.Cases {
		next_lbl := st_new_label(c)
		push_block_scope(fs, c.arena)

		saved_pos := current_src_pos
		if mc.Pos.line > 0 do current_src_pos = mc.Pos
		emit_pattern_match(c, fs, mc.Pattern, scrut_slot, next_lbl, false, scrut_t)
		current_src_pos = saved_pos
		if mc.Guard != nil {
			emit_st_expr(c, fs, mc.Guard)
			st_emit_jump(c, .JumpIfNot, next_lbl)
		}
		fs.tco.in_tail_pos = at_tail
		if discard_result {
			emit_st_void_expr(c, fs, mc.Body)
		} else {
			emit_st_expr(c, fs, mc.Body)
		}
		fs.tco.in_tail_pos = false
		st_emit_jump(c, .Jump, end_lbl)

		pop_block_scope(fs)
		st_emit_label(c, next_lbl)
	}
	st_emit(c, .Push, types.data(false, nil))
	st_emit(c, .Assert, types.data("MatchError: no pattern matched value", c.arena))
	if !discard_result {
		st_emit(c, .Push, types.data(nil, nil))
	}
	st_emit_label(c, end_lbl)
}

// Phase 0 runs only package-level fields that object initializers depend on; phase 1 runs the rest.

// ============================================================================
// Extension Calls & Generalized Monadic `for` Comprehensions
// ============================================================================

// ============================================================================
// Static Member & Method Existence Verification on Known Receivers
// ============================================================================

@(private = "file")
is_static_object_expr :: proc(c: ^StCompiler, fs: ^FuncScope, expr: ^ast.StExpr) -> (string, bool) {
	if expr == nil do return "", false
	if id, is_id := expr^.(ast.StIdent); is_id && !is_shadowed(c, fs, id.Name) {
		if qobj, is_obj := resolve_pkg_object(c, fs, id.Name); is_obj {
			return qobj, true
		}
	}
	if mem, is_mem := expr^.(ast.StMember); is_mem {
		if pid, is_pid := mem.Object^.(ast.StIdent); is_pid {
			if target_pkg, is_pkg := resolve_import_alias(c, fs, pid.Name); is_pkg {
				q := pkg_qual(target_pkg, mem.Member, c.arena)
				if _, is_obj := c.objects[q]; is_obj {
					return q, true
				}
			}
		}
	}
	return "", false
}

@(private = "file")
object_has_any_field :: proc(c: ^StCompiler, qobj: string, name: string) -> bool {
	if obj, is_obj := c.objects[qobj]; is_obj {
		for f in obj.Fields do if f.Name == name do return true
		site := c.decl_sites[qobj]
		if _, _, _, ok_t := find_field_in_traits_with_owner(c, site.pkg_id, site.file_imports, obj.Extends, name); ok_t {
			return true
		}
	}
	return false
}

@(private = "file")
object_has_readable_member :: proc(c: ^StCompiler, qobj: string, name: string) -> bool {
	if name == "toString" do return true
	if object_has_any_field(c, qobj, name) do return true
	if md, _, _, ok_m := find_method_and_owner_on_object(c, qobj, name); ok_m && !md.HasParens {
		return true
	}
	return false
}

@(private = "file")
object_has_callable_member :: proc(c: ^StCompiler, qobj: string, name: string) -> bool {
	if name == "toString" do return true
	if _, _, _, ok_m := find_method_and_owner_on_object(c, qobj, name); ok_m do return true
	if object_has_any_field(c, qobj, name) do return true
	return false
}

@(private = "file")
short_qtype_display :: proc(raw: string) -> string {
	s := raw
	if sep := strings.last_index(s, "::"); sep >= 0 {
		s = s[sep + 2:]
	}
	return s
}

@(private = "file")
report_unknown_object_member :: proc(c: ^StCompiler, fs: ^FuncScope, qobj: string, member: string, is_call: bool) {
	disp := short_qtype_display(qobj)
	if !is_call {
		if md, _, _, ok_m := find_method_and_owner_on_object(c, qobj, member); ok_m && md.HasParens {
			compile_error(fs.filepath, "Compile error: method '%s' on object '%s' is declared with parentheses; call it as '.%s(...)'", member, disp, member)
			return
		}
	}
	cands := make([dynamic]string, 0, c.arena)
	append(&cands, "toString")
	if obj, is_obj := c.objects[qobj]; is_obj {
		for f in obj.Fields do append(&cands, f.Name)
		for m in obj.Methods do append(&cands, m.Name)
		site := c.decl_sites[qobj]
		tkeys := make([dynamic]string, 0, c.arena)
		collect_all_traits_rec(c, site.pkg_id, site.file_imports, obj.Extends, &tkeys, site.filepath)
		for tq in tkeys {
			rt := c.traits[tq]
			for f in rt.decl.Fields do append(&cands, f.Name)
			for m in rt.decl.Methods do append(&cands, m.Name)
		}
	}
	kind_word := "method" if is_call else "member"
	if sug, has_sug := best_fuzzy_suggestion(member, cands[:]); has_sug {
		compile_error(fs.filepath, "Compile error: unknown %s '%s' on object '%s'; did you mean '%s'?", kind_word, member, disp, sug)
	} else {
		compile_error(fs.filepath, "Compile error: unknown %s '%s' on object '%s'", kind_word, member, disp)
	}
}

@(private = "file")
qtype_has_any_field :: proc(c: ^StCompiler, qtype: string, name: string) -> bool {
	if cls, is_cls := c.classes[qtype]; is_cls {
		for p in cls.Params do if p.Name == name do return true
		for f in cls.Fields do if f.Name == name do return true
		site := c.decl_sites[qtype]
		if _, _, _, ok_t := find_field_in_traits_with_owner(c, site.pkg_id, site.file_imports, cls.Extends, name); ok_t {
			return true
		}
	}
	if obj, is_obj := c.objects[qtype]; is_obj {
		for f in obj.Fields do if f.Name == name do return true
		site := c.decl_sites[qtype]
		if _, _, _, ok_t := find_field_in_traits_with_owner(c, site.pkg_id, site.file_imports, obj.Extends, name); ok_t {
			return true
		}
	}
	if en, is_en := c.enum_decls[qtype]; is_en {
		for f in en.Fields do if f.Name == name do return true
		site := c.decl_sites[qtype]
		if _, _, _, ok_t := find_field_in_traits_with_owner(c, site.pkg_id, site.file_imports, en.Extends, name); ok_t {
			return true
		}
	}
	if rt, is_tr := c.traits[qtype]; is_tr {
		for f in rt.decl.Fields do if f.Name == name do return true
		if _, _, _, ok_t := find_field_in_traits_with_owner(c, rt.site.pkg_id, rt.site.file_imports, rt.decl.Extends, name); ok_t {
			return true
		}
	}
	return false
}

@(private = "file")
qtype_has_readable_member :: proc(c: ^StCompiler, qtype: string, name: string) -> bool {
	if name == "toString" do return true
	if _, ok_s := lookup_static_struct_field_slot(c, qtype, name); ok_s do return true
	if qtype_has_any_field(c, qtype, name) do return true
	if md, _, ok_m := find_method_on_qtype(c, qtype, name); ok_m && !md.HasParens {
		return true
	}
	return false
}

@(private = "file")
qtype_has_callable_member :: proc(c: ^StCompiler, qtype: string, name: string) -> bool {
	if name == "toString" do return true
	if _, _, ok_m := find_method_on_qtype(c, qtype, name); ok_m do return true
	if qtype_has_any_field(c, qtype, name) do return true
	return false
}

@(private = "file")
collect_qtype_member_names :: proc(c: ^StCompiler, qtype: string) -> []string {
	out := make([dynamic]string, 0, c.arena)
	append(&out, "toString")
	if cls, is_cls := c.classes[qtype]; is_cls {
		if cls.IsCase do append(&out, "copy")
		for p in cls.Params do append(&out, p.Name)
		for f in cls.Fields do append(&out, f.Name)
		for m in cls.Methods do append(&out, m.Name)
		site := c.decl_sites[qtype]
		tkeys := make([dynamic]string, 0, c.arena)
		collect_all_traits_rec(c, site.pkg_id, site.file_imports, cls.Extends, &tkeys, site.filepath)
		for tq in tkeys {
			rt := c.traits[tq]
			for f in rt.decl.Fields do append(&out, f.Name)
			for m in rt.decl.Methods do append(&out, m.Name)
		}
	}
	if obj, is_obj := c.objects[qtype]; is_obj {
		for f in obj.Fields do append(&out, f.Name)
		for m in obj.Methods do append(&out, m.Name)
		site := c.decl_sites[qtype]
		tkeys := make([dynamic]string, 0, c.arena)
		collect_all_traits_rec(c, site.pkg_id, site.file_imports, obj.Extends, &tkeys, site.filepath)
		for tq in tkeys {
			rt := c.traits[tq]
			for f in rt.decl.Fields do append(&out, f.Name)
			for m in rt.decl.Methods do append(&out, m.Name)
		}
	}
	if en, is_en := c.enum_decls[qtype]; is_en {
		for f in en.Fields do append(&out, f.Name)
		for m in en.Methods do append(&out, m.Name)
		site := c.decl_sites[qtype]
		tkeys := make([dynamic]string, 0, c.arena)
		collect_all_traits_rec(c, site.pkg_id, site.file_imports, en.Extends, &tkeys, site.filepath)
		for tq in tkeys {
			rt := c.traits[tq]
			for f in rt.decl.Fields do append(&out, f.Name)
			for m in rt.decl.Methods do append(&out, m.Name)
		}
	}
	if rt, is_tr := c.traits[qtype]; is_tr {
		for f in rt.decl.Fields do append(&out, f.Name)
		for m in rt.decl.Methods do append(&out, m.Name)
		tkeys := make([dynamic]string, 0, c.arena)
		collect_all_traits_rec(c, rt.site.pkg_id, rt.site.file_imports, rt.decl.Extends, &tkeys, rt.site.filepath)
		for tq in tkeys {
			prt := c.traits[tq]
			for f in prt.decl.Fields do append(&out, f.Name)
			for m in prt.decl.Methods do append(&out, m.Name)
		}
	}
	return out[:]
}

@(private = "file")
report_unknown_enum_case :: proc(c: ^StCompiler, fs: ^FuncScope, qenum: string, display_name: string, member: string) {
	cands := make([dynamic]string, 0, c.arena)
	if emap, ok := c.enums[qenum]; ok {
		for k in emap do append(&cands, k)
	}
	if sug, has_sug := best_fuzzy_suggestion(member, cands[:]); has_sug {
		compile_error(fs.filepath, "Compile error: unknown case '%s' on enum '%s'; did you mean '%s'?", member, display_name, sug)
	} else {
		compile_error(fs.filepath, "Compile error: unknown case '%s' on enum '%s'", member, display_name)
	}
}

@(private = "file")
report_unknown_qtype_member :: proc(c: ^StCompiler, fs: ^FuncScope, qtype: string, member: string, is_call: bool) {
	disp := short_qtype_display(qtype)
	if !is_call {
		if md, _, ok_m := find_method_on_qtype(c, qtype, member); ok_m && md.HasParens {
			compile_error(fs.filepath, "Compile error: method '%s' on '%s' is declared with parentheses; call it as '.%s(...)'", member, disp, member)
			return
		}
	}
	kind_word := "method" if is_call else "member"
	cands := collect_qtype_member_names(c, qtype)
	if sug, has_sug := best_fuzzy_suggestion(member, cands); has_sug {
		compile_error(fs.filepath, "Compile error: unknown %s '%s' on '%s'; did you mean '%s'?", kind_word, member, disp, sug)
	} else {
		compile_error(fs.filepath, "Compile error: unknown %s '%s' on '%s'", kind_word, member, disp)
	}
}

@(private = "file")
report_unknown_stdlib_module_member :: proc(fs: ^FuncScope, mod_display: string, owner_btag: string, member: string, is_call: bool) {
	canon_mod := owner_btag
	if hash := strings.index_byte(owner_btag, '#'); hash > 0 {
		prefix := owner_btag[:hash]
		canon_mod = owner_btag[hash + 1:] if prefix == "IO" else prefix
	}
	cands := make([dynamic]string, 0, context.temp_allocator)
	for m in get_stdlib_module_members(canon_mod) {
		append(&cands, m.name)
	}
	kind_word := "method" if is_call else "member"
	if sug, has_sug := best_fuzzy_suggestion(member, cands[:]); has_sug {
		compile_error(fs.filepath, "Compile error: unknown %s '%s' on '%s'; did you mean '%s'?", kind_word, member, mod_display, sug)
	} else {
		compile_error(fs.filepath, "Compile error: unknown %s '%s' on '%s'", kind_word, member, mod_display)
	}
}

@(private = "file")
check_known_builtin_receiver_member :: proc(
	c: ^StCompiler,
	fs: ^FuncScope,
	recv_t: ^ast.StType,
	member: string,
	is_call: bool,
) -> bool {
	resolved := resolve_type_alias(c, fs.pkg_id, fs.file_imports, recv_t)
	if resolved == nil do return true

	switch x in resolved^ {
	case ast.StTupleType:
		if member == "toString" || member == "size" || member == "length" {
			return true
		}
		if !is_call && len(member) >= 2 && member[0] == '_' {
			idx := 0
			valid := true
			for i := 1; i < len(member); i += 1 {
				if member[i] < '0' || member[i] > '9' {
					valid = false
					break
				}
				idx = idx * 10 + int(member[i] - '0')
			}
			if valid {
				if idx >= 1 && idx <= len(x.ElemTypes) {
					return true
				}
				compile_error(
					fs.filepath,
					"Compile error: tuple field '%s' out of bounds on %d-tuple '%s' (valid fields: _1.._%d)",
					member, len(x.ElemTypes), format_st_type(resolved, c.arena), len(x.ElemTypes),
				)
				return false
			}
		}
		kind_word := "method" if is_call else "member"
		compile_error(fs.filepath, "Compile error: unknown %s '%s' on tuple type '%s'", kind_word, member, format_st_type(resolved, c.arena))
		return false

	case ast.StFuncType:
		if member == "toString" || (is_call && member == "apply") {
			return true
		}
		kind_word := "method" if is_call else "member"
		compile_error(fs.filepath, "Compile error: unknown %s '%s' on function type '%s'", kind_word, member, format_st_type(resolved, c.arena))
		return false

	case ast.StNamedType:
		if x.Name == "Any" || x.Name == "Nothing" || x.Name == "Null" || x.Name == "$error" || is_active_type_param(fs, x.Name) {
			return true
		}
		head := canonicalize_type_head(c, fs, x.Name)
		known_mem, is_builtin := is_known_builtin_instance_member(head, member)
		if !is_builtin || known_mem {
			return true
		}
		cands := make([dynamic]string, 0, context.temp_allocator)
		for m in get_stdlib_extra_instance_members(head) {
			append(&cands, m.name)
		}
		for m in get_stdlib_instance_members(head) {
			append(&cands, m.name)
		}
		disp := format_st_type(resolved, c.arena)
		kind_word := "method" if is_call else "member"
		if sug, has_sug := best_fuzzy_suggestion(member, cands[:]); has_sug {
			compile_error(fs.filepath, "Compile error: unknown %s '%s' on '%s'; did you mean '%s'?", kind_word, member, disp, sug)
		} else {
			compile_error(fs.filepath, "Compile error: unknown %s '%s' on '%s'", kind_word, member, disp)
		}
		return false
	}
	return true
}

is_stdlib_handle_expr :: proc(c: ^StCompiler, fs: ^FuncScope, expr: ^ast.StExpr) -> bool {
	if expr == nil do return false
	if id, is_id := expr^.(ast.StIdent); is_id && !is_shadowed(c, fs, id.Name) {
		if _, is_bh := resolve_stdlib_module_handle(fs, id.Name); is_bh {
			return true
		}
		if _, is_p := resolve_import_alias(c, fs, id.Name); is_p {
			return true
		}
	}
	return false
}

emit_extension_call :: proc(
	c: ^StCompiler,
	fs: ^FuncScope,
	ext: RegisteredExtensionMethod,
	recv_expr: ^ast.StExpr,
	args: []^ast.StExpr,
	arg_names: []string,
	type_args: []^ast.StType,
	at_tail: bool = false,
	arg_spreads: []bool = nil,
) {
	if ext.is_private && ext.site.pkg_id != fs.pkg_id {
		compile_error(fs.filepath, "Compile error: extension method '%s' is private to package '%s'", ext.method.Name, c.pkg_display[ext.site.pkg_id])
	}
	synth_md := c.top_funcs[ext.func_qkey]
	all_args := make([]^ast.StExpr, 1 + len(args), c.arena)
	all_args[0] = recv_expr
	for a, i in args {
		all_args[1 + i] = a
	}
	var_names: []string = nil
	if arg_names != nil {
		var_names = make([]string, 1 + len(arg_names), c.arena)
		for an, i in arg_names {
			var_names[1 + i] = an
		}
	}
	var_spreads: []bool = nil
	if arg_spreads != nil {
		var_spreads = make([]bool, 1 + len(arg_spreads), c.arena)
		for sp, i in arg_spreads {
			var_spreads[1 + i] = sp
		}
	}
	full_call := ast.StCall {
		Callee     = ast.box_st_expr(ast.StIdent{Name = synth_md.Name}, c.arena),
		TypeArgs   = type_args,
		Args       = all_args,
		ArgNames   = var_names,
		ArgSpreads = var_spreads,
	}
	if fs.tco.kind == .TopFunc && ext.func_qkey == fs.tco.target_qkey {
		if try_emit_self_tail_call(c, fs, full_call, at_tail) {
			return
		}
	}
	emit_resolved_args(c, fs, full_call, synth_md.Params, ext.site, synth_md.Name)
	st_emit_jump(c, .Call, ext.func_label)
}

infer_for_clause_elem_type :: proc(c: ^StCompiler, fs: ^FuncScope, src_t: ^ast.StType) -> ^ast.StType {
	if src_t == nil do return nil
	src_r := resolve_type_alias(c, fs.pkg_id, fs.file_imports, src_t)
	if src_r == nil do return nil
	if nt, is_nt := src_r^.(ast.StNamedType); is_nt {
		head := canonicalize_type_head(c, fs, nt.Name)
		switch head {
		case "Option", "List", "Seq", "Array", "ArrayBuffer", "Deque", "Set", "MutableSet", "Iterator", "Channel":
			if len(nt.TypeArgs) >= 1 do return nt.TypeArgs[0]
		case "Result":
			if len(nt.TypeArgs) >= 1 do return nt.TypeArgs[0]
		case "Map", "MutableMap":
			if len(nt.TypeArgs) == 2 {
				tup := new(ast.StType, c.arena)
				tup^ = ast.StTupleType{ElemTypes = nt.TypeArgs}
				return tup
			}
		case "Range", "Bytes":
			return make_named_type("Int", nil, c.arena)
		case "String":
			return make_named_type("Char", nil, c.arena)
		}
	}
	return nil
}

should_use_iterator_for_generator :: proc(c: ^StCompiler, fs: ^FuncScope, coll_t: ^ast.StType, expr: ^ast.StExpr) -> bool {
	if coll_t != nil {
		r := resolve_type_alias(c, fs.pkg_id, fs.file_imports, coll_t)
		if r != nil {
			if nt, is_nt := r^.(ast.StNamedType); is_nt {
				head := canonicalize_type_head(c, fs, nt.Name)
				switch head {
				case "Iterator", "Set", "MutableSet", "Map", "MutableMap", "Deque", "Option", "Channel":
					return true
				case "List", "Seq", "Array", "String", "ArrayBuffer", "Bytes", "Range":
					return false
				case:
					if _, _, has_it := find_method_on_qtype(c, head, "iterator"); has_it {
						return true
					}
					_, _, has_hn := find_method_on_qtype(c, head, "hasNext")
					_, _, has_nx := find_method_on_qtype(c, head, "next")
					if has_hn && has_nx {
						return true
					}
				}
			}
		}
	}
	qkey := infer_static_type_qkey(c, fs, coll_t, expr)
	if qkey != "" {
		if _, _, has_it := find_method_on_qtype(c, qkey, "iterator"); has_it {
			return true
		}
		_, _, has_hn := find_method_on_qtype(c, qkey, "hasNext")
		_, _, has_nx := find_method_on_qtype(c, qkey, "next")
		if has_hn && has_nx {
			return true
		}
	}
	return false
}

try_emit_monadic_for :: proc(c: ^StCompiler, fs: ^FuncScope, f: ast.StFor, discard_result: bool) -> bool {
	if len(f.Clauses) == 0 || f.Clauses[0].Kind != .Generator {
		return false
	}
	c0_t := infer_concrete_expr_type(c, fs, f.Clauses[0].Expr, false)
	chead := ""
	if c0_t != nil {
		c0_r := resolve_type_alias(c, fs.pkg_id, fs.file_imports, c0_t)
		if c0_r != nil {
			if cnt, is_cnt := c0_r^.(ast.StNamedType); is_cnt {
				chead = canonicalize_type_head(c, fs, cnt.Name)
			}
		}
	} else {
		chead = infer_static_type_qkey(c, fs, nil, f.Clauses[0].Expr)
	}
	if chead == "" do return false

	switch chead {
	case "Option":
		none_lbl := st_new_label(c)
		done_lbl := st_new_label(c)
		emit_monadic_option_clauses(c, fs, f.Clauses, 0, f.IsYield, discard_result, f.Body, none_lbl, done_lbl)
		st_emit_label(c, none_lbl)
		if f.IsYield && !discard_result {
			st_emit(c, .Push, types.data(i64(0), nil))
			st_emit(c, .MakeVariant, types.data("Option#None", c.arena))
		} else if !discard_result {
			st_emit(c, .Push, types.data(nil, nil))
		}
		st_emit_label(c, done_lbl)
		return true

	case "Result":
		err_slot := alloc_slot(fs)
		err_lbl := st_new_label(c)
		done_lbl := st_new_label(c)
		emit_monadic_result_clauses(c, fs, f.Clauses, 0, f.IsYield, discard_result, f.Body, err_slot, err_lbl, done_lbl)
		st_emit_label(c, err_lbl)
		if f.IsYield && !discard_result {
			st_emit(c, .LoadLocal, types.data(i64(err_slot), nil))
		} else if !discard_result {
			st_emit(c, .Push, types.data(nil, nil))
		}
		st_emit_label(c, done_lbl)
		return true

	case "Iterator":
		// Lazy `for ... yield` on `Iterator[T]` desugars to `.filter` / `.map` / `.flatMap`!
		// Non-yield `for x <- iter do ...` uses the in-place pull loop so `break`/`continue`/`?`/`return` work.
		if f.IsYield {
			desugared := desugar_monadic_for_expr(c, f.Clauses, 0, f.Body, true)
			scan_captured_vars_in_expr(desugared, &fs.captured_vars, c.arena)
			if discard_result {
				emit_st_void_expr(c, fs, desugared)
			} else {
				emit_st_expr(c, fs, desugared)
			}
			return true
		}
		return false

	case "List", "Seq", "Array", "Range", "ArrayBuffer", "Deque", "Set", "MutableSet", "Map", "MutableMap", "String", "Bytes":
		return false

	case:
		// User-defined monadic class / trait / enum (`map` + `flatMap` / `foreach`)
		if f.IsYield {
			_, _, has_map := find_method_on_qtype(c, chead, "map")
			if has_map {
				desugared := desugar_monadic_for_expr(c, f.Clauses, 0, f.Body, true)
				scan_captured_vars_in_expr(desugared, &fs.captured_vars, c.arena)
				if discard_result {
					emit_st_void_expr(c, fs, desugared)
				} else {
					emit_st_expr(c, fs, desugared)
				}
				return true
			}
		} else {
			_, _, has_it := find_method_on_qtype(c, chead, "iterator")
			_, _, has_fe := find_method_on_qtype(c, chead, "foreach")
			if !has_it && has_fe {
				desugared := desugar_monadic_for_expr(c, f.Clauses, 0, f.Body, false)
				scan_captured_vars_in_expr(desugared, &fs.captured_vars, c.arena)
				if discard_result {
					emit_st_void_expr(c, fs, desugared)
				} else {
					emit_st_expr(c, fs, desugared)
				}
				return true
			}
		}
	}
	return false
}

emit_monadic_option_clauses :: proc(
	c: ^StCompiler,
	fs: ^FuncScope,
	clauses: []ast.StForClause,
	idx: int,
	is_yield: bool,
	discard_result: bool,
	body: ^ast.StExpr,
	none_lbl: string,
	done_lbl: string,
) {
	if idx >= len(clauses) {
		if is_yield && !discard_result {
			emit_st_expr(c, fs, body)
			st_emit(c, .Push, types.data(i64(1), nil))
			st_emit(c, .MakeVariant, types.data("Option#Some", c.arena))
		} else {
			emit_st_void_expr(c, fs, body)
			if !discard_result {
				st_emit(c, .Push, types.data(nil, nil))
			}
		}
		st_emit_jump(c, .Jump, done_lbl)
		return
	}

	cl := clauses[idx]
	switch cl.Kind {
	case .Guard:
		emit_st_expr(c, fs, cl.Expr)
		st_emit_jump(c, .JumpIfNot, none_lbl)
		emit_monadic_option_clauses(c, fs, clauses, idx + 1, is_yield, discard_result, body, none_lbl, done_lbl)

	case .ValBind:
		push_block_scope(fs, c.arena)
		inferred_vt := infer_concrete_expr_type(c, fs, cl.Expr, false)
		vt := resolve_for_clause_bind_type(c, fs, cl, inferred_vt, true)
		if cl.Pattern != nil {
			vslot := alloc_slot(fs)
			emit_st_expr(c, fs, cl.Expr)
			st_emit(c, .StoreLocal, types.data(i64(vslot), nil))
			emit_pattern_match(c, fs, cl.Pattern^, vslot, none_lbl, false)
		} else {
			boxed := fs.captured_vars[cl.VarName]
			vq := infer_static_type_qkey(c, fs, vt, cl.Expr)
			emit_st_expr(c, fs, cl.Expr)
			if boxed do st_emit(c, .MakeCell, nil)
			slot := bind_local(fs, cl.VarName, false, boxed, vq, vt)
			st_emit(c, .StoreLocal, types.data(i64(slot), nil))
		}
		emit_monadic_option_clauses(c, fs, clauses, idx + 1, is_yield, discard_result, body, none_lbl, done_lbl)
		pop_block_scope(fs)

	case .Generator:
		push_block_scope(fs, c.arena)
		opt_t := infer_concrete_expr_type(c, fs, cl.Expr, false)
		elem_t := resolve_for_clause_bind_type(c, fs, cl, infer_for_clause_elem_type(c, fs, opt_t), true)
		elem_q := infer_static_type_qkey(c, fs, elem_t, nil)

		opt_slot := alloc_slot(fs)
		elem_slot := alloc_slot(fs)
		emit_st_expr(c, fs, cl.Expr)
		st_emit(c, .StoreLocal, types.data(i64(opt_slot), nil))

		st_emit(c, .LoadLocal, types.data(i64(opt_slot), nil))
		st_emit(c, .MatchTag, types.data("Option#Some", c.arena))
		st_emit_jump(c, .JumpIfNot, none_lbl)

		st_emit(c, .LoadLocal, types.data(i64(opt_slot), nil))
		st_emit(c, .GetVariantField, types.data(i64(0), nil))
		st_emit(c, .StoreLocal, types.data(i64(elem_slot), nil))

		if cl.Pattern != nil {
			emit_pattern_match(c, fs, cl.Pattern^, elem_slot, none_lbl, false)
		} else {
			boxed := fs.captured_vars[cl.VarName]
			var_slot := bind_local(fs, cl.VarName, false, boxed, elem_q, elem_t)
			st_emit(c, .LoadLocal, types.data(i64(elem_slot), nil))
			if boxed do st_emit(c, .MakeCell, nil)
			st_emit(c, .StoreLocal, types.data(i64(var_slot), nil))
		}
		emit_monadic_option_clauses(c, fs, clauses, idx + 1, is_yield, discard_result, body, none_lbl, done_lbl)
		pop_block_scope(fs)
	}
}

emit_monadic_result_clauses :: proc(
	c: ^StCompiler,
	fs: ^FuncScope,
	clauses: []ast.StForClause,
	idx: int,
	is_yield: bool,
	discard_result: bool,
	body: ^ast.StExpr,
	err_slot: int,
	err_lbl: string,
	done_lbl: string,
) {
	if idx >= len(clauses) {
		if is_yield && !discard_result {
			emit_st_expr(c, fs, body)
			st_emit(c, .Push, types.data(i64(1), nil))
			st_emit(c, .MakeVariant, types.data("Result#Ok", c.arena))
		} else {
			emit_st_void_expr(c, fs, body)
			if !discard_result {
				st_emit(c, .Push, types.data(nil, nil))
			}
		}
		st_emit_jump(c, .Jump, done_lbl)
		return
	}

	cl := clauses[idx]
	switch cl.Kind {
	case .Guard:
		guard_ok_lbl := st_new_label(c)
		emit_st_expr(c, fs, cl.Expr)
		st_emit_jump(c, .JumpIf, guard_ok_lbl)
		st_emit(c, .Push, types.data("Predicate does not hold in Result for-comprehension", c.arena))
		st_emit(c, .Push, types.data(i64(1), nil))
		st_emit(c, .MakeVariant, types.data("Result#Err", c.arena))
		st_emit(c, .StoreLocal, types.data(i64(err_slot), nil))
		st_emit_jump(c, .Jump, err_lbl)
		st_emit_label(c, guard_ok_lbl)
		emit_monadic_result_clauses(c, fs, clauses, idx + 1, is_yield, discard_result, body, err_slot, err_lbl, done_lbl)

	case .ValBind:
		push_block_scope(fs, c.arena)
		inferred_vt := infer_concrete_expr_type(c, fs, cl.Expr, false)
		vt := resolve_for_clause_bind_type(c, fs, cl, inferred_vt, true)
		if cl.Pattern != nil {
			vslot := alloc_slot(fs)
			pat_fail_lbl := st_new_label(c)
			pat_ok_lbl := st_new_label(c)
			emit_st_expr(c, fs, cl.Expr)
			st_emit(c, .StoreLocal, types.data(i64(vslot), nil))
			emit_pattern_match(c, fs, cl.Pattern^, vslot, pat_fail_lbl, false)
			st_emit_jump(c, .Jump, pat_ok_lbl)
			st_emit_label(c, pat_fail_lbl)
			st_emit(c, .Push, types.data("Pattern match failed in Result for-comprehension", c.arena))
			st_emit(c, .Push, types.data(i64(1), nil))
			st_emit(c, .MakeVariant, types.data("Result#Err", c.arena))
			st_emit(c, .StoreLocal, types.data(i64(err_slot), nil))
			st_emit_jump(c, .Jump, err_lbl)
			st_emit_label(c, pat_ok_lbl)
		} else {
			boxed := fs.captured_vars[cl.VarName]
			vq := infer_static_type_qkey(c, fs, vt, cl.Expr)
			emit_st_expr(c, fs, cl.Expr)
			if boxed do st_emit(c, .MakeCell, nil)
			slot := bind_local(fs, cl.VarName, false, boxed, vq, vt)
			st_emit(c, .StoreLocal, types.data(i64(slot), nil))
		}
		emit_monadic_result_clauses(c, fs, clauses, idx + 1, is_yield, discard_result, body, err_slot, err_lbl, done_lbl)
		pop_block_scope(fs)

	case .Generator:
		push_block_scope(fs, c.arena)
		res_t := infer_concrete_expr_type(c, fs, cl.Expr, false)
		elem_t := resolve_for_clause_bind_type(c, fs, cl, infer_for_clause_elem_type(c, fs, res_t), true)
		elem_q := infer_static_type_qkey(c, fs, elem_t, nil)

		res_slot := alloc_slot(fs)
		elem_slot := alloc_slot(fs)
		ok_lbl := st_new_label(c)

		emit_st_expr(c, fs, cl.Expr)
		st_emit(c, .StoreLocal, types.data(i64(res_slot), nil))

		st_emit(c, .LoadLocal, types.data(i64(res_slot), nil))
		st_emit(c, .MatchTag, types.data("Result#Ok", c.arena))
		st_emit_jump(c, .JumpIf, ok_lbl)

		st_emit(c, .LoadLocal, types.data(i64(res_slot), nil))
		st_emit(c, .StoreLocal, types.data(i64(err_slot), nil))
		st_emit_jump(c, .Jump, err_lbl)

		st_emit_label(c, ok_lbl)
		st_emit(c, .LoadLocal, types.data(i64(res_slot), nil))
		st_emit(c, .GetVariantField, types.data(i64(0), nil))
		st_emit(c, .StoreLocal, types.data(i64(elem_slot), nil))

		if cl.Pattern != nil {
			pat_fail_lbl := st_new_label(c)
			pat_ok_lbl := st_new_label(c)
			emit_pattern_match(c, fs, cl.Pattern^, elem_slot, pat_fail_lbl, false)
			st_emit_jump(c, .Jump, pat_ok_lbl)
			st_emit_label(c, pat_fail_lbl)
			st_emit(c, .Push, types.data("Pattern match failed in Result for-comprehension", c.arena))
			st_emit(c, .Push, types.data(i64(1), nil))
			st_emit(c, .MakeVariant, types.data("Result#Err", c.arena))
			st_emit(c, .StoreLocal, types.data(i64(err_slot), nil))
			st_emit_jump(c, .Jump, err_lbl)
			st_emit_label(c, pat_ok_lbl)
		} else {
			boxed := fs.captured_vars[cl.VarName]
			var_slot := bind_local(fs, cl.VarName, false, boxed, elem_q, elem_t)
			st_emit(c, .LoadLocal, types.data(i64(elem_slot), nil))
			if boxed do st_emit(c, .MakeCell, nil)
			st_emit(c, .StoreLocal, types.data(i64(var_slot), nil))
		}
		emit_monadic_result_clauses(c, fs, clauses, idx + 1, is_yield, discard_result, body, err_slot, err_lbl, done_lbl)
		pop_block_scope(fs)
	}
}

wrap_for_lambda_body :: proc(
	arena: mem.Allocator,
	pat: ^ast.StPattern,
	param_name: string,
	val_binds: []ast.StForClause,
	inner_expr: ^ast.StExpr,
) -> ^ast.StExpr {
	core_expr := inner_expr
	if len(val_binds) > 0 {
		stmts := make([dynamic]ast.StStmt, 0, len(val_binds) + 1, arena)
		for vb in val_binds {
			append(&stmts, ast.StValVarStmt{
				Name    = vb.VarName,
				Pattern = vb.Pattern,
				IsVar   = false,
				Type    = vb.Type,
				Init    = vb.Expr,
			})
		}
		append(&stmts, ast.StExprStmt{Expr = inner_expr})
		core_expr = ast.box_st_expr(ast.StBlock{Stmts = stmts[:]}, arena)
	}
	if pat == nil {
		return core_expr
	}
	cases := make([]ast.StMatchCase, 1, arena)
	cases[0] = ast.StMatchCase{Pattern = pat^, Body = core_expr}
	return ast.box_st_expr(ast.StMatch{
		Scrutinee = ast.box_st_expr(ast.StIdent{Name = param_name}, arena),
		Cases     = cases,
	}, arena)
}

desugar_monadic_for_expr :: proc(
	c: ^StCompiler,
	clauses: []ast.StForClause,
	idx: int,
	body: ^ast.StExpr,
	is_yield: bool,
) -> ^ast.StExpr {
	arena := c.arena
	make_param_slice :: proc(name: string, a: mem.Allocator) -> []string {
		s := make([]string, 1, a)
		s[0] = name
		return s
	}
	make_ptype_slice :: proc(pt: ^ast.StType, a: mem.Allocator) -> []^ast.StType {
		if pt == nil do return nil
		s := make([]^ast.StType, 1, a)
		s[0] = pt
		return s
	}
	make_arg_slice :: proc(arg: ^ast.StExpr, a: mem.Allocator) -> []^ast.StExpr {
		s := make([]^ast.StExpr, 1, a)
		s[0] = arg
		return s
	}

	cl := clauses[idx]
	param_ptypes := make_ptype_slice(cl.Type, arena)
	param_name := cl.VarName
	if cl.Pattern != nil || param_name == "" || param_name == "_" {
		param_name = fmt.aprintf("__for_p_%d", idx, allocator = arena)
	}

	cur_src := cl.Expr
	// 1. If generator uses a refutable pattern (`case (a, b) <- iter` / `Some(x) <- iter`), filter non-matching items first
	if cl.Pattern != nil && !is_trivial_wildcard_pat(cl.Pattern^) {
		cases := make([]ast.StMatchCase, 2, arena)
		cases[0] = ast.StMatchCase{
			Pattern = cl.Pattern^,
			Body    = ast.box_st_expr(ast.StBoolLit{Value = true}, arena),
		}
		cases[1] = ast.StMatchCase{
			Pattern = ast.StWildcardPattern{Name = "_"},
			Body    = ast.box_st_expr(ast.StBoolLit{Value = false}, arena),
		}
		pat_pred := ast.box_st_expr(ast.StLambda{
			Params = make_param_slice(param_name, arena),
			Body   = ast.box_st_expr(ast.StMatch{
				Scrutinee = ast.box_st_expr(ast.StIdent{Name = param_name}, arena),
				Cases     = cases,
			}, arena),
		}, arena)
		cur_src = ast.box_st_expr(ast.StCall{
			Callee = ast.box_st_expr(ast.StMember{Object = cur_src, Member = "filter"}, arena),
			Args   = make_arg_slice(pat_pred, arena),
		}, arena)
	}

	// 2. Collect contiguous `.ValBind` and `.Guard` clauses following this generator
	val_binds := make([dynamic]ast.StForClause, 0, arena)
	k := idx + 1
	for k < len(clauses) && clauses[k].Kind != .Generator {
		if clauses[k].Kind == .ValBind {
			append(&val_binds, clauses[k])
		} else if clauses[k].Kind == .Guard {
			vb_snap := make([]ast.StForClause, len(val_binds), arena)
			copy(vb_snap, val_binds[:])
			guard_body := wrap_for_lambda_body(arena, cl.Pattern, param_name, vb_snap, clauses[k].Expr)
			guard_lam := ast.box_st_expr(ast.StLambda{
				Params     = make_param_slice(param_name, arena),
				ParamTypes = param_ptypes,
				Body       = guard_body,
			}, arena)
			cur_src = ast.box_st_expr(ast.StCall{
				Callee = ast.box_st_expr(ast.StMember{Object = cur_src, Member = "filter"}, arena),
				Args   = make_arg_slice(guard_lam, arena),
			}, arena)
		}
		k += 1
	}

	// 3. Final `.map` / `.foreach` if no further generators remain, otherwise `.flatMap`
	if k >= len(clauses) {
		end_body := wrap_for_lambda_body(arena, cl.Pattern, param_name, val_binds[:], body)
		end_lam := ast.box_st_expr(ast.StLambda{
			Params     = make_param_slice(param_name, arena),
			ParamTypes = param_ptypes,
			Body       = end_body,
		}, arena)
		mname := "map" if is_yield else "foreach"
		return ast.box_st_expr(ast.StCall{
			Callee = ast.box_st_expr(ast.StMember{Object = cur_src, Member = mname}, arena),
			Args   = make_arg_slice(end_lam, arena),
		}, arena)
	}

	next_expr := desugar_monadic_for_expr(c, clauses, k, body, is_yield)
	fm_body := wrap_for_lambda_body(arena, cl.Pattern, param_name, val_binds[:], next_expr)
	fm_lam := ast.box_st_expr(ast.StLambda{
		Params     = make_param_slice(param_name, arena),
		ParamTypes = param_ptypes,
		Body       = fm_body,
	}, arena)
	return ast.box_st_expr(ast.StCall{
		Callee = ast.box_st_expr(ast.StMember{Object = cur_src, Member = "flatMap"}, arena),
		Args   = make_arg_slice(fm_lam, arena),
	}, arena)
}
