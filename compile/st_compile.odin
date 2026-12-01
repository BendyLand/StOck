package compile

import "base:builtin"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strings"

import "../ast"
import "../heap"
import inst "../instructions"
import "../ops"
import "../types"

// ============================================================================
// Multi-Package Scala-3-style (.st) Compiler -> Stack Machine VM Bytecode
// ============================================================================

DeferredLambda :: struct {
	label:            string,
	params:           []string,
	body:             ^ast.StExpr,
	captures:         []string,
	boxed_upvalues:   map[string]bool,
	enclosing_class:  string, // qualified class key (e.g. "pkg$0$graph/GraphNode")
	enclosing_object: string, // qualified object key (e.g. "pkg$0$graph/BlockArgs")
	has_this:         bool,
	pkg_id:           string,
	filepath:         string,
	file_imports:     ^FileImports,
}

StCompiler :: struct {
	emitter:             ^BytecodeEmitter,
	consts:              ^[dynamic]heap.ConstEntry,
	code_defs:           [dynamic]^inst.LabeledInstruction,
	arena:               mem.Allocator,
	classes:             map[string]ast.StClassDecl, // key = pkg_qual(pkg_id, Name)
	objects:             map[string]ast.StObjectDecl,
	enums:               map[string]map[string]int,
	top_funcs:           map[string]ast.StMethodDecl,
	top_vars:            map[string]ast.StFieldDecl,
	comptime_vars:       map[string]int,             // qvar -> const_idx
	comptime_obj_fields: map[string]int,             // "qobj.field" -> const_idx
	pure_objects:        map[string]int,             // qobj -> const_idx
	private_syms:        map[string]bool,
	pkg_display:         map[string]string,          // pkg_id -> declared package name
	main_func_key:       string,                     // qualified key of root package's @main
	lambda_counter:      int,
	pending_lambdas:     [dynamic]DeferredLambda,
	in_comptime_eval:    bool,
}

LocalBinding :: struct {
	slot:   int,
	is_var: bool,
	boxed:  bool,
}

FuncScope :: struct {
	pkg_id:           string,
	filepath:         string,
	file_imports:     ^FileImports,
	enclosing_class:  string, // qualified class key
	enclosing_object: string, // qualified object key
	has_this:         bool,
	next_slot:        int,
	scopes:           [dynamic]map[string]LocalBinding,
	comptime_locals:  [dynamic]map[string]int,
	upvalues:         map[string]int,
	boxed_upvalues:   map[string]bool,
	captured_vars:    map[string]bool,
}

pkg_qual :: proc(pkg_id: string, name: string, arena: mem.Allocator) -> string {
	if pkg_id == "" {
		return name
	}
	return fmt.aprintf("%s/%s", pkg_id, name, allocator = arena)
}

// Parses and compiles a `.st` file or package directory (and all transitive imports).
compile_file :: proc(filepath: string, arena: mem.Allocator) -> ^BytecodeEmitter {
	units := load_package_graph_from_entry(filepath, arena)
	return compile_package_units(units, arena)
}

// Compiles an already-parsed AST program (and any imports it declares).
compile_st_program :: proc(prog: ^ast.StProgram, arena: mem.Allocator) -> ^BytecodeEmitter {
	units := load_package_graph_from_ast(prog, arena)
	return compile_package_units(units, arena)
}

ObjectInitItem :: struct {
	qkey:         string,
	decl:         ast.StObjectDecl,
	pkg_id:       string,
	filepath:     string,
	file_imports: ^FileImports,
}

drain_pending_lambdas_to_defs :: proc(c: ^StCompiler, emitted_so_far: ^int) {
	if len(c.pending_lambdas) <= emitted_so_far^ {
		return
	}
	def_em := new(BytecodeEmitter, c.arena)
	def_em.code = make([dynamic]^inst.LabeledInstruction, 0, c.arena)
	saved := c.emitter
	c.emitter = def_em
	for emitted_so_far^ < len(c.pending_lambdas) {
		idx := emitted_so_far^
		emitted_so_far^ += 1
		emit_deferred_lambda(c, c.pending_lambdas[idx])
	}
	c.emitter = saved
	for item in def_em.code {
		append(&c.code_defs, item)
	}
}

method_uses_pkg_vars :: proc(c: ^StCompiler, pkg_id: string, m: ast.StMethodDecl) -> bool {
	mentions := make(map[string]bool, allocator = c.arena)
	bound := make(map[string]bool, allocator = c.arena)
	for p in m.Params {
		bound[p.Name] = true
	}
	collect_free_mentions(m.Body, bound, &mentions, c.arena)
	for name in mentions {
		q := pkg_qual(pkg_id, name, c.arena)
		if _, is_tv := c.top_vars[q]; is_tv {
			return true
		}
	}
	return false
}

