"""Pure-Python WebAssembly binary decoder and disassembler.

Decodes Core Wasm, Wasm64 (memory64/table64), multi-memory, custom page sizes,
sign-extension, tail-call, reference-types, bulk-memory/saturating-trunc (0xfc),
128-bit SIMD (0xfd), and atomics (0xfe) instructions emitted by goosew.
"""

from __future__ import annotations

from dataclasses import dataclass, field
import struct
from typing import Dict, List, Optional, Sequence, Tuple


class WasmDecodeError(ValueError):
    """Raised when a WebAssembly binary cannot be decoded."""


SECTION_NAMES: Dict[int, str] = {
    0: "custom",
    1: "type",
    2: "import",
    3: "function",
    4: "table",
    5: "memory",
    6: "global",
    7: "export",
    8: "start",
    9: "element",
    10: "code",
    11: "data",
    12: "datacount",
    13: "tag",
}

VALTYPE_NAMES: Dict[int, str] = {
    0x7F: "i32",
    0x7E: "i64",
    0x7D: "f32",
    0x7C: "f64",
    0x7B: "v128",
    0x70: "funcref",
    0x6F: "externref",
    0x6E: "anyref",
    0x6D: "eqref",
    0x6C: "i31ref",
    0x6B: "structref",
    0x6A: "arrayref",
    0x69: "exnref",
    0x73: "nofunc",
    0x72: "noextern",
    0x71: "none",
}

IMPORT_EXPORT_KINDS: Dict[int, str] = {
    0: "func",
    1: "table",
    2: "memory",
    3: "global",
    4: "tag",
}


