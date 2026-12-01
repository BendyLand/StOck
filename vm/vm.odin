package vm

import "base:builtin"
import "core:fmt"
import "core:math"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:unicode/utf8"

import "../heap"
import inst "../instructions"
import "../ops"
import "../types"
import "../utils"

allocated_dyn_arrs: [dynamic]^heap.Array
allocated_lists: [dynamic]^heap.List
allocated_maps: [dynamic]^heap.Map
allocated_structs: [dynamic]^heap.Struct
allocated_variants: [dynamic]^heap.Variant
allocated_closures: [dynamic]^heap.Closure
allocated_cells: [dynamic]^heap.Cell

MAX_STACK_SIZE :: 4096
CALL_STACK_LIMIT :: 1024
STACK_LIMIT :: 4096

CallFrame :: struct {
	return_pc: int,
	slots:     [dynamic]types.Data,
	env:       ^heap.Closure,
}

VM :: struct {
	program:               ^[dynamic]^inst.Instruction,
	methods:               map[string]int,
	const_pool:            []heap.ConstEntry,
	comptime_mode:         bool,
	comptime_aborted:      bool,
	comptime_step_limit:   int,
	keep_alive_after_halt: bool,
	pc:                    int,
	sp:                    int,
	stack:                 [dynamic]types.Data,
	frames:                [dynamic]CallFrame,
	memory:                [dynamic]types.Data,
	heap:                  heap.Heap,
	symbols:               map[string]int,
	next_slot:             int,
}

push :: proc(vm: ^VM, val: types.Data) {
	if vm.sp >= MAX_STACK_SIZE {
		fmt.eprintln("VM operand stack overflow")
		os.exit(1)
	}
	if vm.sp >= len(vm.stack) {
		append(&vm.stack, val)
	} else {
		vm.stack[vm.sp] = val
	}
	vm.sp += 1
}

pop :: proc(vm: ^VM, arena: mem.Allocator) -> types.Data {
	assert_msg(vm.sp > 0, "Nothing to pop.", vm, arena)
	vm.sp -= 1
	return vm.stack[vm.sp]
}

alloc_heap_obj :: proc(vm: ^VM, obj: heap.Object) -> i64 {
	id := vm.heap.next_id
	vm.heap.next_id += 1
	vm.heap.objects[id] = obj
	return id
}

dispatch_call_value :: proc(vm: ^VM, arity: int, allocator: mem.Allocator) -> bool {
	assert_msg(vm.sp >= arity + 1, "CallValue stack underflow", vm, allocator)
	base := vm.sp - 1 - arity
	callee := vm.stack[base]
	ref, ok := utils.to_ref(callee.value)
	assert_msg(ok, "CallValue target is not callable/indexable", vm, allocator)
	obj, exists := vm.heap.objects[ref]
	assert_msg(exists, "CallValue invalid heap reference", vm, allocator)
	#partial switch x in obj {
	case ^heap.Closure:
		for j in 0 ..< arity {
			vm.stack[base + j] = vm.stack[base + j + 1]
		}
		vm.sp -= 1
		append(&vm.frames, CallFrame{
			return_pc = vm.pc + 1,
			slots     = make([dynamic]types.Data, 0),
			env       = x,
		})
		vm.pc = int(x.func_pc)
		return true
	case ^heap.Array:
		assert_msg(arity == 1, "Array indexing expects 1 argument", vm, allocator)
		idx := int(utils.to_int(pop(vm, allocator).value))
		_ = pop(vm, allocator)
		if idx < 0 || idx >= len(x) {
			fmt.eprintfln("Array index out of bounds: %d", idx)
			os.exit(1)
		}
		push(vm, x[idx])
		return false
	case ^heap.List:
		assert_msg(arity == 1, "List indexing expects 1 argument", vm, allocator)
		idx := int(utils.to_int(pop(vm, allocator).value))
		_ = pop(vm, allocator)
		if idx < 0 || idx >= len(x) {
			fmt.eprintfln("List index out of bounds: %d", idx)
			os.exit(1)
		}
		push(vm, x[idx])
		return false
	case:
		fmt.eprintln("CallValue unsupported heap object")
		os.exit(1)
	}
	return false
}

destroy_vm_state :: proc(vm: ^VM) {
	for &f in vm.frames {
		delete(f.slots)
	}
	delete(vm.frames)
	delete(vm.symbols)
	delete(vm.heap.objects)
	delete(vm.memory)
	delete(vm.stack)
	vm.frames = {}
	vm.symbols = {}
	vm.heap.objects = {}
	vm.memory = {}
	vm.stack = {}
}

