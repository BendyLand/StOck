package vm

import "core:fmt"
import "core:mem"
import "core:strconv"
import "core:strings"

import "../heap"
import "../types"
import "../utils"

// ============================================================================
// Built-in `Args` / `Cli` Module (`std.cli`)
// Declarative CLI Specification Builder (`CliSpec`) & Argument Parser (`ParsedArgs`)
// ============================================================================

is_cli_module_tag :: proc(tag: string) -> bool {
	return tag == "Args#Module" || tag == "Cli#Module"
}

// `CliSpec` stores its declarative schema inside a GC-traced, comptime-serializable `^heap.Struct`:
//   name:            String
//   description:     String
//   version:         String
//   items:           List[(kind, name, short, help, defaultOpt, required)]
//     where kind in {"flag", "string", "int", "double", "multi", "pos", "rest"}
//   subcommands:     List[CliSpec]

alloc_cli_spec_struct :: proc(
	vm: ^VM,
	name: string,
	description: string,
	version: string,
	items_list: types.Data,
	subs_list: types.Data,
	allocator: mem.Allocator,
	aliases_list: types.Data = {},
) -> types.Data {
	eff_aliases := aliases_list
	if eff_aliases.kind == nil {
		eff_aliases = make_list_from_slice(vm, nil)
	}
	st := alloc_struct_raw(vm, "CliSpec")
	st.has_refs = true
	st.inline[0] = {"$fields", types.Data{kind = string, value = "name,description,version"}}
	st.inline[1] = {"name", types.Data{kind = string, value = strings.clone(name, allocator)}}
	st.inline[2] = {"description", types.Data{kind = string, value = strings.clone(description, allocator)}}
	st.inline[3] = {"version", types.Data{kind = string, value = strings.clone(version, allocator)}}
	st.inline[4] = {"items", items_list}
	st.inline[5] = {"subcommands", subs_list}
	st.inline[6] = {"aliasNames", eff_aliases}
	st.count = 7
	id := alloc_heap_obj(vm, st)
	return types.data(types.ref(id), nil)
}

extract_cli_spec_aliases :: proc(vm: ^VM, st: ^heap.Struct, allocator: mem.Allocator) -> []string {
	ad, ok := heap.struct_get(st, "aliasNames")
	if !ok do return nil
	return extract_string_slice_from_seq(vm, ad, allocator)
}

make_cli_item_entry :: proc(
	vm: ^VM,
	kind: string,
	name: string,
	short: string,
	help: string,
	default_opt: types.Data,
	required: bool,
	allocator: mem.Allocator,
) -> types.Data {
	fields := make([]types.Data, 6)
	fields[0] = types.Data{kind = string, value = strings.clone(kind, allocator)}
	fields[1] = types.Data{kind = string, value = strings.clone(name, allocator)}
	fields[2] = types.Data{kind = string, value = strings.clone(short, allocator)}
	fields[3] = types.Data{kind = string, value = strings.clone(help, allocator)}
	fields[4] = default_opt
	fields[5] = types.data(required, nil)
	v := new(heap.Variant)
	v.tag = "$Tuple"
	v.fields = fields
	v.owns_fields = true
	id := alloc_heap_obj(vm, v)
	return types.data(types.ref(id), nil)
}

CliItemDef :: struct {
	kind:        string,
	name:        string,
	short:       string,
	help:        string,
	default_val: string,
	has_default: bool,
	required:    bool,
}

extract_cli_spec_defs :: proc(
	vm: ^VM,
	st: ^heap.Struct,
	allocator: mem.Allocator,
) -> (name: string, desc: string, ver: string, items: []CliItemDef, subs: []^heap.Struct) {
	if nd, ok := heap.struct_get(st, "name"); ok do name = utils.to_string(nd.value)
	if dd, ok := heap.struct_get(st, "description"); ok do desc = utils.to_string(dd.value)
	if vd, ok := heap.struct_get(st, "version"); ok do ver = utils.to_string(vd.value)

	if id, ok := heap.struct_get(st, "items"); ok {
		raw_items := extract_seq_slice(vm, id, allocator)
		out_items := make([dynamic]CliItemDef, 0, len(raw_items), allocator)
		for ri in raw_items {
			if ri.kind == types.ref {
				if tv, is_v := heap_at(vm, i64(ri.value.(types.ref))).(^heap.Variant); is_v && len(tv.fields) == 6 {
					def := CliItemDef{
						kind     = utils.to_string(tv.fields[0].value),
						name     = utils.to_string(tv.fields[1].value),
						short    = utils.to_string(tv.fields[2].value),
						help     = utils.to_string(tv.fields[3].value),
						required = utils.to_bool(tv.fields[5].value),
					}
					if is_opt, is_some, pay := inspect_option_data(vm, tv.fields[4]); is_opt && is_some {
						def.has_default = true
						def.default_val = pay.value.(string) if pay.kind == string else format_data(vm, pay, allocator)
					}
					append(&out_items, def)
				}
			}
		}
		items = out_items[:]
	}

	if sd, ok := heap.struct_get(st, "subcommands"); ok {
		raw_subs := extract_seq_slice(vm, sd, allocator)
		out_subs := make([dynamic]^heap.Struct, 0, len(raw_subs), allocator)
		for rs in raw_subs {
			if rs.kind == types.ref {
				if sub_st, is_st := heap_at(vm, i64(rs.value.(types.ref))).(^heap.Struct); is_st && sub_st.type_name == "CliSpec" {
					append(&out_subs, sub_st)
				}
			}
		}
		subs = out_subs[:]
	}
	return
}

strip_leading_dashes :: proc(s: string) -> string {
	i := 0
	for i < len(s) && s[i] == '-' do i += 1
	return s[i:]
}

