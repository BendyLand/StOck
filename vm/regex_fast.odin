package vm

import "core:text/regex"

import "../heap"

// ============================================================================
// Deterministic LL(1)-Disjoint ASCII Byte-Segment Regex Accelerator
// ============================================================================
//
// Compiles common non-backtracking ASCII regexes (`^(\S+)\s+...`, `([a-z]+)=([0-9]+)`,
// `\s*,\s*`, `([A-Za-z_][A-Za-z0-9_.-]*)=("[^"]*"|\S+)`, etc.) into a flat array of
// 256-bit byte masks verified LL(1)-disjoint at compile time. Any pattern with flags,
// nested groups, backreferences, or overlapping quantifiers sets `valid = false` and
// falls back seamlessly to Odin's `core:text/regex` Thompson NFA.

mask_set_byte :: #force_inline proc(m: ^[4]u64, b: u8) {
	m[b >> 6] |= u64(1) << (b & 63)
}

mask_clear_byte :: #force_inline proc(m: ^[4]u64, b: u8) {
	m[b >> 6] &= ~(u64(1) << (b & 63))
}

mask_test_byte :: #force_inline proc(m: [4]u64, b: u8) -> bool {
	return (m[b >> 6] & (u64(1) << (b & 63))) != 0
}

mask_or :: #force_inline proc(a, b: [4]u64) -> [4]u64 {
	return [4]u64{a[0] | b[0], a[1] | b[1], a[2] | b[2], a[3] | b[3]}
}

mask_overlaps :: #force_inline proc(a, b: [4]u64) -> bool {
	return ((a[0] & b[0]) | (a[1] & b[1]) | (a[2] & b[2]) | (a[3] & b[3])) != 0
}

mask_invert_ascii :: #force_inline proc(m: [4]u64) -> [4]u64 {
	// ASCII domain 0..127 (words 0 and 1); non-ASCII inputs bypass `FastRegex`.
	return [4]u64{~m[0], ~m[1], 0, 0}
}

build_escape_mask :: proc(ch: u8) -> (m: [4]u64, ok: bool) {
	switch ch {
	case 'd', 'D':
		for c in u8('0') ..= u8('9') do mask_set_byte(&m, c)
		if ch == 'D' do m = mask_invert_ascii(m)
		return m, true
	case 'w', 'W':
		for c in u8('a') ..= u8('z') do mask_set_byte(&m, c)
		for c in u8('A') ..= u8('Z') do mask_set_byte(&m, c)
		for c in u8('0') ..= u8('9') do mask_set_byte(&m, c)
		mask_set_byte(&m, '_')
		if ch == 'W' do m = mask_invert_ascii(m)
		return m, true
	case 's', 'S':
		mask_set_byte(&m, ' ')
		mask_set_byte(&m, '\t')
		mask_set_byte(&m, '\n')
		mask_set_byte(&m, '\r')
		mask_set_byte(&m, '\v')
		mask_set_byte(&m, '\f')
		if ch == 'S' do m = mask_invert_ascii(m)
		return m, true
	case 'n':
		mask_set_byte(&m, '\n')
		return m, true
	case 'r':
		mask_set_byte(&m, '\r')
		return m, true
	case 't':
		mask_set_byte(&m, '\t')
		return m, true
	case '\\', '.', '+', '*', '?', '^', '$', '(', ')', '[', ']', '{', '}', '|', '/', '-', '"', '\'':
		mask_set_byte(&m, ch)
		return m, true
	}
	return {}, false
}