# Core single-byte opcodes: opcode -> (mnemonic, immediate_kind, category)
# Immediate kinds:
#   ""           : none
#   "bt"         : blocktype
#   "u32"        : single u32 LEB (labelidx / localidx / globalidx / tableidx / funcidx / memidx)
#   "u32_u32"    : two u32 LEBs (call_indirect: typeidx, tableidx)
#   "br_table"   : vec(u32) + u32
#   "select_t"   : vec(valtype)
#   "memarg"     : align (bit 6 => memidx u32), offset (u64)
#   "i32"        : s32 LEB
#   "i64"        : s64 LEB
#   "f32"        : 4-byte IEEE-754 float
#   "f64"        : 8-byte IEEE-754 double
#   "heaptype"   : s33 heap type
CORE_OPCODES: Dict[int, Tuple[str, str, str]] = {
    # Control
    0x00: ("unreachable", "", "control"),
    0x01: ("nop", "", "control"),
    0x02: ("block", "bt", "control"),
    0x03: ("loop", "bt", "loops"),
    0x04: ("if", "bt", "control"),
    0x05: ("else", "", "control"),
    0x0B: ("end", "", "control"),
    0x0C: ("br", "u32", "branches"),
    0x0D: ("br_if", "u32", "branches"),
    0x0E: ("br_table", "br_table", "branches"),
    0x0F: ("return", "", "control"),
    0x10: ("call", "u32", "calls"),
    0x11: ("call_indirect", "u32_u32", "calls"),
    0x12: ("return_call", "u32", "calls"),
    0x13: ("return_call_indirect", "u32_u32", "calls"),
    0x14: ("call_ref", "u32", "calls"),
    0x15: ("return_call_ref", "u32", "calls"),
    # Parametric
    0x1A: ("drop", "", "control"),
    0x1B: ("select", "", "control"),
    0x1C: ("select", "select_t", "control"),
    # Variable / Table
    0x20: ("local.get", "u32", "locals_globals"),
    0x21: ("local.set", "u32", "locals_globals"),
    0x22: ("local.tee", "u32", "locals_globals"),
    0x23: ("global.get", "u32", "locals_globals"),
    0x24: ("global.set", "u32", "locals_globals"),
    0x25: ("table.get", "u32", "locals_globals"),
    0x26: ("table.set", "u32", "locals_globals"),
    # Memory
    0x28: ("i32.load", "memarg", "memory"),
    0x29: ("i64.load", "memarg", "memory"),
    0x2A: ("f32.load", "memarg", "memory"),
    0x2B: ("f64.load", "memarg", "memory"),
    0x2C: ("i32.load8_s", "memarg", "memory"),
    0x2D: ("i32.load8_u", "memarg", "memory"),
    0x2E: ("i32.load16_s", "memarg", "memory"),
    0x2F: ("i32.load16_u", "memarg", "memory"),
    0x30: ("i64.load8_s", "memarg", "memory"),
    0x31: ("i64.load8_u", "memarg", "memory"),
    0x32: ("i64.load16_s", "memarg", "memory"),
    0x33: ("i64.load16_u", "memarg", "memory"),
    0x34: ("i64.load32_s", "memarg", "memory"),
    0x35: ("i64.load32_u", "memarg", "memory"),
    0x36: ("i32.store", "memarg", "memory"),
    0x37: ("i64.store", "memarg", "memory"),
    0x38: ("f32.store", "memarg", "memory"),
    0x39: ("f64.store", "memarg", "memory"),
    0x3A: ("i32.store8", "memarg", "memory"),
    0x3B: ("i32.store16", "memarg", "memory"),
    0x3C: ("i64.store8", "memarg", "memory"),
    0x3D: ("i64.store16", "memarg", "memory"),
    0x3E: ("i64.store32", "memarg", "memory"),
    0x3F: ("memory.size", "u32", "memory"),
    0x40: ("memory.grow", "u32", "memory"),
    # Constants
    0x41: ("i32.const", "i32", "constants"),
    0x42: ("i64.const", "i64", "constants"),
    0x43: ("f32.const", "f32", "constants"),
    0x44: ("f64.const", "f64", "constants"),
    # Numeric comparisons
    0x45: ("i32.eqz", "", "arithmetic"),
    0x46: ("i32.eq", "", "arithmetic"),
    0x47: ("i32.ne", "", "arithmetic"),
    0x48: ("i32.lt_s", "", "arithmetic"),
    0x49: ("i32.lt_u", "", "arithmetic"),
    0x4A: ("i32.gt_s", "", "arithmetic"),
    0x4B: ("i32.gt_u", "", "arithmetic"),
    0x4C: ("i32.le_s", "", "arithmetic"),
    0x4D: ("i32.le_u", "", "arithmetic"),
    0x4E: ("i32.ge_s", "", "arithmetic"),
    0x4F: ("i32.ge_u", "", "arithmetic"),
    0x50: ("i64.eqz", "", "arithmetic"),
    0x51: ("i64.eq", "", "arithmetic"),
    0x52: ("i64.ne", "", "arithmetic"),
    0x53: ("i64.lt_s", "", "arithmetic"),
    0x54: ("i64.lt_u", "", "arithmetic"),
    0x55: ("i64.gt_s", "", "arithmetic"),
    0x56: ("i64.gt_u", "", "arithmetic"),
    0x57: ("i64.le_s", "", "arithmetic"),
    0x58: ("i64.le_u", "", "arithmetic"),
    0x59: ("i64.ge_s", "", "arithmetic"),
    0x5A: ("i64.ge_u", "", "arithmetic"),
    0x5B: ("f32.eq", "", "arithmetic"),
    0x5C: ("f32.ne", "", "arithmetic"),
    0x5D: ("f32.lt", "", "arithmetic"),
    0x5E: ("f32.gt", "", "arithmetic"),
    0x5F: ("f32.le", "", "arithmetic"),
    0x60: ("f32.ge", "", "arithmetic"),
    0x61: ("f64.eq", "", "arithmetic"),
    0x62: ("f64.ne", "", "arithmetic"),
    0x63: ("f64.lt", "", "arithmetic"),
    0x64: ("f64.gt", "", "arithmetic"),
    0x65: ("f64.le", "", "arithmetic"),
    0x66: ("f64.ge", "", "arithmetic"),
    # i32 arithmetic
    0x67: ("i32.clz", "", "arithmetic"),
    0x68: ("i32.ctz", "", "arithmetic"),
    0x69: ("i32.popcnt", "", "arithmetic"),
    0x6A: ("i32.add", "", "arithmetic"),
    0x6B: ("i32.sub", "", "arithmetic"),
    0x6C: ("i32.mul", "", "arithmetic"),
    0x6D: ("i32.div_s", "", "arithmetic"),
    0x6E: ("i32.div_u", "", "arithmetic"),
    0x6F: ("i32.rem_s", "", "arithmetic"),
    0x70: ("i32.rem_u", "", "arithmetic"),
    0x71: ("i32.and", "", "arithmetic"),
    0x72: ("i32.or", "", "arithmetic"),
    0x73: ("i32.xor", "", "arithmetic"),
    0x74: ("i32.shl", "", "arithmetic"),
    0x75: ("i32.shr_s", "", "arithmetic"),
    0x76: ("i32.shr_u", "", "arithmetic"),
    0x77: ("i32.rotl", "", "arithmetic"),
    0x78: ("i32.rotr", "", "arithmetic"),
    # i64 arithmetic
    0x79: ("i64.clz", "", "arithmetic"),
    0x7A: ("i64.ctz", "", "arithmetic"),
    0x7B: ("i64.popcnt", "", "arithmetic"),
    0x7C: ("i64.add", "", "arithmetic"),
    0x7D: ("i64.sub", "", "arithmetic"),
    0x7E: ("i64.mul", "", "arithmetic"),
    0x7F: ("i64.div_s", "", "arithmetic"),
    0x80: ("i64.div_u", "", "arithmetic"),
    0x81: ("i64.rem_s", "", "arithmetic"),
    0x82: ("i64.rem_u", "", "arithmetic"),
    0x83: ("i64.and", "", "arithmetic"),
    0x84: ("i64.or", "", "arithmetic"),
    0x85: ("i64.xor", "", "arithmetic"),
    0x86: ("i64.shl", "", "arithmetic"),
    0x87: ("i64.shr_s", "", "arithmetic"),
    0x88: ("i64.shr_u", "", "arithmetic"),
    0x89: ("i64.rotl", "", "arithmetic"),
    0x8A: ("i64.rotr", "", "arithmetic"),
    # f32 arithmetic
    0x8B: ("f32.abs", "", "arithmetic"),
    0x8C: ("f32.neg", "", "arithmetic"),
    0x8D: ("f32.ceil", "", "arithmetic"),
    0x8E: ("f32.floor", "", "arithmetic"),
    0x8F: ("f32.trunc", "", "arithmetic"),
    0x90: ("f32.nearest", "", "arithmetic"),
    0x91: ("f32.sqrt", "", "arithmetic"),
    0x92: ("f32.add", "", "arithmetic"),
    0x93: ("f32.sub", "", "arithmetic"),
    0x94: ("f32.mul", "", "arithmetic"),
    0x95: ("f32.div", "", "arithmetic"),
    0x96: ("f32.min", "", "arithmetic"),
    0x97: ("f32.max", "", "arithmetic"),
    0x98: ("f32.copysign", "", "arithmetic"),
    # f64 arithmetic
    0x99: ("f64.abs", "", "arithmetic"),
    0x9A: ("f64.neg", "", "arithmetic"),
    0x9B: ("f64.ceil", "", "arithmetic"),
    0x9C: ("f64.floor", "", "arithmetic"),
    0x9D: ("f64.trunc", "", "arithmetic"),
    0x9E: ("f64.nearest", "", "arithmetic"),
    0x9F: ("f64.sqrt", "", "arithmetic"),
    0xA0: ("f64.add", "", "arithmetic"),
    0xA1: ("f64.sub", "", "arithmetic"),
    0xA2: ("f64.mul", "", "arithmetic"),
    0xA3: ("f64.div", "", "arithmetic"),
    0xA4: ("f64.min", "", "arithmetic"),
    0xA5: ("f64.max", "", "arithmetic"),
    0xA6: ("f64.copysign", "", "arithmetic"),
    # Conversions
    0xA7: ("i32.wrap_i64", "", "arithmetic"),
    0xA8: ("i32.trunc_f32_s", "", "arithmetic"),
    0xA9: ("i32.trunc_f32_u", "", "arithmetic"),
    0xAA: ("i32.trunc_f64_s", "", "arithmetic"),
    0xAB: ("i32.trunc_f64_u", "", "arithmetic"),
    0xAC: ("i64.extend_i32_s", "", "arithmetic"),
    0xAD: ("i64.extend_i32_u", "", "arithmetic"),
    0xAE: ("i64.trunc_f32_s", "", "arithmetic"),
    0xAF: ("i64.trunc_f32_u", "", "arithmetic"),
    0xB0: ("i64.trunc_f64_s", "", "arithmetic"),
    0xB1: ("i64.trunc_f64_u", "", "arithmetic"),
    0xB2: ("f32.convert_i32_s", "", "arithmetic"),
    0xB3: ("f32.convert_i32_u", "", "arithmetic"),
    0xB4: ("f32.convert_i64_s", "", "arithmetic"),
    0xB5: ("f32.convert_i64_u", "", "arithmetic"),
    0xB6: ("f32.demote_f64", "", "arithmetic"),
    0xB7: ("f64.convert_i32_s", "", "arithmetic"),
    0xB8: ("f64.convert_i32_u", "", "arithmetic"),
    0xB9: ("f64.convert_i64_s", "", "arithmetic"),
    0xBA: ("f64.convert_i64_u", "", "arithmetic"),
    0xBB: ("f64.promote_f32", "", "arithmetic"),
    0xBC: ("i32.reinterpret_f32", "", "arithmetic"),
    0xBD: ("i64.reinterpret_f64", "", "arithmetic"),
    0xBE: ("f32.reinterpret_i32", "", "arithmetic"),
    0xBF: ("f64.reinterpret_i64", "", "arithmetic"),
    # Sign-extension
    0xC0: ("i32.extend8_s", "", "arithmetic"),
    0xC1: ("i32.extend16_s", "", "arithmetic"),
    0xC2: ("i64.extend8_s", "", "arithmetic"),
    0xC3: ("i64.extend16_s", "", "arithmetic"),
    0xC4: ("i64.extend32_s", "", "arithmetic"),
    # Reference types
    0xD0: ("ref.null", "heaptype", "constants"),
    0xD1: ("ref.is_null", "", "arithmetic"),
    0xD2: ("ref.func", "u32", "constants"),
    0xD3: ("ref.eq", "", "arithmetic"),
    0xD4: ("ref.as_non_null", "", "control"),
    0xD5: ("br_on_null", "u32", "branches"),
    0xD6: ("br_on_non_null", "u32", "branches"),
}

FC_OPCODES: Dict[int, Tuple[str, str, str]] = {
    0: ("i32.trunc_sat_f32_s", "", "arithmetic"),
    1: ("i32.trunc_sat_f32_u", "", "arithmetic"),
    2: ("i32.trunc_sat_f64_s", "", "arithmetic"),
    3: ("i32.trunc_sat_f64_u", "", "arithmetic"),
    4: ("i64.trunc_sat_f32_s", "", "arithmetic"),
    5: ("i64.trunc_sat_f32_u", "", "arithmetic"),
    6: ("i64.trunc_sat_f64_s", "", "arithmetic"),
    7: ("i64.trunc_sat_f64_u", "", "arithmetic"),
    8: ("memory.init", "u32_u32", "memory"),
    9: ("data.drop", "u32", "memory"),
    10: ("memory.copy", "u32_u32", "memory"),
    11: ("memory.fill", "u32", "memory"),
    12: ("table.init", "u32_u32", "locals_globals"),
    13: ("elem.drop", "u32", "locals_globals"),
    14: ("table.copy", "u32_u32", "locals_globals"),
    15: ("table.grow", "u32", "locals_globals"),
    16: ("table.size", "u32", "locals_globals"),
    17: ("table.fill", "u32", "locals_globals"),
}

