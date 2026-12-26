package heap

import "core:os"
import "core:strings"
import "core:text/regex"

import "../types"

Bytes :: distinct [dynamic]u8
Array :: distinct [dynamic]types.Data

ListBacking :: struct {
	rc:         int,
	front_used: int,
	back_used:  int,
	buf:        []types.Data,
}

List :: struct {
	backing: ^ListBacking,
	elems:   []types.Data,
}

release_list_backing :: #force_inline proc(lst: ^List) {
	if lst == nil || lst.backing == nil {
		return
	}
	b := lst.backing
	lst.backing = nil
	lst.elems = nil
	b.rc -= 1
	if b.rc <= 0 {
		delete(b.buf)
		free(b)
	}
}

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

FastRegexAtom :: struct {
	mask:      [4]u64,
	min_rep:   u8,
	max_unb:   bool, // true = unbounded (`*` or `+`), false = at most `max_rep`
	max_rep:   u8,
	open_grp:  u8,   // 1-based group opened BEFORE this atom (0 = none)
	close_grp: u8,   // 1-based group closed AFTER this atom (0 = none)
	is_alt2:   bool, // true = 2-branch group `(alt_a | alt_b)` stored in `alt_a` / `alt_b`
	alt_grp:   u8,   // 1-based capture group index of `(A|B)` (0 = non-capturing)
	alt_a_len: u8,
	alt_b_len: u8,
	alt_a:     [4]FastRegexSubAtom,
	alt_b:     [4]FastRegexSubAtom,
}

FastRegexSubAtom :: struct {
	mask:    [4]u64,
	min_rep: u8,
	max_unb: bool,
	max_rep: u8,
}

FastRegex :: struct {
	valid:          bool,
	anchored_start: bool,
	anchored_end:   bool,
	num_groups:     u8, // Number of sub-capture groups (excluding group 0)
	num_atoms:      u8,
	has_first_mask: bool,
	first_mask:     [4]u64,
	atoms:          [16]FastRegexAtom,
}

Regex :: struct {
	pattern:       string,
	flags:         string,
	parsed_flags:  regex.Flags,
	compiled:      regex.Regular_Expression,
	cached_it:     regex.Match_Iterator,
	has_cached_it: bool,
	it_busy:       bool,
	fast:          FastRegex,
}

FileHandle :: struct {
	file:      ^os.File,
	path:      string,
	mode:      string,
	closed:    bool,
	chunk:     []u8,
	chunk_pos: int,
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

NetSocketKind :: enum u8 {
	TcpStream,
	TcpListener,
	UdpSocket,
	TlsStream,
	UnixStream,
	UnixListener,
}

NetSocket :: struct {
	kind:       NetSocketKind,
	closed:     bool,
	sock_fd:    i64,
	local_addr: string,
	local_port: int,
	peer_addr:  string,
	peer_port:  int,
	rx_buf:     [dynamic]u8,
	rx_pos:     int,
	tls_ptr:    rawptr,
	cleanup_fn: proc(ns: ^NetSocket),
}

ConcurrentKind :: enum u8 {
	Future,
	Channel,
	Mutex,
	AtomicInt,
	HttpServer,
}

ConcurrentHandle :: struct {
	kind:       ConcurrentKind,
	ptr:        rawptr,
	retain_fn:  proc(ptr: rawptr),
	release_fn: proc(ptr: rawptr),
	format_fn:  proc(ptr: rawptr, b: ^strings.Builder),
}

FfiKind :: enum u8 {
	DynLib,
	FfiFn,
	CPtr,
}

FfiHandle :: struct {
	kind:       FfiKind,
	addr:       uintptr,
	ptr:        rawptr,
	retain_fn:  proc(ptr: rawptr),
	release_fn: proc(ptr: rawptr),
	format_fn:  proc(h: ^FfiHandle, b: ^strings.Builder),
}

MapEntry :: struct {
	key:            types.Data,
	value:          types.Data,
	next_in_bucket: int,
	active:         bool,
}

Map :: struct {
	is_mutable:  bool,
	has_refs:    bool,
	has_buckets: bool,
	live_count:  int,
	buckets:     map[u64]int, // hash -> head index in `entries` (lazily allocated when > 8 entries)
	entries:     [dynamic]MapEntry,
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

MAX_INLINE_STRUCT_FIELDS :: 14

StructField :: struct {
	name: string,
	val:  types.Data,
}

Struct :: struct {
	type_name: string,
	has_refs:  bool,
	count:     int,
	inline:    [MAX_INLINE_STRUCT_FIELDS]StructField,
	overflow:  map[string]types.Data,
}

struct_get_with_slot :: #force_inline proc(s: ^Struct, key: string) -> (types.Data, int, bool) {
	n := s.count
	for i in 0 ..< n {
		if raw_data(s.inline[i].name) == raw_data(key) && len(s.inline[i].name) == len(key) {
			return s.inline[i].val, i, true
		}
	}
	for i in 0 ..< n {
		if len(s.inline[i].name) == len(key) && s.inline[i].name == key {
			return s.inline[i].val, i, true
		}
	}
	if len(s.overflow) > 0 {
		if v, ok := s.overflow[key]; ok {
			return v, -1, true
		}
	}
	return types.Data{}, -1, false
}

struct_get :: #force_inline proc(s: ^Struct, key: string) -> (types.Data, bool) {
	v, _, ok := struct_get_with_slot(s, key)
	return v, ok
}

