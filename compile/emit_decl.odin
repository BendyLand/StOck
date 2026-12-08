package compile

import "core:fmt"
import "core:mem"
import "core:slice"
import "core:strings"

import "../ast"
import "../types"

// ============================================================================
// Trait Resolution, Default Method & Field Inheritance
// ============================================================================

collect_all_traits_rec :: proc(
	c: ^StCompiler,
	pkg_id: string,
	file_imports: ^FileImports,
	extends_list: []string,
	out: ^[dynamic]string,
	filepath: string,
) {
	for raw_parent in extends_list {
		qtr, ok := resolve_pkg_trait(c, pkg_id, file_imports, raw_parent)
		if !ok {
			compile_error(filepath, "Compile error: unknown parent trait '%s'", raw_parent)
			continue
		}
		if !slice.contains(out[:], qtr) {
			rt := c.traits[qtr]
			collect_all_traits_rec(c, rt.site.pkg_id, rt.site.file_imports, rt.decl.Extends, out, rt.site.filepath)
			append(out, qtr)
		}
	}
}

InheritedField :: struct {
	field: ast.StFieldDecl,
	site:  DeclSiteInfo,
}

collect_inherited_trait_fields :: proc(
	c: ^StCompiler,
	pkg_id: string,
	file_imports: ^FileImports,
	extends_list: []string,
	own_fields: []ast.StFieldDecl,
	own_params: []ast.StParam = nil,
	filepath: string = "<input>",
) -> []InheritedField {
	if len(extends_list) == 0 do return nil
	trait_qkeys := make([dynamic]string, 0, c.arena)
	collect_all_traits_rec(c, pkg_id, file_imports, extends_list, &trait_qkeys, filepath)

	defined := make(map[string]bool, allocator = c.arena)
	for p in own_params do defined[p.Name] = true
	for f in own_fields do defined[f.Name] = true

	result := make([dynamic]InheritedField, 0, c.arena)
	for qtr in trait_qkeys {
		rt := c.traits[qtr]
		for tf in rt.decl.Fields {
			if tf.Init != nil && !defined[tf.Name] {
				defined[tf.Name] = true
				append(&result, InheritedField{field = tf, site = rt.site})
			}
		}
	}
	return result[:]
}

emit_trait_inheritance_for_owner :: proc(
	c: ^StCompiler,
	owner_type: string,
	enclosing_class: string,
	enclosing_object: string,
	enclosing_enum: string,
	extends_list: []string,
	own_methods: []ast.StMethodDecl,
	own_fields: []ast.StFieldDecl,
	own_params: []ast.StParam,
	pkg_id: string,
	filepath: string,
	file_imports: ^FileImports,
) {
	if len(extends_list) == 0 do return

	trait_qkeys := make([dynamic]string, 0, c.arena)
	collect_all_traits_rec(c, pkg_id, file_imports, extends_list, &trait_qkeys, filepath)

	// Emit zero-cost `$impl$<owner_type>$<qtrait>` labels so `IsType` (`case d: Trait =>`) works at runtime!
	for qtr in trait_qkeys {
		impl_lbl := fmt.aprintf("$impl$%s$%s", owner_type, qtr, allocator = c.arena)
		st_emit_label(c, impl_lbl)
	}

	implemented := make(map[string]bool, allocator = c.arena)
	for p in own_params {
		if p.IsVal || p.IsVar {
			implemented[p.Name] = true
		}
	}
	for f in own_fields {
		implemented[f.Name] = true
	}
	for m in own_methods {
		implemented[m.Name] = true
	}

	// Emit concrete default trait methods (iterating from most-specific trait to base trait)
	for idx := len(trait_qkeys) - 1; idx >= 0; idx -= 1 {
		qtr := trait_qkeys[idx]
		rt := c.traits[qtr]
		for tm in rt.decl.Methods {
			if tm.Body != nil && !implemented[tm.Name] {
				implemented[tm.Name] = true
				emit_member_method(
					c,
					owner_type,
					enclosing_class,
					enclosing_object,
					enclosing_enum,
					tm,
					rt.site.pkg_id,
					rt.site.filepath,
					rt.site.file_imports,
					rt.decl.TypeParams,
				)
			}
		}
		for tf in rt.decl.Fields {
			if tf.Init != nil {
				implemented[tf.Name] = true
			}
		}
	}

	// Verify all abstract trait methods and fields are implemented!
	for qtr in trait_qkeys {
		rt := c.traits[qtr]
		for tm in rt.decl.Methods {
			if tm.Body == nil && !implemented[tm.Name] {
				compile_error(
					filepath,
					"Compile error: '%s' must implement abstract method '%s' from trait '%s'",
					owner_type, tm.Name, rt.decl.Name,
				)
			}
		}
	}
}

