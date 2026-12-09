package compile

import "core:fmt"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"

import "../ast"
import "../heap"
import inst "../instructions"
import "../ops"
import "../parser"
import "../types"

// ============================================================================
// Multi-Archive `.star` Combiner (`stock --merge` / `stock merge`)
// ============================================================================

@(private = "file")
InputStarArchive :: struct {
	filepath:   string,
	bytecode:   ^[dynamic]^inst.Instruction,
	methods:    map[string]int,
	consts:     []heap.ConstEntry,
	meta:       inst.StarArchiveMeta,
	pkg_id_map: map[string]string,
	root_types: map[string]bool,
	dedup_pids: map[string]bool, // target_pkg_ids in this archive that were deduplicated against an earlier archive
}

@(private = "file")
EntrypointCandidate :: struct {
	arch_idx:  int,
	func_name: string,
	pkg_name:  string,
	filepath:  string,
}

@(private = "file")
MergedPkgPlan :: struct {
	target_pkg_id:       string,
	declared_pkg:        string,
	is_exported:         bool,
	stub_files:          [dynamic]string,
	defined_syms:        map[string]string, // symbol -> defining archive path
	pure_objects:        [dynamic]inst.StarConstBinding,
	comptime_obj_fields: [dynamic]inst.StarConstBinding,
	comptime_vars:       [dynamic]inst.StarConstBinding,
}

@(private = "file")
StubReader :: struct {
	has_override: bool,
	data:         string,
	pos:          int,
}

@(private = "file")
read_prompt_line :: proc(sr: ^StubReader, arena: mem.Allocator) -> (line: string, ok: bool) {
	if sr.has_override {
		if sr.pos >= len(sr.data) {
			return "", false
		}
		start := sr.pos
		for sr.pos < len(sr.data) && sr.data[sr.pos] != '\n' {
			sr.pos += 1
		}
		raw := sr.data[start:sr.pos]
		if sr.pos < len(sr.data) && sr.data[sr.pos] == '\n' {
			sr.pos += 1
		}
		return strings.trim_right(raw, "\r"), true
	}

	buf := make([dynamic]u8, 0, 64, arena)
	one: [1]u8
	got_any := false
	for {
		n, err := os.read(os.stdin, one[:])
		if n > 0 {
			got_any = true
			if one[0] == '\n' {
				break
			}
			if one[0] != '\r' {
				append(&buf, one[0])
			}
		}
		if err != nil || n == 0 {
			break
		}
	}
	if !got_any {
		return "", false
	}
	return string(buf[:]), true
}

@(private = "file")
emit_prompt_text :: proc(capture: ^strings.Builder, text: string) {
	if capture != nil {
		strings.write_string(capture, text)
	} else {
		fmt.print(text)
	}
}

@(private = "file")
prompt_select_entrypoint :: proc(
	candidates: []EntrypointCandidate,
	sr: ^StubReader,
	capture: ^strings.Builder,
	arena: mem.Allocator,
) -> (selected_arch_idx: int, selected_func_name: string, err_msg: string, ok: bool) {
	b := strings.builder_make(arena)
	strings.write_string(&b, "Multiple entrypoints detected. Select which one to use:\n")
	for cand, idx in candidates {
		pkg_disp, _ := strings.replace_all(cand.pkg_name, "/", ".", arena)
		strings.write_string(
			&b,
			fmt.aprintf("  [%d] %s (package %s - %s)\n", idx + 1, cand.func_name, pkg_disp, cand.filepath, allocator = arena),
		)
	}
	strings.write_string(&b, "  [0] None (emit combined archive as a library)\n")
	strings.write_string(&b, fmt.aprintf("Select entrypoint [1-%d, 0]: ", len(candidates), allocator = arena))
	emit_prompt_text(capture, strings.to_string(b))

	for {
		raw_line, got_line := read_prompt_line(sr, arena)
		if !got_line {
			return -1, "", "Merge aborted: no entrypoint selected before end of input", false
		}
		trimmed := strings.trim_space(raw_line)
		if trimmed != "" {
			if strings.equal_fold(trimmed, "none") {
				return -1, "", "", true
			}
			if num, num_ok := strconv.parse_int(trimmed, 10); num_ok {
				if num == 0 {
					return -1, "", "", true
				}
				if num >= 1 && num <= len(candidates) {
					chosen := candidates[num - 1]
					return chosen.arch_idx, chosen.func_name, "", true
				}
			}
			// Allow selecting unambiguously by function name, package name, or archive filepath
			matched_idx := -1
			ambiguous := false
			for cand, cidx in candidates {
				if trimmed == cand.func_name || trimmed == cand.pkg_name || trimmed == cand.filepath {
					if matched_idx >= 0 {
						ambiguous = true
					} else {
						matched_idx = cidx
					}
				}
			}
			if matched_idx >= 0 && !ambiguous {
				chosen := candidates[matched_idx]
				return chosen.arch_idx, chosen.func_name, "", true
			}
		}

		emit_prompt_text(
			capture,
			fmt.aprintf("Invalid selection '%s'. Please enter a number between 0 and %d: ", trimmed, len(candidates), allocator = arena),
		)
	}
}