compile_package_units :: proc(units: []^PackageUnit, arena: mem.Allocator) -> ^BytecodeEmitter {
	b := new(BytecodeEmitter, arena)
	b.code = make([dynamic]^inst.LabeledInstruction, 0, arena)
	b.consts = make([dynamic]heap.ConstEntry, 0, arena)

	defs_emitter := new(BytecodeEmitter, arena)
	defs_emitter.code = make([dynamic]^inst.LabeledInstruction, 0, arena)

	c := StCompiler {
		emitter             = b,
		consts              = &b.consts,
		code_defs           = make([dynamic]^inst.LabeledInstruction, 0, arena),
		arena               = arena,
		classes             = make(map[string]ast.StClassDecl, allocator = arena),
		objects             = make(map[string]ast.StObjectDecl, allocator = arena),
		enums               = make(map[string]map[string]int, allocator = arena),
		top_funcs           = make(map[string]ast.StMethodDecl, allocator = arena),
		top_vars            = make(map[string]ast.StFieldDecl, allocator = arena),
		comptime_vars       = make(map[string]int, allocator = arena),
		comptime_obj_fields = make(map[string]int, allocator = arena),
		pure_objects        = make(map[string]int, allocator = arena),
		private_syms        = make(map[string]bool, allocator = arena),
		pkg_display         = make(map[string]string, allocator = arena),
		pending_lambdas     = make([dynamic]DeferredLambda, 0, arena),
	}

	object_order := make([dynamic]ObjectInitItem, 0, arena)
	emitted_top_funcs := make(map[string]bool, allocator = arena)
	emitted_lambdas := 0

	// Pass 1: Register declarations across all packages in topological order
	for unit in units {
		c.pkg_display[unit.id] = unit.declared_pkg
		for &lf in unit.files {
			fp := lf.prog.Filepath if lf.prog.Filepath != "" else "<input>"
			for decl in lf.prog.Decls {
				switch d in decl {
				case ast.StClassDecl:
					q := pkg_qual(unit.id, d.Name, arena)
					c.classes[q] = d
					if d.IsPrivate do c.private_syms[q] = true
				case ast.StObjectDecl:
					q := pkg_qual(unit.id, d.Name, arena)
					c.objects[q] = d
					if d.IsPrivate do c.private_syms[q] = true
					append(&object_order, ObjectInitItem{
						qkey         = q,
						decl         = d,
						pkg_id       = unit.id,
						filepath     = fp,
						file_imports = &lf.imports,
					})
				case ast.StEnumDecl:
					q := pkg_qual(unit.id, d.Name, arena)
					cmap := make(map[string]int, allocator = arena)
					for ec in d.Cases {
						cmap[ec.Name] = len(ec.Params)
					}
					c.enums[q] = cmap
					if d.IsPrivate do c.private_syms[q] = true
				case ast.StMethodDecl:
					q := pkg_qual(unit.id, d.Name, arena)
					c.top_funcs[q] = d
					if d.IsPrivate do c.private_syms[q] = true
					if unit.is_root && (d.IsMain || (c.main_func_key == "" && d.Name == "main")) {
						c.main_func_key = q
					}
				case ast.StFieldDecl:
					q := pkg_qual(unit.id, d.Name, arena)
					c.top_vars[q] = d
					if d.IsPrivate do c.private_syms[q] = true
				case ast.StTopExpr:
					// executed in Pass 3
				}
			}
		}
	}

	// Stage 1: Emit all classes, object methods, and pure helper `def`s into `c.code_defs`
	defs_emitter.code = make([dynamic]^inst.LabeledInstruction, 0, arena)
	c.emitter = defs_emitter
	for unit in units {
		for &lf in unit.files {
			fp := lf.prog.Filepath if lf.prog.Filepath != "" else "<input>"
			for decl in lf.prog.Decls {
				#partial switch d in decl {
				case ast.StClassDecl:
					q := pkg_qual(unit.id, d.Name, arena)
					emit_class(&c, q, d, unit.id, fp, &lf.imports)
				case ast.StObjectDecl:
					q := pkg_qual(unit.id, d.Name, arena)
					owner_type := fmt.aprintf("object$%s", q, allocator = arena)
					for m in d.Methods {
						emit_member_method(&c, owner_type, "", q, m, unit.id, fp, &lf.imports)
					}
				case ast.StMethodDecl:
					q := pkg_qual(unit.id, d.Name, arena)
					if q != c.main_func_key && !method_uses_pkg_vars(&c, unit.id, d) {
						emit_top_method(&c, q, d, unit.id, fp, &lf.imports)
						emitted_top_funcs[q] = true
					}
				}
			}
		}
	}
	for item in defs_emitter.code {
		append(&c.code_defs, item)
	}
	c.emitter = b
	drain_pending_lambdas_to_defs(&c, &emitted_lambdas)

	// Stage 2: Evaluate pure `object` `val`s on the compile-time VM (or emit `__init_obj` fallback)
	for item in object_order {
		can_pure_obj := true
		for f in item.decl.Fields {
			if f.IsVar {
				can_pure_obj = false
				break
			}
		}
		if can_pure_obj && len(item.decl.Fields) == 0 {
			obj_type := fmt.aprintf("object$%s", item.qkey, allocator = arena)
			cidx := len(b.consts)
			append(&b.consts, heap.ConstEntry{kind = .Struct, str_name = obj_type})
			c.pure_objects[item.qkey] = cidx
			continue
		}
		if can_pure_obj {
			obj_fs := make_func_scope(arena, item.pkg_id, item.filepath, item.file_imports, "", "", false)
			cfields := make([dynamic]heap.ConstField, 0, len(item.decl.Fields), arena)
			all_ok := true
			for f in item.decl.Fields {
				f_cidx, ok := try_eval_comptime_expr(&c, &obj_fs, f.Init, false)
				if !ok || !is_const_deeply_immutable(&c, f_cidx) {
					all_ok = false
					break
				}
				append(&cfields, heap.ConstField{name = strings.clone(f.Name, arena), const_idx = f_cidx})
				f_key := fmt.aprintf("%s.%s", item.qkey, f.Name, allocator = arena)
				c.comptime_obj_fields[f_key] = f_cidx
			}
			if all_ok {
				obj_type := fmt.aprintf("object$%s", item.qkey, allocator = arena)
				cidx := len(b.consts)
				append(&b.consts, heap.ConstEntry{
					kind     = .Struct,
					str_name = obj_type,
					fields   = cfields[:],
				})
				c.pure_objects[item.qkey] = cidx
				emitted_lambdas = len(c.pending_lambdas)
				continue
			}
		}
		// Fallback: emit runtime `__init_obj$<qkey>` into `c.code_defs`
		init_em := new(BytecodeEmitter, arena)
		init_em.code = make([dynamic]^inst.LabeledInstruction, 0, arena)
		c.emitter = init_em
		emit_object_init(&c, item.qkey, item.decl, item.pkg_id, item.filepath, item.file_imports)
		c.emitter = b
		for inst_item in init_em.code {
			append(&c.code_defs, inst_item)
		}
		drain_pending_lambdas_to_defs(&c, &emitted_lambdas)
	}

	// Stage 3: Evaluate package-level `val`s on the compile-time VM and emit remaining non-@main `def`s
	for unit in units {
		for &lf in unit.files {
			fp := lf.prog.Filepath if lf.prog.Filepath != "" else "<input>"
			file_fs := make_func_scope(arena, unit.id, fp, &lf.imports, "", "", false)
			for decl in lf.prog.Decls {
				#partial switch d in decl {
				case ast.StFieldDecl:
					if !d.IsVar {
						q := pkg_qual(unit.id, d.Name, arena)
						if cidx, ok := try_eval_comptime_expr(&c, &file_fs, d.Init, false); ok {
							if is_const_deeply_immutable(&c, cidx) {
								c.comptime_vars[q] = cidx
							}
							emitted_lambdas = len(c.pending_lambdas)
						}
					}
				case ast.StMethodDecl:
					q := pkg_qual(unit.id, d.Name, arena)
					if q != c.main_func_key && !emitted_top_funcs[q] {
						fn_em := new(BytecodeEmitter, arena)
						fn_em.code = make([dynamic]^inst.LabeledInstruction, 0, arena)
						c.emitter = fn_em
						emit_top_method(&c, q, d, unit.id, fp, &lf.imports)
						c.emitter = b
						for inst_item in fn_em.code {
							append(&c.code_defs, inst_item)
						}
						emitted_top_funcs[q] = true
						drain_pending_lambdas_to_defs(&c, &emitted_lambdas)
					}
				}
			}
		}
	}

	// Stage 4: Emit `@main` entrypoint (now seeing all helper defs, classes, objects, and comptime vals!)
	if c.main_func_key != "" {
		for unit in units {
			if !unit.is_root do continue
			for &lf in unit.files {
				fp := lf.prog.Filepath if lf.prog.Filepath != "" else "<input>"
				for decl in lf.prog.Decls {
					if d, is_m := decl.(ast.StMethodDecl); is_m {
						q := pkg_qual(unit.id, d.Name, arena)
						if q == c.main_func_key && !emitted_top_funcs[q] {
							fn_em := new(BytecodeEmitter, arena)
							fn_em.code = make([dynamic]^inst.LabeledInstruction, 0, arena)
							c.emitter = fn_em
							emit_top_method(&c, q, d, unit.id, fp, &lf.imports)
							c.emitter = b
							for inst_item in fn_em.code {
								append(&c.code_defs, inst_item)
							}
							emitted_top_funcs[q] = true
							drain_pending_lambdas_to_defs(&c, &emitted_lambdas)
						}
					}
				}
			}
		}
	}

	// Stage 5: Assemble final bytecode (`Jump __start_main`, definitions, `__start_main`)
	st_emit_jump(&c, .Jump, "__start_main")
	for def_inst in c.code_defs {
		append(&b.code, def_inst)
	}

	st_emit_label(&c, "__start_main")

	// 5a. Materialize or initialize singleton `object` structs
	for item in object_order {
		obj_type := fmt.aprintf("object$%s", item.qkey, allocator = arena)
		if cidx, is_pure := c.pure_objects[item.qkey]; is_pure {
			st_emit(&c, .PushConst, types.data(i64(cidx), nil))
			st_emit(&c, .Push, types.data(obj_type, arena))
			st_emit(&c, .Store, nil)
		} else {
			st_emit(&c, .MakeStruct, types.data(obj_type, arena))
			st_emit(&c, .Push, types.data(obj_type, arena))
			st_emit(&c, .Store, nil)
		}
	}
	for item in object_order {
		if _, is_pure := c.pure_objects[item.qkey]; !is_pure {
			init_lbl := fmt.aprintf("__init_obj$%s", item.qkey, allocator = arena)
			st_emit_jump(&c, .Call, init_lbl)
			st_emit(&c, .Pop, nil)
		}
	}

	// 5b. Package-level val/var initializers and top-level statements
	for unit in units {
		for &lf in unit.files {
			has_file_exec := false
			for decl in lf.prog.Decls {
				#partial switch _ in decl {
				case ast.StFieldDecl, ast.StTopExpr:
					has_file_exec = true
				}
			}
			if !has_file_exec do continue

			fp := lf.prog.Filepath if lf.prog.Filepath != "" else "<input>"
			fs := make_func_scope(arena, unit.id, fp, &lf.imports, "", "", false)
			for decl in lf.prog.Decls {
				#partial switch d in decl {
				case ast.StFieldDecl:
					q := pkg_qual(unit.id, d.Name, arena)
					if _, is_ct := c.comptime_vars[q]; !is_ct {
						scan_captured_vars_in_expr(d.Init, &fs.captured_vars, arena)
					}
				case ast.StTopExpr:
					scan_captured_vars_in_expr(d.Expr, &fs.captured_vars, arena)
				}
			}
			for decl in lf.prog.Decls {
				#partial switch d in decl {
				case ast.StFieldDecl:
					q := pkg_qual(unit.id, d.Name, arena)
					gname := fmt.aprintf("topvar$%s", q, allocator = arena)
					if cidx, is_ct := c.comptime_vars[q]; is_ct {
						st_emit(&c, .PushConst, types.data(i64(cidx), nil))
					} else {
						emit_st_expr(&c, &fs, d.Init)
					}
					st_emit(&c, .Push, types.data(gname, arena))
					st_emit(&c, .Store, nil)
				case ast.StTopExpr:
					emit_st_expr(&c, &fs, d.Expr)
					st_emit(&c, .Pop, nil)
				}
			}
		}
	}

	// 5c. Invoke root package's `@main` entrypoint if present
	if c.main_func_key != "" {
		main_lbl := fmt.aprintf("top$%s", c.main_func_key, allocator = arena)
		st_emit_jump(&c, .Call, main_lbl)
		st_emit(&c, .Pop, nil)
	}
	st_emit(&c, .Halt, nil)

	emit_remaining_lambdas(&c, emitted_lambdas)
	return b
}

