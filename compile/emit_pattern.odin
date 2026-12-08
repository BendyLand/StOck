package compile

import "core:fmt"
import "core:strings"

import "../ast"
import "../types"

// ============================================================================
// Deep Recursive Pattern Matching Compilation
// ============================================================================

is_trivial_wildcard_pat :: proc(pat: ast.StPattern) -> bool {
	if wp, is_wp := pat.(ast.StWildcardPattern); is_wp {
		return (wp.Name == "_" || wp.Name == "") && wp.TypeFilter == nil
	}
	return false
}

bind_pattern_var :: proc(c: ^StCompiler, fs: ^FuncScope, name: string, val_slot: int, is_var: bool, type_qkey: string = "") {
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
	bslot := bind_local(fs, name, is_var, boxed, type_qkey)
	st_emit(c, .LoadLocal, types.data(i64(val_slot), nil))
	if boxed {
		st_emit(c, .MakeCell, nil)
	}
	st_emit(c, .StoreLocal, types.data(i64(bslot), nil))
}

resolve_variant_pattern_target :: proc(
	c: ^StCompiler,
	fs: ^FuncScope,
	pat: ast.StVariantPattern,
) -> (match_tag: string, case_cls: ast.StClassDecl, is_case_cls: bool, is_const_val: bool) {
	if pat.EnumName != "" {
		// 1. `pkg.Enum.Case`
		if dot := strings.last_index_byte(pat.EnumName, '.'); dot > 0 {
			pkg_alias := pat.EnumName[:dot]
			enum_name := pat.EnumName[dot + 1:]
			if tpkg, is_p := resolve_import_alias(c, fs, pkg_alias); is_p {
				qen := pkg_qual(tpkg, enum_name, c.arena)
				if _, ok := c.enums[qen]; ok {
					return fmt.aprintf("%s#%s", qen, pat.TagName, allocator = c.arena), ast.StClassDecl{}, false, false
				}
			}
		}
		// 2. `pkg.CaseClass` or `pkg.CONST`
		if tpkg, is_p := resolve_import_alias(c, fs, pat.EnumName); is_p {
			q := pkg_qual(tpkg, pat.TagName, c.arena)
			if cls, ok := c.classes[q]; ok {
				return q, cls, true, false
			}
			if !pat.HasParens {
				if _, is_tv := c.top_vars[q]; is_tv {
					return "", ast.StClassDecl{}, false, true
				}
			}
		}
		// 3. `Enum.Case` or `Obj.CONST`
		if qen, _, is_en := resolve_pkg_enum(c, fs, pat.EnumName); is_en {
			return fmt.aprintf("%s#%s", qen, pat.TagName, allocator = c.arena), ast.StClassDecl{}, false, false
		}
		if pat.EnumName == "Option" && (pat.TagName == "Some" || pat.TagName == "None") {
			return fmt.aprintf("Option#%s", pat.TagName, allocator = c.arena), ast.StClassDecl{}, false, false
		}
		if pat.EnumName == "Result" && (pat.TagName == "Ok" || pat.TagName == "Err") {
			return fmt.aprintf("Result#%s", pat.TagName, allocator = c.arena), ast.StClassDecl{}, false, false
		}
		if pat.EnumName == "IoError" || pat.EnumName == "NetError" || pat.EnumName == "SeekFrom" {
			return fmt.aprintf("%s#%s", pat.EnumName, pat.TagName, allocator = c.arena), ast.StClassDecl{}, false, false
		}
		if !pat.HasParens {
			if _, is_obj := resolve_pkg_object(c, fs, pat.EnumName); is_obj {
				return "", ast.StClassDecl{}, false, true
			}
		}
		return pat.TagName, ast.StClassDecl{}, false, false
	}

	// Unqualified `Tag(...)` or `Tag`
	if qcls, is_cls := resolve_pkg_class(c, fs, pat.TagName); is_cls {
		return qcls, c.classes[qcls], true, false
	}
	if qen, _, is_ec := resolve_imported_enum_case(c, fs, pat.TagName); is_ec {
		return fmt.aprintf("%s#%s", qen, pat.TagName, allocator = c.arena), ast.StClassDecl{}, false, false
	}
	if pat.TagName == "Some" || pat.TagName == "None" || pat.TagName == "Ok" || pat.TagName == "Err" {
		return pat.TagName, ast.StClassDecl{}, false, false
	}
	if !pat.HasParens {
		// Check if any enum in scope owns this 0-arg case tag; if not, check if it's a `val` constant!
		any_enum_case := false
		for _, emap in c.enums {
			if _, has_c := emap[pat.TagName]; has_c {
				any_enum_case = true
				break
			}
		}
		if !any_enum_case {
			if _, ok_l := lookup_local(fs, pat.TagName); ok_l {
				return "", ast.StClassDecl{}, false, true
			}
			if _, _, ok_v := resolve_pkg_var(c, fs, pat.TagName); ok_v {
				return "", ast.StClassDecl{}, false, true
			}
		}
	}
	return pat.TagName, ast.StClassDecl{}, false, false
}

