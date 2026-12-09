package compile

import "core:fmt"
import "core:mem"
import "core:strings"

import "../heap"
import inst "../instructions"
import "../ops"
import "../types"

// ============================================================================
// Post-Emit Peephole Optimizer, Whole-Program RTA Dead-Code Pruner &
// Constant Pool Compactor
// ============================================================================

@(private = "file")
VirtualMethodTag :: struct {
	owner_type:  string,
	method_name: string,
}

@(private = "file")
DefBlock :: struct {
	entry_labels: [dynamic]string,
	vmethods:     [dynamic]VirtualMethodTag,
	items:        [dynamic]^inst.LabeledInstruction,
	is_root:      bool,
}

@(private = "file")
is_internal_branch_label :: proc(s: string) -> bool {
	if len(s) < 2 || s[0] != 'L' {
		return false
	}
	for i in 1 ..< len(s) {
		if s[i] < '0' || s[i] > '9' {
			return false
		}
	}
	return true
}

@(private = "file")
make_def_block :: proc(arena: mem.Allocator) -> DefBlock {
	return DefBlock {
		entry_labels = make([dynamic]string, 0, arena),
		vmethods     = make([dynamic]VirtualMethodTag, 0, arena),
		items        = make([dynamic]^inst.LabeledInstruction, 0, arena),
	}
}

@(private = "file")
classify_def_entry_label :: proc(blk: ^DefBlock, lbl: string) {
	if strings.has_prefix(lbl, "test$") {
		blk.is_root = true
		return
	}
	if strings.has_prefix(lbl, "top$") ||
	   strings.has_prefix(lbl, "ctor$") ||
	   strings.has_prefix(lbl, "init$") ||
	   strings.has_prefix(lbl, "__") ||
	   strings.has_prefix(lbl, "$impl$") {
		return
	}
	if gidx := strings.index(lbl, ".$get$"); gidx > 0 {
		append(&blk.vmethods, VirtualMethodTag{
			owner_type  = lbl[:gidx],
			method_name = lbl[gidx + 6:],
		})
	} else if dot := strings.last_index_byte(lbl, '.'); dot > 0 {
		append(&blk.vmethods, VirtualMethodTag{
			owner_type  = lbl[:dot],
			method_name = lbl[dot + 1:],
		})
	}
}

@(private = "file")
decompose_def_blocks :: proc(
	defs_code: []^inst.LabeledInstruction,
	arena: mem.Allocator,
) -> (
	[dynamic]DefBlock,
	[dynamic]string,
) {
	blocks := make([dynamic]DefBlock, 0, arena)
	impl_labels := make([dynamic]string, 0, arena)
	cur: DefBlock
	has_cur := false

	for li in defs_code {
		switch x in li {
		case string:
			if strings.has_prefix(x, "$impl$") {
				append(&impl_labels, x)
			} else if is_internal_branch_label(x) {
				if !has_cur {
					cur = make_def_block(arena)
					has_cur = true
				}
				append(&cur.items, li)
			} else {
				if has_cur && len(cur.items) > 0 {
					append(&blocks, cur)
					cur = make_def_block(arena)
				} else if !has_cur {
					cur = make_def_block(arena)
					has_cur = true
				}
				append(&cur.entry_labels, x)
				classify_def_entry_label(&cur, x)
			}
		case ^inst.Instruction:
			if !has_cur {
				cur = make_def_block(arena)
				has_cur = true
			}
			append(&cur.items, li)
		}
	}
	if has_cur && (len(cur.entry_labels) > 0 || len(cur.items) > 0) {
		append(&blocks, cur)
	}
	return blocks, impl_labels
}

@(private = "file")
peephole_block_items :: proc(
	items: []^inst.LabeledInstruction,
	arena: mem.Allocator,
) -> [dynamic]^inst.LabeledInstruction {
	cur := make([dynamic]^inst.LabeledInstruction, len(items), arena)
	copy(cur[:], items)

	for {
		loaded_slots := make(map[i64]int, allocator = arena)
		for li in cur {
			if ins, is_i := li.(^inst.Instruction); is_i && ins.opcode == .LoadLocal {
				if ins.operand != nil && ins.operand.?.kind == i64 {
					slot := ins.operand.?.value.(i64)
					loaded_slots[slot] = loaded_slots[slot] + 1
				}
			}
		}

		next := make([dynamic]^inst.LabeledInstruction, 0, len(cur), arena)
		changed := false
		i := 0
		for i < len(cur) {
			if i + 1 < len(cur) {
				i0, ok0 := cur[i].(^inst.Instruction)
				i1, ok1 := cur[i + 1].(^inst.Instruction)
				if ok0 && ok1 && (i0.opcode == .Push || i0.opcode == .PushConst) {
					if i1.opcode == .Pop {
						i += 2
						changed = true
						continue
					}
					if i1.opcode == .StoreLocal && i1.operand != nil && i1.operand.?.kind == i64 {
						slot := i1.operand.?.value.(i64)
						if slot >= 0 && loaded_slots[slot] == 0 {
							i += 2
							changed = true
							continue
						}
					}
				}
			}
			append(&next, cur[i])
			i += 1
		}
		cur = next
		if !changed {
			break
		}
	}
	return cur
}

