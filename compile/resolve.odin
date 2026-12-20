package compile

import "base:builtin"
import "core:fmt"
import "core:mem"
import "core:slice"
import "core:strings"

import "../ast"
import "../heap"
import "../types"

// ============================================================================
// Scoping, Package Resolution, and Visibility Checks
// ============================================================================

make_func_scope :: proc(
	arena: mem.Allocator,
	pkg_id: string,
	filepath: string,
	file_imports: ^FileImports,
	enclosing_class: string,
	enclosing_object: string,
	enclosing_enum: string,
	has_this: bool,
) -> FuncScope {
	fs := FuncScope {
		pkg_id               = pkg_id,
		filepath             = filepath,
		file_imports         = file_imports,
		enclosing_class      = enclosing_class,
		enclosing_object     = enclosing_object,
		enclosing_enum       = enclosing_enum,
		has_this             = has_this,
		next_slot            = 0,
		scopes               = make([dynamic]map[string]LocalBinding, 0, arena),
		local_defs           = make([dynamic]map[string]ast.StMethodDecl, 0, arena),
		comptime_locals      = make([dynamic]map[string]int, 0, arena),
		comptime_local_types = make(map[string]^ast.StType, allocator = arena),
		comptime_local_qkeys = make(map[string]string, allocator = arena),
		upvalues             = make(map[string]int, allocator = arena),
		boxed_upvalues       = make(map[string]bool, allocator = arena),
		captured_vars        = make(map[string]bool, allocator = arena),
		active_type_params   = make(map[string]bool, allocator = arena),
		type_param_bounds    = make(map[string]^ast.StType, allocator = arena),
		loop_break_labels    = make([dynamic]string, 0, arena),
		loop_continue_labels = make([dynamic]string, 0, arena),
		defer_scopes         = make([dynamic][dynamic]^ast.StExpr, 0, arena),
		loop_defer_depths    = make([dynamic]int, 0, arena),
	}
	push_block_scope(&fs, arena)
	return fs
}

push_block_scope :: proc(fs: ^FuncScope, arena: mem.Allocator) {
	append(&fs.scopes, make(map[string]LocalBinding, allocator = arena))
	append(&fs.local_defs, make(map[string]ast.StMethodDecl, allocator = arena))
	append(&fs.comptime_locals, make(map[string]int, allocator = arena))
	append(&fs.defer_scopes, make([dynamic]^ast.StExpr, 0, arena))
}

pop_block_scope :: proc(fs: ^FuncScope) {
	if len(fs.scopes) > 0 {
		_ = builtin.pop(&fs.scopes)
	}
	if len(fs.local_defs) > 0 {
		_ = builtin.pop(&fs.local_defs)
	}
	if len(fs.comptime_locals) > 0 {
		_ = builtin.pop(&fs.comptime_locals)
	}
	if len(fs.defer_scopes) > 0 {
		_ = builtin.pop(&fs.defer_scopes)
	}
}

register_type_params_and_bounds :: proc(fs: ^FuncScope, tparams: []string, tbounds: []ast.StTypeBound) {
	for tp in tparams {
		fs.active_type_params[tp] = true
	}
	for tb in tbounds {
		fs.active_type_params[tb.Param] = true
		if tb.Bound != nil {
			fs.type_param_bounds[tb.Param] = tb.Bound
		}
	}
}

alloc_slot :: proc(fs: ^FuncScope) -> int {
	s := fs.next_slot
	fs.next_slot += 1
	return s
}

bind_local :: proc(
	fs: ^FuncScope,
	name: string,
	is_var: bool,
	boxed: bool,
	type_qkey: string = "",
	static_type: ^ast.StType = nil,
	decl_line: int = 0,
) -> int {
	slot := alloc_slot(fs)
	fs.scopes[len(fs.scopes) - 1][name] = LocalBinding {
		slot        = slot,
		is_var      = is_var,
		boxed       = boxed,
		type_qkey   = type_qkey,
		static_type = static_type,
		decl_line   = decl_line if decl_line > 0 else current_src_pos.line,
	}
	return slot
}

lookup_local :: proc(fs: ^FuncScope, name: string) -> (LocalBinding, bool) {
	for i := len(fs.scopes) - 1; i >= 0; i -= 1 {
		if b, ok := fs.scopes[i][name]; ok {
			return b, true
		}
	}
	return LocalBinding{}, false
}

lookup_local_def :: proc(fs: ^FuncScope, name: string) -> (ast.StMethodDecl, bool) {
	for i := len(fs.local_defs) - 1; i >= 0; i -= 1 {
		if md, ok := fs.local_defs[i][name]; ok {
			return md, true
		}
	}
	return ast.StMethodDecl{}, false
}

check_pkg_visibility :: proc(c: ^StCompiler, fs: ^FuncScope, target_pkg_id: string, qkey: string, raw_name: string) {
	if fs.pkg_id != target_pkg_id && c.private_syms[qkey] {
		pkg_disp := c.pkg_display[target_pkg_id]
		compile_error(fs.filepath, "Compile error: '%s' is private to package '%s'", raw_name, pkg_disp)
	}
}

is_hidden_import_sym :: proc(fs: ^FuncScope, qkey: string) -> bool {
	return fs.file_imports != nil && fs.file_imports.hidden_syms[qkey]
}

resolve_import_alias :: proc(c: ^StCompiler, fs: ^FuncScope, ident_name: string) -> (string, bool) {
	if is_shadowed(c, fs, ident_name) {
		return "", false
	}
	if fs.file_imports != nil {
		if pkg_id, ok := fs.file_imports.aliases[ident_name]; ok {
			return pkg_id, true
		}
	}
	return "", false
}


// Unified cross-package symbol resolver: searches current package -> selective imports -> wildcard `using` packages.
resolve_visible_pkg_key :: proc(
	c: ^StCompiler,
	fs: ^FuncScope,
	name: string,
	table: map[string]$V,
) -> (qkey: string, val: V, ok: bool) {
	q := pkg_qual(fs.pkg_id, name, c.arena)
	if v, found := table[q]; found {
		return q, v, true
	}
	if fs.file_imports != nil {
		if sel, has_sel := fs.file_imports.selective_syms[name]; has_sel {
			sq := pkg_qual(sel.pkg_id, sel.orig_name, c.arena)
			if v, found := table[sq]; found {
				check_pkg_visibility(c, fs, sel.pkg_id, sq, sel.orig_name)
				return sq, v, true
			}
		}
		for upkg in fs.file_imports.using_pkgs {
			uq := pkg_qual(upkg, name, c.arena)
			if v, found := table[uq]; found && !c.private_syms[uq] && !is_hidden_import_sym(fs, uq) {
				return uq, v, true
			}
		}
	}
	return "", V{}, false
}

resolve_pkg_class :: proc(c: ^StCompiler, fs: ^FuncScope, name: string) -> (string, bool) {
	q, _, ok := resolve_visible_pkg_key(c, fs, name, c.classes)
	return q, ok
}

resolve_pkg_trait :: proc(c: ^StCompiler, pkg_id: string, file_imports: ^FileImports, name: string) -> (string, bool) {
	if dot := strings.index_byte(name, '.'); dot > 0 {
		alias_part := name[:dot]
		member_part := name[dot + 1:]
		if file_imports != nil {
			if tpkg, ok := file_imports.aliases[alias_part]; ok {
				tq := pkg_qual(tpkg, member_part, c.arena)
				if _, is_tr := c.traits[tq]; is_tr {
					return tq, true
				}
			}
		}
	}
	q := pkg_qual(pkg_id, name, c.arena)
	if _, ok := c.traits[q]; ok {
		return q, true
	}
	if file_imports != nil {
		if sel, has_sel := file_imports.selective_syms[name]; has_sel {
			sq := pkg_qual(sel.pkg_id, sel.orig_name, c.arena)
			if _, ok := c.traits[sq]; ok && !c.private_syms[sq] {
				return sq, true
			}
		}
		for upkg in file_imports.using_pkgs {
			uq := pkg_qual(upkg, name, c.arena)
			if _, ok := c.traits[uq]; ok && !c.private_syms[uq] && !file_imports.hidden_syms[uq] {
				return uq, true
			}
		}
	}
	return "", false
}

resolve_pkg_object :: proc(c: ^StCompiler, fs: ^FuncScope, name: string) -> (string, bool) {
	q, _, ok := resolve_visible_pkg_key(c, fs, name, c.objects)
	return q, ok
}

resolve_pkg_enum :: proc(c: ^StCompiler, fs: ^FuncScope, name: string) -> (string, map[string]ast.StEnumCase, bool) {
	return resolve_visible_pkg_key(c, fs, name, c.enums)
}

resolve_pkg_func :: proc(c: ^StCompiler, fs: ^FuncScope, name: string) -> (string, ast.StMethodDecl, bool) {
	return resolve_visible_pkg_key(c, fs, name, c.top_funcs)
}

resolve_pkg_var :: proc(c: ^StCompiler, fs: ^FuncScope, name: string) -> (string, ast.StFieldDecl, bool) {
	return resolve_visible_pkg_key(c, fs, name, c.top_vars)
}