format_cli_help_text :: proc(vm: ^VM, st: ^heap.Struct, allocator: mem.Allocator) -> string {
	name, desc, ver, items, subs := extract_cli_spec_defs(vm, st, allocator)
	b := strings.builder_make(allocator)

	if len(ver) > 0 {
		fmt.sbprintf(&b, "%s %s\n", name, ver)
	}
	if len(desc) > 0 {
		fmt.sbprintf(&b, "%s\n\n", desc)
	}

	fmt.sbprintf(&b, "Usage: %s", name)
	has_opts := false
	for it in items {
		if it.kind != "pos" && it.kind != "rest" {
			has_opts = true
			break
		}
	}
	if has_opts || true {
		strings.write_string(&b, " [OPTIONS]")
	}
	if len(subs) > 0 {
		strings.write_string(&b, " <COMMAND>")
	}
	for it in items {
		if it.kind == "pos" {
			if it.required {
				fmt.sbprintf(&b, " <%s>", it.name)
			} else {
				fmt.sbprintf(&b, " [%s]", it.name)
			}
		} else if it.kind == "rest" {
			fmt.sbprintf(&b, " [%s...]", it.name)
		}
	}
	strings.write_byte(&b, '\n')

	// Arguments section
	has_pos := false
	for it in items {
		if it.kind == "pos" || it.kind == "rest" {
			has_pos = true
			break
		}
	}
	if has_pos {
		strings.write_string(&b, "\nArguments:\n")
		for it in items {
			if it.kind != "pos" && it.kind != "rest" do continue
			lbl := fmt.aprintf("<%s>", it.name, allocator = allocator) if (it.kind == "pos" && it.required) else fmt.aprintf("[%s%s]", it.name, "..." if it.kind == "rest" else "", allocator = allocator)
			fmt.sbprintf(&b, "  %-22s %s\n", lbl, it.help)
		}
	}

	// Subcommands section
	if len(subs) > 0 {
		strings.write_string(&b, "\nCommands:\n")
		for sub in subs {
			sname, sdesc, _, _, _ := extract_cli_spec_defs(vm, sub, allocator)
			saliases := extract_cli_spec_aliases(vm, sub, allocator)
			cmd_lbl := sname
			if len(saliases) > 0 {
				cmd_lbl = fmt.aprintf("%s (%s)", sname, strings.join(saliases, ", ", allocator), allocator = allocator)
			}
			fmt.sbprintf(&b, "  %-22s %s\n", cmd_lbl, sdesc)
		}
	}

	// Options section
	strings.write_string(&b, "\nOptions:\n")
	for it in items {
		if it.kind == "pos" || it.kind == "rest" do continue
		left_b := strings.builder_make(allocator)
		if len(it.short) > 0 {
			fmt.sbprintf(&left_b, "-%s, ", strip_leading_dashes(it.short))
		} else {
			strings.write_string(&left_b, "    ")
		}
		fmt.sbprintf(&left_b, "--%s", strip_leading_dashes(it.name))
		if it.kind != "flag" {
			val_tag := "VAL"
			if it.kind == "int" do val_tag = "INT"
			else if it.kind == "double" do val_tag = "NUM"
			fmt.sbprintf(&left_b, " <%s>", val_tag)
		}
		left_s := strings.to_string(left_b)

		right_b := strings.builder_make(allocator)
		strings.write_string(&right_b, it.help)
		if it.required {
			strings.write_string(&right_b, " (required)")
		} else if it.has_default {
			fmt.sbprintf(&right_b, " [default: %s]", it.default_val)
		}
		fmt.sbprintf(&b, "  %-26s %s\n", left_s, strings.to_string(right_b))
	}
	fmt.sbprintf(&b, "  %-26s %s\n", "-h, --help", "Show this help message")
	if len(ver) > 0 {
		fmt.sbprintf(&b, "  %-26s %s\n", "-V, --version", "Show version information")
	}

	return strings.to_string(b)
}

alloc_parsed_args_struct :: proc(
	vm: ^VM,
	flags_map: types.Data,
	opts_map: types.Data,
	multi_map: types.Data,
	pos_list: types.Data,
	subcmd_opt: types.Data,
	subargs_opt: types.Data,
	help_req: bool,
	ver_req: bool,
	help_text: string,
	version_text: string,
	allocator: mem.Allocator,
) -> types.Data {
	st := alloc_struct_raw(vm, "ParsedArgs")
	st.has_refs = true
	st.inline[0] = {"$fields", types.Data{kind = string, value = "positionals,subcommand,helpRequested,versionRequested"}}
	st.inline[1] = {"positionals", pos_list}
	st.inline[2] = {"subcommand", subcmd_opt}
	st.inline[3] = {"subArgs", subargs_opt}
	st.inline[4] = {"helpRequested", types.data(help_req, nil)}
	st.inline[5] = {"versionRequested", types.data(ver_req, nil)}
	st.inline[6] = {"helpText", types.Data{kind = string, value = strings.clone(help_text, allocator)}}
	st.inline[7] = {"versionText", types.Data{kind = string, value = strings.clone(version_text, allocator)}}
	st.inline[8] = {"flags", flags_map}
	st.inline[9] = {"options", opts_map}
	st.inline[10] = {"multiOptions", multi_map}
	st.count = 11
	id := alloc_heap_obj(vm, st)
	return types.data(types.ref(id), nil)
}

