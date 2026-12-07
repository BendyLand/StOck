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
// Multi-Package StOck (.st) Compiler -> Stack Machine VM Bytecode
// ============================================================================

DeclSiteInfo :: struct {
	pkg_id:       string,
	filepath:     string,
	file_imports: ^FileImports,
}

RegisteredTrait :: struct {
	decl: ast.StTraitDecl,
	site: DeclSiteInfo,
}

DeferredLambda :: struct {
	label:            string,
	params:           []string,
	body:             ^ast.StExpr,
	captures:         []string,
	boxed_upvalues:   map[string]bool,
	enclosing_class:  string,
	enclosing_object: string,
	enclosing_enum:   string,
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
	traits:              map[string]RegisteredTrait,
	objects:             map[string]ast.StObjectDecl,
	enum_decls:          map[string]ast.StEnumDecl,
	enums:               map[string]map[string]ast.StEnumCase,
	type_aliases:        map[string]^ast.StType,
	type_alias_decls:    map[string]ast.StTypeAliasDecl,
	top_funcs:           map[string]ast.StMethodDecl,
	top_vars:            map[string]ast.StFieldDecl,
	decl_sites:          map[string]DeclSiteInfo,
	comptime_vars:       map[string]int,             // qvar -> const_idx
	comptime_obj_fields: map[string]int,             // "qobj.field" -> const_idx
	pure_objects:        map[string]int,             // qobj -> const_idx
	private_syms:        map[string]bool,
	pkg_display:         map[string]string,          // pkg_id -> declared package name
	main_func_key:       string,                     // qualified key of root package's @main
	test_labels:         map[string]string,          // "top$<q>" or "obj$<q>.<m>" -> "test$0000$<name>"
	test_counter:        int,
	lambda_counter:      int,
	pending_lambdas:     [dynamic]DeferredLambda,
	in_comptime_eval:    bool,
}

LocalBinding :: struct {
	slot:        int,
	is_var:      bool,
	boxed:       bool,
	type_qkey:   string,
	static_type: ^ast.StType,
}

FuncScope :: struct {
	pkg_id:               string,
	filepath:             string,
	file_imports:         ^FileImports,
	enclosing_class:      string,
	enclosing_object:     string,
	enclosing_enum:       string,
	has_this:             bool,
	in_ctor:              bool,
	next_slot:            int,
	scopes:               [dynamic]map[string]LocalBinding,
	local_defs:           [dynamic]map[string]ast.StMethodDecl,
	comptime_locals:      [dynamic]map[string]int,
	upvalues:             map[string]int,
	boxed_upvalues:       map[string]bool,
	captured_vars:        map[string]bool,
	active_type_params:   map[string]bool,
	return_type:          ^ast.StType,
	loop_break_labels:    [dynamic]string,
	loop_continue_labels: [dynamic]string,
	defer_scopes:         [dynamic][dynamic]^ast.StExpr,
	loop_defer_depths:    [dynamic]int,
}

pkg_qual :: proc(pkg_id: string, name: string, arena: mem.Allocator) -> string {
	if pkg_id == "" {
		return name
	}
	return fmt.aprintf("%s/%s", pkg_id, name, allocator = arena)
}

CompiledBundle :: struct {
	bytecode: ^[dynamic]^inst.Instruction,
	methods:  map[string]int,
	consts:   []heap.ConstEntry,
}

is_existing_star_archive :: proc(filepath: string, arena: mem.Allocator) -> bool {
	if os.is_dir(filepath) {
		return false
	}
	if inst.is_star_filepath(filepath) {
		return true
	}
	raw, err := os.read_entire_file(filepath, arena)
	if err != nil {
		return false
	}
	return inst.has_star_magic(raw)
}

// Compiles a `.st` file or package directory and writes the resolved `.star` bytecode archive.
compile_to_star :: proc(input_path: string, out_path: string, arena: mem.Allocator) -> string {
	target_out := out_path if out_path != "" else inst.default_star_output_path(input_path, arena)

	if is_existing_star_archive(input_path, arena) {
		bc, methods, consts := inst.read_star_file(input_path, arena)
		defer delete(methods)
		inst.write_star_file(target_out, bc[:], methods, consts, arena)
		return target_out
	}

	emitter := compile_file(input_path, arena)
	bytecode, label_map := inst.resolve_labels_with_map(emitter.code[:], arena, emitter.consts[:])
	defer delete(label_map)

	inst.write_star_file(target_out, bytecode[:], label_map, emitter.consts[:], arena)
	return target_out
}

// Loads a precompiled `.star` archive directly, or compiles `.st` source/package on the fly.
load_or_compile_target :: proc(filepath: string, arena: mem.Allocator) -> CompiledBundle {
	if is_existing_star_archive(filepath, arena) {
		bc, methods, consts := inst.read_star_file(filepath, arena)
		return CompiledBundle{
			bytecode = bc,
			methods  = methods,
			consts   = consts,
		}
	}

	emitter := compile_file(filepath, arena)
	bc, label_map := inst.resolve_labels_with_map(emitter.code[:], arena, emitter.consts[:])
	return CompiledBundle{
		bytecode = bc,
		methods  = label_map,
		consts   = emitter.consts[:],
	}
}

compile_file :: proc(filepath: string, arena: mem.Allocator) -> ^BytecodeEmitter {
	units := load_package_graph_from_entry(filepath, arena)
	return compile_package_units(units, arena)
}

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
		if p.Default != nil {
			collect_free_mentions(p.Default, bound, &mentions, c.arena)
		}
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
	em, _ := compile_package_units_detailed(units, arena)
	return em
}