// Resolves unqualified enum cases brought into scope via `import Enum.*` or `import Enum.{CaseA as A}`
resolve_imported_enum_case :: proc(c: ^StCompiler, fs: ^FuncScope, name: string) -> (string, ast.StEnumCase, bool) {
	// Also works inside an enum's own methods!
	if fs.enclosing_enum != "" {
		if emap, ok := c.enums[fs.enclosing_enum]; ok {
			if ec, has_c := emap[name]; has_c {
				return fs.enclosing_enum, ec, true
			}
		}
	}
	if fs.file_imports != nil {
		if sm, has_sm := fs.file_imports.selective_members[name]; has_sm {
			if emap, ok := c.enums[sm.owner_qkey]; ok {
				if ec, has_c := emap[sm.orig_name]; has_c {
					return sm.owner_qkey, ec, true
				}
			}
		}
		for uowner in fs.file_imports.using_owners {
			if emap, ok := c.enums[uowner]; ok {
				if ec, has_c := emap[name]; has_c {
					return uowner, ec, true
				}
			}
		}
	}
	return "", ast.StEnumCase{}, false
}

// Resolves unqualified object methods/fields brought into scope via `import Obj.*` or `import Obj.{m as m2}`
resolve_imported_obj_member :: proc(c: ^StCompiler, fs: ^FuncScope, name: string) -> (string, string, bool) {
	if fs.file_imports == nil do return "", "", false
	if sm, has_sm := fs.file_imports.selective_members[name]; has_sm {
		if obj, ok := c.objects[sm.owner_qkey]; ok {
			for f in obj.Fields {
				if f.Name == sm.orig_name && !f.IsPrivate {
					return sm.owner_qkey, sm.orig_name, true
				}
			}
			for m in obj.Methods {
				if m.Name == sm.orig_name && !m.IsPrivate {
					return sm.owner_qkey, sm.orig_name, true
				}
			}
		}
	}
	for uowner in fs.file_imports.using_owners {
		if obj, ok := c.objects[uowner]; ok {
			for f in obj.Fields {
				if f.Name == name && !f.IsPrivate {
					return uowner, name, true
				}
			}
			for m in obj.Methods {
				if m.Name == name && !m.IsPrivate {
					return uowner, name, true
				}
			}
		}
	}
	return "", "", false
}

is_known_stdlib_member :: proc(io_tag: string, name: string) -> bool {
	switch io_tag {
	case "IO#StdIn":
		switch name {
		case "fromString", "readLine", "readLineOpt", "readAll", "readLines", "readN",
		     "readByte", "peek", "peekByte", "readChar", "readCharOpt", "peekCharOpt",
		     "skipWhitespace", "readWord", "readWordOpt", "readToken", "readTokenOpt",
		     "readInt", "readIntOpt", "readLong", "readLongOpt",
		     "readDouble", "readDoubleOpt", "readBoolean", "readBooleanOpt",
		     "nextInt", "nextIntOpt", "nextDouble", "nextDoubleOpt",
		     "hasNext", "hasNextLine", "hasNextWord", "hasNextToken", "eof", "isEOF":
			return true
		}
	case "IO#StdOut", "IO#StdErr":
		switch name {
		case "buffer", "print", "println", "newline", "printf", "format",
		     "write", "writeChar", "writeByte", "writeBytes",
		     "printLines", "printRepeat", "printJoined",
		     "printStyled", "printlnStyled", "styled",
		     "flush", "clear", "clearLine", "clearScreen", "setBuffered",
		     "output", "size", "length", "bytesWritten", "isBuffered":
			return true
		}
	case "IO#Console":
		switch name {
		case "in", "out", "err", "print", "println", "printf", "flush",
		     "readLine", "readLineOpt", "readInt", "readLong", "readDouble", "readBoolean", "readWord", "readAll", "readLines":
			return true
		}
	case "Math#Module":
		switch name {
		case "PI", "Pi", "E", "TAU", "Tau", "SQRT2", "Sqrt2", "LN2", "Ln2", "LN10", "Ln10",
		     "NaN", "PositiveInfinity", "Inf", "NegativeInfinity", "NegInf",
		     "MaxInt", "MinInt", "MaxLong", "MinLong", "MaxDouble", "MinPositiveDouble", "Epsilon",
		     "abs", "min", "max", "clamp", "signum", "sign",
		     "sqrt", "cbrt", "pow", "powInt", "hypot", "exp", "exp2", "expm1",
		     "log", "log10", "log2", "log1p",
		     "sin", "cos", "tan", "asin", "acos", "atan", "atan2",
		     "sinh", "cosh", "tanh", "asinh", "acosh", "atanh",
		     "toRadians", "toDegrees",
		     "floor", "ceil", "trunc", "rint", "round", "IEEEremainder", "copySign", "fma", "lerp", "scalb",
		     "isNaN", "isInfinite", "isFinite",
		     "floorDiv", "floorMod", "gcd", "lcm",
		     "bitCount", "leadingZeros", "trailingZeros", "highestOneBit", "lowestOneBit", "nextPowerOfTwo",
		     "random", "randomInt", "randomBetween", "setSeed":
			return true
		}
	case "Bytes#Module":
		switch name {
		case "empty", "alloc", "of", "fromString", "fromUtf8", "fromSeq", "fromList", "fromArray", "fromHex", "fromBase64":
			return true
		}
	case "Map#Module", "MutableMap#Module", "Set#Module", "MutableSet#Module", "ArrayBuffer#Module", "Deque#Module":
		switch name {
		case "empty", "of", "apply", "fromList", "fromSeq", "fill":
			return true
		}
	case "PriorityQueue#Module":
		switch name {
		case "empty", "of", "apply", "min", "max", "by", "withComparator", "fromList", "fromSeq":
			return true
		}
	case "Iterator#Module":
		switch name {
		case "empty", "of", "apply", "range", "rangeInclusive", "from", "iterate", "continually",
		     "fill", "unfold", "fromNext", "fromSeq", "fromList":
			return true
		}
	case "Ordering#Module":
		switch name {
		case "apply", "of", "by", "reverse", "natural", "fromLessThan", "compare":
			return true
		}
	case "StringBuilder#Module":
		switch name {
		case "empty", "of", "apply", "new", "withCapacity":
			return true
		}
	case "Regex#Module":
		switch name {
		case "compile", "of", "apply", "mustCompile", "escape":
			return true
		}
	case "Path#Module":
		switch name {
		case "separator", "separatorStr", "listSeparator", "join", "clean", "normalize",
		     "dir", "parent", "base", "fileName", "stem", "ext", "extension",
		     "withExt", "split", "isAbsolute", "isAbs", "rel", "relative", "match":
			return true
		}
	case "Fs#Module":
		switch name {
		case "readString", "readText", "readBytes", "readLines", "lines",
		     "writeString", "writeText", "writeBytes",
		     "appendString", "appendText", "appendBytes", "open", "withFile",
		     "exists", "isFile", "isDir", "isDirectory", "isSymlink",
		     "stat", "lstat", "listDir", "readDir", "walkDir", "walkDirIter", "glob",
		     "mkdir", "mkdirAll", "remove", "removeAll", "rename", "move", "copy", "copyFile",
		     "canonicalize", "absPath", "symlink", "readLink",
		     "createTempFile", "openTempFile", "createTempDir", "tempDir":
			return true
		}
	case "File#Module":
		switch name {
		case "open", "openRead", "withFile", "apply", "of", "toString":
			return true
		}
	case "SeekFrom#Module":
		switch name {
		case "Start", "Current", "End":
			return true
		}
	case "Sys#Module":
		switch name {
		case "args", "exit", "env", "envOrElse", "envMap", "setEnv", "unsetEnv",
		     "cwd", "chdir", "homeDir", "tempDir", "exePath",
		     "os", "arch", "cpuCount", "pid", "ppid",
		     "isInterrupted", "onSignal", "trapSignal", "trapSignals", "ignoreSignal",
		     "resetSignal", "resetAllSignals", "clearSignals", "pollSignal", "waitSignal",
		     "hasSignal", "sendSignal":
			return true
		}
	case "Process#Module":
		switch name {
		case "run", "spawn", "shell":
			return true
		}
	case "Time#Module":
		switch name {
		case "monoNanos", "monoMillis", "measure", "measureDuration",
		     "unixSeconds", "unixMillis", "unixNanos",
		     "nowUtc", "nowLocal", "fromUnixMillis", "fromUnixSeconds", "parseIso8601",
		     "sleepMs", "sleep", "sleepNanos":
			return true
		}
	case "DateTime#Module":
		switch name {
		case "of", "apply", "fromUnixMillis", "fromUnixSeconds", "parseIso8601", "parseFormat", "between":
			return true
		}
	case "Duration#Module":
		switch name {
		case "zero", "Zero", "ZERO", "ofNanos", "nanos", "ofMicros", "micros", "ofMillis", "millis",
		     "apply", "of", "ofSeconds", "seconds", "ofMinutes", "minutes", "ofHours", "hours",
		     "ofDays", "days", "between", "parse":
			return true
		}
	case "ULong#Module":
		switch name {
		case "MaxValue", "MAX_VALUE", "MinValue", "MIN_VALUE", "ordering",
		     "of", "apply", "fromBits", "toString", "toHex", "toHexString", "toDouble",
		     "parse", "parseOpt", "compare", "lt", "le", "gt", "ge",
		     "divide", "div", "remainder", "rem", "mod":
			return true
		}
	case "Crypto#Module":
		switch name {
		case "randomBytes", "randomHex", "randomInt", "randomUuid", "uuid4",
		     "crc32", "crc32Hex", "adler32",
		     "sha256", "sha256Bytes", "sha384", "sha384Bytes", "sha512", "sha512Bytes",
		     "sha3_256", "sha3_256Bytes", "blake2b", "blake2bBytes",
		     "blake3", "blake3Bytes", "blake3Keyed", "blake3KeyedBytes",
		     "hmacSha256", "hmacSha256Bytes", "hmacSha512", "hmacSha512Bytes", "hmac", "hmacBytes",
		     "constantTimeEquals", "secureEquals":
			return true
		}
	case "Base64#Module":
		switch name {
		case "encode", "encodeUrl", "decode", "decodeString", "decodeUrl", "decodeUrlString":
			return true
		}
	case "Url#Module":
		switch name {
		case "encode", "encodeComponent", "encodeForm", "decode", "decodeComponent", "decodeForm",
		     "encodeQuery", "decodeQuery", "parse":
			return true
		}
	case "Json#Module":
		switch name {
		case "Null", "null", "emptyObj", "emptyArr",
		     "Bool", "bool", "Num", "num", "Str", "str", "Arr", "Obj", "arr", "obj",
		     "from", "toJson", "parse", "stringify", "encode", "pretty", "decode":
			return true
		}
	case "Csv#Module":
		switch name {
		case "parse", "parseWithHeaders", "format", "stringify", "formatWithHeaders":
			return true
		}
	case "Toml#Module":
		switch name {
		case "parse", "parseMap", "stringify", "encode":
			return true
		}
	case "Args#Module", "Cli#Module":
		switch name {
		case "parseSys", "parse", "spec", "app", "command":
			return true
		}
	case "CliSpec#Module":
		switch name {
		case "spec", "command", "apply", "of", "toString":
			return true
		}
	case "Net#Module":
		switch name {
		case "resolve", "resolveIp4", "resolveIp6",
		     "connect", "dialTcp", "connectTls", "dialTls",
		     "listen", "listenTcp", "bindUdp":
			return true
		}
	case "Http#Module":
		switch name {
		case "get", "delete", "head", "post", "put", "patch", "postJson", "putJson", "request":
			return true
		}
	case "Task#Module", "Future#Module":
		switch name {
		case "spawn", "apply", "resolved", "successful", "all", "firstCompleted", "race",
		     "parMap", "parForeach", "sleep", "yieldNow":
			return true
		}
	case "Channel#Module":
		switch name {
		case "apply", "new", "unbounded", "bounded", "rendezvous", "select":
			return true
		}
	case "Mutex#Module":
		switch name {
		case "apply", "new", "withLock":
			return true
		}
	case "AtomicInt#Module":
		switch name {
		case "apply", "new":
			return true
		}
	case "Poll#Module":
		switch name {
		case "readable", "writable":
			return true
		}
	case "Signal#Module":
		switch name {
		case "on", "handle", "trap", "ignore", "reset", "resetAll", "clear", "clearPending",
		     "poll", "wait", "hasPending", "isInterrupted", "count", "send", "kill", "raise":
			return true
		}
	case "Ffi#Module":
		switch name {
		case "open", "libc", "libm", "nullPtr", "null", "sizeofPtr", "ext", "fromAddress",
		     "alloc", "free", "cString", "withBuffer", "withCString", "memcpy":
			return true
		}
	case "CPtr#Module":
		switch name {
		case "null", "nullPtr", "zero", "fromAddress", "apply", "of", "toString":
			return true
		}
	case "List#Module", "Array#Module":
		switch name {
		case "empty", "of", "apply", "fill", "range", "fromSeq", "fromList":
			return true
		}
	case "Assert#Module":
		switch name {
		case "assertTrue", "isTrue", "assertFalse", "isFalse",
		     "assertEq", "eq", "assertNe", "ne",
		     "assertApprox", "approx",
		     "assertSome", "isSome", "assertNone", "isNone",
		     "assertOk", "isOk", "assertErr", "isErr",
		     "fail":
			return true
		}
	case "IoError#Module", "NetError#Module":
		return true
	}
	return false
}

