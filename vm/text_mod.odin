package vm

import "core:fmt"
import "core:mem"
import "core:strconv"
import "core:strings"
import "core:unicode"
import "core:unicode/utf8"

import "../heap"
import "../types"
import "../utils"

// ============================================================================
// `String`, `Char`, & `StringBuilder` Operations
// ============================================================================

split_text_lines :: proc(content: string, allocator: mem.Allocator) -> []types.Data {
	if len(content) == 0 {
		return nil
	}
	lines := make([dynamic]types.Data, 0, allocator)
	start := 0
	for start < len(content) {
		nl := strings.index_byte(content[start:], '\n')
		if nl < 0 {
			end := len(content)
			if end > start && content[end - 1] == '\r' {
				end -= 1
			}
			append(&lines, types.Data{kind = string, value = content[start:end]})
			break
		}
		end := start + nl
		if end > start && content[end - 1] == '\r' {
			end -= 1
		}
		append(&lines, types.Data{kind = string, value = content[start:end]})
		start += nl + 1
	}
	return lines[:]
}


eval_string_extra_property :: proc(
	vm: ^VM,
	s: string,
	member: string,
	allocator: mem.Allocator,
) -> (types.Data, bool) {
	switch member {
	case "toIntOpt", "toLongOpt":
		trimmed := strings.trim_space(s)
		if len(trimmed) == 0 {
			return alloc_none_variant(vm), true
		}
		if iv, ok := strconv.parse_i64(trimmed); ok {
			return alloc_some_variant(vm, types.data(iv, nil)), true
		}
		return alloc_none_variant(vm), true
	case "toULongOpt":
		if u, ok := parse_u64_string(s, 10); ok {
			return alloc_some_variant(vm, types.data(transmute(i64)u, nil)), true
		}
		return alloc_none_variant(vm), true
	case "toDoubleOpt":
		trimmed := strings.trim_space(s)
		if len(trimmed) == 0 {
			return alloc_none_variant(vm), true
		}
		if fv, ok := strconv.parse_f64(trimmed); ok {
			return alloc_some_variant(vm, types.data(fv, nil)), true
		}
		return alloc_none_variant(vm), true
	case "toBooleanOpt":
		if bv, ok := parse_bool_token(s); ok {
			return alloc_some_variant(vm, types.data(bv, nil)), true
		}
		return alloc_none_variant(vm), true
	case "toLowerCase", "toLower":
		needs_change := false
		non_ascii := false
		for i in 0 ..< len(s) {
			c := s[i]
			if c >= 0x80 {
				non_ascii = true
				break
			}
			if c >= 'A' && c <= 'Z' {
				needs_change = true
			}
		}
		if !non_ascii && !needs_change {
			return types.Data{kind = string, value = s}, true
		}
		return types.Data{kind = string, value = strings.to_lower(s, allocator)}, true
	case "toUpperCase", "toUpper":
		needs_change := false
		non_ascii := false
		for i in 0 ..< len(s) {
			c := s[i]
			if c >= 0x80 {
				non_ascii = true
				break
			}
			if c >= 'a' && c <= 'z' {
				needs_change = true
			}
		}
		if !non_ascii && !needs_change {
			return types.Data{kind = string, value = s}, true
		}
		return types.Data{kind = string, value = strings.to_upper(s, allocator)}, true
	case "trimStart":
		return types.Data{kind = string, value = strings.trim_left_space(s)}, true
	case "trimEnd":
		return types.Data{kind = string, value = strings.trim_right_space(s)}, true
	case "bytes":
		return make_bytes_from_slice(vm, transmute([]u8)s), true
	case "runes", "chars", "toList":
		out := make([dynamic]types.Data, 0, len(s), allocator)
		for r in s {
			append(&out, types.data(r, nil))
		}
		return make_list_from_slice(vm, out[:]), true
	case "runeCount":
		return types.data(i64(utf8.rune_count_in_string(s)), nil), true
	case "r", "toRegex":
		re_ref, err_msg, ok_re := compile_regex_obj(vm, s, "", allocator)
		if !ok_re {
			if vm.comptime_mode {
				vm.comptime_aborted = true
				return types.Data{}, true
			}
			if vm.test_mode {
				record_user_assertion_failure(vm, err_msg, allocator)
				return types.Data{}, true
			}
			assert_msg(false, err_msg, vm, allocator)
		}
		return re_ref, true
	case "lines":
		return make_list_from_slice(vm, split_text_lines(s, allocator)), true
	}
	return types.Data{}, false
}