# Standard 128-bit SIMD (0xfd prefix) opcodes: subop -> (mnemonic, imm_kind)
SIMD_OPCODES: Dict[int, Tuple[str, str]] = {
    0: ("v128.load", "memarg"),
    1: ("v128.load8x8_s", "memarg"),
    2: ("v128.load8x8_u", "memarg"),
    3: ("v128.load16x4_s", "memarg"),
    4: ("v128.load16x4_u", "memarg"),
    5: ("v128.load32x2_s", "memarg"),
    6: ("v128.load32x2_u", "memarg"),
    7: ("v128.load8_splat", "memarg"),
    8: ("v128.load16_splat", "memarg"),
    9: ("v128.load32_splat", "memarg"),
    10: ("v128.load64_splat", "memarg"),
    11: ("v128.store", "memarg"),
    12: ("v128.const", "v128"),
    13: ("i8x16.shuffle", "lanes16"),
    14: ("i8x16.swizzle", ""),
    15: ("i8x16.splat", ""),
    16: ("i16x8.splat", ""),
    17: ("i32x4.splat", ""),
    18: ("i64x2.splat", ""),
    19: ("f32x4.splat", ""),
    20: ("f64x2.splat", ""),
    21: ("i8x16.extract_lane_s", "lane"),
    22: ("i8x16.extract_lane_u", "lane"),
    23: ("i8x16.replace_lane", "lane"),
    24: ("i16x8.extract_lane_s", "lane"),
    25: ("i16x8.extract_lane_u", "lane"),
    26: ("i16x8.replace_lane", "lane"),
    27: ("i32x4.extract_lane", "lane"),
    28: ("i32x4.replace_lane", "lane"),
    29: ("i64x2.extract_lane", "lane"),
    30: ("i64x2.replace_lane", "lane"),
    31: ("f32x4.extract_lane", "lane"),
    32: ("f32x4.replace_lane", "lane"),
    33: ("f64x2.extract_lane", "lane"),
    34: ("f64x2.replace_lane", "lane"),
    35: ("i8x16.eq", ""),
    36: ("i8x16.ne", ""),
    37: ("i8x16.lt_s", ""),
    38: ("i8x16.lt_u", ""),
    39: ("i8x16.gt_s", ""),
    40: ("i8x16.gt_u", ""),
    41: ("i8x16.le_s", ""),
    42: ("i8x16.le_u", ""),
    43: ("i8x16.ge_s", ""),
    44: ("i8x16.ge_u", ""),
    45: ("i16x8.eq", ""),
    46: ("i16x8.ne", ""),
    47: ("i16x8.lt_s", ""),
    48: ("i16x8.lt_u", ""),
    49: ("i16x8.gt_s", ""),
    50: ("i16x8.gt_u", ""),
    51: ("i16x8.le_s", ""),
    52: ("i16x8.le_u", ""),
    53: ("i16x8.ge_s", ""),
    54: ("i16x8.ge_u", ""),
    55: ("i32x4.eq", ""),
    56: ("i32x4.ne", ""),
    57: ("i32x4.lt_s", ""),
    58: ("i32x4.lt_u", ""),
    59: ("i32x4.gt_s", ""),
    60: ("i32x4.gt_u", ""),
    61: ("i32x4.le_s", ""),
    62: ("i32x4.le_u", ""),
    63: ("i32x4.ge_s", ""),
    64: ("i32x4.ge_u", ""),
    65: ("f32x4.eq", ""),
    66: ("f32x4.ne", ""),
    67: ("f32x4.lt", ""),
    68: ("f32x4.gt", ""),
    69: ("f32x4.le", ""),
    70: ("f32x4.ge", ""),
    71: ("f64x2.eq", ""),
    72: ("f64x2.ne", ""),
    73: ("f64x2.lt", ""),
    74: ("f64x2.gt", ""),
    75: ("f64x2.le", ""),
    76: ("f64x2.ge", ""),
    77: ("v128.not", ""),
    78: ("v128.and", ""),
    79: ("v128.andnot", ""),
    80: ("v128.or", ""),
    81: ("v128.xor", ""),
    82: ("v128.bitselect", ""),
    83: ("v128.any_true", ""),
    84: ("v128.load8_lane", "memarg_lane"),
    85: ("v128.load16_lane", "memarg_lane"),
    86: ("v128.load32_lane", "memarg_lane"),
    87: ("v128.load64_lane", "memarg_lane"),
    88: ("v128.store8_lane", "memarg_lane"),
    89: ("v128.store16_lane", "memarg_lane"),
    90: ("v128.store32_lane", "memarg_lane"),
    91: ("v128.store64_lane", "memarg_lane"),
    92: ("v128.load32_zero", "memarg"),
    93: ("v128.load64_zero", "memarg"),
    94: ("f32x4.demote_f64x2_zero", ""),
    95: ("f64x2.promote_low_f32x4", ""),
    96: ("i8x16.abs", ""),
    97: ("i8x16.neg", ""),
    98: ("i8x16.popcnt", ""),
    99: ("i8x16.all_true", ""),
    100: ("i8x16.bitmask", ""),
    101: ("i8x16.narrow_i16x8_s", ""),
    102: ("i8x16.narrow_i16x8_u", ""),
    103: ("f32x4.ceil", ""),
    104: ("f32x4.floor", ""),
    105: ("f32x4.trunc", ""),
    106: ("f32x4.nearest", ""),
    107: ("i8x16.shl", ""),
    108: ("i8x16.shr_s", ""),
    109: ("i8x16.shr_u", ""),
    110: ("i8x16.add", ""),
    111: ("i8x16.add_sat_s", ""),
    112: ("i8x16.add_sat_u", ""),
    113: ("i8x16.sub", ""),
    114: ("i8x16.sub_sat_s", ""),
    115: ("i8x16.sub_sat_u", ""),
    116: ("f64x2.ceil", ""),
    117: ("f64x2.floor", ""),
    118: ("i8x16.min_s", ""),
    119: ("i8x16.min_u", ""),
    120: ("i8x16.max_s", ""),
    121: ("i8x16.max_u", ""),
    122: ("f64x2.trunc", ""),
    123: ("i8x16.avgr_u", ""),
    124: ("i16x8.extadd_pairwise_i8x16_s", ""),
    125: ("i16x8.extadd_pairwise_i8x16_u", ""),
    126: ("i32x4.extadd_pairwise_i16x8_s", ""),
    127: ("i32x4.extadd_pairwise_i16x8_u", ""),
    128: ("i16x8.abs", ""),
    129: ("i16x8.neg", ""),
    130: ("i16x8.q15mulr_sat_s", ""),
    131: ("i16x8.all_true", ""),
    132: ("i16x8.bitmask", ""),
    133: ("i16x8.narrow_i32x4_s", ""),
    134: ("i16x8.narrow_i32x4_u", ""),
    135: ("i16x8.extend_low_i8x16_s", ""),
    136: ("i16x8.extend_high_i8x16_s", ""),
    137: ("i16x8.extend_low_i8x16_u", ""),
    138: ("i16x8.extend_high_i8x16_u", ""),
    139: ("i16x8.shl", ""),
    140: ("i16x8.shr_s", ""),
    141: ("i16x8.shr_u", ""),
    142: ("i16x8.add", ""),
    143: ("i16x8.add_sat_s", ""),
    144: ("i16x8.add_sat_u", ""),
    145: ("i16x8.sub", ""),
    146: ("i16x8.sub_sat_s", ""),
    147: ("i16x8.sub_sat_u", ""),
    148: ("f64x2.nearest", ""),
    149: ("i16x8.mul", ""),
    150: ("i16x8.min_s", ""),
    151: ("i16x8.min_u", ""),
    152: ("i16x8.max_s", ""),
    153: ("i16x8.max_u", ""),
    155: ("i16x8.avgr_u", ""),
    156: ("i16x8.extmul_low_i8x16_s", ""),
    157: ("i16x8.extmul_high_i8x16_s", ""),
    158: ("i16x8.extmul_low_i8x16_u", ""),
    159: ("i16x8.extmul_high_i8x16_u", ""),
    160: ("i32x4.abs", ""),
    161: ("i32x4.neg", ""),
    163: ("i32x4.all_true", ""),
    164: ("i32x4.bitmask", ""),
    167: ("i32x4.extend_low_i16x8_s", ""),
    168: ("i32x4.extend_high_i16x8_s", ""),
    169: ("i32x4.extend_low_i16x8_u", ""),
    170: ("i32x4.extend_high_i16x8_u", ""),
    171: ("i32x4.shl", ""),
    172: ("i32x4.shr_s", ""),
    173: ("i32x4.shr_u", ""),
    174: ("i32x4.add", ""),
    177: ("i32x4.sub", ""),
    181: ("i32x4.mul", ""),
    182: ("i32x4.min_s", ""),
    183: ("i32x4.min_u", ""),
    184: ("i32x4.max_s", ""),
    185: ("i32x4.max_u", ""),
    186: ("i32x4.dot_i16x8_s", ""),
    188: ("i32x4.extmul_low_i16x8_s", ""),
    189: ("i32x4.extmul_high_i16x8_s", ""),
    190: ("i32x4.extmul_low_i16x8_u", ""),
    191: ("i32x4.extmul_high_i16x8_u", ""),
    192: ("i64x2.abs", ""),
    193: ("i64x2.neg", ""),
    195: ("i64x2.all_true", ""),
    196: ("i64x2.bitmask", ""),
    199: ("i64x2.extend_low_i32x4_s", ""),
    200: ("i64x2.extend_high_i32x4_s", ""),
    201: ("i64x2.extend_low_i32x4_u", ""),
    202: ("i64x2.extend_high_i32x4_u", ""),
    203: ("i64x2.shl", ""),
    204: ("i64x2.shr_s", ""),
    205: ("i64x2.shr_u", ""),
    206: ("i64x2.add", ""),
    209: ("i64x2.sub", ""),
    213: ("i64x2.mul", ""),
    214: ("i64x2.eq", ""),
    215: ("i64x2.ne", ""),
    216: ("i64x2.lt_s", ""),
    217: ("i64x2.gt_s", ""),
    218: ("i64x2.le_s", ""),
    219: ("i64x2.ge_s", ""),
    220: ("i64x2.extmul_low_i32x4_s", ""),
    221: ("i64x2.extmul_high_i32x4_s", ""),
    222: ("i64x2.extmul_low_i32x4_u", ""),
    223: ("i64x2.extmul_high_i32x4_u", ""),
    224: ("f32x4.abs", ""),
    225: ("f32x4.neg", ""),
    227: ("f32x4.sqrt", ""),
    228: ("f32x4.add", ""),
    229: ("f32x4.sub", ""),
    230: ("f32x4.mul", ""),
    231: ("f32x4.div", ""),
    232: ("f32x4.min", ""),
    233: ("f32x4.max", ""),
    234: ("f32x4.pmin", ""),
    235: ("f32x4.pmax", ""),
    236: ("f64x2.abs", ""),
    237: ("f64x2.neg", ""),
    239: ("f64x2.sqrt", ""),
    240: ("f64x2.add", ""),
    241: ("f64x2.sub", ""),
    242: ("f64x2.mul", ""),
    243: ("f64x2.div", ""),
    244: ("f64x2.min", ""),
    245: ("f64x2.max", ""),
    246: ("f64x2.pmin", ""),
    247: ("f64x2.pmax", ""),
    248: ("i32x4.trunc_sat_f32x4_s", ""),
    249: ("i32x4.trunc_sat_f32x4_u", ""),
    250: ("f32x4.convert_i32x4_s", ""),
    251: ("f32x4.convert_i32x4_u", ""),
    252: ("i32x4.trunc_sat_f64x2_s_zero", ""),
    253: ("i32x4.trunc_sat_f64x2_u_zero", ""),
    254: ("f64x2.convert_low_i32x4_s", ""),
    255: ("f64x2.convert_low_i32x4_u", ""),
    # Relaxed SIMD (0x100..0x113)
    256: ("i8x16.relaxed_swizzle", ""),
    257: ("i32x4.relaxed_trunc_f32x4_s", ""),
    258: ("i32x4.relaxed_trunc_f32x4_u", ""),
    259: ("i32x4.relaxed_trunc_f64x2_s_zero", ""),
    260: ("i32x4.relaxed_trunc_f64x2_u_zero", ""),
    261: ("f32x4.relaxed_madd", ""),
    262: ("f32x4.relaxed_nmadd", ""),
    263: ("f64x2.relaxed_madd", ""),
    264: ("f64x2.relaxed_nmadd", ""),
    265: ("i8x16.relaxed_laneselect", ""),
    266: ("i16x8.relaxed_laneselect", ""),
    267: ("i32x4.relaxed_laneselect", ""),
    268: ("i64x2.relaxed_laneselect", ""),
    269: ("f32x4.relaxed_min", ""),
    270: ("f32x4.relaxed_max", ""),
    271: ("f64x2.relaxed_min", ""),
    272: ("f64x2.relaxed_max", ""),
    273: ("i16x8.relaxed_q15mulr_s", ""),
    274: ("i16x8.relaxed_dot_i8x16_i7x16_s", ""),
    275: ("i32x4.relaxed_dot_i8x16_i7x16_add_s", ""),
}