resolve_stdlib_module_handle :: proc(fs: ^FuncScope, name: string) -> (string, bool) {
	target := name
	if fs.file_imports != nil {
		if sel, has_sel := fs.file_imports.selective_syms[name]; has_sel && sel.pkg_id == "$builtin$" {
			target = sel.orig_name
		}
	}
	switch target {
	case "StdIn":         return "IO#StdIn", true
	case "StdOut":        return "IO#StdOut", true
	case "StdErr":        return "IO#StdErr", true
	case "Console":       return "IO#Console", true
	case "Math":          return "Math#Module", true
	case "Bytes":         return "Bytes#Module", true
	case "List":          return "List#Module", true
	case "Array":         return "Array#Module", true
	case "Map":           return "Map#Module", true
	case "MutableMap":    return "MutableMap#Module", true
	case "Set":           return "Set#Module", true
	case "MutableSet":    return "MutableSet#Module", true
	case "ArrayBuffer":   return "ArrayBuffer#Module", true
	case "Deque":         return "Deque#Module", true
	case "PriorityQueue": return "PriorityQueue#Module", true
	case "Iterator":      return "Iterator#Module", true
	case "View":          return "Iterator#Module", true
	case "Ordering":      return "Ordering#Module", true
	case "StringBuilder": return "StringBuilder#Module", true
	case "Regex":         return "Regex#Module", true
	case "Path":          return "Path#Module", true
	case "Fs":            return "Fs#Module", true
	case "File":          return "File#Module", true
	case "SeekFrom":      return "SeekFrom#Module", true
	case "Sys":           return "Sys#Module", true
	case "Process":       return "Process#Module", true
	case "Time":          return "Time#Module", true
	case "DateTime":      return "DateTime#Module", true
	case "Duration":      return "Duration#Module", true
	case "ULong":         return "ULong#Module", true
	case "Crypto":        return "Crypto#Module", true
	case "Base64":        return "Base64#Module", true
	case "Url":           return "Url#Module", true
	case "Json":          return "Json#Module", true
	case "Csv":           return "Csv#Module", true
	case "Toml":          return "Toml#Module", true
	case "Args":          return "Args#Module", true
	case "Cli":           return "Cli#Module", true
	case "CliSpec":       return "CliSpec#Module", true
	case "Net":           return "Net#Module", true
	case "Http":          return "Http#Module", true
	case "Task":          return "Task#Module", true
	case "Future":        return "Future#Module", true
	case "Channel":       return "Channel#Module", true
	case "Mutex":         return "Mutex#Module", true
	case "AtomicInt":     return "AtomicInt#Module", true
	case "Poll":          return "Poll#Module", true
	case "Signal":        return "Signal#Module", true
	case "Ffi":           return "Ffi#Module", true
	case "CPtr":          return "CPtr#Module", true
	case "Assert":        return "Assert#Module", true
	case "IoError":       return "IoError#Module", true
	case "NetError":      return "NetError#Module", true
	}
	return "", false
}

is_virtual_builtin_owner :: proc(owner_qkey: string) -> bool {
	return strings.has_prefix(owner_qkey, "IO#") || strings.has_suffix(owner_qkey, "#Module")
}

resolve_imported_stdlib_member :: proc(fs: ^FuncScope, name: string) -> (string, string, bool) {
	if fs.file_imports == nil do return "", "", false
	if sm, has_sm := fs.file_imports.selective_members[name]; has_sm {
		if is_virtual_builtin_owner(sm.owner_qkey) && is_known_stdlib_member(sm.owner_qkey, sm.orig_name) {
			return sm.owner_qkey, sm.orig_name, true
		}
	}
	for uowner in fs.file_imports.using_owners {
		if is_virtual_builtin_owner(uowner) && is_known_stdlib_member(uowner, name) {
			return uowner, name, true
		}
	}
	return "", "", false
}

instantiate_type_alias :: proc(c: ^StCompiler, alias_qkey: string, target: ^ast.StType, targs: []^ast.StType) -> ^ast.StType {
	if ad, has_ad := c.type_alias_decls[alias_qkey]; has_ad && len(ad.TypeParams) > 0 && len(targs) == len(ad.TypeParams) {
		bindings := make(map[string]^ast.StType, allocator = c.arena)
		for tp, idx in ad.TypeParams {
			bindings[tp] = targs[idx]
		}
		return substitute_type_params(target, bindings, c.arena)
	}
	return target
}