parse_cli_with_spec :: proc(
	vm: ^VM,
	spec_st: ^heap.Struct,
	raw_args: []string,
	allocator: mem.Allocator,
) -> (types.Data, string, bool) {
	rm := gc_mark_root_point(vm)
	defer gc_restore_roots(vm, rm)

	_, _, ver, items, subs := extract_cli_spec_defs(vm, spec_st, allocator)
	help_txt := format_cli_help_text(vm, spec_st, allocator)

	by_long := make(map[string]CliItemDef, allocator = allocator)
	by_short := make(map[string]CliItemDef, allocator = allocator)
	pos_defs := make([dynamic]CliItemDef, 0, 4, allocator)
	has_rest := false

	for it in items {
		if it.kind == "pos" {
			append(&pos_defs, it)
		} else if it.kind == "rest" {
			has_rest = true
		} else {
			lname := strip_leading_dashes(it.name)
			it_norm := it
			it_norm.name = lname
			by_long[lname] = it_norm
			if len(it.short) > 0 {
				by_short[strip_leading_dashes(it.short)] = it_norm
			}
		}
	}

	sub_by_name := make(map[string]^heap.Struct, allocator = allocator)
	sub_names_list := make([dynamic]string, 0, len(subs), allocator)
	for sub in subs {
		sname, _, _, _, _ := extract_cli_spec_defs(vm, sub, allocator)
		sub_by_name[sname] = sub
		append(&sub_names_list, sname)
		for al in extract_cli_spec_aliases(vm, sub, allocator) {
			if len(al) > 0 {
				sub_by_name[al] = sub
			}
		}
	}

	flags_m, flags_ref := alloc_map_obj(vm, false)
	gc_push_root(vm, flags_ref)
	opts_m, opts_ref := alloc_map_obj(vm, false)
	gc_push_root(vm, opts_ref)
	multi_acc := make(map[string][dynamic]types.Data, allocator = allocator)

	// Seed defaults
	for it in items {
		lname := strip_leading_dashes(it.name)
		if it.kind == "flag" {
			_, _ = map_put_internal(vm, flags_m, types.Data{kind = string, value = lname}, types.data(false, nil))
		} else if it.kind != "pos" && it.kind != "rest" && it.has_default {
			_, _ = map_put_internal(vm, opts_m, types.Data{kind = string, value = lname}, types.Data{kind = string, value = it.default_val})
		}
	}

	pos_vals := make([dynamic]types.Data, 0, len(raw_args), allocator)
	seen_opts := make(map[string]bool, allocator = allocator)
	help_req := false
	ver_req := false
	subcmd_opt := alloc_none_variant(vm)
	subargs_opt := alloc_none_variant(vm)
	after_dd := false

	record_opt_val :: proc(
		vm: ^VM,
		def: CliItemDef,
		val_str: string,
		opts_m: ^heap.Map,
		multi_acc: ^map[string][dynamic]types.Data,
		seen_opts: ^map[string]bool,
		allocator: mem.Allocator,
	) -> (string, bool) {
		if def.kind == "int" {
			if _, ok_i := strconv.parse_i64_of_base(strings.trim_space(val_str), 10); !ok_i {
				return fmt.aprintf("Option '--%s' expected an integer, got '%s'", def.name, val_str, allocator = allocator), false
			}
		} else if def.kind == "double" {
			if _, ok_f := strconv.parse_f64(strings.trim_space(val_str)); !ok_f {
				return fmt.aprintf("Option '--%s' expected a number, got '%s'", def.name, val_str, allocator = allocator), false
			}
		}
		vdata := types.Data{kind = string, value = strings.clone(val_str, allocator)}
		_, _ = map_put_internal(vm, opts_m, types.Data{kind = string, value = def.name}, vdata)
		arr, has_a := multi_acc[def.name]
		if !has_a {
			arr = make([dynamic]types.Data, 0, 4, allocator)
		}
		append(&arr, vdata)
		multi_acc[def.name] = arr
		seen_opts[def.name] = true
		return "", true
	}

	i := 0
	for i < len(raw_args) {
		tok := raw_args[i]
		i += 1
		if after_dd {
			append(&pos_vals, types.Data{kind = string, value = strings.clone(tok, allocator)})
			continue
		}
		if tok == "--" {
			after_dd = true
			continue
		}
		if tok == "-h" || tok == "--help" {
			help_req = true
			continue
		}
		if len(ver) > 0 && (tok == "-V" || tok == "--version") {
			ver_req = true
			continue
		}

		// Long flag/option: `--key`, `--no-key`, `--key=val`
		if strings.has_prefix(tok, "--") && len(tok) > 2 {
			body := tok[2:]
			if eq := strings.index_byte(body, '='); eq > 0 {
				k := body[:eq]
				v := body[eq + 1:]
				def, found := by_long[k]
				if !found {
					return types.Data{}, fmt.aprintf("Unknown option '--%s'", k, allocator = allocator), false
				}
				if def.kind == "flag" {
					bv := v == "true" || v == "1" || v == "yes"
					if !bv && v != "false" && v != "0" && v != "no" {
						return types.Data{}, fmt.aprintf("Flag '--%s' does not take value '%s'", k, v, allocator = allocator), false
					}
					_, _ = map_put_internal(vm, flags_m, types.Data{kind = string, value = def.name}, types.data(bv, nil))
					continue
				}
				if err_m, ok_r := record_opt_val(vm, def, v, opts_m, &multi_acc, &seen_opts, allocator); !ok_r {
					return types.Data{}, err_m, false
				}
				continue
			}

			if strings.has_prefix(body, "no-") {
				if fdef, has_f := by_long[body[3:]]; has_f && fdef.kind == "flag" {
					_, _ = map_put_internal(vm, flags_m, types.Data{kind = string, value = fdef.name}, types.data(false, nil))
					continue
				}
			}

			def, found := by_long[body]
			if !found {
				return types.Data{}, fmt.aprintf("Unknown option '--%s'", body, allocator = allocator), false
			}
			if def.kind == "flag" {
				_, _ = map_put_internal(vm, flags_m, types.Data{kind = string, value = def.name}, types.data(true, nil))
				continue
			}
			if i >= len(raw_args) {
				return types.Data{}, fmt.aprintf("Option '--%s' requires a value", def.name, allocator = allocator), false
			}
			v := raw_args[i]
			i += 1
			if err_m, ok_r := record_opt_val(vm, def, v, opts_m, &multi_acc, &seen_opts, allocator); !ok_r {
				return types.Data{}, err_m, false
			}
			continue
		}

		// Short flag(s) / option: `-v`, `-abc`, `-p 8080`, `-p=8080`
		if len(tok) >= 2 && tok[0] == '-' && (tok[1] < '0' || tok[1] > '9') {
			body := tok[1:]
			if eq := strings.index_byte(body, '='); eq > 0 {
				sk := body[:eq]
				v := body[eq + 1:]
				def, found := by_short[sk]
				if !found {
					return types.Data{}, fmt.aprintf("Unknown short option '-%s'", sk, allocator = allocator), false
				}
				if def.kind == "flag" {
					return types.Data{}, fmt.aprintf("Flag '-%s' does not take a value", sk, allocator = allocator), false
				}
				if err_m, ok_r := record_opt_val(vm, def, v, opts_m, &multi_acc, &seen_opts, allocator); !ok_r {
					return types.Data{}, err_m, false
				}
				continue
			}

			if def, found_exact := by_short[body]; found_exact {
				if def.kind == "flag" {
					_, _ = map_put_internal(vm, flags_m, types.Data{kind = string, value = def.name}, types.data(true, nil))
				} else {
					if i >= len(raw_args) {
						return types.Data{}, fmt.aprintf("Option '-%s' ('--%s') requires a value", body, def.name, allocator = allocator), false
					}
					v := raw_args[i]
					i += 1
					if err_m, ok_r := record_opt_val(vm, def, v, opts_m, &multi_acc, &seen_opts, allocator); !ok_r {
						return types.Data{}, err_m, false
					}
				}
				continue
			}

			// Combined short flag cluster `-abc` (with optional trailing value on final value-taking short option `-abp 8080` / `-p8080`)
			si := 0
			for si < len(body) {
				ch_s := body[si : si + 1]
				if ch_s == "h" {
					help_req = true
					si += 1
					continue
				}
				def, found_c := by_short[ch_s]
				if !found_c {
					return types.Data{}, fmt.aprintf("Unknown short option '-%s'", ch_s, allocator = allocator), false
				}
				if def.kind == "flag" {
					_, _ = map_put_internal(vm, flags_m, types.Data{kind = string, value = def.name}, types.data(true, nil))
					si += 1
					continue
				}
				// Value-taking short option consumes remainder of `body` if non-empty (`-p8080`), else next argv token!
				val_part := ""
				if si + 1 < len(body) {
					val_part = body[si + 1:]
				} else {
					if i >= len(raw_args) {
						return types.Data{}, fmt.aprintf("Option '-%s' ('--%s') requires a value", ch_s, def.name, allocator = allocator), false
					}
					val_part = raw_args[i]
					i += 1
				}
				if err_m, ok_r := record_opt_val(vm, def, val_part, opts_m, &multi_acc, &seen_opts, allocator); !ok_r {
					return types.Data{}, err_m, false
				}
				break
			}
			continue
		}

		// Subcommand dispatch if first positional matches a registered subcommand (or alias)!
		if len(pos_vals) == 0 {
			if sub_spec, is_sub := sub_by_name[tok]; is_sub {
				canon_sname, _, _, _, _ := extract_cli_spec_defs(vm, sub_spec, allocator)
				sub_parsed, sub_err, ok_sub := parse_cli_with_spec(vm, sub_spec, raw_args[i:], allocator)
				if !ok_sub {
					return types.Data{}, sub_err, false
				}
				gc_push_root(vm, sub_parsed)
				subcmd_opt = alloc_some_variant(vm, types.Data{kind = string, value = strings.clone(canon_sname, allocator)})
				subargs_opt = alloc_some_variant(vm, sub_parsed)
				// Propagate `--help` from subcommand if requested
				if sub_st, ok_sst := heap_at(vm, i64(sub_parsed.value.(types.ref))).(^heap.Struct); ok_sst {
					if hd, ok_hd := heap.struct_get(sub_st, "helpRequested"); ok_hd && utils.to_bool(hd.value) {
						help_req = true
						if ht, ok_ht := heap.struct_get(sub_st, "helpText"); ok_ht {
							help_txt = utils.to_string(ht.value)
						}
					}
				}
				break
			}
			if len(subs) > 0 && len(pos_defs) == 0 && !has_rest && !help_req && !ver_req {
				return types.Data{}, fmt.aprintf(
					"Unknown subcommand '%s' (expected one of: %s)",
					tok,
					strings.join(sub_names_list[:], ", ", allocator),
					allocator = allocator,
				), false
			}
		}

		append(&pos_vals, types.Data{kind = string, value = strings.clone(tok, allocator)})
	}

	// Validate required options & positionals ONLY when neither `--help` nor `--version` was requested
	if !help_req && !ver_req {
		for it in items {
			lname := strip_leading_dashes(it.name)
			if it.kind != "flag" && it.kind != "pos" && it.kind != "rest" && it.required && !seen_opts[lname] && !it.has_default {
				return types.Data{}, fmt.aprintf("Missing required option '--%s'", lname, allocator = allocator), false
			}
		}
		if _, is_some_sub, _ := inspect_option_data(vm, subcmd_opt); !is_some_sub {
			req_pos := 0
			for pd in pos_defs {
				if pd.required do req_pos += 1
			}
			if len(pos_vals) < req_pos {
				missing := pos_defs[len(pos_vals)].name
				return types.Data{}, fmt.aprintf("Missing required positional argument '<%s>'", missing, allocator = allocator), false
			}
			if !has_rest && len(pos_defs) > 0 && len(pos_vals) > len(pos_defs) {
				return types.Data{}, fmt.aprintf("Unexpected extra positional argument '%s'", utils.to_string(pos_vals[len(pos_defs)].value), allocator = allocator), false
			}
		}
	}

	multi_m, multi_ref := alloc_map_obj(vm, false, len(multi_acc))
	gc_push_root(vm, multi_ref)
	for mk, marr in multi_acc {
		lr := make_list_from_slice(vm, marr[:])
		gc_push_root(vm, lr)
		_, _ = map_put_internal(vm, multi_m, types.Data{kind = string, value = mk}, lr)
	}
	pos_list := make_list_from_slice(vm, pos_vals[:])
	gc_push_root(vm, pos_list)

	res := alloc_parsed_args_struct(
		vm,
		flags_ref,
		opts_ref,
		multi_ref,
		pos_list,
		subcmd_opt,
		subargs_opt,
		help_req,
		ver_req,
		help_txt,
		ver,
		allocator,
	)
	return res, "", true
}

