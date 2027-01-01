/* ---- floats: raw bits on RV64, boxed numeric leaves on RV32 ----------
 * A float is its IEEE bit pattern carried in an ordinary V -- moved by
 * the same ld/sd/mv, slots, argspill, PAP and constructor paths as any
 * word (nothing there interprets values). Type-directed elaboration routes
 * arithmetic to these primitives; saturated F64 calls can be emitted inline
 * by Codegen with the same raw-bits boundary. Other operations and generic
 * calls keep these C implementations as their reference. The lp64
 * integer ABI is untouched: prims take and return V.
 *
 * The two runtime functions that DO interpret values dynamically
 * (render, veq) never legally see a raw float: Infer refuses str/print
 * on float-containing structures and rewrites float ==/compare to
 * these prims.  Known v1 hazard, documented not hidden: a denormal
 * whose bits alias a heap address could fool fpr_in_heap on an
 * explicit send/drop of a bare float -- the same shallow-honesty class
 * as veq's "deep equality needs field counts".  NaN-boxing or typed
 * drops are the real fix, with the Sol JTy lattice as the reference.
 * RV32 uses aligned T_BITS numeric leaves instead: F64 needs all 64 bits,
 * and boxed F32 avoids interpreting an arbitrary float bit pattern as a
 * tagged Int or pointer. The generated ordinary-V call ABI is unchanged. */
#if UINTPTR_MAX > 0xFFFFFFFFu
static double dbits(V v) { union { uw u; double d; } c; c.u = (uw)v; return c.d; }
static V bitsd(double d) { union { uw u; double d; } c; c.d = d; return (V)c.u; }
static float fbits(V v) { union { uint32_t u; float f; } c; c.u = (uint32_t)(uw)v; return c.f; }
static V bitsf(float f) { union { uint32_t u; float f; } c; c.f = f; return (V)(uw)c.u; }
#else
static double dbits(V v) {
  if (ISINT(v) || !v || TID(v) != T_BITS || ((hdr_t *)v)->var != 5)
    fpr_cpanic("F64: invalid boxed value");
  union { uint64_t u; double d; } c = {((fpr_num64_t *)v)->val};
  return c.d;
}
static V bitsd(double d) {
  union { uint64_t u; double d; } c; c.d = d;
  fpr_num64_t *b = (fpr_num64_t *)fpr_alloc(sizeof(fpr_num64_t));
  *b = (fpr_num64_t){T_BITS, 5, 64, c.u};
  return (V)b;
}
static float fbits(V v) {
  if (ISINT(v) || !v || TID(v) != T_BITS || ((hdr_t *)v)->var != 6)
    fpr_cpanic("F32: invalid boxed value");
  union { uint32_t u; float f; } c = {(uint32_t)((bits_t *)v)->val};
  return c.f;
}
static V bitsf(float f) {
  union { uint32_t u; float f; } c; c.f = f;
  bits_t *b = (bits_t *)fpr_alloc(sizeof(bits_t));
  *b = (bits_t){T_BITS, 6, 32, c.u};
  return (V)b;
}
#endif

/* The compiler splices literal bits with the C integer ABI, before tagging.
 * A tagged RV32 Int cannot carry an arbitrary unsigned 32-bit half. */
V fpr_f64_from_bits32(uint32_t hi, uint32_t lo) {
  union { uint64_t u; double d; } c = {((uint64_t)hi << 32) | lo};
  return bitsd(c.d);
}
V fpr_f32_from_bits32(uint32_t bits) {
  union { uint32_t u; float f; } c = {bits};
  return bitsf(c.f);
}

/* literal splicing: the parser encodes 1.5 as f64frombits hi lo (two
 * tagged 32-bit halves -- a tagged V cannot carry 64 raw bits) */
V fpr_prim_fn_f64frombits(V hi, V lo) {
  return fpr_f64_from_bits32((uint32_t)UNTAG(hi), (uint32_t)UNTAG(lo));
}

/* F32 literals fit one tagged Int (32 bits < 62), so one arg */
V fpr_prim_fn_f32frombits(V b) { return fpr_f32_from_bits32((uint32_t)UNTAG(b)); }

V fpr_prim_fn_F64_x2e_x2b(V a, V b) { return bitsd(dbits(a) + dbits(b)); }
V fpr_prim_fn_F64_x2e_x2d(V a, V b) { return bitsd(dbits(a) - dbits(b)); }
V fpr_prim_fn_F64_x2e_x2a(V a, V b) { return bitsd(dbits(a) * dbits(b)); }
/* IEEE division: inf/NaN are float-native error values -- no panic,
 * unlike Int / (floats carry their own poison; that is the point) */
V fpr_prim_fn_F64_x2e_x2f(V a, V b) { return bitsd(dbits(a) / dbits(b)); }
V fpr_prim_fn_F64_x2e_x3c(V a, V b) { return BOOL(dbits(a) < dbits(b)); }
V fpr_prim_fn_F64_x2e_x3e(V a, V b) { return BOOL(dbits(a) > dbits(b)); }
V fpr_prim_fn_F64_x2e_x3c_x3d(V a, V b) { return BOOL(dbits(a) <= dbits(b)); }
V fpr_prim_fn_F64_x2e_x3e_x3d(V a, V b) { return BOOL(dbits(a) >= dbits(b)); }
V fpr_prim_fn_F64_x2e_x3d_x3d(V a, V b) { return BOOL(dbits(a) == dbits(b)); } /* IEEE: NaN != NaN */
V fpr_prim_fn_F64_x2e_x21_x3d(V a, V b) { return BOOL(dbits(a) != dbits(b)); }
/* sqrt: the ONE float op with no C operator.  __builtin_sqrt does not
 * inline on a freestanding link -- gcc emits a libm CALL for the errno
 * path -- and NO app image in this system links libm: not the
 * bare-metal one, not the qx64 .qa (found by the x64 failing the
 * same way the RISC-V one had).  So name the instruction on each
 * architecture we target and keep the builtin only for a genuinely
 * hosted link.  Exact and correctly rounded everywhere; no
 * -ffast-math, no errno, no libm dependency introduced. */
#if defined(__riscv) && !defined(__riscv_flen)
/* An exact, correctly rounded (nearest-even) IEEE-754 double square root
 * on integers only: digit-by-digit over a 108-bit radicand, with a 64-bit
 * remainder. For targets with no FPU and no libm. */