parse_char_class_mask :: proc(pat: string, start_idx: int) -> (m: [4]u64, next_idx: int, ok: bool) {
	i := start_idx + 1 // skip '['
	if i >= len(pat) do return {}, 0, false
	neg := false
	if pat[i] == '^' {
		neg = true
		i += 1
	}
	first_in_class := true
	for i < len(pat) {
		if pat[i] == ']' && !first_in_class {
			if neg do m = mask_invert_ascii(m)
			return m, i + 1, true
		}
		first_in_class = false

		lo: u8
		is_class_esc := false
		if pat[i] == '\\' {
			if i + 1 >= len(pat) do return {}, 0, false
			esc_c := pat[i + 1]
			if esc_c == 'd' || esc_c == 'D' || esc_c == 'w' || esc_c == 'W' || esc_c == 's' || esc_c == 'S' {
				em, eok := build_escape_mask(esc_c)
				if !eok do return {}, 0, false
				m = mask_or(m, em)
				i += 2
				is_class_esc = true
			} else {
				em, eok := build_escape_mask(esc_c)
				if !eok do return {}, 0, false
				// Single escaped literal byte inside `[...]`
				switch esc_c {
				case 'n': lo = '\n'
				case 'r': lo = '\r'
				case 't': lo = '\t'
				case:     lo = esc_c
				}
				_ = em
				i += 2
			}
		} else {
			if pat[i] >= 0x80 do return {}, 0, false
			lo = pat[i]
			i += 1
		}

		if !is_class_esc {
			if i + 1 < len(pat) && pat[i] == '-' && pat[i + 1] != ']' {
				i += 1 // skip '-'
				hi: u8
				if pat[i] == '\\' {
					if i + 1 >= len(pat) do return {}, 0, false
					esc_h := pat[i + 1]
					switch esc_h {
					case 'n': hi = '\n'
					case 'r': hi = '\r'
					case 't': hi = '\t'
					case:
						if _, eok := build_escape_mask(esc_h); !eok do return {}, 0, false
						hi = esc_h
					}
					i += 2
				} else {
					if pat[i] >= 0x80 do return {}, 0, false
					hi = pat[i]
					i += 1
				}
				if hi < lo do return {}, 0, false
				for c in lo ..= hi {
					mask_set_byte(&m, c)
				}
			} else {
				mask_set_byte(&m, lo)
			}
		}
	}
	return {}, 0, false
}

parse_single_sub_atom :: proc(pat: string, idx: int) -> (sa: heap.FastRegexSubAtom, next_idx: int, ok: bool) {
	if idx >= len(pat) do return {}, 0, false
	i := idx
	ch := pat[i]
	if ch >= 0x80 do return {}, 0, false

	switch ch {
	case '(', ')', '|', '^', '$', '*', '+', '?', '{', '}':
		return {}, 0, false
	case '.':
		sa.mask = [4]u64{~u64(0), ~u64(0), 0, 0}
		mask_clear_byte(&sa.mask, '\n')
		i += 1
	case '[':
		cm, ni, cok := parse_char_class_mask(pat, i)
		if !cok do return {}, 0, false
		sa.mask = cm
		i = ni
	case '\\':
		if i + 1 >= len(pat) do return {}, 0, false
		em, eok := build_escape_mask(pat[i + 1])
		if !eok do return {}, 0, false
		sa.mask = em
		i += 2
	case:
		mask_set_byte(&sa.mask, ch)
		i += 1
	}

	sa.min_rep = 1
	sa.max_rep = 1
	sa.max_unb = false
	if i < len(pat) {
		switch pat[i] {
		case '*':
			sa.min_rep = 0
			sa.max_rep = 0
			sa.max_unb = true
			i += 1
		case '+':
			sa.min_rep = 1
			sa.max_rep = 1
			sa.max_unb = true
			i += 1
		case '?':
			sa.min_rep = 0
			sa.max_rep = 1
			sa.max_unb = false
			i += 1
		case '{':
			return {}, 0, false
		}
		// Reject lazy/possessive quantifiers (`*?`, `+?`, `??`)
		if i < len(pat) && (pat[i] == '?' || pat[i] == '+' || pat[i] == '*') {
			return {}, 0, false
		}
	}
	return sa, i, true
}

