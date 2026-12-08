package vm

import "core:fmt"
import "core:mem"
import "core:slice"
import "core:strings"
import "core:text/regex"
import regex_vm "core:text/regex/virtual_machine"
import "core:unicode/utf8"

import "../heap"
import "../types"
import "../utils"

// ============================================================================
// `Regex` & `RegexMatch` Companion Module and Instance Operations
// ============================================================================

handle_regex_module_get_member :: proc(vm: ^VM, member: string) -> bool {
	if member == "toString" {
		push(vm, types.Data{kind = string, value = "Regex"})
		return false
	}
	fmt.eprintfln("Unknown Regex#Module member '%s'", member)
	vm_fatal_exit(vm)
}

handle_regex_module_invoke :: proc(
	vm: ^VM,
	method_name: string,
	arity: int,
	allocator: mem.Allocator,
) -> bool {
	args_buf: [8]types.Data
	_, args := pop_call_args(vm, arity, &args_buf, allocator)

	if arity == 0 && method_name == "toString" {
		push(vm, types.Data{kind = string, value = "Regex"})
		return false
	}

	switch method_name {
		case "compile":
			assert_msg(arity == 1 || arity == 2, "Regex.compile expects (pattern[, flags])", vm, allocator)
			pat := utils.to_string(args[0].value)
			fl := utils.to_string(args[1].value) if arity == 2 else ""
			re_ref, err_msg, ok_re := compile_regex_obj(vm, pat, fl, allocator)
			if !ok_re {
				push(vm, alloc_err_variant(vm, types.Data{kind = string, value = err_msg}))
				return false
			}
			push(vm, alloc_ok_variant(vm, re_ref))
			return false
		case "of", "apply", "mustCompile":
			assert_msg(arity == 1 || arity == 2, "Regex expects (pattern[, flags])", vm, allocator)
			pat := utils.to_string(args[0].value)
			fl := utils.to_string(args[1].value) if arity == 2 else ""
			re_ref, err_msg, ok_re := compile_regex_obj(vm, pat, fl, allocator)
			assert_msg(ok_re, err_msg, vm, allocator)
			push(vm, re_ref)
			return false
		case "escape":
			assert_msg(arity == 1, "Regex.escape expects 1 String argument", vm, allocator)
			raw := utils.to_string(args[0].value)
			b := strings.builder_make(allocator)
			for i in 0 ..< len(raw) {
				ch := raw[i]
				switch ch {
				case '\\', '.', '+', '*', '?', '^', '$', '(', ')', '[', ']', '{', '}', '|':
					strings.write_byte(&b, '\\')
				}
				strings.write_byte(&b, ch)
			}
			push(vm, types.Data{kind = string, value = strings.to_string(b)})
			return false
		}

	fmt.eprintfln("Unknown Regex#Module method: %s/%d", method_name, arity)
	vm_fatal_exit(vm)
}

// ============================================================================
// 4. Regex & RegexMatch (`core:text/regex`)
// ============================================================================

parse_regex_flags :: proc(pattern: string, flags_str: string, allocator: mem.Allocator) -> (regex.Flags, string, bool) {
	flags: regex.Flags
	for r in flags_str {
		switch r {
		case 'i':
			flags += {.Case_Insensitive}
		case 'm':
			flags += {.Multiline}
		case 'x':
			flags += {.Ignore_Whitespace}
		case 'u':
			flags += {.Unicode}
		case 'n':
			// Keep group 0 capture active so start/end positions remain populated
		case:
			return {}, fmt.aprintf("Unknown regex flag '%r'", r, allocator = allocator), false
		}
	}
	for i in 0 ..< len(pattern) {
		if pattern[i] >= 0x80 {
			flags += {.Unicode}
			break
		}
	}
	return flags, "", true
}