resolve_type_alias :: proc(c: ^StCompiler, pkg_id: string, file_imports: ^FileImports, t: ^ast.StType) -> ^ast.StType {
	cur := t
	for _ in 0 ..< 8 {
		if cur == nil do return nil
		nt, is_nt := cur^.(ast.StNamedType)
		if !is_nt do return cur
		q := pkg_qual(pkg_id, nt.Name, c.arena)
		if target, ok := c.type_aliases[q]; ok {
			cur = instantiate_type_alias(c, q, target, nt.TypeArgs)
			continue
		}
		if file_imports != nil {
			if sel, has_sel := file_imports.selective_syms[nt.Name]; has_sel {
				if sel.pkg_id == "$builtin$" && sel.orig_name != nt.Name {
					rewritten := new(ast.StType, c.arena)
					rewritten^ = ast.StNamedType{Name = sel.orig_name, TypeArgs = nt.TypeArgs}
					return rewritten
				}
				sq := pkg_qual(sel.pkg_id, sel.orig_name, c.arena)
				if target, ok := c.type_aliases[sq]; ok {
					cur = instantiate_type_alias(c, sq, target, nt.TypeArgs)
					continue
				}
			}
			for upkg in file_imports.using_pkgs {
				uq := pkg_qual(upkg, nt.Name, c.arena)
				if target, ok := c.type_aliases[uq]; ok {
					cur = instantiate_type_alias(c, uq, target, nt.TypeArgs)
					continue
				}
			}
		}
		break
	}
	return cur
}

infer_static_type_qkey :: proc(c: ^StCompiler, fs: ^FuncScope, explicit_t: ^ast.StType, init_expr: ^ast.StExpr) -> string {
	if explicit_t != nil {
		resolved := resolve_type_alias(c, fs.pkg_id, fs.file_imports, explicit_t)
		if resolved != nil {
			if nt, is_nt := resolved^.(ast.StNamedType); is_nt {
				if _, ok := c.classes[nt.Name]; ok do return nt.Name
				if _, ok := c.enums[nt.Name]; ok do return nt.Name
				if _, ok := c.traits[nt.Name]; ok do return nt.Name
				if _, ok := c.objects[nt.Name]; ok do return nt.Name
				if fs.type_param_bounds != nil {
					if bt, has_bt := fs.type_param_bounds[nt.Name]; has_bt && bt != explicit_t {
						return infer_static_type_qkey(c, fs, bt, nil)
					}
				}
				if dot := strings.index_byte(nt.Name, '.'); dot > 0 {
					pkg_alias := nt.Name[:dot]
					t_member := nt.Name[dot + 1:]
					if tpkg, is_p := resolve_import_alias(c, fs, pkg_alias); is_p {
						return pkg_qual(tpkg, t_member, c.arena)
					}
				}
				if qcls, ok := resolve_pkg_class(c, fs, nt.Name); ok do return qcls
				if qen, _, ok := resolve_pkg_enum(c, fs, nt.Name); ok do return qen
				if qtr, ok := resolve_pkg_trait(c, fs.pkg_id, fs.file_imports, nt.Name); ok do return qtr
				if qobj, ok := resolve_pkg_object(c, fs, nt.Name); ok do return qobj
			}
		}
	}
	if init_expr != nil {
		#partial switch e in init_expr^ {
		case ast.StIdent:
			if e.Name == "this" && fs.enclosing_class != "" {
				return fs.enclosing_class
			}
			if lb, ok := lookup_local(fs, e.Name); ok {
				if lb.type_qkey != "" do return lb.type_qkey
				if lb.static_type != nil do return infer_static_type_qkey(c, fs, lb.static_type, nil)
				return ""
			}
			if _, is_ct := lookup_comptime_local(fs, e.Name); is_ct {
				if cq, has_cq := fs.comptime_local_qkeys[e.Name]; has_cq && cq != "" do return cq
				if ct, has_ct := fs.comptime_local_types[e.Name]; has_ct && ct != nil do return infer_static_type_qkey(c, fs, ct, nil)
				return ""
			}
			if !is_shadowed(c, fs, e.Name) {
				if qobj, ok_o := resolve_pkg_object(c, fs, e.Name); ok_o {
					return qobj
				}
				if _, vd, ok_v := resolve_pkg_var(c, fs, e.Name); ok_v && vd.Type != nil {
					return infer_static_type_qkey(c, fs, vd.Type, nil)
				}
			}
		case ast.StMember:
			if id, is_id := e.Object^.(ast.StIdent); is_id {
				if tpkg, is_p := resolve_import_alias(c, fs, id.Name); is_p {
					q := pkg_qual(tpkg, e.Member, c.arena)
					if _, ok := c.objects[q]; ok do return q
					if fd, ok := c.top_vars[q]; ok && fd.Type != nil {
						site := c.decl_sites[q]
						sfs := make_func_scope(c.arena, site.pkg_id, site.filepath, site.file_imports, "", "", "", false)
						return infer_static_type_qkey(c, &sfs, fd.Type, nil)
					}
				}
			}
			owner_q := infer_static_type_qkey(c, fs, nil, e.Object)
			if owner_q != "" {
				if cls, ok := c.classes[owner_q]; ok {
					site := c.decl_sites[owner_q]
					for p in cls.Params {
						if p.Name == e.Member && p.Type != nil {
							sfs := make_func_scope(c.arena, site.pkg_id, site.filepath, site.file_imports, owner_q, "", "", true)
							return infer_static_type_qkey(c, &sfs, p.Type, nil)
						}
					}
					for f in cls.Fields {
						if f.Name == e.Member && f.Type != nil {
							sfs := make_func_scope(c.arena, site.pkg_id, site.filepath, site.file_imports, owner_q, "", "", true)
							return infer_static_type_qkey(c, &sfs, f.Type, nil)
						}
					}
				}
				if obj, ok := c.objects[owner_q]; ok {
					site := c.decl_sites[owner_q]
					for f in obj.Fields {
						if f.Name == e.Member && f.Type != nil {
							sfs := make_func_scope(c.arena, site.pkg_id, site.filepath, site.file_imports, "", owner_q, "", true)
							return infer_static_type_qkey(c, &sfs, f.Type, nil)
						}
					}
				}
			}
		case ast.StCall:
			if id, is_id := e.Callee^.(ast.StIdent); is_id {
				if qcls, ok := resolve_pkg_class(c, fs, id.Name); ok {
					return qcls
				}
				if qfn, md, ok := resolve_pkg_func(c, fs, id.Name); ok && md.ReturnType != nil && len(md.TypeParams) == 0 {
					site := c.decl_sites[qfn]
					sfs := make_func_scope(c.arena, site.pkg_id, site.filepath, site.file_imports, "", "", "", false)
					return infer_static_type_qkey(c, &sfs, md.ReturnType, nil)
				}
			} else if mem_c, is_mem := e.Callee^.(ast.StMember); is_mem {
				if id, is_id := mem_c.Object^.(ast.StIdent); is_id {
					if tpkg, is_p := resolve_import_alias(c, fs, id.Name); is_p {
						q := pkg_qual(tpkg, mem_c.Member, c.arena)
						if _, ok := c.classes[q]; ok do return q
						if md, ok := c.top_funcs[q]; ok && md.ReturnType != nil && len(md.TypeParams) == 0 {
							site := c.decl_sites[q]
							sfs := make_func_scope(c.arena, site.pkg_id, site.filepath, site.file_imports, "", "", "", false)
							return infer_static_type_qkey(c, &sfs, md.ReturnType, nil)
						}
					}
					if qen, _, ok := resolve_pkg_enum(c, fs, id.Name); ok do return qen
				}
				if mem_c.Member == "copy" {
					return infer_static_type_qkey(c, fs, nil, mem_c.Object)
				}
				rec_q := infer_static_type_qkey(c, fs, nil, mem_c.Object)
				if rec_q != "" {
					if md, msite, ok := find_method_on_qtype(c, rec_q, mem_c.Member); ok && md.ReturnType != nil && len(md.TypeParams) == 0 {
						sfs := make_func_scope(c.arena, msite.pkg_id, msite.filepath, msite.file_imports, "", "", "", false)
						return infer_static_type_qkey(c, &sfs, md.ReturnType, nil)
					}
				}
			}
		}
	}
	return ""
}

resolve_is_type_descriptor :: proc(c: ^StCompiler, fs: ^FuncScope, t: ^ast.StType) -> string {
	resolved := resolve_type_alias(c, fs.pkg_id, fs.file_imports, t)
	if resolved == nil do return "Any"
	#partial switch x in resolved^ {
	case ast.StTupleType:
		return "Tuple"
	case ast.StNamedType:
		switch x.Name {
		case "Int", "Long", "Byte", "UInt", "ULong", "Double", "Boolean", "Char", "String", "Unit", "Null", "Any", "List", "Array",
		     "Option", "Some", "None", "Result", "Ok", "Err", "IoError", "NetError",
		     "Bytes", "ArrayBuffer", "Deque", "PriorityQueue", "Map", "MutableMap", "Set", "MutableSet",
		     "Iterator", "Range", "StringBuilder", "Regex", "RegexMatch", "DateTime", "Duration", "File",
		     "ParsedUrl", "Json", "CliSpec", "ParsedArgs", "TcpStream", "TcpListener", "UdpSocket", "HttpResponse",
		     "Future", "Task", "Channel", "Mutex", "AtomicInt",
		     "Ffi", "DynLib", "FfiFn", "CPtr",
		     "StdIn", "StdOut", "StdErr", "Console", "IO", "Math":
			return x.Name
		case "View":
			return "Iterator"
		}
		if dot := strings.index_byte(x.Name, '.'); dot > 0 {
			pkg_alias := x.Name[:dot]
			member := x.Name[dot + 1:]
			if tpkg, is_p := resolve_import_alias(c, fs, pkg_alias); is_p {
				return pkg_qual(tpkg, member, c.arena)
			}
		}
		if qcls, ok := resolve_pkg_class(c, fs, x.Name); ok do return qcls
		if qtr, ok := resolve_pkg_trait(c, fs.pkg_id, fs.file_imports, x.Name); ok do return qtr
		if qen, _, ok := resolve_pkg_enum(c, fs, x.Name); ok do return qen
		if qobj, ok := resolve_pkg_object(c, fs, x.Name); ok {
			return fmt.aprintf("object$%s", qobj, allocator = c.arena)
		}
		return x.Name
	}
	return "Any"
}