emit_remaining_lambdas :: proc(c: ^StCompiler, start_idx: int) {
	for idx := start_idx; idx < len(c.pending_lambdas); idx += 1 {
		emit_deferred_lambda(c, c.pending_lambdas[idx])
	}
}

// ============================================================================
// Low-level Emit Helpers
// ============================================================================

st_emit :: proc(c: ^StCompiler, opcode: ops.OpCode, operand: Maybe(types.Data)) {
	instr := inst.instruction(opcode, operand, c.arena)
	append(&c.emitter.code, instr)
}

st_emit_label :: proc(c: ^StCompiler, label: string) {
	append(&c.emitter.code, inst.str_to_labeled_inst(label, c.arena))
}

st_emit_jump :: proc(c: ^StCompiler, opcode: ops.OpCode, label: string) {
	st_emit(c, opcode, types.data(label, c.arena))
}

st_new_label :: proc(c: ^StCompiler) -> string {
	lbl := fmt.aprintf("L%d", label_counter, allocator = c.arena)
	label_counter += 1
	return lbl
}

st_new_lambda_label :: proc(c: ^StCompiler) -> string {
	lbl := fmt.aprintf("__lambda_%d", c.lambda_counter, allocator = c.arena)
	c.lambda_counter += 1
	return lbl
}

// ============================================================================
// Scoping, Package Resolution, and Visibility Checks
// ============================================================================

make_func_scope :: proc(
	arena: mem.Allocator,
	pkg_id: string,
	filepath: string,
	file_imports: ^FileImports,
	enclosing_class: string,
	enclosing_object: string,
	has_this: bool,
) -> FuncScope {
	fs := FuncScope {
		pkg_id           = pkg_id,
		filepath         = filepath,
		file_imports     = file_imports,
		enclosing_class  = enclosing_class,
		enclosing_object = enclosing_object,
		has_this         = has_this,
		next_slot        = 0,
		scopes           = make([dynamic]map[string]LocalBinding, 0, arena),
		comptime_locals  = make([dynamic]map[string]int, 0, arena),
		upvalues         = make(map[string]int, allocator = arena),
		boxed_upvalues   = make(map[string]bool, allocator = arena),
		captured_vars    = make(map[string]bool, allocator = arena),
	}
	push_block_scope(&fs, arena)
	return fs
}

push_block_scope :: proc(fs: ^FuncScope, arena: mem.Allocator) {
	append(&fs.scopes, make(map[string]LocalBinding, allocator = arena))
	append(&fs.comptime_locals, make(map[string]int, allocator = arena))
}

pop_block_scope :: proc(fs: ^FuncScope) {
	if len(fs.scopes) > 0 {
		_ = builtin.pop(&fs.scopes)
	}
	if len(fs.comptime_locals) > 0 {
		_ = builtin.pop(&fs.comptime_locals)
	}
}

alloc_slot :: proc(fs: ^FuncScope) -> int {
	s := fs.next_slot
	fs.next_slot += 1
	return s
}

bind_local :: proc(fs: ^FuncScope, name: string, is_var: bool, boxed: bool) -> int {
	slot := alloc_slot(fs)
	fs.scopes[len(fs.scopes) - 1][name] = LocalBinding {
		slot   = slot,
		is_var = is_var,
		boxed  = boxed,
	}
	return slot
}

lookup_local :: proc(fs: ^FuncScope, name: string) -> (LocalBinding, bool) {
	for i := len(fs.scopes) - 1; i >= 0; i -= 1 {
		if b, ok := fs.scopes[i][name]; ok {
			return b, true
		}
	}
	return LocalBinding{}, false
}

check_pkg_visibility :: proc(c: ^StCompiler, fs: ^FuncScope, target_pkg_id: string, qkey: string, raw_name: string) {
	if fs.pkg_id != target_pkg_id && c.private_syms[qkey] {
		pkg_disp := c.pkg_display[target_pkg_id]
		fmt.eprintfln("%s: Compile error: '%s' is private to package '%s'", fs.filepath, raw_name, pkg_disp)
		os.exit(1)
	}
}

resolve_import_alias :: proc(c: ^StCompiler, fs: ^FuncScope, ident_name: string) -> (string, bool) {
	if is_shadowed(c, fs, ident_name) {
		return "", false
	}
	if fs.file_imports != nil {
		if pkg_id, ok := fs.file_imports.aliases[ident_name]; ok {
			return pkg_id, true
		}
	}
	return "", false
}