compile_regex_obj :: proc(
	vm: ^VM,
	pattern: string,
	flags_str: string,
	allocator: mem.Allocator,
) -> (types.Data, string, bool) {
	parsed_flags, flag_err, ok_f := parse_regex_flags(pattern, flags_str, allocator)
	if !ok_f {
		return types.Data{}, flag_err, false
	}

	heap_alloc := context.allocator
	compiled, err := regex.create(pattern, parsed_flags, heap_alloc, allocator)
	if err != nil {
		msg := fmt.aprintf("Invalid regex '%s': %v", pattern, err, allocator = allocator)
		return types.Data{}, msg, false
	}

	re_obj := new(heap.Regex)
	re_obj.pattern = strings.clone(pattern, heap_alloc)
	re_obj.flags = strings.clone(flags_str, heap_alloc)
	re_obj.parsed_flags = parsed_flags
	re_obj.compiled = compiled
	re_obj.cached_it = regex.Match_Iterator {
		regex   = compiled,
		capture = regex.preallocate_capture(heap_alloc),
		temp    = context.temp_allocator,
		vm      = regex_vm.create(compiled.program, "", heap_alloc),
	}
	re_obj.cached_it.vm.class_data = compiled.class_data
	re_obj.cached_it.threads = max(1, regex_vm.opcode_count(re_obj.cached_it.vm.code) - 1)
	re_obj.has_cached_it = true

	id := alloc_heap_obj(vm, re_obj)
	return types.data(types.ref(id), nil), "", true
}

alloc_regex_match_struct :: proc(
	vm: ^VM,
	cap_res: regex.Capture,
	allocator: mem.Allocator,
) -> types.Data {
	s := new(heap.Struct)
	s.type_name = "RegexMatch"
	s.fields = make(map[string]types.Data, 8)
	s.fields["$fields"] = types.Data{kind = string, value = "matched,start,end,groups"}

	matched := ""
	start_i: i64 = 0
	end_i: i64 = 0
	if len(cap_res.groups) > 0 {
		matched = cap_res.groups[0]
		start_i = i64(cap_res.pos[0][0])
		end_i = i64(cap_res.pos[0][1])
	}

	sub_count := max(0, len(cap_res.groups) - 1)
	subs := make([]types.Data, sub_count, allocator)
	for i in 0 ..< sub_count {
		subs[i] = types.Data{kind = string, value = cap_res.groups[i + 1]}
	}

	s.has_refs = true
	s.fields["matched"] = types.Data{kind = string, value = matched}
	s.fields["start"] = types.data(start_i, nil)
	s.fields["end"] = types.data(end_i, nil)
	s.fields["groups"] = make_list_from_slice(vm, subs)

	id := alloc_heap_obj(vm, s)
	return types.data(types.ref(id), nil)
}

expand_regex_replacement :: proc(b: ^strings.Builder, repl: string, cap_res: regex.Capture) {
	i := 0
	for i < len(repl) {
		if repl[i] == '$' && i + 1 < len(repl) {
			next_c := repl[i + 1]
			if next_c == '$' {
				strings.write_byte(b, '$')
				i += 2
				continue
			}
			if next_c >= '0' && next_c <= '9' {
				gidx := int(next_c - '0')
				if gidx < len(cap_res.groups) {
					strings.write_string(b, cap_res.groups[gidx])
				}
				i += 2
				continue
			}
		}
		strings.write_byte(b, repl[i])
		i += 1
	}
}

regex_effective_flags_for_input :: proc(re: ^heap.Regex, s: string) -> regex.Flags {
	fl := re.parsed_flags
	if .Unicode not_in fl {
		for i in 0 ..< len(s) {
			if s[i] >= 0x80 {
				fl += {.Unicode}
				break
			}
		}
	}
	return fl
}

eval_regex_property :: proc(
	vm: ^VM,
	receiver: types.Data,
	re: ^heap.Regex,
	member: string,
	allocator: mem.Allocator,
) -> (types.Data, bool) {
	switch member {
	case "pattern":
		return types.Data{kind = string, value = strings.clone(re.pattern, allocator)}, true
	case "flags":
		return types.Data{kind = string, value = strings.clone(re.flags, allocator)}, true
	case "toString":
		return types.Data{kind = string, value = format_data(vm, receiver, allocator)}, true
	}
	return types.Data{}, false
}