emit_load_this :: proc(c: ^StCompiler, fs: ^FuncScope) {
	if b, ok := lookup_local(fs, "this"); ok {
		st_emit(c, .LoadLocal, types.data(i64(b.slot), nil))
		return
	}
	if uv, ok := fs.upvalues["this"]; ok {
		st_emit(c, .LoadUpvalue, types.data(i64(uv), nil))
		return
	}
	compile_error(fs.filepath, "Compile error: 'this' is not available in current scope")
	st_emit(c, .Push, types.data(nil, nil))
}


// ============================================================================
// Owner Member & Method Lookup (Including Trait Hierarchy!)
// ============================================================================

find_method_in_traits_with_owner :: proc(
	c: ^StCompiler,
	pkg_id: string,
	file_imports: ^FileImports,
	extends_list: []string,
	name: string,
) -> (ast.StMethodDecl, DeclSiteInfo, string, bool) {
	if len(extends_list) == 0 do return ast.StMethodDecl{}, DeclSiteInfo{}, "", false
	trait_qkeys := make([dynamic]string, 0, c.arena)
	collect_all_traits_rec(c, pkg_id, file_imports, extends_list, &trait_qkeys, "<lookup>")
	for idx := len(trait_qkeys) - 1; idx >= 0; idx -= 1 {
		qtr := trait_qkeys[idx]
		rt := c.traits[qtr]
		for m in rt.decl.Methods {
			if m.Name == name {
				return m, rt.site, qtr, true
			}
		}
	}
	return ast.StMethodDecl{}, DeclSiteInfo{}, "", false
}

find_method_in_traits :: proc(
	c: ^StCompiler,
	pkg_id: string,
	file_imports: ^FileImports,
	extends_list: []string,
	name: string,
) -> (ast.StMethodDecl, DeclSiteInfo, bool) {
	m, site, _, ok := find_method_in_traits_with_owner(c, pkg_id, file_imports, extends_list, name)
	return m, site, ok
}

find_field_in_traits_with_owner :: proc(
	c: ^StCompiler,
	pkg_id: string,
	file_imports: ^FileImports,
	extends_list: []string,
	name: string,
) -> (ast.StFieldDecl, DeclSiteInfo, string, bool) {
	if len(extends_list) == 0 do return ast.StFieldDecl{}, DeclSiteInfo{}, "", false
	trait_qkeys := make([dynamic]string, 0, c.arena)
	collect_all_traits_rec(c, pkg_id, file_imports, extends_list, &trait_qkeys, "<lookup>")
	for idx := len(trait_qkeys) - 1; idx >= 0; idx -= 1 {
		qtr := trait_qkeys[idx]
		rt := c.traits[qtr]
		for f in rt.decl.Fields {
			if f.Name == name {
				return f, rt.site, qtr, true
			}
		}
	}
	return ast.StFieldDecl{}, DeclSiteInfo{}, "", false
}

has_field_in_traits :: proc(
	c: ^StCompiler,
	pkg_id: string,
	file_imports: ^FileImports,
	extends_list: []string,
	name: string,
) -> bool {
	if len(extends_list) == 0 do return false
	trait_qkeys := make([dynamic]string, 0, c.arena)
	collect_all_traits_rec(c, pkg_id, file_imports, extends_list, &trait_qkeys, "<lookup>")
	for qtr in trait_qkeys {
		rt := c.traits[qtr]
		for f in rt.decl.Fields {
			if f.Name == name && f.Init != nil do return true
		}
	}
	return false
}

owner_has_field :: proc(c: ^StCompiler, fs: ^FuncScope, name: string) -> bool {
	if fs.enclosing_class != "" {
		if cls, ok := c.classes[fs.enclosing_class]; ok {
			for p in cls.Params {
				if p.Name == name do return true
			}
			for f in cls.Fields {
				if f.Name == name do return true
			}
			site := c.decl_sites[fs.enclosing_class]
			if has_field_in_traits(c, site.pkg_id, site.file_imports, cls.Extends, name) {
				return true
			}
		}
	}
	if fs.enclosing_object != "" {
		if obj, ok := c.objects[fs.enclosing_object]; ok {
			for f in obj.Fields {
				if f.Name == name do return true
			}
			site := c.decl_sites[fs.enclosing_object]
			if has_field_in_traits(c, site.pkg_id, site.file_imports, obj.Extends, name) {
				return true
			}
		}
	}
	return false
}

owner_find_method :: proc(c: ^StCompiler, fs: ^FuncScope, name: string) -> (ast.StMethodDecl, string, bool) {
	if fs.enclosing_class != "" {
		if cls, ok := c.classes[fs.enclosing_class]; ok {
			for m in cls.Methods {
				if m.Name == name {
					return m, fs.enclosing_class, true
				}
			}
			site := c.decl_sites[fs.enclosing_class]
			if tm, _, ok_t := find_method_in_traits(c, site.pkg_id, site.file_imports, cls.Extends, name); ok_t {
				return tm, fs.enclosing_class, true
			}
		}
	}
	if fs.enclosing_object != "" {
		if obj, ok := c.objects[fs.enclosing_object]; ok {
			owner_type := fmt.aprintf("object$%s", fs.enclosing_object, allocator = c.arena)
			for m in obj.Methods {
				if m.Name == name {
					return m, owner_type, true
				}
			}
			site := c.decl_sites[fs.enclosing_object]
			if tm, _, ok_t := find_method_in_traits(c, site.pkg_id, site.file_imports, obj.Extends, name); ok_t {
				return tm, owner_type, true
			}
		}
	}
	if fs.enclosing_enum != "" {
		if en, ok := c.enum_decls[fs.enclosing_enum]; ok {
			owner_type := fmt.aprintf("enum$%s", fs.enclosing_enum, allocator = c.arena)
			for m in en.Methods {
				if m.Name == name {
					return m, owner_type, true
				}
			}
			site := c.decl_sites[fs.enclosing_enum]
			if tm, _, ok_t := find_method_in_traits(c, site.pkg_id, site.file_imports, en.Extends, name); ok_t {
				return tm, owner_type, true
			}
		}
	}
	return ast.StMethodDecl{}, "", false
}

find_method_and_owner_on_object :: proc(c: ^StCompiler, qobj: string, method_name: string) -> (ast.StMethodDecl, DeclSiteInfo, string, bool) {
	if obj, ok := c.objects[qobj]; ok {
		site := c.decl_sites[qobj]
		for m in obj.Methods {
			if m.Name == method_name do return m, site, qobj, true
		}
		return find_method_in_traits_with_owner(c, site.pkg_id, site.file_imports, obj.Extends, method_name)
	}
	return ast.StMethodDecl{}, DeclSiteInfo{}, "", false
}

find_method_and_owner_on_qtype :: proc(c: ^StCompiler, qtype: string, method_name: string) -> (ast.StMethodDecl, DeclSiteInfo, string, bool) {
	if cls, ok := c.classes[qtype]; ok {
		site := c.decl_sites[qtype]
		for m in cls.Methods {
			if m.Name == method_name do return m, site, qtype, true
		}
		return find_method_in_traits_with_owner(c, site.pkg_id, site.file_imports, cls.Extends, method_name)
	}
	if obj, ok := c.objects[qtype]; ok {
		site := c.decl_sites[qtype]
		for m in obj.Methods {
			if m.Name == method_name do return m, site, qtype, true
		}
		return find_method_in_traits_with_owner(c, site.pkg_id, site.file_imports, obj.Extends, method_name)
	}
	if en, ok := c.enum_decls[qtype]; ok {
		site := c.decl_sites[qtype]
		for m in en.Methods {
			if m.Name == method_name do return m, site, qtype, true
		}
		return find_method_in_traits_with_owner(c, site.pkg_id, site.file_imports, en.Extends, method_name)
	}
	if rt, ok := c.traits[qtype]; ok {
		for m in rt.decl.Methods {
			if m.Name == method_name do return m, rt.site, qtype, true
		}
		return find_method_in_traits_with_owner(c, rt.site.pkg_id, rt.site.file_imports, rt.decl.Extends, method_name)
	}
	return ast.StMethodDecl{}, DeclSiteInfo{}, "", false
}

find_method_on_qtype :: proc(c: ^StCompiler, qtype: string, method_name: string) -> (ast.StMethodDecl, DeclSiteInfo, bool) {
	m, site, _, ok := find_method_and_owner_on_qtype(c, qtype, method_name)
	return m, site, ok
}