// ============================================================================
// Classes, Case Classes, Objects, Enums, Methods, and Lambdas
// ============================================================================

ctor_body_delegates_to_this :: proc(body: ^ast.StExpr) -> bool {
	if body == nil do return false
	#partial switch e in body^ {
	case ast.StCall:
		if id, is_id := e.Callee^.(ast.StIdent); is_id && id.Name == "this" {
			return true
		}
	case ast.StBlock:
		if len(e.Stmts) > 0 {
			if es, is_es := e.Stmts[0].(ast.StExprStmt); is_es && es.Expr != nil {
				if call, is_call := es.Expr^.(ast.StCall); is_call {
					if id, is_id := call.Callee^.(ast.StIdent); is_id && id.Name == "this" {
						return true
					}
				}
			}
		}
	}
	return false
}

emit_ctor_allocator_stub :: proc(c: ^StCompiler, qclass: string, arity: int) {
	ctor_lbl := fmt.aprintf("ctor$%s:%d", qclass, arity, allocator = c.arena)
	init_lbl := fmt.aprintf("init$%s:%d", qclass, arity, allocator = c.arena)
	st_emit_label(c, ctor_lbl)

	for i := arity; i >= 1; i -= 1 {
		st_emit(c, .StoreLocal, types.data(i64(i), nil))
	}
	st_emit(c, .MakeStruct, types.data(qclass, c.arena))
	st_emit(c, .StoreLocal, types.data(i64(0), nil))

	st_emit(c, .LoadLocal, types.data(i64(0), nil))
	for i in 1 ..= arity {
		st_emit(c, .LoadLocal, types.data(i64(i), nil))
	}
	st_emit_jump(c, .Call, init_lbl)
	st_emit(c, .Return, nil)
}

emit_class_field_inits :: proc(
	c: ^StCompiler,
	cls: ast.StClassDecl,
	fs: ^FuncScope,
	this_slot: int,
	inherited_fields: []InheritedField,
) {
	for inf in inherited_fields {
		inf_fs := make_func_scope(c.arena, inf.site.pkg_id, inf.site.filepath, inf.site.file_imports, fs.enclosing_class, "", "", true)
		inf_this := bind_local(&inf_fs, "this", false, false)
		st_emit(c, .LoadLocal, types.data(i64(this_slot), nil))
		st_emit(c, .StoreLocal, types.data(i64(inf_this), nil))
		inf_fs.next_slot = max(inf_fs.next_slot, fs.next_slot)
		scan_captured_vars_in_expr(inf.field.Init, &inf_fs.captured_vars, c.arena)

		st_emit(c, .LoadLocal, types.data(i64(this_slot), nil))
		st_emit(c, .Push, types.data(inf.field.Name, c.arena))
		emit_st_expr(c, &inf_fs, inf.field.Init)
		st_emit(c, .SetField, nil)
		fs.next_slot = max(fs.next_slot, inf_fs.next_slot)
	}

	for f in cls.Fields {
		st_emit(c, .LoadLocal, types.data(i64(this_slot), nil))
		st_emit(c, .Push, types.data(f.Name, c.arena))
		if f.Init != nil {
			scan_captured_vars_in_expr(f.Init, &fs.captured_vars, c.arena)
			emit_st_expr(c, fs, f.Init)
		} else {
			resolved_t := resolve_type_alias(c, fs.pkg_id, fs.file_imports, f.Type)
			st_emit(c, .Push, default_data_for_type(resolved_t, c.arena))
		}
		st_emit(c, .SetField, nil)
	}
}

build_case_fields_csv :: proc(params: []ast.StParam, arena: mem.Allocator) -> string {
	if len(params) == 0 do return ""
	b := strings.builder_make(arena)
	for p, idx in params {
		if idx > 0 {
			strings.write_byte(&b, ',')
		}
		strings.write_string(&b, p.Name)
	}
	return strings.to_string(b)
}

