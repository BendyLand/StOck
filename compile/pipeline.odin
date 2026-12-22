package compile

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"

import "../ast"
import "../heap"
import inst "../instructions"
import "../parser"
import tok "../tokens"
import "../types"

// ============================================================================
// Multi-Package StOck (.st) Compiler -> Stack Machine VM Bytecode
// ============================================================================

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
		bc, methods, consts, meta := inst.read_star_file_with_meta(input_path, arena)
		defer delete(methods)
		inst.write_star_file_with_meta(target_out, bc[:], methods, consts, meta, arena)
		return target_out
	}

	units := load_package_graph_from_entry(input_path, arena)
	emitter, compiler := compile_package_units_detailed(units, arena)
	is_lib := is_library_compilation(compiler, units)
	meta := build_star_archive_meta(compiler, units, is_lib)
	bytecode, label_map := inst.resolve_labels_with_map(emitter.code[:], arena, emitter.consts[:])
	defer delete(label_map)

	inst.write_star_file_with_meta(target_out, bytecode[:], label_map, emitter.consts[:], meta, arena)
	return target_out
}

// Compiles a `.st` file, package directory, or `.star` archive and bundles it with the host
// (or `--target-bin`) `stock` VM binary into a zero-dependency standalone native executable.
bundle_to_executable :: proc(
	input_path: string,
	out_path: string,
	target_bin: string,
	arena: mem.Allocator,
) -> (written_path: string, err_msg: string, ok: bool) {
	target_out := out_path if out_path != "" else inst.default_bundle_output_path(input_path, target_bin, arena)

	star_bytes: []u8
	if is_existing_star_archive(input_path, arena) {
		bc, methods, consts, meta, rerr, rok := inst.try_read_star_file_with_meta(input_path, arena)
		if !rok {
			return "", rerr, false
		}
		defer delete(methods)
		if meta.has_meta && meta.is_library {
			return "", fmt.aprintf("Cannot bundle library archive '%s' without an entrypoint (@main or top-level code)", input_path, allocator = arena), false
		}
		star_bytes = inst.encode_star_bytes_with_meta(bc[:], methods, consts, meta, arena)
	} else {
		units := load_package_graph_from_entry(input_path, arena)
		emitter, compiler := compile_package_units_detailed(units, arena)
		if is_library_compilation(compiler, units) {
			return "", fmt.aprintf("Cannot bundle library '%s' without an entrypoint (@main or top-level statements)", input_path, allocator = arena), false
		}
		meta := build_star_archive_meta(compiler, units, false)
		bytecode, label_map := inst.resolve_labels_with_map(emitter.code[:], arena, emitter.consts[:])
		defer delete(label_map)
		star_bytes = inst.encode_star_bytes_with_meta(bytecode[:], label_map, emitter.consts[:], meta, arena)
	}

	werr, wok := inst.write_bundled_executable(target_out, target_bin, star_bytes, arena)
	if !wok {
		return "", werr, false
	}
	return target_out, "", true
}

// Compiles an in-memory source snippet (e.g. `stock -e '<code>'`) relative to the working directory.
compile_inline_source :: proc(source: string, virtual_label: string, arena: mem.Allocator) -> CompiledBundle {
	prog := parser.parse_source(source, virtual_label, arena)
	prog.Filepath = virtual_label
	units := load_package_graph_from_ast(prog, arena)
	if len(units) > 0 && units[0].is_root {
		units[0].dir_path = "."
	}
	emitter := compile_package_units(units, arena)
	bc, label_map := inst.resolve_labels_with_map(emitter.code[:], arena, emitter.consts[:])
	return CompiledBundle{
		bytecode = bc,
		methods  = label_map,
		consts   = emitter.consts[:],
	}
}