@(private = "file")
PruneCtx :: struct {
	consts:         []heap.ConstEntry,
	blocks:         []DefBlock,
	label_to_block: map[string]int,
	live_blocks:    []bool,
	live_consts:    []bool,
	live_types:     map[string]bool,
	called_methods: map[string]bool,
	block_queue:    [dynamic]int,
	arena:          mem.Allocator,
}

@(private = "file")
enqueue_live_block :: proc(ctx: ^PruneCtx, bi: int) {
	if bi >= 0 && bi < len(ctx.blocks) && !ctx.live_blocks[bi] {
		ctx.live_blocks[bi] = true
		append(&ctx.block_queue, bi)
	}
}

@(private = "file")
mark_const_live :: proc(ctx: ^PruneCtx, cidx: int) {
	if cidx < 0 || cidx >= len(ctx.consts) || ctx.live_consts[cidx] {
		return
	}
	ctx.live_consts[cidx] = true
	ce := ctx.consts[cidx]
	#partial switch ce.kind {
	case .Closure:
		if bi, ok := ctx.label_to_block[ce.str_name]; ok {
			enqueue_live_block(ctx, bi)
		}
	case .Struct:
		if ce.str_name != "" {
			ctx.live_types[ce.str_name] = true
		}
	case .Variant:
		if hash := strings.last_index_byte(ce.str_name, '#'); hash > 0 {
			enum_type := fmt.aprintf("enum$%s", ce.str_name[:hash], allocator = ctx.arena)
			ctx.live_types[enum_type] = true
		}
	}
	for child_idx in ce.elems {
		mark_const_live(ctx, child_idx)
	}
	for cf in ce.fields {
		mark_const_live(ctx, cf.const_idx)
	}
}

@(private = "file")
scan_live_code_items :: proc(ctx: ^PruneCtx, items: []^inst.LabeledInstruction) {
	for li in items {
		ins, is_i := li.(^inst.Instruction)
		if !is_i {
			continue
		}
		#partial switch ins.opcode {
		case .Call, .Jump, .JumpIf, .JumpIfNot, .MakeClosure:
			if ins.operand != nil && ins.operand.?.kind == string {
				lbl := ins.operand.?.value.(string)
				if bi, ok := ctx.label_to_block[lbl]; ok {
					enqueue_live_block(ctx, bi)
				}
			}
		case .PushConst:
			if ins.operand != nil && ins.operand.?.kind == i64 {
				mark_const_live(ctx, int(ins.operand.?.value.(i64)))
			}
		case .MakeStruct:
			if ins.operand != nil && ins.operand.?.kind == string {
				tname := ins.operand.?.value.(string)
				if tname != "" {
					ctx.live_types[tname] = true
				}
			}
		case .MakeVariant:
			if ins.operand != nil && ins.operand.?.kind == string {
				vtag := ins.operand.?.value.(string)
				if hash := strings.last_index_byte(vtag, '#'); hash > 0 {
					enum_type := fmt.aprintf("enum$%s", vtag[:hash], allocator = ctx.arena)
					ctx.live_types[enum_type] = true
				}
			}
		case .InvokeMethod:
			if ins.operand != nil && ins.operand.?.kind == string {
				spec := ins.operand.?.value.(string)
				colon := strings.last_index_byte(spec, ':')
				mname := spec[:colon] if colon > 0 else spec
				ctx.called_methods[mname] = true
			}
		case .GetMember:
			if ins.operand != nil && ins.operand.?.kind == string {
				mname := ins.operand.?.value.(string)
				ctx.called_methods[mname] = true
			}
		case .CallValue:
			ctx.called_methods["apply"] = true
		case .SetIndex:
			ctx.called_methods["update"] = true
		}
	}
}