run_vm :: proc(vm: ^VM, allocator: mem.Allocator) {
	vm.stack = make([dynamic]types.Data, 0, 64)
	vm.memory = make([dynamic]types.Data, 0, 64)
	vm.symbols = make(map[string]int)
	vm.heap.objects = make(map[i64]heap.Object)
	vm.frames = make([dynamic]CallFrame, 0)
	append(&vm.frames, CallFrame{return_pc = -1, slots = make([dynamic]types.Data, 0)})
	defer if !vm.keep_alive_after_halt {
		destroy_vm_state(vm)
	}

	executed_steps := 0
	step_limit := vm.comptime_step_limit if vm.comptime_step_limit > 0 else 2_000_000

	for vm.pc < len(vm.program) {
		if vm.comptime_mode {
			executed_steps += 1
			if executed_steps > step_limit {
				vm.comptime_aborted = true
				return
			}
		}
		instr := vm.program[vm.pc]
		op := instr.opcode
		switch op {
		case .Push:
			val := instr.operand.?
			push(vm, val)
		case .PushConst:
			assert_msg(instr.operand != nil, "PushConst requires pool index", vm, allocator)
			idx := int(utils.to_int(instr.operand.?.value))
			assert_msg(idx >= 0 && idx < len(vm.const_pool), "PushConst index out of bounds", vm, allocator)
			val := materialize_const(vm, idx, allocator)
			push(vm, val)
		case .Pop:
			pop(vm, allocator)
		case .Dup:
			assert_msg(vm.sp >= 1, "Dup on empty stack", vm, allocator)
			val := vm.stack[vm.sp - 1]
			push(vm, val)
		case .Swap:
			assert_msg(vm.sp >= 2, "Swap requires 2 stack items", vm, allocator)
			a := pop(vm, allocator)
			b := pop(vm, allocator)
			push(vm, a)
			push(vm, b)
		case .Over:
			assert_msg(vm.sp >= 2, "Over requires 2 stack items", vm, allocator)
			val := vm.stack[vm.sp - 2]
			push(vm, val)
		case .Rot:
			assert_msg(vm.sp >= 3, "Rot requires 3 stack items", vm, allocator)
			a := pop(vm, allocator)
			b := pop(vm, allocator)
			c := pop(vm, allocator)
			push(vm, b)
			push(vm, a)
			push(vm, c)
		case .Neg:
			val := pop(vm, allocator)
			if val.kind == i64 {
				push(vm, types.data(-utils.to_int(val.value), nil))
			} else if val.kind == f64 {
				push(vm, types.data(-utils.to_float(val.value), nil))
			} else {
				fmt.eprintfln("Unsupported Neg on type '%v'", val.kind)
				os.exit(1)
			}
		case .Not:
			val := pop(vm, allocator)
			b := utils.to_bool(val.value)
			push(vm, types.data(!b, nil))
		case .Eq, .Neq:
			rhs := pop(vm, allocator)
			lhs := pop(vm, allocator)
			eq := data_equals(vm, lhs, rhs)
			res := eq if op == .Eq else !eq
			push(vm, types.data(res, nil))
		case .Lt, .Le, .Gt, .Ge:
			rhs := pop(vm, allocator)
			lhs := pop(vm, allocator)
			if lhs.kind != rhs.kind {
				fmt.eprintfln("Invalid comparison: '%v' (%v) and '%v' (%v)", lhs.value, lhs.kind, rhs.value, rhs.kind)
				os.exit(1)
			}
			result := false
			if lhs.kind == i64 {
				a := utils.to_int(lhs.value)
				b := utils.to_int(rhs.value)
				#partial switch op {
				case .Lt: result = a < b
				case .Le: result = a <= b
				case .Gt: result = a > b
				case .Ge: result = a >= b
				}
			} else if lhs.kind == f64 {
				a := utils.to_float(lhs.value)
				b := utils.to_float(rhs.value)
				#partial switch op {
				case .Lt: result = a < b
				case .Le: result = a <= b
				case .Gt: result = a > b
				case .Ge: result = a >= b
				}
			} else if lhs.kind == string {
				a := utils.to_string(lhs.value)
				b := utils.to_string(rhs.value)
				#partial switch op {
				case .Lt: result = a < b
				case .Le: result = a <= b
				case .Gt: result = a > b
				case .Ge: result = a >= b
				}
			} else if lhs.kind == rune {
				a := utils.to_char(lhs.value)
				b := utils.to_char(rhs.value)
				#partial switch op {
				case .Lt: result = a < b
				case .Le: result = a <= b
				case .Gt: result = a > b
				case .Ge: result = a >= b
				}
			} else {
				fmt.eprintfln("Unsupported relational operation '%v' on type '%v'", op, lhs.kind)
				os.exit(1)
			}
			push(vm, types.data(result, nil))
		case .And:
			b := utils.to_bool(pop(vm, allocator).value)
			a := utils.to_bool(pop(vm, allocator).value)
			push(vm, types.data(a && b, nil))
		case .Or:
			b := utils.to_bool(pop(vm, allocator).value)
			a := utils.to_bool(pop(vm, allocator).value)
			push(vm, types.data(a || b, nil))
		case .Add, .Sub, .Mult, .Div, .Mod:
			rhs := pop(vm, allocator)
			lhs := pop(vm, allocator)
			res := handle_values(lhs, rhs, op, allocator) or_continue
			push(vm, res)
		case .Sqrt:
			val := pop(vm, allocator)
			f := utils.to_float(val.value)
			push(vm, types.data(math.sqrt_f64(f), nil))
		case .PopPrint:
			if vm.comptime_mode {
				vm.comptime_aborted = true
				return
			}
			val := pop(vm, allocator)
			fmt.println(val.value)
		case .Print:
			if vm.comptime_mode {
				vm.comptime_aborted = true
				return
			}
			assert_msg(vm.sp > 0, "Print on empty stack", vm, allocator)
			val := vm.stack[vm.sp - 1]
			fmt.println(val.value)
		case .PrintLn:
			if vm.comptime_mode {
				vm.comptime_aborted = true
				return
			}
			val := pop(vm, allocator)
			s := format_data(vm, val, allocator)
			fmt.println(s)
		case .PrintRaw:
			if vm.comptime_mode {
				vm.comptime_aborted = true
				return
			}
			val := pop(vm, allocator)
			s := format_data(vm, val, allocator)
			fmt.print(s)
		case .Assert:
			msg := instr.operand.? or_else types.data("Assert failed; no custom message included at call site.", allocator)
			val := pop(vm, allocator)
			utils.my_assert(utils.to_bool(val.value), utils.to_string(msg.value), line = #line)
		case .Input:
			if vm.comptime_mode {
				vm.comptime_aborted = true
				return
			}
			buf: [128]u8
			n := os.read(os.stdin, buf[:]) or_continue
			if n > 0 {
				s := strings.clone_from_bytes(buf[:n], allocator)
				push(vm, types.Data{kind = string, value = s})
			}
		case .Jump:
			offset := utils.to_int(instr.operand.?.value)
			vm.pc = int(offset)
			continue
		case .JumpIf:
			offset := utils.to_int(instr.operand.?.value)
			cond := utils.to_bool(pop(vm, allocator).value)
			if cond {
				vm.pc = int(offset)
				continue
			}
		case .JumpIfNot:
			offset := utils.to_int(instr.operand.?.value)
			cond := utils.to_bool(pop(vm, allocator).value)
			if !cond {
				vm.pc = int(offset)
				continue
			}
		case .Call:
			if len(vm.frames) >= CALL_STACK_LIMIT {
				fmt.eprintln("Call stack overflow")
				os.exit(1)
			}
			operand := instr.operand.?
			addr := utils.to_int(operand.value)
			append(&vm.frames, CallFrame{return_pc = vm.pc + 1, slots = make([dynamic]types.Data, 0)})
			vm.pc = int(addr)
			continue
		case .CallClosure:
			if len(vm.frames) >= CALL_STACK_LIMIT {
				fmt.eprintln("Call stack overflow")
				os.exit(1)
			}
			closure_val := pop(vm, allocator)
			ref, ok := utils.to_ref(closure_val.value)
			assert_msg(ok, "CallClosure target is not a heap reference", vm, allocator)
			obj, exists := vm.heap.objects[ref]
			assert_msg(exists, "CallClosure invalid heap reference", vm, allocator)
			closure, is_closure := obj.(^heap.Closure)
			assert_msg(is_closure && closure != nil, "CallClosure target is not a closure", vm, allocator)
			append(&vm.frames, CallFrame{
				return_pc = vm.pc + 1,
				slots     = make([dynamic]types.Data, 0),
				env       = closure,
			})
			vm.pc = int(closure.func_pc)
			continue
		case .Return:
			if len(vm.frames) <= 1 {
				return
			}
			frame := builtin.pop(&vm.frames)
			ret_pc := frame.return_pc
			delete(frame.slots)
			vm.pc = ret_pc
			continue
		case .Store:
			name := pop(vm, allocator)
			val := pop(vm, allocator)
			if name.kind != string {
				fmt.eprintln("Invalid store target: not a string")
				break
			}
			key := utils.to_string(name.value)
			slot, ok := vm.symbols[key]
			if !ok {
				assert_msg(vm.next_slot < STACK_LIMIT, "Global symbol table overflow", vm, allocator)
				slot = vm.next_slot
				vm.symbols[key] = slot
				vm.next_slot += 1
			}
			for len(vm.memory) <= slot {
				append(&vm.memory, types.Data{})
			}
			vm.memory[slot] = val
		case .Load:
			assert_msg(instr.operand != nil, "Load with nil operand", vm, allocator)
			addr_name := utils.to_string(instr.operand.?.value)
			addr_i, ok := vm.symbols[addr_name]
			assert_msg(ok, fmt.aprintf("Undefined global symbol: %s", addr_name, allocator = allocator), vm, allocator)
			assert_msg(addr_i < len(vm.memory), "Load out of bounds", vm, allocator)
			push(vm, vm.memory[addr_i])
		case .StoreLocal:
			assert_msg(instr.operand != nil, "StoreLocal with nil operand", vm, allocator)
			slot := int(utils.to_int(instr.operand.?.value))
			assert_msg(slot >= 0, "Negative local slot", vm, allocator)
			val := pop(vm, allocator)
			frame := &vm.frames[len(vm.frames) - 1]
			for len(frame.slots) <= slot {
				append(&frame.slots, types.Data{})
			}
			frame.slots[slot] = val
		case .LoadLocal:
			assert_msg(instr.operand != nil, "LoadLocal with nil operand", vm, allocator)
			slot := int(utils.to_int(instr.operand.?.value))
			frame := &vm.frames[len(vm.frames) - 1]
			assert_msg(slot >= 0 && slot < len(frame.slots), "LoadLocal out of bounds", vm, allocator)
			push(vm, frame.slots[slot])
		case .MakeClosure:
			assert_msg(instr.operand != nil, "MakeClosure with nil operand", vm, allocator)
			addr := utils.to_int(instr.operand.?.value)
			cap_count := int(utils.to_int(pop(vm, allocator).value))
			c := new(heap.Closure)
			c.func_pc = addr
			c.captures = make([dynamic]types.Data, cap_count)
			for i := cap_count - 1; i >= 0; i -= 1 {
				c.captures[i] = pop(vm, allocator)
			}
			append(&allocated_closures, c)
			id := alloc_heap_obj(vm, c)
			push(vm, types.data(types.ref(id), nil))
		case .LoadUpvalue:
			assert_msg(instr.operand != nil, "LoadUpvalue with nil operand", vm, allocator)
			idx := int(utils.to_int(instr.operand.?.value))
			frame := &vm.frames[len(vm.frames) - 1]
			assert_msg(frame.env != nil && idx >= 0 && idx < len(frame.env.captures), "LoadUpvalue out of bounds", vm, allocator)
			push(vm, frame.env.captures[idx])
		case .MakeCell:
			val := pop(vm, allocator)
			cell := new(heap.Cell)
			cell.value = val
			append(&allocated_cells, cell)
			id := alloc_heap_obj(vm, cell)
			push(vm, types.data(types.ref(id), nil))
		case .GetCell:
			ref, ok := utils.to_ref(pop(vm, allocator).value)
			assert_msg(ok, "GetCell expects heap reference", vm, allocator)
			obj, exists := vm.heap.objects[ref]
			assert_msg(exists, "GetCell invalid heap reference", vm, allocator)
			cell := obj.(^heap.Cell)
			push(vm, cell.value)
		case .SetCell:
			val := pop(vm, allocator)
			ref, ok := utils.to_ref(pop(vm, allocator).value)
			assert_msg(ok, "SetCell expects heap reference", vm, allocator)
			obj, exists := vm.heap.objects[ref]
			assert_msg(exists, "SetCell invalid heap reference", vm, allocator)
			cell := obj.(^heap.Cell)
			cell.value = val
		case .MakeArray:
			count := int(utils.to_int(pop(vm, allocator).value))
			elems := new(heap.Array)
			elems^ = make(heap.Array, count)
			append(&allocated_dyn_arrs, elems)
			for i := count - 1; i >= 0; i -= 1 {
				elems[i] = pop(vm, allocator)
			}
			id := alloc_heap_obj(vm, elems)
			push(vm, types.data(types.ref(id), nil))
		case .NewArray:
			default_val := pop(vm, allocator)
			count := int(utils.to_int(pop(vm, allocator).value))
			assert_msg(count >= 0, "Negative array size", vm, allocator)
			elems := new(heap.Array)
			elems^ = make(heap.Array, count)
			append(&allocated_dyn_arrs, elems)
			for i in 0 ..< count {
				elems[i] = default_val
			}
			id := alloc_heap_obj(vm, elems)
			push(vm, types.data(types.ref(id), nil))
		case .MakeMap:
			m := new(heap.Map)
			m^ = make(heap.Map)
			append(&allocated_maps, m)
			id := alloc_heap_obj(vm, m)
			push(vm, types.data(types.ref(id), nil))
		case .MakeStruct:
			type_name := ""
			if instr.operand != nil {
				type_name = utils.to_string(instr.operand.?.value)
			}
			s := new(heap.Struct)
			s.type_name = type_name
			s.fields = make(map[string]types.Data)
			append(&allocated_structs, s)
			id := alloc_heap_obj(vm, s)
			push(vm, types.data(types.ref(id), nil))
		case .MakeVariant:
			assert_msg(instr.operand != nil, "MakeVariant requires tag operand", vm, allocator)
			tag := utils.to_string(instr.operand.?.value)
			arity := int(utils.to_int(pop(vm, allocator).value))
			v := new(heap.Variant)
			v.tag = tag
			v.fields = make([dynamic]types.Data, arity)
			for i := arity - 1; i >= 0; i -= 1 {
				v.fields[i] = pop(vm, allocator)
			}
			append(&allocated_variants, v)
			id := alloc_heap_obj(vm, v)
			push(vm, types.data(types.ref(id), nil))
		case .MatchTag:
			assert_msg(instr.operand != nil, "MatchTag requires tag operand", vm, allocator)
			expected := utils.to_string(instr.operand.?.value)
			target := pop(vm, allocator)
			matched := false
			if ref, ok := utils.to_ref(target.value); ok {
				if obj, exists := vm.heap.objects[ref]; exists {
					#partial switch x in obj {
					case ^heap.Variant:
						matched = x.tag == expected
					case ^heap.Struct:
						matched = x.type_name == expected
					}
				}
			}
			push(vm, types.data(matched, nil))
		case .GetVariantField:
			assert_msg(instr.operand != nil, "GetVariantField requires index operand", vm, allocator)
			idx := int(utils.to_int(instr.operand.?.value))
			ref, ok := utils.to_ref(pop(vm, allocator).value)
			assert_msg(ok, "GetVariantField expects heap reference", vm, allocator)
			obj, exists := vm.heap.objects[ref]
			assert_msg(exists, "GetVariantField invalid heap reference", vm, allocator)
			v, is_variant := obj.(^heap.Variant)
			assert_msg(is_variant && idx >= 0 && idx < len(v.fields), "GetVariantField out of bounds", vm, allocator)
			push(vm, v.fields[idx])
		case .MakeList:
			count := int(utils.to_int(pop(vm, allocator).value))
			lst := new(heap.List)
			lst^ = make(heap.List, count)
			append(&allocated_lists, lst)
			for i := count - 1; i >= 0; i -= 1 {
				lst[i] = pop(vm, allocator)
			}
			id := alloc_heap_obj(vm, lst)
			push(vm, types.data(types.ref(id), nil))
		case .ListCons:
			tail_data := pop(vm, allocator)
			head_data := pop(vm, allocator)
			ref, ok := utils.to_ref(tail_data.value)
			assert_msg(ok, "ListCons tail is not a list reference", vm, allocator)
			obj, exists := vm.heap.objects[ref]
			assert_msg(exists, "ListCons invalid tail reference", vm, allocator)
			tail_lst := obj.(^heap.List)
			new_lst := new(heap.List)
			new_lst^ = make(heap.List, len(tail_lst) + 1)
			append(&allocated_lists, new_lst)
			new_lst[0] = head_data
			for i in 0 ..< len(tail_lst) {
				new_lst[i + 1] = tail_lst[i]
			}
			id := alloc_heap_obj(vm, new_lst)
			push(vm, types.data(types.ref(id), nil))
		case .ListReverse:
			ref, ok := utils.to_ref(pop(vm, allocator).value)
			assert_msg(ok, "ListReverse expects list reference", vm, allocator)
			obj, exists := vm.heap.objects[ref]
			assert_msg(exists, "ListReverse invalid reference", vm, allocator)
			lst := obj.(^heap.List)
			n := len(lst)
			rev := new(heap.List)
			rev^ = make(heap.List, n)
			append(&allocated_lists, rev)
			for i in 0 ..< n {
				rev[i] = lst[n - 1 - i]
			}
			id := alloc_heap_obj(vm, rev)
			push(vm, types.data(types.ref(id), nil))
		case .GetField:
			head := pop(vm, allocator).value
			ref, ok := utils.to_ref(pop(vm, allocator).value)
			assert_msg(ok, "GetField target is not a heap reference", vm, allocator)
			obj, exists := vm.heap.objects[ref]
			assert_msg(exists, "GetField invalid heap reference", vm, allocator)
			#partial switch x in obj {
			case ^heap.Map:
				key := utils.to_string(head)
				val := x[key] or_else types.data(nil, nil)
				push(vm, val)
			case ^heap.Struct:
				key := utils.to_string(head)
				val := x.fields[key] or_else types.data(nil, nil)
				push(vm, val)
			case ^heap.Array:
				index := utils.to_int(head)
				if index < 0 || index >= i64(len(x)) {
					fmt.eprintfln("Array index out of bounds: %d", index)
					os.exit(1)
				}
				push(vm, x[index])
			case ^heap.List:
				index := utils.to_int(head)
				if index < 0 || index >= i64(len(x)) {
					fmt.eprintfln("List index out of bounds: %d", index)
					os.exit(1)
				}
				push(vm, x[index])
			case:
				fmt.eprintln("Invalid field access")
				os.exit(1)
			}
		case .SetField:
			value := pop(vm, allocator)
			key_data := pop(vm, allocator)
			ref, ok := utils.to_ref(pop(vm, allocator).value)
			assert_msg(ok, "SetField target is not a heap reference", vm, allocator)
			obj, exists := vm.heap.objects[ref]
			if !exists {
				fmt.eprintfln("Invalid heap reference: %d", ref)
				os.exit(1)
			}
			#partial switch x in obj {
			case ^heap.Map:
				key := utils.to_string(key_data.value)
				x[key] = value
			case ^heap.Struct:
				key := utils.to_string(key_data.value)
				x.fields[key] = value
			case ^heap.Array:
				index := utils.to_int(key_data.value)
				if index < 0 || index >= i64(len(x)) {
					fmt.eprintfln("Array index out of bounds: %d", index)
					os.exit(1)
				}
				x[index] = value
			case:
				fmt.eprintfln("Object at %d does not support SetField", ref)
				os.exit(1)
			}
		case .GetMember:
			assert_msg(instr.operand != nil, "GetMember requires member name", vm, allocator)
			member := utils.to_string(instr.operand.?.value)
			receiver := pop(vm, allocator)
			if member == "toString" {
				s := format_data(vm, receiver, allocator)
				push(vm, types.Data{kind = string, value = s})
			} else if receiver.kind == string {
				s := utils.to_string(receiver.value)
				if member == "length" {
					push(vm, types.data(i64(len(s)), nil))
				} else {
					fmt.eprintfln("Unknown String member: %s", member)
					os.exit(1)
				}
			} else if ref, ok := utils.to_ref(receiver.value); ok {
				obj, exists := vm.heap.objects[ref]
				assert_msg(exists, "GetMember invalid heap reference", vm, allocator)
				#partial switch x in obj {
				case ^heap.List:
					if member == "reverse" {
						n := len(x)
						rev := new(heap.List)
						rev^ = make(heap.List, n)
						append(&allocated_lists, rev)
						for i in 0 ..< n {
							rev[i] = x[n - 1 - i]
						}
						id := alloc_heap_obj(vm, rev)
						push(vm, types.data(types.ref(id), nil))
					} else if member == "head" {
						if len(x) == 0 {
							fmt.eprintln("List.head on empty list")
							os.exit(1)
						}
						push(vm, x[0])
					} else if member == "tail" {
						if len(x) == 0 {
							fmt.eprintln("List.tail on empty list")
							os.exit(1)
						}
						n := len(x) - 1
						tl := new(heap.List)
						tl^ = make(heap.List, n)
						append(&allocated_lists, tl)
						for i in 0 ..< n {
							tl[i] = x[i + 1]
						}
						id := alloc_heap_obj(vm, tl)
						push(vm, types.data(types.ref(id), nil))
					} else if member == "length" || member == "size" {
						push(vm, types.data(i64(len(x)), nil))
					} else if member == "isEmpty" {
						push(vm, types.data(len(x) == 0, nil))
					} else {
						fmt.eprintfln("Unknown List member: %s", member)
						os.exit(1)
					}
				case ^heap.Array:
					if member == "length" || member == "size" {
						push(vm, types.data(i64(len(x)), nil))
					} else {
						fmt.eprintfln("Unknown Array member: %s", member)
						os.exit(1)
					}
				case ^heap.Map:
					val := x[member] or_else types.data(nil, nil)
					push(vm, val)
				case ^heap.Struct:
					if val, has_field := x.fields[member]; has_field {
						push(vm, val)
					} else {
						prop_key := fmt.aprintf("%s.$get$%s", x.type_name, member, allocator = allocator)
						if pc_addr, has_prop := vm.methods[prop_key]; has_prop {
							push(vm, receiver)
							append(&vm.frames, CallFrame{return_pc = vm.pc + 1, slots = make([dynamic]types.Data, 0)})
							vm.pc = pc_addr
							continue
						}
						fmt.eprintfln("Unknown member '%s' on %s", member, x.type_name)
						os.exit(1)
					}
				case:
					fmt.eprintfln("Unsupported GetMember '%s'", member)
					os.exit(1)
				}
			} else {
				fmt.eprintfln("Cannot access member '%s' on '%v'", member, receiver.kind)
				os.exit(1)
			}
		case .InvokeMethod:
			assert_msg(instr.operand != nil, "InvokeMethod requires operand", vm, allocator)
			spec := utils.to_string(instr.operand.?.value)
			colon := strings.last_index_byte(spec, ':')
			assert_msg(colon > 0, "InvokeMethod malformed operand", vm, allocator)
			method_name := spec[:colon]
			arity, ok_arity := strconv.parse_int(spec[colon + 1:])
			assert_msg(ok_arity && vm.sp >= arity + 1, "InvokeMethod stack underflow", vm, allocator)
			rec_idx := vm.sp - 1 - arity
			receiver := vm.stack[rec_idx]

			if arity == 0 && method_name == "toString" {
				rec := pop(vm, allocator)
				push(vm, types.Data{kind = string, value = format_data(vm, rec, allocator)})
			} else if receiver.kind == string {
				if method_name == "charAt" && arity == 1 {
					idx := int(utils.to_int(pop(vm, allocator).value))
					s := utils.to_string(pop(vm, allocator).value)
					if idx < 0 || idx >= len(s) {
						fmt.eprintfln("String.charAt out of bounds: %d", idx)
						os.exit(1)
					}
					push(vm, types.data(rune(s[idx]), nil))
				} else if method_name == "substring" && arity == 2 {
					end_idx := int(utils.to_int(pop(vm, allocator).value))
					start_idx := int(utils.to_int(pop(vm, allocator).value))
					s := utils.to_string(pop(vm, allocator).value)
					if start_idx < 0 || end_idx < start_idx || end_idx > len(s) {
						fmt.eprintfln("String.substring out of bounds: [%d:%d]", start_idx, end_idx)
						os.exit(1)
					}
					push(vm, types.data(s[start_idx:end_idx], allocator))
				} else if method_name == "length" && arity == 0 {
					s := utils.to_string(pop(vm, allocator).value)
					push(vm, types.data(i64(len(s)), nil))
				} else {
					fmt.eprintfln("Unknown String method: %s/%d", method_name, arity)
					os.exit(1)
				}
			} else if ref, ok := utils.to_ref(receiver.value); ok {
				obj, exists := vm.heap.objects[ref]
				assert_msg(exists, "InvokeMethod invalid heap reference", vm, allocator)
				#partial switch x in obj {
				case ^heap.Struct:
					m_key := fmt.aprintf("%s.%s", x.type_name, method_name, allocator = allocator)
					if pc_addr, has_m := vm.methods[m_key]; has_m {
						append(&vm.frames, CallFrame{return_pc = vm.pc + 1, slots = make([dynamic]types.Data, 0)})
						vm.pc = pc_addr
						continue
					}
					if arity == 0 {
						p_key := fmt.aprintf("%s.$get$%s", x.type_name, method_name, allocator = allocator)
						if pc_addr, has_p := vm.methods[p_key]; has_p {
							append(&vm.frames, CallFrame{return_pc = vm.pc + 1, slots = make([dynamic]types.Data, 0)})
							vm.pc = pc_addr
							continue
						}
					}
					if fn_val, has_field := x.fields[method_name]; has_field {
						vm.stack[rec_idx] = fn_val
						if dispatch_call_value(vm, arity, allocator) {
							continue
						}
					} else {
						fmt.eprintfln("Unknown method '%s' on %s", method_name, x.type_name)
						os.exit(1)
					}
				case ^heap.List:
					if method_name == "reverse" && arity == 0 {
						_ = pop(vm, allocator)
						n := len(x)
						rev := new(heap.List)
						rev^ = make(heap.List, n)
						append(&allocated_lists, rev)
						for i in 0 ..< n {
							rev[i] = x[n - 1 - i]
						}
						id := alloc_heap_obj(vm, rev)
						push(vm, types.data(types.ref(id), nil))
					} else {
						fmt.eprintfln("Unknown List method: %s", method_name)
						os.exit(1)
					}
				case:
					fmt.eprintfln("Cannot invoke method '%s' on heap object", method_name)
					os.exit(1)
				}
			} else {
				fmt.eprintfln("Cannot invoke method '%s' on '%v'", method_name, receiver.kind)
				os.exit(1)
			}
		case .CallValue:
			assert_msg(instr.operand != nil, "CallValue requires arity operand", vm, allocator)
			arity := int(utils.to_int(instr.operand.?.value))
			if dispatch_call_value(vm, arity, allocator) {
				continue
			}
		case .GetIndex:
			index := int(utils.to_int(pop(vm, allocator).value))
			target := pop(vm, allocator)
			if target.kind == string {
				s := utils.to_string(target.value)
				if index < 0 || index >= len(s) {
					fmt.eprintfln("String index out of bounds: %d", index)
					os.exit(1)
				}
				push(vm, types.data(rune(s[index]), nil))
			} else {
				ref, ok := utils.to_ref(target.value)
				assert_msg(ok, "GetIndex target is not indexable", vm, allocator)
				obj, exists := vm.heap.objects[ref]
				assert_msg(exists, "GetIndex invalid heap reference", vm, allocator)
				#partial switch x in obj {
				case ^heap.Array:
					if index < 0 || index >= len(x) {
						fmt.eprintfln("Array index out of bounds: %d", index)
						os.exit(1)
					}
					push(vm, x[index])
				case ^heap.List:
					if index < 0 || index >= len(x) {
						fmt.eprintfln("List index out of bounds: %d", index)
						os.exit(1)
					}
					push(vm, x[index])
				case:
					fmt.eprintln("GetIndex unsupported heap object")
					os.exit(1)
				}
			}
		case .SetIndex:
			value := pop(vm, allocator)
			index := int(utils.to_int(pop(vm, allocator).value))
			ref, ok := utils.to_ref(pop(vm, allocator).value)
			assert_msg(ok, "SetIndex target is not an array reference", vm, allocator)
			obj, exists := vm.heap.objects[ref]
			assert_msg(exists, "SetIndex invalid heap reference", vm, allocator)
			arr, is_arr := obj.(^heap.Array)
			if !is_arr || index < 0 || index >= len(arr) {
				fmt.eprintfln("SetIndex invalid array or out of bounds: %d", index)
				os.exit(1)
			}
			arr[index] = value
		case .Len:
			target := pop(vm, allocator)
			if target.kind == string {
				s := utils.to_string(target.value)
				push(vm, types.data(i64(len(s)), nil))
			} else if ref, ok := utils.to_ref(target.value); ok {
				obj, exists := vm.heap.objects[ref]
				assert_msg(exists, "Len invalid heap reference", vm, allocator)
				#partial switch x in obj {
				case ^heap.Array:
					push(vm, types.data(i64(len(x)), nil))
				case ^heap.List:
					push(vm, types.data(i64(len(x)), nil))
				case ^heap.Map:
					push(vm, types.data(i64(len(x)), nil))
				case ^heap.Struct:
					push(vm, types.data(i64(len(x.fields)), nil))
				case:
					fmt.eprintln("Len unsupported on heap object")
					os.exit(1)
				}
			} else {
				fmt.eprintln("Len unsupported on value")
				os.exit(1)
			}
		case .StrCharAt:
			idx := int(utils.to_int(pop(vm, allocator).value))
			s := utils.to_string(pop(vm, allocator).value)
			if idx < 0 || idx >= len(s) {
				fmt.eprintfln("StrCharAt index out of bounds: %d (len %d)", idx, len(s))
				os.exit(1)
			}
			push(vm, types.data(rune(s[idx]), nil))
		case .StrSlice:
			end_idx := int(utils.to_int(pop(vm, allocator).value))
			start_idx := int(utils.to_int(pop(vm, allocator).value))
			s := utils.to_string(pop(vm, allocator).value)
			if start_idx < 0 || end_idx < start_idx || end_idx > len(s) {
				fmt.eprintfln("StrSlice bounds error: [%d:%d] (len %d)", start_idx, end_idx, len(s))
				os.exit(1)
			}
			push(vm, types.data(s[start_idx:end_idx], allocator))
		case .ToString:
			val := pop(vm, allocator)
			s := format_data(vm, val, allocator)
			push(vm, types.Data{kind = string, value = s})
		case .ToInt:
			val := pop(vm, allocator)
			res: i64
			switch v in val.value {
			case nil:
				res = 0
			case i64:
				res = v
			case f64:
				res = i64(v)
			case rune:
				res = i64(v)
			case bool:
				res = 1 if v else 0
			case string:
				parsed, ok := strconv.parse_i64(v)
				assert_msg(ok, "ToInt invalid integer string", vm, allocator)
				res = parsed
			case types.ref:
				res = i64(v)
			}
			push(vm, types.data(res, nil))
		case .ToFloat:
			val := pop(vm, allocator)
			res: f64
			#partial switch v in val.value {
			case i64:
				res = f64(v)
			case f64:
				res = v
			case string:
				parsed, ok := strconv.parse_f64(v)
				assert_msg(ok, "ToFloat invalid float string", vm, allocator)
				res = parsed
			case:
				fmt.eprintfln("Cannot convert %v to float", val.kind)
				os.exit(1)
			}
			push(vm, types.data(res, nil))
		case .Noop:
			// fallthrough to pc += 1
		case .Halt:
			return
		}
		vm.pc += 1
	}
}