format_repl_inferred_type :: proc(
	t: ^ast.StType,
	imports: ^FileImports,
	arena: mem.Allocator,
) -> string {
	if t == nil do return "Any"
	switch x in t^ {
	case ast.StNamedType:
		if x.Name == "$BranchAny" {
			return "Any"
		}
		base := short_qkey_display(x.Name)
		raw := x.Name
		if strings.has_prefix(raw, "object$") {
			raw = raw[7:]
		} else if strings.has_prefix(raw, "enum$") {
			raw = raw[5:]
		}
		if slash := strings.last_index_byte(raw, '/'); slash > 0 && imports != nil {
			pkg_id := raw[:slash]
			is_using := false
			for up in imports.using_pkgs {
				if up == pkg_id {
					is_using = true
					break
				}
			}
			is_sel := false
			for local_n, sel in imports.selective_syms {
				if sel.pkg_id == pkg_id && sel.orig_name == base {
					base = local_n
					is_sel = true
					break
				}
			}
			if !is_using && !is_sel {
				for al_name, target_pid in imports.aliases {
					if target_pid == pkg_id {
						base = fmt.aprintf("%s.%s", al_name, base, allocator = arena)
						break
					}
				}
			}
		}
		if len(x.TypeArgs) == 0 {
			return base
		}
		b := strings.builder_make(arena)
		strings.write_string(&b, base)
		strings.write_byte(&b, '[')
		for ta, idx in x.TypeArgs {
			if idx > 0 do strings.write_string(&b, ", ")
			strings.write_string(&b, format_repl_inferred_type(ta, imports, arena))
		}
		strings.write_byte(&b, ']')
		return strings.to_string(b)
	case ast.StTupleType:
		b := strings.builder_make(arena)
		strings.write_byte(&b, '(')
		for el, idx in x.ElemTypes {
			if idx > 0 do strings.write_string(&b, ", ")
			strings.write_string(&b, format_repl_inferred_type(el, imports, arena))
		}
		strings.write_byte(&b, ')')
		return strings.to_string(b)
	case ast.StFuncType:
		b := strings.builder_make(arena)
		if len(x.ParamTypes) == 1 {
			strings.write_string(&b, format_repl_inferred_type(x.ParamTypes[0], imports, arena))
		} else {
			strings.write_byte(&b, '(')
			for pt, idx in x.ParamTypes {
				if idx > 0 do strings.write_string(&b, ", ")
				strings.write_string(&b, format_repl_inferred_type(pt, imports, arena))
			}
			strings.write_byte(&b, ')')
		}
		strings.write_string(&b, " => ")
		strings.write_string(&b, format_repl_inferred_type(x.ReturnType, imports, arena))
		return strings.to_string(b)
	}
	return "Any"
}

// Non-exiting compiler probe/compile helper for interactive `stock repl` turns.
// When `emit_bytecode` is false, performs full lex/parse/resolve/typecheck/compile under diagnostic capture
// without resolving labels, returning the formatted static type of `probe_var` (if requested).
try_compile_repl_source :: proc(
	source: string,
	probe_var: string,
	emit_bytecode: bool,
	arena: mem.Allocator,
) -> (
	bundle: CompiledBundle,
	inferred_type: string,
	diags: []tok.CapturedDiagnostic,
	ok: bool,
) {
	tok.begin_diagnostic_capture(arena)
	defer tok.end_diagnostic_capture()

	prog := parser.parse_source(source, "<repl>", arena)
	prog.Filepath = "<repl>"
	units := load_package_graph_from_ast(prog, arena)
	if len(units) > 0 && units[0].is_root {
		units[0].dir_path = "."
	}
	emitter, compiler := compile_package_units_detailed(units, arena)
	captured := tok.get_captured_diagnostics()
	has_err := false
	for d in captured {
		if d.severity == .Error {
			has_err = true
			break
		}
	}
	if has_err {
		out_diags := make([]tok.CapturedDiagnostic, len(captured), arena)
		copy(out_diags, captured)
		return CompiledBundle{}, "", out_diags, false
	}

	if probe_var != "" && compiler != nil {
		inferred_type = "Any"
		if fd, has_fd := compiler.top_vars[probe_var]; has_fd {
			eff_t := fd.Type
			var_imports: ^FileImports = nil
			if len(units) > 0 && len(units[0].files) > 0 {
				var_imports = &units[0].files[0].imports
			}
			if eff_t == nil && fd.Init != nil && var_imports != nil {
				fs := make_func_scope(arena, units[0].id, "<repl>", var_imports, "", "", "", false)
				eff_t = infer_concrete_expr_type(compiler, &fs, fd.Init, false)
			}
			if eff_t != nil {
				inferred_type = format_repl_inferred_type(eff_t, var_imports, arena)
			}
		}
	}

	if emit_bytecode {
		bc, label_map := inst.resolve_labels_with_map(emitter.code[:], arena, emitter.consts[:])
		bundle = CompiledBundle{
			bytecode = bc,
			methods  = label_map,
			consts   = emitter.consts[:],
		}
	}
	return bundle, inferred_type, nil, true
}