emit_class :: proc(
	c: ^StCompiler,
	qclass: string,
	cls: ast.StClassDecl,
	pkg_id: string,
	filepath: string,
	file_imports: ^FileImports,
) {
	inherited_fields := collect_inherited_trait_fields(c, pkg_id, file_imports, cls.Extends, cls.Fields, cls.Params, filepath)

	if cls.HasPrimaryCtor {
		arity := len(cls.Params)
		emit_ctor_allocator_stub(c, qclass, arity)

		init_lbl := fmt.aprintf("init$%s:%d", qclass, arity, allocator = c.arena)
		st_emit_label(c, init_lbl)

		ctor_fs := make_func_scope(c.arena, pkg_id, filepath, file_imports, qclass, "", "", true)
		ctor_fs.in_ctor = true
		this_slot := bind_local(&ctor_fs, "this", false, false, qclass)

		param_slots := make([]int, arity, c.arena)
		for _, idx in cls.Params {
			param_slots[idx] = alloc_slot(&ctor_fs)
		}
		for i := arity - 1; i >= 0; i -= 1 {
			st_emit(c, .StoreLocal, types.data(i64(param_slots[i]), nil))
		}
		st_emit(c, .StoreLocal, types.data(i64(this_slot), nil))
		st_emit(c, .MarkFrameBase, nil)

		if cls.IsCase {
			fcsv := build_case_fields_csv(cls.Params, c.arena)
			st_emit(c, .LoadLocal, types.data(i64(this_slot), nil))
			st_emit(c, .Push, types.data("$fields", c.arena))
			st_emit(c, .Push, types.data(fcsv, c.arena))
			st_emit(c, .SetField, nil)
		}

		for p, idx in cls.Params {
			st_emit(c, .LoadLocal, types.data(i64(this_slot), nil))
			st_emit(c, .Push, types.data(p.Name, c.arena))
			st_emit(c, .LoadLocal, types.data(i64(param_slots[idx]), nil))
			st_emit(c, .SetField, nil)
		}

		emit_class_field_inits(c, cls, &ctor_fs, this_slot, inherited_fields)

		st_emit(c, .LoadLocal, types.data(i64(this_slot), nil))
		st_emit(c, .Return, nil)
	}

	for aux in cls.AuxCtors {
		arity := len(aux.Params)
		emit_ctor_allocator_stub(c, qclass, arity)

		init_lbl := fmt.aprintf("init$%s:%d", qclass, arity, allocator = c.arena)
		st_emit_label(c, init_lbl)

		aux_fs := make_func_scope(c.arena, pkg_id, filepath, file_imports, qclass, "", "", true)
		aux_fs.in_ctor = true
		scan_captured_vars_in_expr(aux.Body, &aux_fs.captured_vars, c.arena)

		this_slot := bind_local(&aux_fs, "this", false, false, qclass)
		param_slots := make([]int, arity, c.arena)
		for p, idx in aux.Params {
			ptq := infer_static_type_qkey(c, &aux_fs, p.Type, nil)
			param_slots[idx] = bind_local(&aux_fs, p.Name, false, false, ptq)
		}
		for i := arity - 1; i >= 0; i -= 1 {
			st_emit(c, .StoreLocal, types.data(i64(param_slots[i]), nil))
		}
		st_emit(c, .StoreLocal, types.data(i64(this_slot), nil))
		st_emit(c, .MarkFrameBase, nil)

		if !ctor_body_delegates_to_this(aux.Body) {
			emit_class_field_inits(c, cls, &aux_fs, this_slot, inherited_fields)
		}

		emit_st_expr(c, &aux_fs, aux.Body)
		st_emit(c, .Pop, nil)
		st_emit(c, .LoadLocal, types.data(i64(this_slot), nil))
		st_emit(c, .Return, nil)
	}

	for m in cls.Methods {
		emit_member_method(c, qclass, qclass, "", "", m, pkg_id, filepath, file_imports)
	}

	emit_trait_inheritance_for_owner(
		c,
		qclass,
		qclass,
		"",
		"",
		cls.Extends,
		cls.Methods,
		cls.Fields,
		cls.Params,
		pkg_id,
		filepath,
		file_imports,
	)
}

