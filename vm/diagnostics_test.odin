package vm

import "core:mem/virtual"
import "core:testing"
import "core:time"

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
	testing.expect_value(t, pretty_function_label("__comptime_entry", alloc), "<comptime>")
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

	// Unboxed Option/Result values allocate zero heap slots
	n1 := alloc_none_variant(&state)
	n2 := alloc_none_variant(&state)
	testing.expect_value(t, n1.kind, types.OptNone)
	testing.expect_value(t, n2.kind, types.OptNone)
	s1 := alloc_some_variant(&state, types.data(i64(42), nil))
	testing.expect_value(t, s1.kind, types.OptSome)
	testing.expect_value(t, state.heap.live_count, 0)

	// Rooted heap object (even wrapped inside an unboxed `Some(...)`) survives GC
	// while an unrooted heap object's dense slot ID is recycled.
	keep_tup := alloc_tuple2(&state, types.data(i64(1), nil), types.data(i64(2), nil))
	push(&state, alloc_some_variant(&state, keep_tup))
	dead_ref := alloc_tuple2(&state, types.data(i64(99), nil), types.data(i64(100), nil))
	dead_id := i64(dead_ref.value.(types.ref))

	collect_garbage(&state)
	_, keep_alive := heap_lookup(&state, i64(keep_tup.value.(types.ref)))
	testing.expect(t, keep_alive, "Heap object inside unboxed Some(ref) must survive GC")
	_, dead_alive := heap_lookup(&state, dead_id)
	testing.expect(t, !dead_alive, "Unrooted variant slot should be reclaimed by GC")

	reused_ref := alloc_tuple2(&state, types.data(i64(7), nil), types.data(i64(8), nil))
	testing.expect_value(t, i64(reused_ref.value.(types.ref)), dead_id)

	// Verify `fast_civil_to_unix_ms` matches `core:time` across all months & leap years
	for yr in ([]i64{1970, 2000, 2024, 2026}) {
		for mo in i64(1) ..= 12 {
			tc, ok_tc := time.components_to_time(yr, mo, 15, 21, 30, 45, 0)
			testing.expect(t, ok_tc)
			want_ms := time.to_unix_seconds(tc) * 1000 + 123 - (-300) * 60_000
			got_ms, fast_ok, handled := fast_civil_to_unix_ms(yr, mo, 15, 21, 30, 45, 123, -300)
			testing.expect(t, handled && fast_ok)
			testing.expect_value(t, got_ms, want_ms)
		}
	}
	_, feb29_bad, h_bad := fast_civil_to_unix_ms(2026, 2, 29, 0, 0, 0, 0, 0)
	testing.expect(t, h_bad && !feb29_bad)
	_, feb29_ok, h_ok := fast_civil_to_unix_ms(2024, 2, 29, 0, 0, 0, 0, 0)
	testing.expect(t, h_ok && feb29_ok)
}