emit_pattern_match :: proc(
	c: ^StCompiler,
	fs: ^FuncScope,
	pat: ast.StPattern,
	val_slot: int,
	fail_lbl: string,
	bind_as_var: bool,
) {
	switch p in pat {
	case ast.StWildcardPattern:
		inferred_tq := ""
		if p.TypeFilter != nil {
			desc := resolve_is_type_descriptor(c, fs, p.TypeFilter)
			st_emit(c, .LoadLocal, types.data(i64(val_slot), nil))
			st_emit(c, .IsType, types.data(desc, c.arena))
			st_emit_jump(c, .JumpIfNot, fail_lbl)
			inferred_tq = infer_static_type_qkey(c, fs, p.TypeFilter, nil)
		}
		bind_pattern_var(c, fs, p.Name, val_slot, bind_as_var, inferred_tq)

	case ast.StLitPattern:
		st_emit(c, .LoadLocal, types.data(i64(val_slot), nil))
		emit_st_expr(c, fs, p.Lit)
		st_emit(c, .Eq, nil)
		st_emit_jump(c, .JumpIfNot, fail_lbl)

	case ast.StTuplePattern:
		st_emit(c, .LoadLocal, types.data(i64(val_slot), nil))
		st_emit(c, .MatchTuple, types.data(i64(len(p.Elems)), nil))
		st_emit_jump(c, .JumpIfNot, fail_lbl)
		for sub, idx in p.Elems {
			if is_trivial_wildcard_pat(sub) do continue
			elem_slot := alloc_slot(fs)
			st_emit(c, .LoadLocal, types.data(i64(val_slot), nil))
			st_emit(c, .GetVariantField, types.data(i64(idx), nil))
			st_emit(c, .StoreLocal, types.data(i64(elem_slot), nil))
			emit_pattern_match(c, fs, sub, elem_slot, fail_lbl, bind_as_var)
		}

	case ast.StConsPattern:
		st_emit(c, .LoadLocal, types.data(i64(val_slot), nil))
		st_emit(c, .MatchListMinLen, types.data(i64(1), nil))
		st_emit_jump(c, .JumpIfNot, fail_lbl)
		if !is_trivial_wildcard_pat(p.Head^) {
			h_slot := alloc_slot(fs)
			st_emit(c, .LoadLocal, types.data(i64(val_slot), nil))
			st_emit(c, .GetMember, types.data("head", c.arena))
			st_emit(c, .StoreLocal, types.data(i64(h_slot), nil))
			emit_pattern_match(c, fs, p.Head^, h_slot, fail_lbl, bind_as_var)
		}
		if !is_trivial_wildcard_pat(p.Tail^) {
			t_slot := alloc_slot(fs)
			st_emit(c, .LoadLocal, types.data(i64(val_slot), nil))
			st_emit(c, .GetMember, types.data("tail", c.arena))
			st_emit(c, .StoreLocal, types.data(i64(t_slot), nil))
			emit_pattern_match(c, fs, p.Tail^, t_slot, fail_lbl, bind_as_var)
		}

	case ast.StListPattern:
		st_emit(c, .LoadLocal, types.data(i64(val_slot), nil))
		st_emit(c, .MatchListExact, types.data(i64(len(p.Elems)), nil))
		st_emit_jump(c, .JumpIfNot, fail_lbl)
		for sub, idx in p.Elems {
			if is_trivial_wildcard_pat(sub) do continue
			el_slot := alloc_slot(fs)
			st_emit(c, .LoadLocal, types.data(i64(val_slot), nil))
			st_emit(c, .Push, types.data(i64(idx), nil))
			st_emit(c, .GetIndex, nil)
			st_emit(c, .StoreLocal, types.data(i64(el_slot), nil))
			emit_pattern_match(c, fs, sub, el_slot, fail_lbl, bind_as_var)
		}

	case ast.StOrPattern:
		// Pre-allocate shared slots for any variable bound inside either side of `|`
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
		emit_pattern_match(c, fs, p.Left^, val_slot, try_right_lbl, bind_as_var)
		st_emit_jump(c, .Jump, or_ok_lbl)
		st_emit_label(c, try_right_lbl)
		emit_pattern_match(c, fs, p.Right^, val_slot, fail_lbl, bind_as_var)
		st_emit_label(c, or_ok_lbl)

	case ast.StVariantPattern:
		validate_variant_pattern(c, fs, p)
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
			if is_case_cls && bidx < len(case_cls.Params) {
				st_emit(c, .GetMember, types.data(case_cls.Params[bidx].Name, c.arena))
			} else {
				st_emit(c, .GetVariantField, types.data(i64(bidx), nil))
			}
			st_emit(c, .StoreLocal, types.data(i64(f_slot), nil))
			emit_pattern_match(c, fs, sub, f_slot, fail_lbl, bind_as_var)
		}
	}
}

emit_match :: proc(c: ^StCompiler, fs: ^FuncScope, m: ast.StMatch) {
	check_match_exhaustiveness(c, fs, m)
	scrut_slot := alloc_slot(fs)
	emit_st_expr(c, fs, m.Scrutinee)
	st_emit(c, .StoreLocal, types.data(i64(scrut_slot), nil))

	end_lbl := st_new_label(c)
	for mc in m.Cases {
		next_lbl := st_new_label(c)
		push_block_scope(fs, c.arena)

		saved_pos := current_src_pos
		if mc.Pos.line > 0 do current_src_pos = mc.Pos
		emit_pattern_match(c, fs, mc.Pattern, scrut_slot, next_lbl, false)
		current_src_pos = saved_pos
		if mc.Guard != nil {
			emit_st_expr(c, fs, mc.Guard)
			st_emit_jump(c, .JumpIfNot, next_lbl)
		}
		emit_st_expr(c, fs, mc.Body)
		st_emit_jump(c, .Jump, end_lbl)

		pop_block_scope(fs)
		st_emit_label(c, next_lbl)
	}
	st_emit(c, .Push, types.data(false, nil))
	st_emit(c, .Assert, types.data("MatchError: no pattern matched value", c.arena))
	st_emit(c, .Push, types.data(nil, nil))
	st_emit_label(c, end_lbl)
}
