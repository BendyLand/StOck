package utils

import "core:fmt"
import "core:mem/virtual"
import "core:os"

import "../types"

STOCK_VERSION :: #config(STOCK_VERSION, "0.1.11")

to_int :: proc(val: types.DataType) -> i64 {
	result: i64
	#partial switch res in val {
	case i64:
		result = res
	case types.ref:
		result = i64(res)
	case:
		result = 0
	}
	return result
}

to_ref :: proc(val: types.DataType) -> (i64, bool) {
	#partial switch res in val {
	case types.ref:
		return i64(res), true
	case i64:
		return res, true
	case:
		return 0, false
	}
}

to_float :: proc(val: types.DataType) -> f64 {
	result: f64
	#partial switch res in val {
	case f64:
		result = res
	case i64:
		result = f64(res)
	case:
		result = 0
	}
	return result
}

to_bool :: proc(val: types.DataType) -> bool {
	result: bool
	#partial switch res in val {
	case bool:
		result = res
	case:
		result = false
	}
	return result
}

to_char :: proc(val: types.DataType) -> rune {
	result: rune
	#partial switch res in val {
	case rune:
		result = res
	case:
		result = 0
	}
	return result
}

to_string :: proc(val: types.DataType) -> string {
	result: string
	#partial switch res in val {
	case string:
		result = res
	case:
		result = ""
	}
	return result
}

my_assert :: proc(condition: bool, message: string, file: string = #file, line: int = #line) {
	if !condition {
		fmt.eprintfln("Assertion failed on line %d:\nMessage: %s", line, message)
		os.exit(1)
	}
}

// Caller must destroy with `destroy_arena`
make_arena :: proc() -> ^virtual.Arena {
	result := new(virtual.Arena)
	err := virtual.arena_init_growing(result)
	if err != nil {
		fmt.eprintfln("Unable to initialize arena: %v", err)
		os.exit(1)
	}
	return result
}

destroy_arena :: proc(arena: ^virtual.Arena) {
	if arena == nil {
		return
	}
	virtual.arena_free_all(arena)
	virtual.arena_destroy(arena)
	free(arena)
}