invoke_string_extra_method :: proc(
	vm: ^VM,
	s: string,
	method_name: string,
	arity: int,
	args: []types.Data,
	allocator: mem.Allocator,
) -> (types.Data, bool) {
	if arity == 0 {
		if prop, ok := eval_string_extra_property(vm, s, method_name, allocator); ok {
			return prop, true
		}
	}

	if arity == 1 {
		switch method_name {
		case "split":
			delim := utils.to_string(args[0].value)
			if delim == "" {
				out := make([dynamic]types.Data, 0, len(s), allocator)
				for r in s {
					buf := [1]rune{r}
					append(&out, types.Data{kind = string, value = utf8.runes_to_string(buf[:], allocator)})
				}
				return make_list_from_slice(vm, out[:]), true
			}
			parts := strings.split(s, delim, allocator)
			out := make([]types.Data, len(parts), allocator)
			for p, idx in parts {
				out[idx] = types.Data{kind = string, value = p}
			}
			return make_list_from_slice(vm, out), true
		case "indexOf":
			sub := utils.to_string(args[0].value)
			return types.data(i64(strings.index(s, sub)), nil), true
		case "lastIndexOf":
			sub := utils.to_string(args[0].value)
			return types.data(i64(strings.last_index(s, sub)), nil), true
		case "stripPrefix":
			pre := utils.to_string(args[0].value)
			if strings.has_prefix(s, pre) {
				return types.Data{kind = string, value = s[len(pre):]}, true
			}
			return types.Data{kind = string, value = s}, true
		case "stripSuffix":
			suf := utils.to_string(args[0].value)
			if strings.has_suffix(s, suf) {
				return types.Data{kind = string, value = s[:len(s) - len(suf)]}, true
			}
			return types.Data{kind = string, value = s}, true
		case "repeat":
			cnt := int(utils.to_int(args[0].value))
			if cnt <= 0 || len(s) == 0 {
				return types.Data{kind = string, value = ""}, true
			}
			return types.Data{kind = string, value = strings.repeat(s, cnt, allocator)}, true
		case "take", "drop", "takeRight", "dropRight":
			// Rune-aware slicing with an O(1) ASCII fast path; counts clamped to [0, runeCount]
			n := int(utils.to_int(args[0].value))
			ascii := true
			for i in 0 ..< len(s) {
				if s[i] >= 0x80 {
					ascii = false
					break
				}
			}
			if ascii {
				n = clamp(n, 0, len(s))
				split_at := n if (method_name == "take" || method_name == "drop") else len(s) - n
				keep_left := method_name == "take" || method_name == "dropRight"
				part := s[:split_at] if keep_left else s[split_at:]
				return types.Data{kind = string, value = part}, true
			}
			total := utf8.rune_count_in_string(s)
			n = clamp(n, 0, total)
			split_at := n if (method_name == "take" || method_name == "drop") else total - n
			byte_at := 0
			seen := 0
			for _, bi in s {
				if seen == split_at {
					byte_at = bi
					break
				}
				seen += 1
				byte_at = len(s)
			}
			if split_at == 0 do byte_at = 0
			keep_left := method_name == "take" || method_name == "dropRight"
			part := s[:byte_at] if keep_left else s[byte_at:]
			return types.Data{kind = string, value = part}, true
		case "padLeft", "padStart", "padRight", "padEnd":
			padded, _ := invoke_string_extra_method(vm, s, method_name, 2, []types.Data{args[0], types.data(' ', nil)}, allocator)
			return padded, true
		}
	}

	if arity == 2 {
		switch method_name {
		case "indexOf":
			sub := utils.to_string(args[0].value)
			from := int(utils.to_int(args[1].value))
			if from < 0 do from = 0
			if from > len(s) do return types.data(i64(-1), nil), true
			rel := strings.index(s[from:], sub)
			return types.data(i64(-1 if rel < 0 else from + rel), nil), true
		case "replace":
			old_s := utils.to_string(args[0].value)
			new_s := utils.to_string(args[1].value)
			res, _ := strings.replace_all(s, old_s, new_s, allocator)
			return types.Data{kind = string, value = res}, true
		case "replaceFirst":
			old_s := utils.to_string(args[0].value)
			new_s := utils.to_string(args[1].value)
			res, _ := strings.replace(s, old_s, new_s, 1, allocator)
			return types.Data{kind = string, value = res}, true
		case "padLeft", "padStart":
			target_len := int(utils.to_int(args[0].value))
			pad_r := args[1].value.(rune) if args[1].kind == rune else ' '
			cur_len := utf8.rune_count_in_string(s)
			if cur_len >= target_len {
				return types.Data{kind = string, value = s}, true
			}
			b := strings.builder_make(allocator)
			for _ in 0 ..< (target_len - cur_len) {
				strings.write_rune(&b, pad_r)
			}
			strings.write_string(&b, s)
			return types.Data{kind = string, value = strings.to_string(b)}, true
		case "padRight", "padEnd":
			target_len := int(utils.to_int(args[0].value))
			pad_r := args[1].value.(rune) if args[1].kind == rune else ' '
			cur_len := utf8.rune_count_in_string(s)
			if cur_len >= target_len {
				return types.Data{kind = string, value = s}, true
			}
			b := strings.builder_make(allocator)
			strings.write_string(&b, s)
			for _ in 0 ..< (target_len - cur_len) {
				strings.write_rune(&b, pad_r)
			}
			return types.Data{kind = string, value = strings.to_string(b)}, true
		}
	}

	return types.Data{}, false
}