static double soft_sqrt(double x) {
  union { double d; uint64_t u; } v = {x};
  uint64_t u = v.u, m = u & ((1ull << 52) - 1);
  int e = (int)((u >> 52) & 0x7ff);
  if (e == 0x7ff) { if (m || !(u >> 63)) return x; v.u = 0x7ff8000000000000ull; return v.d; } /* NaN, +inf; -inf -> NaN */
  if (e == 0 && m == 0) return x;                                          /* +-0 */
  if (u >> 63) { v.u = 0x7ff8000000000000ull; return v.d; }                  /* negative -> NaN */
  if (e == 0) { e = 1; while (!(m & (1ull << 52))) { m <<= 1; e--; } }      /* subnormal */
  else m |= 1ull << 52;
  int k = e - 1023 - 52;                                                     /* x = m * 2^k */
  if (k & 1) { m <<= 1; k--; }                                               /* m < 2^54, k even */
  /* q = floor(sqrt(m << 54)): 54 bits, the 53-bit mantissa and a guard bit */
  uint64_t q = 0, r = 0;
  for (int i = 53; i >= 0; i--) {
    int hi = 2 * i + 1, lo = 2 * i;
    uint64_t pair = ((hi >= 54 ? (m >> (hi - 54)) & 1 : 0) << 1) | (lo >= 54 ? (m >> (lo - 54)) & 1 : 0);
    r = (r << 2) | pair;
    uint64_t t = (q << 2) | 1;
    if (r >= t) { r -= t; q = (q << 1) | 1; } else q <<= 1;
  }
  uint64_t mant = q >> 1;
  if ((q & 1) && (r || (mant & 1))) mant++;                                  /* nearest, ties to even */
  int ex = k / 2 - 26;                                                       /* sqrt = mant * 2^ex */
  if (mant >> 53) { mant >>= 1; ex++; }
  v.u = ((uint64_t)(ex + 52 + 1023) << 52) | (mant & ((1ull << 52) - 1));
  return v.d;
}
#endif
static double fsqrt_(double x) {
#if defined(__riscv) && !defined(__riscv_flen)
  return soft_sqrt(x); /* RV32IM/IMAC: no FPU and no libm (QOS virt32, Spectre) */
#elif defined(__riscv) && defined(__riscv_flen) && __riscv_flen >= 64
  double r;
  __asm__("fsqrt.d %0, %1" : "=f"(r) : "f"(x));
  return r;
#elif defined(__x86_64__)
  double r;
  __asm__("sqrtsd %1, %0" : "=x"(r) : "x"(x));
  return r;
#elif defined(__aarch64__)
  double r;
  __asm__("fsqrt %d0, %d1" : "=w"(r) : "w"(x));
  return r;
#else
  return __builtin_sqrt(x); /* hosted fallback: libm is linked */
#endif
}
V fpr_prim_fn_F64_x2esqrt(V a) { return bitsd(fsqrt_(dbits(a))); }
V fpr_prim_fn_F64_x2eofInt(V a) { return bitsd(bi_to_double(a)); }
/* Some value, as runtime/i32.c builds it for I32.ofInt */
static V float_some(V value) {
#ifdef FPR_BUILTIN_RAW
  V r = fpr_builtin_alloc_adt(8 + sizeof(V), 1);
#else
  V r = fpr_alloc(8 + sizeof(V));
#endif
  ((hdr_t *)r)->tid = T_OPTION; ((hdr_t *)r)->var = 1;
  FPR_FLD(r, 0) = value;
  return r;
}
static V float_toInt(double d) {
  /* Truncation toward zero, exact for every finite value, as an Option
   * (docs/2026-11-19-V1-CORE-SPEC.md §1.8; docs/2026-12-02-INT-EXACT-SURFACE.md):
   * a double past the machine range is a 53-bit integer times a power of
   * two, so the answer is a big integer. NaN and the infinities are None. */
  double machine_limit = (double)((uw)1 << (sizeof(uw) * 8 - 1));
  if (d >= -machine_limit && d < machine_limit) {
    sw n = (sw)d;
    if (fits_int(n)) return float_some(TAG(n));
  }
  uint64_t bits;
  __builtin_memcpy(&bits, &d, sizeof bits);
  unsigned exponent = (unsigned)((bits >> 52) & 0x7ffu);
  if (exponent == 0x7ffu) return V_NONE;
  /* here |d| >= 2^30, so the value is normal and has no fraction left
   * once the exponent passes 52; below that the shift drops the fraction */
  uint64_t mantissa = (bits & (((uint64_t)1 << 52) - 1u)) | ((uint64_t)1 << 52);
  int shift = (int)exponent - 1075;
  V magnitude = shift >= 0 ? fpr_int_shl(bi_from_u64(mantissa), TAG((sw)shift))
                           : bi_from_u64(mantissa >> (unsigned)(-shift));
  return float_some((bits >> 63) ? bi_sub(TAG(0), magnitude) : magnitude);
}
V fpr_prim_fn_F64_x2etoInt(V a) { return float_toInt(dbits(a)); }
V fpr_prim_fn_F64_x2eofF32(V a) { return bitsd((double)fbits(a)); }

V fpr_prim_fn_F32_x2e_x2b(V a, V b) { return bitsf(fbits(a) + fbits(b)); }
V fpr_prim_fn_F32_x2e_x2d(V a, V b) { return bitsf(fbits(a) - fbits(b)); }
V fpr_prim_fn_F32_x2e_x2a(V a, V b) { return bitsf(fbits(a) * fbits(b)); }
V fpr_prim_fn_F32_x2e_x2f(V a, V b) { return bitsf(fbits(a) / fbits(b)); }
V fpr_prim_fn_F32_x2e_x3c(V a, V b) { return BOOL(fbits(a) < fbits(b)); }
V fpr_prim_fn_F32_x2e_x3e(V a, V b) { return BOOL(fbits(a) > fbits(b)); }
V fpr_prim_fn_F32_x2e_x3c_x3d(V a, V b) { return BOOL(fbits(a) <= fbits(b)); }
V fpr_prim_fn_F32_x2e_x3e_x3d(V a, V b) { return BOOL(fbits(a) >= fbits(b)); }
V fpr_prim_fn_F32_x2e_x3d_x3d(V a, V b) { return BOOL(fbits(a) == fbits(b)); }
V fpr_prim_fn_F32_x2e_x21_x3d(V a, V b) { return BOOL(fbits(a) != fbits(b)); }
/* via the double path deliberately: __builtin_sqrtf lowers to a libm
 * CALL on this toolchain (no sqrtf in a freestanding link), while
 * __builtin_sqrt inlines to fsqrt.d.  Rounding the exact f64 result
 * back to f32 is correctly rounded for every finite input anyway. */
/* via the double path deliberately: rounding the exact f64 root back
 * to f32 is correctly rounded for every finite input, and it avoids a
 * second instruction-vs-libm question for fsqrt.s. */
V fpr_prim_fn_F32_x2esqrt(V a) { return bitsf((float)fsqrt_((double)fbits(a))); }
V fpr_prim_fn_F32_x2eofInt(V a) { return bitsf(bi_to_float(a)); }

/* ---- transcendentals: freestanding, double path -----------------------
 * No libm in any of these links, so log/exp/pow/sin/cos are here whole:
 * classic Cody-Waite reductions + Taylor/atanh polynomials, ~1 ulp on
 * the primary ranges (pow too, through double-double: see fpow_);
 * sin/cos reduce with a two-word pi/2, exact to |x| ~ 2^30 and
 * degrading beyond (no Payne-Hanek).  F32 variants
 * compute in double and round once, like F32.sqrt above. */
static const double LN2HI_ = 6.93147180369123816490e-01,
                    LN2LO_ = 1.90821492927058770002e-10,
                    INVLN2_ = 1.44269504088896338700e+00;
static uint64_t draw_(double d) { union { double d; uint64_t u; } c; c.d = d; return c.u; }
static double draw2d_(uint64_t u) { union { double d; uint64_t u; } c; c.u = u; return c.d; }

/* x = 2^e * m, m in [~0.7071, 1.4142); returns atanh((m-1)/(m+1)),
 * i.e. ln(m)/2, and the exponent through ep */
static double logcore_(double x, int *ep) {
  uint64_t u = draw_(x);
  int e = 0;
  if (u < (1ull << 52)) { x *= 9007199254740992.0; u = draw_(x); e -= 53; }
  e += (int)((u >> 52) & 0x7ff) - 1023;
  double m = draw2d_((u & 0xfffffffffffffull) | (1023ull << 52));
  if (m > 1.4142135623730951) { m *= 0.5; e += 1; }
  double t = (m - 1.0) / (m + 1.0), t2 = t * t;
  *ep = e;
  return t * (1.0 + t2 * (1.0 / 3 + t2 * (1.0 / 5 + t2 * (1.0 / 7 + t2 * (1.0 / 9
       + t2 * (1.0 / 11 + t2 * (1.0 / 13 + t2 * (1.0 / 15 + t2 * (1.0 / 17
       + t2 * (1.0 / 19 + t2 * (1.0 / 21 + t2 * (1.0 / 23))))))))))));
}
static int fspec_(double x) { return ((draw_(x) >> 52) & 0x7ff) == 0x7ff; } /* inf|nan */
static double flog_(double x) {
  if (x != x || fspec_(x)) return (x != x || x > 0.0) ? x : 0.0 / 0.0;
  if (x < 0.0) return 0.0 / 0.0;
  if (x == 0.0) return -1.0 / 0.0;
  int e; double s = logcore_(x, &e);
  return 2.0 * s + (double)e * LN2HI_ + (double)e * LN2LO_;
}
static double flog2_(double x) {
  if (x != x || fspec_(x)) return (x != x || x > 0.0) ? x : 0.0 / 0.0;
  if (x < 0.0) return 0.0 / 0.0;
  if (x == 0.0) return -1.0 / 0.0;
  int e; double s = logcore_(x, &e);
  return (double)e + 2.0 * s * INVLN2_; /* integer part exact */
}
static double fexp_(double x) {
  if (x != x) return x;
  if (x > 709.782712893384) return 1.0 / 0.0;
  if (x < -745.133219101941) return 0.0;
  double kd = x * INVLN2_;
  int k = (int)(kd + (kd >= 0.0 ? 0.5 : -0.5));
  double r = (x - (double)k * LN2HI_) - (double)k * LN2LO_;
  double s = 1.0 + r * (1.0 + r * (1.0 / 2 + r * (1.0 / 6 + r * (1.0 / 24
           + r * (1.0 / 120 + r * (1.0 / 720 + r * (1.0 / 5040 + r * (1.0 / 40320
           + r * (1.0 / 362880 + r * (1.0 / 3628800 + r * (1.0 / 39916800
           + r * (1.0 / 479001600 + r * (1.0 / 6227020800.0)))))))))))));
  if (k >= -1021) return s * draw2d_((uint64_t)(k + 1023) << 52);
  return s * draw2d_((uint64_t)(k + 1023 + 64) << 52) * draw2d_((uint64_t)(1023 - 64) << 52);
}
/* ---- pow: double-double, ~1 ulp everywhere -------------------------
 * exp(y*ln x) in plain doubles loses |y ln x| * 2^-53 absolutely in the
 * exponent (2.5^2 came out 6.24999999999999).  Here ln x and y*ln x are
 * carried as hi+lo pairs (error-free sums and Dekker products: no FMA,
 * so every target and Sol's port in sol-vm/Sol/FMath.hs agree bit for
 * bit), and the exp reduction takes the low word in.  An integral
 * exponent below 2^40 is binary powering in double-double instead: its
 * accumulated error is under n*2^-104 < 2^-64, so the one rounding at the
 * end is the only one, and an exactly representable power is exact. */