is_library_compilation :: proc(c: ^StCompiler, units: []^PackageUnit) -> bool {
	if c.main_func_key != "" || c.test_counter > 0 {
		return false
	}
	for u in units {
		if !u.is_root do continue
		for lf in u.files {
			for decl in lf.prog.Decls {
				if _, is_te := decl.(ast.StTopExpr); is_te {
					return false
				}
			}
		}
	}
	return true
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
		ext_methods         = make(map[string][dynamic]RegisteredExtensionMethod, allocator = arena),
		decl_sites          = make(map[string]DeclSiteInfo, allocator = arena),
		comptime_vars       = make(map[string]int, allocator = arena),
		comptime_obj_fields = make(map[string]int, allocator = arena),
		pure_objects        = make(map[string]int, allocator = arena),
		private_syms        = make(map[string]bool, allocator = arena),
		pkg_display         = make(map[string]string, allocator = arena),
		test_labels         = make(map[string]string, allocator = arena),
		pending_lambdas     = make([dynamic]DeferredLambda, 0, arena),
		eval_comptime_fn    = try_eval_comptime_expr,
	}

	object_order := make([dynamic]ObjectInitItem, 0, arena)
	emitted_top_funcs := make(map[string]bool, allocator = arena)
	relocated_star_libs := make(map[string]RelocatedStarState, allocator = arena)
	pkg_ext_counters := make(map[string]int, allocator = arena)
	unit_ext_qkeys := make(map[string][dynamic]string, allocator = arena)
	has_root_top_expr := false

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
					if !unit.is_precompiled_star && !unit.is_precompiled_sub {
						append(&object_order, ObjectInitItem{
							qkey         = q,
							decl         = d,
							pkg_id       = unit.id,
							filepath     = fp,
							file_imports = &lf.imports,
						})
					}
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
				case ast.StExtensionDecl:
					for m in d.Methods {
						ext_idx := pkg_ext_counters[unit.id]
						pkg_ext_counters[unit.id] = ext_idx + 1
						raw_fn := fmt.aprintf("__ext$%d$%s", ext_idx, m.Name, allocator = arena)
						q := pkg_qual(unit.id, raw_fn, arena)

						comb_tp := make([dynamic]string, 0, len(d.TypeParams) + len(m.TypeParams), arena)
						for tp in d.TypeParams do append(&comb_tp, tp)
						for tp in m.TypeParams {
							already := false
							for ex_tp in comb_tp {
								if ex_tp == tp {
									already = true
									break
								}
							}
							if !already do append(&comb_tp, tp)
						}

						comb_tb := make([dynamic]ast.StTypeBound, 0, len(d.TypeBounds) + len(m.TypeBounds), arena)
						for tb in d.TypeBounds do append(&comb_tb, tb)
						for tb in m.TypeBounds do append(&comb_tb, tb)

						comb_params := make([]ast.StParam, 1 + len(m.Params), arena)
						comb_params[0] = d.SelfParam
						for mp, pi in m.Params {
							comb_params[1 + pi] = mp
						}

						is_priv := d.IsPrivate || m.IsPrivate
						synth_md := m
						synth_md.Name = raw_fn
						synth_md.IsPrivate = is_priv
						synth_md.TypeParams = comb_tp[:]
						synth_md.TypeBounds = comb_tb[:]
						synth_md.Params = comb_params

						c.top_funcs[q] = synth_md
						c.decl_sites[q] = site
						if is_priv do c.private_syms[q] = true

						u_list := unit_ext_qkeys[unit.id]
						if u_list == nil {
							u_list = make([dynamic]string, 0, arena)
						}
						append(&u_list, q)
						unit_ext_qkeys[unit.id] = u_list

						m_list := c.ext_methods[m.Name]
						if m_list == nil {
							m_list = make([dynamic]RegisteredExtensionMethod, 0, arena)
						}
						append(&m_list, RegisteredExtensionMethod{
							func_qkey   = q,
							func_label  = fmt.aprintf("top$%s", q, allocator = arena),
							ext_tparams = d.TypeParams,
							ext_tbounds = d.TypeBounds,
							self_param  = d.SelfParam,
							recv_head   = "*",
							method      = m,
							is_private  = is_priv,
							site        = site,
						})
						c.ext_methods[m.Name] = m_list
						c.ext_counter += 1
					}
				case ast.StTopExpr:
					if unit.is_root do has_root_top_expr = true
				}
			}
		}
	}

	// Resolve canonical receiver heads for all registered extension methods now that all types/aliases are registered
	for mname, &mlist in c.ext_methods {
		for &ext in mlist {
			ext.recv_head = canonical_extension_head(&c, ext.site.pkg_id, ext.site.file_imports, ext.self_param.Type, ext.ext_tparams)
		}
		_ = mname
	}

	// Enforce same-file extension & sub-trait sealing invariants for all `sealed trait` hierarchies
	validate_sealed_trait_extensions(&c)
	validate_trait_tailrec_annotations(&c)

	// Stage 1: Link precompiled `.star` libraries and emit all classes, objects, enum methods, trait defaults, and pure helper `def`s
	for unit in units {
		if unit.is_precompiled_star && unit.star_lib != nil {
			relocated_star_libs[unit.id] = link_star_library_defs(&c, unit.star_lib)
		}
	}

	defs_emitter.code = make([dynamic]^inst.LabeledInstruction, 0, arena)
	c.emitter = defs_emitter
	for unit in units {
		if unit.is_precompiled_star || unit.is_precompiled_sub do continue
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
		if ext_qs, has_exts := unit_ext_qkeys[unit.id]; has_exts {
			for eq in ext_qs {
				smd := c.top_funcs[eq]
				es := c.decl_sites[eq]
				if !method_uses_pkg_vars(&c, unit.id, smd) {
					emit_top_method(&c, eq, smd, es.pkg_id, es.filepath, es.file_imports)
					emitted_top_funcs[eq] = true
				}
			}
		}
	}
	for item in defs_emitter.code {
		append(&c.code_defs, item)
	}
	c.emitter = b
	drain_pending_lambdas_to_defs(&c)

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
				continue
			}
		}
		// Fallback: emit runtime `__init_obj$<qkey>` into `c.code_defs`
		init_em := make_sub_emitter(&c)
		c.emitter = init_em
		emit_object_init(&c, item.qkey, item.decl, item.pkg_id, item.filepath, item.file_imports)
		c.emitter = b
		append_emitter_to_code_defs(&c, init_em)
		drain_pending_lambdas_to_defs(&c)
	}

	// Stage 3: Evaluate package-level `val`s on the compile-time VM and emit remaining non-@main `def`s
	for unit in units {
		if unit.is_precompiled_star || unit.is_precompiled_sub do continue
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
						drain_pending_lambdas_to_defs(&c)
					}
				}
			}
		}
		if ext_qs, has_exts := unit_ext_qkeys[unit.id]; has_exts {
			for eq in ext_qs {
				if !emitted_top_funcs[eq] {
					smd := c.top_funcs[eq]
					es := c.decl_sites[eq]
					fn_em := make_sub_emitter(&c)
					c.emitter = fn_em
					emit_top_method(&c, eq, smd, es.pkg_id, es.filepath, es.file_imports)
					c.emitter = b
					append_emitter_to_code_defs(&c, fn_em)
					emitted_top_funcs[eq] = true
					drain_pending_lambdas_to_defs(&c)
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
							drain_pending_lambdas_to_defs(&c)
						}
					}
				}
			}
		}
	}

	// Stage 5: Emit program bootstrap (`__start_main`), prune unreachable definitions,
	// compact unused constant pool entries, and assemble final bytecode.
	main_em := make_sub_emitter(&c)
	c.emitter = main_em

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
		if unit.is_precompiled_sub do continue
		if unit.is_precompiled_star {
			if st, ok := relocated_star_libs[unit.id]; ok && unit.star_lib != nil {
				st_copy := st
				emit_star_library_init(&c, unit.star_lib, &st_copy)
			}
			continue
		}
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
						emit_st_void_expr(&c, &fs, d.Expr)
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

	c.emitter = b
	drain_pending_lambdas_to_defs(&c)
	is_lib := c.main_func_key == "" && !has_root_top_expr && c.test_counter == 0
	b.code, b.consts = prune_and_peephole_bundle(&c, c.code_defs[:], main_em.code[:], is_lib)

	out_c := new(StCompiler, arena)
	out_c^ = c
	return b, out_c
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
