package compile

import "core:fmt"
import "core:mem"
import "core:strings"

import "../ast"
import "../types"

// ============================================================================
// Trait Default Method & Field Inheritance
// ============================================================================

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
					rt.decl.TypeBounds,
					true,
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
		ctor_fs.in_callable = true
		register_type_params_and_bounds(&ctor_fs, cls.TypeParams, cls.TypeBounds)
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
		aux_fs.in_callable = true
		register_type_params_and_bounds(&aux_fs, cls.TypeParams, cls.TypeBounds)
		scan_captured_vars_in_expr(aux.Body, &aux_fs.captured_vars, c.arena)

		this_slot := bind_local(&aux_fs, "this", false, false, qclass)
		param_slots := make([]int, arity, c.arena)
		for p, idx in aux.Params {
			eff_pt := param_effective_type(p, c.arena)
			ptq := infer_static_type_qkey(c, &aux_fs, eff_pt, nil)
			param_slots[idx] = bind_local(&aux_fs, p.Name, false, false, ptq, eff_pt)
		}
		for i := arity - 1; i >= 0; i -= 1 {
			st_emit(c, .StoreLocal, types.data(i64(param_slots[i]), nil))
		}
		st_emit(c, .StoreLocal, types.data(i64(this_slot), nil))
		st_emit(c, .MarkFrameBase, nil)

		if !ctor_body_delegates_to_this(aux.Body) {
			emit_class_field_inits(c, cls, &aux_fs, this_slot, inherited_fields)
		}

		emit_st_void_expr(c, &aux_fs, aux.Body)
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
	extra_type_bounds: []ast.StTypeBound = nil,
	is_inherited_trait_default: bool = false,
) {
	lbl: string
	if !m.HasParens && len(m.Params) == 0 {
		lbl = fmt.aprintf("%s.$get$%s", owner_type, m.Name, allocator = c.arena)
	} else {
		lbl = fmt.aprintf("%s.%s", owner_type, m.Name, allocator = c.arena)
	}
	st_emit_label(c, lbl)

	fs := make_func_scope(c.arena, pkg_id, filepath, file_imports, enclosing_class, enclosing_object, enclosing_enum, true)
	fs.in_callable = true
	if enclosing_class != "" {
		if cls, ok := c.classes[enclosing_class]; ok {
			register_type_params_and_bounds(&fs, cls.TypeParams, cls.TypeBounds)
		}
	}
	if enclosing_enum != "" {
		if en, ok := c.enum_decls[enclosing_enum]; ok {
			register_type_params_and_bounds(&fs, en.TypeParams, en.TypeBounds)
		}
	}
	register_type_params_and_bounds(&fs, extra_type_params, extra_type_bounds)
	register_type_params_and_bounds(&fs, m.TypeParams, m.TypeBounds)
	fs.return_type = m.ReturnType
	scan_captured_vars_in_expr(m.Body, &fs.captured_vars, c.arena)

	self_qkey := enclosing_class if enclosing_class != "" else enclosing_enum
	this_slot := bind_local(&fs, "this", false, false, self_qkey)
	param_slots := make([]int, len(m.Params), c.arena)
	param_boxed := make([]bool, len(m.Params), c.arena)
	for p, idx in m.Params {
		eff_pt := param_effective_type(p, c.arena)
		ptq := infer_static_type_qkey(c, &fs, eff_pt, nil)
		boxed_p := fs.captured_vars[p.Name]
		param_boxed[idx] = boxed_p
		param_slots[idx] = bind_local(&fs, p.Name, false, boxed_p, ptq, eff_pt)
	}

	for i := len(m.Params) - 1; i >= 0; i -= 1 {
		if param_boxed[i] {
			st_emit(c, .MakeCell, nil)
		}
		st_emit(c, .StoreLocal, types.data(i64(param_slots[i]), nil))
	}
	st_emit(c, .StoreLocal, types.data(i64(this_slot), nil))
	st_emit(c, .MarkFrameBase, nil)

	if m.HasParens || len(m.Params) > 0 || m.IsTailRec {
		tco_lbl := st_new_label(c)
		st_emit_label(c, tco_lbl)
		fs.tco = TcoContext{
			kind             = .Member,
			method_name      = m.Name,
			display_name     = m.Name,
			name_byte_offset = m.NameSpan.start,
			target_qkey      = owner_type,
			loop_label       = tco_lbl,
			this_slot        = this_slot,
			param_slots      = param_slots,
			param_boxed      = param_boxed,
			params           = m.Params,
			def_site         = DeclSiteInfo{pkg_id = pkg_id, filepath = filepath, file_imports = file_imports},
			in_tail_pos      = true,
			is_tailrec_ann   = m.IsTailRec && !is_inherited_trait_default,
		}
	}

	if m.ReturnType != nil {
		check_type_assignable(c, &fs, m.ReturnType, m.Body, fmt.aprintf("return type of '%s'", m.Name, allocator = c.arena))
	}
	emit_st_expr(c, &fs, m.Body)
	verify_tailrec_after_body(c, &fs)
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
	fs.in_callable = true
	register_type_params_and_bounds(&fs, m.TypeParams, m.TypeBounds)
	fs.return_type = m.ReturnType
	scan_captured_vars_in_expr(m.Body, &fs.captured_vars, c.arena)

	param_slots := make([]int, len(m.Params), c.arena)
	param_boxed := make([]bool, len(m.Params), c.arena)
	for p, idx in m.Params {
		eff_pt := param_effective_type(p, c.arena)
		ptq := infer_static_type_qkey(c, &fs, eff_pt, nil)
		boxed_p := fs.captured_vars[p.Name]
		param_boxed[idx] = boxed_p
		param_slots[idx] = bind_local(&fs, p.Name, false, boxed_p, ptq, eff_pt)
	}
	for i := len(m.Params) - 1; i >= 0; i -= 1 {
		if param_boxed[i] {
			st_emit(c, .MakeCell, nil)
		}
		st_emit(c, .StoreLocal, types.data(i64(param_slots[i]), nil))
	}
	st_emit(c, .MarkFrameBase, nil)

	disp_name := m.Name
	if len(disp_name) > 6 && disp_name[:6] == "__ext$" {
		rest := disp_name[6:]
		if dollar := len(rest); dollar > 0 {
			for ci := 0; ci < len(rest); ci += 1 {
				if rest[ci] == '$' {
					disp_name = rest[ci + 1:]
					break
				}
			}
		}
	}
	if m.HasParens || len(m.Params) > 0 || m.IsTailRec {
		tco_lbl := st_new_label(c)
		st_emit_label(c, tco_lbl)
		fs.tco = TcoContext{
			kind             = .TopFunc,
			method_name      = disp_name,
			display_name     = disp_name,
			name_byte_offset = m.NameSpan.start,
			target_qkey      = qfunc,
			loop_label       = tco_lbl,
			this_slot        = -1,
			param_slots      = param_slots,
			param_boxed      = param_boxed,
			params           = m.Params,
			def_site         = DeclSiteInfo{pkg_id = pkg_id, filepath = filepath, file_imports = file_imports},
			in_tail_pos      = true,
			is_tailrec_ann   = m.IsTailRec,
		}
	}

	if m.ReturnType != nil {
		check_type_assignable(c, &fs, m.ReturnType, m.Body, fmt.aprintf("return type of '%s'", disp_name, allocator = c.arena))
	}
	emit_st_expr(c, &fs, m.Body)
	verify_tailrec_after_body(c, &fs)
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
	fs.in_callable = true
	fs.return_type = dl.return_type
	if lmd, is_lmd := dl.local_def.?; is_lmd {
		register_type_params_and_bounds(&fs, lmd.TypeParams, lmd.TypeBounds)
		if lmd.ReturnType != nil {
			fs.return_type = lmd.ReturnType
		}
	}
	for cap_name, idx in dl.captures {
		fs.upvalues[cap_name] = idx
		if dl.boxed_upvalues[cap_name] {
			fs.boxed_upvalues[cap_name] = true
		}
	}
	scan_captured_vars_in_expr(dl.body, &fs.captured_vars, c.arena)

	param_slots := make([]int, len(dl.params), c.arena)
	param_boxed := make([]bool, len(dl.params), c.arena)
	for pname, idx in dl.params {
		boxed_p := fs.captured_vars[pname]
		param_boxed[idx] = boxed_p
		var_pt: ^ast.StType = nil
		var_pq := ""
		if lmd, is_lmd := dl.local_def.?; is_lmd && idx < len(lmd.Params) {
			var_pt = param_effective_type(lmd.Params[idx], c.arena)
			var_pq = infer_static_type_qkey(c, &fs, var_pt, nil)
		}
		param_slots[idx] = bind_local(&fs, pname, false, boxed_p, var_pq, var_pt)
	}
	for i := len(dl.params) - 1; i >= 0; i -= 1 {
		if param_boxed[i] {
			st_emit(c, .MakeCell, nil)
		}
		st_emit(c, .StoreLocal, types.data(i64(param_slots[i]), nil))
	}
	st_emit(c, .MarkFrameBase, nil)

	if lmd, is_lmd := dl.local_def.?; is_lmd {
		this_slot := -1
		if tb, has_tb := lookup_local(&fs, "this"); has_tb {
			this_slot = tb.slot
		}
		if lmd.HasParens || len(lmd.Params) > 0 || lmd.IsTailRec {
			tco_lbl := st_new_label(c)
			st_emit_label(c, tco_lbl)
			fs.tco = TcoContext{
				kind             = .LocalDef,
				method_name      = lmd.Name,
				display_name     = lmd.Name,
				name_byte_offset = lmd.NameSpan.start,
				loop_label       = tco_lbl,
				this_slot        = this_slot,
				param_slots      = param_slots,
				param_boxed      = param_boxed,
				params           = lmd.Params,
				def_site         = DeclSiteInfo{pkg_id = dl.pkg_id, filepath = dl.filepath, file_imports = dl.file_imports},
				in_tail_pos      = true,
				is_tailrec_ann   = lmd.IsTailRec,
			}
		}
		if lmd.ReturnType != nil {
			check_type_assignable(c, &fs, lmd.ReturnType, dl.body, fmt.aprintf("return type of '%s'", lmd.Name, allocator = c.arena))
		}
	}

	emit_st_expr(c, &fs, dl.body)
	verify_tailrec_after_body(c, &fs)
	st_emit(c, .Return, nil)
}

drain_pending_lambdas_to_defs :: proc(c: ^StCompiler) {
	if len(c.pending_lambdas) <= c.emitted_lambdas {
		return
	}
	def_em := make_sub_emitter(c)
	saved := c.emitter
	c.emitter = def_em
	for c.emitted_lambdas < len(c.pending_lambdas) {
		idx := c.emitted_lambdas
		c.emitted_lambdas += 1
		emit_deferred_lambda(c, c.pending_lambdas[idx])
	}
	c.emitter = saved
	append_emitter_to_code_defs(c, def_em)
}