static void two_sum_(double a, double b, double *s, double *e) {
  double x = a + b, bv = x - a, av = x - bv;
  *s = x; *e = (a - av) + (b - bv);
}
static void fast_two_sum_(double a, double b, double *s, double *e) {
  double x = a + b;
  *s = x; *e = b - (x - a);
}
/* operands below 2^996 in magnitude (the split constant must not overflow) */
static void two_prod_(double a, double b, double *p, double *e) {
  double x = a * b;
  double ca = 134217729.0 * a, ah = ca - (ca - a), al = a - ah;
  double cb = 134217729.0 * b, bh = cb - (cb - b), bl = b - bh;
  *p = x; *e = ((ah * bh - x) + ah * bl + al * bh) + al * bl;
}
static void dd_mul_(double ah, double al, double bh, double bl, double *h, double *l) {
  double p, e;
  two_prod_(ah, bh, &p, &e);
  e = e + (ah * bl + al * bh);
  fast_two_sum_(p, e, h, l);
}
/* x^n for 0 < n < 2^40; 0 when an intermediate leaves [2^-969, 2^996],
 * where the low word would be subnormal or the split would overflow */
static int pow_int_dd_(double x, uint64_t n, double *h, double *l) {
  double rh = 1.0, rl = 0.0, bh = x, bl = 0.0;
  for (;;) {
    if (n & 1) {
      dd_mul_(rh, rl, bh, bl, &rh, &rl);
      double a = rh < 0.0 ? -rh : rh;
      if (!(a >= 0x1p-969 && a < 0x1p996)) return 0;
    }
    n >>= 1;
    if (!n) break;
    dd_mul_(bh, bl, bh, bl, &bh, &bl);
    if (!(bh >= 0x1p-969 && bh < 0x1p996)) return 0;
  }
  *h = rh; *l = rl;
  return 1;
}
/* ln x as hi+lo, x positive and finite */
static double logdd_(double x, double *lo) {
  uint64_t u = draw_(x);
  int e = 0;
  if (u < (1ull << 52)) { x *= 9007199254740992.0; u = draw_(x); e -= 53; }
  e += (int)((u >> 52) & 0x7ff) - 1023;
  double m = draw2d_((u & 0xfffffffffffffull) | (1023ull << 52));
  if (m > 1.4142135623730951) { m *= 0.5; e += 1; }
  double f = m - 1.0, d, dl, p, pe;
  two_sum_(m, 1.0, &d, &dl);
  double t = f / d;
  two_prod_(t, d, &p, &pe);
  double tl = (((f - p) - pe) - t * dl) / d;
  double t2 = t * t;
  double r = 2.0 * (t * t2 * (1.0 / 3 + t2 * (1.0 / 5 + t2 * (1.0 / 7 + t2 * (1.0 / 9
           + t2 * (1.0 / 11 + t2 * (1.0 / 13 + t2 * (1.0 / 15 + t2 * (1.0 / 17
           + t2 * (1.0 / 19 + t2 * (1.0 / 21 + t2 * (1.0 / 23))))))))))));
  double ed = (double)e, s, se, h, l;
  two_sum_(ed * LN2HI_, 2.0 * t, &s, &se);
  fast_two_sum_(s, se + (ed * LN2LO_ + (2.0 * tl + r)), &h, &l);
  *lo = l;
  return h;
}
/* exp(hi + lo), lo below an ulp of hi */
static double expdd_(double x, double lo) {
  if (x > 709.782712893384) return 1.0 / 0.0;
  if (x < -745.133219101941) return 0.0;
  double kd = x * INVLN2_;
  int k = (int)(kd + (kd >= 0.0 ? 0.5 : -0.5));
  double r = ((x - (double)k * LN2HI_) + lo) - (double)k * LN2LO_;
  double s = 1.0 + r * (1.0 + r * (1.0 / 2 + r * (1.0 / 6 + r * (1.0 / 24
           + r * (1.0 / 120 + r * (1.0 / 720 + r * (1.0 / 5040 + r * (1.0 / 40320
           + r * (1.0 / 362880 + r * (1.0 / 3628800 + r * (1.0 / 39916800
           + r * (1.0 / 479001600 + r * (1.0 / 6227020800.0)))))))))))));
  if (k >= -1021) return s * draw2d_((uint64_t)(k + 1023) << 52);
  return s * draw2d_((uint64_t)(k + 1023 + 64) << 52) * draw2d_((uint64_t)(1023 - 64) << 52);
}
/* |x|^y for positive finite |x| /= 1 and finite y */
static double pow_pos_(double x, double y) {
  double lo, hi = logdd_(x, &lo);
  double ph = y * hi;
  /* far outside exp's range: also keeps a huge y away from the split */
  if (!(ph < 800.0 && ph > -800.0)) return fexp_(ph);
  double p, pe;
  two_prod_(y, hi, &p, &pe);
  return expdd_(p, pe + y * lo);
}
static double fpow_(double x, double y) {
  if (y == 0.0) return 1.0;
  if (x != x || y != y) return 0.0 / 0.0;
  if (x == 1.0) return 1.0;
  if (x == 0.0) return y > 0.0 ? 0.0 : 1.0 / 0.0;
  if (fspec_(x) || fspec_(y)) {
    if (x < 0.0) x = -x; /* an infinite y is even */
    return fexp_(y * flog_(x));
  }
  double ay = y < 0.0 ? -y : y;
  /* every double at or above 2^53 is an even integer */
  int integral = ay >= 9007199254740992.0 || (double)(long long)y == y;
  int odd = ay < 9007199254740992.0 && integral && (((long long)y) & 1);
  if (integral && ay < 0x1p40) {
    double h, l;
    if (pow_int_dd_(x, (uint64_t)(long long)ay, &h, &l)) {
      if (y > 0.0) return h + l;
      double q = 1.0 / h, p, pe;
      two_prod_(h, q, &p, &pe);
      double rem = ((1.0 - p) - pe) - l * q;
      return q + rem * q;
    }
  }
  if (x < 0.0) {
    if (!integral) return 0.0 / 0.0; /* v1: no complex results */
    double r = pow_pos_(-x, y);
    return odd ? -r : r;
  }
  return pow_pos_(x, y);
}
/* two-word Cody-Waite pi/2 reduction -> r in [-pi/4, pi/4], quadrant */
static int rempio2_(double x, double *rp, int *okp) {
  const double P1 = 1.57079632673412561417e+00, P1T = 6.07710050650619224932e-11;
  *okp = 1;
  if (x > 1.0e15 || x < -1.0e15) { *okp = 0; return 0; } /* v1 range end */
  if (x > 1.073741824e9 || x < -1.073741824e9) {
    /* coarse 2pi spin-down first so the quadrant cast stays in range
     * (accuracy here is already ~ulp(x)-limited; documented v1) */
    x -= (double)(long long)(x * 1.59154943091895345608e-01) * 6.28318530717958647693e+00;
  }
  double nd = x * 6.36619772367581382433e-01; /* 2/pi */
  double n = (double)(long long)(nd + (nd >= 0.0 ? 0.5 : -0.5));
  *rp = (x - n * P1) - n * P1T;
  return ((long long)n) & 3;
}
static double ksin_(double r) {
  double r2 = r * r;
  return r * (1.0 + r2 * (-1.0 / 6 + r2 * (1.0 / 120 + r2 * (-1.0 / 5040
       + r2 * (1.0 / 362880 + r2 * (-1.0 / 39916800 + r2 * (1.0 / 6227020800.0
       + r2 * (-1.0 / 1307674368000.0 + r2 * (1.0 / 355687428096000.0)))))))));
}
static double kcos_(double r) {
  double r2 = r * r;
  return 1.0 + r2 * (-1.0 / 2 + r2 * (1.0 / 24 + r2 * (-1.0 / 720
       + r2 * (1.0 / 40320 + r2 * (-1.0 / 3628800 + r2 * (1.0 / 479001600.0
       + r2 * (-1.0 / 87178291200.0 + r2 * (1.0 / 20922789888000.0))))))));
}
static double fsin_(double x) {
  if (x != x || fspec_(x)) return 0.0 / 0.0;
  double r; int ok; int q = rempio2_(x, &r, &ok);
  if (!ok) return 0.0 / 0.0;
  switch (q) {
    case 0: return ksin_(r);
    case 1: return kcos_(r);
    case 2: return -ksin_(r);
    default: return -kcos_(r);
  }
}
static double fcos_(double x) {
  if (x != x || fspec_(x)) return 0.0 / 0.0;
  double r; int ok; int q = rempio2_(x, &r, &ok);
  if (!ok) return 0.0 / 0.0;
  switch (q) {
    case 0: return kcos_(r);
    case 1: return -ksin_(r);
    case 2: return -kcos_(r);
    default: return ksin_(r);
  }
}
/* tan from the same reduction as sin/cos: no extra rounding of a quotient
 * of two separately rounded kernels beyond the one division */
