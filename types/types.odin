package types

import "core:mem"
import "core:strings"

ref :: distinct i64

// Unboxed single-slot `Option[T]` & `Result[T, E]` marker types for `Data.kind`.
// When `Data.kind` is one of these distinct types, `Data.value` stores the
// unwrapped inner payload directly (avoiding heap allocation and GC churn).
OptNone      :: distinct u8
OptSome      :: distinct u8
ResOk        :: distinct u8
ResErr       :: distinct u8
ResOkOptNone :: distinct u8
ResOkOptSome :: distinct u8

is_unboxed_option :: #force_inline proc(k: typeid) -> bool {
	return k == OptNone || k == OptSome
}

is_unboxed_result :: #force_inline proc(k: typeid) -> bool {
	return k == ResOk || k == ResErr || k == ResOkOptNone || k == ResOkOptSome
}

is_unboxed_adt :: #force_inline proc(k: typeid) -> bool {
	return is_unboxed_option(k) || is_unboxed_result(k)
}

has_heap_ref :: #force_inline proc(d: Data) -> bool {
	_, ok := d.value.(ref)
	return ok
}

heap_ref_id :: #force_inline proc(d: Data) -> (i64, bool) {
	if r, ok := d.value.(ref); ok {
		return i64(r), true
	}
	return 0, false
}

payload_from_value :: #force_inline proc(val: DataType) -> Data {
	switch _ in val {
	case nil:
		return Data{kind = nil}
	case i64:
		return Data{kind = i64, value = val}
	case f64:
		return Data{kind = f64, value = val}
	case bool:
		return Data{kind = bool, value = val}
	case rune:
		return Data{kind = rune, value = val}
	case string:
		return Data{kind = string, value = val}
	case ref:
		return Data{kind = ref, value = val}
	}
	return Data{}
}

DataType :: union {
	i64,
	f64,
	bool,
	rune,
	string,
	ref,
}

Data :: struct {
	kind:  typeid,
	value: DataType,
}

data :: proc(val: DataType, arena: Maybe(mem.Allocator)) -> Data {
	result: Data
	switch v in val {
	case nil:
		result.kind = nil
	case i64:
		result.kind = i64
	case f64:
		result.kind = f64
	case bool:
		result.kind = bool
	case rune:
		result.kind = rune
	case string:
		result.kind = string
		if alloc, ok := arena.?; ok && alloc.procedure != nil {
			result.value = strings.clone(v, alloc)
		} else {
			result.value = v
		}
		return result
	case ref:
		result.kind = ref
	}
	result.value = val
	return result
}