compile_package_units_detailed :: proc(units: []^PackageUnit, arena: mem.Allocator) -> (^BytecodeEmitter, ^StCompiler) {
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
		traits              = make(map[string]RegisteredTrait, allocator = arena),
		objects             = make(map[string]ast.StObjectDecl, allocator = arena),
		enum_decls          = make(map[string]ast.StEnumDecl, allocator = arena),
		enums               = make(map[string]map[string]ast.StEnumCase, allocator = arena),
		type_aliases        = make(map[string]^ast.StType, allocator = arena),
		type_alias_decls    = make(map[string]ast.StTypeAliasDecl, allocator = arena),
		top_funcs           = make(map[string]ast.StMethodDecl, allocator = arena),
		top_vars            = make(map[string]ast.StFieldDecl, allocator = arena),
		decl_sites          = make(map[string]DeclSiteInfo, allocator = arena),
		comptime_vars       = make(map[string]int, allocator = arena),
		comptime_obj_fields = make(map[string]int, allocator = arena),
		pure_objects        = make(map[string]int, allocator = arena),
		private_syms        = make(map[string]bool, allocator = arena),
		pkg_display         = make(map[string]string, allocator = arena),
		test_labels         = make(map[string]string, allocator = arena),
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
			site := DeclSiteInfo{pkg_id = unit.id, filepath = fp, file_imports = &lf.imports}
			for decl in lf.prog.Decls {
				switch d in decl {
				case ast.StClassDecl:
					q := pkg_qual(unit.id, d.Name, arena)
					c.classes[q] = d
					c.decl_sites[q] = site
					if d.IsPrivate do c.private_syms[q] = true
				case ast.StTraitDecl:
					q := pkg_qual(unit.id, d.Name, arena)
					c.traits[q] = RegisteredTrait{decl = d, site = site}
					c.decl_sites[q] = site
					if d.IsPrivate do c.private_syms[q] = true
				case ast.StObjectDecl:
					q := pkg_qual(unit.id, d.Name, arena)
					c.objects[q] = d
					c.decl_sites[q] = site
					if d.IsPrivate do c.private_syms[q] = true
					append(&object_order, ObjectInitItem{
						qkey         = q,
						decl         = d,
						pkg_id       = unit.id,
						filepath     = fp,
						file_imports = &lf.imports,
					})
					if unit.is_root {
						for m in d.Methods {
							if m.IsTest {
								if len(m.Params) != 0 {
									compile_error(fp, "@test method '%s.%s' must take 0 parameters", d.Name, m.Name)
								}
								disp := fmt.aprintf("%s :: %s", d.Name, m.TestLabel, allocator = arena) if m.TestLabel != "" else fmt.aprintf("%s.%s", d.Name, m.Name, allocator = arena)
								tkey := fmt.aprintf("obj$%s.%s", q, m.Name, allocator = arena)
								c.test_labels[tkey] = fmt.aprintf("test$%04d$%s", c.test_counter, disp, allocator = arena)
								c.test_counter += 1
							}
						}
					}
				case ast.StEnumDecl:
					q := pkg_qual(unit.id, d.Name, arena)
					cmap := make(map[string]ast.StEnumCase, allocator = arena)
					for ec in d.Cases {
						cmap[ec.Name] = ec
					}
					c.enums[q] = cmap
					c.enum_decls[q] = d
					c.decl_sites[q] = site
					if d.IsPrivate do c.private_syms[q] = true
				case ast.StTypeAliasDecl:
					q := pkg_qual(unit.id, d.Name, arena)
					c.type_aliases[q] = d.Target
					c.type_alias_decls[q] = d
					c.decl_sites[q] = site
					if d.IsPrivate do c.private_syms[q] = true
				case ast.StMethodDecl:
					q := pkg_qual(unit.id, d.Name, arena)
					c.top_funcs[q] = d
					c.decl_sites[q] = site
					if d.IsPrivate do c.private_syms[q] = true
					if unit.is_root && (d.IsMain || (c.main_func_key == "" && d.Name == "main")) {
						c.main_func_key = q
					}
					if unit.is_root && d.IsTest {
						if len(d.Params) != 0 {
							compile_error(fp, "@test function '%s' must take 0 parameters", d.Name)
						}
						disp := d.TestLabel if d.TestLabel != "" else d.Name
						tkey := fmt.aprintf("top$%s", q, allocator = arena)
						c.test_labels[tkey] = fmt.aprintf("test$%04d$%s", c.test_counter, disp, allocator = arena)
						c.test_counter += 1
					}
				case ast.StFieldDecl:
					if d.Pattern != nil {
						bound_names := make(map[string]bool, allocator = arena)
						collect_pattern_bindings(d.Pattern^, &bound_names)
						for bname in bound_names {
							q := pkg_qual(unit.id, bname, arena)
							c.top_vars[q] = ast.StFieldDecl{
								Name      = bname,
								IsVar     = true, // evaluated in Stage 5b destructuring
								IsPrivate = d.IsPrivate,
							}
							c.decl_sites[q] = site
							if d.IsPrivate do c.private_syms[q] = true
						}
					} else {
						q := pkg_qual(unit.id, d.Name, arena)
						c.top_vars[q] = d
						c.decl_sites[q] = site
						if d.IsPrivate do c.private_syms[q] = true
					}
				case ast.StTopExpr:
					// executed in Stage 5b
				}
			}
		}
	}

	// Stage 1: Emit all classes, objects, enum methods, trait defaults, and pure helper `def`s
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
					emit_object_methods(&c, q, d, unit.id, fp, &lf.imports)
				case ast.StEnumDecl:
					q := pkg_qual(unit.id, d.Name, arena)
					emit_enum_methods(&c, q, d, unit.id, fp, &lf.imports)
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
		inherited_fields := collect_inherited_trait_fields(&c, item.pkg_id, item.file_imports, item.decl.Extends, item.decl.Fields)
		can_pure_obj := len(inherited_fields) == 0
		for f in item.decl.Fields {
			if f.IsVar || f.Pattern != nil {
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
			obj_fs := make_func_scope(arena, item.pkg_id, item.filepath, item.file_imports, "", "", "", false)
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
			file_fs := make_func_scope(arena, unit.id, fp, &lf.imports, "", "", "", false)
			for decl in lf.prog.Decls {
				#partial switch d in decl {
				case ast.StFieldDecl:
					if !d.IsVar && d.Pattern == nil {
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

	// Stage 4: Emit `@main` entrypoint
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
	// 5b. Per package in dependency order: package-level `val`/`var`s that this package's
	// objects read during initialization, then the objects themselves, then all remaining
	// package-level initializers and top-level statements (in declaration order).
	for unit in units {
		mentions := make(map[string]bool, allocator = arena)
		no_bound := make(map[string]bool, allocator = arena)
		for item in object_order {
			if item.pkg_id != unit.id do continue
			if _, is_pure := c.pure_objects[item.qkey]; is_pure do continue
			for f in item.decl.Fields {
				collect_free_mentions(f.Init, no_bound, &mentions, arena)
			}
		}
		early := make(map[string]bool, allocator = arena)
		for &lf in unit.files {
			for decl in lf.prog.Decls {
				if d, is_f := decl.(ast.StFieldDecl); is_f && d.Pattern == nil && mentions[d.Name] {
					early[d.Name] = true
				}
			}
		}

		for phase in 0 ..< 2 {
			if phase == 1 {
				for item in object_order {
					if item.pkg_id != unit.id do continue
					if _, is_pure := c.pure_objects[item.qkey]; !is_pure {
						init_lbl := fmt.aprintf("__init_obj$%s", item.qkey, allocator = arena)
						st_emit_jump(&c, .Call, init_lbl)
						st_emit(&c, .Pop, nil)
					}
				}
			}
			for &lf in unit.files {
				has_file_exec := false
				for decl in lf.prog.Decls {
					#partial switch d in decl {
					case ast.StFieldDecl:
						if phase == 1 || (d.Pattern == nil && early[d.Name]) do has_file_exec = true
					case ast.StTopExpr:
						if phase == 1 do has_file_exec = true
					}
				}
				if !has_file_exec do continue

				fp := lf.prog.Filepath if lf.prog.Filepath != "" else "<input>"
				fs := make_func_scope(arena, unit.id, fp, &lf.imports, "", "", "", false)
				for decl in lf.prog.Decls {
					if !decl_in_phase(decl, phase, early) do continue
					#partial switch d in decl {
					case ast.StFieldDecl:
						if d.Pattern != nil {
							scan_captured_vars_in_expr(d.Init, &fs.captured_vars, arena)
						} else {
							q := pkg_qual(unit.id, d.Name, arena)
							if _, is_ct := c.comptime_vars[q]; !is_ct {
								scan_captured_vars_in_expr(d.Init, &fs.captured_vars, arena)
							}
						}
					case ast.StTopExpr:
						scan_captured_vars_in_expr(d.Expr, &fs.captured_vars, arena)
					}
				}
				for decl in lf.prog.Decls {
					if !decl_in_phase(decl, phase, early) do continue
					#partial switch d in decl {
					case ast.StFieldDecl:
						if d.Pattern != nil {
							val_slot := alloc_slot(&fs)
							emit_st_expr(&c, &fs, d.Init)
							st_emit(&c, .StoreLocal, types.data(i64(val_slot), nil))
							fail_lbl := st_new_label(&c)
							ok_lbl := st_new_label(&c)
							emit_pattern_match(&c, &fs, d.Pattern^, val_slot, fail_lbl, false)
							st_emit_jump(&c, .Jump, ok_lbl)
							st_emit_label(&c, fail_lbl)
							st_emit(&c, .Push, types.data(false, nil))
							st_emit(&c, .Assert, types.data("Top-level pattern destructuring failed to match", arena))
							st_emit_label(&c, ok_lbl)

							bound_names := make(map[string]bool, allocator = arena)
							collect_pattern_bindings(d.Pattern^, &bound_names)
							for bname in bound_names {
								if lb, ok_b := lookup_local(&fs, bname); ok_b {
									q := pkg_qual(unit.id, bname, arena)
									gname := fmt.aprintf("topvar$%s", q, allocator = arena)
									st_emit(&c, .LoadLocal, types.data(i64(lb.slot), nil))
									st_emit(&c, .Push, types.data(gname, arena))
									st_emit(&c, .Store, nil)
								}
							}
						} else {
							q := pkg_qual(unit.id, d.Name, arena)
							gname := fmt.aprintf("topvar$%s", q, allocator = arena)
							if d.Type != nil && d.Init != nil {
								check_type_assignable(&c, &fs, d.Type, d.Init, fmt.aprintf("declaration of '%s'", d.Name, allocator = arena))
							}
							if cidx, is_ct := c.comptime_vars[q]; is_ct {
								st_emit(&c, .PushConst, types.data(i64(cidx), nil))
							} else {
								emit_st_expr(&c, &fs, d.Init)
							}
							st_emit(&c, .Push, types.data(gname, arena))
							st_emit(&c, .Store, nil)
						}
					case ast.StTopExpr:
						emit_st_expr(&c, &fs, d.Expr)
						st_emit(&c, .Pop, nil)
					}
				}
			}
		}
	}

	// 5c. Invoke root package's `@main` entrypoint if present
	if c.main_func_key != "" {
		st_emit_label(&c, "__entry_main")
		if md, has_md := c.top_funcs[c.main_func_key]; has_md && len(md.Params) == 1 {
			st_emit(&c, .Push, types.data(i64(0), nil))
			st_emit(&c, .MakeVariant, types.data("Sys#Module", arena))
			st_emit(&c, .InvokeMethod, types.data("args:0", arena))
		}
		main_lbl := fmt.aprintf("top$%s", c.main_func_key, allocator = arena)
		st_emit_jump(&c, .Call, main_lbl)
		st_emit(&c, .Pop, nil)
	}
	st_emit(&c, .Halt, nil)

	emit_remaining_lambdas(&c, emitted_lambdas)
	out_c := new(StCompiler, arena)
	out_c^ = c
	return b, out_c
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
	enclosing_enum: string,
	has_this: bool,
) -> FuncScope {
	fs := FuncScope {
		pkg_id               = pkg_id,
		filepath             = filepath,
		file_imports         = file_imports,
		enclosing_class      = enclosing_class,
		enclosing_object     = enclosing_object,
		enclosing_enum       = enclosing_enum,
		has_this             = has_this,
		next_slot            = 0,
		scopes               = make([dynamic]map[string]LocalBinding, 0, arena),
		local_defs           = make([dynamic]map[string]ast.StMethodDecl, 0, arena),
		comptime_locals      = make([dynamic]map[string]int, 0, arena),
		upvalues             = make(map[string]int, allocator = arena),
		boxed_upvalues       = make(map[string]bool, allocator = arena),
		captured_vars        = make(map[string]bool, allocator = arena),
		active_type_params   = make(map[string]bool, allocator = arena),
		loop_break_labels    = make([dynamic]string, 0, arena),
		loop_continue_labels = make([dynamic]string, 0, arena),
		defer_scopes         = make([dynamic][dynamic]^ast.StExpr, 0, arena),
		loop_defer_depths    = make([dynamic]int, 0, arena),
	}
	push_block_scope(&fs, arena)
	return fs
}

