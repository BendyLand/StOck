package vm

import "base:intrinsics"
import "core:fmt"
import "core:math"
import "core:mem"
import "core:time"

import "../types"
import "../utils"

is_math_variant_tag :: proc(tag: string) -> bool {
	return tag == "Math#Module"
}

math_next_u64 :: proc(vm: ^VM) -> u64 {
	if !vm.rng_seeded {
		now_ns := u64(time.now()._nsec)
		vm.rng_state = now_ns ~ 0x9E3779B97F4A7C15
		vm.rng_seeded = true
	}
	vm.rng_state += 0x9E3779B97F4A7C15
	return mix_u64(vm.rng_state)
}

math_rint_f64 :: proc(x: f64) -> f64 {
	if math.is_nan(x) || math.is_inf(x, 0) || x == 0.0 {
		return x
	}
	fl := math.floor_f64(x)
	diff := x - fl
	if diff < 0.5 {
		return fl
	}
	if diff > 0.5 {
		return fl + 1.0
	}
	// Exact halfway: round to nearest even integer (IEEE-754 roundTiesToEven)
	if math.mod_f64(math.abs(fl), 2.0) == 0.0 {
		return fl
	}
	return fl + 1.0
}

math_cbrt_f64 :: proc(x: f64) -> f64 {
	if math.is_nan(x) || math.is_inf(x, 0) || x == 0.0 {
		return x
	}
	if x < 0.0 {
		return -math.pow_f64(-x, 1.0 / 3.0)
	}
	return math.pow_f64(x, 1.0 / 3.0)
}

math_floor_div :: proc(a, b: i64, vm: ^VM, allocator: mem.Allocator) -> i64 {
	if b == 0 {
		if comptime_abort(vm, "Math.floorDiv division by zero") do return 0
		assert_msg(false, "Math.floorDiv division by zero", vm, allocator)
	}
	if a == min(i64) && b == -1 {
		return min(i64)
	}
	q := a / b
	r := a % b
	if r != 0 && ((a ~ b) < 0) {
		q -= 1
	}
	return q
}

math_floor_mod :: proc(a, b: i64, vm: ^VM, allocator: mem.Allocator) -> i64 {
	if b == 0 {
		if comptime_abort(vm, "Math.floorMod division by zero") do return 0
		assert_msg(false, "Math.floorMod division by zero", vm, allocator)
	}
	return a - math_floor_div(a, b, vm, allocator) * b
}

math_gcd :: proc(a_in, b_in: i64) -> i64 {
	ua := u64(-a_in) if a_in < 0 else u64(a_in)
	ub := u64(-b_in) if b_in < 0 else u64(b_in)
	for ub != 0 {
		ua, ub = ub, ua % ub
	}
	return i64(ua)
}

math_pow_int :: proc(base_in, exp_in: i64, vm: ^VM, allocator: mem.Allocator) -> i64 {
	assert_msg(exp_in >= 0, "Math.powInt requires non-negative exponent", vm, allocator)
	result: i64 = 1
	b := base_in
	e := exp_in
	for e > 0 {
		if (e & 1) != 0 {
			result *= b
		}
		b *= b
		e >>= 1
	}
	return result
}

eval_math_property :: proc(member: string) -> (types.Data, bool) {
	switch member {
	case "PI", "Pi":
		return types.data(f64(math.PI), nil), true
	case "E":
		return types.data(f64(math.E), nil), true
	case "TAU", "Tau":
		return types.data(f64(math.TAU), nil), true
	case "SQRT2", "Sqrt2":
		return types.data(f64(math.SQRT_TWO), nil), true
	case "LN2", "Ln2":
		return types.data(f64(math.LN2), nil), true
	case "LN10", "Ln10":
		return types.data(f64(math.LN10), nil), true
	case "NaN":
		return types.data(math.nan_f64(), nil), true
	case "PositiveInfinity", "Inf":
		return types.data(math.inf_f64(1), nil), true
	case "NegativeInfinity", "NegInf":
		return types.data(math.inf_f64(-1), nil), true
	case "MaxInt":
		return types.data(i64(2147483647), nil), true
	case "MinInt":
		return types.data(i64(-2147483648), nil), true
	case "MaxLong":
		return types.data(max(i64), nil), true
	case "MinLong":
		return types.data(min(i64), nil), true
	case "MaxDouble":
		return types.data(max(f64), nil), true
	case "MinPositiveDouble":
		return types.data(f64(2.2250738585072014e-308), nil), true
	case "Epsilon":
		return types.data(f64(2.220446049250313e-16), nil), true
	case "toString":
		return types.Data{kind = string, value = "Math"}, true
	}
	return types.Data{}, false
}

