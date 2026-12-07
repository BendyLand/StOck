package vm

import "core:mem/virtual"
import "core:testing"

import "../types"
import "../utils"

@(test)
test_pretty_function_labels :: proc(t: ^testing.T) {
	arena := utils.make_arena()
	alloc := virtual.arena_allocator(arena)
	defer {
		virtual.arena_free_all(arena)
		virtual.arena_destroy(arena)
		free(arena)
	}

	testing.expect_value(t, pretty_function_label("top$fib", alloc), "fib")
	testing.expect_value(t, pretty_function_label("top$pkg$3$geometry/area", alloc), "geometry.area")
	testing.expect_value(t, pretty_function_label("object$Walker.ping", alloc), "Walker.ping")
	testing.expect_value(t, pretty_function_label("Vec.$get$length", alloc), "Vec.length")
	testing.expect_value(t, pretty_function_label("ctor$pkg$0$core/Point:2", alloc), "core.Point.<init>")
	testing.expect_value(t, pretty_function_label("__lambda_17", alloc), "<lambda>")
	testing.expect_value(t, pretty_function_label("__start_main", alloc), "<top-level>")
	// Jump targets and alias labels are not function entries
	testing.expect_value(t, pretty_function_label("L42", alloc), "")
	testing.expect_value(t, pretty_function_label("test$0001$adds numbers", alloc), "")
}

@(test)
test_function_name_lookup_by_pc :: proc(t: ^testing.T) {
	index := []FuncSpan{{pc = 0, name = "<top-level>"}, {pc = 10, name = "f"}, {pc = 25, name = "g"}}
	testing.expect_value(t, function_name_at_pc(index, 3), "<top-level>")
	testing.expect_value(t, function_name_at_pc(index, 10), "f")
	testing.expect_value(t, function_name_at_pc(index, 24), "f")
	testing.expect_value(t, function_name_at_pc(index, 400), "g")
	testing.expect_value(t, function_name_at_pc(nil, 5), "<unknown>")
}

@(test)
test_stable_merge_sort_indices :: proc(t: ^testing.T) {
	arena := utils.make_arena()
	alloc := virtual.arena_allocator(arena)
	defer {
		virtual.arena_free_all(arena)
		virtual.arena_destroy(arena)
		free(arena)
	}

	state := VM{}
	// Sort elements by key; equal keys (the three 1s) must keep their original order.
	elems := []types.Data{
		types.data(i64(100), nil), types.data(i64(101), nil), types.data(i64(102), nil),
		types.data(i64(103), nil), types.data(i64(104), nil), types.data(i64(105), nil),
	}
	keys := []types.Data{
		types.data(i64(3), nil), types.data(i64(1), nil), types.data(i64(2), nil),
		types.data(i64(1), nil), types.data(i64(0), nil), types.data(i64(1), nil),
	}
	ctx := SortCtx{vm = &state, allocator = alloc, elems = elems, keys = keys}
	perm := stable_sort_indices(&ctx)
	expected := []int{4, 1, 3, 5, 2, 0}
	testing.expect_value(t, len(perm), len(expected))
	for want, idx in expected {
		testing.expect_value(t, perm[idx], want)
	}

	empty_ctx := SortCtx{vm = &state, allocator = alloc}
	testing.expect_value(t, len(stable_sort_indices(&empty_ctx)), 0)
}

@(test)
test_invoke_spec_and_dense_heap_recycling :: proc(t: ^testing.T) {
	m1, a1, ok1 := parse_invoke_spec("findAll:1")
	testing.expect(t, ok1, "Expected single-digit invoke spec to parse")
	testing.expect_value(t, m1, "findAll")
	testing.expect_value(t, a1, 1)

	m2, a2, ok2 := parse_invoke_spec("manyArgs:12")
	testing.expect(t, ok2, "Expected multi-digit invoke spec to parse")
	testing.expect_value(t, m2, "manyArgs")
	testing.expect_value(t, a2, 12)

	state := VM{}
	init_vm_core(&state)
	defer destroy_vm_state(&state)

	// Option#None singleton returns identical heap ref across repeated calls
	n1 := alloc_none_variant(&state)
	n2 := alloc_none_variant(&state)
	testing.expect_value(t, n1.value.(types.ref), n2.value.(types.ref))

	// Rooted object survives GC while unrooted object's dense slot ID is recycled
	keep_id := alloc_some_variant(&state, types.data(i64(42), nil))
	push(&state, keep_id)
	dead_ref := alloc_some_variant(&state, types.data(i64(99), nil))
	dead_id := i64(dead_ref.value.(types.ref))

	collect_garbage(&state)
	_, dead_alive := heap_lookup(&state, dead_id)
	testing.expect(t, !dead_alive, "Unrooted variant slot should be reclaimed by GC")

	reused_ref := alloc_some_variant(&state, types.data(i64(7), nil))
	testing.expect_value(t, i64(reused_ref.value.(types.ref)), dead_id)
}