@(private = "file")
rewrite_stub_dep_targets :: proc(stub: string, pkg_id_map: map[string]string, arena: mem.Allocator) -> string {
	out := stub
	for old_pid, new_pid in pkg_id_map {
		if old_pid == "" || old_pid == new_pid {
			continue
		}
		old_tok := fmt.aprintf("\"__star_dep__/%s\"", old_pid, allocator = arena)
		if strings.contains(out, old_tok) {
			new_tok := fmt.aprintf("\"__star_dep__/%s\"", new_pid, allocator = arena)
			out, _ = strings.replace_all(out, old_tok, new_tok, arena)
		}
	}
	return out
}

@(private = "file")
stubs_slice_equal :: proc(a: []string, b: []string) -> bool {
	if len(a) != len(b) do return false
	for i in 0 ..< len(a) {
		if a[i] != b[i] do return false
	}
	return true
}

@(private = "file")
collect_stub_decl_names :: proc(stubs: []string, arena: mem.Allocator) -> (names: [dynamic]string, root_types: map[string]bool) {
	names = make([dynamic]string, 0, arena)
	root_types = make(map[string]bool, allocator = arena)
	seen := make(map[string]bool, allocator = arena)

	add_sym :: proc(names: ^[dynamic]string, seen: ^map[string]bool, nm: string) {
		if nm != "" && !seen[nm] {
			seen[nm] = true
			append(names, nm)
		}
	}

	for sf, idx in stubs {
		vpath := fmt.aprintf("<merge_stub_%d>", idx, allocator = arena)
		prog := parser.parse_source(sf, vpath, arena)
		for decl in prog.Decls {
			#partial switch d in decl {
			case ast.StClassDecl:
				root_types[d.Name] = true
				add_sym(&names, &seen, d.Name)
			case ast.StTraitDecl:
				root_types[d.Name] = true
				add_sym(&names, &seen, d.Name)
			case ast.StObjectDecl:
				root_types[d.Name] = true
				add_sym(&names, &seen, d.Name)
			case ast.StEnumDecl:
				root_types[d.Name] = true
				add_sym(&names, &seen, d.Name)
			case ast.StTypeAliasDecl:
				root_types[d.Name] = true
				add_sym(&names, &seen, d.Name)
			case ast.StMethodDecl:
				add_sym(&names, &seen, d.Name)
			case ast.StFieldDecl:
				add_sym(&names, &seen, d.Name)
			case ast.StExtensionDecl:
				recv_str := format_st_type(d.SelfParam.Type, arena, "*", false)
				for m in d.Methods {
					add_sym(&names, &seen, fmt.aprintf("ext#%s#%s", recv_str, m.Name, allocator = arena))
				}
			}
		}
	}
	return names, root_types
}

@(private = "file")
append_unique_const_binding :: proc(dst: ^[dynamic]inst.StarConstBinding, name: string, const_idx: int) {
	for existing in dst^ {
		if existing.name == name {
			return
		}
	}
	append(dst, inst.StarConstBinding{name = name, const_idx = const_idx})
}