@(private = "file")
append_remapped_code_items :: proc(
	dst: ^[dynamic]^inst.LabeledInstruction,
	items: []^inst.LabeledInstruction,
	old_to_new: []int,
	need_remap: bool,
	arena: mem.Allocator,
) {
	for li in items {
		if need_remap {
			if ins, is_i := li.(^inst.Instruction); is_i && ins.opcode == .PushConst {
				if ins.operand != nil && ins.operand.?.kind == i64 {
					old_idx := int(ins.operand.?.value.(i64))
					if old_idx >= 0 && old_idx < len(old_to_new) && old_to_new[old_idx] >= 0 && old_to_new[old_idx] != old_idx {
						append(dst, inst.instruction(.PushConst, types.data(i64(old_to_new[old_idx]), nil), arena))
						continue
					}
				}
			}
		}
		append(dst, li)
	}
}

@(private = "file")
remap_const_index_map :: proc(m: ^map[string]int, old_to_new: []int, arena: mem.Allocator) {
	remapped := make(map[string]int, allocator = arena)
	for k, v in m^ {
		if v >= 0 && v < len(old_to_new) && old_to_new[v] >= 0 {
			remapped[k] = old_to_new[v]
		}
	}
	m^ = remapped
}

@(private = "file")
is_root_pkg_entry_label :: proc(lbl: string) -> bool {
	if strings.has_prefix(lbl, "__lambda_") || strings.has_prefix(lbl, "$impl$") {
		return false
	}
	if strings.has_prefix(lbl, "test$") {
		return true
	}
	body := lbl
	prefixes := []string{"__init_obj$", "object$", "enum$", "ctor$", "init$", "top$"}
	for p in prefixes {
		if strings.has_prefix(body, p) {
			body = body[len(p):]
			break
		}
	}
	return !strings.has_prefix(body, "pkg$")
}

