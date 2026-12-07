package vm

import "core:mem"
import "core:strconv"
import "core:strings"
import "core:unicode"
import "core:unicode/utf8"

import "../types"
import "../utils"

// ============================================================================
// Rich String & Char Properties, Methods, and Non-Panicking Parsers
// ============================================================================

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
		return types.Data{kind = string, value = strings.to_lower(s, allocator)}, true
	case "toUpperCase", "toUpper":
		return types.Data{kind = string, value = strings.to_upper(s, allocator)}, true
	case "trimStart":
		return types.Data{kind = string, value = strings.clone(strings.trim_left_space(s), allocator)}, true
	case "trimEnd":
		return types.Data{kind = string, value = strings.clone(strings.trim_right_space(s), allocator)}, true
	case "bytes":
		return make_bytes_from_slice(vm, transmute([]u8)s), true
	case "runes", "chars":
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
		if len(s) == 0 {
			return make_list_from_slice(vm, nil), true
		}
		out := make([dynamic]types.Data, 0, allocator)
		start := 0
		for idx := 0; idx < len(s); idx += 1 {
			if s[idx] == '\n' {
				end := idx
				if end > start && s[end - 1] == '\r' {
					end -= 1
				}
				append(&out, types.Data{kind = string, value = strings.clone(s[start:end], allocator)})
				start = idx + 1
			}
		}
		if start < len(s) {
			end := len(s)
			if end > start && s[end - 1] == '\r' {
				end -= 1
			}
			append(&out, types.Data{kind = string, value = strings.clone(s[start:end], allocator)})
		}
		return make_list_from_slice(vm, out[:]), true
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
				out[idx] = types.Data{kind = string, value = strings.clone(p, allocator)}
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
				return types.Data{kind = string, value = strings.clone(s[len(pre):], allocator)}, true
			}
			return types.Data{kind = string, value = strings.clone(s, allocator)}, true
		case "stripSuffix":
			suf := utils.to_string(args[0].value)
			if strings.has_suffix(s, suf) {
				return types.Data{kind = string, value = strings.clone(s[:len(s) - len(suf)], allocator)}, true
			}
			return types.Data{kind = string, value = strings.clone(s, allocator)}, true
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
				return types.Data{kind = string, value = strings.clone(s, allocator)}, true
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
				return types.Data{kind = string, value = strings.clone(s, allocator)}, true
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