eval_char_property :: proc(vm: ^VM, r: rune, member: string) -> (types.Data, bool) {
	switch member {
	case "isDigit":
		return types.data(unicode.is_digit(r), nil), true
	case "isHexDigit":
		is_h := (r >= '0' && r <= '9') || (r >= 'a' && r <= 'f') || (r >= 'A' && r <= 'F')
		return types.data(is_h, nil), true
	case "isLetter":
		return types.data(unicode.is_letter(r), nil), true
	case "isAlphaNumeric", "isLetterOrDigit":
		return types.data(unicode.is_letter(r) || unicode.is_digit(r), nil), true
	case "isWhitespace", "isSpace":
		return types.data(unicode.is_white_space(r), nil), true
	case "isUpper":
		return types.data(unicode.is_upper(r), nil), true
	case "isLower":
		return types.data(unicode.is_lower(r), nil), true
	case "isAscii":
		return types.data(r >= 0 && r <= 127, nil), true
	case "toUpper":
		return types.data(unicode.to_upper(r), nil), true
	case "toLower":
		return types.data(unicode.to_lower(r), nil), true
	case "asDigit":
		if r >= '0' && r <= '9' {
			return alloc_some_variant(vm, types.data(i64(r - '0'), nil)), true
		}
		if r >= 'a' && r <= 'f' {
			return alloc_some_variant(vm, types.data(i64(r - 'a' + 10), nil)), true
		}
		if r >= 'A' && r <= 'F' {
			return alloc_some_variant(vm, types.data(i64(r - 'A' + 10), nil)), true
		}
		return alloc_none_variant(vm), true
	}
	return types.Data{}, false
}


handle_string_builder_module_get_member :: proc(vm: ^VM, member: string) -> bool {
	if member == "toString" {
		push(vm, types.Data{kind = string, value = "StringBuilder"})
		return false
	}
	if member == "empty" {
		_, r := alloc_string_builder_obj(vm, 64)
		push(vm, r)
		return false
	}
	fmt.eprintfln("Unknown StringBuilder#Module member '%s'", member)
	vm_fatal_exit(vm)
}

handle_string_builder_module_invoke :: proc(
	vm: ^VM,
	method_name: string,
	arity: int,
	allocator: mem.Allocator,
) -> bool {
	args_buf: [8]types.Data
	_, args := pop_call_args(vm, arity, &args_buf, allocator)

	if arity == 0 && method_name == "toString" {
		push(vm, types.Data{kind = string, value = "StringBuilder"})
		return false
	}

	switch method_name {
		case "empty":
			assert_msg(arity == 0, "StringBuilder.empty takes 0 arguments", vm, allocator)
			_, r := alloc_string_builder_obj(vm, 64)
			push(vm, r)
			return false
		case "of", "apply", "new":
			if arity == 0 {
				_, r := alloc_string_builder_obj(vm, 64)
				push(vm, r)
				return false
			}
			assert_msg(arity == 1, "StringBuilder expects 0 or 1 initial argument", vm, allocator)
			s := format_data(vm, args[0], allocator)
			sb, r := alloc_string_builder_obj(vm, max(64, len(s)))
			append(&sb.buf, ..transmute([]u8)s)
			push(vm, r)
			return false
		case "withCapacity":
			assert_msg(arity == 1, "StringBuilder.withCapacity expects 1 Int argument", vm, allocator)
			cap_n := max(0, int(utils.to_int(args[0].value)))
			_, r := alloc_string_builder_obj(vm, cap_n)
			push(vm, r)
			return false
		}

	fmt.eprintfln("Unknown StringBuilder#Module method: %s/%d", method_name, arity)
	vm_fatal_exit(vm)
}