HISTOGRAM_CATEGORIES = (
    "control",
    "loops",
    "branches",
    "calls",
    "locals_globals",
    "memory",
    "constants",
    "arithmetic",
    "simd",
    "other",
)


def read_uleb(buf: bytes | memoryview, pos: int, max_bits: int = 64) -> Tuple[int, int]:
    result = 0
    shift = 0
    end = len(buf)
    while True:
        if pos >= end:
            raise WasmDecodeError(f"truncated ULEB128 at offset {pos}")
        byte = buf[pos]
        pos += 1
        result |= (byte & 0x7F) << shift
        if (byte & 0x80) == 0:
            return result, pos
        shift += 7
        if shift > max_bits + 7:
            raise WasmDecodeError(f"ULEB128 overflow at offset {pos}")


def read_sleb(buf: bytes | memoryview, pos: int, max_bits: int = 64) -> Tuple[int, int]:
    result = 0
    shift = 0
    end = len(buf)
    while True:
        if pos >= end:
            raise WasmDecodeError(f"truncated SLEB128 at offset {pos}")
        byte = buf[pos]
        pos += 1
        result |= (byte & 0x7F) << shift
        shift += 7
        if (byte & 0x80) == 0:
            if byte & 0x40:
                result -= 1 << shift
            return result, pos
        if shift > max_bits + 7:
            raise WasmDecodeError(f"SLEB128 overflow at offset {pos}")