static double ftan_(double x) {
  if (x != x || fspec_(x)) return 0.0 / 0.0;
  double r; int ok; int q = rempio2_(x, &r, &ok);
  if (!ok) return 0.0 / 0.0;
  return (q & 1) ? -kcos_(r) / ksin_(r) : ksin_(r) / kcos_(r);
}
/* atan: Cephes' reduction (tan 3pi/8, 0.66) and rational approximation,
 * ~1 ulp; atan2/asin/acos are built on it */
static double fatan_(double x) {
  const double P0 = -8.750608600031904122785e-01, P1 = -1.615753718733365076637e+01,
               P2 = -7.500855792314704667340e+01, P3 = -1.228866684490136173410e+02,
               P4 = -6.485021904942025371773e+01;
  const double Q0 = 2.485846490142306297962e+01, Q1 = 1.650270098316988542046e+02,
               Q2 = 4.328810604912902668951e+02, Q3 = 4.853903996359136964868e+02,
               Q4 = 1.945506571482613964425e+02;
  const double MOREBITS = 6.123233995736765886130e-17, T3P8 = 2.41421356237309504880;
  const double PIO2 = 1.57079632679489661923, PIO4 = 7.85398163397448309616e-01;
  if (x != x) return x;
  if (x == 0.0) return x;
  int neg = x < 0.0;
  if (neg) x = -x;
  if (x == 1.0 / 0.0) return neg ? -PIO2 : PIO2;
  double y; int flag = 0;
  if (x > T3P8) { y = PIO2; flag = 1; x = -1.0 / x; }
  else if (x <= 0.66) { y = 0.0; }
  else { y = PIO4; flag = 2; x = (x - 1.0) / (x + 1.0); }
  double z = x * x;
  z = z * ((((P0 * z + P1) * z + P2) * z + P3) * z + P4)
        / (((((z + Q0) * z + Q1) * z + Q2) * z + Q3) * z + Q4);
  z = x * z + x;
  if (flag == 2) z += 0.5 * MOREBITS;
  else if (flag == 1) z += MOREBITS;
  y = y + z;
  return neg ? -y : y;
}
static double fatan2_(double y, double x) {
  const double PI = 3.14159265358979323846, PIO2 = 1.57079632679489661923;
  if (x != x || y != y) return 0.0 / 0.0;
  if (x == 0.0) {
    if (y == 0.0) return (draw_(x) >> 63) ? ((draw_(y) >> 63) ? -PI : PI) : y;
    return y > 0.0 ? PIO2 : -PIO2;
  }
  double a = fatan_(y / x);
  if (x > 0.0) return a;
  return ((draw_(y) >> 63) ? a - PI : a + PI);
}
static double fasin_(double x) {
  if (x != x || x > 1.0 || x < -1.0) return 0.0 / 0.0;
  return fatan2_(x, fsqrt_((1.0 - x) * (1.0 + x)));
}
static double facos_(double x) {
  if (x != x || x > 1.0 || x < -1.0) return 0.0 / 0.0;
  return fatan2_(fsqrt_((1.0 - x) * (1.0 + x)), x);
}
V fpr_prim_fn_F64_x2elog(V a) { return bitsd(flog_(dbits(a))); }
V fpr_prim_fn_F64_x2elog2(V a) { return bitsd(flog2_(dbits(a))); }
V fpr_prim_fn_F64_x2eexp(V a) { return bitsd(fexp_(dbits(a))); }
V fpr_prim_fn_F64_x2epow(V a, V b) { return bitsd(fpow_(dbits(a), dbits(b))); }
V fpr_prim_fn_F64_x2esin(V a) { return bitsd(fsin_(dbits(a))); }
V fpr_prim_fn_F64_x2ecos(V a) { return bitsd(fcos_(dbits(a))); }
V fpr_prim_fn_F64_x2etan(V a) { return bitsd(ftan_(dbits(a))); }
V fpr_prim_fn_F64_x2easin(V a) { return bitsd(fasin_(dbits(a))); }
V fpr_prim_fn_F64_x2eacos(V a) { return bitsd(facos_(dbits(a))); }
V fpr_prim_fn_F64_x2eatan(V a) { return bitsd(fatan_(dbits(a))); }
V fpr_prim_fn_F64_x2eatan2(V a, V b) { return bitsd(fatan2_(dbits(a), dbits(b))); }
V fpr_prim_fn_F32_x2elog(V a) { return bitsf((float)flog_((double)fbits(a))); }
V fpr_prim_fn_F32_x2elog2(V a) { return bitsf((float)flog2_((double)fbits(a))); }
V fpr_prim_fn_F32_x2eexp(V a) { return bitsf((float)fexp_((double)fbits(a))); }
V fpr_prim_fn_F32_x2epow(V a, V b) { return bitsf((float)fpow_((double)fbits(a), (double)fbits(b))); }
V fpr_prim_fn_F32_x2esin(V a) { return bitsf((float)fsin_((double)fbits(a))); }
V fpr_prim_fn_F32_x2ecos(V a) { return bitsf((float)fcos_((double)fbits(a))); }
V fpr_prim_fn_F32_x2etan(V a) { return bitsf((float)ftan_((double)fbits(a))); }
V fpr_prim_fn_F32_x2easin(V a) { return bitsf((float)fasin_((double)fbits(a))); }
V fpr_prim_fn_F32_x2eacos(V a) { return bitsf((float)facos_((double)fbits(a))); }
V fpr_prim_fn_F32_x2eatan(V a) { return bitsf((float)fatan_((double)fbits(a))); }
V fpr_prim_fn_F32_x2eatan2(V a, V b) { return bitsf((float)fatan2_((double)fbits(a), (double)fbits(b))); }
V fpr_prim_fn_F32_x2etoInt(V a) { return float_toInt((double)fbits(a)); }
V fpr_prim_fn_F32_x2eofF64(V a) { return bitsf((float)dbits(a)); }

/* dtoa, freestanding and deliberately simple (v1): sign/NaN/Inf/0,
 * fixed-point for 1e-4 <= |x| < 2^63, exponent form outside, sig
 * significant digits (15 for f64, 7 for f32 -- the f32 count is what
 * keeps 0.1f from printing its double-widened noise), trailing zeros
 * trimmed.  NOT shortest-round-trip; Ryu is a follow-up if float
 * text ever becomes a persistence format rather than a display one. */