handle_math_get_member :: proc(vm: ^VM, member: string, allocator: mem.Allocator) -> bool {
	if val, ok := eval_math_property(member); ok {
		push(vm, val)
		return false
	}
	fmt.eprintfln("Unknown Math member '%s'", member)
	vm_fatal_exit(vm)
}

handle_math_invoke_method :: proc(
	vm: ^VM,
	method_name: string,
	arity: int,
	allocator: mem.Allocator,
) -> bool {
	args := make([]types.Data, arity, allocator)
	for i := arity - 1; i >= 0; i -= 1 {
		args[i] = pop(vm, allocator)
	}
	_ = pop(vm, allocator) // pop receiver

	if arity == 0 {
		if prop_val, ok := eval_math_property(method_name); ok {
			push(vm, prop_val)
			return false
		}
		if method_name == "random" {
			if vm.comptime_mode {
				vm.comptime_aborted = true
				return true
			}
			// 53-bit uniform double in [0.0, 1.0)
			u := math_next_u64(vm) >> 11
			push(vm, types.data(f64(u) * (1.0 / 9007199254740992.0), nil))
			return false
		}
	}

	if arity == 1 {
		a := args[0]
		switch method_name {
		case "abs":
			if a.kind == i64 {
				iv := a.value.(i64)
				push(vm, types.data(-iv if iv < 0 else iv, nil))
			} else {
				push(vm, types.data(math.abs(to_math_f64(a)), nil))
			}
			return false
		case "signum", "sign":
			if a.kind == i64 {
				iv := a.value.(i64)
				s: i64 = -1 if iv < 0 else (1 if iv > 0 else 0)
				push(vm, types.data(s, nil))
			} else {
				fv := to_math_f64(a)
				if math.is_nan(fv) || fv == 0.0 {
					push(vm, types.data(fv, nil))
				} else {
					push(vm, types.data(f64(-1.0 if fv < 0.0 else 1.0), nil))
				}
			}
			return false
		case "sqrt":
			push(vm, types.data(math.sqrt_f64(to_math_f64(a)), nil))
			return false
		case "cbrt":
			push(vm, types.data(math_cbrt_f64(to_math_f64(a)), nil))
			return false
		case "exp":
			push(vm, types.data(math.exp_f64(to_math_f64(a)), nil))
			return false
		case "exp2":
			push(vm, types.data(math.pow_f64(2.0, to_math_f64(a)), nil))
			return false
		case "expm1":
			x := to_math_f64(a)
			res := (x + 0.5 * x * x + (x * x * x) / 6.0) if math.abs(x) < 1e-5 else (math.exp_f64(x) - 1.0)
			push(vm, types.data(res, nil))
			return false
		case "log":
			push(vm, types.data(math.ln_f64(to_math_f64(a)), nil))
			return false
		case "log10":
			push(vm, types.data(math.log10_f64(to_math_f64(a)), nil))
			return false
		case "log2":
			push(vm, types.data(math.log2_f64(to_math_f64(a)), nil))
			return false
		case "log1p":
			x := to_math_f64(a)
			res := (x - 0.5 * x * x + (x * x * x) / 3.0) if math.abs(x) < 1e-5 else math.ln_f64(1.0 + x)
			push(vm, types.data(res, nil))
			return false
		case "sin":
			push(vm, types.data(math.sin_f64(to_math_f64(a)), nil))
			return false
		case "cos":
			push(vm, types.data(math.cos_f64(to_math_f64(a)), nil))
			return false
		case "tan":
			push(vm, types.data(math.tan_f64(to_math_f64(a)), nil))
			return false
		case "asin":
			push(vm, types.data(math.asin_f64(to_math_f64(a)), nil))
			return false
		case "acos":
			push(vm, types.data(math.acos_f64(to_math_f64(a)), nil))
			return false
		case "atan":
			push(vm, types.data(math.atan2_f64(to_math_f64(a), 1.0), nil))
			return false
		case "sinh":
			x := to_math_f64(a)
			ax := math.abs(x)
			res: f64
			if math.is_nan(x) || math.is_inf(x, 0) {
				res = x
			} else if ax < 1e-5 {
				res = x + (x * x * x) / 6.0
			} else if ax > 20.0 {
				res = (-0.5 if x < 0.0 else 0.5) * math.exp_f64(ax)
			} else {
				res = 0.5 * (math.exp_f64(x) - math.exp_f64(-x))
			}
			push(vm, types.data(res, nil))
			return false
		case "cosh":
			x := to_math_f64(a)
			ax := math.abs(x)
			res := (0.5 * math.exp_f64(ax)) if ax > 20.0 else (0.5 * (math.exp_f64(x) + math.exp_f64(-x)))
			push(vm, types.data(res, nil))
			return false
		case "tanh":
			x := to_math_f64(a)
			ax := math.abs(x)
			res: f64
			if math.is_nan(x) {
				res = x
			} else if x > 20.0 {
				res = 1.0
			} else if x < -20.0 {
				res = -1.0
			} else if ax < 1e-5 {
				res = x - (x * x * x) / 3.0
			} else {
				e2 := math.exp_f64(2.0 * x)
				res = (e2 - 1.0) / (e2 + 1.0)
			}
			push(vm, types.data(res, nil))
			return false
		case "asinh":
			x := to_math_f64(a)
			sgn := -1.0 if x < 0.0 else 1.0
			ax := math.abs(x)
			push(vm, types.data(sgn * math.ln_f64(ax + math.sqrt_f64(ax * ax + 1.0)), nil))
			return false
		case "acosh":
			x := to_math_f64(a)
			push(vm, types.data(math.ln_f64(x + math.sqrt_f64(x - 1.0) * math.sqrt_f64(x + 1.0)), nil))
			return false
		case "atanh":
			x := to_math_f64(a)
			push(vm, types.data(0.5 * math.ln_f64((1.0 + x) / (1.0 - x)), nil))
			return false
		case "toRadians":
			push(vm, types.data(to_math_f64(a) * (math.PI / 180.0), nil))
			return false
		case "toDegrees":
			push(vm, types.data(to_math_f64(a) * (180.0 / math.PI), nil))
			return false
		case "floor":
			push(vm, types.data(math.floor_f64(to_math_f64(a)), nil))
			return false
		case "ceil":
			push(vm, types.data(math.ceil_f64(to_math_f64(a)), nil))
			return false
		case "trunc":
			push(vm, types.data(math.trunc_f64(to_math_f64(a)), nil))
			return false
		case "rint":
			push(vm, types.data(math_rint_f64(to_math_f64(a)), nil))
			return false
		case "round":
			fv := to_math_f64(a)
			if math.is_nan(fv) {
				push(vm, types.data(i64(0), nil))
			} else if fv >= f64(max(i64)) {
				push(vm, types.data(max(i64), nil))
			} else if fv <= f64(min(i64)) {
				push(vm, types.data(min(i64), nil))
			} else {
				push(vm, types.data(i64(math.floor_f64(fv + 0.5)), nil))
			}
			return false
		case "isNaN":
			push(vm, types.data(math.is_nan(to_math_f64(a)), nil))
			return false
		case "isInfinite":
			push(vm, types.data(math.is_inf(to_math_f64(a), 0), nil))
			return false
		case "isFinite":
			fv := to_math_f64(a)
			push(vm, types.data(!math.is_nan(fv) && !math.is_inf(fv, 0), nil))
			return false
		case "bitCount":
			uv := transmute(u64)utils.to_int(a.value)
			push(vm, types.data(i64(intrinsics.count_ones(uv)), nil))
			return false
		case "leadingZeros":
			uv := transmute(u64)utils.to_int(a.value)
			push(vm, types.data(i64(intrinsics.count_leading_zeros(uv)), nil))
			return false
		case "trailingZeros":
			uv := transmute(u64)utils.to_int(a.value)
			push(vm, types.data(i64(intrinsics.count_trailing_zeros(uv)), nil))
			return false
		case "highestOneBit":
			uv := transmute(u64)utils.to_int(a.value)
			if uv == 0 {
				push(vm, types.data(i64(0), nil))
			} else {
				shift := 63 - intrinsics.count_leading_zeros(uv)
				push(vm, types.data(transmute(i64)(u64(1) << shift), nil))
			}
			return false
		case "lowestOneBit":
			iv := utils.to_int(a.value)
			push(vm, types.data(iv & (-iv), nil))
			return false
		case "nextPowerOfTwo":
			iv := utils.to_int(a.value)
			if iv <= 1 {
				push(vm, types.data(i64(1), nil))
			} else {
				uv := transmute(u64)(iv - 1)
				shift := 64 - intrinsics.count_leading_zeros(uv)
				res := u64(1) << shift if shift < 64 else u64(0)
				push(vm, types.data(transmute(i64)res, nil))
			}
			return false
		case "setSeed":
			if vm.comptime_mode {
				vm.comptime_aborted = true
				return true
			}
			vm.rng_state = transmute(u64)utils.to_int(a.value)
			vm.rng_seeded = true
			push(vm, types.data(nil, nil))
			return false
		case "randomInt":
			if vm.comptime_mode {
				vm.comptime_aborted = true
				return true
			}
			bound := utils.to_int(a.value)
			assert_msg(bound > 0, "Math.randomInt bound must be positive", vm, allocator)
			push(vm, types.data(i64(math_next_u64(vm) % u64(bound)), nil))
			return false
		case "shuffle":
			if vm.comptime_mode {
				vm.comptime_aborted = true
				return true
			}
			elems := extract_seq_slice(vm, a, allocator)
			n := len(elems)
			out := make([]types.Data, n, allocator)
			if n > 0 {
				copy(out, elems)
				for i := n - 1; i > 0; i -= 1 {
					j := int(math_next_u64(vm) % u64(i + 1))
					out[i], out[j] = out[j], out[i]
				}
			}
			push(vm, make_list_from_slice(vm, out))
			return false
		case "sample", "choice":
			if vm.comptime_mode {
				vm.comptime_aborted = true
				return true
			}
			elems := extract_seq_slice(vm, a, allocator)
			if len(elems) == 0 {
				push(vm, alloc_none_variant(vm))
			} else {
				idx := int(math_next_u64(vm) % u64(len(elems)))
				push(vm, alloc_some_variant(vm, elems[idx]))
			}
			return false
		}
	}

	if arity == 2 {
		a := args[0]
		b := args[1]
		switch method_name {
		case "min":
			if a.kind == i64 && b.kind == i64 {
				ia := a.value.(i64)
				ib := b.value.(i64)
				push(vm, types.data(ia if ia <= ib else ib, nil))
			} else {
				fa := to_math_f64(a)
				fb := to_math_f64(b)
				if math.is_nan(fa) || math.is_nan(fb) {
					push(vm, types.data(math.nan_f64(), nil))
				} else {
					push(vm, types.data(fa if fa <= fb else fb, nil))
				}
			}
			return false
		case "max":
			if a.kind == i64 && b.kind == i64 {
				ia := a.value.(i64)
				ib := b.value.(i64)
				push(vm, types.data(ia if ia >= ib else ib, nil))
			} else {
				fa := to_math_f64(a)
				fb := to_math_f64(b)
				if math.is_nan(fa) || math.is_nan(fb) {
					push(vm, types.data(math.nan_f64(), nil))
				} else {
					push(vm, types.data(fa if fa >= fb else fb, nil))
				}
			}
			return false
		case "pow":
			push(vm, types.data(math.pow_f64(to_math_f64(a), to_math_f64(b)), nil))
			return false
		case "powOp":
			if a.kind == i64 && b.kind == i64 && b.value.(i64) >= 0 {
				push(vm, types.data(math_pow_int(a.value.(i64), b.value.(i64), vm, allocator), nil))
			} else {
				push(vm, types.data(math.pow_f64(to_math_f64(a), to_math_f64(b)), nil))
			}
			return false
		case "powInt":
			push(vm, types.data(math_pow_int(utils.to_int(a.value), utils.to_int(b.value), vm, allocator), nil))
			return false
		case "hypot":
			push(vm, types.data(math.hypot_f64(to_math_f64(a), to_math_f64(b)), nil))
			return false
		case "atan2":
			push(vm, types.data(math.atan2_f64(to_math_f64(a), to_math_f64(b)), nil))
			return false
		case "copySign":
			push(vm, types.data(math.copy_sign_f64(to_math_f64(a), to_math_f64(b)), nil))
			return false
		case "IEEEremainder":
			f1 := to_math_f64(a)
			f2 := to_math_f64(b)
			push(vm, types.data(f1 - math_rint_f64(f1 / f2) * f2, nil))
			return false
		case "scalb":
			d := to_math_f64(a)
			sf := utils.to_int(b.value)
			push(vm, types.data(d * math.pow_f64(2.0, f64(sf)), nil))
			return false
		case "floorDiv":
			push(vm, types.data(math_floor_div(utils.to_int(a.value), utils.to_int(b.value), vm, allocator), nil))
			return false
		case "floorMod":
			push(vm, types.data(math_floor_mod(utils.to_int(a.value), utils.to_int(b.value), vm, allocator), nil))
			return false
		case "gcd":
			push(vm, types.data(math_gcd(utils.to_int(a.value), utils.to_int(b.value)), nil))
			return false
		case "lcm":
			ia := utils.to_int(a.value)
			ib := utils.to_int(b.value)
			if ia == 0 || ib == 0 {
				push(vm, types.data(i64(0), nil))
			} else {
				g := math_gcd(ia, ib)
				prod := (ia / g) * ib
				push(vm, types.data(-prod if prod < 0 else prod, nil))
			}
			return false
		case "randomBetween":
			if vm.comptime_mode {
				vm.comptime_aborted = true
				return true
			}
			if a.kind == f64 || b.kind == f64 {
				lo := to_math_f64(a)
				hi := to_math_f64(b)
				assert_msg(hi > lo, "Math.randomBetween requires hi > lo", vm, allocator)
				unit := f64(math_next_u64(vm) >> 11) * (1.0 / 9007199254740992.0)
				push(vm, types.data(lo + (hi - lo) * unit, nil))
			} else {
				lo := utils.to_int(a.value)
				hi := utils.to_int(b.value)
				assert_msg(hi > lo, "Math.randomBetween requires hi > lo", vm, allocator)
				span := u64(hi - lo)
				push(vm, types.data(lo + i64(math_next_u64(vm) % span), nil))
			}
			return false
		case "sample":
			if vm.comptime_mode {
				vm.comptime_aborted = true
				return true
			}
			elems := extract_seq_slice(vm, a, allocator)
			k := int(utils.to_int(b.value))
			assert_msg(k >= 0, "Math.sample count must be non-negative", vm, allocator)
			n := len(elems)
			take := min(k, n)
			if take == 0 {
				push(vm, make_list_from_slice(vm, nil))
				return false
			}
			pool := make([]types.Data, n, allocator)
			copy(pool, elems)
			for i in 0 ..< take {
				j := i + int(math_next_u64(vm) % u64(n - i))
				pool[i], pool[j] = pool[j], pool[i]
			}
			push(vm, make_list_from_slice(vm, pool[:take]))
			return false
		}
	}

	if arity == 3 {
		a := args[0]
		b := args[1]
		c := args[2]
		switch method_name {
		case "clamp":
			if a.kind == i64 && b.kind == i64 && c.kind == i64 {
				iv := a.value.(i64)
				lo := b.value.(i64)
				hi := c.value.(i64)
				assert_msg(lo <= hi, "Math.clamp requires min <= max", vm, allocator)
				res := lo if iv < lo else (hi if iv > hi else iv)
				push(vm, types.data(res, nil))
			} else {
				fv := to_math_f64(a)
				lo := to_math_f64(b)
				hi := to_math_f64(c)
				assert_msg(lo <= hi, "Math.clamp requires min <= max", vm, allocator)
				if math.is_nan(fv) || math.is_nan(lo) || math.is_nan(hi) {
					push(vm, types.data(math.nan_f64(), nil))
				} else {
					res := lo if fv < lo else (hi if fv > hi else fv)
					push(vm, types.data(res, nil))
				}
			}
			return false
		case "fma":
			push(vm, types.data(to_math_f64(a) * to_math_f64(b) + to_math_f64(c), nil))
			return false
		case "lerp":
			fa := to_math_f64(a)
			fb := to_math_f64(b)
			ft := to_math_f64(c)
			push(vm, types.data(fa + ft * (fb - fa), nil))
			return false
		}
	}

	fmt.eprintfln("Unknown Math method: %s/%d", method_name, arity)
	vm_fatal_exit(vm)
}