// Searches current package first, then `using import` packages
resolve_pkg_class :: proc(c: ^StCompiler, fs: ^FuncScope, name: string) -> (string, bool) {
	q := pkg_qual(fs.pkg_id, name, c.arena)
	if _, ok := c.classes[q]; ok {
		return q, true
	}
	if fs.file_imports != nil {
		for upkg in fs.file_imports.using_pkgs {
			uq := pkg_qual(upkg, name, c.arena)
			if _, ok := c.classes[uq]; ok && !c.private_syms[uq] {
				return uq, true
			}
		}
	}
	return "", false
}

resolve_pkg_object :: proc(c: ^StCompiler, fs: ^FuncScope, name: string) -> (string, bool) {
	q := pkg_qual(fs.pkg_id, name, c.arena)
	if _, ok := c.objects[q]; ok {
		return q, true
	}
	if fs.file_imports != nil {
		for upkg in fs.file_imports.using_pkgs {
			uq := pkg_qual(upkg, name, c.arena)
			if _, ok := c.objects[uq]; ok && !c.private_syms[uq] {
				return uq, true
			}
		}
	}
	return "", false
}

resolve_pkg_enum :: proc(c: ^StCompiler, fs: ^FuncScope, name: string) -> (map[string]int, bool) {
	q := pkg_qual(fs.pkg_id, name, c.arena)
	if em, ok := c.enums[q]; ok {
		return em, true
	}
	if fs.file_imports != nil {
		for upkg in fs.file_imports.using_pkgs {
			uq := pkg_qual(upkg, name, c.arena)
			if em, ok := c.enums[uq]; ok && !c.private_syms[uq] {
				return em, true
			}
		}
	}
	return nil, false
}

resolve_pkg_func :: proc(c: ^StCompiler, fs: ^FuncScope, name: string) -> (string, ast.StMethodDecl, bool) {
	q := pkg_qual(fs.pkg_id, name, c.arena)
	if md, ok := c.top_funcs[q]; ok {
		return q, md, true
	}
	if fs.file_imports != nil {
		for upkg in fs.file_imports.using_pkgs {
			uq := pkg_qual(upkg, name, c.arena)
			if md, ok := c.top_funcs[uq]; ok && !c.private_syms[uq] {
				return uq, md, true
			}
		}
	}
	return "", ast.StMethodDecl{}, false
}

resolve_pkg_var :: proc(c: ^StCompiler, fs: ^FuncScope, name: string) -> (string, ast.StFieldDecl, bool) {
	q := pkg_qual(fs.pkg_id, name, c.arena)
	if vd, ok := c.top_vars[q]; ok {
		return q, vd, true
	}
	if fs.file_imports != nil {
		for upkg in fs.file_imports.using_pkgs {
			uq := pkg_qual(upkg, name, c.arena)
			if vd, ok := c.top_vars[uq]; ok && !c.private_syms[uq] {
				return uq, vd, true
			}
		}
	}
	return "", ast.StFieldDecl{}, false
}

emit_load_this :: proc(c: ^StCompiler, fs: ^FuncScope) {
	if b, ok := lookup_local(fs, "this"); ok {
		st_emit(c, .LoadLocal, types.data(i64(b.slot), nil))
		return
	}
	if uv, ok := fs.upvalues["this"]; ok {
		st_emit(c, .LoadUpvalue, types.data(i64(uv), nil))
		return
	}
	fmt.eprintfln("%s: Compile error: 'this' is not available in current scope", fs.filepath)
	os.exit(1)
}

// ============================================================================
// Classes, Objects, Methods, and Lambdas
// ============================================================================

emit_class :: proc(
	c: ^StCompiler,
	qclass: string,
	cls: ast.StClassDecl,
	pkg_id: string,
	filepath: string,
	file_imports: ^FileImports,
) {
	ctor_lbl := fmt.aprintf("ctor$%s", qclass, allocator = c.arena)
	st_emit_label(c, ctor_lbl)

	ctor_fs := make_func_scope(c.arena, pkg_id, filepath, file_imports, qclass, "", true)
	this_slot := bind_local(&ctor_fs, "this", false, false)

	param_slots := make([]int, len(cls.Params), c.arena)
	for p, idx in cls.Params {
		param_slots[idx] = alloc_slot(&ctor_fs)
		_ = p
	}
	for i := len(cls.Params) - 1; i >= 0; i -= 1 {
		st_emit(c, .StoreLocal, types.data(i64(param_slots[i]), nil))
	}

	st_emit(c, .MakeStruct, types.data(qclass, c.arena))
	st_emit(c, .StoreLocal, types.data(i64(this_slot), nil))

	for p, idx in cls.Params {
		st_emit(c, .LoadLocal, types.data(i64(this_slot), nil))
		st_emit(c, .Push, types.data(p.Name, c.arena))
		st_emit(c, .LoadLocal, types.data(i64(param_slots[idx]), nil))
		st_emit(c, .SetField, nil)
	}

	for f in cls.Fields {
		scan_captured_vars_in_expr(f.Init, &ctor_fs.captured_vars, c.arena)
		st_emit(c, .LoadLocal, types.data(i64(this_slot), nil))
		st_emit(c, .Push, types.data(f.Name, c.arena))
		emit_st_expr(c, &ctor_fs, f.Init)
		st_emit(c, .SetField, nil)
	}

	st_emit(c, .LoadLocal, types.data(i64(this_slot), nil))
	st_emit(c, .Return, nil)

	for m in cls.Methods {
		emit_member_method(c, qclass, qclass, "", m, pkg_id, filepath, file_imports)
	}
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

	init_lbl := fmt.aprintf("__init_obj$%s", qobj, allocator = c.arena)
	st_emit_label(c, init_lbl)

	fs := make_func_scope(c.arena, pkg_id, filepath, file_imports, "", qobj, true)
	this_slot := bind_local(&fs, "this", false, false)
	st_emit(c, .Load, types.data(owner_type, c.arena))
	st_emit(c, .StoreLocal, types.data(i64(this_slot), nil))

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
	m: ast.StMethodDecl,
	pkg_id: string,
	filepath: string,
	file_imports: ^FileImports,
) {
	lbl: string
	if !m.HasParens && len(m.Params) == 0 {
		lbl = fmt.aprintf("%s.$get$%s", owner_type, m.Name, allocator = c.arena)
	} else {
		lbl = fmt.aprintf("%s.%s", owner_type, m.Name, allocator = c.arena)
	}
	st_emit_label(c, lbl)

	fs := make_func_scope(c.arena, pkg_id, filepath, file_imports, enclosing_class, enclosing_object, true)
	scan_captured_vars_in_expr(m.Body, &fs.captured_vars, c.arena)

	this_slot := bind_local(&fs, "this", false, false)
	param_slots := make([]int, len(m.Params), c.arena)
	for p, idx in m.Params {
		param_slots[idx] = bind_local(&fs, p.Name, false, false)
	}

	for i := len(m.Params) - 1; i >= 0; i -= 1 {
		st_emit(c, .StoreLocal, types.data(i64(param_slots[i]), nil))
	}
	st_emit(c, .StoreLocal, types.data(i64(this_slot), nil))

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

	fs := make_func_scope(c.arena, pkg_id, filepath, file_imports, "", "", false)
	scan_captured_vars_in_expr(m.Body, &fs.captured_vars, c.arena)

	param_slots := make([]int, len(m.Params), c.arena)
	for p, idx in m.Params {
		param_slots[idx] = bind_local(&fs, p.Name, false, false)
	}
	for i := len(m.Params) - 1; i >= 0; i -= 1 {
		st_emit(c, .StoreLocal, types.data(i64(param_slots[i]), nil))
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
		param_slots[idx] = bind_local(&fs, pname, false, false)
	}
	for i := len(dl.params) - 1; i >= 0; i -= 1 {
		st_emit(c, .StoreLocal, types.data(i64(param_slots[i]), nil))
	}

	emit_st_expr(c, &fs, dl.body)
	st_emit(c, .Return, nil)
}