lookup_comptime_local :: proc(fs: ^FuncScope, name: string) -> (int, bool) {
	for i := len(fs.comptime_locals) - 1; i >= 0; i -= 1 {
		if cidx, ok := fs.comptime_locals[i][name]; ok {
			return cidx, true
		}
	}
	return -1, false
}

bind_comptime_local :: proc(fs: ^FuncScope, name: string, const_idx: int) {
	if len(fs.comptime_locals) > 0 {
		fs.comptime_locals[len(fs.comptime_locals) - 1][name] = const_idx
	}
}

is_const_deeply_immutable :: proc(c: ^StCompiler, const_idx: int) -> bool {
	seen := make(map[int]bool, allocator = c.arena)
	return is_const_deeply_immutable_rec(c, const_idx, &seen)
}

is_const_deeply_immutable_rec :: proc(c: ^StCompiler, const_idx: int, seen: ^map[int]bool) -> bool {
	if const_idx < 0 || const_idx >= len(c.consts^) {
		return false
	}
	if seen[const_idx] {
		return true
	}
	seen[const_idx] = true

	e := c.consts[const_idx]
	switch e.kind {
	case .Primitive, .Regex:
		return true
	case .Array, .Cell, .Bytes:
		return false
	case .List, .Variant, .Closure, .Map, .Set:
		for child in e.elems {
			if !is_const_deeply_immutable_rec(c, child, seen) {
				return false
			}
		}
		return true
	case .Struct:
		tname := e.str_name
		if len(tname) > 7 && tname[:7] == "object$" {
			qobj := tname[7:]
			if obj_decl, ok := c.objects[qobj]; ok {
				for f in obj_decl.Fields {
					if f.IsVar do return false
				}
			} else {
				return false
			}
		} else {
			if cls_decl, ok := c.classes[tname]; ok {
				if len(cls_decl.AuxCtors) > 0 do return false
				for p in cls_decl.Params {
					if p.IsVar do return false
				}
				for f in cls_decl.Fields {
					if f.IsVar || f.Init == nil do return false
				}
			} else if tname != "DateTime" && tname != "Duration" && tname != "RegexMatch" &&
			          tname != "ParsedUrl" && tname != "ParsedArgs" && tname != "CliSpec" {
				return false
			}
		}
		for cf in e.fields {
			if !is_const_deeply_immutable_rec(c, cf.const_idx, seen) {
				return false
			}
		}
		return true
	}
	return false
}

is_shadowed :: proc(c: ^StCompiler, fs: ^FuncScope, name: string) -> bool {
	if _, ok := lookup_local(fs, name); ok do return true
	if _, is_ct := lookup_comptime_local(fs, name); is_ct do return true
	if _, ok := fs.upvalues[name]; ok do return true
	if fs.has_this && owner_has_field(c, fs, name) do return true
	return false
}

collect_all_traits_rec :: proc(
	c: ^StCompiler,
	pkg_id: string,
	file_imports: ^FileImports,
	extends_list: []string,
	out: ^[dynamic]string,
	filepath: string,
) {
	for raw_parent in extends_list {
		qtr, ok := resolve_pkg_trait(c, pkg_id, file_imports, raw_parent)
		if !ok {
			compile_error(filepath, "Compile error: unknown parent trait '%s'", raw_parent)
			continue
		}
		if !slice.contains(out[:], qtr) {
			rt := c.traits[qtr]
			collect_all_traits_rec(c, rt.site.pkg_id, rt.site.file_imports, rt.decl.Extends, out, rt.site.filepath)
			append(out, qtr)
		}
	}
}

make_named_type :: proc(name: string, targs: []^ast.StType, arena := context.allocator) -> ^ast.StType {
	t := new(ast.StType, arena)
	t^ = ast.StNamedType{Name = name, TypeArgs = targs}
	return t
}

substitute_type_params :: proc(t: ^ast.StType, bindings: map[string]^ast.StType, arena := context.allocator) -> ^ast.StType {
	if t == nil || len(bindings) == 0 do return t
	switch x in t^ {
	case ast.StNamedType:
		if len(x.TypeArgs) == 0 {
			if bound, ok := bindings[x.Name]; ok && bound != nil {
				return bound
			}
			return t
		}
		new_args := make([]^ast.StType, len(x.TypeArgs), arena)
		for ta, idx in x.TypeArgs {
			new_args[idx] = substitute_type_params(ta, bindings, arena)
		}
		return make_named_type(x.Name, new_args, arena)
	case ast.StTupleType:
		new_elems := make([]^ast.StType, len(x.ElemTypes), arena)
		for el, idx in x.ElemTypes {
			new_elems[idx] = substitute_type_params(el, bindings, arena)
		}
		out := new(ast.StType, arena)
		out^ = ast.StTupleType{ElemTypes = new_elems}
		return out
	case ast.StFuncType:
		new_params := make([]^ast.StType, len(x.ParamTypes), arena)
		for pt, idx in x.ParamTypes {
			new_params[idx] = substitute_type_params(pt, bindings, arena)
		}
		out := new(ast.StType, arena)
		out^ = ast.StFuncType{
			ParamTypes = new_params,
			ReturnType = substitute_type_params(x.ReturnType, bindings, arena),
		}
		return out
	}
	return t
}

resolve_variant_pattern_target :: proc(
	c: ^StCompiler,
	fs: ^FuncScope,
	pat: ast.StVariantPattern,
) -> (match_tag: string, case_cls: ast.StClassDecl, is_case_cls: bool, is_const_val: bool) {
	if pat.EnumName != "" {
		// 1. `pkg.Enum.Case`
		if dot := strings.last_index_byte(pat.EnumName, '.'); dot > 0 {
			pkg_alias := pat.EnumName[:dot]
			enum_name := pat.EnumName[dot + 1:]
			if tpkg, is_p := resolve_import_alias(c, fs, pkg_alias); is_p {
				qen := pkg_qual(tpkg, enum_name, c.arena)
				if _, ok := c.enums[qen]; ok {
					return fmt.aprintf("%s#%s", qen, pat.TagName, allocator = c.arena), ast.StClassDecl{}, false, false
				}
			}
		}
		// 2. `pkg.CaseClass` or `pkg.CONST`
		if tpkg, is_p := resolve_import_alias(c, fs, pat.EnumName); is_p {
			q := pkg_qual(tpkg, pat.TagName, c.arena)
			if cls, ok := c.classes[q]; ok {
				return q, cls, true, false
			}
			if !pat.HasParens {
				if _, is_tv := c.top_vars[q]; is_tv {
					return "", ast.StClassDecl{}, false, true
				}
			}
		}
		// 3. `Enum.Case` or `Obj.CONST`
		if qen, _, is_en := resolve_pkg_enum(c, fs, pat.EnumName); is_en {
			return fmt.aprintf("%s#%s", qen, pat.TagName, allocator = c.arena), ast.StClassDecl{}, false, false
		}
		if pat.EnumName == "Option" && (pat.TagName == "Some" || pat.TagName == "None") {
			return fmt.aprintf("Option#%s", pat.TagName, allocator = c.arena), ast.StClassDecl{}, false, false
		}
		if pat.EnumName == "Result" && (pat.TagName == "Ok" || pat.TagName == "Err") {
			return fmt.aprintf("Result#%s", pat.TagName, allocator = c.arena), ast.StClassDecl{}, false, false
		}
		if pat.EnumName == "IoError" || pat.EnumName == "NetError" || pat.EnumName == "SeekFrom" || pat.EnumName == "Json" {
			return fmt.aprintf("%s#%s", pat.EnumName, pat.TagName, allocator = c.arena), ast.StClassDecl{}, false, false
		}
		if btag, is_bh := resolve_stdlib_module_handle(fs, pat.EnumName); is_bh &&
		   (btag == "IoError#Module" || btag == "NetError#Module" || btag == "SeekFrom#Module" || btag == "Json#Module") {
			prefix := btag[:strings.index_byte(btag, '#')]
			return fmt.aprintf("%s#%s", prefix, pat.TagName, allocator = c.arena), ast.StClassDecl{}, false, false
		}
		if !pat.HasParens {
			if _, is_obj := resolve_pkg_object(c, fs, pat.EnumName); is_obj {
				return "", ast.StClassDecl{}, false, true
			}
		}
		return pat.TagName, ast.StClassDecl{}, false, false
	}

	// Unqualified `Tag(...)` or `Tag`
	if qcls, is_cls := resolve_pkg_class(c, fs, pat.TagName); is_cls {
		return qcls, c.classes[qcls], true, false
	}
	if qen, _, is_ec := resolve_imported_enum_case(c, fs, pat.TagName); is_ec {
		return fmt.aprintf("%s#%s", qen, pat.TagName, allocator = c.arena), ast.StClassDecl{}, false, false
	}
	if pat.TagName == "Some" || pat.TagName == "None" || pat.TagName == "Ok" || pat.TagName == "Err" {
		return pat.TagName, ast.StClassDecl{}, false, false
	}
	if bowner, bmem, is_bm := resolve_imported_stdlib_member(fs, pat.TagName); is_bm {
		if bowner == "Json#Module" && (bmem == "Null" || bmem == "Bool" || bmem == "Num" || bmem == "Str" || bmem == "Arr" || bmem == "Obj") {
			return fmt.aprintf("Json#%s", bmem, allocator = c.arena), ast.StClassDecl{}, false, false
		}
		if bowner == "SeekFrom#Module" && (bmem == "Start" || bmem == "Current" || bmem == "End") {
			return fmt.aprintf("SeekFrom#%s", bmem, allocator = c.arena), ast.StClassDecl{}, false, false
		}
	}
	if !pat.HasParens {
		any_enum_case := false
		for _, emap in c.enums {
			if _, has_c := emap[pat.TagName]; has_c {
				any_enum_case = true
				break
			}
		}
		if !any_enum_case {
			if _, ok_l := lookup_local(fs, pat.TagName); ok_l {
				return "", ast.StClassDecl{}, false, true
			}
			if _, _, ok_v := resolve_pkg_var(c, fs, pat.TagName); ok_v {
				return "", ast.StClassDecl{}, false, true
			}
		}
	}
	return pat.TagName, ast.StClassDecl{}, false, false
}