shift_capture_offsets :: proc(cap_res: ^regex.Capture, byte_offset: int) {
	if byte_offset == 0 do return
	for i in 0 ..< len(cap_res.pos) {
		cap_res.pos[i][0] += byte_offset
		cap_res.pos[i][1] += byte_offset
	}
}

normalize_multiline_capture :: proc(re: ^heap.Regex, run_re: regex.Regular_Expression, cap_res: ^regex.Capture) {
	if .Multiline not_in run_re.flags || len(cap_res.groups) == 0 || len(cap_res.pos) == 0 {
		return
	}
	pat := strings.trim_right_space(re.pattern) if (.Ignore_Whitespace in run_re.flags) else re.pattern
	if strings.has_suffix(pat, "$") && !strings.has_suffix(pat, "\\$") && !strings.has_suffix(pat, "\n$") {
		g0 := cap_res.groups[0]
		if strings.has_suffix(g0, "\r\n") {
			cap_res.groups[0] = g0[:len(g0) - 2]
			cap_res.pos[0][1] -= 2
		} else if strings.has_suffix(g0, "\n") {
			cap_res.groups[0] = g0[:len(g0) - 1]
			cap_res.pos[0][1] -= 1
		}
	}
}

prepare_regex_iterator :: proc(it: ^regex.Match_Iterator, flags: regex.Flags, s: string) {
	it.regex.flags = flags
	it.vm.memory = s
	it.vm.next_rune = 0
	it.vm.next_rune_size = 0
	slice.zero(it.vm.busy_map[:])
	regex.reset(it)
}

clone_regex_capture :: proc(cap_res: regex.Capture, allocator: mem.Allocator) -> regex.Capture {
	pos_copy := make([][2]int, len(cap_res.pos), allocator)
	copy(pos_copy, cap_res.pos)
	grp_copy := make([]string, len(cap_res.groups), allocator)
	copy(grp_copy, cap_res.groups)
	return regex.Capture{pos = pos_copy, groups = grp_copy}
}

regex_match_once :: proc(
	re: ^heap.Regex,
	run_re: regex.Regular_Expression,
	s: string,
	allocator: mem.Allocator,
) -> (regex.Capture, bool) {
	if re.has_cached_it && !re.it_busy {
		re.it_busy = true
		defer re.it_busy = false
		prepare_regex_iterator(&re.cached_it, run_re.flags, s)
		cap_res, _, ok := regex.match_iterator(&re.cached_it)
		if !ok {
			return {}, false
		}
		return clone_regex_capture(cap_res, allocator), true
	}
	return regex.match_and_allocate_capture(run_re, s, allocator, context.temp_allocator)
}

regex_find_first_capture :: proc(
	re: ^heap.Regex,
	run_re: regex.Regular_Expression,
	s: string,
	allocator: mem.Allocator,
) -> (regex.Capture, bool) {
	if cap_res, ok := regex_match_once(re, run_re, s, allocator); ok {
		normalize_multiline_capture(re, run_re, &cap_res)
		return cap_res, true
	}
	if .Multiline in run_re.flags {
		off := 0
		for off < len(s) {
			nl := strings.index_byte(s[off:], '\n')
			if nl < 0 do break
			line_start := off + nl + 1
			if cap_res, ok := regex_match_once(re, run_re, s[line_start:], allocator); ok {
				normalize_multiline_capture(re, run_re, &cap_res)
				shift_capture_offsets(&cap_res, line_start)
				return cap_res, true
			}
			off = line_start
		}
	}
	return {}, false
}