@(private = "file")
extract_global_pkg_id :: proc(gname: string) -> string {
	rest := gname
	if strings.has_prefix(rest, "topvar$") {
		rest = rest[7:]
	} else if strings.has_prefix(rest, "object$") {
		rest = rest[7:]
	} else if strings.has_prefix(rest, "__init_obj$") {
		rest = rest[11:]
	} else {
		return ""
	}
	if strings.has_prefix(rest, "pkg$") {
		if slash := strings.index_byte(rest, '/'); slash > 0 {
			return rest[:slash]
		}
	}
	return ""
}

@(private = "file")
filter_dedup_init_items :: proc(
	items: []^inst.LabeledInstruction,
	dedup_pids: map[string]bool,
	emitted_globals: ^map[string]bool,
	dst: ^[dynamic]^inst.LabeledInstruction,
) {
	i := 0
	for i < len(items) {
		// Pattern 1: `(PushConst | MakeStruct)` + `Push("object$..." | "topvar$...")` + `Store`
		if i + 2 < len(items) {
			i0, ok0 := items[i].(^inst.Instruction)
			i1, ok1 := items[i + 1].(^inst.Instruction)
			i2, ok2 := items[i + 2].(^inst.Instruction)
			if ok0 && ok1 && ok2 &&
			   (i0.opcode == .PushConst || i0.opcode == .MakeStruct) &&
			   i1.opcode == .Push && i1.operand != nil && i1.operand.?.kind == string &&
			   i2.opcode == .Store {
				gname := i1.operand.?.value.(string)
				gpid := extract_global_pkg_id(gname)
				if gpid != "" && dedup_pids[gpid] && emitted_globals[gname] {
					i += 3
					continue
				}
				emitted_globals[gname] = true
			}
		}
		// Pattern 2: `Call("__init_obj$...")` + `Pop`
		if i + 1 < len(items) {
			i0, ok0 := items[i].(^inst.Instruction)
			i1, ok1 := items[i + 1].(^inst.Instruction)
			if ok0 && ok1 &&
			   i0.opcode == .Call && i0.operand != nil && i0.operand.?.kind == string &&
			   i1.opcode == .Pop {
				clbl := i0.operand.?.value.(string)
				if strings.has_prefix(clbl, "__init_obj$") {
					gpid := extract_global_pkg_id(clbl)
					if gpid != "" && dedup_pids[gpid] && emitted_globals[clbl] {
						i += 2
						continue
					}
					emitted_globals[clbl] = true
				}
			}
		}
		append(dst, items[i])
		i += 1
	}
}