data_equals :: proc(vm: ^VM, lhs, rhs: types.Data) -> bool {
	if lhs.kind != rhs.kind {
		return false
	}
	switch a in lhs.value {
	case nil:
		return rhs.value == nil
	case i64:
		return a == rhs.value.(i64)
	case f64:
		return a == rhs.value.(f64)
	case bool:
		return a == rhs.value.(bool)
	case rune:
		return a == rhs.value.(rune)
	case string:
		return a == rhs.value.(string)
	case types.ref:
		b := rhs.value.(types.ref)
		if a == b {
			return true
		}
		obj_a, ok_a := vm.heap.objects[i64(a)]
		obj_b, ok_b := vm.heap.objects[i64(b)]
		if !ok_a || !ok_b {
			return false
		}
		va, is_va := obj_a.(^heap.Variant)
		vb, is_vb := obj_b.(^heap.Variant)
		if is_va && is_vb {
			if va.tag != vb.tag || len(va.fields) != len(vb.fields) {
				return false
			}
			for i in 0 ..< len(va.fields) {
				if !data_equals(vm, va.fields[i], vb.fields[i]) {
					return false
				}
			}
			return true
		}
		la, is_la := obj_a.(^heap.List)
		lb, is_lb := obj_b.(^heap.List)
		if is_la && is_lb {
			if len(la) != len(lb) {
				return false
			}
			for i in 0 ..< len(la) {
				if !data_equals(vm, la[i], lb[i]) {
					return false
				}
			}
			return true
		}
		return false
	}
	return false
}