regex_find_all_captures :: proc(
	re: ^heap.Regex,
	run_re: regex.Regular_Expression,
	s: string,
	allocator: mem.Allocator,
) -> []regex.Capture {
	out := make([dynamic]regex.Capture, 0, 8, allocator)
	if .Multiline in run_re.flags && strings.contains_rune(re.pattern, '^') {
		off := 0
		for off <= len(s) {
			if cap_res, ok := regex_match_once(re, run_re, s[off:], allocator); ok && len(cap_res.pos) > 0 {
				normalize_multiline_capture(re, run_re, &cap_res)
				shift_capture_offsets(&cap_res, off)
				append(&out, cap_res)
				next_off := cap_res.pos[0][1]
				if next_off <= off {
					next_off = off + 1
				}
				if nl := strings.index_byte(s[off:], '\n'); nl >= 0 && off + nl + 1 >= next_off {
					off = off + nl + 1
				} else if next_off <= len(s) {
					if nl2 := strings.index_byte(s[next_off - 1:], '\n'); nl2 >= 0 {
						off = (next_off - 1) + nl2 + 1
					} else {
						break
					}
				} else {
					break
				}
				continue
			}
			nl := strings.index_byte(s[off:], '\n')
			if nl < 0 do break
			off = off + nl + 1
		}
		return out[:]
	}

	if re.has_cached_it && !re.it_busy {
		re.it_busy = true
		defer re.it_busy = false
		prepare_regex_iterator(&re.cached_it, run_re.flags, s)
		for cap_res in regex.match_iterator(&re.cached_it) {
			cloned := clone_regex_capture(cap_res, allocator)
			normalize_multiline_capture(re, run_re, &cloned)
			append(&out, cloned)
		}
		return out[:]
	}

	// Re-entrant fallback using pre-compiled `run_re` without recompiling `re.pattern`
	fallback_it := regex.Match_Iterator {
		regex   = run_re,
		capture = regex.preallocate_capture(allocator),
		temp    = context.temp_allocator,
		vm      = regex_vm.create(run_re.program, s, allocator),
	}
	fallback_it.vm.class_data = run_re.class_data
	fallback_it.threads = max(1, regex_vm.opcode_count(fallback_it.vm.code) - 1)
	for cap_res in regex.match_iterator(&fallback_it) {
		cloned := clone_regex_capture(cap_res, allocator)
		normalize_multiline_capture(re, run_re, &cloned)
		append(&out, cloned)
	}
	return out[:]
}