struct_set :: #force_inline proc(s: ^Struct, key: string, val: types.Data) {
	n := s.count
	for i in 0 ..< n {
		if (raw_data(s.inline[i].name) == raw_data(key) && len(s.inline[i].name) == len(key)) ||
		   (len(s.inline[i].name) == len(key) && s.inline[i].name == key) {
			s.inline[i].val = val
			return
		}
	}
	if n < MAX_INLINE_STRUCT_FIELDS {
		s.inline[n] = StructField{name = key, val = val}
		s.count = n + 1
		return
	}
	if s.overflow == nil {
		s.overflow = make(map[string]types.Data, 8)
	}
	s.overflow[key] = val
}

struct_total_fields :: #force_inline proc(s: ^Struct) -> int {
	return s.count + len(s.overflow)
}

Variant :: struct {
	tag:         string,
	inline:      [2]types.Data,
	fields:      []types.Data,
	owns_fields: bool,
}

Closure :: struct {
	func_pc:      i64,
	cached_arity: i32,
	captures:     [dynamic]types.Data,
}

Cell :: struct {
	value: types.Data,
}

IteratorKind :: enum u8 {
	Empty,
	SeqIndex,
	MapEntries,
	SetElems,
	OptionVal,
	StringChars,
	StringLines,
	Range,
	From,
	Iterate,
	Continually,
	Unfold,
	FromNext,
	FileLines,
	WalkDir,
	ChannelRecv,
	CustomStruct,
	Map,
	Filter,
	FlatMap,
	Take,
	Drop,
	TakeWhile,
	DropWhile,
	Zip,
	ZipWithIndex,
	Concat,
	TapEach,
	Distinct,
}

Iterator :: struct {
	kind:          IteratorKind,
	has_peek:      bool,
	done:          bool,
	started:       bool,
	inclusive:     bool,
	auto_close:    bool,
	aux_bool:      bool,
	idx:           i64,
	cur:           i64,
	limit:         i64,
	step:          i64,
	src:           types.Data,
	aux:           types.Data,
	fn:            types.Data,
	acc:           types.Data,
	peek_val:      types.Data,
	dir_queue:     [dynamic]string,
	pending_paths: [dynamic]string,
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
	^Iterator,
	^NetSocket,
	^ConcurrentHandle,
	^FfiHandle,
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
