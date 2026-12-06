package heap

import "../types"

Bytes :: distinct [dynamic]u8
Array :: distinct [dynamic]types.Data
List :: distinct [dynamic]types.Data

ArrayBuffer :: struct {
	elems: [dynamic]types.Data,
}

MapEntry :: struct {
	key:    types.Data,
	value:  types.Data,
	active: bool,
}

Map :: struct {
	is_mutable: bool,
	live_count: int,
	buckets:    map[u64][dynamic]int,
	entries:    [dynamic]MapEntry,
}

SetEntry :: struct {
	elem:   types.Data,
	active: bool,
}

Set :: struct {
	is_mutable: bool,
	live_count: int,
	buckets:    map[u64][dynamic]int,
	elems:      [dynamic]SetEntry,
}

Struct :: struct {
	type_name: string,
	fields:    map[string]types.Data,
}

Variant :: struct {
	tag:    string,
	fields: [dynamic]types.Data,
}

Closure :: struct {
	func_pc:  i64,
	captures: [dynamic]types.Data,
}

Cell :: struct {
	value: types.Data,
}

Object :: union {
	^Array,
	^Map,
	^Struct,
	^Variant,
	^Closure,
	^Cell,
	^List,
	^Bytes,
	^ArrayBuffer,
	^Set,
}

Heap :: struct {
	next_id: i64,
	objects: map[i64]Object,
}

// Wire-stable 1-byte constant entry tags for .star bytecode archives.
ConstEntryKind :: enum u8 {
	Primitive = 0,
	Array     = 1,
	List      = 2,
	Struct    = 3,
	Variant   = 4,
	Closure   = 5,
	Cell      = 6,
	Bytes     = 7,
	Map       = 8,
	Set       = 9,
}

ConstField :: struct {
	name:      string,
	const_idx: int,
}

ConstEntry :: struct {
	kind:     ConstEntryKind,
	prim:     types.Data,
	str_name: string, // Struct.type_name, Variant.tag, or Closure.func_label
	func_pc:  i64,    // Resolved target PC for Closure
	elems:    []int,  // Child const indices (Array, List, Variant, Closure captures, Cell[0])
	fields:   []ConstField,
}