format_data :: proc(vm: ^VM, val: types.Data, allocator: mem.Allocator) -> string {
	switch v in val.value {
	case nil:
		return strings.clone("()", allocator)
	case string:
		return strings.clone(v, allocator)
	case i64:
		return fmt.aprintf("%d", v, allocator = allocator)
	case f64:
		if math.is_nan(v) {
			return strings.clone("NaN", allocator)
		}
		if math.is_inf(v, 1) {
			return strings.clone("Infinity", allocator)
		}
		if math.is_inf(v, -1) {
			return strings.clone("-Infinity", allocator)
		}
		raw := fmt.aprintf("%v", v, allocator = allocator)
		if !strings.contains_any(raw, ".eE") {
			return fmt.aprintf("%s.0", raw, allocator = allocator)
		}
		return raw
	case bool:
		return strings.clone("true" if v else "false", allocator)
	case rune:
		buf := [1]rune{v}
		return utf8.runes_to_string(buf[:], allocator)
	case types.ref:
		obj, ok := vm.heap.objects[i64(v)]
		if !ok {
			return fmt.aprintf("<ref:%d>", i64(v), allocator = allocator)
		}
		switch x in obj {
		case ^heap.Variant:
			if len(x.fields) == 0 {
				return strings.clone(x.tag, allocator)
			}
			b := strings.builder_make(allocator)
			fmt.sbprintf(&b, "%s(", x.tag)
			for i in 0 ..< len(x.fields) {
				if i > 0 {
					fmt.sbprint(&b, ", ")
				}
				fmt.sbprint(&b, format_data(vm, x.fields[i], allocator))
			}
			fmt.sbprint(&b, ")")
			return strings.to_string(b)
		case ^heap.Struct:
			return fmt.aprintf("%s(...)", x.type_name, allocator = allocator)
		case ^heap.List:
			b := strings.builder_make(allocator)
			fmt.sbprint(&b, "List(")
			for i in 0 ..< len(x) {
				if i > 0 {
					fmt.sbprint(&b, ", ")
				}
				fmt.sbprint(&b, format_data(vm, x[i], allocator))
			}
			fmt.sbprint(&b, ")")
			return strings.to_string(b)
		case ^heap.Array:
			b := strings.builder_make(allocator)
			fmt.sbprint(&b, "Array(")
			for i in 0 ..< len(x) {
				if i > 0 {
					fmt.sbprint(&b, ", ")
				}
				fmt.sbprint(&b, format_data(vm, x[i], allocator))
			}
			fmt.sbprint(&b, ")")
			return strings.to_string(b)
		case ^heap.Map:
			return strings.clone("<map>", allocator)
		case ^heap.Closure:
			return strings.clone("<closure>", allocator)
		case ^heap.Cell:
			return format_data(vm, x.value, allocator)
		}
	}
	return strings.clone("", allocator)
}