verify_sub_atoms_disjoint :: proc(subs: []heap.FastRegexSubAtom) -> bool {
	for idx in 0 ..< len(subs) {
		a := subs[idx]
		is_quant := a.max_unb || a.min_rep != a.max_rep
		if !is_quant || idx == len(subs) - 1 {
			continue
		}
		next_mask := [4]u64{}
		found_required := false
		for j in idx + 1 ..< len(subs) {
			next_mask = mask_or(next_mask, subs[j].mask)
			if subs[j].min_rep > 0 {
				found_required = true
				break
			}
		}
		if !found_required || mask_overlaps(a.mask, next_mask) {
			return false
		}
	}
	return true
}

parse_alt_branch :: proc(sub_pat: string, out: ^[4]heap.FastRegexSubAtom) -> (u8, bool) {
	i := 0
	cnt: u8 = 0
	for i < len(sub_pat) {
		if cnt >= 4 do return 0, false
		sa, ni, ok := parse_single_sub_atom(sub_pat, i)
		if !ok do return 0, false
		out[cnt] = sa
		cnt += 1
		i = ni
	}
	if cnt == 0 || !verify_sub_atoms_disjoint(out[:cnt]) {
		return 0, false
	}
	return cnt, true
}

atom_first_mask :: proc(a: heap.FastRegexAtom) -> (m: [4]u64, nullable: bool) {
	if !a.is_alt2 {
		return a.mask, a.min_rep == 0
	}
	na := true
	for i in 0 ..< int(a.alt_a_len) {
		m = mask_or(m, a.alt_a[i].mask)
		if a.alt_a[i].min_rep > 0 {
			na = false
			break
		}
	}
	nb := true
	for i in 0 ..< int(a.alt_b_len) {
		m = mask_or(m, a.alt_b[i].mask)
		if a.alt_b[i].min_rep > 0 {
			nb = false
			break
		}
	}
	return m, na || nb
}

is_dot_star_atom :: proc(a: heap.FastRegexAtom) -> bool {
	if a.is_alt2 || a.min_rep != 0 || !a.max_unb do return false
	dot_m := [4]u64{~u64(0), ~u64(0), 0, 0}
	mask_clear_byte(&dot_m, '\n')
	return a.mask == dot_m
}