ctor_body_delegates_to_this :: proc(body: ^ast.StExpr) -> bool {
	if body == nil do return false
	#partial switch e in body^ {
	case ast.StCall:
		if id, is_id := e.Callee^.(ast.StIdent); is_id && id.Name == "this" {
			return true
		}
	case ast.StBlock:
		if len(e.Stmts) > 0 {
			if es, is_es := e.Stmts[0].(ast.StExprStmt); is_es && es.Expr != nil {
				if call, is_call := es.Expr^.(ast.StCall); is_call {
					if id, is_id := call.Callee^.(ast.StIdent); is_id && id.Name == "this" {
						return true
					}
				}
			}
		}
	}
	return false
}

// Resolves a field on a statically-known `class` or `case class` (`qtype`) to its
// fixed 0-based `heap.Struct.inline[slot]` index when all constructors produce an
// identical inline field layout.
lookup_static_struct_field_slot :: proc(c: ^StCompiler, qtype: string, field_name: string) -> (int, bool) {
	if qtype == "" || field_name == "" || field_name == "$fields" {
		return -1, false
	}
	cls, is_cls := c.classes[qtype]
	if !is_cls {
		return -1, false
	}
	if cls.HasPrimaryCtor {
		for aux in cls.AuxCtors {
			if !ctor_body_delegates_to_this(aux.Body) {
				return -1, false
			}
		}
	}

	slots: [heap.MAX_INLINE_STRUCT_FIELDS]string
	count := 0

	add_field :: proc(slots: ^[heap.MAX_INLINE_STRUCT_FIELDS]string, count: ^int, name: string) -> bool {
		for i in 0 ..< count^ {
			if slots[i] == name {
				return true
			}
		}
		if count^ >= heap.MAX_INLINE_STRUCT_FIELDS {
			return false
		}
		slots[count^] = name
		count^ += 1
		return true
	}

	if cls.IsCase {
		if !add_field(&slots, &count, "$fields") do return -1, false
	}
	if cls.HasPrimaryCtor {
		for p in cls.Params {
			if !add_field(&slots, &count, p.Name) do return -1, false
		}
	}
	if len(cls.Extends) > 0 {
		site := c.decl_sites[qtype]
		trait_qkeys := make([dynamic]string, 0, c.arena)
		collect_all_traits_rec(c, site.pkg_id, site.file_imports, cls.Extends, &trait_qkeys, site.filepath)
		own_defined := make(map[string]bool, allocator = c.arena)
		for p in cls.Params do own_defined[p.Name] = true
		for f in cls.Fields do own_defined[f.Name] = true
		for qtr in trait_qkeys {
			rt := c.traits[qtr]
			for tf in rt.decl.Fields {
				if tf.Init != nil && !own_defined[tf.Name] {
					own_defined[tf.Name] = true
					if !add_field(&slots, &count, tf.Name) do return -1, false
				}
			}
		}
	}
	for f in cls.Fields {
		if !add_field(&slots, &count, f.Name) do return -1, false
	}

	for i in 0 ..< count {
		if slots[i] == field_name {
			return i, true
		}
	}
	return -1, false
}

// ============================================================================
// Extension Method & Custom Pattern Extractor (`unapply`) Resolution
// ============================================================================

canonical_extension_head :: proc(
	c: ^StCompiler,
	pkg_id: string,
	file_imports: ^FileImports,
	t: ^ast.StType,
	ext_tparams: []string = nil,
) -> string {
	if t == nil do return "*"
	resolved := resolve_type_alias(c, pkg_id, file_imports, t)
	if resolved == nil do return "*"
	switch x in resolved^ {
	case ast.StTupleType:
		return "Tuple"
	case ast.StFuncType:
		return "Function"
	case ast.StNamedType:
		if len(x.TypeArgs) == 0 && slice.contains(ext_tparams, x.Name) {
			return "*"
		}
		if x.Name == "Any" {
			return "*"
		}
		switch x.Name {
		case "Int", "Long", "Byte", "UInt":
			return "Int"
		case "Double", "Float":
			return "Double"
		case "Boolean", "Bool":
			return "Boolean"
		case "View", "Iterator":
			return "Iterator"
		case "Char", "String", "Unit", "ULong", "List", "Seq", "Array", "Range", "Option", "Result",
		     "IoError", "NetError", "Bytes", "ArrayBuffer", "Deque", "PriorityQueue",
		     "Map", "MutableMap", "Set", "MutableSet", "StringBuilder", "Regex", "RegexMatch",
		     "File", "SeekFrom", "FileStat", "DirEntry", "ProcessResult", "ChildProcess",
		     "DateTime", "Duration", "ParsedUrl", "Json", "CliSpec", "ParsedArgs",
		     "TcpStream", "TcpListener", "UdpSocket", "HttpResponse",
		     "Future", "Task", "Channel", "Mutex", "AtomicInt", "Poll", "Signal",
		     "Ffi", "DynLib", "FfiFn", "CPtr":
			return x.Name
		}
		tmp_fs := FuncScope{pkg_id = pkg_id, file_imports = file_imports}
		if dot := strings.index_byte(x.Name, '.'); dot > 0 {
			pkg_alias := x.Name[:dot]
			member := x.Name[dot + 1:]
			if tpkg, is_p := resolve_import_alias(c, &tmp_fs, pkg_alias); is_p {
				return pkg_qual(tpkg, member, c.arena)
			}
		}
		if _, ok := c.classes[x.Name]; ok do return x.Name
		if _, ok := c.enums[x.Name]; ok do return x.Name
		if _, ok := c.traits[x.Name]; ok do return x.Name
		if _, ok := c.objects[x.Name]; ok do return x.Name
		if qcls, ok := resolve_pkg_class(c, &tmp_fs, x.Name); ok do return qcls
		if qen, _, ok := resolve_pkg_enum(c, &tmp_fs, x.Name); ok do return qen
		if qtr, ok := resolve_pkg_trait(c, pkg_id, file_imports, x.Name); ok do return qtr
		if qobj, ok := resolve_pkg_object(c, &tmp_fs, x.Name); ok do return qobj
		return x.Name
	}
	return "*"
}

is_extension_visible :: proc(fs: ^FuncScope, ext: RegisteredExtensionMethod) -> bool {
	if ext.site.pkg_id == fs.pkg_id {
		return true
	}
	if ext.is_private || fs.file_imports == nil {
		return false
	}
	if slice.contains(fs.file_imports.using_pkgs[:], ext.site.pkg_id) {
		return true
	}
	for _, pid in fs.file_imports.aliases {
		if pid == ext.site.pkg_id {
			return true
		}
	}
	for _, sel in fs.file_imports.selective_syms {
		if sel.pkg_id == ext.site.pkg_id && (sel.orig_name == ext.method.Name || true) {
			return true
		}
	}
	return false
}

extension_head_matches :: proc(c: ^StCompiler, ext_head: string, recv_head: string) -> bool {
	if ext_head == recv_head {
		return true
	}
	if ext_head == "Seq" && (recv_head == "List" || recv_head == "Array" || recv_head == "ArrayBuffer" || recv_head == "Deque") {
		return true
	}
	if ext_head == "Double" && recv_head == "Int" {
		return true
	}
	if _, is_tr := c.traits[ext_head]; is_tr {
		if cls, is_cls := c.classes[recv_head]; is_cls && len(cls.Extends) > 0 {
			site := c.decl_sites[recv_head]
			tkeys := make([dynamic]string, 0, c.arena)
			collect_all_traits_rec(c, site.pkg_id, site.file_imports, cls.Extends, &tkeys, site.filepath)
			if slice.contains(tkeys[:], ext_head) do return true
		}
		if en, is_en := c.enum_decls[recv_head]; is_en && len(en.Extends) > 0 {
			site := c.decl_sites[recv_head]
			tkeys := make([dynamic]string, 0, c.arena)
			collect_all_traits_rec(c, site.pkg_id, site.file_imports, en.Extends, &tkeys, site.filepath)
			if slice.contains(tkeys[:], ext_head) do return true
		}
		if obj, is_obj := c.objects[recv_head]; is_obj && len(obj.Extends) > 0 {
			site := c.decl_sites[recv_head]
			tkeys := make([dynamic]string, 0, c.arena)
			collect_all_traits_rec(c, site.pkg_id, site.file_imports, obj.Extends, &tkeys, site.filepath)
			if slice.contains(tkeys[:], ext_head) do return true
		}
	}
	return false
}