emit_object_methods :: proc(
	c: ^StCompiler,
	qobj: string,
	obj: ast.StObjectDecl,
	pkg_id: string,
	filepath: string,
	file_imports: ^FileImports,
) {
	owner_type := fmt.aprintf("object$%s", qobj, allocator = c.arena)
	for m in obj.Methods {
		emit_member_method(c, owner_type, "", qobj, "", m, pkg_id, filepath, file_imports)
		if pkg_id == "" && m.IsTest {
			tkey := fmt.aprintf("obj$%s.%s", qobj, m.Name, allocator = c.arena)
			if test_lbl, has_tl := c.test_labels[tkey]; has_tl {
				method_lbl := fmt.aprintf("%s.%s", owner_type, m.Name, allocator = c.arena) if m.HasParens else fmt.aprintf("%s.$get$%s", owner_type, m.Name, allocator = c.arena)
				st_emit_label(c, test_lbl)
				st_emit(c, .MarkFrameBase, nil)
				st_emit(c, .Load, types.data(owner_type, c.arena))
				st_emit_jump(c, .Call, method_lbl)
				st_emit(c, .Return, nil)
			}
		}
	}
	emit_trait_inheritance_for_owner(
		c,
		owner_type,
		"",
		qobj,
		"",
		obj.Extends,
		obj.Methods,
		obj.Fields,
		nil,
		pkg_id,
		filepath,
		file_imports,
	)
}

emit_enum_methods :: proc(
	c: ^StCompiler,
	qenum: string,
	en: ast.StEnumDecl,
	pkg_id: string,
	filepath: string,
	file_imports: ^FileImports,
) {
	owner_type := fmt.aprintf("enum$%s", qenum, allocator = c.arena)
	for m in en.Methods {
		emit_member_method(c, owner_type, "", "", qenum, m, pkg_id, filepath, file_imports)
	}
	emit_trait_inheritance_for_owner(
		c,
		owner_type,
		"",
		"",
		qenum,
		en.Extends,
		en.Methods,
		en.Fields,
		nil,
		pkg_id,
		filepath,
		file_imports,
	)
}

emit_object_init :: proc(
	c: ^StCompiler,
	qobj: string,
	obj: ast.StObjectDecl,
	pkg_id: string,
	filepath: string,
	file_imports: ^FileImports,
) {
	owner_type := fmt.aprintf("object$%s", qobj, allocator = c.arena)
	inherited_fields := collect_inherited_trait_fields(c, pkg_id, file_imports, obj.Extends, obj.Fields, nil, filepath)

	init_lbl := fmt.aprintf("__init_obj$%s", qobj, allocator = c.arena)
	st_emit_label(c, init_lbl)

	fs := make_func_scope(c.arena, pkg_id, filepath, file_imports, "", qobj, "", true)
	this_slot := bind_local(&fs, "this", false, false)
	st_emit(c, .MarkFrameBase, nil)
	st_emit(c, .Load, types.data(owner_type, c.arena))
	st_emit(c, .StoreLocal, types.data(i64(this_slot), nil))

	for inf in inherited_fields {
		inf_fs := make_func_scope(c.arena, inf.site.pkg_id, inf.site.filepath, inf.site.file_imports, "", qobj, "", true)
		inf_this := bind_local(&inf_fs, "this", false, false)
		st_emit(c, .LoadLocal, types.data(i64(this_slot), nil))
		st_emit(c, .StoreLocal, types.data(i64(inf_this), nil))
		inf_fs.next_slot = max(inf_fs.next_slot, fs.next_slot)
		scan_captured_vars_in_expr(inf.field.Init, &inf_fs.captured_vars, c.arena)

		st_emit(c, .LoadLocal, types.data(i64(this_slot), nil))
		st_emit(c, .Push, types.data(inf.field.Name, c.arena))
		emit_st_expr(c, &inf_fs, inf.field.Init)
		st_emit(c, .SetField, nil)
		fs.next_slot = max(fs.next_slot, inf_fs.next_slot)
	}

	for f in obj.Fields {
		scan_captured_vars_in_expr(f.Init, &fs.captured_vars, c.arena)
		st_emit(c, .LoadLocal, types.data(i64(this_slot), nil))
		st_emit(c, .Push, types.data(f.Name, c.arena))
		emit_st_expr(c, &fs, f.Init)
		st_emit(c, .SetField, nil)
	}

	st_emit(c, .Push, types.data(nil, nil))
	st_emit(c, .Return, nil)
}

