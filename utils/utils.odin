package utils

import "core:fmt"
import "core:mem"
import "core:mem/virtual"
import "core:os"

import "../ops"
import "../types"

to_int :: proc(val: types.DataType) -> i64 {
	result: i64
	#partial switch res in val {
	case i64:
		result = res
	case types.ref:
		result = i64(res)
	case:
		result = 0
	}
	return result
}

to_ref :: proc(val: types.DataType) -> (i64, bool) {
	#partial switch res in val {
	case types.ref:
		return i64(res), true
	case i64:
		return res, true
	case:
		return 0, false
	}
}

to_float :: proc(val: types.DataType) -> f64 {
	result: f64
	#partial switch res in val {
	case f64:
		result = res
	case i64:
		result = f64(res)
	case:
		result = 0
	}
	return result
}

to_bool :: proc(val: types.DataType) -> bool {
	result: bool
	#partial switch res in val {
	case bool:
		result = res
	case:
		result = false
	}
	return result
}

to_char :: proc(val: types.DataType) -> rune {
	result: rune
	#partial switch res in val {
	case rune:
		result = res
	case:
		result = 0
	}
	return result
}

to_string :: proc(val: types.DataType) -> string {
	result: string
	#partial switch res in val {
	case string:
		result = res
	case:
		result = ""
	}
	return result
}

opcode_to_string :: proc(code: ops.OpCode) -> string {
	switch code {
	case .Push:            return "Push"
	case .PushConst:       return "PushConst"
	case .Pop:             return "Pop"
	case .Dup:             return "Dup"
	case .Swap:            return "Swap"
	case .Over:            return "Over"
	case .Rot:             return "Rot"
	case .Jump:            return "Jump"
	case .JumpIf:          return "JumpIf"
	case .JumpIfNot:       return "JumpIfNot"
	case .Call:            return "Call"
	case .Return:          return "Return"
	case .Store:           return "Store"
	case .Load:            return "Load"
	case .LoadLocal:       return "LoadLocal"
	case .StoreLocal:      return "StoreLocal"
	case .MakeClosure:     return "MakeClosure"
	case .CallClosure:     return "CallClosure"
	case .LoadUpvalue:     return "LoadUpvalue"
	case .MakeCell:        return "MakeCell"
	case .GetCell:         return "GetCell"
	case .SetCell:         return "SetCell"
	case .Input:           return "Input"
	case .Assert:          return "Assert"
	case .Noop:            return "Noop"
	case .Add:             return "Add"
	case .Sub:             return "Sub"
	case .Mult:            return "Mult"
	case .Div:             return "Div"
	case .Mod:             return "Mod"
	case .Sqrt:            return "Sqrt"
	case .PopPrint:        return "PopPrint"
	case .Print:           return "Print"
	case .PrintLn:         return "PrintLn"
	case .PrintRaw:        return "PrintRaw"
	case .Halt:            return "Halt"
	case .Neg:             return "Neg"
	case .Eq:              return "Eq"
	case .Neq:             return "Neq"
	case .Lt:              return "Lt"
	case .Le:              return "Le"
	case .Gt:              return "Gt"
	case .Ge:              return "Ge"
	case .Not:             return "Not"
	case .And:             return "And"
	case .Or:              return "Or"
	case .MakeArray:       return "MakeArray"
	case .NewArray:        return "NewArray"
	case .MakeMap:         return "MakeMap"
	case .MakeStruct:      return "MakeStruct"
	case .MakeVariant:     return "MakeVariant"
	case .MatchTag:        return "MatchTag"
	case .GetVariantField: return "GetVariantField"
	case .MakeList:        return "MakeList"
	case .ListCons:        return "ListCons"
	case .ListReverse:     return "ListReverse"
	case .GetField:        return "GetField"
	case .SetField:        return "SetField"
	case .GetMember:       return "GetMember"
	case .InvokeMethod:    return "InvokeMethod"
	case .CallValue:       return "CallValue"
	case .GetIndex:        return "GetIndex"
	case .SetIndex:        return "SetIndex"
	case .Len:             return "Len"
	case .StrCharAt:       return "StrCharAt"
	case .StrSlice:        return "StrSlice"
	case .ToString:        return "ToString"
	case .ToInt:           return "ToInt"
	case .ToFloat:         return "ToFloat"
	case .BitAnd:          return "BitAnd"
	case .BitOr:           return "BitOr"
	case .BitXor:          return "BitXor"
	case .BitNot:          return "BitNot"
	case .Shl:             return "Shl"
	case .Shr:             return "Shr"
	case .UShr:            return "UShr"
	case .MarkFrameBase:   return "MarkFrameBase"
	case .CopyStruct:      return "CopyStruct"
	case .MatchTuple:      return "MatchTuple"
	case .MatchListMinLen: return "MatchListMinLen"
	case .MatchListExact:  return "MatchListExact"
	case .IsType:          return "IsType"
	}
	return "Noop"
}

find_data_type :: proc(data: types.DataType) -> typeid {
	switch _ in data {
	case nil:       return nil
	case i64:       return i64
	case f64:       return f64
	case rune:      return rune
	case string:    return string
	case bool:      return bool
	case types.ref: return types.ref
	}
	return nil
}

my_assert :: proc(condition: bool, message: string, file: string = #file, line: int = #line) {
	if !condition {
		fmt.eprintfln("Assertion failed on line %d:\nMessage: %s", line, message)
		os.exit(1)
	}
}

// Caller must free return value
make_arena :: proc() -> ^virtual.Arena {
	result := new(virtual.Arena)
	err := virtual.arena_init_growing(result)
	if err != nil {
		fmt.eprintfln("Unable to inititialize arena: %v", err)
		os.exit(1)
	}
	return result
}