// ============================================================================
// Owner Member Queries
// ============================================================================

owner_has_field :: proc(c: ^StCompiler, fs: ^FuncScope, name: string) -> bool {
	if fs.enclosing_class != "" {
		if cls, ok := c.classes[fs.enclosing_class]; ok {
			for p in cls.Params {
				if p.Name == name do return true
			}
			for f in cls.Fields {
				if f.Name == name do return true
			}
		}
	}
	if fs.enclosing_object != "" {
		if obj, ok := c.objects[fs.enclosing_object]; ok {
			for f in obj.Fields {
				if f.Name == name do return true
			}
		}
	}
	return false
}

owner_find_method :: proc(c: ^StCompiler, fs: ^FuncScope, name: string) -> (ast.StMethodDecl, string, bool) {
	if fs.enclosing_class != "" {
		if cls, ok := c.classes[fs.enclosing_class]; ok {
			for m in cls.Methods {
				if m.Name == name {
					return m, fs.enclosing_class, true
				}
			}
		}
	}
	if fs.enclosing_object != "" {
		if obj, ok := c.objects[fs.enclosing_object]; ok {
			owner_type := fmt.aprintf("object$%s", fs.enclosing_object, allocator = c.arena)
			for m in obj.Methods {
				if m.Name == name {
					return m, owner_type, true
				}
			}
		}
	}
	return ast.StMethodDecl{}, "", false
}

// ============================================================================
// Expression & Statement Codegen
// ============================================================================

default_data_for_type :: proc(t: ^ast.StType, arena: mem.Allocator) -> types.Data {
	if t == nil {
		return types.data(nil, nil)
	}
	#partial switch nt in t^ {
	case ast.StNamedType:
		switch nt.Name {
		case "Int":     return types.data(i64(0), nil)
		case "Double":  return types.data(f64(0.0), nil)
		case "Boolean": return types.data(false, nil)
		case "Char":    return types.data(rune(0), nil)
		case "String":  return types.data("", arena)
		}
	}
	return types.data(nil, nil)
}