static uw dtoa(char *out, double x, int sig) {
  char *p = out;
  if (x != x) { p[0]='N'; p[1]='a'; p[2]='N'; return 3; }
  if (x < 0 || (x == 0 && __builtin_signbit(x))) { *p++ = '-'; x = -x; }
  if (x > 1.7e308) { p[0]='I'; p[1]='n'; p[2]='f'; return (uw)(p - out) + 3; }
  if (x == 0) { *p++ = '0'; return (uw)(p - out); }
  int e10 = 0;
  if (x >= 9.2e18 || x < 1e-4) { /* exponent form: normalize to [1,10) */
    while (x >= 10.0) { x /= 10.0; e10++; }
    while (x < 1.0) { x *= 10.0; e10--; }
  }
  /* Display precision belongs to F64, not the target's pointer width.
   * RV32 still prints the full integer part up to the exponent cutoff. */
  uint64_t ip = (uint64_t)x;
  double fr = x - (double)ip;
  { /* integer part */
    char b[24]; int i = 23; uint64_t u = ip; int digs = 0;
    if (u == 0) { b[i--] = '0'; }
    while (u) { b[i--] = (char)('0' + u % 10); u /= 10; digs++; }
    for (int j = i + 1; j <= 23; j++) *p++ = b[j];
    /* a leading "0." consumes NO significant digits -- charging it one
     * (the first version did) printed 1/3 with 14 threes instead of
     * 15, i.e. one digit short of the f64 significand */
    if (digs > sig) digs = sig;
    sig -= digs;
  }
  if (fr > 0 && sig > 0) {
    *p++ = '.';
    char *fst = p;
    while (sig-- > 0) {
      fr *= 10.0;
      int d = (int)fr;
      if (d > 9) d = 9;
      *p++ = (char)('0' + d);
      fr -= d;
      if (fr <= 0) break;
    }
    while (p > fst && p[-1] == '0') p--; /* trim */
    if (p == fst) p--;                    /* bare '.' too */
  }
  if (e10) {
    *p++ = 'e';
    if (e10 < 0) { *p++ = '-'; e10 = -e10; }
    char b[8]; int i = 7;
    while (e10) { b[i--] = (char)('0' + e10 % 10); e10 /= 10; }
    for (int j = i + 1; j <= 7; j++) *p++ = b[j];
  }
  return (uw)(p - out);
}
V fpr_prim_fn_F64_x2estr(V a) {
  char b[40];
  return (V)fpr_mkstr((const uint8_t *)b, dtoa(b, dbits(a), 15));
}
V fpr_prim_fn_F32_x2estr(V a) {
  char b[40];
  return (V)fpr_mkstr((const uint8_t *)b, dtoa(b, (double)fbits(a), 7));
}

/* ---- I64: a 64-bit two's-complement integer, BOXED ---------------------
 * Int is tagged and has XLEN-1 bits. I64 is the whole 64-bit word, for code
 * that needs exact 64-bit arithmetic (wasm i64, C interop, hashes, wire
 * formats).  It WRAPS on overflow, like C's uint64_t and wasm's i64; that
 * is its contract, not an accident, and why it is a separate type from Int.
 * Shift and rotate counts are taken modulo 64.  Division by zero and
 * INT64_MIN / -1 panic, as Int's / does.
 *
 * Boxed, not a raw word as F64 is: a raw word whose bits look like a heap
 * address is followed as a pointer by the copier on send (a value near
 * 2^40 hung a program on this Mac), and integers -- timestamps in
 * milliseconds are about 2^40 -- land there far more often than floats.
 * The box is a fpr_num64_t of variant 4 (fpr.h), which every walker already
 * treats as a leaf: send, drop, keep and arena copy-out copy it by size,
 * veq compares its value, and render prints it as a signed decimal.  So
 * an I64 can sit in lists, records, vectors and polymorphic code.  The
 * price is one 24-byte cell per result (docs/2026-10-05-I64.md). */
static uint64_t u64(V v) {
#if defined(FPR_BUILTIN_RAW) && UINTPTR_MAX > 0xFFFFFFFFu
  return (uint64_t)v;
#else
  return ((fpr_num64_t *)v)->val;
#endif
}
static int64_t i64(V v) { return (int64_t)u64(v); }
static V vu64(uint64_t x) {
#if defined(FPR_BUILTIN_RAW) && UINTPTR_MAX > 0xFFFFFFFFu
  return (V)x;
#else
  fpr_num64_t *b = (fpr_num64_t *)fpr_alloc(sizeof(fpr_num64_t));
  *b = (fpr_num64_t){T_BITS, 4, 64, x};
  return (V)b;
#endif
}
static V vi64(int64_t x) { return vu64((uint64_t)x); }
/* C6 stage 3c: a constructor field declared I64 holds the integer's bits,
 * not a box (the raw-field masks tell every walker never to follow it). The
 * compiler stores a field through toField and reads one through ofField,
 * which boxes it again for the code that uses it. */
static V i64_toField(V a) { return (V)u64(a); }
static V i64_ofField(V bits) { return vu64((uint64_t)bits); }
/* rotations are modular (masked); shifts are not: the compiler proves
 * 0 <= k < 64 (Precond.builtinPres), and the trap is only for a caller that
 * bypassed it (never a masked or undefined shift) */
static unsigned cnt64(V k) { return (unsigned)(bi_trunc_u64(k) & 63u); }
static unsigned shift64(V k) {
  sw n = UNTAG(k);
  if (n < 0 || n >= 64) fpr_trap("I64: shift count out of range");
  return (unsigned)n;
}

static V result_of(unsigned var, V payload) {
  V *r = (V *)fpr_alloc(8 + sizeof(uw));
  ((hdr_t *)r)->tid = T_RESULT;
  ((hdr_t *)r)->var = var;
  FPR_FLD(r, 0) = payload;
  return (V)r;
}
static V ok_v(V payload) { return result_of(0, payload); }
/* The length of a C string without the builtin: on the freestanding
 * targets gcc lowers a non-constant __builtin_strlen to a call to libc's
 * strlen, which the virt and native links do not have. */
static uw cstr_len(const char *s) { uw n = 0; while (s[n]) n++; return n; }
static V err_c(const char *msg) { return result_of(1, (V)fpr_mkstr((const uint8_t *)msg, cstr_len(msg))); }