def read_name(buf: bytes | memoryview, pos: int) -> Tuple[str, int]:
    nlen, pos = read_uleb(buf, pos, 32)
    if pos + nlen > len(buf):
        raise WasmDecodeError(f"truncated name at offset {pos}")
    raw = bytes(buf[pos : pos + nlen])
    return raw.decode("utf-8", "replace"), pos + nlen


def read_valtype(buf: bytes | memoryview, pos: int) -> Tuple[str, int]:
    if pos >= len(buf):
        raise WasmDecodeError(f"truncated valtype at offset {pos}")
    b = buf[pos]
    pos += 1
    if b in VALTYPE_NAMES:
        return VALTYPE_NAMES[b], pos
    if b in (0x63, 0x64):  # (ref null? ht)
        ht, pos = read_sleb(buf, pos, 33)
        null_tag = "null " if b == 0x63 else ""
        return f"(ref {null_tag}{ht})", pos
    return f"valtype(0x{b:02x})", pos


def read_limits(buf: bytes | memoryview, pos: int) -> Tuple[Dict[str, object], int]:
    if pos >= len(buf):
        raise WasmDecodeError(f"truncated limits at offset {pos}")
    flags = buf[pos]
    pos += 1
    has_max = bool(flags & 0x01)
    shared = bool(flags & 0x02)
    is_64 = bool(flags & 0x04)
    has_custom_page_size = bool(flags & 0x08)
    bits = 64 if is_64 else 32
    minimum, pos = read_uleb(buf, pos, bits)
    maximum = None
    if has_max:
        maximum, pos = read_uleb(buf, pos, bits)
    page_size_log2 = None
    if has_custom_page_size:
        page_size_log2, pos = read_uleb(buf, pos, 32)
    return {
        "flags": flags,
        "min": minimum,
        "max": maximum,
        "shared": shared,
        "memory64": is_64,
        "page_size_log2": page_size_log2,
    }, pos


def read_memarg(buf: bytes | memoryview, pos: int) -> Tuple[int, int, int, int]:
    """Decode memarg -> (align, memidx, offset, new_pos)."""
    align_raw, pos = read_uleb(buf, pos, 32)
    if align_raw & 0x40:
        align = align_raw & 0x3F
        memidx, pos = read_uleb(buf, pos, 32)
    else:
        align = align_raw
        memidx = 0
    offset, pos = read_uleb(buf, pos, 64)
    return align, memidx, offset, pos


def _natural_align_log2(mnemonic: str) -> Optional[int]:
    """Return log2 of natural byte alignment for a Wasm memory instruction."""
    if mnemonic in ("v128.load", "v128.store"):
        return 4
    if mnemonic.startswith("v128.load"):
        if "8x8" in mnemonic or "16x4" in mnemonic or "32x2" in mnemonic or "64_" in mnemonic:
            return 3
        if "32_" in mnemonic:
            return 2
        if "16_" in mnemonic:
            return 1
        if "8_" in mnemonic:
            return 0
    if mnemonic.startswith("v128.store"):
        if "64_" in mnemonic:
            return 3
        if "32_" in mnemonic:
            return 2
        if "16_" in mnemonic:
            return 1
        if "8_" in mnemonic:
            return 0
    if "load8" in mnemonic or "store8" in mnemonic or "rmw8" in mnemonic:
        return 0
    if "load16" in mnemonic or "store16" in mnemonic or "rmw16" in mnemonic:
        return 1
    if "load32" in mnemonic or "store32" in mnemonic or "rmw32" in mnemonic or "wait32" in mnemonic or "notify" in mnemonic:
        return 2
    if mnemonic.startswith(("i32.", "f32.")):
        return 2
    if mnemonic.startswith(("i64.", "f64.")) or "wait64" in mnemonic:
        return 3
    return None


def format_memarg(
    align: int,
    memidx: int,
    offset: int,
    natural_align_log2: Optional[int] = None,
) -> str:
    parts = []
    if memidx != 0:
        parts.append(str(memidx))
    if offset != 0:
        parts.append(f"offset={offset}")
    if natural_align_log2 is None or align != natural_align_log2:
        parts.append(f"align={1 << align}")
    return " ".join(parts)


@dataclass
class WasmSection:
    id: int
    name: str
    custom_name: str
    offset: int
    header_size: int
    payload_size: int

    @property
    def total_size(self) -> int:
        return self.header_size + self.payload_size

    @property
    def display_name(self) -> str:
        if self.id == 0 and self.custom_name:
            return f"custom:{self.custom_name}"
        return self.name


@dataclass
class FuncType:
    index: int
    params: Tuple[str, ...]
    results: Tuple[str, ...]

    def format(self) -> str:
        p = " ".join(self.params)
        r = " ".join(self.results)
        return f"({p}) -> ({r})"


@dataclass
class WasmImport:
    index: int
    module: str
    name: str
    kind: str
    type_index: Optional[int] = None
    detail: Dict[str, object] = field(default_factory=dict)


@dataclass
class WasmExport:
    name: str
    kind: str
    index: int


@dataclass
class WasmDataSegment:
    index: int
    mode: str  # "active" or "passive"
    memory_index: int
    offset: Optional[int]
    offset_expr: str
    size: int
    encoded_size: int
    file_offset: int
    data: bytes


@dataclass
class WasmInsn:
    offset: int
    size: int
    opcode: int
    mnemonic: str
    operands: str
    category: str
    call_target: Optional[int] = None

    @property
    def text(self) -> str:
        return f"{self.mnemonic} {self.operands}".rstrip()


@dataclass
class WasmFunction:
    def_index: int
    wasm_index: int
    type_index: int
    params: Tuple[str, ...]
    results: Tuple[str, ...]
    name: Optional[str]
    file_offset: int
    body_offset: int
    body_size: int
    encoded_size: int
    locals: Tuple[Tuple[int, str], ...]
    code_bytes: bytes

    @property
    def local_count(self) -> int:
        return sum(count for count, _ in self.locals)


@dataclass
class WasmModule:
    total_bytes: int
    sections: List[WasmSection] = field(default_factory=list)
    types: List[FuncType] = field(default_factory=list)
    imports: List[WasmImport] = field(default_factory=list)
    import_func_count: int = 0
    func_type_indices: List[int] = field(default_factory=list)
    exports: List[WasmExport] = field(default_factory=list)
    start_func: Optional[int] = None
    memories: List[Dict[str, object]] = field(default_factory=list)
    tables: List[Dict[str, object]] = field(default_factory=list)
    globals_count: int = 0
    elements_count: int = 0
    data_count: Optional[int] = None
    functions: List[WasmFunction] = field(default_factory=list)
    data_segments: List[WasmDataSegment] = field(default_factory=list)
    func_names: Dict[int, str] = field(default_factory=dict)
    module_name: Optional[str] = None
    data_names: Dict[int, str] = field(default_factory=dict)
    local_names: Dict[int, Dict[int, str]] = field(default_factory=dict)

    def import_func_names(self) -> Dict[int, str]:
        out: Dict[int, str] = {}
        idx = 0
        for imp in self.imports:
            if imp.kind == "func":
                out[idx] = f"{imp.module}::{imp.name}"
                idx += 1
        return out

    def all_func_names(self) -> Dict[int, str]:
        names = self.import_func_names()
        names.update(self.func_names)
        for fn in self.functions:
            if fn.wasm_index not in names:
                names[fn.wasm_index] = f"wasm_func_{fn.wasm_index}"
        return names

    def export_map_by_func(self) -> Dict[int, List[str]]:
        out: Dict[int, List[str]] = {}
        for exp in self.exports:
            if exp.kind == "func":
                out.setdefault(exp.index, []).append(exp.name)
        return out

    def function_by_wasm_index(self, wasm_index: int) -> Optional[WasmFunction]:
        def_idx = wasm_index - self.import_func_count
        if 0 <= def_idx < len(self.functions):
            return self.functions[def_idx]
        return None