emit_member_method :: proc(
	c: ^StCompiler,
	owner_type: string,
	enclosing_class: string,
	enclosing_object: string,
	enclosing_enum: string,
	m: ast.StMethodDecl,
	pkg_id: string,
	filepath: string,
	file_imports: ^FileImports,
	extra_type_params: []string = nil,
) {
	lbl: string
	if !m.HasParens && len(m.Params) == 0 {
		lbl = fmt.aprintf("%s.$get$%s", owner_type, m.Name, allocator = c.arena)
	} else {
		lbl = fmt.aprintf("%s.%s", owner_type, m.Name, allocator = c.arena)
	}
	st_emit_label(c, lbl)

	fs := make_func_scope(c.arena, pkg_id, filepath, file_imports, enclosing_class, enclosing_object, enclosing_enum, true)
	if enclosing_class != "" {
		if cls, ok := c.classes[enclosing_class]; ok {
			for tp in cls.TypeParams do fs.active_type_params[tp] = true
		}
	}
	if enclosing_enum != "" {
		if en, ok := c.enum_decls[enclosing_enum]; ok {
			for tp in en.TypeParams do fs.active_type_params[tp] = true
		}
	}
	for tp in extra_type_params do fs.active_type_params[tp] = true
	for tp in m.TypeParams do fs.active_type_params[tp] = true
	fs.return_type = m.ReturnType
	scan_captured_vars_in_expr(m.Body, &fs.captured_vars, c.arena)

	self_qkey := enclosing_class if enclosing_class != "" else enclosing_enum
	this_slot := bind_local(&fs, "this", false, false, self_qkey)
	param_slots := make([]int, len(m.Params), c.arena)
	for p, idx in m.Params {
		ptq := infer_static_type_qkey(c, &fs, p.Type, nil)
		boxed_p := fs.captured_vars[p.Name]
		param_slots[idx] = bind_local(&fs, p.Name, false, boxed_p, ptq, p.Type)
	}

	for i := len(m.Params) - 1; i >= 0; i -= 1 {
		if fs.captured_vars[m.Params[i].Name] {
			st_emit(c, .MakeCell, nil)
		}
		st_emit(c, .StoreLocal, types.data(i64(param_slots[i]), nil))
	}
	st_emit(c, .StoreLocal, types.data(i64(this_slot), nil))
	st_emit(c, .MarkFrameBase, nil)

	if m.ReturnType != nil {
		check_type_assignable(c, &fs, m.ReturnType, m.Body, fmt.aprintf("return type of '%s'", m.Name, allocator = c.arena))
	}
	emit_st_expr(c, &fs, m.Body)
	st_emit(c, .Return, nil)
}

emit_top_method :: proc(
	c: ^StCompiler,
	qfunc: string,
	m: ast.StMethodDecl,
	pkg_id: string,
	filepath: string,
	file_imports: ^FileImports,
) {
	lbl := fmt.aprintf("top$%s", qfunc, allocator = c.arena)
	st_emit_label(c, lbl)
	if test_lbl, has_tl := c.test_labels[lbl]; has_tl {
		st_emit_label(c, test_lbl)
	}

	fs := make_func_scope(c.arena, pkg_id, filepath, file_imports, "", "", "", false)
	for tp in m.TypeParams do fs.active_type_params[tp] = true
	fs.return_type = m.ReturnType
	scan_captured_vars_in_expr(m.Body, &fs.captured_vars, c.arena)

	param_slots := make([]int, len(m.Params), c.arena)
	for p, idx in m.Params {
		ptq := infer_static_type_qkey(c, &fs, p.Type, nil)
		boxed_p := fs.captured_vars[p.Name]
		param_slots[idx] = bind_local(&fs, p.Name, false, boxed_p, ptq, p.Type)
	}
	for i := len(m.Params) - 1; i >= 0; i -= 1 {
		if fs.captured_vars[m.Params[i].Name] {
			st_emit(c, .MakeCell, nil)
		}
		st_emit(c, .StoreLocal, types.data(i64(param_slots[i]), nil))
	}
	st_emit(c, .MarkFrameBase, nil)

	if m.ReturnType != nil {
		check_type_assignable(c, &fs, m.ReturnType, m.Body, fmt.aprintf("return type of '%s'", m.Name, allocator = c.arena))
	}
	emit_st_expr(c, &fs, m.Body)
	st_emit(c, .Return, nil)
}