// Zero-schema quick argument parser (`Args.parse(args)` / `Args.parseSimple(args)`)
parse_cli_schemaless :: proc(vm: ^VM, raw_args: []string, allocator: mem.Allocator) -> types.Data {
	rm := gc_mark_root_point(vm)
	defer gc_restore_roots(vm, rm)

	flags_m, flags_ref := alloc_map_obj(vm, false)
	gc_push_root(vm, flags_ref)
	opts_m, opts_ref := alloc_map_obj(vm, false)
	gc_push_root(vm, opts_ref)
	multi_acc := make(map[string][dynamic]types.Data, allocator = allocator)
	pos_vals := make([dynamic]types.Data, 0, len(raw_args), allocator)

	help_req := false
	ver_req := false
	after_dd := false

	put_opt :: proc(vm: ^VM, opts_m: ^heap.Map, multi_acc: ^map[string][dynamic]types.Data, k: string, v: string, allocator: mem.Allocator) {
		kc := strings.clone(k, allocator)
		vd := types.Data{kind = string, value = strings.clone(v, allocator)}
		_, _ = map_put_internal(vm, opts_m, types.Data{kind = string, value = kc}, vd)
		arr, ok := multi_acc[kc]
		if !ok do arr = make([dynamic]types.Data, 0, 2, allocator)
		append(&arr, vd)
		multi_acc[kc] = arr
	}

	i := 0
	for i < len(raw_args) {
		tok := raw_args[i]
		i += 1
		if after_dd {
			append(&pos_vals, types.Data{kind = string, value = strings.clone(tok, allocator)})
			continue
		}
		if tok == "--" {
			after_dd = true
			continue
		}
		if tok == "-h" || tok == "--help" {
			help_req = true
			_, _ = map_put_internal(vm, flags_m, types.Data{kind = string, value = "help"}, types.data(true, nil))
			continue
		}
		if tok == "-V" || tok == "--version" {
			ver_req = true
			_, _ = map_put_internal(vm, flags_m, types.Data{kind = string, value = "version"}, types.data(true, nil))
			continue
		}
		if strings.has_prefix(tok, "--") && len(tok) > 2 {
			body := tok[2:]
			if eq := strings.index_byte(body, '='); eq > 0 {
				put_opt(vm, opts_m, &multi_acc, body[:eq], body[eq + 1:], allocator)
			} else if strings.has_prefix(body, "no-") && len(body) > 3 {
				_, _ = map_put_internal(vm, flags_m, types.Data{kind = string, value = strings.clone(body[3:], allocator)}, types.data(false, nil))
			} else {
				_, _ = map_put_internal(vm, flags_m, types.Data{kind = string, value = strings.clone(body, allocator)}, types.data(true, nil))
				// In schemaless mode, if followed by a non-flag value, also record in `options` if user reads `.get(k)`?
				// Caution: doing so unconditionally would consume positional args after boolean flags like `--verbose input.txt`!
				// So schemaless mode cleanly treats `--k=v` / `-k=v` as options and `--flag` / `-f` as flags (use `Cli.spec` for space-separated `--key val`).
			}
			continue
		}
		if len(tok) >= 2 && tok[0] == '-' && (tok[1] < '0' || tok[1] > '9') {
			body := tok[1:]
			if eq := strings.index_byte(body, '='); eq > 0 {
				put_opt(vm, opts_m, &multi_acc, body[:eq], body[eq + 1:], allocator)
			} else {
				for ci in 0 ..< len(body) {
					ch_s := strings.clone(body[ci : ci + 1], allocator)
					_, _ = map_put_internal(vm, flags_m, types.Data{kind = string, value = ch_s}, types.data(true, nil))
				}
			}
			continue
		}
		append(&pos_vals, types.Data{kind = string, value = strings.clone(tok, allocator)})
	}

	multi_m, multi_ref := alloc_map_obj(vm, false, len(multi_acc))
	gc_push_root(vm, multi_ref)
	for mk, marr in multi_acc {
		lr := make_list_from_slice(vm, marr[:])
		gc_push_root(vm, lr)
		_, _ = map_put_internal(vm, multi_m, types.Data{kind = string, value = mk}, lr)
	}
	pos_list := make_list_from_slice(vm, pos_vals[:])
	gc_push_root(vm, pos_list)

	return alloc_parsed_args_struct(
		vm,
		flags_ref,
		opts_ref,
		multi_ref,
		pos_list,
		alloc_none_variant(vm),
		alloc_none_variant(vm),
		help_req,
		ver_req,
		"",
		"",
		allocator,
	)
}