try_compile_fast_regex :: proc(pattern: string, flags: regex.Flags) -> (fr: heap.FastRegex) {
	if flags != {} || len(pattern) == 0 {
		return {}
	}
	for idx in 0 ..< len(pattern) {
		if pattern[idx] >= 0x80 do return {}
	}

	i := 0
	end := len(pattern)
	if pattern[0] == '^' {
		fr.anchored_start = true
		i = 1
	}
	// Check unescaped trailing `$`
	if end > i && pattern[end - 1] == '$' {
		bs := 0
		for k := end - 2; k >= i && pattern[k] == '\\'; k -= 1 {
			bs += 1
		}
		if (bs & 1) == 0 {
			fr.anchored_end = true
			end -= 1
		}
	}

	next_grp: u8 = 0
	active_grp: u8 = 0
	pending_open_grp: u8 = 0

	for i < end {
		if pattern[i] == '(' {
			if active_grp != 0 do return {} // nested groups -> fallback to NFA
			if i + 2 < end && pattern[i + 1] == '?' {
				return {} // `(?:...)` / lookaround -> fallback to NFA
			}
			if next_grp >= 9 do return {}
			next_grp += 1

			// Scan forward to matching `)` to check for top-level `|` inside this group
			close_pos := -1
			pipe_pos := -1
			more_pipes := false
			k := i + 1
			in_cls := false
			for k < end {
				c := pattern[k]
				if c == '\\' {
					k += 2
					continue
				}
				if in_cls {
					if c == ']' do in_cls = false
					k += 1
					continue
				}
				if c == '[' {
					in_cls = true
					k += 1
					continue
				}
				if c == '(' do return {} // nested group
				if c == '|' {
					if pipe_pos < 0 {
						pipe_pos = k
					} else {
						more_pipes = true
					}
				} else if c == ')' {
					close_pos = k
					break
				}
				k += 1
			}
			if close_pos < 0 || more_pipes do return {}
			// Reject quantified capture groups `(...)+` / `(...)*` / `(...)?`
			if close_pos + 1 < end && (pattern[close_pos + 1] == '*' || pattern[close_pos + 1] == '+' || pattern[close_pos + 1] == '?' || pattern[close_pos + 1] == '{') {
				return {}
			}

			if pipe_pos >= 0 {
				if fr.num_atoms >= 16 do return {}
				var_atom := heap.FastRegexAtom{is_alt2 = true, alt_grp = next_grp}
				al, ok_a := parse_alt_branch(pattern[i + 1 : pipe_pos], &var_atom.alt_a)
				bl, ok_b := parse_alt_branch(pattern[pipe_pos + 1 : close_pos], &var_atom.alt_b)
				if !ok_a || !ok_b do return {}
				var_atom.alt_a_len = al
				var_atom.alt_b_len = bl
				// Only allow `(A|B)` as the final atom of the pattern so branch choice never needs outer backtracking!
				if close_pos + 1 != end do return {}
				fr.atoms[fr.num_atoms] = var_atom
				fr.num_atoms += 1
				i = close_pos + 1
				continue
			}

			if close_pos == i + 1 do return {} // empty `()`
			active_grp = next_grp
			pending_open_grp = next_grp
			i += 1
			continue
		}

		if pattern[i] == ')' {
			if active_grp == 0 || pending_open_grp != 0 || fr.num_atoms == 0 {
				return {}
			}
			if fr.atoms[fr.num_atoms - 1].close_grp != 0 {
				return {}
			}
			fr.atoms[fr.num_atoms - 1].close_grp = active_grp
			active_grp = 0
			i += 1
			continue
		}

		if pattern[i] == '|' || pattern[i] == '^' || pattern[i] == '$' {
			return {}
		}

		if fr.num_atoms >= 16 do return {}
		sa, ni, ok_sa := parse_single_sub_atom(pattern[:end], i)
		if !ok_sa do return {}
		fr.atoms[fr.num_atoms] = heap.FastRegexAtom{
			mask     = sa.mask,
			min_rep  = sa.min_rep,
			max_unb  = sa.max_unb,
			max_rep  = sa.max_rep,
			open_grp = pending_open_grp,
		}
		pending_open_grp = 0
		fr.num_atoms += 1
		i = ni
	}

	if active_grp != 0 || pending_open_grp != 0 || fr.num_atoms == 0 {
		return {}
	}

	// Verify LL(1) disjointness across all quantified atoms!
	n_atoms := int(fr.num_atoms)
	for idx in 0 ..< n_atoms {
		a := fr.atoms[idx]
		if a.is_alt2 {
			if idx != n_atoms - 1 do return {}
			continue
		}
		is_quant := a.max_unb || a.min_rep != a.max_rep
		if !is_quant || idx == n_atoms - 1 {
			continue
		}
		// Special safe pattern: `\s*(.*)$` where `(.*)` is the final atom
		if idx == n_atoms - 2 && is_dot_star_atom(fr.atoms[n_atoms - 1]) {
			// Safe ONLY when `a.mask` cannot swallow `\n` before `$` (or non-`\n` whitespace);
			// if `s` has no `\n` (checked at match time for `dot_star`), `\s*` + `(.*)` is 100% exact!
			continue
		}
		next_mask := [4]u64{}
		found_required := false
		for j in idx + 1 ..< n_atoms {
			fm, nullable := atom_first_mask(fr.atoms[j])
			next_mask = mask_or(next_mask, fm)
			if !nullable {
				found_required = true
				break
			}
		}
		if !found_required || mask_overlaps(a.mask, next_mask) {
			return {}
		}
	}

	// Precompute fast first-byte filter when pattern is not completely nullable
	first_m := [4]u64{}
	all_nullable := true
	for idx in 0 ..< n_atoms {
		fm, nullable := atom_first_mask(fr.atoms[idx])
		first_m = mask_or(first_m, fm)
		if !nullable {
			all_nullable = false
			break
		}
	}
	if !all_nullable {
		fr.has_first_mask = true
		fr.first_mask = first_m
	}
	fr.num_groups = next_grp
	fr.valid = true
	return fr
}

