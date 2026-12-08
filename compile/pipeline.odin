package compile

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"

import "../ast"
import "../heap"
import inst "../instructions"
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
	label_counter:       int,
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
		init_em := make_sub_emitter(&c)
		c.emitter = init_em
		emit_object_init(&c, item.qkey, item.decl, item.pkg_id, item.filepath, item.file_imports)
		c.emitter = b
		append_emitter_to_code_defs(&c, init_em)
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
						fn_em := make_sub_emitter(&c)
						c.emitter = fn_em
						emit_top_method(&c, q, d, unit.id, fp, &lf.imports)
						c.emitter = b
						append_emitter_to_code_defs(&c, fn_em)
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
							fn_em := make_sub_emitter(&c)
							c.emitter = fn_em
							emit_top_method(&c, q, d, unit.id, fp, &lf.imports)
							c.emitter = b
							append_emitter_to_code_defs(&c, fn_em)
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