extract_string_slice_from_seq :: proc(vm: ^VM, d: types.Data, allocator: mem.Allocator) -> []string {
	seq := extract_seq_slice(vm, d, allocator)
	out := make([]string, len(seq), allocator)
	for el, idx in seq {
		out[idx] = el.value.(string) if el.kind == string else format_data(vm, el, allocator)
	}
	return out
}

// ============================================================================
// Args#Module / Cli#Module, CliSpec, and ParsedArgs Dispatch
// ============================================================================

handle_cli_module_get_member :: proc(vm: ^VM, tag: string, member: string, allocator: mem.Allocator) -> bool {
	if member == "toString" {
		name := tag[:strings.index_byte(tag, '#')]
		push(vm, types.Data{kind = string, value = name})
		return false
	}
	if member == "parseSys" {
		if vm.comptime_mode {
			vm.comptime_aborted = true
			return false
		}
		push(vm, parse_cli_schemaless(vm, vm.program_args, allocator))
		return false
	}
	fmt.eprintfln("Unknown %s member '%s'", tag, member)
	vm_fatal_exit(vm)
}

handle_cli_module_invoke :: proc(
	vm: ^VM,
	tag: string,
	method_name: string,
	arity: int,
	allocator: mem.Allocator,
) -> bool {
	args_buf: [8]types.Data
	_, args := pop_call_args(vm, arity, &args_buf, allocator)

	if arity == 0 {
		return handle_cli_module_get_member(vm, tag, method_name, allocator)
	}
	if (method_name == "spec" || method_name == "app" || method_name == "command" || method_name == "apply" || method_name == "of") && (arity == 1 || arity == 2) {
		name := utils.to_string(args[0].value)
		desc := utils.to_string(args[1].value) if arity == 2 else ""
		empty_items := make_list_from_slice(vm, nil)
		empty_subs := make_list_from_slice(vm, nil)
		push(vm, alloc_cli_spec_struct(vm, name, desc, "", empty_items, empty_subs, allocator))
		return false
	}
	if (method_name == "parse" || method_name == "parseSimple") && arity == 1 {
		raw_args := extract_string_slice_from_seq(vm, args[0], allocator)
		push(vm, parse_cli_schemaless(vm, raw_args, allocator))
		return false
	}

	fmt.eprintfln("Unknown %s method: %s/%d", tag, method_name, arity)
	vm_fatal_exit(vm)
}