def _decode_const_expr(
    buf: bytes | memoryview, pos: int, limit: int
) -> Tuple[Optional[int], str, int]:
    """Decode an init/offset constant expression terminated by 0x0b."""
    start = pos
    const_val: Optional[int] = None
    insns: List[str] = []
    while pos < limit:
        op = buf[pos]
        pos += 1
        if op == 0x0B:
            return const_val, "; ".join(insns), pos
        if op == 0x41:
            val, pos = read_sleb(buf, pos, 32)
            if const_val is None and not insns:
                const_val = val
            else:
                const_val = None
            insns.append(f"i32.const {val}")
        elif op == 0x42:
            val, pos = read_sleb(buf, pos, 64)
            if const_val is None and not insns:
                const_val = val
            else:
                const_val = None
            insns.append(f"i64.const {val}")
        elif op == 0x43:
            val = struct.unpack_from("<f", buf, pos)[0]
            pos += 4
            const_val = None
            insns.append(f"f32.const {val!r}")
        elif op == 0x44:
            val = struct.unpack_from("<d", buf, pos)[0]
            pos += 8
            const_val = None
            insns.append(f"f64.const {val!r}")
        elif op == 0x23:
            gidx, pos = read_uleb(buf, pos, 32)
            const_val = None
            insns.append(f"global.get {gidx}")
        elif op == 0xD0:
            ht, pos = read_sleb(buf, pos, 33)
            const_val = None
            insns.append(f"ref.null {ht}")
        elif op == 0xD2:
            fidx, pos = read_uleb(buf, pos, 32)
            const_val = None
            insns.append(f"ref.func {fidx}")
        elif op == 0xFD:
            sub, pos = read_uleb(buf, pos, 32)
            if sub == 12:
                raw = bytes(buf[pos : pos + 16])
                pos += 16
                insns.append(f"v128.const {raw.hex()}")
            else:
                insns.append(f"simd.0x{sub:x}")
            const_val = None
        elif op in (0x6A, 0x6B, 0x6C, 0x7C, 0x7D, 0x7E):
            const_val = None
            insns.append(CORE_OPCODES[op][0])
        else:
            raise WasmDecodeError(
                f"unexpected opcode 0x{op:02x} in const expr at offset {pos - 1} (expr start {start})"
            )
    raise WasmDecodeError(f"unterminated const expr starting at offset {start}")


def _parse_name_section(buf: bytes | memoryview, pos: int, end: int, mod: WasmModule) -> None:
    while pos < end:
        sub_id = buf[pos]
        pos += 1
        sub_len, pos = read_uleb(buf, pos, 32)
        sub_end = pos + sub_len
        if sub_end > end:
            break
        p = pos
        if sub_id == 0:  # module name
            mod.module_name, _ = read_name(buf, p)
        elif sub_id == 1:  # function names
            count, p = read_uleb(buf, p, 32)
            for _ in range(count):
                idx, p = read_uleb(buf, p, 32)
                nm, p = read_name(buf, p)
                mod.func_names[idx] = nm
        elif sub_id == 2:  # local names
            count, p = read_uleb(buf, p, 32)
            for _ in range(count):
                fidx, p = read_uleb(buf, p, 32)
                lcnt, p = read_uleb(buf, p, 32)
                lmap: Dict[int, str] = {}
                for _ in range(lcnt):
                    lidx, p = read_uleb(buf, p, 32)
                    lnm, p = read_name(buf, p)
                    lmap[lidx] = lnm
                mod.local_names[fidx] = lmap
        elif sub_id == 9:  # data segment names
            count, p = read_uleb(buf, p, 32)
            for _ in range(count):
                idx, p = read_uleb(buf, p, 32)
                nm, p = read_name(buf, p)
                mod.data_names[idx] = nm
        pos = sub_end