prune_and_peephole_bundle :: proc(
	c: ^StCompiler,
	defs_code: []^inst.LabeledInstruction,
	main_code: []^inst.LabeledInstruction,
	preserve_library_exports: bool = false,
) -> (
	[dynamic]^inst.LabeledInstruction,
	[dynamic]heap.ConstEntry,
) {
	arena := c.arena
	blocks, impl_labels := decompose_def_blocks(defs_code, arena)

	for bi in 0 ..< len(blocks) {
		blocks[bi].items = peephole_block_items(blocks[bi].items[:], arena)
	}
	opt_main := peephole_block_items(main_code, arena)

	label_to_block := make(map[string]int, allocator = arena)
	for bi in 0 ..< len(blocks) {
		for lbl in blocks[bi].entry_labels {
			label_to_block[lbl] = bi
		}
	}

	ctx := PruneCtx {
		consts         = c.consts[:],
		blocks         = blocks[:],
		label_to_block = label_to_block,
		live_blocks    = make([]bool, len(blocks), arena),
		live_consts    = make([]bool, len(c.consts), arena),
		live_types     = make(map[string]bool, allocator = arena),
		called_methods = make(map[string]bool, allocator = arena),
		block_queue    = make([dynamic]int, 0, arena),
		arena          = arena,
	}

	// Implicit VM protocol hooks on live (instantiated) types:
	// - `toString`: `Print`/`Println`/string interpolation
	// - `equals` / `hashCode`: `==`/`!=`, `Map`, `MutableMap`, `Set`, `MutableSet`, `Iterator.distinct`
	// - `compareTo` / `compare`: `<`/`<=`/`>`/`>=`, `.sorted`, `.min`/`.max`, `Ordering`, `PriorityQueue`
	// - `iterator` / `hasNext` / `next`: `to_iterator_data` / `Iterator.flatMap` / dynamic `for`
	ctx.called_methods["toString"] = true
	ctx.called_methods["equals"] = true
	ctx.called_methods["hashCode"] = true
	ctx.called_methods["$get$hashCode"] = true
	ctx.called_methods["compareTo"] = true
	ctx.called_methods["compare"] = true
	ctx.called_methods["iterator"] = true
	ctx.called_methods["$get$iterator"] = true
	ctx.called_methods["hasNext"] = true
	ctx.called_methods["$get$hasNext"] = true
	ctx.called_methods["next"] = true
	ctx.called_methods["$get$next"] = true

	scan_live_code_items(&ctx, opt_main[:])
	for bi in 0 ..< len(blocks) {
		if blocks[bi].is_root {
			enqueue_live_block(&ctx, bi)
			continue
		}
		if preserve_library_exports {
			for lbl in blocks[bi].entry_labels {
				if is_root_pkg_entry_label(lbl) {
					enqueue_live_block(&ctx, bi)
					break
				}
			}
		}
	}
	if preserve_library_exports {
		for qcls in c.classes {
			if !strings.has_prefix(qcls, "pkg$") {
				ctx.live_types[qcls] = true
			}
		}
		for qobj in c.objects {
			if !strings.has_prefix(qobj, "pkg$") {
				ctx.live_types[fmt.aprintf("object$%s", qobj, allocator = arena)] = true
			}
		}
		for qen in c.enum_decls {
			if !strings.has_prefix(qen, "pkg$") {
				ctx.live_types[fmt.aprintf("enum$%s", qen, allocator = arena)] = true
			}
		}
		for k, cidx in c.pure_objects {
			if !strings.has_prefix(k, "pkg$") {
				mark_const_live(&ctx, cidx)
			}
		}
		for k, cidx in c.comptime_obj_fields {
			if !strings.has_prefix(k, "pkg$") {
				mark_const_live(&ctx, cidx)
			}
		}
		for k, cidx in c.comptime_vars {
			if !strings.has_prefix(k, "pkg$") {
				mark_const_live(&ctx, cidx)
			}
		}
	}

	q_head := 0
	for {
		for q_head < len(ctx.block_queue) {
			bi := ctx.block_queue[q_head]
			q_head += 1
			scan_live_code_items(&ctx, blocks[bi].items[:])
		}
		added_virtual := false
		for bi in 0 ..< len(blocks) {
			if ctx.live_blocks[bi] {
				continue
			}
			for vm_tag in blocks[bi].vmethods {
				if ctx.live_types[vm_tag.owner_type] && ctx.called_methods[vm_tag.method_name] {
					enqueue_live_block(&ctx, bi)
					added_virtual = true
					break
				}
			}
		}
		if !added_virtual && q_head >= len(ctx.block_queue) {
			break
		}
	}

	// Compact constant pool to live entries only
	old_to_new := make([]int, len(c.consts), arena)
	new_const_count := 0
	need_const_remap := false
	for i in 0 ..< len(c.consts) {
		if ctx.live_consts[i] {
			if new_const_count != i {
				need_const_remap = true
			}
			old_to_new[i] = new_const_count
			new_const_count += 1
		} else {
			old_to_new[i] = -1
			need_const_remap = true
		}
	}

	new_consts := make([dynamic]heap.ConstEntry, 0, new_const_count, arena)
	for i in 0 ..< len(c.consts) {
		if !ctx.live_consts[i] {
			continue
		}
		ce := c.consts[i]
		if need_const_remap {
			if len(ce.elems) > 0 {
				nelems := make([]int, len(ce.elems), arena)
				for child_idx, ei in ce.elems {
					nelems[ei] = old_to_new[child_idx]
				}
				ce.elems = nelems
			}
			if len(ce.fields) > 0 {
				nfields := make([]heap.ConstField, len(ce.fields), arena)
				for cf, fi in ce.fields {
					nfields[fi] = heap.ConstField {
						name      = cf.name,
						const_idx = old_to_new[cf.const_idx],
					}
				}
				ce.fields = nfields
			}
		}
		append(&new_consts, ce)
	}

	if need_const_remap {
		remap_const_index_map(&c.comptime_vars, old_to_new, arena)
		remap_const_index_map(&c.comptime_obj_fields, old_to_new, arena)
		remap_const_index_map(&c.pure_objects, old_to_new, arena)
	}

	// Filter `$impl$<owner>$<trait>` markers to instantiated owner types
	kept_impls := make([dynamic]string, 0, arena)
	for impl_lbl in impl_labels {
		rest := impl_lbl[len("$impl$"):]
		for owner in ctx.live_types {
			if len(rest) > len(owner) && strings.has_prefix(rest, owner) && rest[len(owner)] == '$' {
				append(&kept_impls, impl_lbl)
				break
			}
		}
	}

	has_live_defs := len(kept_impls) > 0
	if !has_live_defs {
		for bi in 0 ..< len(blocks) {
			if ctx.live_blocks[bi] {
				has_live_defs = true
				break
			}
		}
	}

	out_code := make([dynamic]^inst.LabeledInstruction, 0, len(defs_code) + len(opt_main) + 4, arena)
	if has_live_defs {
		append(&out_code, inst.instruction(.Jump, types.data("__start_main", arena), arena))
		for bi in 0 ..< len(blocks) {
			if !ctx.live_blocks[bi] {
				continue
			}
			for lbl in blocks[bi].entry_labels {
				append(&out_code, inst.str_to_labeled_inst(lbl, arena))
			}
			append_remapped_code_items(&out_code, blocks[bi].items[:], old_to_new, need_const_remap, arena)
		}
		for impl_lbl in kept_impls {
			append(&out_code, inst.str_to_labeled_inst(impl_lbl, arena))
		}
	}
	append(&out_code, inst.str_to_labeled_inst("__start_main", arena))
	append_remapped_code_items(&out_code, opt_main[:], old_to_new, need_const_remap, arena)

	return out_code, new_consts
}