eval_cli_spec_property :: proc(vm: ^VM, st: ^heap.Struct, member: string, allocator: mem.Allocator) -> (types.Data, bool) {
	if member == "helpText" || member == "formatHelp" {
		return types.Data{kind = string, value = format_cli_help_text(vm, st, allocator)}, true
	}
	return types.Data{}, false
}

append_list_elem :: proc(vm: ^VM, list_ref: types.Data, item: types.Data, allocator: mem.Allocator) -> types.Data {
	prev := extract_seq_slice(vm, list_ref, allocator)
	out := make([]types.Data, len(prev) + 1, allocator)
	copy(out[:len(prev)], prev)
	out[len(prev)] = item
	return make_list_from_slice(vm, out)
}

handle_cli_spec_invoke :: proc(
	vm: ^VM,
	receiver: types.Data,
	st: ^heap.Struct,
	method_name: string,
	arity: int,
	allocator: mem.Allocator,
) -> (bool, bool) {
	args_buf: [8]types.Data
	_, args := pop_call_args(vm, arity, &args_buf, allocator)

	if arity == 0 {
		if method_name == "helpText" || method_name == "formatHelp" {
			push(vm, types.Data{kind = string, value = format_cli_help_text(vm, st, allocator)})
			return false, true
		}
		if method_name == "toString" {
			push(vm, types.Data{kind = string, value = format_data(vm, receiver, allocator)})
			return false, true
		}
		if method_name == "parseSys" {
			if vm.comptime_mode {
				vm.comptime_aborted = true
				return false, true
			}
			parsed, err_m, ok := parse_cli_with_spec(vm, st, vm.program_args, allocator)
			if !ok {
				push(vm, alloc_err_variant(vm, types.Data{kind = string, value = err_m}))
			} else {
				push(vm, alloc_ok_variant(vm, parsed))
			}
			return false, true
		}
		if fval, has_f := heap.struct_get(st, method_name); has_f {
			push(vm, fval)
			return false, true
		}
	}

	name_d, _ := heap.struct_get(st, "name")
	desc_d, _ := heap.struct_get(st, "description")
	ver_d, _ := heap.struct_get(st, "version")
	items_d, _ := heap.struct_get(st, "items")
	subs_d, _ := heap.struct_get(st, "subcommands")
	aliases_d, has_al := heap.struct_get(st, "aliasNames")
	if !has_al {
		aliases_d = make_list_from_slice(vm, nil)
	}

	name := utils.to_string(name_d.value)
	desc := utils.to_string(desc_d.value)
	ver := utils.to_string(ver_d.value)

	if method_name == "version" && arity == 1 {
		push(vm, alloc_cli_spec_struct(vm, name, desc, utils.to_string(args[0].value), items_d, subs_d, allocator, aliases_d))
		return false, true
	}
	if method_name == "description" && arity == 1 {
		push(vm, alloc_cli_spec_struct(vm, name, utils.to_string(args[0].value), ver, items_d, subs_d, allocator, aliases_d))
		return false, true
	}
	if (method_name == "alias" || method_name == "aliases") && arity >= 1 {
		prev_al := extract_seq_slice(vm, aliases_d, allocator)
		new_al := make([dynamic]types.Data, 0, len(prev_al) + arity, allocator)
		for pa in prev_al {
			append(&new_al, pa)
		}
		add_unique_alias :: proc(list: ^[dynamic]types.Data, raw: string, alloc: mem.Allocator) {
			trimmed := strings.trim_space(raw)
			if len(trimmed) == 0 do return
			for existing in list^ {
				if utils.to_string(existing.value) == trimmed do return
			}
			append(list, types.Data{kind = string, value = strings.clone(trimmed, alloc)})
		}
		if arity == 1 && args[0].kind == types.ref {
			for s in extract_string_slice_from_seq(vm, args[0], allocator) {
				add_unique_alias(&new_al, s, allocator)
			}
		} else {
			for ai in 0 ..< arity {
				s := args[ai].value.(string) if args[ai].kind == string else format_data(vm, args[ai], allocator)
				add_unique_alias(&new_al, s, allocator)
			}
		}
		new_aliases_list := make_list_from_slice(vm, new_al[:])
		push(vm, alloc_cli_spec_struct(vm, name, desc, ver, items_d, subs_d, allocator, new_aliases_list))
		return false, true
	}
	if method_name == "flag" && arity >= 1 && arity <= 3 {
		fn := utils.to_string(args[0].value)
		sh := utils.to_string(args[1].value) if arity >= 2 else ""
		hlp := utils.to_string(args[2].value) if arity >= 3 else ""
		entry := make_cli_item_entry(vm, "flag", fn, sh, hlp, alloc_none_variant(vm), false, allocator)
		new_items := append_list_elem(vm, items_d, entry, allocator)
		push(vm, alloc_cli_spec_struct(vm, name, desc, ver, new_items, subs_d, allocator, aliases_d))
		return false, true
	}
	if (method_name == "option" || method_name == "intOption" || method_name == "doubleOption" ||
	    method_name == "multiOption" || method_name == "requiredOption") && arity >= 1 && arity <= 5 {
		kind := "string"
		if method_name == "intOption" do kind = "int"
		else if method_name == "doubleOption" do kind = "double"
		else if method_name == "multiOption" do kind = "multi"

		on := utils.to_string(args[0].value)
		sh := utils.to_string(args[1].value) if arity >= 2 else ""
		hlp := utils.to_string(args[2].value) if arity >= 3 else ""
		def_opt := alloc_none_variant(vm)
		if arity >= 4 {
			if is_o, is_s, pay := inspect_option_data(vm, args[3]); is_o {
				if is_s {
					ps := pay.value.(string) if pay.kind == string else format_data(vm, pay, allocator)
					def_opt = alloc_some_variant(vm, types.Data{kind = string, value = ps})
				}
			} else if args[3].kind != nil {
				ps := args[3].value.(string) if args[3].kind == string else format_data(vm, args[3], allocator)
				def_opt = alloc_some_variant(vm, types.Data{kind = string, value = ps})
			}
		}
		req := (method_name == "requiredOption") || (arity >= 5 && utils.to_bool(args[4].value))
		entry := make_cli_item_entry(vm, kind, on, sh, hlp, def_opt, req, allocator)
		new_items := append_list_elem(vm, items_d, entry, allocator)
		push(vm, alloc_cli_spec_struct(vm, name, desc, ver, new_items, subs_d, allocator, aliases_d))
		return false, true
	}
	if method_name == "positional" && arity >= 1 && arity <= 3 {
		pn := utils.to_string(args[0].value)
		hlp := utils.to_string(args[1].value) if arity >= 2 else ""
		req := utils.to_bool(args[2].value) if arity >= 3 else true
		entry := make_cli_item_entry(vm, "pos", pn, "", hlp, alloc_none_variant(vm), req, allocator)
		new_items := append_list_elem(vm, items_d, entry, allocator)
		push(vm, alloc_cli_spec_struct(vm, name, desc, ver, new_items, subs_d, allocator, aliases_d))
		return false, true
	}
	if method_name == "restPositionals" && (arity == 1 || arity == 2) {
		pn := utils.to_string(args[0].value)
		hlp := utils.to_string(args[1].value) if arity == 2 else ""
		entry := make_cli_item_entry(vm, "rest", pn, "", hlp, alloc_none_variant(vm), false, allocator)
		new_items := append_list_elem(vm, items_d, entry, allocator)
		push(vm, alloc_cli_spec_struct(vm, name, desc, ver, new_items, subs_d, allocator, aliases_d))
		return false, true
	}
	if method_name == "subcommand" && arity == 1 {
		assert_msg(args[0].kind == types.ref, "CliSpec.subcommand expects a CliSpec", vm, allocator)
		sub_st, is_st := heap_at(vm, i64(args[0].value.(types.ref))).(^heap.Struct)
		assert_msg(is_st && sub_st.type_name == "CliSpec", "CliSpec.subcommand expects a CliSpec", vm, allocator)
		new_subs := append_list_elem(vm, subs_d, args[0], allocator)
		push(vm, alloc_cli_spec_struct(vm, name, desc, ver, items_d, new_subs, allocator, aliases_d))
		return false, true
	}
	if method_name == "parse" && arity == 1 {
		raw_args := extract_string_slice_from_seq(vm, args[0], allocator)
		parsed, err_m, ok := parse_cli_with_spec(vm, st, raw_args, allocator)
		if !ok {
			push(vm, alloc_err_variant(vm, types.Data{kind = string, value = err_m}))
		} else {
			push(vm, alloc_ok_variant(vm, parsed))
		}
		return false, true
	}

	fmt.eprintfln("Unknown CliSpec method: %s/%d", method_name, arity)
	vm_fatal_exit(vm)
}