emit_st_block :: proc(c: ^StCompiler, fs: ^FuncScope, stmts: []ast.StStmt) {
	if len(stmts) == 0 {
		st_emit(c, .Push, types.data(nil, nil))
		return
	}
	push_block_scope(fs, c.arena)
	defer pop_block_scope(fs)

	// Pre-bind all local `def`s in this block into boxed cells so mutual recursion works
	for stmt in stmts {
		if ld, is_ld := stmt.(ast.StLocalDefStmt); is_ld {
			st_emit(c, .Push, types.data(nil, nil))
			st_emit(c, .MakeCell, nil)
			slot := bind_local(fs, ld.Method.Name, true, true)
			st_emit(c, .StoreLocal, types.data(i64(slot), nil))
		}
	}

	for stmt, idx in stmts {
		is_last := idx == len(stmts) - 1
		switch s in stmt {
		case ast.StValVarStmt:
			if !s.IsVar && !c.in_comptime_eval {
				if cidx, ok := try_eval_comptime_expr(c, fs, s.Init, false); ok {
					st_emit(c, .PushConst, types.data(i64(cidx), nil))
					slot := bind_local(fs, s.Name, false, false)
					st_emit(c, .StoreLocal, types.data(i64(slot), nil))
					if is_const_deeply_immutable(c, cidx) {
						bind_comptime_local(fs, s.Name, cidx)
					}
					if is_last {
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
			slot := bind_local(fs, s.Name, s.IsVar, boxed)
			st_emit(c, .StoreLocal, types.data(i64(slot), nil))
			if is_last {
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
			emit_lambda(c, fs, lam)
			st_emit(c, .SetCell, nil)
			if is_last {
				st_emit(c, .Push, types.data(nil, nil))
			}
		case ast.StExprStmt:
			emit_st_expr(c, fs, s.Expr)
			if !is_last {
				st_emit(c, .Pop, nil)
			}
		}
	}
}

emit_st_expr :: proc(c: ^StCompiler, fs: ^FuncScope, expr: ^ast.StExpr) {
	if expr == nil {
		st_emit(c, .Push, types.data(nil, nil))
		return
	}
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
	case ast.StIdent:
		emit_ident_read(c, fs, e.Name)
	case ast.StUnary:
		emit_st_expr(c, fs, e.Operand)
		switch e.Op {
		case "-":
			st_emit(c, .Neg, nil)
		case "!":
			st_emit(c, .Not, nil)
		case:
			fmt.eprintfln("%s: Unsupported unary operator: %s", fs.filepath, e.Op)
			os.exit(1)
		}
	case ast.StBinary:
		if e.Op == "&&" {
			false_lbl := st_new_label(c)
			end_lbl := st_new_label(c)
			emit_st_expr(c, fs, e.Left)
			st_emit_jump(c, .JumpIfNot, false_lbl)
			emit_st_expr(c, fs, e.Right)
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
			emit_st_expr(c, fs, e.Right)
			st_emit_jump(c, .Jump, end_lbl)
			st_emit_label(c, true_lbl)
			st_emit(c, .Push, types.data(true, nil))
			st_emit_label(c, end_lbl)
			return
		}
		emit_st_expr(c, fs, e.Left)
		emit_st_expr(c, fs, e.Right)
		switch e.Op {
		case "+":  st_emit(c, .Add, nil)
		case "-":  st_emit(c, .Sub, nil)
		case "*":  st_emit(c, .Mult, nil)
		case "/":  st_emit(c, .Div, nil)
		case "%":  st_emit(c, .Mod, nil)
		case "==": st_emit(c, .Eq, nil)
		case "!=": st_emit(c, .Neq, nil)
		case "<":  st_emit(c, .Lt, nil)
		case "<=": st_emit(c, .Le, nil)
		case ">":  st_emit(c, .Gt, nil)
		case ">=": st_emit(c, .Ge, nil)
		case "::": st_emit(c, .ListCons, nil)
		case:
			fmt.eprintfln("%s: Unsupported binary operator: %s", fs.filepath, e.Op)
			os.exit(1)
		}
	case ast.StAssign:
		emit_assign(c, fs, e)
	case ast.StMember:
		emit_member_read(c, fs, e)
	case ast.StCall:
		emit_call(c, fs, e)
	case ast.StNewArray:
		emit_st_expr(c, fs, e.Size)
		def_val := default_data_for_type(e.ElemType, c.arena)
		st_emit(c, .Push, def_val)
		st_emit(c, .NewArray, nil)
	case ast.StIf:
		if e.ElseBranch == nil {
			skip_lbl := st_new_label(c)
			emit_st_expr(c, fs, e.Cond)
			st_emit_jump(c, .JumpIfNot, skip_lbl)
			emit_st_expr(c, fs, e.ThenBranch)
			st_emit(c, .Pop, nil)
			st_emit_label(c, skip_lbl)
			st_emit(c, .Push, types.data(nil, nil))
		} else {
			else_lbl := st_new_label(c)
			end_lbl := st_new_label(c)
			emit_st_expr(c, fs, e.Cond)
			st_emit_jump(c, .JumpIfNot, else_lbl)
			emit_st_expr(c, fs, e.ThenBranch)
			st_emit_jump(c, .Jump, end_lbl)
			st_emit_label(c, else_lbl)
			emit_st_expr(c, fs, e.ElseBranch)
			st_emit_label(c, end_lbl)
		}
	case ast.StWhile:
		start_lbl := st_new_label(c)
		end_lbl := st_new_label(c)
		st_emit_label(c, start_lbl)
		emit_st_expr(c, fs, e.Cond)
		st_emit_jump(c, .JumpIfNot, end_lbl)
		emit_st_expr(c, fs, e.Body)
		st_emit(c, .Pop, nil)
		st_emit_jump(c, .Jump, start_lbl)
		st_emit_label(c, end_lbl)
		st_emit(c, .Push, types.data(nil, nil))
	case ast.StFor:
		push_block_scope(fs, c.arena)
		coll_slot := alloc_slot(fs)
		len_slot := alloc_slot(fs)
		idx_slot := alloc_slot(fs)
		var_slot := bind_local(fs, e.VarName, false, false)

		emit_st_expr(c, fs, e.Collection)
		st_emit(c, .StoreLocal, types.data(i64(coll_slot), nil))
		st_emit(c, .LoadLocal, types.data(i64(coll_slot), nil))
		st_emit(c, .Len, nil)
		st_emit(c, .StoreLocal, types.data(i64(len_slot), nil))
		st_emit(c, .Push, types.data(i64(0), nil))
		st_emit(c, .StoreLocal, types.data(i64(idx_slot), nil))

		start_lbl := st_new_label(c)
		end_lbl := st_new_label(c)
		st_emit_label(c, start_lbl)
		st_emit(c, .LoadLocal, types.data(i64(idx_slot), nil))
		st_emit(c, .LoadLocal, types.data(i64(len_slot), nil))
		st_emit(c, .Lt, nil)
		st_emit_jump(c, .JumpIfNot, end_lbl)

		st_emit(c, .LoadLocal, types.data(i64(coll_slot), nil))
		st_emit(c, .LoadLocal, types.data(i64(idx_slot), nil))
		st_emit(c, .GetIndex, nil)
		st_emit(c, .StoreLocal, types.data(i64(var_slot), nil))

		emit_st_expr(c, fs, e.Body)
		st_emit(c, .Pop, nil)

		st_emit(c, .LoadLocal, types.data(i64(idx_slot), nil))
		st_emit(c, .Push, types.data(i64(1), nil))
		st_emit(c, .Add, nil)
		st_emit(c, .StoreLocal, types.data(i64(idx_slot), nil))
		st_emit_jump(c, .Jump, start_lbl)

		st_emit_label(c, end_lbl)
		pop_block_scope(fs)
		st_emit(c, .Push, types.data(nil, nil))
	case ast.StMatch:
		emit_match(c, fs, e)
	case ast.StLambda:
		emit_lambda(c, fs, e)
	case ast.StComptime:
		if c.in_comptime_eval {
			emit_st_expr(c, fs, e.Body)
		} else {
			cidx, _ := try_eval_comptime_expr(c, fs, e.Body, true)
			st_emit(c, .PushConst, types.data(i64(cidx), nil))
		}
	case ast.StReturn:
		if e.Value != nil {
			emit_st_expr(c, fs, e.Value)
		} else {
			st_emit(c, .Push, types.data(nil, nil))
		}
		st_emit(c, .Return, nil)
	case ast.StBlock:
		emit_st_block(c, fs, e.Stmts)
	}
}

is_shadowed :: proc(c: ^StCompiler, fs: ^FuncScope, name: string) -> bool {
	if _, ok := lookup_local(fs, name); ok do return true
	if _, ok := fs.upvalues[name]; ok do return true
	if fs.has_this && owner_has_field(c, fs, name) do return true
	return false
}

emit_top_func_eta :: proc(c: ^StCompiler, fs: ^FuncScope, qfunc: string, md: ast.StMethodDecl) {
	if !md.HasParens && len(md.Params) == 0 {
		st_emit_jump(c, .Call, fmt.aprintf("top$%s", qfunc, allocator = c.arena))
		return
	}
	lbl := st_new_lambda_label(c)
	lbl_body := fmt.aprintf("top$%s", qfunc, allocator = c.arena)
	// Emit tiny wrapper lambda calling `top$<qfunc>` directly
	pnames := make([]string, len(md.Params), c.arena)
	for p, pi in md.Params {
		pnames[pi] = p.Name
	}
	// Synthesize wrapper body expression if in current/using scope, or emit direct thunk
	wrapper_stmts := make([]ast.StStmt, 0, c.arena)
	_ = wrapper_stmts
	// Direct thunk lambda: pops params in reverse and re-pushes in order, calls lbl_body
	append(&c.pending_lambdas, DeferredLambda{
		label        = lbl,
		params       = pnames,
		body         = make_direct_top_call_thunk(qfunc, pnames, c.arena),
		pkg_id       = fs.pkg_id,
		filepath     = fs.filepath,
		file_imports = fs.file_imports,
	})
	_ = lbl_body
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
	fmt.eprintfln("%s: Compile error: undefined identifier '%s'", fs.filepath, name)
	os.exit(1)
}

emit_member_read :: proc(c: ^StCompiler, fs: ^FuncScope, m: ast.StMember) {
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
			fmt.eprintfln("%s: Compile error: '%s' not found in package '%s'", fs.filepath, m.Member, id.Name)
			os.exit(1)
		}
		// Unqualified `Enum.Case` or pure `Object.valField`
		if !is_shadowed(c, fs, id.Name) {
			if emap, is_enum := resolve_pkg_enum(c, fs, id.Name); is_enum {
				if arity, has_case := emap[m.Member]; has_case && arity == 0 {
					st_emit(c, .Push, types.data(i64(0), nil))
					st_emit(c, .MakeVariant, types.data(m.Member, c.arena))
					return
				}
			}
			if qobj, is_obj := resolve_pkg_object(c, fs, id.Name); is_obj {
				fkey := fmt.aprintf("%s.%s", qobj, m.Member, allocator = c.arena)
				if cidx, is_ct := c.comptime_obj_fields[fkey]; is_ct {
					st_emit(c, .PushConst, types.data(i64(cidx), nil))
					return
				}
			}
		}
	}

	// 2. `pkg.Enum.Case` (0-arg variant in imported package)
	if inner_mem, is_mem := m.Object^.(ast.StMember); is_mem {
		if pkg_id_node, is_id := inner_mem.Object^.(ast.StIdent); is_id {
			if target_pkg, is_pkg := resolve_import_alias(c, fs, pkg_id_node.Name); is_pkg {
				qenum := pkg_qual(target_pkg, inner_mem.Member, c.arena)
				if emap, is_enum := c.enums[qenum]; is_enum {
					check_pkg_visibility(c, fs, target_pkg, qenum, inner_mem.Member)
					if arity, has_case := emap[m.Member]; has_case && arity == 0 {
						st_emit(c, .Push, types.data(i64(0), nil))
						st_emit(c, .MakeVariant, types.data(m.Member, c.arena))
						return
					}
				}
			}
		}
	}

	emit_st_expr(c, fs, m.Object)
	st_emit(c, .GetMember, types.data(m.Member, c.arena))
}

emit_call :: proc(c: ^StCompiler, fs: ^FuncScope, call: ast.StCall) {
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
		if name == "println" && len(call.Args) == 1 {
			emit_st_expr(c, fs, call.Args[0])
			st_emit(c, .PrintLn, nil)
			st_emit(c, .Push, types.data(nil, nil))
			return
		}
		if name == "__str" && len(call.Args) == 1 {
			emit_st_expr(c, fs, call.Args[0])
			st_emit(c, .ToString, nil)
			return
		}
		if _, ok := lookup_local(fs, name); ok {
			emit_ident_read(c, fs, name)
			for arg in call.Args {
				emit_st_expr(c, fs, arg)
			}
			st_emit(c, .CallValue, types.data(i64(len(call.Args)), nil))
			return
		}
		if _, ok := fs.upvalues[name]; ok {
			emit_ident_read(c, fs, name)
			for arg in call.Args {
				emit_st_expr(c, fs, arg)
			}
			st_emit(c, .CallValue, types.data(i64(len(call.Args)), nil))
			return
		}
		if fs.has_this {
			if _, owner_type, has_m := owner_find_method(c, fs, name); has_m {
				emit_load_this(c, fs)
				for arg in call.Args {
					emit_st_expr(c, fs, arg)
				}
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
		if qcls, is_cls := resolve_pkg_class(c, fs, name); is_cls {
			for arg in call.Args {
				emit_st_expr(c, fs, arg)
			}
			ctor_lbl := fmt.aprintf("ctor$%s", qcls, allocator = c.arena)
			st_emit_jump(c, .Call, ctor_lbl)
			return
		}
		if qfunc, _, is_tf := resolve_pkg_func(c, fs, name); is_tf {
			for arg in call.Args {
				emit_st_expr(c, fs, arg)
			}
			tf_lbl := fmt.aprintf("top$%s", qfunc, allocator = c.arena)
			st_emit_jump(c, .Call, tf_lbl)
			return
		}
		if qvar, _, is_tv := resolve_pkg_var(c, fs, name); is_tv {
			gname := fmt.aprintf("topvar$%s", qvar, allocator = c.arena)
			st_emit(c, .Load, types.data(gname, c.arena))
			for arg in call.Args {
				emit_st_expr(c, fs, arg)
			}
			st_emit(c, .CallValue, types.data(i64(len(call.Args)), nil))
			return
		}
		fmt.eprintfln("%s: Compile error: unknown function or constructor '%s'", fs.filepath, name)
		os.exit(1)
	}

	// 2. Member call `obj.method(args...)` / `pkg.Symbol(args...)` / `pkg.Enum.Case(args...)`
	if mem_callee, is_mem := call.Callee^.(ast.StMember); is_mem {
		if id, is_id := mem_callee.Object^.(ast.StIdent); is_id {
			// 2a. `pkg.Class(...)`, `pkg.func(...)`, `pkg.closureVar(...)`
			if target_pkg, is_pkg := resolve_import_alias(c, fs, id.Name); is_pkg {
				q := pkg_qual(target_pkg, mem_callee.Member, c.arena)
				check_pkg_visibility(c, fs, target_pkg, q, mem_callee.Member)
				if _, is_cls := c.classes[q]; is_cls {
					for arg in call.Args {
						emit_st_expr(c, fs, arg)
					}
					ctor_lbl := fmt.aprintf("ctor$%s", q, allocator = c.arena)
					st_emit_jump(c, .Call, ctor_lbl)
					return
				}
				if _, is_tf := c.top_funcs[q]; is_tf {
					for arg in call.Args {
						emit_st_expr(c, fs, arg)
					}
					tf_lbl := fmt.aprintf("top$%s", q, allocator = c.arena)
					st_emit_jump(c, .Call, tf_lbl)
					return
				}
				if _, is_tv := c.top_vars[q]; is_tv {
					gname := fmt.aprintf("topvar$%s", q, allocator = c.arena)
					st_emit(c, .Load, types.data(gname, c.arena))
					for arg in call.Args {
						emit_st_expr(c, fs, arg)
					}
					st_emit(c, .CallValue, types.data(i64(len(call.Args)), nil))
					return
				}
				fmt.eprintfln("%s: Compile error: unknown function or class '%s' in package '%s'", fs.filepath, mem_callee.Member, id.Name)
				os.exit(1)
			}
			// 2b. `Math.sqrt(x)` and unqualified `Enum.Case(args...)`
			if !is_shadowed(c, fs, id.Name) {
				if id.Name == "Math" && mem_callee.Member == "sqrt" && len(call.Args) == 1 {
					emit_st_expr(c, fs, call.Args[0])
					st_emit(c, .Sqrt, nil)
					return
				}
				if emap, is_enum := resolve_pkg_enum(c, fs, id.Name); is_enum {
					if _, has_case := emap[mem_callee.Member]; has_case {
						for arg in call.Args {
							emit_st_expr(c, fs, arg)
						}
						st_emit(c, .Push, types.data(i64(len(call.Args)), nil))
						st_emit(c, .MakeVariant, types.data(mem_callee.Member, c.arena))
						return
					}
				}
			}
		}

		// 2c. `pkg.Enum.Case(args...)`
		if inner_mem, is_inner_mem := mem_callee.Object^.(ast.StMember); is_inner_mem {
			if pkg_node, is_id := inner_mem.Object^.(ast.StIdent); is_id {
				if target_pkg, is_pkg := resolve_import_alias(c, fs, pkg_node.Name); is_pkg {
					qenum := pkg_qual(target_pkg, inner_mem.Member, c.arena)
					if emap, is_enum := c.enums[qenum]; is_enum {
						check_pkg_visibility(c, fs, target_pkg, qenum, inner_mem.Member)
						if _, has_case := emap[mem_callee.Member]; has_case {
							for arg in call.Args {
								emit_st_expr(c, fs, arg)
							}
							st_emit(c, .Push, types.data(i64(len(call.Args)), nil))
							st_emit(c, .MakeVariant, types.data(mem_callee.Member, c.arena))
							return
						}
					}
				}
			}
		}

		// 2d. General receiver method call (also handles `pkg.SingletonObj.method(...)`)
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
	case "+=": st_emit(c, .Add, nil)
	case "-=": st_emit(c, .Sub, nil)
	case:
		fmt.eprintfln("Unsupported assignment op: %s", op)
		os.exit(1)
	}
}

emit_assign :: proc(c: ^StCompiler, fs: ^FuncScope, a: ast.StAssign) {
	#partial switch t in a.Target^ {
	case ast.StIdent:
		name := t.Name
		if b, ok := lookup_local(fs, name); ok {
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
			st_emit(c, .Push, types.data(nil, nil))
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
			st_emit(c, .Push, types.data(nil, nil))
			return
		}
		if fs.has_this && owner_has_field(c, fs, name) {
			emit_load_this(c, fs)
			st_emit(c, .Push, types.data(name, c.arena))
			if a.Op == "=" {
				emit_st_expr(c, fs, a.Value)
			} else {
				emit_load_this(c, fs)
				st_emit(c, .GetMember, types.data(name, c.arena))
				emit_st_expr(c, fs, a.Value)
				emit_compound_op(c, a.Op)
			}
			st_emit(c, .SetField, nil)
			st_emit(c, .Push, types.data(nil, nil))
			return
		}
		if qvar, _, ok := resolve_pkg_var(c, fs, name); ok {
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
			st_emit(c, .Push, types.data(nil, nil))
			return
		}
		fmt.eprintfln("%s: Compile error: invalid assignment to '%s'", fs.filepath, name)
		os.exit(1)

	case ast.StMember:
		// Assignment to imported package-level `var`: `pkg.counter = ...`
		if id, is_id := t.Object^.(ast.StIdent); is_id {
			if target_pkg, is_pkg := resolve_import_alias(c, fs, id.Name); is_pkg {
				qvar := pkg_qual(target_pkg, t.Member, c.arena)
				check_pkg_visibility(c, fs, target_pkg, qvar, t.Member)
				if _, is_tv := c.top_vars[qvar]; is_tv {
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
					st_emit(c, .Push, types.data(nil, nil))
					return
				}
			}
		}

		obj_slot := alloc_slot(fs)
		emit_st_expr(c, fs, t.Object)
		st_emit(c, .StoreLocal, types.data(i64(obj_slot), nil))
		st_emit(c, .LoadLocal, types.data(i64(obj_slot), nil))
		st_emit(c, .Push, types.data(t.Member, c.arena))
		if a.Op == "=" {
			emit_st_expr(c, fs, a.Value)
		} else {
			st_emit(c, .LoadLocal, types.data(i64(obj_slot), nil))
			st_emit(c, .GetMember, types.data(t.Member, c.arena))
			emit_st_expr(c, fs, a.Value)
			emit_compound_op(c, a.Op)
		}
		st_emit(c, .SetField, nil)
		st_emit(c, .Push, types.data(nil, nil))

	case ast.StCall:
		if len(t.Args) != 1 {
			fmt.eprintfln("%s: Compile error: indexed assignment requires 1 index", fs.filepath)
			os.exit(1)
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
			st_emit(c, .GetIndex, nil)
			emit_st_expr(c, fs, a.Value)
			emit_compound_op(c, a.Op)
			st_emit(c, .SetIndex, nil)
		}
		st_emit(c, .Push, types.data(nil, nil))

	case:
		fmt.eprintfln("%s: Compile error: unsupported assignment target", fs.filepath)
		os.exit(1)
	}
}

emit_match :: proc(c: ^StCompiler, fs: ^FuncScope, m: ast.StMatch) {
	scrut_slot := alloc_slot(fs)
	emit_st_expr(c, fs, m.Scrutinee)
	st_emit(c, .StoreLocal, types.data(i64(scrut_slot), nil))

	end_lbl := st_new_label(c)
	for mc in m.Cases {
		next_lbl := st_new_label(c)
		push_block_scope(fs, c.arena)
		switch pat in mc.Pattern {
		case ast.StVariantPattern:
			st_emit(c, .LoadLocal, types.data(i64(scrut_slot), nil))
			st_emit(c, .MatchTag, types.data(pat.TagName, c.arena))
			st_emit_jump(c, .JumpIfNot, next_lbl)
			for bname, bidx in pat.Bindings {
				if bname != "_" {
					bslot := bind_local(fs, bname, false, false)
					st_emit(c, .LoadLocal, types.data(i64(scrut_slot), nil))
					st_emit(c, .GetVariantField, types.data(i64(bidx), nil))
					st_emit(c, .StoreLocal, types.data(i64(bslot), nil))
				}
			}
			emit_st_expr(c, fs, mc.Body)
			st_emit_jump(c, .Jump, end_lbl)
		case ast.StWildcardPattern:
			if pat.Name != "_" && pat.Name != "" {
				bslot := bind_local(fs, pat.Name, false, false)
				st_emit(c, .LoadLocal, types.data(i64(scrut_slot), nil))
				st_emit(c, .StoreLocal, types.data(i64(bslot), nil))
			}
			emit_st_expr(c, fs, mc.Body)
			st_emit_jump(c, .Jump, end_lbl)
		case ast.StLitPattern:
			st_emit(c, .LoadLocal, types.data(i64(scrut_slot), nil))
			emit_st_expr(c, fs, pat.Lit)
			st_emit(c, .Eq, nil)
			st_emit_jump(c, .JumpIfNot, next_lbl)
			emit_st_expr(c, fs, mc.Body)
			st_emit_jump(c, .Jump, end_lbl)
		}
		pop_block_scope(fs)
		st_emit_label(c, next_lbl)
	}
	st_emit(c, .Push, types.data(nil, nil))
	st_emit_label(c, end_lbl)
}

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
		} else if uv_idx, ok := fs.upvalues[cap_name]; ok {
			st_emit(c, .LoadUpvalue, types.data(i64(uv_idx), nil))
		}
	}
	st_emit(c, .Push, types.data(i64(len(captures)), nil))
	st_emit_jump(c, .MakeClosure, lbl)
}