static V i64_add(V a, V b) { return vu64(u64(a) + u64(b)); }
static V i64_sub(V a, V b) { return vu64(u64(a) - u64(b)); }
static V i64_mul(V a, V b) { return vu64(u64(a) * u64(b)); }
static V i64_div(V a, V b) {
  int64_t x = i64(a), y = i64(b);
  if (y == 0) fpr_trap("I64: division by zero");
  if (x == INT64_MIN && y == -1) return vi64(INT64_MIN);
  int64_t q = x / y, r = x % y;
  if (r != 0 && ((r < 0) != (y < 0))) q -= 1;
  return vi64(q);
}
static V i64_mod(V a, V b) {
  int64_t x = i64(a), y = i64(b);
  if (y == 0) fpr_trap("I64: division by zero");
  if (y == -1) return vi64(0);
  int64_t r = x % y;
  if (r != 0 && ((r < 0) != (y < 0))) r += y;
  return vi64(r);
}
static V i64_quot(V a, V b) {
  int64_t x = i64(a), y = i64(b);
  if (y == 0) fpr_trap("I64: division by zero");
  if (x == INT64_MIN && y == -1) return vi64(INT64_MIN);
  return vi64(x / y);
}
/* the C remainder: its sign is the dividend's; INT64_MIN rem -1 is 0 */
static V i64_rem(V a, V b) {
  if (i64(b) == 0) fpr_trap("I64: division by zero");
  if (i64(b) == -1) return vi64(0);
  return vi64(i64(a) % i64(b));
}
static V i64_divU(V a, V b) {
  if (u64(b) == 0) fpr_trap("I64: division by zero");
  return vu64(u64(a) / u64(b));
}
static V i64_remU(V a, V b) {
  if (u64(b) == 0) fpr_trap("I64: division by zero");
  return vu64(u64(a) % u64(b));
}
static V i64_lt(V a, V b) { return BOOL(i64(a) < i64(b)); }
static V i64_gt(V a, V b) { return BOOL(i64(a) > i64(b)); }
static V i64_le(V a, V b) { return BOOL(i64(a) <= i64(b)); }
static V i64_ge(V a, V b) { return BOOL(i64(a) >= i64(b)); }
static V i64_eq(V a, V b) { return BOOL(u64(a) == u64(b)); }
static V i64_ne(V a, V b) { return BOOL(u64(a) != u64(b)); }
static V i64_ltU(V a, V b) { return BOOL(u64(a) < u64(b)); }
static V i64_gtU(V a, V b) { return BOOL(u64(a) > u64(b)); }
static V i64_leU(V a, V b) { return BOOL(u64(a) <= u64(b)); }
static V i64_geU(V a, V b) { return BOOL(u64(a) >= u64(b)); }
static V i64_and(V a, V b) { return vu64(u64(a) & u64(b)); }
static V i64_or(V a, V b) { return vu64(u64(a) | u64(b)); }
static V i64_xor(V a, V b) { return vu64(u64(a) ^ u64(b)); }
static V i64_not(V a) { return vu64(~u64(a)); }
static V i64_neg(V a) { return vu64(0u - u64(a)); }
static V i64_shl(V a, V k) { return vu64(u64(a) << shift64(k)); }
static V i64_shr(V a, V k) { return vu64(u64(a) >> shift64(k)); }
static V i64_sar(V a, V k) { return vi64(i64(a) >> shift64(k)); } /* arithmetic on every target we build */
static V i64_rotl(V a, V k) { unsigned n = cnt64(k); return n ? vu64((u64(a) << n) | (u64(a) >> (64 - n))) : vu64(u64(a)); }
static V i64_rotr(V a, V k) { unsigned n = cnt64(k); return n ? vu64((u64(a) >> n) | (u64(a) << (64 - n))) : vu64(u64(a)); }
static unsigned bit64(V k) {
  sw n = UNTAG(k);
  if (n < 0 || n >= 64) fpr_trap("I64: bit index out of range");
  return (unsigned)n;
}
static V i64_setBit(V a, V k) { return vu64(u64(a) | ((uint64_t)1 << bit64(k))); }
static V i64_clearBit(V a, V k) { return vu64(u64(a) & ~((uint64_t)1 << bit64(k))); }
static V i64_testBit(V a, V k) { return BOOL((u64(a) >> bit64(k)) & 1u); }
static V i64_mask(V countV, V offsetV) {
  sw n = UNTAG(countV), k = UNTAG(offsetV);
  if (n < 0 || k < 0 || (uint64_t)n > 64u || (uint64_t)k > 64u - (uint64_t)n)
    fpr_trap("I64.mask: out of range");
  return vu64(!n ? 0u : ((~(uint64_t)0 >> (64u - (uint64_t)n)) << k));
}
/* Bit counts written out: without the Zbb extension gcc turns the clz,
 * ctz and popcount builtins into libgcc calls (__clzdi2, ...), and the
 * virt and native links are -nostdlib with no -lgcc.  A zero argument
 * answers 64 for clz and ctz. */
static unsigned clz64(uint64_t x) {
  unsigned n = 0;
  if (!x) return 64;
  if (!(x & 0xFFFFFFFF00000000ull)) { n += 32; x <<= 32; }
  if (!(x & 0xFFFF000000000000ull)) { n += 16; x <<= 16; }
  if (!(x & 0xFF00000000000000ull)) { n += 8;  x <<= 8; }
  if (!(x & 0xF000000000000000ull)) { n += 4;  x <<= 4; }
  if (!(x & 0xC000000000000000ull)) { n += 2;  x <<= 2; }
  if (!(x & 0x8000000000000000ull)) { n += 1; }
  return n;
}
static unsigned ctz64(uint64_t x) {
  unsigned n = 0;
  if (!x) return 64;
  if (!(x & 0x00000000FFFFFFFFull)) { n += 32; x >>= 32; }
  if (!(x & 0x000000000000FFFFull)) { n += 16; x >>= 16; }
  if (!(x & 0x00000000000000FFull)) { n += 8;  x >>= 8; }
  if (!(x & 0x000000000000000Full)) { n += 4;  x >>= 4; }
  if (!(x & 0x0000000000000003ull)) { n += 2;  x >>= 2; }
  if (!(x & 0x0000000000000001ull)) { n += 1; }
  return n;
}
static unsigned popcnt64(uint64_t x) {
  x = x - ((x >> 1) & 0x5555555555555555ull);
  x = (x & 0x3333333333333333ull) + ((x >> 2) & 0x3333333333333333ull);
  x = (x + (x >> 4)) & 0x0F0F0F0F0F0F0F0Full;
  return (unsigned)((x * 0x0101010101010101ull) >> 56);
}
static V i64_clz(V a) { return TAG(clz64(u64(a))); }
static V i64_ctz(V a) { return TAG(ctz64(u64(a))); }
static V i64_popcnt(V a) { return TAG(popcnt64(u64(a))); }

/* conversions with Int: checked Option I64, plus explicit wrapping trunc */
static V some_v(V x) {
  V r = fpr_alloc(8 + sizeof(V));
  ((hdr_t *)r)->tid = T_OPTION; ((hdr_t *)r)->var = 1;
  FPR_FLD(r, 0) = x;
  return r;
}
static V i64_ofInt(V a) {
  int64_t x;
  if (!bi_to_i64_checked(a, &x)) return V_NONE;
  return some_v(vi64(x));
}
static V i64_ofIntU(V a) {
  uint64_t x;
  if (!bi_to_u64_checked(a, &x)) return V_NONE;
  return some_v(vu64(x));
}
static V i64_trunc(V a) {
  if (ISINT(a)) return vu64((uint64_t)(int64_t)UNTAG(a));
  return vu64(bi_trunc_u64(a));
}
static V i64_toInt(V a) {
#if defined(FPR_BUILTIN_RAW) && UINTPTR_MAX > 0xFFFFFFFFu
  return TAG((sw)i64(a));
#else
  return bi_from_i64(i64(a));
#endif
}
/* the halves as unsigned 32-bit Ints, and back (each half masked to 32 bits) */
static V i64_half(uint32_t x) {
#if UINTPTR_MAX > 0xFFFFFFFFu
  return TAG((sw)x);
#elif defined(FPR_BUILTIN_RAW)
  if ((uint64_t)x > (uint64_t)INT_MAX_TAGGED)
    fpr_trap("I64.hi/lo: unsigned half does not fit an Int; use hi32/lo32");
  return TAG((sw)x);
#else
  return bi_from_i64((int64_t)(uint64_t)x); /* past the small range, a cell */
#endif
}
static V i64_hi(V a) { return i64_half((uint32_t)(u64(a) >> 32)); }
static V i64_lo(V a) { return i64_half((uint32_t)u64(a)); }
static V i64_fromParts(V hi, V lo) {
  return vu64(bi_trunc_u64(hi) << 32 | (bi_trunc_u64(lo) & 0xFFFFFFFFu));
}
static V i64_hi32(V a) { return fpr_i32_pack((uint32_t)(u64(a) >> 32)); }
static V i64_lo32(V a) { return fpr_i32_pack((uint32_t)u64(a)); }
static V i64_fromI32s(V hi, V lo) {
  return vu64(((uint64_t)fpr_i32_bits(hi) << 32) | (uint64_t)fpr_i32_bits(lo));
}

/* floats: to a double rounds to nearest; from one truncates toward zero
 * and refuses NaN and values outside the range */
static V i64_toF64(V a) { return bitsd((double)i64(a)); }
static V i64_toF64U(V a) { return bitsd((double)u64(a)); }
static V i64_ofFloat(double d) {
  if (d != d) return V_NONE;
  if (!(d >= -9223372036854775808.0 && d < 9223372036854775808.0)) return V_NONE;
  return some_v(vi64((int64_t)d));
}
static V i64_ofFloatU(double d) {
  if (d != d) return V_NONE;
  if (!(d > -1.0 && d < 18446744073709551616.0)) return V_NONE;
  return some_v(vu64((uint64_t)d));
}
static V i64_ofF32(V a) { return i64_ofFloat(fbits(a)); }
static V i64_ofF32U(V a) { return i64_ofFloatU(fbits(a)); }
static V i64_ofF64(V a) { return i64_ofFloat(dbits(a)); }
static V i64_ofF64U(V a) { return i64_ofFloatU(dbits(a)); }
/* the IEEE bits of a double, and back: what reinterpret means in wasm */
static V i64_ofF64Bits(V a) {
  union { uint64_t u; double d; } c; c.d = dbits(a);
  return vu64(c.u);
}
static V i64_toF64Bits(V a) {
  uint64_t u = u64(a);
  return fpr_f64_from_bits32((uint32_t)(u >> 32), (uint32_t)u);
}