handle_parsed_args_invoke :: proc(
	vm: ^VM,
	receiver: types.Data,
	st: ^heap.Struct,
	method_name: string,
	arity: int,
	allocator: mem.Allocator,
) -> (bool, bool) {
	args_buf: [8]types.Data
	_, args := pop_call_args(vm, arity, &args_buf, allocator)

	if arity == 0 {
		if method_name == "toString" {
			push(vm, types.Data{kind = string, value = format_data(vm, receiver, allocator)})
			return false, true
		}
		if fval, has_f := heap.struct_get(st, method_name); has_f {
			push(vm, fval)
			return false, true
		}
		fmt.eprintfln("Unknown ParsedArgs method: %s/0", method_name)
		vm_fatal_exit(vm)
	}

	flags_d, _ := heap.struct_get(st, "flags")
	opts_d, _ := heap.struct_get(st, "options")
	multi_d, _ := heap.struct_get(st, "multiOptions")
	pos_d, _ := heap.struct_get(st, "positionals")

	flags_m, _ := heap_at(vm, i64(flags_d.value.(types.ref))).(^heap.Map)
	opts_m, _ := heap_at(vm, i64(opts_d.value.(types.ref))).(^heap.Map)
	multi_m, _ := heap_at(vm, i64(multi_d.value.(types.ref))).(^heap.Map)

	if arity == 1 {
		if method_name == "positional" {
			idx := int(utils.to_int(args[0].value))
			elems := extract_seq_slice(vm, pos_d, allocator)
			if idx >= 0 && idx < len(elems) {
				push(vm, alloc_some_variant(vm, elems[idx]))
			} else {
				push(vm, alloc_none_variant(vm))
			}
			return false, true
		}
		key := strip_leading_dashes(utils.to_string(args[0].value))
		kdata := types.Data{kind = string, value = key}

		switch method_name {
		case "hasFlag", "flag":
			if fv, ok := map_get_opt(vm, flags_m, kdata); ok {
				push(vm, fv)
			} else {
				push(vm, types.data(false, nil))
			}
			return false, true
		case "get":
			if ov, ok := map_get_opt(vm, opts_m, kdata); ok {
				push(vm, alloc_some_variant(vm, ov))
			} else {
				push(vm, alloc_none_variant(vm))
			}
			return false, true
		case "getAll":
			if mv, ok := map_get_opt(vm, multi_m, kdata); ok {
				push(vm, mv)
			} else {
				push(vm, make_list_from_slice(vm, nil))
			}
			return false, true
		case "getInt":
			ov, ok := map_get_opt(vm, opts_m, kdata)
			if !ok {
				push(vm, alloc_ok_variant(vm, alloc_none_variant(vm)))
				return false, true
			}
			iv, ok_i := strconv.parse_i64_of_base(strings.trim_space(utils.to_string(ov.value)), 10)
			if !ok_i {
				push(vm, alloc_err_variant(vm, types.Data{kind = string, value = fmt.aprintf("Option '--%s' is not a valid integer", key, allocator = allocator)}))
			} else {
				push(vm, alloc_ok_variant(vm, alloc_some_variant(vm, types.data(iv, nil))))
			}
			return false, true
		case "getDouble":
			ov, ok := map_get_opt(vm, opts_m, kdata)
			if !ok {
				push(vm, alloc_ok_variant(vm, alloc_none_variant(vm)))
				return false, true
			}
			fv, ok_f := strconv.parse_f64(strings.trim_space(utils.to_string(ov.value)))
			if !ok_f {
				push(vm, alloc_err_variant(vm, types.Data{kind = string, value = fmt.aprintf("Option '--%s' is not a valid number", key, allocator = allocator)}))
			} else {
				push(vm, alloc_ok_variant(vm, alloc_some_variant(vm, types.data(fv, nil))))
			}
			return false, true
		}
	}

	if arity == 2 {
		key := strip_leading_dashes(utils.to_string(args[0].value))
		kdata := types.Data{kind = string, value = key}
		switch method_name {
		case "getOrElse":
			if ov, ok := map_get_opt(vm, opts_m, kdata); ok {
				push(vm, ov)
			} else {
				push(vm, args[1])
			}
			return false, true
		case "getIntOrElse":
			ov, ok := map_get_opt(vm, opts_m, kdata)
			if !ok {
				push(vm, alloc_ok_variant(vm, args[1]))
				return false, true
			}
			iv, ok_i := strconv.parse_i64_of_base(strings.trim_space(utils.to_string(ov.value)), 10)
			if !ok_i {
				push(vm, alloc_err_variant(vm, types.Data{kind = string, value = fmt.aprintf("Option '--%s' is not a valid integer", key, allocator = allocator)}))
			} else {
				push(vm, alloc_ok_variant(vm, types.data(iv, nil)))
			}
			return false, true
		case "getDoubleOrElse":
			ov, ok := map_get_opt(vm, opts_m, kdata)
			if !ok {
				push(vm, alloc_ok_variant(vm, args[1]))
				return false, true
			}
			fv, ok_f := strconv.parse_f64(strings.trim_space(utils.to_string(ov.value)))
			if !ok_f {
				push(vm, alloc_err_variant(vm, types.Data{kind = string, value = fmt.aprintf("Option '--%s' is not a valid number", key, allocator = allocator)}))
			} else {
				push(vm, alloc_ok_variant(vm, types.data(fv, nil)))
			}
			return false, true
		}
	}

	fmt.eprintfln("Unknown ParsedArgs method: %s/%d", method_name, arity)
	vm_fatal_exit(vm)
}