emit_deferred_lambda :: proc(c: ^StCompiler, dl: DeferredLambda) {
	st_emit_label(c, dl.label)

	fs := make_func_scope(
		c.arena,
		dl.pkg_id,
		dl.filepath,
		dl.file_imports,
		dl.enclosing_class,
		dl.enclosing_object,
		dl.enclosing_enum,
		dl.has_this,
	)
	for cap_name, idx in dl.captures {
		fs.upvalues[cap_name] = idx
		if dl.boxed_upvalues[cap_name] {
			fs.boxed_upvalues[cap_name] = true
		}
	}
	scan_captured_vars_in_expr(dl.body, &fs.captured_vars, c.arena)

	param_slots := make([]int, len(dl.params), c.arena)
	for pname, idx in dl.params {
		boxed_p := fs.captured_vars[pname]
		param_slots[idx] = bind_local(&fs, pname, false, boxed_p)
	}
	for i := len(dl.params) - 1; i >= 0; i -= 1 {
		if fs.captured_vars[dl.params[i]] {
			st_emit(c, .MakeCell, nil)
		}
		st_emit(c, .StoreLocal, types.data(i64(param_slots[i]), nil))
	}
	st_emit(c, .MarkFrameBase, nil)

	emit_st_expr(c, &fs, dl.body)
	st_emit(c, .Return, nil)
}


// ============================================================================
// Default & Named Argument Resolution
// ============================================================================

can_match_params :: proc(params: []ast.StParam, args: []^ast.StExpr, arg_names: []string) -> bool {
	if len(args) > len(params) {
		return false
	}
	filled := make([]bool, len(params))
	defer delete(filled)

	seen_named := false
	for idx in 0 ..< len(args) {
		aname := arg_names[idx] if arg_names != nil && idx < len(arg_names) else ""
		if aname != "" {
			seen_named = true
			found := -1
			for p, pi in params {
				if p.Name == aname {
					found = pi
					break
				}
			}
			if found < 0 || filled[found] {
				return false
			}
			filled[found] = true
		} else {
			if seen_named || filled[idx] {
				return false
			}
			filled[idx] = true
		}
	}
	for p, pi in params {
		if !filled[pi] && p.Default == nil {
			return false
		}
	}
	return true
}

pick_matching_ctor :: proc(
	cls: ast.StClassDecl,
	call: ast.StCall,
	filepath: string,
) -> ([]ast.StParam, int) {
	// 1. Prefer exact arity match when no named arguments are passed
	if call.ArgNames == nil {
		if cls.HasPrimaryCtor && len(cls.Params) == len(call.Args) {
			return cls.Params, len(cls.Params)
		}
		for aux in cls.AuxCtors {
			if len(aux.Params) == len(call.Args) {
				return aux.Params, len(aux.Params)
			}
		}
	}
	// 2. Match with named / default arguments
	if cls.HasPrimaryCtor && can_match_params(cls.Params, call.Args, call.ArgNames) {
		return cls.Params, len(cls.Params)
	}
	for aux in cls.AuxCtors {
		if can_match_params(aux.Params, call.Args, call.ArgNames) {
			return aux.Params, len(aux.Params)
		}
	}
	compile_error(filepath, "Compile error: no constructor on '%s' matches %d argument(s)", cls.Name, len(call.Args))
	return nil, 0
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
	// Fast path: purely positional, exact arity, no defaults needed!
	if call.ArgNames == nil && len(call.Args) == len(params) {
		check_resolved_call_arg_types(c, caller_fs, call, params, def_site, callee_name, owner_class, owner_object, owner_enum)
		for arg in call.Args {
			emit_st_expr(c, caller_fs, arg)
		}
		return
	}

	if !can_match_params(params, call.Args, call.ArgNames) {
		compile_error(
			caller_fs.filepath,
			"Compile error: invalid arguments in call to '%s' (got %d, expected up to %d)",
			callee_name, len(call.Args), len(params),
		)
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

	// Allocate local slots in `caller_fs` for each formal parameter
	param_slots := make([]int, len(params), c.arena)
	filled := make([]bool, len(params), c.arena)
	for _, pi in params {
		param_slots[pi] = alloc_slot(caller_fs)
	}

	// 1. Evaluate caller-provided arguments in strict left-to-right call-site order
	for idx in 0 ..< len(call.Args) {
		aname := call.ArgNames[idx] if call.ArgNames != nil && idx < len(call.ArgNames) else ""
		target_pi := idx
		if aname != "" {
			for p, pi in params {
				if p.Name == aname {
					target_pi = pi
					break
				}
			}
		}
		emit_st_expr(c, caller_fs, call.Args[idx])
		st_emit(c, .StoreLocal, types.data(i64(param_slots[target_pi]), nil))
		filled[target_pi] = true
	}

	// 2. Evaluate default expressions for omitted parameters in `def_site` context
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

	// 3. Push resolved arguments in formal parameter order
	for pi in 0 ..< len(params) {
		st_emit(c, .LoadLocal, types.data(i64(param_slots[pi]), nil))
	}
}