/* text */
static V i64_digits(uint64_t m, int neg) {
  char buf[24]; int i = 24;
  do { buf[--i] = (char)('0' + m % 10u); m /= 10u; } while (m);
  if (neg) buf[--i] = '-';
  return (V)fpr_mkstr((const uint8_t *)buf + i, (uw)(24 - i));
}
static V i64_str(V a) { int64_t x = i64(a); return x < 0 ? i64_digits(0u - (uint64_t)x, 1) : i64_digits((uint64_t)x, 0); }
static V i64_strU(V a) { return i64_digits(u64(a), 0); }
static V i64_hex(V a) {
  char buf[16]; int i = 16; uint64_t m = u64(a);
  do { buf[--i] = "0123456789abcdef"[m & 15u]; m >>= 4; } while (m);
  return (V)fpr_mkstr((const uint8_t *)buf + i, (uw)(16 - i));
}
/* [+-]digits, or [+-]0x hex digits; `_` between digits.  A magnitude past
 * 2^64 is refused; one past the signed range wraps, as a wasm i64 literal
 * does (0xffff_ffff_ffff_ffff is -1). */
static V i64_parse(V s) {
  str_t *t = want_str(s, "I64.parse: not a String");
  uw i = 0, n = t->len, seen = 0;
  int neg = 0; unsigned base = 10; uint64_t m = 0;
  if (i < n && (t->bytes[i] == '-' || t->bytes[i] == '+')) neg = t->bytes[i++] == '-';
  if (i + 1 < n && t->bytes[i] == '0' && t->bytes[i + 1] == 'x') { base = 16; i += 2; }
  for (; i < n; i++) {
    unsigned c = t->bytes[i], d;
    if (c == '_') continue;
    if (c >= '0' && c <= '9') d = c - '0';
    else if (base == 16 && c >= 'a' && c <= 'f') d = c - 'a' + 10;
    else if (base == 16 && c >= 'A' && c <= 'F') d = c - 'A' + 10;
    else return err_c("I64.parse: not a number");
    if (d >= base) return err_c("I64.parse: not a number");
    if (m > (UINT64_MAX - d) / base) return err_c("I64.parse: more than 64 bits");
    m = m * base + d; seen++;
  }
  if (!seen) return err_c("I64.parse: no digits");
  return ok_v(vu64(neg ? 0u - m : m));
}

FPR_FN(fpr_g_I64_x2e_x2b, i64_add, 2);
FPR_FN(fpr_g_I64_x2e_x2d, i64_sub, 2);
FPR_FN(fpr_g_I64_x2e_x2a, i64_mul, 2);
FPR_FN(fpr_g_I64_x2e_x2f, i64_div, 2);
FPR_FN(fpr_g_I64_x2emod, i64_mod, 2);
FPR_FN(fpr_g_I64_x2equot, i64_quot, 2);
FPR_FN(fpr_g_I64_x2erem, i64_rem, 2);
FPR_FN(fpr_g_I64_x2edivU, i64_divU, 2);
FPR_FN(fpr_g_I64_x2eremU, i64_remU, 2);
FPR_FN(fpr_g_I64_x2e_x3c, i64_lt, 2);
FPR_FN(fpr_g_I64_x2e_x3e, i64_gt, 2);
FPR_FN(fpr_g_I64_x2e_x3c_x3d, i64_le, 2);
FPR_FN(fpr_g_I64_x2e_x3e_x3d, i64_ge, 2);
FPR_FN(fpr_g_I64_x2e_x3d_x3d, i64_eq, 2);
FPR_FN(fpr_g_I64_x2e_x21_x3d, i64_ne, 2);
FPR_FN(fpr_g_I64_x2eltU, i64_ltU, 2);
FPR_FN(fpr_g_I64_x2egtU, i64_gtU, 2);
FPR_FN(fpr_g_I64_x2eleU, i64_leU, 2);
FPR_FN(fpr_g_I64_x2egeU, i64_geU, 2);
FPR_FN(fpr_g_I64_x2eand, i64_and, 2);
FPR_FN(fpr_g_I64_x2eor, i64_or, 2);
FPR_FN(fpr_g_I64_x2exor, i64_xor, 2);
FPR_FN(fpr_g_I64_x2enot, i64_not, 1);
FPR_FN(fpr_g_I64_x2eneg, i64_neg, 1);
FPR_FN(fpr_g_I64_x2eshl, i64_shl, 2);
FPR_FN(fpr_g_I64_x2eshrU, i64_shr, 2);
FPR_FN(fpr_g_I64_x2eshr, i64_sar, 2);
FPR_FN(fpr_g_I64_x2erotl, i64_rotl, 2);
FPR_FN(fpr_g_I64_x2erotr, i64_rotr, 2);
FPR_FN(fpr_g_I64_x2esetBit, i64_setBit, 2);
FPR_FN(fpr_g_I64_x2eclearBit, i64_clearBit, 2);
FPR_FN(fpr_g_I64_x2etestBit, i64_testBit, 2);
FPR_FN(fpr_g_I64_x2emask, i64_mask, 2);
FPR_FN(fpr_g_I64_x2eclz, i64_clz, 1);
FPR_FN(fpr_g_I64_x2ectz, i64_ctz, 1);
FPR_FN(fpr_g_I64_x2epopcnt, i64_popcnt, 1);
FPR_FN(fpr_g_I64_x2eofInt, i64_ofInt, 1);
FPR_FN(fpr_g_I64_x2eofIntU, i64_ofIntU, 1);
FPR_FN(fpr_g_I64_x2etruncN, i64_trunc, 1);
FPR_FN(fpr_g_I64_x2etoField, i64_toField, 1);
FPR_FN(fpr_g_I64_x2eofField, i64_ofField, 1);
FPR_FN(fpr_g_I64_x2etoInt, i64_toInt, 1);
FPR_FN(fpr_g_I64_x2ehi, i64_hi, 1);
FPR_FN(fpr_g_I64_x2elo, i64_lo, 1);
FPR_FN(fpr_g_I64_x2efromParts, i64_fromParts, 2);
FPR_FN(fpr_g_I64_x2ehi32, i64_hi32, 1);
FPR_FN(fpr_g_I64_x2elo32, i64_lo32, 1);
FPR_FN(fpr_g_I64_x2efromI32s, i64_fromI32s, 2);
FPR_FN(fpr_g_I64_x2etoF64, i64_toF64, 1);
FPR_FN(fpr_g_I64_x2etoF64U, i64_toF64U, 1);
FPR_FN(fpr_g_I64_x2eofF32, i64_ofF32, 1);
FPR_FN(fpr_g_I64_x2eofF32U, i64_ofF32U, 1);
FPR_FN(fpr_g_I64_x2eofF64, i64_ofF64, 1);
FPR_FN(fpr_g_I64_x2eofF64U, i64_ofF64U, 1);
FPR_FN(fpr_g_I64_x2eofF64Bits, i64_ofF64Bits, 1);
FPR_FN(fpr_g_I64_x2etoF64Bits, i64_toF64Bits, 1);
FPR_FN(fpr_g_I64_x2estr, i64_str, 1);
FPR_FN(fpr_g_I64_x2estrU, i64_strU, 1);
FPR_FN(fpr_g_I64_x2ehex, i64_hex, 1);
FPR_FN(fpr_g_I64_x2eparse, i64_parse, 1);

/* I32 bridges belong to Base's wide numeric runtime. The integer-only
 * implementation lives in i32.c and also links into manual Builtin. */