// ============================================================================
// 3. StringBuilder — Mutable UTF-8 Builder
// ============================================================================

alloc_string_builder_obj :: proc(vm: ^VM, cap_hint: int) -> (^heap.StringBuilder, types.Data) {
	sb := new(heap.StringBuilder)
	sb.buf = make([dynamic]u8, 0, max(16, cap_hint))
	id := alloc_heap_obj(vm, sb)
	return sb, types.data(types.ref(id), nil)
}

eval_string_builder_property :: proc(
	vm: ^VM,
	sb: ^heap.StringBuilder,
	member: string,
	allocator: mem.Allocator,
) -> (types.Data, bool) {
	switch member {
	case "length", "size", "byteLength":
		return types.data(i64(len(sb.buf)), nil), true
	case "runeCount":
		return types.data(i64(utf8.rune_count_in_bytes(sb.buf[:])), nil), true
	case "isEmpty":
		return types.data(len(sb.buf) == 0, nil), true
	case "nonEmpty":
		return types.data(len(sb.buf) > 0, nil), true
	case "toBytes", "bytes":
		return make_bytes_from_slice(vm, sb.buf[:]), true
	case "toString", "result":
		return types.Data{kind = string, value = strings.clone_from_bytes(sb.buf[:], allocator)}, true
	}
	return types.Data{}, false
}

handle_string_builder_invoke :: proc(
	vm: ^VM,
	receiver: types.Data,
	sb: ^heap.StringBuilder,
	method_name: string,
	arity: int,
	allocator: mem.Allocator,
) -> bool {
	args_buf: [8]types.Data
	args := args_buf[:arity] if arity <= len(args_buf) else make([]types.Data, arity, allocator)
	for i := arity - 1; i >= 0; i -= 1 {
		args[i] = pop(vm, allocator)
	}
	_ = pop(vm, allocator)

	if arity == 0 {
		if prop, ok_p := eval_string_builder_property(vm, sb, method_name, allocator); ok_p {
			push(vm, prop)
			return false
		}
		switch method_name {
		case "appendLine":
			append(&sb.buf, '\n')
			push(vm, receiver)
			return false
		case "clear":
			clear(&sb.buf)
			push(vm, types.data(nil, nil))
			return false
		case "reverse":
			runes := utf8.string_to_runes(string(sb.buf[:]), allocator)
			clear(&sb.buf)
			for i := len(runes) - 1; i >= 0; i -= 1 {
				enc, w := utf8.encode_rune(runes[i])
				append(&sb.buf, ..enc[:w])
			}
			push(vm, receiver)
			return false
		}
	}

	if arity == 1 {
		switch method_name {
		case "append":
			s := format_data(vm, args[0], allocator)
			append(&sb.buf, ..transmute([]u8)s)
			push(vm, receiver)
			return false
		case "appendLine":
			s := format_data(vm, args[0], allocator)
			append(&sb.buf, ..transmute([]u8)s)
			append(&sb.buf, '\n')
			push(vm, receiver)
			return false
		case "appendChar":
			r := utils.to_char(args[0].value)
			enc, w := utf8.encode_rune(r)
			append(&sb.buf, ..enc[:w])
			push(vm, receiver)
			return false
		case "appendByte":
			append(&sb.buf, coerce_byte_val(args[0]))
			push(vm, receiver)
			return false
		case "appendBytes":
			assert_msg(args[0].kind == types.ref, "StringBuilder.appendBytes expects Bytes", vm, allocator)
			bobj, is_b := heap_at(vm, i64(args[0].value.(types.ref))).(^heap.Bytes)
			assert_msg(is_b, "StringBuilder.appendBytes expects Bytes", vm, allocator)
			append(&sb.buf, ..bobj[:])
			push(vm, receiver)
			return false
		}
	}

	fmt.eprintfln("Unknown StringBuilder method: %s/%d", method_name, arity)
	vm_fatal_exit(vm)
}