handle_int_opcode :: proc(a, b: i64, op: ops.OpCode) -> (bool, i64) {
	result: i64
	#partial switch op {
	case .Add:
		result = a + b
	case .Sub:
		result = a - b
	case .Mult:
		result = a * b
	case .Div:
		result = a / b
	case .Mod:
		result = a % b
	case:
		return false, i64(0)
	}
	return true, result
}

handle_float_opcode :: proc(a, b: f64, op: ops.OpCode) -> (bool, f64) {
	result: f64
	#partial switch op {
	case .Add:
		result = a + b
	case .Sub:
		result = a - b
	case .Mult:
		result = a * b
	case .Div:
		result = a / b
	case .Mod:
		result = math.mod_f64(a, b)
	case:
		return false, f64(0)
	}
	return true, result
}

handle_opcode :: proc{handle_int_opcode, handle_float_opcode}

handle_values :: proc(a, b: types.Data, op: ops.OpCode, arena: mem.Allocator) -> (types.Data, bool) {
	// Scala promotes Char (rune) arithmetic with Char/Int to Int (i64)
	if (a.kind == rune || a.kind == i64) && (b.kind == rune || b.kind == i64) && (a.kind == rune || b.kind == rune) {
		a_int := i64(utils.to_char(a.value)) if a.kind == rune else utils.to_int(a.value)
		b_int := i64(utils.to_char(b.value)) if b.kind == rune else utils.to_int(b.value)
		ok, temp := handle_opcode(a_int, b_int, op)
		if ok {
			return types.Data{kind = i64, value = temp}, true
		}
	}
	if a.kind != b.kind {
		fmt.printfln("Error: mismatched types: '%v' and '%v'", a, b)
		return types.Data{}, false
	}
	res: types.Data
	if a.kind == string && b.kind == string && op == .Add {
		sa := utils.to_string(a.value)
		sb := utils.to_string(b.value)
		builder := strings.builder_make()
		defer strings.builder_destroy(&builder)
		result := fmt.sbprintf(&builder, "%s%s", sa, sb)
		return types.data(result, arena), true
	}
	if a.kind == i64 {
		a_int := utils.to_int(a.value)
		b_int := utils.to_int(b.value)
		ok, temp := handle_opcode(a_int, b_int, op)
		if ok {
			res.value = temp
			res.kind = i64
		}
	} else if a.kind == f64 {
		a_float := utils.to_float(a.value)
		b_float := utils.to_float(b.value)
		ok, temp := handle_opcode(a_float, b_float, op)
		if ok {
			res.value = temp
			res.kind = f64
		}
	} else {
		fmt.printfln("Unsupported operation '%v' on type '%v'", op, a.kind)
		return types.Data{}, false
	}
	return res, true
}