static V i32_ofI64(V a) { return fpr_i32_pack((uint32_t)u64(a)); }
static V i32_toI64(V a) { return vi64((int32_t)fpr_i32_bits(a)); }
static V i32_toI64U(V a) { return vu64(fpr_i32_bits(a)); }
static V i32_toF64(V a) { return bitsd((double)(int32_t)fpr_i32_bits(a)); }
static V i32_toF64U(V a) { return bitsd((double)fpr_i32_bits(a)); }
static V i32_toF32(V a) { return bitsf((float)(int32_t)fpr_i32_bits(a)); }
static V i32_toF32U(V a) { return bitsf((float)fpr_i32_bits(a)); }
static V i32_ofFloat(double d,int unsign) {
  /* Bounds apply to the integer after truncation toward zero. Both
   * endpoint+fraction cases have defined int64_t casts and preserve wasm
   * truncation semantics: -0.5 -> 0 unsigned, -2147483648.5 -> INT32_MIN. */
  if (unsign ? !(d>-1.0 && d<4294967296.0)
             : !(d>-2147483649.0 && d<2147483648.0)) return V_NONE;
  return some_v(fpr_i32_pack((uint32_t)(int64_t)d));
}
static V i32_ofF64(V a) {
  return i32_ofFloat(dbits(a),0);
}
static V i32_ofF64U(V a) {
  return i32_ofFloat(dbits(a),1);
}
static V i32_ofF32(V a) {
  return i32_ofFloat((double)fbits(a),0);
}
static V i32_ofF32U(V a) {
  return i32_ofFloat((double)fbits(a),1);
}
static V i32_ofF32Bits(V a) {
  union { float f;uint32_t u; } c;c.f=fbits(a);
  return fpr_i32_pack(c.u);
}
static V i32_toF32Bits(V a) { return fpr_f32_from_bits32(fpr_i32_bits(a)); }
FPR_FN(fpr_g_I32_x2etruncNI64,i32_ofI64,1);
FPR_FN(fpr_g_I32_x2etoI64,i32_toI64,1); FPR_FN(fpr_g_I32_x2etoI64U,i32_toI64U,1);
FPR_FN(fpr_g_I32_x2etoF64,i32_toF64,1); FPR_FN(fpr_g_I32_x2etoF64U,i32_toF64U,1);
FPR_FN(fpr_g_I32_x2etoF32,i32_toF32,1); FPR_FN(fpr_g_I32_x2etoF32U,i32_toF32U,1);
FPR_FN(fpr_g_I32_x2eofF64,i32_ofF64,1); FPR_FN(fpr_g_I32_x2eofF64U,i32_ofF64U,1);
FPR_FN(fpr_g_I32_x2eofF32,i32_ofF32,1); FPR_FN(fpr_g_I32_x2eofF32U,i32_ofF32U,1);
FPR_FN(fpr_g_I32_x2eofF32Bits,i32_ofF32Bits,1); FPR_FN(fpr_g_I32_x2etoF32Bits,i32_toF32Bits,1);

/* ---- static PAP objects (symbol names = mangled FPRISC names) ---------- */
FPR_FN(fpr_prim_obj__x2b, fpr_prim_fn__x2b, 2);       /* +  */
FPR_FN(fpr_prim_obj__x2d, fpr_prim_fn__x2d, 2);       /* -  */
FPR_FN(fpr_prim_obj__x2a, fpr_prim_fn__x2a, 2);       /* *  */
FPR_FN(fpr_prim_obj__x2f, fpr_prim_fn__x2f, 2);       /* /  */
FPR_FN(fpr_prim_obj__x3d_x3d, fpr_prim_fn__x3d_x3d, 2);    /* == */
FPR_FN(fpr_prim_obj__x21_x3d, fpr_prim_fn__x21_x3d, 2);    /* != */
FPR_FN(fpr_prim_obj__x3c, fpr_prim_fn__x3c, 2);        /* <  */
FPR_FN(fpr_prim_obj__x3e, fpr_prim_fn__x3e, 2);        /* >  */
FPR_FN(fpr_prim_obj__x3c_x3d, fpr_prim_fn__x3c_x3d, 2);    /* <= */
FPR_FN(fpr_prim_obj__x3e_x3d, fpr_prim_fn__x3e_x3d, 2);    /* >= */
FPR_FN(fpr_prim_obj_strcat, fpr_prim_fn_strcat, 2);
FPR_FN(fpr_prim_obj_print, fpr_prim_fn_print, 1);
FPR_FN(fpr_prim_obj_String_x2elen, fpr_prim_fn_String_x2elen, 1);
FPR_FN(fpr_prim_obj__x21, fpr_prim_fn__x21, 2);
FPR_FN(fpr_prim_obj_str, fpr_prim_fn_str, 1);
FPR_FN(fpr_prim_obj_error, fpr_prim_fn_error, 1);

FPR_FN(fpr_g_charAt, g_charAt, 2);
FPR_FN(fpr_g_strlen, g_strlen, 1);
FPR_FN(fpr_g_chr, g_chr, 1);
FPR_FN(fpr_g_substr, g_substr, 3);
FPR_FN(fpr_g_strJoin, g_strJoin, 2);
FPR_FN(fpr_g_strSha256Blocks, g_sha256_blocks, 2);
FPR_FN(fpr_g_strCompare, g_strCompare, 2);
FPR_FN(fpr_g_strFindByte, g_strFindByte, 4);
FPR_FN(fpr_g_strFindSpace, g_strFindSpace, 3);
FPR_FN(fpr_g_strDigits, g_strDigits, 3);
FPR_FN(fpr_g__x24fnIs, g_fn_is, 2);
FPR_FN(fpr_g_nodeGet, g_nodeGet, 2);
FPR_FN(fpr_g_nodeWith, g_nodeWith, 4);
FPR_FN(fpr_g_nodeSet, g_nodeSet, 3);
FPR_FN(fpr_g_sortListWith, g_sortListWith, 2);
FPR_FN(fpr_g_drop, g_drop, 1);
FPR_FN(fpr_g_Debug_x2earcLive, g_arcLive, 1); /* debug/test only: ARC amendment A4 */
FPR_FN(fpr_g_heapUsed, g_heapUsed, 1);


#ifdef FPR_POSIX_EMBED
void fpr_embed_reset_memory(void) {
  __builtin_memset(fpr_harts, 0, sizeof fpr_harts);
  __builtin_memset(hart_bkts, 0, sizeof hart_bkts);
  fpr_smp_go = fpr_shutdown = 0;
  fpr_grow_memory = 0;
  fpr_panic_persist = 0;
  fpr_pid_quiet = 0;
  fpr_static_lo = fpr_static_hi = 0;

  img_bits = 0;
  img_base = 0;
  img_units = img_shift = img_count = 0;
  img_list = img_pid_hit = img_recent = 0;
  __builtin_memset(&img_lock, 0, sizeof img_lock);

  __builtin_memset(&grant_fl, 0, sizeof grant_fl);
  __builtin_memset(&bkt_fl, 0, sizeof bkt_fl);
  __builtin_memset(bootstrap_scopes, 0, sizeof bootstrap_scopes);
  __builtin_memset(boot_pends, 0, sizeof boot_pends);
  __builtin_memset(region_seq_next, 0, sizeof region_seq_next);
  fpr_grow_count = fpr_grow_bytes = 0;
  __builtin_memset(growlog, 0, sizeof growlog);

  __builtin_memset(arct0, 0, sizeof arct0);
  arct = arct0;
  arc_cap = ARC_CAP0;
  arc_spare = 0;
  arc_spare_cap = 0;
  arc_live = arc_used = arc_hwm = arc_grows = arc_compactions = 0;
  __builtin_memset(&arc_lock, 0, sizeof arc_lock);
  rx_grows = rx_hwm = 0;

  region_shared_copies = region_shared_full = 0;
  region_opens = region_cycles = region_call_opens = pend_grows = 0;
  region_deferrals = region_declines = region_adoptions = region_adopted_bytes = 0;
#ifdef FPR_BUMP_CHECK
  bump_checks = bump_checks_open = bump_refills = 0;
#endif
#if defined(FPR_LAYOUT_CHECK) || defined(FPR_COMPACT_CELLS)
  raw_cache_key = raw_cache_mask = 0;
#endif
#if defined(FPR_COMPACT_CELLS) && defined(FPR_LAYOUT_CHECK)
  __builtin_memset(layout_extents, 0, sizeof layout_extents);
  __builtin_memset(&layout_extent_lock, 0, sizeof layout_extent_lock);
#endif
#ifdef FPR_LAYOUT_REPORT
  layout_seen = 0;
#endif
  __builtin_memset(&log_lock, 0, sizeof log_lock);
  __builtin_memset(&fpr_con_lock, 0, sizeof fpr_con_lock);
  stage_used = stage_dropped = 0;
  echo_total = echo_win_base = echo_used = echo_suppressed = 0;
  log_actor = 0;
}
#endif