push_block_scope :: proc(fs: ^FuncScope, arena: mem.Allocator) {
	append(&fs.scopes, make(map[string]LocalBinding, allocator = arena))
	append(&fs.local_defs, make(map[string]ast.StMethodDecl, allocator = arena))
	append(&fs.comptime_locals, make(map[string]int, allocator = arena))
	append(&fs.defer_scopes, make([dynamic]^ast.StExpr, 0, arena))
}

pop_block_scope :: proc(fs: ^FuncScope) {
	if len(fs.scopes) > 0 {
		_ = builtin.pop(&fs.scopes)
	}
	if len(fs.local_defs) > 0 {
		_ = builtin.pop(&fs.local_defs)
	}
	if len(fs.comptime_locals) > 0 {
		_ = builtin.pop(&fs.comptime_locals)
	}
	if len(fs.defer_scopes) > 0 {
		_ = builtin.pop(&fs.defer_scopes)
	}
}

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
			emit_st_expr(c, fs, snap[d_idx])
			st_emit(c, .Pop, nil)
		}
	}

	clear(&fs.defer_scopes)
	for snap in orig_outer {
		restored := make([dynamic]^ast.StExpr, len(snap), c.arena)
		copy(restored[:], snap)
		append(&fs.defer_scopes, restored)
	}
}

alloc_slot :: proc(fs: ^FuncScope) -> int {
	s := fs.next_slot
	fs.next_slot += 1
	return s
}