is_pure_ascii_no_newline :: #force_inline proc(s: string) -> (ascii: bool, has_nl: bool) {
	for i in 0 ..< len(s) {
		b := s[i]
		if b >= 0x80 do return false, false
		if b == '\n' do has_nl = true
	}
	return true, has_nl
}

match_sub_branch :: #force_inline proc(subs: []heap.FastRegexSubAtom, s: string, start_pos: int, anchored_end: bool) -> (int, bool) {
	pos := start_pos
	slen := len(s)
	for sa in subs {
		if sa.max_unb {
			cnt := 0
			for pos < slen && mask_test_byte(sa.mask, s[pos]) {
				pos += 1
				cnt += 1
			}
			if cnt < int(sa.min_rep) do return 0, false
		} else if sa.min_rep == 1 && sa.max_rep == 1 {
			if pos >= slen || !mask_test_byte(sa.mask, s[pos]) do return 0, false
			pos += 1
		} else {
			if pos < slen && mask_test_byte(sa.mask, s[pos]) {
				pos += 1
			} else if sa.min_rep > 0 {
				return 0, false
			}
		}
	}
	if anchored_end && pos != slen {
		return 0, false
	}
	return pos, true
}

fast_regex_match_at :: proc(fr: ^heap.FastRegex, s: string, start_pos: int, out_pos: ^[10][2]int) -> (end_pos: int, ok: bool) {
	pos := start_pos
	slen := len(s)
	n_atoms := int(fr.num_atoms)
	for idx in 0 ..< n_atoms {
		a := &fr.atoms[idx]
		if a.open_grp > 0 {
			out_pos[a.open_grp][0] = pos
		}
		if a.is_alt2 {
			if end_a, ok_a := match_sub_branch(a.alt_a[:a.alt_a_len], s, pos, fr.anchored_end); ok_a {
				if a.alt_grp > 0 {
					out_pos[a.alt_grp] = [2]int{pos, end_a}
				}
				pos = end_a
			} else if end_b, ok_b := match_sub_branch(a.alt_b[:a.alt_b_len], s, pos, fr.anchored_end); ok_b {
				if a.alt_grp > 0 {
					out_pos[a.alt_grp] = [2]int{pos, end_b}
				}
				pos = end_b
			} else {
				return 0, false
			}
			continue
		}

		if a.max_unb {
			cnt := 0
			for pos < slen && mask_test_byte(a.mask, s[pos]) {
				pos += 1
				cnt += 1
			}
			if cnt < int(a.min_rep) do return 0, false
		} else if a.min_rep == 1 && a.max_rep == 1 {
			if pos >= slen || !mask_test_byte(a.mask, s[pos]) do return 0, false
			pos += 1
		} else {
			if pos < slen && mask_test_byte(a.mask, s[pos]) {
				pos += 1
			} else if a.min_rep > 0 {
				return 0, false
			}
		}

		if a.close_grp > 0 {
			out_pos[a.close_grp][1] = pos
		}
	}
	if fr.anchored_end && pos != slen {
		return 0, false
	}
	out_pos[0] = [2]int{start_pos, pos}
	return pos, true
}

fast_regex_find_first :: proc(fr: ^heap.FastRegex, s: string, out_pos: ^[10][2]int) -> bool {
	if fr.anchored_start {
		if fr.has_first_mask && len(s) > 0 && !mask_test_byte(fr.first_mask, s[0]) {
			return false
		}
		_, ok := fast_regex_match_at(fr, s, 0, out_pos)
		return ok
	}
	slen := len(s)
	has_fm := fr.has_first_mask
	fm := fr.first_mask
	for start := 0; start <= slen; start += 1 {
		if has_fm {
			if start >= slen do break
			if !mask_test_byte(fm, s[start]) do continue
		}
		if _, ok := fast_regex_match_at(fr, s, start, out_pos); ok {
			return true
		}
	}
	return false
}