def decode_module(data: bytes) -> WasmModule:
    """Decode a WebAssembly binary module (sections, names, code bodies, data segments)."""
    if len(data) < 8 or data[:4] != b"\x00asm":
        raise WasmDecodeError("not a WebAssembly binary (missing \\0asm magic)")
    version = struct.unpack_from("<I", data, 4)[0]
    if version != 1:
        raise WasmDecodeError(f"unsupported WebAssembly binary version {version}")

    mv = memoryview(data)
    mod = WasmModule(total_bytes=len(data))
    pos = 8
    end = len(data)

    raw_bodies: List[Tuple[int, int, int, int, Tuple[Tuple[int, str], ...], bytes]] = []

    while pos < end:
        sec_start = pos
        sec_id = mv[pos]
        pos += 1
        sec_len, pos = read_uleb(mv, pos, 32)
        header_size = pos - sec_start
        sec_end = pos + sec_len
        if sec_end > end:
            raise WasmDecodeError(
                f"section {sec_id} truncated (need {sec_len} bytes at {pos}, have {end - pos})"
            )

        custom_name = ""
        if sec_id == 0:
            p = pos
            custom_name, p = read_name(mv, p)
            if custom_name == "name":
                _parse_name_section(mv, p, sec_end, mod)
        elif sec_id == 1:  # Type section
            p = pos
            count, p = read_uleb(mv, p, 32)
            for tidx in range(count):
                form = mv[p]
                p += 1
                if form == 0x60:  # func
                    pcnt, p = read_uleb(mv, p, 32)
                    params = []
                    for _ in range(pcnt):
                        vt, p = read_valtype(mv, p)
                        params.append(vt)
                    rcnt, p = read_uleb(mv, p, 32)
                    results = []
                    for _ in range(rcnt):
                        vt, p = read_valtype(mv, p)
                        results.append(vt)
                    mod.types.append(FuncType(tidx, tuple(params), tuple(results)))
                else:
                    # Skip non-func GC / recursive type section safely
                    mod.types.append(FuncType(tidx, (), ()))
                    break
        elif sec_id == 2:  # Import section
            p = pos
            count, p = read_uleb(mv, p, 32)
            for idx in range(count):
                module_nm, p = read_name(mv, p)
                field_nm, p = read_name(mv, p)
                kind_b = mv[p]
                p += 1
                kind = IMPORT_EXPORT_KINDS.get(kind_b, f"kind({kind_b})")
                if kind_b == 0:  # func
                    tidx, p = read_uleb(mv, p, 32)
                    mod.imports.append(WasmImport(idx, module_nm, field_nm, kind, tidx))
                    mod.import_func_count += 1
                elif kind_b == 1:  # table
                    rt, p = read_valtype(mv, p)
                    lim, p = read_limits(mv, p)
                    mod.imports.append(
                        WasmImport(idx, module_nm, field_nm, kind, None, {"reftype": rt, "limits": lim})
                    )
                elif kind_b == 2:  # memory
                    lim, p = read_limits(mv, p)
                    mod.imports.append(
                        WasmImport(idx, module_nm, field_nm, kind, None, {"limits": lim})
                    )
                elif kind_b == 3:  # global
                    vt, p = read_valtype(mv, p)
                    mut = mv[p]
                    p += 1
                    mod.imports.append(
                        WasmImport(idx, module_nm, field_nm, kind, None, {"valtype": vt, "mutable": bool(mut)})
                    )
                elif kind_b == 4:  # tag
                    attr = mv[p]
                    p += 1
                    tidx, p = read_uleb(mv, p, 32)
                    mod.imports.append(
                        WasmImport(idx, module_nm, field_nm, kind, tidx, {"attr": attr})
                    )
                else:
                    raise WasmDecodeError(f"unknown import kind {kind_b} at offset {p - 1}")
        elif sec_id == 3:  # Function section
            p = pos
            count, p = read_uleb(mv, p, 32)
            for _ in range(count):
                tidx, p = read_uleb(mv, p, 32)
                mod.func_type_indices.append(tidx)
        elif sec_id == 4:  # Table section
            p = pos
            count, p = read_uleb(mv, p, 32)
            for _ in range(count):
                if mv[p] == 0x40 and p + 1 < sec_end and mv[p + 1] == 0x00:
                    p += 2
                    rt, p = read_valtype(mv, p)
                    lim, p = read_limits(mv, p)
                    _, _, p = _decode_const_expr(mv, p, sec_end)
                else:
                    rt, p = read_valtype(mv, p)
                    lim, p = read_limits(mv, p)
                mod.tables.append({"reftype": rt, "limits": lim})
        elif sec_id == 5:  # Memory section
            p = pos
            count, p = read_uleb(mv, p, 32)
            for _ in range(count):
                lim, p = read_limits(mv, p)
                mod.memories.append(lim)
        elif sec_id == 6:  # Global section
            p = pos
            count, p = read_uleb(mv, p, 32)
            mod.globals_count = count
        elif sec_id == 7:  # Export section
            p = pos
            count, p = read_uleb(mv, p, 32)
            for _ in range(count):
                ename, p = read_name(mv, p)
                kind_b = mv[p]
                p += 1
                idx, p = read_uleb(mv, p, 32)
                mod.exports.append(
                    WasmExport(ename, IMPORT_EXPORT_KINDS.get(kind_b, f"kind({kind_b})"), idx)
                )
        elif sec_id == 8:  # Start section
            mod.start_func, _ = read_uleb(mv, pos, 32)
        elif sec_id == 9:  # Element section
            mod.elements_count, _ = read_uleb(mv, pos, 32)
        elif sec_id == 12:  # DataCount section
            mod.data_count, _ = read_uleb(mv, pos, 32)
        elif sec_id == 10:  # Code section
            p = pos
            count, p = read_uleb(mv, p, 32)
            for _ in range(count):
                entry_start = p
                body_len, p = read_uleb(mv, p, 32)
                body_start = p
                body_end = p + body_len
                if body_end > sec_end:
                    raise WasmDecodeError(f"code body truncated at offset {body_start}")
                lp = body_start
                decl_count, lp = read_uleb(mv, lp, 32)
                locs: List[Tuple[int, str]] = []
                for _ in range(decl_count):
                    lcnt, lp = read_uleb(mv, lp, 32)
                    lvt, lp = read_valtype(mv, lp)
                    locs.append((lcnt, lvt))
                code_bytes = bytes(mv[lp:body_end])
                raw_bodies.append(
                    (entry_start, body_start, body_len, body_end - entry_start, tuple(locs), code_bytes)
                )
                p = body_end
        elif sec_id == 11:  # Data section
            p = pos
            count, p = read_uleb(mv, p, 32)
            for seg_idx in range(count):
                seg_start = p
                mode_raw, p = read_uleb(mv, p, 32)
                memidx = 0
                offset_val: Optional[int] = None
                offset_expr = ""
                if mode_raw == 0:
                    mode = "active"
                    offset_val, offset_expr, p = _decode_const_expr(mv, p, sec_end)
                elif mode_raw == 1:
                    mode = "passive"
                elif mode_raw == 2:
                    mode = "active"
                    memidx, p = read_uleb(mv, p, 32)
                    offset_val, offset_expr, p = _decode_const_expr(mv, p, sec_end)
                else:
                    raise WasmDecodeError(f"unknown data segment mode {mode_raw} at offset {seg_start}")
                dlen, p = read_uleb(mv, p, 32)
                if p + dlen > sec_end:
                    raise WasmDecodeError(f"truncated data segment {seg_idx} at offset {p}")
                payload = bytes(mv[p : p + dlen])
                p += dlen
                mod.data_segments.append(
                    WasmDataSegment(
                        index=seg_idx,
                        mode=mode,
                        memory_index=memidx,
                        offset=offset_val,
                        offset_expr=offset_expr,
                        size=dlen,
                        encoded_size=p - seg_start,
                        file_offset=seg_start,
                        data=payload,
                    )
                )

        mod.sections.append(
            WasmSection(
                id=sec_id,
                name=SECTION_NAMES.get(sec_id, f"section_{sec_id}"),
                custom_name=custom_name,
                offset=sec_start,
                header_size=header_size,
                payload_size=sec_len,
            )
        )
        pos = sec_end

    for def_idx, (entry_start, body_start, body_len, enc_len, locs, code_bytes) in enumerate(raw_bodies):
        wasm_idx = mod.import_func_count + def_idx
        tidx = mod.func_type_indices[def_idx] if def_idx < len(mod.func_type_indices) else -1
        if 0 <= tidx < len(mod.types):
            params = mod.types[tidx].params
            results = mod.types[tidx].results
        else:
            params, results = (), ()
        mod.functions.append(
            WasmFunction(
                def_index=def_idx,
                wasm_index=wasm_idx,
                type_index=tidx,
                params=params,
                results=results,
                name=mod.func_names.get(wasm_idx),
                file_offset=entry_start,
                body_offset=body_start,
                body_size=body_len,
                encoded_size=enc_len,
                locals=locs,
                code_bytes=code_bytes,
            )
        )

    return mod


def _read_blocktype(
    buf: bytes | memoryview, pos: int, types: Optional[Sequence[FuncType]]
) -> Tuple[str, int]:
    b = buf[pos]
    if b == 0x40:
        return "", pos + 1
    if b in VALTYPE_NAMES:
        return f"(result {VALTYPE_NAMES[b]})", pos + 1
    if b in (0x63, 0x64):
        vt, pos = read_valtype(buf, pos)
        return f"(result {vt})", pos
    tidx, pos = read_sleb(buf, pos, 33)
    if types and 0 <= tidx < len(types):
        return f"(type {tidx}) ;; {types[tidx].format()}", pos
    return f"(type {tidx})", pos