bind_local :: proc(fs: ^FuncScope, name: string, is_var: bool, boxed: bool, type_qkey: string = "", static_type: ^ast.StType = nil) -> int {
	slot := alloc_slot(fs)
	fs.scopes[len(fs.scopes) - 1][name] = LocalBinding {
		slot        = slot,
		is_var      = is_var,
		boxed       = boxed,
		type_qkey   = type_qkey,
		static_type = static_type,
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

lookup_local_def :: proc(fs: ^FuncScope, name: string) -> (ast.StMethodDecl, bool) {
	for i := len(fs.local_defs) - 1; i >= 0; i -= 1 {
		if md, ok := fs.local_defs[i][name]; ok {
			return md, true
		}
	}
	return ast.StMethodDecl{}, false
}

check_pkg_visibility :: proc(c: ^StCompiler, fs: ^FuncScope, target_pkg_id: string, qkey: string, raw_name: string) {
	if fs.pkg_id != target_pkg_id && c.private_syms[qkey] {
		pkg_disp := c.pkg_display[target_pkg_id]
		compile_error(fs.filepath, "Compile error: '%s' is private to package '%s'", raw_name, pkg_disp)
	}
}

is_hidden_import_sym :: proc(fs: ^FuncScope, qkey: string) -> bool {
	return fs.file_imports != nil && fs.file_imports.hidden_syms[qkey]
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

// Searches current package -> selective symbol imports -> `using`/`.*` packages
resolve_pkg_class :: proc(c: ^StCompiler, fs: ^FuncScope, name: string) -> (string, bool) {
	q := pkg_qual(fs.pkg_id, name, c.arena)
	if _, ok := c.classes[q]; ok {
		return q, true
	}
	if fs.file_imports != nil {
		if sel, has_sel := fs.file_imports.selective_syms[name]; has_sel {
			sq := pkg_qual(sel.pkg_id, sel.orig_name, c.arena)
			if _, ok := c.classes[sq]; ok {
				check_pkg_visibility(c, fs, sel.pkg_id, sq, sel.orig_name)
				return sq, true
			}
		}
		for upkg in fs.file_imports.using_pkgs {
			uq := pkg_qual(upkg, name, c.arena)
			if _, ok := c.classes[uq]; ok && !c.private_syms[uq] && !is_hidden_import_sym(fs, uq) {
				return uq, true
			}
		}
	}
	return "", false
}

resolve_pkg_trait :: proc(c: ^StCompiler, pkg_id: string, file_imports: ^FileImports, name: string) -> (string, bool) {
	if dot := strings.index_byte(name, '.'); dot > 0 {
		alias_part := name[:dot]
		member_part := name[dot + 1:]
		if file_imports != nil {
			if tpkg, ok := file_imports.aliases[alias_part]; ok {
				tq := pkg_qual(tpkg, member_part, c.arena)
				if _, is_tr := c.traits[tq]; is_tr {
					return tq, true
				}
			}
		}
	}
	q := pkg_qual(pkg_id, name, c.arena)
	if _, ok := c.traits[q]; ok {
		return q, true
	}
	if file_imports != nil {
		if sel, has_sel := file_imports.selective_syms[name]; has_sel {
			sq := pkg_qual(sel.pkg_id, sel.orig_name, c.arena)
			if _, ok := c.traits[sq]; ok && !c.private_syms[sq] {
				return sq, true
			}
		}
		for upkg in file_imports.using_pkgs {
			uq := pkg_qual(upkg, name, c.arena)
			if _, ok := c.traits[uq]; ok && !c.private_syms[uq] && !file_imports.hidden_syms[uq] {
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
		if sel, has_sel := fs.file_imports.selective_syms[name]; has_sel {
			sq := pkg_qual(sel.pkg_id, sel.orig_name, c.arena)
			if _, ok := c.objects[sq]; ok {
				check_pkg_visibility(c, fs, sel.pkg_id, sq, sel.orig_name)
				return sq, true
			}
		}
		for upkg in fs.file_imports.using_pkgs {
			uq := pkg_qual(upkg, name, c.arena)
			if _, ok := c.objects[uq]; ok && !c.private_syms[uq] && !is_hidden_import_sym(fs, uq) {
				return uq, true
			}
		}
	}
	return "", false
}

resolve_pkg_enum :: proc(c: ^StCompiler, fs: ^FuncScope, name: string) -> (string, map[string]ast.StEnumCase, bool) {
	q := pkg_qual(fs.pkg_id, name, c.arena)
	if em, ok := c.enums[q]; ok {
		return q, em, true
	}
	if fs.file_imports != nil {
		if sel, has_sel := fs.file_imports.selective_syms[name]; has_sel {
			sq := pkg_qual(sel.pkg_id, sel.orig_name, c.arena)
			if em, ok := c.enums[sq]; ok {
				check_pkg_visibility(c, fs, sel.pkg_id, sq, sel.orig_name)
				return sq, em, true
			}
		}
		for upkg in fs.file_imports.using_pkgs {
			uq := pkg_qual(upkg, name, c.arena)
			if em, ok := c.enums[uq]; ok && !c.private_syms[uq] && !is_hidden_import_sym(fs, uq) {
				return uq, em, true
			}
		}
	}
	return "", nil, false
}

resolve_pkg_func :: proc(c: ^StCompiler, fs: ^FuncScope, name: string) -> (string, ast.StMethodDecl, bool) {
	q := pkg_qual(fs.pkg_id, name, c.arena)
	if md, ok := c.top_funcs[q]; ok {
		return q, md, true
	}
	if fs.file_imports != nil {
		if sel, has_sel := fs.file_imports.selective_syms[name]; has_sel {
			sq := pkg_qual(sel.pkg_id, sel.orig_name, c.arena)
			if md, ok := c.top_funcs[sq]; ok {
				check_pkg_visibility(c, fs, sel.pkg_id, sq, sel.orig_name)
				return sq, md, true
			}
		}
		for upkg in fs.file_imports.using_pkgs {
			uq := pkg_qual(upkg, name, c.arena)
			if md, ok := c.top_funcs[uq]; ok && !c.private_syms[uq] && !is_hidden_import_sym(fs, uq) {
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
		if sel, has_sel := fs.file_imports.selective_syms[name]; has_sel {
			sq := pkg_qual(sel.pkg_id, sel.orig_name, c.arena)
			if vd, ok := c.top_vars[sq]; ok {
				check_pkg_visibility(c, fs, sel.pkg_id, sq, sel.orig_name)
				return sq, vd, true
			}
		}
		for upkg in fs.file_imports.using_pkgs {
			uq := pkg_qual(upkg, name, c.arena)
			if vd, ok := c.top_vars[uq]; ok && !c.private_syms[uq] && !is_hidden_import_sym(fs, uq) {
				return uq, vd, true
			}
		}
	}
	return "", ast.StFieldDecl{}, false
}

// Resolves unqualified enum cases brought into scope via `import Enum.*` or `import Enum.{CaseA as A}`
resolve_imported_enum_case :: proc(c: ^StCompiler, fs: ^FuncScope, name: string) -> (string, ast.StEnumCase, bool) {
	// Also works inside an enum's own methods!
	if fs.enclosing_enum != "" {
		if emap, ok := c.enums[fs.enclosing_enum]; ok {
			if ec, has_c := emap[name]; has_c {
				return fs.enclosing_enum, ec, true
			}
		}
	}
	if fs.file_imports != nil {
		if sm, has_sm := fs.file_imports.selective_members[name]; has_sm {
			if emap, ok := c.enums[sm.owner_qkey]; ok {
				if ec, has_c := emap[sm.orig_name]; has_c {
					return sm.owner_qkey, ec, true
				}
			}
		}
		for uowner in fs.file_imports.using_owners {
			if emap, ok := c.enums[uowner]; ok {
				if ec, has_c := emap[name]; has_c {
					return uowner, ec, true
				}
			}
		}
	}
	return "", ast.StEnumCase{}, false
}

// Resolves unqualified object methods/fields brought into scope via `import Obj.*` or `import Obj.{m as m2}`
resolve_imported_obj_member :: proc(c: ^StCompiler, fs: ^FuncScope, name: string) -> (string, string, bool) {
	if fs.file_imports == nil do return "", "", false
	if sm, has_sm := fs.file_imports.selective_members[name]; has_sm {
		if obj, ok := c.objects[sm.owner_qkey]; ok {
			for f in obj.Fields {
				if f.Name == sm.orig_name && !f.IsPrivate {
					return sm.owner_qkey, sm.orig_name, true
				}
			}
			for m in obj.Methods {
				if m.Name == sm.orig_name && !m.IsPrivate {
					return sm.owner_qkey, sm.orig_name, true
				}
			}
		}
	}
	for uowner in fs.file_imports.using_owners {
		if obj, ok := c.objects[uowner]; ok {
			for f in obj.Fields {
				if f.Name == name && !f.IsPrivate {
					return uowner, name, true
				}
			}
			for m in obj.Methods {
				if m.Name == name && !m.IsPrivate {
					return uowner, name, true
				}
			}
		}
	}
	return "", "", false
}

is_known_io_member :: proc(io_tag: string, name: string) -> bool {
	switch io_tag {
	case "IO#StdIn":
		switch name {
		case "fromString", "readLine", "readLineOpt", "readAll", "readLines", "readN",
		     "readByte", "peek", "peekByte", "readChar", "readCharOpt", "peekCharOpt",
		     "skipWhitespace", "readWord", "readWordOpt", "readToken", "readTokenOpt",
		     "readInt", "readIntOpt", "readLong", "readLongOpt",
		     "readDouble", "readDoubleOpt", "readBoolean", "readBooleanOpt",
		     "nextInt", "nextIntOpt", "nextDouble", "nextDoubleOpt",
		     "hasNext", "hasNextLine", "hasNextWord", "hasNextToken", "eof", "isEOF":
			return true
		}
	case "IO#StdOut", "IO#StdErr":
		switch name {
		case "buffer", "print", "println", "newline", "printf", "format",
		     "write", "writeChar", "writeByte", "writeBytes",
		     "printLines", "printRepeat", "printJoined",
		     "printStyled", "printlnStyled", "styled",
		     "flush", "clear", "clearLine", "clearScreen", "setBuffered",
		     "output", "size", "length", "bytesWritten", "isBuffered":
			return true
		}
	case "IO#Console":
		switch name {
		case "in", "out", "err", "print", "println", "printf", "flush",
		     "readLine", "readLineOpt", "readInt", "readLong", "readDouble", "readBoolean", "readWord", "readAll", "readLines":
			return true
		}
	case "Math#Module":
		switch name {
		case "PI", "Pi", "E", "TAU", "Tau", "SQRT2", "Sqrt2", "LN2", "Ln2", "LN10", "Ln10",
		     "NaN", "PositiveInfinity", "Inf", "NegativeInfinity", "NegInf",
		     "MaxInt", "MinInt", "MaxLong", "MinLong", "MaxDouble", "MinPositiveDouble", "Epsilon",
		     "abs", "min", "max", "clamp", "signum", "sign",
		     "sqrt", "cbrt", "pow", "powInt", "hypot", "exp", "exp2", "expm1",
		     "log", "log10", "log2", "log1p",
		     "sin", "cos", "tan", "asin", "acos", "atan", "atan2",
		     "sinh", "cosh", "tanh", "asinh", "acosh", "atanh",
		     "toRadians", "toDegrees",
		     "floor", "ceil", "trunc", "rint", "round", "IEEEremainder", "copySign", "fma", "lerp", "scalb",
		     "isNaN", "isInfinite", "isFinite",
		     "floorDiv", "floorMod", "gcd", "lcm",
		     "bitCount", "leadingZeros", "trailingZeros", "highestOneBit", "lowestOneBit", "nextPowerOfTwo",
		     "random", "randomInt", "randomBetween", "setSeed":
			return true
		}
	case "Bytes#Module":
		switch name {
		case "empty", "alloc", "of", "fromString", "fromSeq", "fromList", "fromArray", "fromHex":
			return true
		}
	case "Map#Module", "MutableMap#Module", "Set#Module", "MutableSet#Module", "ArrayBuffer#Module", "Deque#Module":
		switch name {
		case "empty", "of", "apply", "fromList", "fromSeq", "fill":
			return true
		}
	case "PriorityQueue#Module":
		switch name {
		case "empty", "of", "apply", "min", "max", "by", "withComparator", "fromList", "fromSeq":
			return true
		}
	case "StringBuilder#Module":
		switch name {
		case "empty", "of", "apply", "new", "withCapacity":
			return true
		}
	case "Regex#Module":
		switch name {
		case "compile", "of", "apply", "mustCompile", "escape":
			return true
		}
	case "Path#Module":
		switch name {
		case "separator", "separatorStr", "listSeparator", "join", "clean", "normalize",
		     "dir", "parent", "base", "fileName", "stem", "ext", "extension",
		     "withExt", "split", "isAbsolute", "isAbs", "rel", "relative", "match":
			return true
		}
	case "Fs#Module":
		switch name {
		case "readString", "readBytes", "readLines", "writeString", "writeBytes",
		     "appendString", "appendBytes", "open", "withFile",
		     "exists", "isFile", "isDir", "isDirectory", "isSymlink",
		     "stat", "lstat", "listDir", "readDir", "walkDir", "glob",
		     "mkdir", "mkdirAll", "remove", "removeAll", "rename", "move", "copy", "copyFile",
		     "canonicalize", "absPath", "symlink", "readLink",
		     "createTempFile", "openTempFile", "createTempDir":
			return true
		}
	case "SeekFrom#Module":
		switch name {
		case "Start", "Current", "End":
			return true
		}
	case "Sys#Module":
		switch name {
		case "args", "exit", "env", "envOrElse", "envMap", "setEnv", "unsetEnv",
		     "cwd", "chdir", "homeDir", "tempDir", "exePath",
		     "os", "arch", "cpuCount", "pid", "ppid":
			return true
		}
	case "Process#Module":
		switch name {
		case "run", "spawn", "shell":
			return true
		}
	case "Time#Module":
		switch name {
		case "monoNanos", "monoMillis", "measure",
		     "unixSeconds", "unixMillis", "unixNanos",
		     "nowUtc", "nowLocal", "fromUnixMillis", "fromUnixSeconds", "parseIso8601",
		     "sleepMs", "sleep", "sleepNanos":
			return true
		}
	case "DateTime#Module":
		switch name {
		case "of", "apply", "fromUnixMillis", "fromUnixSeconds", "parseIso8601":
			return true
		}
	case "List#Module", "Array#Module":
		switch name {
		case "empty", "of", "apply", "fill", "range", "fromSeq", "fromList":
			return true
		}
	case "Assert#Module":
		switch name {
		case "assertTrue", "isTrue", "assertFalse", "isFalse",
		     "assertEq", "eq", "assertNe", "ne",
		     "assertApprox", "approx",
		     "assertSome", "isSome", "assertNone", "isNone",
		     "assertOk", "isOk", "assertErr", "isErr",
		     "fail":
			return true
		}
	case "IoError#Module", "NetError#Module":
		return true
	}
	return false
}

resolve_builtin_io_handle :: proc(fs: ^FuncScope, name: string) -> (string, bool) {
	target := name
	if fs.file_imports != nil {
		if sel, has_sel := fs.file_imports.selective_syms[name]; has_sel && sel.pkg_id == "$builtin$" {
			target = sel.orig_name
		}
	}
	switch target {
	case "StdIn":         return "IO#StdIn", true
	case "StdOut":        return "IO#StdOut", true
	case "StdErr":        return "IO#StdErr", true
	case "Console":       return "IO#Console", true
	case "Math":          return "Math#Module", true
	case "Bytes":         return "Bytes#Module", true
	case "List":          return "List#Module", true
	case "Array":         return "Array#Module", true
	case "Map":           return "Map#Module", true
	case "MutableMap":    return "MutableMap#Module", true
	case "Set":           return "Set#Module", true
	case "MutableSet":    return "MutableSet#Module", true
	case "ArrayBuffer":   return "ArrayBuffer#Module", true
	case "Deque":         return "Deque#Module", true
	case "PriorityQueue": return "PriorityQueue#Module", true
	case "StringBuilder": return "StringBuilder#Module", true
	case "Regex":         return "Regex#Module", true
	case "Path":          return "Path#Module", true
	case "Fs":            return "Fs#Module", true
	case "SeekFrom":      return "SeekFrom#Module", true
	case "Sys":           return "Sys#Module", true
	case "Process":       return "Process#Module", true
	case "Time":          return "Time#Module", true
	case "DateTime":      return "DateTime#Module", true
	case "Assert":        return "Assert#Module", true
	case "IoError":       return "IoError#Module", true
	case "NetError":      return "NetError#Module", true
	}
	return "", false
}

is_virtual_builtin_owner :: proc(owner_qkey: string) -> bool {
	return strings.has_prefix(owner_qkey, "IO#") || strings.has_suffix(owner_qkey, "#Module")
}

resolve_imported_io_member :: proc(fs: ^FuncScope, name: string) -> (string, string, bool) {
	if fs.file_imports == nil do return "", "", false
	if sm, has_sm := fs.file_imports.selective_members[name]; has_sm {
		if is_virtual_builtin_owner(sm.owner_qkey) && is_known_io_member(sm.owner_qkey, sm.orig_name) {
			return sm.owner_qkey, sm.orig_name, true
		}
	}
	for uowner in fs.file_imports.using_owners {
		if is_virtual_builtin_owner(uowner) && is_known_io_member(uowner, name) {
			return uowner, name, true
		}
	}
	return "", "", false
}

instantiate_type_alias :: proc(c: ^StCompiler, alias_qkey: string, target: ^ast.StType, targs: []^ast.StType) -> ^ast.StType {
	if ad, has_ad := c.type_alias_decls[alias_qkey]; has_ad && len(ad.TypeParams) > 0 && len(targs) == len(ad.TypeParams) {
		bindings := make(map[string]^ast.StType, allocator = c.arena)
		for tp, idx in ad.TypeParams {
			bindings[tp] = targs[idx]
		}
		return substitute_type_params(target, bindings, c.arena)
	}
	return target
}

resolve_type_alias :: proc(c: ^StCompiler, pkg_id: string, file_imports: ^FileImports, t: ^ast.StType) -> ^ast.StType {
	cur := t
	for _ in 0 ..< 8 {
		if cur == nil do return nil
		nt, is_nt := cur^.(ast.StNamedType)
		if !is_nt do return cur
		q := pkg_qual(pkg_id, nt.Name, c.arena)
		if target, ok := c.type_aliases[q]; ok {
			cur = instantiate_type_alias(c, q, target, nt.TypeArgs)
			continue
		}
		if file_imports != nil {
			if sel, has_sel := file_imports.selective_syms[nt.Name]; has_sel {
				sq := pkg_qual(sel.pkg_id, sel.orig_name, c.arena)
				if target, ok := c.type_aliases[sq]; ok {
					cur = instantiate_type_alias(c, sq, target, nt.TypeArgs)
					continue
				}
			}
			for upkg in file_imports.using_pkgs {
				uq := pkg_qual(upkg, nt.Name, c.arena)
				if target, ok := c.type_aliases[uq]; ok {
					cur = instantiate_type_alias(c, uq, target, nt.TypeArgs)
					continue
				}
			}
		}
		break
	}
	return cur
}

infer_static_type_qkey :: proc(c: ^StCompiler, fs: ^FuncScope, explicit_t: ^ast.StType, init_expr: ^ast.StExpr) -> string {
	if explicit_t != nil {
		resolved := resolve_type_alias(c, fs.pkg_id, fs.file_imports, explicit_t)
		if resolved != nil {
			if nt, is_nt := resolved^.(ast.StNamedType); is_nt {
				if dot := strings.index_byte(nt.Name, '.'); dot > 0 {
					pkg_alias := nt.Name[:dot]
					t_member := nt.Name[dot + 1:]
					if tpkg, is_p := resolve_import_alias(c, fs, pkg_alias); is_p {
						return pkg_qual(tpkg, t_member, c.arena)
					}
				}
				if qcls, ok := resolve_pkg_class(c, fs, nt.Name); ok do return qcls
				if qen, _, ok := resolve_pkg_enum(c, fs, nt.Name); ok do return qen
				if qtr, ok := resolve_pkg_trait(c, fs.pkg_id, fs.file_imports, nt.Name); ok do return qtr
				if qobj, ok := resolve_pkg_object(c, fs, nt.Name); ok do return qobj
			}
		}
	}
	if init_expr != nil {
		#partial switch e in init_expr^ {
		case ast.StIdent:
			if lb, ok := lookup_local(fs, e.Name); ok && lb.type_qkey != "" {
				return lb.type_qkey
			}
		case ast.StCall:
			if id, is_id := e.Callee^.(ast.StIdent); is_id {
				if qcls, ok := resolve_pkg_class(c, fs, id.Name); ok {
					return qcls
				}
			} else if mem_c, is_mem := e.Callee^.(ast.StMember); is_mem {
				if id, is_id := mem_c.Object^.(ast.StIdent); is_id {
					if tpkg, is_p := resolve_import_alias(c, fs, id.Name); is_p {
						q := pkg_qual(tpkg, mem_c.Member, c.arena)
						if _, ok := c.classes[q]; ok do return q
					}
					if qen, _, ok := resolve_pkg_enum(c, fs, id.Name); ok do return qen
				}
				if mem_c.Member == "copy" {
					return infer_static_type_qkey(c, fs, nil, mem_c.Object)
				}
			}
		}
	}
	return ""
}

resolve_is_type_descriptor :: proc(c: ^StCompiler, fs: ^FuncScope, t: ^ast.StType) -> string {
	resolved := resolve_type_alias(c, fs.pkg_id, fs.file_imports, t)
	if resolved == nil do return "Any"
	#partial switch x in resolved^ {
	case ast.StTupleType:
		return "Tuple"
	case ast.StNamedType:
		switch x.Name {
		case "Int", "Long", "Byte", "UInt", "Double", "Boolean", "Char", "String", "Unit", "Null", "Any", "List", "Array",
		     "Option", "Some", "None", "Result", "Ok", "Err", "IoError", "NetError",
		     "Bytes", "ArrayBuffer", "Map", "MutableMap", "Set", "MutableSet",
		     "StdIn", "StdOut", "StdErr", "Console", "IO", "Math":
			return x.Name
		}
		if dot := strings.index_byte(x.Name, '.'); dot > 0 {
			pkg_alias := x.Name[:dot]
			member := x.Name[dot + 1:]
			if tpkg, is_p := resolve_import_alias(c, fs, pkg_alias); is_p {
				return pkg_qual(tpkg, member, c.arena)
			}
		}
		if qcls, ok := resolve_pkg_class(c, fs, x.Name); ok do return qcls
		if qtr, ok := resolve_pkg_trait(c, fs.pkg_id, fs.file_imports, x.Name); ok do return qtr
		if qen, _, ok := resolve_pkg_enum(c, fs, x.Name); ok do return qen
		if qobj, ok := resolve_pkg_object(c, fs, x.Name); ok {
			return fmt.aprintf("object$%s", qobj, allocator = c.arena)
		}
		return x.Name
	}
	return "Any"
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
	compile_error(fs.filepath, "Compile error: 'this' is not available in current scope")
	st_emit(c, .Push, types.data(nil, nil))
}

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
// Owner Member & Method Lookup (Including Trait Hierarchy!)
// ============================================================================

find_method_in_traits :: proc(
	c: ^StCompiler,
	pkg_id: string,
	file_imports: ^FileImports,
	extends_list: []string,
	name: string,
) -> (ast.StMethodDecl, DeclSiteInfo, bool) {
	if len(extends_list) == 0 do return ast.StMethodDecl{}, DeclSiteInfo{}, false
	trait_qkeys := make([dynamic]string, 0, c.arena)
	collect_all_traits_rec(c, pkg_id, file_imports, extends_list, &trait_qkeys, "<lookup>")
	for idx := len(trait_qkeys) - 1; idx >= 0; idx -= 1 {
		rt := c.traits[trait_qkeys[idx]]
		for m in rt.decl.Methods {
			if m.Name == name {
				return m, rt.site, true
			}
		}
	}
	return ast.StMethodDecl{}, DeclSiteInfo{}, false
}

has_field_in_traits :: proc(
	c: ^StCompiler,
	pkg_id: string,
	file_imports: ^FileImports,
	extends_list: []string,
	name: string,
) -> bool {
	if len(extends_list) == 0 do return false
	trait_qkeys := make([dynamic]string, 0, c.arena)
	collect_all_traits_rec(c, pkg_id, file_imports, extends_list, &trait_qkeys, "<lookup>")
	for qtr in trait_qkeys {
		rt := c.traits[qtr]
		for f in rt.decl.Fields {
			if f.Name == name && f.Init != nil do return true
		}
	}
	return false
}

owner_has_field :: proc(c: ^StCompiler, fs: ^FuncScope, name: string) -> bool {
	if fs.enclosing_class != "" {
		if cls, ok := c.classes[fs.enclosing_class]; ok {
			for p in cls.Params {
				if p.Name == name do return true
			}
			for f in cls.Fields {
				if f.Name == name do return true
			}
			site := c.decl_sites[fs.enclosing_class]
			if has_field_in_traits(c, site.pkg_id, site.file_imports, cls.Extends, name) {
				return true
			}
		}
	}
	if fs.enclosing_object != "" {
		if obj, ok := c.objects[fs.enclosing_object]; ok {
			for f in obj.Fields {
				if f.Name == name do return true
			}
			site := c.decl_sites[fs.enclosing_object]
			if has_field_in_traits(c, site.pkg_id, site.file_imports, obj.Extends, name) {
				return true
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
			site := c.decl_sites[fs.enclosing_class]
			if tm, _, ok_t := find_method_in_traits(c, site.pkg_id, site.file_imports, cls.Extends, name); ok_t {
				return tm, fs.enclosing_class, true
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
			site := c.decl_sites[fs.enclosing_object]
			if tm, _, ok_t := find_method_in_traits(c, site.pkg_id, site.file_imports, obj.Extends, name); ok_t {
				return tm, owner_type, true
			}
		}
	}
	if fs.enclosing_enum != "" {
		if en, ok := c.enum_decls[fs.enclosing_enum]; ok {
			owner_type := fmt.aprintf("enum$%s", fs.enclosing_enum, allocator = c.arena)
			for m in en.Methods {
				if m.Name == name {
					return m, owner_type, true
				}
			}
			site := c.decl_sites[fs.enclosing_enum]
			if tm, _, ok_t := find_method_in_traits(c, site.pkg_id, site.file_imports, en.Extends, name); ok_t {
				return tm, owner_type, true
			}
		}
	}
	return ast.StMethodDecl{}, "", false
}

find_method_on_qtype :: proc(c: ^StCompiler, qtype: string, method_name: string) -> (ast.StMethodDecl, DeclSiteInfo, bool) {
	if cls, ok := c.classes[qtype]; ok {
		site := c.decl_sites[qtype]
		for m in cls.Methods {
			if m.Name == method_name do return m, site, true
		}
		return find_method_in_traits(c, site.pkg_id, site.file_imports, cls.Extends, method_name)
	}
	if obj, ok := c.objects[qtype]; ok {
		site := c.decl_sites[qtype]
		for m in obj.Methods {
			if m.Name == method_name do return m, site, true
		}
		return find_method_in_traits(c, site.pkg_id, site.file_imports, obj.Extends, method_name)
	}
	if en, ok := c.enum_decls[qtype]; ok {
		site := c.decl_sites[qtype]
		for m in en.Methods {
			if m.Name == method_name do return m, site, true
		}
		return find_method_in_traits(c, site.pkg_id, site.file_imports, en.Extends, method_name)
	}
	if rt, ok := c.traits[qtype]; ok {
		for m in rt.decl.Methods {
			if m.Name == method_name do return m, rt.site, true
		}
		return find_method_in_traits(c, rt.site.pkg_id, rt.site.file_imports, rt.decl.Extends, method_name)
	}
	return ast.StMethodDecl{}, DeclSiteInfo{}, false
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
		case "Int", "Long", "Byte", "UInt":
			return types.data(i64(0), nil)
		case "Double":
			return types.data(f64(0.0), nil)
		case "Boolean":
			return types.data(false, nil)
		case "Char":
			return types.data(rune(0), nil)
		case "String":
			return types.data("", arena)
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
			slot := bind_local(fs, ld.Method.Name, false, true)
			st_emit(c, .StoreLocal, types.data(i64(slot), nil))
			fs.local_defs[len(fs.local_defs) - 1][ld.Method.Name] = ld.Method
		}
	}

	for stmt, idx in stmts {
		is_last := idx == len(stmts) - 1
		switch s in stmt {
		case ast.StValVarStmt:
			if s.Pattern != nil {
				val_slot := alloc_slot(fs)
				emit_st_expr(c, fs, s.Init)
				st_emit(c, .StoreLocal, types.data(i64(val_slot), nil))

				fail_lbl := st_new_label(c)
				ok_lbl := st_new_label(c)
				emit_pattern_match(c, fs, s.Pattern^, val_slot, fail_lbl, s.IsVar)
				st_emit_jump(c, .Jump, ok_lbl)
				st_emit_label(c, fail_lbl)
				st_emit(c, .Push, types.data(false, nil))
				st_emit(c, .Assert, types.data("Pattern destructuring in val/var failed to match", c.arena))
				st_emit_label(c, ok_lbl)

				if is_last {
					st_emit(c, .Push, types.data(nil, nil))
				}
				continue
			}

			if s.Type != nil {
				check_type_assignable(c, fs, s.Type, s.Init, fmt.aprintf("declaration of '%s'", s.Name, allocator = c.arena))
			}
			eff_type := s.Type if s.Type != nil else infer_concrete_expr_type(c, fs, s.Init)
			inferred_tq := infer_static_type_qkey(c, fs, eff_type, s.Init)
			if !s.IsVar && !c.in_comptime_eval {
				if cidx, ok := try_eval_comptime_expr(c, fs, s.Init, false); ok {
					st_emit(c, .PushConst, types.data(i64(cidx), nil))
					slot := bind_local(fs, s.Name, false, false, inferred_tq, eff_type)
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
			slot := bind_local(fs, s.Name, s.IsVar, boxed, inferred_tq, eff_type)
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

		case ast.StTypeAliasStmt:
			q := pkg_qual(fs.pkg_id, s.Alias.Name, c.arena)
			c.type_aliases[q] = s.Alias.Target
			c.type_alias_decls[q] = s.Alias
			if is_last {
				st_emit(c, .Push, types.data(nil, nil))
			}

		case ast.StDeferStmt:
			if len(fs.defer_scopes) > 0 {
				append(&fs.defer_scopes[len(fs.defer_scopes) - 1], s.Body)
			}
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

	cur_depth := len(fs.defer_scopes) - 1
	if cur_depth >= 0 && len(fs.defer_scopes[cur_depth]) > 0 {
		res_slot := alloc_slot(fs)
		st_emit(c, .StoreLocal, types.data(i64(res_slot), nil))
		emit_unwind_defers(c, fs, cur_depth)
		st_emit(c, .LoadLocal, types.data(i64(res_slot), nil))
	}
}

emit_range_as_list :: proc(c: ^StCompiler, fs: ^FuncScope, r: ast.StRange) {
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
		emit_st_expr(c, fs, body)
		_ = builtin.pop(&fs.loop_defer_depths)
		_ = builtin.pop(&fs.loop_break_labels)
		_ = builtin.pop(&fs.loop_continue_labels)

		if is_yield {
			st_emit(c, .LoadLocal, types.data(i64(yield_slot), nil))
			st_emit(c, .ListCons, nil)
			st_emit(c, .StoreLocal, types.data(i64(yield_slot), nil))
		} else {
			st_emit(c, .Pop, nil)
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
		if cl.Pattern != nil {
			val_slot := alloc_slot(fs)
			emit_st_expr(c, fs, cl.Expr)
			st_emit(c, .StoreLocal, types.data(i64(val_slot), nil))
			emit_pattern_match(c, fs, cl.Pattern^, val_slot, current_continue_lbl, false)
		} else {
			boxed := fs.captured_vars[cl.VarName]
			emit_st_expr(c, fs, cl.Expr)
			if boxed {
				st_emit(c, .MakeCell, nil)
			}
			slot := bind_local(fs, cl.VarName, false, boxed)
			st_emit(c, .StoreLocal, types.data(i64(slot), nil))
		}
		emit_for_clauses(c, fs, clauses, clause_idx + 1, is_yield, yield_slot, body, current_continue_lbl, outer_break_lbl)
		pop_block_scope(fs)

	case .Generator:
		// Fast zero-allocation integer loop when generator is `i <- start until/to end [by step]`!
		if cl.Pattern == nil && cl.Expr != nil {
			if rng, is_rng := cl.Expr^.(ast.StRange); is_rng {
				push_block_scope(fs, c.arena)
				cur_slot := alloc_slot(fs)
				end_slot := alloc_slot(fs)
				step_slot := alloc_slot(fs)
				boxed := fs.captured_vars[cl.VarName]
				var_slot := bind_local(fs, cl.VarName, false, boxed)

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

		// General sequence generator (`List`, `Array`, `String`) with optional pattern filter-destructuring
		push_block_scope(fs, c.arena)
		coll_slot := alloc_slot(fs)
		len_slot := alloc_slot(fs)
		idx_slot := alloc_slot(fs)
		elem_slot := alloc_slot(fs)

		emit_st_expr(c, fs, cl.Expr)
		st_emit(c, .StoreLocal, types.data(i64(coll_slot), nil))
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
			var_slot := bind_local(fs, cl.VarName, false, boxed)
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
	if expr == nil {
		st_emit(c, .Push, types.data(nil, nil))
		return
	}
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
		case:
			compile_error(fs.filepath, "Unsupported binary operator: %s", e.Op)
		}
	case ast.StAssign:
		emit_assign(c, fs, e)
	case ast.StMember:
		emit_member_read(c, fs, e)
	case ast.StCall:
		if merged, ok := flatten_curried_fold_call(c, fs, e); ok {
			emit_call(c, fs, merged)
		} else {
			emit_call(c, fs, e)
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
		append(&fs.loop_break_labels, end_lbl)
		append(&fs.loop_continue_labels, start_lbl)
		append(&fs.loop_defer_depths, len(fs.defer_scopes))
		emit_st_expr(c, fs, e.Body)
		_ = builtin.pop(&fs.loop_defer_depths)
		_ = builtin.pop(&fs.loop_break_labels)
		_ = builtin.pop(&fs.loop_continue_labels)
		st_emit(c, .Pop, nil)
		st_emit_jump(c, .Jump, start_lbl)
		st_emit_label(c, end_lbl)
		st_emit(c, .Push, types.data(nil, nil))
	case ast.StFor:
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
	case ast.StMatch:
		emit_match(c, fs, e)
	case ast.StLambda:
		emit_lambda(c, fs, e)
	case ast.StComptime:
		if c.in_comptime_eval {
			emit_st_expr(c, fs, e.Body)
		} else {
			if cidx, ok := try_eval_comptime_expr(c, fs, e.Body, true); ok {
				st_emit(c, .PushConst, types.data(i64(cidx), nil))
			} else {
				st_emit(c, .Push, types.data(nil, nil))
			}
		}
	case ast.StReturn:
		if e.Value != nil {
			if fs.return_type != nil {
				check_type_assignable(c, fs, fs.return_type, e.Value, "return statement")
			}
			emit_st_expr(c, fs, e.Value)
		} else {
			st_emit(c, .Push, types.data(nil, nil))
		}
		if has_active_defers(fs, 0) {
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
		emit_st_block(c, fs, e.Stmts)
	}
}

is_shadowed :: proc(c: ^StCompiler, fs: ^FuncScope, name: string) -> bool {
	if _, ok := lookup_local(fs, name); ok do return true
	if _, is_ct := lookup_comptime_local(fs, name); is_ct do return true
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
	if io_tag, is_io := resolve_builtin_io_handle(fs, name); is_io {
		st_emit(c, .Push, types.data(i64(0), nil))
		st_emit(c, .MakeVariant, types.data(io_tag, c.arena))
		return
	}
	if io_owner, io_mem, is_iom := resolve_imported_io_member(fs, name); is_iom {
		st_emit(c, .Push, types.data(i64(0), nil))
		st_emit(c, .MakeVariant, types.data(io_owner, c.arena))
		st_emit(c, .GetMember, types.data(io_mem, c.arena))
		return
	}
	if name == "$error" {
		st_emit(c, .Push, types.data(nil, nil))
		return
	}
	compile_error(fs.filepath, "Compile error: undefined identifier '%s'", name)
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
			compile_error(fs.filepath, "Compile error: '%s' not found in package '%s'", m.Member, id.Name)
			st_emit(c, .Push, types.data(nil, nil))
			return
		}
		// Unqualified `Enum.Case` or pure `Object.valField`
		if !is_shadowed(c, fs, id.Name) {
			if qenum, emap, is_enum := resolve_pkg_enum(c, fs, id.Name); is_enum {
				if ec, has_case := emap[m.Member]; has_case && len(ec.Params) == 0 {
					vtag := fmt.aprintf("%s#%s", qenum, m.Member, allocator = c.arena)
					st_emit(c, .Push, types.data(i64(0), nil))
					st_emit(c, .MakeVariant, types.data(vtag, c.arena))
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
					if ec, has_case := emap[m.Member]; has_case && len(ec.Params) == 0 {
						vtag := fmt.aprintf("%s#%s", qsub, m.Member, allocator = c.arena)
						st_emit(c, .Push, types.data(i64(0), nil))
						st_emit(c, .MakeVariant, types.data(vtag, c.arena))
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

	if rec_qtype := infer_static_type_qkey(c, fs, nil, m.Object); rec_qtype != "" {
		check_member_visibility(c, fs, rec_qtype, m.Member)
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
			cparams, arity := pick_matching_ctor(cls, call, fs.filepath)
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
			emit_ident_read(c, fs, name)
			for arg in call.Args {
				emit_st_expr(c, fs, arg)
			}
			st_emit(c, .CallValue, types.data(i64(len(call.Args)), nil))
			return
		}
		if fs.has_this {
			if md, owner_type, has_m := owner_find_method(c, fs, name); has_m {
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
			obj_key := fmt.aprintf("object$%s", qowner, allocator = c.arena)
			st_emit(c, .Load, types.data(obj_key, c.arena))
			if md, site, ok_m := find_method_on_qtype(c, qowner, orig_m); ok_m {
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
			if md, site, has_apply := find_method_on_qtype(c, qobj, "apply"); has_apply && can_match_params(md.Params, call.Args, call.ArgNames) {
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
			cparams, arity := pick_matching_ctor(cls, call, fs.filepath)
			emit_resolved_args(c, fs, call, cparams, site, name)
			ctor_lbl := fmt.aprintf("ctor$%s:%d", qcls, arity, allocator = c.arena)
			st_emit_jump(c, .Call, ctor_lbl)
			return
		}
		if qfunc, md, is_tf := resolve_pkg_func(c, fs, name); is_tf {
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
			for arg in call.Args {
				emit_st_expr(c, fs, arg)
			}
			st_emit(c, .Push, types.data(i64(len(call.Args)), nil))
			st_emit(c, .MakeList, nil)
			return
		}
		if name == "Array" {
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
		if btag, is_bh := resolve_builtin_io_handle(fs, name); is_bh &&
		   (btag == "Bytes#Module" || btag == "Map#Module" || btag == "MutableMap#Module" ||
		    btag == "Set#Module" || btag == "MutableSet#Module" || btag == "ArrayBuffer#Module" ||
		    btag == "Deque#Module" || btag == "PriorityQueue#Module" || btag == "StringBuilder#Module" ||
		    btag == "Regex#Module" || btag == "DateTime#Module") {
			st_emit(c, .Push, types.data(i64(0), nil))
			st_emit(c, .MakeVariant, types.data(btag, c.arena))
			for arg in call.Args {
				emit_st_expr(c, fs, arg)
			}
			spec := fmt.aprintf("of:%d", len(call.Args), allocator = c.arena)
			st_emit(c, .InvokeMethod, types.data(spec, c.arena))
			return
		}
		// Imported built-in I/O member call (`import StdIn.*` -> `readInt()`)
		if io_owner, io_mem, is_iom := resolve_imported_io_member(fs, name); is_iom {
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
		if is_known_io_member("Assert#Module", name) &&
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
			spec := fmt.aprintf("readLine:%d", len(call.Args), allocator = c.arena)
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
		compile_error(fs.filepath, "Compile error: unknown function or constructor '%s'", name)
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
					if md, site, has_apply := find_method_on_qtype(c, q, "apply"); has_apply && can_match_params(md.Params, call.Args, call.ArgNames) {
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
					cparams, arity := pick_matching_ctor(cls, call, fs.filepath)
					emit_resolved_args(c, fs, call, cparams, site, mem_callee.Member, owner_class = q)
					ctor_lbl := fmt.aprintf("ctor$%s:%d", q, arity, allocator = c.arena)
					st_emit_jump(c, .Call, ctor_lbl)
					return
				}
				if md, is_tf := c.top_funcs[q]; is_tf {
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
				compile_error(fs.filepath, "Compile error: unknown function or class '%s' in package '%s'", mem_callee.Member, id.Name)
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
				}
				if id.Name == "Option" && mem_callee.Member == "Some" && len(call.Args) == 1 {
					emit_st_expr(c, fs, call.Args[0])
					st_emit(c, .Push, types.data(i64(1), nil))
					st_emit(c, .MakeVariant, types.data("Option#Some", c.arena))
					return
				}
				if id.Name == "Result" && (mem_callee.Member == "Ok" || mem_callee.Member == "Err") && len(call.Args) == 1 {
					emit_st_expr(c, fs, call.Args[0])
					st_emit(c, .Push, types.data(i64(1), nil))
					vtag := fmt.aprintf("Result#%s", mem_callee.Member, allocator = c.arena)
					st_emit(c, .MakeVariant, types.data(vtag, c.arena))
					return
				}
				if qobj, is_obj := resolve_pkg_object(c, fs, id.Name); is_obj {
					check_member_visibility(c, fs, qobj, mem_callee.Member)
					if md, site, ok_m := find_method_on_qtype(c, qobj, mem_callee.Member); ok_m {
						obj_key := fmt.aprintf("object$%s", qobj, allocator = c.arena)
						st_emit(c, .Load, types.data(obj_key, c.arena))
						emit_resolved_args(c, fs, call, md.Params, site, mem_callee.Member, owner_object = qobj)
						spec := fmt.aprintf("%s:%d", mem_callee.Member, len(md.Params), allocator = c.arena)
						st_emit(c, .InvokeMethod, types.data(spec, c.arena))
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
					}
					if _, is_obj := c.objects[qsub]; is_obj {
						check_pkg_visibility(c, fs, target_pkg, qsub, inner_mem.Member)
						check_member_visibility(c, fs, qsub, mem_callee.Member)
						if md, site, ok_m := find_method_on_qtype(c, qsub, mem_callee.Member); ok_m {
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
				if _, is_bh := resolve_builtin_io_handle(fs, obj_id.Name); is_bh {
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
		rec_qtype := infer_static_type_qkey(c, fs, nil, mem_callee.Object)
		if rec_qtype != "" {
			check_member_visibility(c, fs, rec_qtype, mem_callee.Member)
			if md, site, ok_m := find_method_on_qtype(c, rec_qtype, mem_callee.Member); ok_m {
				own_cls := rec_qtype if (rec_qtype in c.classes || rec_qtype in c.traits) else ""
				own_obj := rec_qtype if (rec_qtype in c.objects) else ""
				own_en := rec_qtype if (rec_qtype in c.enum_decls) else ""
				if call.ArgNames == nil && len(call.Args) == len(md.Params) {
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

		// 2f. General dynamic receiver method call (with built-in Process named-arg support)
		if try_emit_process_named_call(c, fs, mem_callee, call) {
			return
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

emit_assign :: proc(c: ^StCompiler, fs: ^FuncScope, a: ast.StAssign) {
	#partial switch t in a.Target^ {
	case ast.StIdent:
		name := t.Name
		if b, ok := lookup_local(fs, name); ok {
			if !b.is_var {
				compile_error(fs.filepath, "Compile error: cannot reassign immutable 'val' '%s'", name)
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
			self_owner := fs.enclosing_class if fs.enclosing_class != "" else fs.enclosing_object
			check_field_mutability(c, fs, self_owner, name, fs.in_ctor)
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
		if qvar, vd, ok := resolve_pkg_var(c, fs, name); ok {
			if !vd.IsVar {
				compile_error(fs.filepath, "Compile error: cannot reassign immutable 'val' '%s'", name)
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
			st_emit(c, .Push, types.data(nil, nil))
			return
		}
		if name != "$error" {
			compile_error(fs.filepath, "Compile error: invalid assignment to '%s'", name)
		}
		emit_st_expr(c, fs, a.Value)
		return

	case ast.StMember:
		if id, is_id := t.Object^.(ast.StIdent); is_id {
			if target_pkg, is_pkg := resolve_import_alias(c, fs, id.Name); is_pkg {
				qvar := pkg_qual(target_pkg, t.Member, c.arena)
				check_pkg_visibility(c, fs, target_pkg, qvar, t.Member)
				if vd_pkg, is_tv := c.top_vars[qvar]; is_tv {
					if !vd_pkg.IsVar {
						compile_error(fs.filepath, "Compile error: cannot reassign immutable 'val' '%s'", t.Member)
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
					st_emit(c, .Push, types.data(nil, nil))
					return
				}
			}
		}

		if id, is_id := t.Object^.(ast.StIdent); is_id && !is_shadowed(c, fs, id.Name) {
			if qobj, is_obj := resolve_pkg_object(c, fs, id.Name); is_obj {
				check_member_visibility(c, fs, qobj, t.Member)
				check_field_mutability(c, fs, qobj, t.Member, false)
			}
		} else if rec_qtype := infer_static_type_qkey(c, fs, nil, t.Object); rec_qtype != "" {
			is_self_ctor := fs.in_ctor && rec_qtype == fs.enclosing_class
			if tid, is_tid := t.Object^.(ast.StIdent); !is_tid || tid.Name != "this" {
				is_self_ctor = false
			}
			check_member_visibility(c, fs, rec_qtype, t.Member)
			check_field_mutability(c, fs, rec_qtype, t.Member, is_self_ctor)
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
		if len(t.Args) == 0 {
			compile_error(fs.filepath, "Compile error: indexed assignment requires at least 1 index")
			emit_st_expr(c, fs, a.Value)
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
			st_emit(c, .Push, types.data(nil, nil))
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
		st_emit(c, .Push, types.data(nil, nil))

	case:
		compile_error(fs.filepath, "Compile error: unsupported assignment target")
		emit_st_expr(c, fs, a.Value)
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
	if !is_mem || (mem.Member != "foldLeft" && mem.Member != "foldRight" && mem.Member != "fold") {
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

// Phase 0 runs only package-level fields that object initializers depend on; phase 1 runs the rest.
decl_in_phase :: proc(decl: ast.StTopDecl, phase: int, early: map[string]bool) -> bool {
	#partial switch d in decl {
	case ast.StFieldDecl:
		is_early := d.Pattern == nil && early[d.Name]
		return is_early if phase == 0 else !is_early
	case ast.StTopExpr:
		return phase == 1
	}
	return false
}