assert_msg :: proc(cond: bool, msg: string, vm: ^VM, arena: mem.Allocator) {
	if !cond {
		fmt.println("ASSERTION FAILED:")
		fmt.println(msg)
		fmt.printfln("pc:    %d", vm.pc)
		fmt.printfln("sp:    %d", vm.sp)
		fmt.printfln("top:   %v", vm.sp > 0 ? vm.stack[vm.sp - 1] : types.data("empty", arena))
		for i in 0 ..< vm.sp {
			fmt.printfln("  [%d]: %v", i, vm.stack[i])
		}
		fmt.println("memory:")
		for name, index in vm.symbols {
			val := vm.memory[index]
			fmt.printfln("  %q → [%d] = %v", name, index, val)
		}
		os.exit(1)
	}
}

free_allocated_dyn_arrs :: proc() {
	for arr in allocated_dyn_arrs {
		delete(arr^)
		free(arr)
	}
	for lst in allocated_lists {
		delete(lst^)
		free(lst)
	}
	for m in allocated_maps {
		delete(m^)
		free(m)
	}
	for s in allocated_structs {
		delete(s.fields)
		free(s)
	}
	for v in allocated_variants {
		delete(v.fields)
		free(v)
	}
	for c in allocated_closures {
		delete(c.captures)
		free(c)
	}
	for cell in allocated_cells {
		free(cell)
	}
	delete(allocated_dyn_arrs)
	delete(allocated_lists)
	delete(allocated_maps)
	delete(allocated_structs)
	delete(allocated_variants)
	delete(allocated_closures)
	delete(allocated_cells)
	allocated_dyn_arrs = {}
	allocated_lists = {}
	allocated_maps = {}
	allocated_structs = {}
	allocated_variants = {}
	allocated_closures = {}
	allocated_cells = {}
}