// ============================================================================
// Free-Variable & Captured-Var Analysis Helpers
// ============================================================================

clone_bool_map :: proc(src: map[string]bool, arena: mem.Allocator) -> map[string]bool {
	dst := make(map[string]bool, allocator = arena)
	for k, v in src {
		dst[k] = v
	}
	return dst
}

collect_free_mentions :: proc(
	expr: ^ast.StExpr,
	bound: map[string]bool,
	out: ^map[string]bool,
	arena: mem.Allocator,
) {
	if expr == nil do return
	switch e in expr^ {
	case ast.StIntLit, ast.StFloatLit, ast.StBoolLit, ast.StCharLit, ast.StStringLit, ast.StNilLit:
		return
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
		collect_free_mentions(e.Collection, bound, out, arena)
		inner := clone_bool_map(bound, arena)
		inner[e.VarName] = true
		collect_free_mentions(e.Body, inner, out, arena)
	case ast.StMatch:
		collect_free_mentions(e.Scrutinee, bound, out, arena)
		for mc in e.Cases {
			inner := clone_bool_map(bound, arena)
			#partial switch pat in mc.Pattern {
			case ast.StVariantPattern:
				for b in pat.Bindings {
					inner[b] = true
				}
			case ast.StWildcardPattern:
				if pat.Name != "_" && pat.Name != "" {
					inner[pat.Name] = true
				}
			case ast.StLitPattern:
				collect_free_mentions(pat.Lit, bound, out, arena)
			}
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
				inner[s.Name] = true
			case ast.StLocalDefStmt:
				def_inner := clone_bool_map(inner, arena)
				for p in s.Method.Params {
					def_inner[p.Name] = true
				}
				collect_free_mentions(s.Method.Body, def_inner, out, arena)
			case ast.StExprStmt:
				collect_free_mentions(s.Expr, inner, out, arena)
			}
		}
	}
}

scan_captured_vars_in_expr :: proc(expr: ^ast.StExpr, captured: ^map[string]bool, arena: mem.Allocator) {
	if expr == nil do return
	#partial switch e in expr^ {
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
		scan_captured_vars_in_expr(e.Collection, captured, arena)
		scan_captured_vars_in_expr(e.Body, captured, arena)
	case ast.StMatch:
		scan_captured_vars_in_expr(e.Scrutinee, captured, arena)
		for mc in e.Cases {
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
					bound[p.Name] = true
				}
				collect_free_mentions(s.Method.Body, bound, captured, arena)
				scan_captured_vars_in_expr(s.Method.Body, captured, arena)
			case ast.StExprStmt:
				scan_captured_vars_in_expr(s.Expr, captured, arena)
			}
		}
	}
}
