/* Owned-call ABI adapters, built only for --heap-budget library units
 * (FPR_BUILTIN_OWNED, set by tools/static-arena-link.sol): the ownership pass
 * stays internal to them since the ARC amendment (option C, 8 Dec 2026). No
 * image or user flag reaches it.
 * Existing primitives borrow inputs; these adapters Existing primitives borrow inputs; these adapters
 * consume them. A top-level alias result gets retained before input release.
 * No primitive returning a borrowed interior pointer is admitted here.
 */
#include "builtin.h"
#if defined(FPR_BUILTIN_OWNED) || defined(FPR_BUILTIN_RAW)
#ifdef FPR_BUILTIN_OWNED
/* ownership only: the raw lowering never emits retain/release, setLayout or
 * a TRMC cursor (ARC amendment §3) */
V fpr_fn__x24arc_x2eretain(V v) { return fpr_builtin_retain(v); }
V fpr_fn__x24arc_x2erelease(V v) { fpr_builtin_release(v); return V_UNIT; }
V fpr_fn__x24arc_x2esetLayout(V v,V layout) { fpr_builtin_set_layout(v,layout); return V_UNIT; }
/* The checked TRMC capability proof confines cursor mutation to fresh cells.
 * Both inputs are owned: transfer value into the field, release its previous
 * edge, then release the temporary cursor reference. Root/cursor aliases are
 * expected; requiring a unique RC here would reject the builder protocol. */
V fpr_fn__x24arc_x2etrmcSetTail(V cursor,V value) {
  fpr_builtin_trmc_set_tail(cursor,value);
  return V_UNIT;
}
#endif
V fpr_fn__x24arc_x2erawEq(V a,V b) { return a==b?V_TRUE:V_FALSE; }
V fpr_fn__x24arc_x2erawNe(V a,V b) { return a!=b?V_TRUE:V_FALSE; }
extern V fpr_prim_fn_str(V), fpr_prim_fn_print(V);
V fpr_fn__x24arc_x2ewordStr(V a) { fpr_num64_t b={T_BITS,4,64,(uint64_t)a}; return fpr_prim_fn_str((V)&b); }
V fpr_fn__x24arc_x2ewordPrint(V a) { fpr_num64_t b={T_BITS,4,64,(uint64_t)a}; return fpr_prim_fn_print((V)&b); }
V fpr_fn__x24arc_x2eF64print(V a) { bits_t b={T_BITS,5,64,a}; return fpr_prim_fn_print((V)&b); }
V fpr_fn__x24arc_x2eF32print(V a) { bits_t b={T_BITS,6,32,(uw)(uint32_t)a}; return fpr_prim_fn_print((V)&b); }
#include "uniform.inc"
#define FINISH1(r,a) do { if((r)==(a))fpr_builtin_retain(r); fpr_builtin_release(a); return r; } while(0)
#define FINISH2(r,a,b) do { if((r)==(a)||(r)==(b))fpr_builtin_retain(r); fpr_builtin_release(a); fpr_builtin_release(b); return r; } while(0)
#define PRIM1(name,sym) extern V sym(V); V fpr_fn__x24arc_x2e##name(V a){V r=sym(a);FINISH1(r,a);}
#define PRIM2(name,sym) extern V sym(V,V); V fpr_fn__x24arc_x2e##name(V a,V b){V r=sym(a,b);FINISH2(r,a,b);}
PRIM2(add,fpr_prim_fn__x2b)
PRIM2(sub,fpr_prim_fn__x2d)
PRIM2(mul,fpr_prim_fn__x2a)
PRIM2(div,fpr_prim_fn__x2f)
PRIM2(eq,fpr_prim_fn__x3d_x3d)
PRIM2(ne,fpr_prim_fn__x21_x3d)
PRIM2(lt,fpr_prim_fn__x3c)
PRIM2(gt,fpr_prim_fn__x3e)
PRIM2(le,fpr_prim_fn__x3c_x3d)
PRIM2(ge,fpr_prim_fn__x3e_x3d)
PRIM1(print,fpr_prim_fn_print)
PRIM1(str,fpr_prim_fn_str)
PRIM1(strlen,fpr_prim_fn_String_x2elen)
PRIM2(strcat,fpr_prim_fn_strcat)
PRIM1(intMax,fpr_g_intMax_call1)
PRIM1(intMin,fpr_g_intMin_call1)
/* I32 is a tagged immediate in the RV64 raw ABI. Text and Result outputs
 * are owned objects; parse borrows its String only for this call. Keep
 * these consuming adapters before RAW's Word/Addr non-owning adapters. */