// ============================================================================
// Constant Pool Serialization & Materialization (for Compile-Time VM Values)
// ============================================================================

materialize_const :: proc(vm: ^VM, const_idx: int, allocator: mem.Allocator) -> types.Data {
	materialized := make(map[int]i64)
	defer delete(materialized)
	return materialize_const_rec(vm, const_idx, &materialized, allocator)
}

materialize_const_rec :: proc(
	vm: ^VM,
	const_idx: int,
	materialized: ^map[int]i64,
	allocator: mem.Allocator,
) -> types.Data {
	e := vm.const_pool[const_idx]
	if e.kind == .Primitive {
		if e.prim.kind == string {
			return types.data(utils.to_string(e.prim.value), allocator)
		}
		return e.prim
	}

	if existing_id, ok := materialized[const_idx]; ok {
		return types.data(types.ref(existing_id), nil)
	}

	switch e.kind {
	case .Primitive:
		return e.prim
	case .Array:
		arr := new(heap.Array)
		arr^ = make(heap.Array, len(e.elems))
		append(&allocated_dyn_arrs, arr)
		id := alloc_heap_obj(vm, arr)
		materialized[const_idx] = id
		for child_idx, i in e.elems {
			arr[i] = materialize_const_rec(vm, child_idx, materialized, allocator)
		}
		return types.data(types.ref(id), nil)

	case .List:
		lst := new(heap.List)
		lst^ = make(heap.List, len(e.elems))
		append(&allocated_lists, lst)
		id := alloc_heap_obj(vm, lst)
		materialized[const_idx] = id
		for child_idx, i in e.elems {
			lst[i] = materialize_const_rec(vm, child_idx, materialized, allocator)
		}
		return types.data(types.ref(id), nil)

	case .Struct:
		s := new(heap.Struct)
		s.type_name = e.str_name
		s.fields = make(map[string]types.Data)
		append(&allocated_structs, s)
		id := alloc_heap_obj(vm, s)
		materialized[const_idx] = id
		for cf in e.fields {
			s.fields[cf.name] = materialize_const_rec(vm, cf.const_idx, materialized, allocator)
		}
		return types.data(types.ref(id), nil)

	case .Variant:
		v := new(heap.Variant)
		v.tag = e.str_name
		v.fields = make([dynamic]types.Data, len(e.elems))
		append(&allocated_variants, v)
		id := alloc_heap_obj(vm, v)
		materialized[const_idx] = id
		for child_idx, i in e.elems {
			v.fields[i] = materialize_const_rec(vm, child_idx, materialized, allocator)
		}
		return types.data(types.ref(id), nil)

	case .Closure:
		c := new(heap.Closure)
		c.func_pc = e.func_pc
		c.captures = make([dynamic]types.Data, len(e.elems))
		append(&allocated_closures, c)
		id := alloc_heap_obj(vm, c)
		materialized[const_idx] = id
		for child_idx, i in e.elems {
			c.captures[i] = materialize_const_rec(vm, child_idx, materialized, allocator)
		}
		return types.data(types.ref(id), nil)

	case .Cell:
		cell := new(heap.Cell)
		append(&allocated_cells, cell)
		id := alloc_heap_obj(vm, cell)
		materialized[const_idx] = id
		if len(e.elems) > 0 {
			cell.value = materialize_const_rec(vm, e.elems[0], materialized, allocator)
		}
		return types.data(types.ref(id), nil)
	}
	return types.Data{}
}

