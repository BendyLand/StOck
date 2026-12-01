package heap

import "../types"

Map :: distinct map[string]types.Data
Array :: distinct [dynamic]types.Data
List :: distinct [dynamic]types.Data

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
}

Heap :: struct {
	next_id: i64,
	objects: map[i64]Object,
}

ConstEntryKind :: enum {
	Primitive,
	Array,
	List,
	Struct,
	Variant,
	Closure,
	Cell,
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