PRIM2(I32add,fpr_g_I32_x2e_x2b_call2)
PRIM2(I32sub,fpr_g_I32_x2e_x2d_call2)
PRIM2(I32mul,fpr_g_I32_x2e_x2a_call2)
PRIM2(I32div,fpr_g_I32_x2e_x2f_call2)
PRIM2(I32lt,fpr_g_I32_x2e_x3c_call2)
PRIM2(I32gt,fpr_g_I32_x2e_x3e_call2)
PRIM2(I32le,fpr_g_I32_x2e_x3c_x3d_call2)
PRIM2(I32ge,fpr_g_I32_x2e_x3e_x3d_call2)
PRIM2(I32eq,fpr_g_I32_x2e_x3d_x3d_call2)
PRIM2(I32ne,fpr_g_I32_x2e_x21_x3d_call2)
PRIM2(I32rem,fpr_g_I32_x2erem_call2)
PRIM2(I32divU,fpr_g_I32_x2edivU_call2)
PRIM2(I32remU,fpr_g_I32_x2eremU_call2)
PRIM2(I32ltU,fpr_g_I32_x2eltU_call2)
PRIM2(I32gtU,fpr_g_I32_x2egtU_call2)
PRIM2(I32leU,fpr_g_I32_x2eleU_call2)
PRIM2(I32geU,fpr_g_I32_x2egeU_call2)
PRIM2(I32and,fpr_g_I32_x2eand_call2)
PRIM2(I32or,fpr_g_I32_x2eor_call2)
PRIM2(I32xor,fpr_g_I32_x2exor_call2)
PRIM1(I32not,fpr_g_I32_x2enot_call1)
PRIM1(I32neg,fpr_g_I32_x2eneg_call1)
PRIM2(I32shl,fpr_g_I32_x2eshl_call2)
PRIM2(I32shrU,fpr_g_I32_x2eshrU_call2)
PRIM2(I32shr,fpr_g_I32_x2eshr_call2)
PRIM2(I32rotl,fpr_g_I32_x2erotl_call2)
PRIM2(I32rotr,fpr_g_I32_x2erotr_call2)
PRIM2(I32setBit,fpr_g_I32_x2esetBit_call2)
PRIM2(I32clearBit,fpr_g_I32_x2eclearBit_call2)
PRIM2(I32testBit,fpr_g_I32_x2etestBit_call2)
PRIM2(I32mask,fpr_g_I32_x2emask_call2)
PRIM1(I32clz,fpr_g_I32_x2eclz_call1)
PRIM1(I32ctz,fpr_g_I32_x2ectz_call1)
PRIM1(I32popcnt,fpr_g_I32_x2epopcnt_call1)
PRIM1(I32ofInt,fpr_g_I32_x2eofInt_call1)
PRIM1(I32ofIntU,fpr_g_I32_x2eofIntU_call1)
PRIM1(I32truncN,fpr_g_I32_x2etruncN_call1)
PRIM1(I32toInt,fpr_g_I32_x2etoInt_call1)
PRIM1(I32toIntU,fpr_g_I32_x2etoIntU_call1)
PRIM1(I32str,fpr_g_I32_x2estr_call1)
PRIM1(I32strU,fpr_g_I32_x2estrU_call1)
PRIM1(I32hex,fpr_g_I32_x2ehex_call1)
PRIM1(I32parse,fpr_g_I32_x2eparse_call1)
PRIM1(I64parse,fpr_g_I64_x2eparse_call1)
V fpr_fn__x24arc_x2eerror(V s) { fpr_panic(s); }
#ifdef FPR_BUILTIN_RAW
#undef FINISH1
#undef FINISH2
#define FINISH1(r,a) return r
#define FINISH2(r,a,b) return r
#endif
#define HAL1(name,sym) extern const pap0_t sym; V fpr_fn__x24arc_x2e##name(V a){V r=((V(*)(V))sym.fn)(a);FINISH1(r,a);}
#define HAL2(name,sym) extern const pap0_t sym; V fpr_fn__x24arc_x2e##name(V a,V b){V r=((V(*)(V,V))sym.fn)(a,b);FINISH2(r,a,b);}
HAL2(I64add,fpr_g_I64_x2e_x2b)
HAL2(I64sub,fpr_g_I64_x2e_x2d)
HAL2(I64mul,fpr_g_I64_x2e_x2a)
HAL2(I64div,fpr_g_I64_x2e_x2f)
HAL2(I64mod,fpr_g_I64_x2emod)
HAL2(I64quot,fpr_g_I64_x2equot)
HAL2(I64rem,fpr_g_I64_x2erem)
HAL2(I64divU,fpr_g_I64_x2edivU)
HAL2(I64remU,fpr_g_I64_x2eremU)
HAL2(I64lt,fpr_g_I64_x2e_x3c)
HAL2(I64gt,fpr_g_I64_x2e_x3e)
HAL2(I64le,fpr_g_I64_x2e_x3c_x3d)
HAL2(I64ge,fpr_g_I64_x2e_x3e_x3d)
HAL2(I64eq,fpr_g_I64_x2e_x3d_x3d)
HAL2(I64ne,fpr_g_I64_x2e_x21_x3d)
HAL2(I64ltU,fpr_g_I64_x2eltU)
HAL2(I64gtU,fpr_g_I64_x2egtU)
HAL2(I64leU,fpr_g_I64_x2eleU)
HAL2(I64geU,fpr_g_I64_x2egeU)
HAL2(I64and,fpr_g_I64_x2eand)
HAL2(I64or,fpr_g_I64_x2eor)
HAL2(I64xor,fpr_g_I64_x2exor)
HAL1(I64not,fpr_g_I64_x2enot)
HAL1(I64neg,fpr_g_I64_x2eneg)
HAL2(I64shl,fpr_g_I64_x2eshl)
HAL2(I64shrU,fpr_g_I64_x2eshrU)
HAL2(I64shr,fpr_g_I64_x2eshr)
HAL2(I64rotl,fpr_g_I64_x2erotl)
HAL2(I64rotr,fpr_g_I64_x2erotr)
HAL2(I64setBit,fpr_g_I64_x2esetBit)
HAL2(I64clearBit,fpr_g_I64_x2eclearBit)
HAL2(I64testBit,fpr_g_I64_x2etestBit)
HAL2(I64mask,fpr_g_I64_x2emask)
HAL1(I64clz,fpr_g_I64_x2eclz)
HAL1(I64ctz,fpr_g_I64_x2ectz)
HAL1(I64popcnt,fpr_g_I64_x2epopcnt)
HAL1(I64ofInt,fpr_g_I64_x2eofInt)
HAL1(I64ofIntU,fpr_g_I64_x2eofIntU)
HAL1(I64truncN,fpr_g_I64_x2etruncN)
HAL1(I64toInt,fpr_g_I64_x2etoInt)
HAL1(I32truncNI64,fpr_g_I32_x2etruncNI64)
HAL1(I32toI64,fpr_g_I32_x2etoI64)
HAL1(I32toI64U,fpr_g_I32_x2etoI64U)
HAL1(I64str,fpr_g_I64_x2estr)
HAL1(I64strU,fpr_g_I64_x2estrU)
HAL1(I64hex,fpr_g_I64_x2ehex)
HAL1(addrofI64,fpr_g_Addr_x2eofI64)
HAL1(addrtoI64,fpr_g_Addr_x2etoI64)
HAL1(addrnull,fpr_g_Addr_x2enull)
HAL2(addradd,fpr_g_Addr_x2eadd)
HAL2(addreq,fpr_g_Addr_x2eeq)
HAL1(memread8,fpr_g_Mem_x2eread8)
HAL1(memread16,fpr_g_Mem_x2eread16)
HAL1(memread32,fpr_g_Mem_x2eread32)
HAL1(memread64,fpr_g_Mem_x2eread64)
HAL2(memwrite8,fpr_g_Mem_x2ewrite8)
HAL2(memwrite16,fpr_g_Mem_x2ewrite16)
HAL2(memwrite32,fpr_g_Mem_x2ewrite32)
HAL2(memwrite64,fpr_g_Mem_x2ewrite64)
HAL1(memalloc,fpr_g_Mem_x2ealloc)
HAL2(memrealloc,fpr_g_Mem_x2erealloc)
HAL1(memfree,fpr_g_Mem_x2efree)
HAL1(memfence,fpr_g_Mem_x2efence)
HAL1(memliveAllocations,fpr_g_Mem_x2eliveAllocations)
HAL1(cpucsrRead,fpr_g_CPU_x2ecsrRead)
HAL2(cpucsrWrite,fpr_g_CPU_x2ecsrWrite)
HAL1(cpuirqSave,fpr_g_CPU_x2eirqSave)
HAL1(cpuirqRestore,fpr_g_CPU_x2eirqRestore)
HAL1(cpuirqEnable,fpr_g_CPU_x2eirqEnable)
HAL1(cpuwait,fpr_g_CPU_x2ewait)
HAL1(cpuinstructionFence,fpr_g_CPU_x2einstructionFence)
HAL2(mematomicExchange,fpr_g_Mem_x2eatomicExchange)
extern const pap0_t fpr_g_Mem_x2ecompareExchange;
V fpr_fn__x24arc_x2ememcompareExchange(V a,V expected,V desired) {
  V r=((V(*)(V,V,V))fpr_g_Mem_x2ecompareExchange.fn)(a,expected,desired);
  /* Contract: fresh Word result, all three arguments borrowed by the primitive. */
#ifndef FPR_BUILTIN_RAW
  fpr_builtin_release(a);fpr_builtin_release(expected);fpr_builtin_release(desired);
#endif
  return r;
}
#endif