handle_regex_invoke_method :: proc(
	vm: ^VM,
	receiver: types.Data,
	re: ^heap.Regex,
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
		if prop, ok_p := eval_regex_property(vm, receiver, re, method_name, allocator); ok_p {
			push(vm, prop)
			return false
		}
	}

	if arity == 1 {
		s := utils.to_string(args[0].value)
		run_re := re.compiled
		run_re.flags = regex_effective_flags_for_input(re, s)

		switch method_name {
		case "isMatch", "test":
			_, ok := regex_find_first_capture(re, run_re, s, allocator)
			push(vm, types.data(ok, nil))
			return false
		case "isFullMatch", "matches":
			cap_res, ok := regex_match_once(re, run_re, s, allocator)
			full_ok := ok && len(cap_res.pos) > 0 && cap_res.pos[0][0] == 0 && cap_res.pos[0][1] == len(s)
			push(vm, types.data(full_ok, nil))
			return false
		case "findFirst":
			cap_res, ok := regex_find_first_capture(re, run_re, s, allocator)
			if !ok {
				push(vm, alloc_none_variant(vm))
				return false
			}
			push(vm, alloc_some_variant(vm, alloc_regex_match_struct(vm, cap_res, allocator)))
			return false
		case "findFirstStr":
			cap_res, ok := regex_find_first_capture(re, run_re, s, allocator)
			if !ok || len(cap_res.groups) == 0 {
				push(vm, alloc_none_variant(vm))
				return false
			}
			push(vm, alloc_some_variant(vm, types.Data{kind = string, value = strings.clone(cap_res.groups[0], allocator)}))
			return false
		case "findAll":
			caps := regex_find_all_captures(re, run_re, s, allocator)
			matches := make([dynamic]types.Data, 0, len(caps), allocator)
			for cap_res in caps {
				append(&matches, alloc_regex_match_struct(vm, cap_res, allocator))
			}
			push(vm, make_list_from_slice(vm, matches[:]))
			return false
		case "findAllStr":
			caps := regex_find_all_captures(re, run_re, s, allocator)
			matches := make([dynamic]types.Data, 0, len(caps), allocator)
			for cap_res in caps {
				if len(cap_res.groups) > 0 {
					append(&matches, types.Data{kind = string, value = strings.clone(cap_res.groups[0], allocator)})
				}
			}
			push(vm, make_list_from_slice(vm, matches[:]))
			return false
		case "split":
			caps := regex_find_all_captures(re, run_re, s, allocator)
			parts := make([dynamic]types.Data, 0, allocator)
			last_end := 0
			for cap_res in caps {
				if len(cap_res.pos) == 0 do continue
				m_start := cap_res.pos[0][0]
				m_end := cap_res.pos[0][1]
				if m_start == m_end && m_start == last_end {
					continue
				}
				append(&parts, types.Data{kind = string, value = strings.clone(s[last_end:m_start], allocator)})
				last_end = m_end
			}
			append(&parts, types.Data{kind = string, value = strings.clone(s[last_end:], allocator)})
			push(vm, make_list_from_slice(vm, parts[:]))
			return false
		}
	}

	if arity == 2 {
		s := utils.to_string(args[0].value)
		run_re := re.compiled
		run_re.flags = regex_effective_flags_for_input(re, s)

		switch method_name {
		case "replaceFirst":
			repl := utils.to_string(args[1].value)
			cap_res, ok := regex_find_first_capture(re, run_re, s, allocator)
			if !ok || len(cap_res.pos) == 0 {
				push(vm, types.Data{kind = string, value = strings.clone(s, allocator)})
				return false
			}
			m_start := cap_res.pos[0][0]
			m_end := cap_res.pos[0][1]
			b := strings.builder_make(allocator)
			strings.write_string(&b, s[:m_start])
			expand_regex_replacement(&b, repl, cap_res)
			strings.write_string(&b, s[m_end:])
			push(vm, types.Data{kind = string, value = strings.to_string(b)})
			return false
		case "replaceAll":
			repl := utils.to_string(args[1].value)
			caps := regex_find_all_captures(re, run_re, s, allocator)
			b := strings.builder_make(allocator)
			last_end := 0
			for cap_res in caps {
				if len(cap_res.pos) == 0 do continue
				m_start := cap_res.pos[0][0]
				m_end := cap_res.pos[0][1]
				strings.write_string(&b, s[last_end:m_start])
				expand_regex_replacement(&b, repl, cap_res)
				last_end = m_end
			}
			strings.write_string(&b, s[last_end:])
			push(vm, types.Data{kind = string, value = strings.to_string(b)})
			return false
		case "split":
			limit := int(utils.to_int(args[1].value))
			if limit == 1 {
				single := [1]types.Data{types.Data{kind = string, value = strings.clone(s, allocator)}}
				push(vm, make_list_from_slice(vm, single[:]))
				return false
			}
			caps := regex_find_all_captures(re, run_re, s, allocator)
			parts := make([dynamic]types.Data, 0, allocator)
			last_end := 0
			for cap_res in caps {
				if len(cap_res.pos) == 0 do continue
				if limit > 0 && len(parts) + 1 >= limit {
					break
				}
				m_start := cap_res.pos[0][0]
				m_end := cap_res.pos[0][1]
				if m_start == m_end && m_start == last_end {
					continue
				}
				append(&parts, types.Data{kind = string, value = strings.clone(s[last_end:m_start], allocator)})
				last_end = m_end
			}
			append(&parts, types.Data{kind = string, value = strings.clone(s[last_end:], allocator)})
			push(vm, make_list_from_slice(vm, parts[:]))
			return false
		}
	}

	fmt.eprintfln("Unknown Regex method: %s/%d", method_name, arity)
	vm_fatal_exit(vm)
}