def decode_instructions(
    code_bytes: bytes,
    func_names: Optional[Dict[int, str]] = None,
    types: Optional[Sequence[FuncType]] = None,
) -> List[WasmInsn]:
    """Disassemble a Wasm function body's instruction stream."""
    mv = memoryview(code_bytes)
    pos = 0
    end = len(mv)
    insns: List[WasmInsn] = []

    while pos < end:
        start = pos
        op = mv[pos]
        pos += 1
        call_target: Optional[int] = None

        if op in CORE_OPCODES:
            mnemonic, imm, category = CORE_OPCODES[op]
            operands = ""
            if imm == "":
                pass
            elif imm == "bt":
                operands, pos = _read_blocktype(mv, pos, types)
            elif imm == "u32":
                val, pos = read_uleb(mv, pos, 32)
                if op in (0x10, 0x12):  # call / return_call
                    call_target = val
                    if func_names and val in func_names:
                        operands = f"${func_names[val]} (;{val};)"
                    else:
                        operands = str(val)
                elif op == 0xD2:  # ref.func
                    if func_names and val in func_names:
                        operands = f"${func_names[val]} (;{val};)"
                    else:
                        operands = str(val)
                else:
                    operands = str(val)
            elif imm == "u32_u32":
                a, pos = read_uleb(mv, pos, 32)
                b, pos = read_uleb(mv, pos, 32)
                operands = f"(type {a}) (table {b})" if b != 0 else f"(type {a})"
            elif imm == "br_table":
                cnt, pos = read_uleb(mv, pos, 32)
                targets = []
                for _ in range(cnt):
                    t, pos = read_uleb(mv, pos, 32)
                    targets.append(str(t))
                default_t, pos = read_uleb(mv, pos, 32)
                targets.append(str(default_t))
                operands = " ".join(targets)
            elif imm == "select_t":
                cnt, pos = read_uleb(mv, pos, 32)
                vts = []
                for _ in range(cnt):
                    vt, pos = read_valtype(mv, pos)
                    vts.append(vt)
                operands = f"(result {' '.join(vts)})"
            elif imm == "memarg":
                align, memidx, offset, pos = read_memarg(mv, pos)
                operands = format_memarg(align, memidx, offset, _natural_align_log2(mnemonic))
            elif imm == "i32":
                val, pos = read_sleb(mv, pos, 32)
                operands = str(val)
            elif imm == "i64":
                val, pos = read_sleb(mv, pos, 64)
                operands = str(val)
            elif imm == "f32":
                if pos + 4 > end:
                    raise WasmDecodeError(f"truncated f32.const at {start}")
                val = struct.unpack_from("<f", mv, pos)[0]
                pos += 4
                operands = repr(val)
            elif imm == "f64":
                if pos + 8 > end:
                    raise WasmDecodeError(f"truncated f64.const at {start}")
                val = struct.unpack_from("<d", mv, pos)[0]
                pos += 8
                operands = repr(val)
            elif imm == "heaptype":
                ht, pos = read_sleb(mv, pos, 33)
                operands = VALTYPE_NAMES.get(ht & 0x7F, str(ht))
            insns.append(WasmInsn(start, pos - start, op, mnemonic, operands, category, call_target))
        elif op == 0xFC:
            sub, pos = read_uleb(mv, pos, 32)
            info = FC_OPCODES.get(sub)
            if info is None:
                raise WasmDecodeError(f"unknown 0xfc sub-opcode {sub} at offset {start}")
            mnemonic, imm, category = info
            operands = ""
            if imm == "u32":
                a, pos = read_uleb(mv, pos, 32)
                operands = str(a)
            elif imm == "u32_u32":
                a, pos = read_uleb(mv, pos, 32)
                b, pos = read_uleb(mv, pos, 32)
                operands = f"{a} {b}"
            insns.append(WasmInsn(start, pos - start, (0xFC << 8) | sub, mnemonic, operands, category))
        elif op == 0xFD:
            sub, pos = read_uleb(mv, pos, 32)
            info = SIMD_OPCODES.get(sub)
            if info is None:
                mnemonic, imm = f"simd.0x{sub:x}", ""
            else:
                mnemonic, imm = info
            operands = ""
            if imm == "memarg":
                align, memidx, offset, pos = read_memarg(mv, pos)
                operands = format_memarg(align, memidx, offset, _natural_align_log2(mnemonic))
            elif imm == "memarg_lane":
                align, memidx, offset, pos = read_memarg(mv, pos)
                lane = mv[pos]
                pos += 1
                ma = format_memarg(align, memidx, offset, _natural_align_log2(mnemonic))
                operands = f"{ma} {lane}".strip()
            elif imm == "v128":
                if pos + 16 > end:
                    raise WasmDecodeError(f"truncated v128.const at {start}")
                raw = bytes(mv[pos : pos + 16])
                pos += 16
                operands = "i64x2 " + " ".join(
                    f"0x{v:016x}" for v in struct.unpack("<QQ", raw)
                )
            elif imm == "lanes16":
                if pos + 16 > end:
                    raise WasmDecodeError(f"truncated i8x16.shuffle at {start}")
                lanes = list(mv[pos : pos + 16])
                pos += 16
                operands = " ".join(str(x) for x in lanes)
            elif imm == "lane":
                lane = mv[pos]
                pos += 1
                operands = str(lane)
            insns.append(WasmInsn(start, pos - start, (0xFD << 16) | sub, mnemonic, operands, "simd"))
        elif op == 0xFE:
            sub, pos = read_uleb(mv, pos, 32)
            if sub == 0x03:  # atomic.fence
                _ = mv[pos]
                pos += 1
                mnemonic, operands = "atomic.fence", ""
            else:
                align, memidx, offset, pos = read_memarg(mv, pos)
                mnemonic = f"atomic.0x{sub:02x}"
                operands = format_memarg(align, memidx, offset)
            insns.append(WasmInsn(start, pos - start, (0xFE << 8) | sub, mnemonic, operands, "memory"))
        elif op == 0xFB:
            sub, pos = read_uleb(mv, pos, 32)
            # Minimal GC support
            if sub in (0, 1, 6, 7, 11, 12, 13, 14, 15, 22, 23):
                tidx, pos = read_uleb(mv, pos, 32)
                operands = str(tidx)
            elif sub in (2, 3, 4, 5, 8, 9, 17, 18, 19):
                a, pos = read_uleb(mv, pos, 32)
                b, pos = read_uleb(mv, pos, 32)
                operands = f"{a} {b}"
            else:
                operands = ""
            insns.append(WasmInsn(start, pos - start, (0xFB << 8) | sub, f"gc.0x{sub:02x}", operands, "other"))
        else:
            raise WasmDecodeError(f"unknown Wasm opcode 0x{op:02x} at offset {start}")

    return insns


def instruction_stats(insns: Sequence[WasmInsn]) -> Dict[str, object]:
    """Compute instruction count, category histogram, and called function indices."""
    hist: Dict[str, int] = {cat: 0 for cat in HISTOGRAM_CATEGORIES}
    callees: List[int] = []
    seen_callees = set()
    for insn in insns:
        cat = insn.category if insn.category in hist else "other"
        hist[cat] += 1
        if insn.call_target is not None and insn.call_target not in seen_callees:
            seen_callees.add(insn.call_target)
            callees.append(insn.call_target)
    return {
        "instruction_count": len(insns),
        "histogram": {k: v for k, v in hist.items() if v > 0},
        "full_histogram": hist,
        "callees": callees,
    }


def format_function_disasm(
    module: WasmModule,
    func: WasmFunction,
    *,
    insns: Optional[Sequence[WasmInsn]] = None,
    display_name: Optional[str] = None,
) -> str:
    """Format a Wasm function as clean indented WAT-style disassembly."""
    all_names = module.all_func_names()
    if insns is None:
        insns = decode_instructions(func.code_bytes, all_names, module.types)

    nm = display_name or func.name or f"wasm_func_{func.wasm_index}"
    sig_parts = []
    if func.params:
        sig_parts.append("(param " + " ".join(func.params) + ")")
    if func.results:
        sig_parts.append("(result " + " ".join(func.results) + ")")
    sig = " ".join(sig_parts)

    lines: List[str] = [
        f"(func ${nm} (;wasm#{func.wasm_index};) {sig}".rstrip()
    ]
    if func.locals:
        local_idx = len(func.params)
        loc_parts = []
        for count, vt in func.locals:
            if count == 1:
                loc_parts.append(f"(local ${local_idx} {vt})")
            else:
                loc_parts.append(f"(local ${local_idx}..${local_idx + count - 1} {count}x{vt})")
            local_idx += count
        lines.append("  " + " ".join(loc_parts))

    depth = 1
    for i, insn in enumerate(insns):
        is_final_end = i == len(insns) - 1 and insn.mnemonic == "end"
        if insn.mnemonic in ("else", "end"):
            depth = max(0 if is_final_end else 1, depth - 1)
        pad = "  " * depth
        if is_final_end:
            lines.append(")")
        else:
            lines.append(f"  {insn.offset:04x}: {pad}{insn.text}")
        if insn.mnemonic in ("block", "loop", "if", "else"):
            depth += 1

    if not lines[-1].endswith(")"):
        lines.append(")")
    return "\n".join(lines)