serialize_value_to_pool :: proc(
	vm: ^VM,
	val: types.Data,
	pc_to_label: map[int]string,
	pool: ^[dynamic]heap.ConstEntry,
	arena: mem.Allocator,
) -> (int, bool) {
	visited := make(map[i64]int)
	defer delete(visited)
	return serialize_value_rec(vm, val, pc_to_label, pool, &visited, arena)
}

serialize_value_rec :: proc(
	vm: ^VM,
	val: types.Data,
	pc_to_label: map[int]string,
	pool: ^[dynamic]heap.ConstEntry,
	visited: ^map[i64]int,
	arena: mem.Allocator,
) -> (int, bool) {
	if val.kind != types.ref {
		cloned := val
		if val.kind == string {
			cloned = types.data(utils.to_string(val.value), arena)
		}
		idx := len(pool^)
		append(pool, heap.ConstEntry{kind = .Primitive, prim = cloned})
		return idx, true
	}

	heap_id := i64(val.value.(types.ref))
	if existing, ok := visited[heap_id]; ok {
		return existing, true
	}

	obj, exists := vm.heap.objects[heap_id]
	if !exists {
		return -1, false
	}

	my_idx := len(pool^)
	append(pool, heap.ConstEntry{})
	visited[heap_id] = my_idx

	switch x in obj {
	case ^heap.Array:
		elems := make([]int, len(x), arena)
		for item, i in x {
			cidx, ok := serialize_value_rec(vm, item, pc_to_label, pool, visited, arena)
			if !ok do return -1, false
			elems[i] = cidx
		}
		pool[my_idx] = heap.ConstEntry{kind = .Array, elems = elems}
		return my_idx, true

	case ^heap.List:
		elems := make([]int, len(x), arena)
		for item, i in x {
			cidx, ok := serialize_value_rec(vm, item, pc_to_label, pool, visited, arena)
			if !ok do return -1, false
			elems[i] = cidx
		}
		pool[my_idx] = heap.ConstEntry{kind = .List, elems = elems}
		return my_idx, true

	case ^heap.Struct:
		keys := make([dynamic]string, 0, len(x.fields), arena)
		for k in x.fields {
			append(&keys, k)
		}
		slice.sort(keys[:])
		fields := make([]heap.ConstField, len(keys), arena)
		for k, i in keys {
			cidx, ok := serialize_value_rec(vm, x.fields[k], pc_to_label, pool, visited, arena)
			if !ok do return -1, false
			fields[i] = heap.ConstField{name = strings.clone(k, arena), const_idx = cidx}
		}
		pool[my_idx] = heap.ConstEntry{
			kind     = .Struct,
			str_name = strings.clone(x.type_name, arena),
			fields   = fields,
		}
		return my_idx, true

	case ^heap.Variant:
		elems := make([]int, len(x.fields), arena)
		for item, i in x.fields {
			cidx, ok := serialize_value_rec(vm, item, pc_to_label, pool, visited, arena)
			if !ok do return -1, false
			elems[i] = cidx
		}
		pool[my_idx] = heap.ConstEntry{
			kind     = .Variant,
			str_name = strings.clone(x.tag, arena),
			elems    = elems,
		}
		return my_idx, true

	case ^heap.Closure:
		lbl, has_lbl := pc_to_label[int(x.func_pc)]
		if !has_lbl {
			return -1, false
		}
		elems := make([]int, len(x.captures), arena)
		for item, i in x.captures {
			cidx, ok := serialize_value_rec(vm, item, pc_to_label, pool, visited, arena)
			if !ok do return -1, false
			elems[i] = cidx
		}
		pool[my_idx] = heap.ConstEntry{
			kind     = .Closure,
			str_name = strings.clone(lbl, arena),
			elems    = elems,
		}
		return my_idx, true

	case ^heap.Cell:
		elems := make([]int, 1, arena)
		cidx, ok := serialize_value_rec(vm, x.value, pc_to_label, pool, visited, arena)
		if !ok do return -1, false
		elems[0] = cidx
		pool[my_idx] = heap.ConstEntry{kind = .Cell, elems = elems}
		return my_idx, true

	case ^heap.Map:
		return -1, false
	}
	return -1, false
}