merge_star_archives :: proc(
	input_paths: []string,
	out_path: string,
	arena: mem.Allocator,
	stdin_override: Maybe(string) = nil,
	prompt_capture: ^strings.Builder = nil,
) -> (
	written_path: string,
	err_msg: string,
	ok: bool,
) {
	if len(input_paths) < 2 {
		return "", "Expected at least two .star archives to merge", false
	}
	if out_path == "" {
		return "", "Missing output path '-o <out.star>' for '--merge'", false
	}

	archives := make([]InputStarArchive, len(input_paths), arena)
	candidates := make([dynamic]EntrypointCandidate, 0, len(input_paths), arena)

	for in_path, ai in input_paths {
		bc, raw_methods, consts, meta, rerr, rok := inst.try_read_star_file_with_meta(in_path, arena)
		if !rok {
			return "", rerr, false
		}
		arena_methods := make(map[string]int, len(raw_methods), arena)
		for mk, mv in raw_methods {
			arena_methods[mk] = mv
		}
		delete(raw_methods)

		if !meta.has_meta || len(meta.packages) == 0 {
			return "", fmt.aprintf("Cannot merge '%s': archive lacks module interface metadata (recompile it with 'stock --emit')", in_path, allocator = arena), false
		}

		archives[ai] = InputStarArchive {
			filepath   = in_path,
			bytecode   = bc,
			methods    = arena_methods,
			consts     = consts,
			meta       = meta,
			pkg_id_map = make(map[string]string, allocator = arena),
			root_types = make(map[string]bool, allocator = arena),
			dedup_pids = make(map[string]bool, allocator = arena),
		}

		_, has_entry_lbl := arena_methods["__entry_main"]
		if has_entry_lbl || meta.main_func != "" {
			fn_name := meta.main_func if meta.main_func != "" else "main"
			pkg_name := meta.packages[0].declared_pkg if meta.packages[0].declared_pkg != "" else "main"
			append(&candidates, EntrypointCandidate{
				arch_idx  = ai,
				func_name = fn_name,
				pkg_name  = pkg_name,
				filepath  = in_path,
			})
		}
	}

	// Resolve `@main` entrypoint selection (0, 1, or interactive prompt for 2+)
	selected_arch_idx := -1
	selected_main_func := ""
	if len(candidates) == 1 {
		selected_arch_idx = candidates[0].arch_idx
		selected_main_func = candidates[0].func_name
	} else if len(candidates) > 1 {
		sr := StubReader{}
		if ov, has_ov := stdin_override.?; has_ov {
			sr.has_override = true
			sr.data = ov
		}
		sel_idx, sel_fn, perr, pok := prompt_select_entrypoint(candidates[:], &sr, prompt_capture, arena)
		if !pok {
			return "", perr, false
		}
		selected_arch_idx = sel_idx
		selected_main_func = sel_fn
	}

	// Plan unified package namespaces, deduplicating identical bundled deps and merging same-named packages
	merged_pkgs := make([dynamic]MergedPkgPlan, 0, arena)
	pkg_plan_by_target := make(map[string]int, allocator = arena)
	next_pkg_idx := 0

	for &arch in archives {
		// Process bundled dependencies (`1..<len`) before root (`0`) so `__star_dep__` mappings exist
		order := make([dynamic]int, 0, len(arch.meta.packages), arena)
		for pi in 1 ..< len(arch.meta.packages) {
			append(&order, pi)
		}
		append(&order, 0)

		for pi in order {
			sp := arch.meta.packages[pi]
			is_exp := sp.is_exported || pi == 0
			decl_pkg := sp.declared_pkg
			if decl_pkg == "" {
				decl_pkg = "main"
			}

			norm_stubs := make([]string, len(sp.stub_files), arena)
			for sf, sfi in sp.stub_files {
				norm_stubs[sfi] = rewrite_stub_dep_targets(sf, arch.pkg_id_map, arena)
			}
			sym_names, rtypes := collect_stub_decl_names(norm_stubs, arena)
			if sp.orig_pkg_id == "" {
				for rt in rtypes {
					arch.root_types[rt] = true
				}
			}

			// Search existing merged packages with matching `declared_pkg`
			matched_plan_idx := -1
			is_exact_dedup := false
			for &mp, mpi in merged_pkgs {
				if mp.declared_pkg != decl_pkg {
					continue
				}
				if !(mp.is_exported && is_exp) && stubs_slice_equal(mp.stub_files[:], norm_stubs) {
					matched_plan_idx = mpi
					is_exact_dedup = true
					break
				}
				if mp.is_exported && is_exp {
					matched_plan_idx = mpi
					is_exact_dedup = false
					break
				}
			}

			if matched_plan_idx >= 0 {
				mp := &merged_pkgs[matched_plan_idx]
				if is_exact_dedup {
					mp.is_exported = mp.is_exported || is_exp
					arch.pkg_id_map[sp.orig_pkg_id] = mp.target_pkg_id
					arch.dedup_pids[mp.target_pkg_id] = true
					continue
				}

				// Same-named exported packages with distinct files: check for duplicate top-level symbols
				for sym in sym_names {
					if prev_arch, collision := mp.defined_syms[sym]; collision {
						return "", fmt.aprintf(
							"Cannot merge .star archives: duplicate symbol '%s' in package '%s' (defined in both '%s' and '%s')",
							sym, decl_pkg, prev_arch, arch.filepath,
							allocator = arena,
						), false
					}
				}
				for sym in sym_names {
					mp.defined_syms[sym] = arch.filepath
				}
				for ns in norm_stubs {
					append(&mp.stub_files, ns)
				}
				mp.is_exported = true
				arch.pkg_id_map[sp.orig_pkg_id] = mp.target_pkg_id
			} else {
				target_pid := fmt.aprintf("pkg$%d$%s", next_pkg_idx, decl_pkg, allocator = arena)
				next_pkg_idx += 1

				plan := MergedPkgPlan {
					target_pkg_id       = target_pid,
					declared_pkg        = decl_pkg,
					is_exported         = is_exp,
					stub_files          = make([dynamic]string, 0, len(norm_stubs), arena),
					defined_syms        = make(map[string]string, allocator = arena),
					pure_objects        = make([dynamic]inst.StarConstBinding, 0, arena),
					comptime_obj_fields = make([dynamic]inst.StarConstBinding, 0, arena),
					comptime_vars       = make([dynamic]inst.StarConstBinding, 0, arena),
				}
				for ns in norm_stubs {
					append(&plan.stub_files, ns)
				}
				for sym in sym_names {
					plan.defined_syms[sym] = arch.filepath
				}
				plan_idx := len(merged_pkgs)
				append(&merged_pkgs, plan)
				pkg_plan_by_target[target_pid] = plan_idx
				arch.pkg_id_map[sp.orig_pkg_id] = target_pid
			}
		}
	}

	// Relocate constants, definitions, package initializers, tests, and the selected `@main`
	merged_consts := make([dynamic]heap.ConstEntry, 0, arena)
	c := StCompiler {
		consts    = &merged_consts,
		code_defs = make([dynamic]^inst.LabeledInstruction, 0, arena),
		arena     = arena,
	}

	emitted_def_blocks := make(map[string]bool, allocator = arena)
	emitted_impl_labels := make(map[string]bool, allocator = arena)
	emitted_globals := make(map[string]bool, allocator = arena)
	merged_main_code := make([dynamic]^inst.LabeledInstruction, 0, arena)
	selected_entry_code := make([dynamic]^inst.LabeledInstruction, 0, arena)
	merged_test_counter := 0

	for &arch, ai in archives {
		lib := LoadedStarLib {
			filepath   = arch.filepath,
			lib_uid    = ai,
			bytecode   = arch.bytecode,
			methods    = arch.methods,
			consts     = arch.consts,
			meta       = arch.meta,
			pkg_id_map = arch.pkg_id_map,
			root_types = arch.root_types,
		}

		const_base := len(merged_consts)
		for ce in arch.consts {
			nce := ce
			if len(ce.elems) > 0 {
				nelems := make([]int, len(ce.elems), arena)
				for el, idx in ce.elems {
					nelems[idx] = el + const_base
				}
				nce.elems = nelems
			}
			if len(ce.fields) > 0 {
				nfields := make([]heap.ConstField, len(ce.fields), arena)
				for cf, idx in ce.fields {
					nfields[idx] = heap.ConstField{
						name      = strings.clone(cf.name, arena),
						const_idx = cf.const_idx + const_base,
					}
				}
				nce.fields = nfields
			}
			#partial switch ce.kind {
			case .Struct:
				nce.str_name = remap_star_struct_type(&lib, ce.str_name, arena)
			case .Variant:
				nce.str_name = remap_star_variant_tag(&lib, ce.str_name, arena)
			case .Closure:
				nce.str_name = remap_star_code_label(&lib, ce.str_name, arena)
			}
			append(&merged_consts, nce)
		}

		// Merge compile-time constant bindings onto their target `MergedPkgPlan`
		for sp in arch.meta.packages {
			tpid, has_t := arch.pkg_id_map[sp.orig_pkg_id]
			if !has_t do continue
			pidx, has_p := pkg_plan_by_target[tpid]
			if !has_p do continue
			mp := &merged_pkgs[pidx]
			for b_po in sp.pure_objects {
				append_unique_const_binding(&mp.pure_objects, b_po.name, b_po.const_idx + const_base)
			}
			for b_cof in sp.comptime_obj_fields {
				append_unique_const_binding(&mp.comptime_obj_fields, b_cof.name, b_cof.const_idx + const_base)
			}
			for b_cv in sp.comptime_vars {
				append_unique_const_binding(&mp.comptime_vars, b_cv.name, b_cv.const_idx + const_base)
			}
		}

		bc_len := len(arch.bytecode)
		start_main_pc := 0
		if sm, has_sm := arch.methods["__start_main"]; has_sm {
			start_main_pc = sm
		}
		halt_end_pc := bc_len
		for halt_end_pc > start_main_pc && arch.bytecode[halt_end_pc - 1].opcode == .Halt {
			halt_end_pc -= 1
		}
		init_end_pc := halt_end_pc
		has_entry_main := false
		entry_main_pc := halt_end_pc
		if em, has_em := arch.methods["__entry_main"]; has_em && em >= start_main_pc && em <= halt_end_pc {
			has_entry_main = true
			entry_main_pc = em
			init_end_pc = em
		}
		def_start_pc := 1 if (start_main_pc > 0 && arch.bytecode[0].opcode == .Jump) else 0

		st := RelocatedStarState {
			const_base       = const_base,
			start_main_pc    = start_main_pc,
			init_end_pc      = init_end_pc,
			pc_entry_labels  = make(map[int][dynamic]string, allocator = arena),
			pc_primary_label = make(map[int]string, allocator = arena),
			pc_branch_label  = make(map[int]string, allocator = arena),
		}

		mkeys := make([dynamic]string, 0, len(arch.methods), arena)
		for k in arch.methods do append(&mkeys, k)
		slice.sort(mkeys[:])

		impl_labels := make([dynamic]string, 0, arena)
		block_start_set := make(map[int]bool, allocator = arena)

		for orig_lbl in mkeys {
			pc := arch.methods[orig_lbl]
			if strings.has_prefix(orig_lbl, "$impl$") {
				append(&impl_labels, remap_star_impl_label(&lib, orig_lbl, arena))
				continue
			}
			if orig_lbl == "__start_main" || orig_lbl == "__entry_main" || is_star_branch_label(orig_lbl) {
				continue
			}
			if pc >= def_start_pc && pc < start_main_pc {
				remapped := ""
				is_test_lbl := strings.has_prefix(orig_lbl, "test$")
				if is_test_lbl {
					rest := orig_lbl[5:]
					sep := strings.index_byte(rest, '$')
					disp := rest[sep + 1:] if sep >= 0 else rest
					remapped = fmt.aprintf("test$%04d$%s", merged_test_counter, disp, allocator = arena)
					merged_test_counter += 1
				} else {
					remapped = remap_star_code_label(&lib, orig_lbl, arena)
				}

				if _, exists := st.pc_entry_labels[pc]; !exists {
					st.pc_entry_labels[pc] = make([dynamic]string, 0, 2, arena)
					block_start_set[pc] = true
				}
				append(&st.pc_entry_labels[pc], remapped)
				if !is_test_lbl {
					if _, has_p := st.pc_primary_label[pc]; !has_p {
						st.pc_primary_label[pc] = remapped
					}
				}
			}
		}
		for pc, elbls in st.pc_entry_labels {
			if _, has_p := st.pc_primary_label[pc]; !has_p && len(elbls) > 0 {
				st.pc_primary_label[pc] = elbls[0]
			}
		}

		scan_end := halt_end_pc if (ai == selected_arch_idx && has_entry_main) else init_end_pc
		scan_ranges := [2][2]int{{def_start_pc, start_main_pc}, {start_main_pc, scan_end}}
		for rng in scan_ranges {
			for pc in rng[0] ..< rng[1] {
				ins := arch.bytecode[pc]
				#partial switch ins.opcode {
				case .Jump, .JumpIf, .JumpIfNot, .Call, .MakeClosure:
					if ins.operand != nil && ins.operand.?.kind == i64 {
						tpc := int(ins.operand.?.value.(i64))
						if _, has_p := st.pc_primary_label[tpc]; !has_p {
							if _, has_b := st.pc_branch_label[tpc]; !has_b {
								st.pc_branch_label[tpc] = st_new_label(&c)
							}
						}
					}
				}
			}
		}

		// Relocate non-duplicate `DefBlock` ranges
		if start_main_pc > def_start_pc {
			sorted_pcs := make([dynamic]int, 0, len(block_start_set) + 1, arena)
			for bpc in block_start_set {
				append(&sorted_pcs, bpc)
			}
			slice.sort(sorted_pcs[:])
			if len(sorted_pcs) == 0 || sorted_pcs[0] > def_start_pc {
				inject_at(&sorted_pcs, 0, def_start_pc)
			}
			append(&sorted_pcs, start_main_pc)

			for bi in 0 ..< len(sorted_pcs) - 1 {
				b0 := sorted_pcs[bi]
				b1 := sorted_pcs[bi + 1]
				prim, has_prim := st.pc_primary_label[b0]
				if has_prim && !strings.has_prefix(prim, "__lambda_") {
					if emitted_def_blocks[prim] {
						continue
					}
					emitted_def_blocks[prim] = true
				}
				relocate_star_instruction_range(&c, &lib, &st, b0, b1, true, &c.code_defs)
			}
		}

		for impl_lbl in impl_labels {
			if !emitted_impl_labels[impl_lbl] {
				emitted_impl_labels[impl_lbl] = true
				append(&c.code_defs, inst.str_to_labeled_inst(impl_lbl, arena))
			}
		}

		// Relocate package initialization (`start_main_pc ..< init_end_pc`)
		if init_end_pc > start_main_pc {
			raw_init := make([dynamic]^inst.LabeledInstruction, 0, init_end_pc - start_main_pc + 2, arena)
			relocate_star_instruction_range(&c, &lib, &st, start_main_pc, init_end_pc, false, &raw_init)
			filter_dedup_init_items(raw_init[:], arch.dedup_pids, &emitted_globals, &merged_main_code)
		}

		// Relocate selected `@main` invocation (`entry_main_pc ..< halt_end_pc`)
		if ai == selected_arch_idx && has_entry_main && halt_end_pc > entry_main_pc {
			append(&selected_entry_code, inst.str_to_labeled_inst("__entry_main", arena))
			relocate_star_instruction_range(&c, &lib, &st, entry_main_pc, halt_end_pc, false, &selected_entry_code)
		}
	}

	for item in selected_entry_code {
		append(&merged_main_code, item)
	}
	append(&merged_main_code, inst.instruction(.Halt, nil, arena))

	is_merged_lib := selected_arch_idx < 0 && merged_test_counter == 0
	if is_merged_lib {
		for arch in archives {
			if !arch.meta.is_library && arch.meta.main_func == "" {
				is_merged_lib = false
				break
			}
		}
	}

	full_code := make([dynamic]^inst.LabeledInstruction, 0, len(c.code_defs) + len(merged_main_code) + 2, arena)
	if len(c.code_defs) > 0 {
		append(&full_code, inst.instruction(.Jump, types.data("__start_main", arena), arena))
		for di in c.code_defs {
			append(&full_code, di)
		}
	}
	append(&full_code, inst.str_to_labeled_inst("__start_main", arena))
	for mi in merged_main_code {
		append(&full_code, mi)
	}

	bc_out, label_map := inst.resolve_labels_with_map(full_code[:], arena, merged_consts[:])
	defer delete(label_map)

	// Place exported packages ahead of internal non-exported dependencies in metadata
	ordered_plans := make([dynamic]MergedPkgPlan, 0, len(merged_pkgs), arena)
	for mp in merged_pkgs {
		if mp.is_exported {
			append(&ordered_plans, mp)
		}
	}
	for mp in merged_pkgs {
		if !mp.is_exported {
			append(&ordered_plans, mp)
		}
	}

	out_pkgs := make([]inst.StarPackageEntry, len(ordered_plans), arena)
	for mp, mpi in ordered_plans {
		out_pkgs[mpi] = inst.StarPackageEntry {
			orig_pkg_id         = mp.target_pkg_id,
			declared_pkg        = mp.declared_pkg,
			is_exported         = mp.is_exported,
			stub_files          = mp.stub_files[:],
			pure_objects        = mp.pure_objects[:],
			comptime_obj_fields = mp.comptime_obj_fields[:],
			comptime_vars       = mp.comptime_vars[:],
		}
	}

	out_meta := inst.StarArchiveMeta {
		version    = inst.STAR_VERSION,
		has_meta   = true,
		is_library = is_merged_lib,
		main_func  = "" if is_merged_lib else selected_main_func,
		packages   = out_pkgs,
	}
	inst.write_star_file_with_meta(out_path, bc_out[:], label_map, merged_consts[:], out_meta, arena)
	return out_path, "", true
}

merge_star_archives_or_exit :: proc(input_paths: []string, out_path: string, arena: mem.Allocator) -> string {
	written, err_msg, ok := merge_star_archives(input_paths, out_path, arena)
	if !ok {
		fmt.eprintfln("Error: %s", err_msg)
		os.exit(1)
	}
	return written
}