find_extension_by_head :: proc(
	c: ^StCompiler,
	fs: ^FuncScope,
	recv_head: string,
	method_name: string,
) -> (RegisteredExtensionMethod, bool) {
	list, has_list := c.ext_methods[method_name]
	if !has_list || len(list) == 0 {
		return RegisteredExtensionMethod{}, false
	}
	// 1. Exact concrete head match
	if recv_head != "" && recv_head != "*" {
		for ext in list {
			if ext.recv_head == recv_head && is_extension_visible(fs, ext) {
				return ext, true
			}
		}
		// 2. Supertype / trait / Seq match
		for ext in list {
			if ext.recv_head != "*" && extension_head_matches(c, ext.recv_head, recv_head) && is_extension_visible(fs, ext) {
				return ext, true
			}
		}
	}
	// 3. Polymorphic wildcard receiver (`extension [T](x: T)`)
	for ext in list {
		if ext.recv_head == "*" && is_extension_visible(fs, ext) {
			return ext, true
		}
	}
	return RegisteredExtensionMethod{}, false
}

object_has_unapply :: proc(c: ^StCompiler, qobj: string) -> (ast.StMethodDecl, bool) {
	obj, ok := c.objects[qobj]
	if !ok do return ast.StMethodDecl{}, false
	for m in obj.Methods {
		if m.Name == "unapply" {
			return m, true
		}
	}
	site := c.decl_sites[qobj]
	if tm, _, ok_t := find_method_in_traits(c, site.pkg_id, site.file_imports, obj.Extends, "unapply"); ok_t {
		return tm, true
	}
	return ast.StMethodDecl{}, false
}

resolve_unapply_extractor :: proc(
	c: ^StCompiler,
	fs: ^FuncScope,
	pat: ast.StVariantPattern,
) -> (qobj: string, md: ast.StMethodDecl, ok: bool) {
	if pat.EnumName != "" {
		if tpkg, is_p := resolve_import_alias(c, fs, pat.EnumName); is_p {
			q := pkg_qual(tpkg, pat.TagName, c.arena)
			// Note: case classes take precedence unless there is no case class with that name
			if cls, is_cls := c.classes[q]; is_cls && cls.IsCase {
				return "", ast.StMethodDecl{}, false
			}
			if m, has_u := object_has_unapply(c, q); has_u {
				check_pkg_visibility(c, fs, tpkg, q, pat.TagName)
				return q, m, true
			}
		}
		return "", ast.StMethodDecl{}, false
	}
	if qcls, is_cls := resolve_pkg_class(c, fs, pat.TagName); is_cls && c.classes[qcls].IsCase {
		return "", ast.StMethodDecl{}, false
	}
	if q, is_obj := resolve_pkg_object(c, fs, pat.TagName); is_obj {
		if m, has_u := object_has_unapply(c, q); has_u {
			if pat.HasParens {
				return q, m, true
			}
			// Allow parenless `case Even =>` when `unapply` returns Boolean
			if m.ReturnType != nil {
				if nt, is_nt := m.ReturnType^.(ast.StNamedType); is_nt && (nt.Name == "Boolean" || nt.Name == "Bool") {
					return q, m, true
				}
			}
		}
	}
	return "", ast.StMethodDecl{}, false
}

// ============================================================================
// Fuzzy `"did you mean '...'?"` Scope & Package Symbol Suggestions
// ============================================================================

append_qkey_short_if_visible :: proc(
	c: ^StCompiler,
	pkg_id: string,
	visible_pkgs: map[string]bool,
	qkey: string,
	out: ^[dynamic]string,
) {
	if c.private_syms[qkey] && !strings.has_prefix(qkey, pkg_id) {
		return
	}
	slash := strings.last_index_byte(qkey, '/')
	owner_pkg := qkey[:slash] if slash >= 0 else ""
	short_nm := qkey[slash + 1:] if slash >= 0 else qkey
	if owner_pkg == pkg_id || visible_pkgs[owner_pkg] {
		append(out, short_nm)
	}
}

suggest_identifier_in_scope :: proc(c: ^StCompiler, fs: ^FuncScope, target: string) -> (string, bool) {
	if fs == nil || len(target) <= 2 do return "", false
	cands := make([dynamic]string, 0, 64, c.arena)

	for sc in fs.scopes {
		for k in sc do append(&cands, k)
	}
	for lsc in fs.local_defs {
		for k in lsc do append(&cands, k)
	}
	for csc in fs.comptime_locals {
		for k in csc do append(&cands, k)
	}
	for k in fs.upvalues {
		append(&cands, k)
	}

	if fs.has_this {
		if fs.enclosing_class != "" {
			if cls, ok := c.classes[fs.enclosing_class]; ok {
				for p in cls.Params do append(&cands, p.Name)
				for f in cls.Fields do append(&cands, f.Name)
				for m in cls.Methods do append(&cands, m.Name)
			}
		}
		if fs.enclosing_object != "" {
			if obj, ok := c.objects[fs.enclosing_object]; ok {
				for f in obj.Fields do append(&cands, f.Name)
				for m in obj.Methods do append(&cands, m.Name)
			}
		}
		if fs.enclosing_enum != "" {
			if en, ok := c.enum_decls[fs.enclosing_enum]; ok {
				for ec in en.Cases do append(&cands, ec.Name)
				for f in en.Fields do append(&cands, f.Name)
				for m in en.Methods do append(&cands, m.Name)
			}
		}
	}

	visible_pkgs := make(map[string]bool, allocator = c.arena)
	visible_pkgs[fs.pkg_id] = true
	if fs.file_imports != nil {
		for up in fs.file_imports.using_pkgs do visible_pkgs[up] = true
		for alias in fs.file_imports.aliases do append(&cands, alias)
		for local_nm in fs.file_imports.selective_syms do append(&cands, local_nm)
		for local_nm in fs.file_imports.selective_members do append(&cands, local_nm)
		for uo in fs.file_imports.using_owners {
			if emap, is_en := c.enums[uo]; is_en {
				for ec_nm in emap do append(&cands, ec_nm)
			}
			if obj, is_ob := c.objects[uo]; is_ob {
				for f in obj.Fields {
					if !f.IsPrivate do append(&cands, f.Name)
				}
				for m in obj.Methods {
					if !m.IsPrivate do append(&cands, m.Name)
				}
			}
		}
	}

	for q in c.top_vars do append_qkey_short_if_visible(c, fs.pkg_id, visible_pkgs, q, &cands)
	for q in c.top_funcs do append_qkey_short_if_visible(c, fs.pkg_id, visible_pkgs, q, &cands)
	for q in c.classes do append_qkey_short_if_visible(c, fs.pkg_id, visible_pkgs, q, &cands)
	for q in c.objects do append_qkey_short_if_visible(c, fs.pkg_id, visible_pkgs, q, &cands)
	for q in c.enums do append_qkey_short_if_visible(c, fs.pkg_id, visible_pkgs, q, &cands)

	prelude := []string{
		"println", "print", "printf", "eprintln", "eprint", "eprintf", "readLine", "assert",
		"Some", "None", "Ok", "Err", "Option", "Result", "List", "Array", "ArrayBuffer",
		"Deque", "PriorityQueue", "Map", "MutableMap", "Set", "MutableSet", "Iterator",
		"View", "Ordering", "Bytes", "StringBuilder", "Regex", "Path", "Fs", "Sys",
		"Process", "Time", "DateTime", "Duration", "Math", "Json", "Csv", "Toml",
		"Base64", "Url", "Cli", "Args", "Net", "Http", "Crypto", "Task", "Future",
		"Channel", "Poll", "Mutex", "AtomicInt", "Signal", "Ffi", "StdIn", "StdOut",
		"StdErr", "Console", "ULong",
	}
	for p in prelude do append(&cands, p)

	return best_fuzzy_suggestion(target, cands[:])
}

suggest_member_in_package :: proc(c: ^StCompiler, caller_pkg: string, target_pkg: string, target: string) -> (string, bool) {
	if len(target) <= 2 do return "", false
	cands := make([dynamic]string, 0, 32, c.arena)
	vis := make(map[string]bool, allocator = c.arena)
	vis[target_pkg] = true
	for q in c.top_vars do append_qkey_short_if_visible(c, caller_pkg, vis, q, &cands)
	for q in c.top_funcs do append_qkey_short_if_visible(c, caller_pkg, vis, q, &cands)
	for q in c.classes do append_qkey_short_if_visible(c, caller_pkg, vis, q, &cands)
	for q in c.objects do append_qkey_short_if_visible(c, caller_pkg, vis, q, &cands)
	for q in c.enums do append_qkey_short_if_visible(c, caller_pkg, vis, q, &cands)
	return best_fuzzy_suggestion(target, cands[:])
}

