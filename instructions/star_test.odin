package instructions

import "core:mem/virtual"
import "core:os"
import "core:path/filepath"
import "core:testing"

import "../heap"
import "../types"
import "../utils"

@(test)
test_star_binary_roundtrip :: proc(t: ^testing.T) {
	arena := utils.make_arena()
	alloc := virtual.arena_allocator(arena)
	tmp_dir, dir_err := os.make_directory_temp("", "stock-star-unit-", alloc)
	testing.expectf(t, dir_err == nil, "Failed creating temp dir: %v", dir_err)
	defer {
		if tmp_dir != "" {
			_ = os.remove_all(tmp_dir)
		}
		free_allocated_dyn_arrs()
		virtual.arena_free_all(arena)
		virtual.arena_destroy(arena)
		free(arena)
	}

	star_path, _ := filepath.join({tmp_dir, "roundtrip.star"}, alloc)

	raw_bytes := [4]u8{0xDE, 0xAD, 0xBE, 0xEF}
	consts := []heap.ConstEntry{
		{kind = .Primitive, prim = types.data(i64(-123456789), nil)},
		{kind = .Primitive, prim = types.data(f64(3.5), nil)},
		{kind = .Bytes, str_name = string(raw_bytes[:])},
		{kind = .Regex, prim = types.Data{kind = string, value = "i"}, str_name = "^abc+$"},
	}

	methods := make(map[string]int)
	defer delete(methods)
	methods["top$main"] = 0

	i0 := new(Instruction, alloc)
	i0^ = Instruction{opcode = .PushConst, operand = types.data(i64(0), nil)}
	i1 := new(Instruction, alloc)
	i1^ = Instruction{opcode = .Halt, operand = nil}
	bc_in := []^Instruction{i0, i1}

	write_star_file(star_path, bc_in, methods, consts, alloc)

	bc_out, methods_out, consts_out := read_star_file(star_path, alloc)
	defer delete(methods_out)

	testing.expect_value(t, len(bc_out^), 2)
	testing.expect_value(t, bc_out[0].opcode, i0.opcode)
	testing.expect_value(t, bc_out[1].opcode, i1.opcode)
	testing.expect_value(t, methods_out["top$main"], 0)
	testing.expect_value(t, len(consts_out), 4)
	testing.expect_value(t, consts_out[0].prim.value.(i64), i64(-123456789))
	testing.expect_value(t, consts_out[1].prim.value.(f64), f64(3.5))
	testing.expect_value(t, consts_out[2].kind, heap.ConstEntryKind.Bytes)
	testing.expect_value(t, len(consts_out[2].str_name), 4)
	testing.expect_value(t, consts_out[3].kind, heap.ConstEntryKind.Regex)
	testing.expect_value(t, consts_out[3].str_name, "^abc+$")
}
