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