#ifdef FPR_BUILTIN_RAW
extern V fpr_prim_fn_F64_x2e_x2b(V a,V b);
V fpr_fn__x24arc_x2eF64add(V a,V b) { return fpr_prim_fn_F64_x2e_x2b(a,b); }
extern V fpr_prim_fn_F64_x2e_x2d(V a,V b);
V fpr_fn__x24arc_x2eF64sub(V a,V b) { return fpr_prim_fn_F64_x2e_x2d(a,b); }
extern V fpr_prim_fn_F64_x2e_x2a(V a,V b);
V fpr_fn__x24arc_x2eF64mul(V a,V b) { return fpr_prim_fn_F64_x2e_x2a(a,b); }
extern V fpr_prim_fn_F64_x2e_x2f(V a,V b);
V fpr_fn__x24arc_x2eF64div(V a,V b) { return fpr_prim_fn_F64_x2e_x2f(a,b); }
extern V fpr_prim_fn_F64_x2e_x3c(V a,V b);
V fpr_fn__x24arc_x2eF64lt(V a,V b) { return fpr_prim_fn_F64_x2e_x3c(a,b); }
extern V fpr_prim_fn_F64_x2e_x3e(V a,V b);
V fpr_fn__x24arc_x2eF64gt(V a,V b) { return fpr_prim_fn_F64_x2e_x3e(a,b); }
extern V fpr_prim_fn_F64_x2e_x3c_x3d(V a,V b);
V fpr_fn__x24arc_x2eF64le(V a,V b) { return fpr_prim_fn_F64_x2e_x3c_x3d(a,b); }
extern V fpr_prim_fn_F64_x2e_x3e_x3d(V a,V b);
V fpr_fn__x24arc_x2eF64ge(V a,V b) { return fpr_prim_fn_F64_x2e_x3e_x3d(a,b); }
extern V fpr_prim_fn_F64_x2e_x3d_x3d(V a,V b);
V fpr_fn__x24arc_x2eF64eq(V a,V b) { return fpr_prim_fn_F64_x2e_x3d_x3d(a,b); }
extern V fpr_prim_fn_F64_x2e_x21_x3d(V a,V b);
V fpr_fn__x24arc_x2eF64ne(V a,V b) { return fpr_prim_fn_F64_x2e_x21_x3d(a,b); }
extern V fpr_prim_fn_F64_x2esqrt(V a);
V fpr_fn__x24arc_x2eF64sqrt(V a) { return fpr_prim_fn_F64_x2esqrt(a); }
extern V fpr_prim_fn_F64_x2eofInt(V a);
V fpr_fn__x24arc_x2eF64ofInt(V a) { return fpr_prim_fn_F64_x2eofInt(a); }
extern V fpr_prim_fn_F64_x2etoInt(V a);
V fpr_fn__x24arc_x2eF64toInt(V a) { return fpr_prim_fn_F64_x2etoInt(a); }
extern V fpr_prim_fn_F64_x2estr(V a);
V fpr_fn__x24arc_x2eF64str(V a) { return fpr_prim_fn_F64_x2estr(a); }
extern V fpr_prim_fn_F64_x2elog(V a);
V fpr_fn__x24arc_x2eF64log(V a) { return fpr_prim_fn_F64_x2elog(a); }
extern V fpr_prim_fn_F64_x2elog2(V a);
V fpr_fn__x24arc_x2eF64log2(V a) { return fpr_prim_fn_F64_x2elog2(a); }
extern V fpr_prim_fn_F64_x2eexp(V a);
V fpr_fn__x24arc_x2eF64exp(V a) { return fpr_prim_fn_F64_x2eexp(a); }
extern V fpr_prim_fn_F64_x2epow(V a,V b);
V fpr_fn__x24arc_x2eF64pow(V a,V b) { return fpr_prim_fn_F64_x2epow(a,b); }
extern V fpr_prim_fn_F64_x2esin(V a);
V fpr_fn__x24arc_x2eF64sin(V a) { return fpr_prim_fn_F64_x2esin(a); }
extern V fpr_prim_fn_F64_x2ecos(V a);
V fpr_fn__x24arc_x2eF64cos(V a) { return fpr_prim_fn_F64_x2ecos(a); }
extern V fpr_prim_fn_F64_x2etan(V a);
V fpr_fn__x24arc_x2eF64tan(V a) { return fpr_prim_fn_F64_x2etan(a); }
extern V fpr_prim_fn_F64_x2easin(V a);
V fpr_fn__x24arc_x2eF64asin(V a) { return fpr_prim_fn_F64_x2easin(a); }
extern V fpr_prim_fn_F64_x2eacos(V a);
V fpr_fn__x24arc_x2eF64acos(V a) { return fpr_prim_fn_F64_x2eacos(a); }
extern V fpr_prim_fn_F64_x2eatan(V a);
V fpr_fn__x24arc_x2eF64atan(V a) { return fpr_prim_fn_F64_x2eatan(a); }
extern V fpr_prim_fn_F64_x2eatan2(V a, V b);
V fpr_fn__x24arc_x2eF64atan2(V a, V b) { return fpr_prim_fn_F64_x2eatan2(a, b); }
extern V fpr_prim_fn_F32_x2e_x2b(V a,V b);
V fpr_fn__x24arc_x2eF32add(V a,V b) { return fpr_prim_fn_F32_x2e_x2b(a,b); }
extern V fpr_prim_fn_F32_x2e_x2d(V a,V b);
V fpr_fn__x24arc_x2eF32sub(V a,V b) { return fpr_prim_fn_F32_x2e_x2d(a,b); }
extern V fpr_prim_fn_F32_x2e_x2a(V a,V b);
V fpr_fn__x24arc_x2eF32mul(V a,V b) { return fpr_prim_fn_F32_x2e_x2a(a,b); }
extern V fpr_prim_fn_F32_x2e_x2f(V a,V b);
V fpr_fn__x24arc_x2eF32div(V a,V b) { return fpr_prim_fn_F32_x2e_x2f(a,b); }
extern V fpr_prim_fn_F32_x2e_x3c(V a,V b);
V fpr_fn__x24arc_x2eF32lt(V a,V b) { return fpr_prim_fn_F32_x2e_x3c(a,b); }
extern V fpr_prim_fn_F32_x2e_x3e(V a,V b);
V fpr_fn__x24arc_x2eF32gt(V a,V b) { return fpr_prim_fn_F32_x2e_x3e(a,b); }
extern V fpr_prim_fn_F32_x2e_x3c_x3d(V a,V b);
V fpr_fn__x24arc_x2eF32le(V a,V b) { return fpr_prim_fn_F32_x2e_x3c_x3d(a,b); }
extern V fpr_prim_fn_F32_x2e_x3e_x3d(V a,V b);
V fpr_fn__x24arc_x2eF32ge(V a,V b) { return fpr_prim_fn_F32_x2e_x3e_x3d(a,b); }
extern V fpr_prim_fn_F32_x2e_x3d_x3d(V a,V b);
V fpr_fn__x24arc_x2eF32eq(V a,V b) { return fpr_prim_fn_F32_x2e_x3d_x3d(a,b); }
extern V fpr_prim_fn_F32_x2e_x21_x3d(V a,V b);
V fpr_fn__x24arc_x2eF32ne(V a,V b) { return fpr_prim_fn_F32_x2e_x21_x3d(a,b); }
extern V fpr_prim_fn_F32_x2esqrt(V a);
V fpr_fn__x24arc_x2eF32sqrt(V a) { return fpr_prim_fn_F32_x2esqrt(a); }
extern V fpr_prim_fn_F32_x2eofInt(V a);
V fpr_fn__x24arc_x2eF32ofInt(V a) { return fpr_prim_fn_F32_x2eofInt(a); }
extern V fpr_prim_fn_F32_x2etoInt(V a);
V fpr_fn__x24arc_x2eF32toInt(V a) { return fpr_prim_fn_F32_x2etoInt(a); }
extern V fpr_prim_fn_F32_x2estr(V a);
V fpr_fn__x24arc_x2eF32str(V a) { return fpr_prim_fn_F32_x2estr(a); }
extern V fpr_prim_fn_F32_x2elog(V a);
V fpr_fn__x24arc_x2eF32log(V a) { return fpr_prim_fn_F32_x2elog(a); }
extern V fpr_prim_fn_F32_x2elog2(V a);
V fpr_fn__x24arc_x2eF32log2(V a) { return fpr_prim_fn_F32_x2elog2(a); }
extern V fpr_prim_fn_F32_x2eexp(V a);
V fpr_fn__x24arc_x2eF32exp(V a) { return fpr_prim_fn_F32_x2eexp(a); }
extern V fpr_prim_fn_F32_x2epow(V a,V b);
V fpr_fn__x24arc_x2eF32pow(V a,V b) { return fpr_prim_fn_F32_x2epow(a,b); }
extern V fpr_prim_fn_F32_x2esin(V a);
V fpr_fn__x24arc_x2eF32sin(V a) { return fpr_prim_fn_F32_x2esin(a); }
extern V fpr_prim_fn_F32_x2ecos(V a);
V fpr_fn__x24arc_x2eF32cos(V a) { return fpr_prim_fn_F32_x2ecos(a); }
extern V fpr_prim_fn_F32_x2etan(V a);
V fpr_fn__x24arc_x2eF32tan(V a) { return fpr_prim_fn_F32_x2etan(a); }
extern V fpr_prim_fn_F32_x2easin(V a);
V fpr_fn__x24arc_x2eF32asin(V a) { return fpr_prim_fn_F32_x2easin(a); }
extern V fpr_prim_fn_F32_x2eacos(V a);
V fpr_fn__x24arc_x2eF32acos(V a) { return fpr_prim_fn_F32_x2eacos(a); }
extern V fpr_prim_fn_F32_x2eatan(V a);
V fpr_fn__x24arc_x2eF32atan(V a) { return fpr_prim_fn_F32_x2eatan(a); }
extern V fpr_prim_fn_F32_x2eatan2(V a, V b);
V fpr_fn__x24arc_x2eF32atan2(V a, V b) { return fpr_prim_fn_F32_x2eatan2(a, b); }
extern V fpr_prim_fn_f64frombits(V a,V b);
V fpr_fn__x24arc_x2ef64frombits(V a,V b) { return fpr_prim_fn_f64frombits(a,b); }
extern V fpr_prim_fn_f32frombits(V a);
V fpr_fn__x24arc_x2ef32frombits(V a) { return fpr_prim_fn_f32frombits(a); }
extern V fpr_prim_fn_F64_x2eofF32(V a);
V fpr_fn__x24arc_x2eF64ofF32(V a) { return fpr_prim_fn_F64_x2eofF32(a); }
extern V fpr_prim_fn_F32_x2eofF64(V a);
V fpr_fn__x24arc_x2eF32ofF64(V a) { return fpr_prim_fn_F32_x2eofF64(a); }
#endif
