package heap

import "core:os"
import "core:text/regex"
import regex_vm "core:text/regex/virtual_machine"

import "../types"

Bytes :: distinct [dynamic]u8
Array :: distinct [dynamic]types.Data
List :: distinct [dynamic]types.Data

ArrayBuffer :: struct {
	elems: [dynamic]types.Data,
}

Deque :: struct {
	buf:   [dynamic]types.Data,
	head:  int,
	count: int,
}

PriorityQueue :: struct {
	elems:          [dynamic]types.Data,
	comparator:     types.Data,
	has_comparator: bool,
	reverse_ord:    bool,
}

StringBuilder :: struct {
	buf: [dynamic]u8,
}

Regex :: struct {
	pattern:       string,
	flags:         string,
	parsed_flags:  regex.Flags,
	compiled:      regex.Regular_Expression,
	cached_it:     regex.Match_Iterator,
	has_cached_it: bool,
	it_busy:       bool,
}

FileHandle :: struct {
	file:    ^os.File,
	path:    string,
	mode:    string,
	closed:  bool,
	buf:     [dynamic]u8,
	buf_pos: int,
}

ChildProcess :: struct {
	proc_handle: os.Process,
	pid:         int,
	stdin_ref:   types.Data,
	stdout_ref:  types.Data,
	stderr_ref:  types.Data,
	exited:      bool,
	exit_code:   int,
}

MapEntry :: struct {
	key:            types.Data,
	value:          types.Data,
	next_in_bucket: int,
	active:         bool,
}

Map :: struct {
	is_mutable: bool,
	has_refs:   bool,
	live_count: int,
	buckets:    map[u64]int, // hash -> head index in `entries`
	entries:    [dynamic]MapEntry,
}

SetEntry :: struct {
	elem:           types.Data,
	next_in_bucket: int,
	active:         bool,
}

Set :: struct {
	is_mutable: bool,
	has_refs:   bool,
	live_count: int,
	buckets:    map[u64]int, // hash -> head index in `elems`
	elems:      [dynamic]SetEntry,
}

Struct :: struct {
	type_name: string,
	has_refs:  bool,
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
	^Deque,
	^PriorityQueue,
	^StringBuilder,
	^Regex,
	^FileHandle,
	^ChildProcess,
}

Heap :: struct {
	slots:      [dynamic]Object, // 1-based dense table (slots[0] == nil)
	free_ids:   [dynamic]i64,
	live_count: int,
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
	Regex     = 10,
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
