/* ---- strJoin: the string operation a library cannot build cheaply -------
 * One allocation and a copy; joining n pieces by repeated strcat copies the
 * accumulator n times (docs/2026-09-19-PRELIM_BASE_LIBRARY_DESIGN.md).
 * strCmp, strIndexOf, strIndexFrom and parseInt are FP-RISC in
 * core/prelude.fpr, with Sol's names and contracts. */
static str_t *want_str(V v, const char *who) {
  if (ISINT(v) || TID(v) != T_STR) fpr_trap(who);
  return (str_t *)v;
}
static int is_cons(V v) { return ISPTR(v) && TID(v) == T_LIST && ((hdr_t *)v)->var == 1; }
static V g_strJoin(V sepv, V list) {
  str_t *sep = want_str(sepv, "strJoin: the separator is not a String");
  uw total = 0, n = 0;
  str_t *piece = 0;
  for (V c = list; is_cons(c); c = ((V *)((char *)c + 8))[1]) {
    str_t *x = want_str(((V *)((char *)c + 8))[0], "strJoin: not a List of String");
    if (x->len) {
      if (x->len > ~(uw)0 - total) fpr_trap("strJoin: size overflow");
      total += x->len;
      piece = x;
    }
    n++;
  }
  if (n > 1 && sep->len) {
    if (sep->len > (~(uw)0 - total) / (n - 1)) fpr_trap("strJoin: size overflow");
    total += (n - 1) * sep->len;
    if (!piece) piece = sep;
  }
  if (!total) return (V)&empty_string;
  if (total == 1) return (V)&byte_strings[piece->bytes[0]];
  if (total > ~(uw)0 - sizeof(str_t)) fpr_trap("strJoin: size overflow");
  if (piece->len == total) {
    if (!fpr_in_heap((V)piece)) return (V)piece;
    return (V)fpr_mkstr(piece->bytes, total);
  }
  str_t *out = (str_t *)fpr_alloc(sizeof(str_t) + total);
  out->tid = T_STR; out->var = 0; out->len = total;
  uw at = 0, i = 0;
  for (V c = list; is_cons(c); c = ((V *)((char *)c + 8))[1], i++) {
    str_t *x = (str_t *)((V *)((char *)c + 8))[0];
    if (i) { str_copy(out->bytes + at, sep->bytes, sep->len); at += sep->len; }
    str_copy(out->bytes + at, x->bytes, x->len);
    at += x->len;
  }
  return (V)out;
}
/* Intent: process complete SHA-256 blocks on hosted targets, retaining
 * std/sha's immutable state, tail buffering and final padding. No input
 * pointer survives an allocation. Non-hosted builds select the fallback. */
#if defined(FPR_POSIX) && !defined(FPR_QOSAPP)
#include "sha256.h"
#endif
static V g_sha256_blocks(V state, V bytes) {
#if defined(FPR_POSIX) && !defined(FPR_QOSAPP)
  str_t *s = want_str(state, "SHA-256 state"), *buf = want_str(bytes, "SHA-256 input");
  if (s->len != 32) return (V)&empty_string;
  uint32_t h[8];
  for (unsigned i=0; i<8; ++i) h[i] = fpr_sha256_be32(s->bytes+4*i);
  for (uw block=0; block<buf->len/64; ++block)
    fpr_sha256_compress(h, buf->bytes+64*block);
  uint8_t out[32];
  for (unsigned i=0; i<32; ++i) out[i]=(uint8_t)(h[i/4]>>(24-8*(i%4)));
  return (V)fpr_mkstr(out, sizeof out);
#else
  (void)state; (void)bytes;
  return (V)&empty_string;
#endif
}

/* ---- strCompare: byte order, -1 / 0 / 1 (prelude strCmp) ---------------
 * memcmp (a byte loop off posix) over the shorter length, then the lengths: the answer the
 * prelude's byte loop gave, at memcmp's speed (a map keyed by String
 * compares at every node it passes). */
static V g_strCompare(V av, V bv) {
  str_t *a = want_str(av, "strCompare: not a String");
  str_t *b = want_str(bv, "strCompare: not a String");
  uw n = a->len < b->len ? a->len : b->len;
  /* a word at a time, no libc (freestanding images link no memcmp, and map
   * keys are short: the call cost more than the compare).  The first
   * differing word, read big-endian, orders as its first differing byte.
   * The last word is read whole and cut to the bytes that count: a String's
   * bytes start on a word boundary of its cell, so the word that holds its
   * last byte lies in the same eight aligned bytes (never across a page),
   * and what follows the last byte is masked off before it is compared.
   * Keys of a few letters were otherwise a byte loop that ends where the
   * data says, a branch the processor cannot predict. */
  int c = 0;
  uw i = 0;
#if defined(__BYTE_ORDER__) && __BYTE_ORDER__ == __ORDER_LITTLE_ENDIAN__ && UINTPTR_MAX > UINT32_MAX
  /* the first byte alone settles most compares of unrelated keys, and the
   * answer is ready a few cycles sooner than the word's: the branch a map
   * walk takes on it is a guess either way, and resolves that much earlier */
  if (n && a->bytes[0] != b->bytes[0]) return TAG(a->bytes[0] < b->bytes[0] ? -1 : 1);
  if (!(((uw)a | (uw)b) & 7)) {
    for (; i < n; i += 8) {
      uint64_t p, q;
      __builtin_memcpy(&p, a->bytes + i, 8);
      __builtin_memcpy(&q, b->bytes + i, 8);
      if (p == q) continue;
      uw rest = n - i;
      if (rest < 8) {
        uint64_t keep = ~(uint64_t)0 >> (64 - 8 * rest);
        p &= keep; q &= keep;
        if (p == q) break;
      }
      p = __builtin_bswap64(p); q = __builtin_bswap64(q);
      c = p < q ? -1 : 1;
      break;
    }
    i = n;
  }
#endif
  for (; !c && i < n; i++) if (a->bytes[i] != b->bytes[i]) c = a->bytes[i] < b->bytes[i] ? -1 : 1;
  if (c == 0) c = a->len < b->len ? -1 : a->len > b->len ? 1 : 0;
  return TAG(c);
}
/* ---- byte scans behind std/string ------------------------------------------
 * std/string's _charFrom, _wordEnd and _digitsGo were byte loops in FP-RISC: a
 * charAt, a compare and a fuel tick a byte.  These answer the same, byte for
 * byte, trap for trap: the loops read s only at i < n, so a scan that reaches
 * the end of the String before n traps where charAt would have (index =
 * the String's length), and one that stops first never looks further.  Each
 * is one pass over at most len s bytes (Cost.hs primCostOf: work 1 + len s,
 * no allocation). */
static str_t *scan_str(V sv) {
  if (ISINT(sv) || TID(sv) != T_STR) fpr_trap("String.at: not a string");
  return (str_t *)sv;
}
/* Byte scans a word at a time (64-bit little-endian, the cell's bytes on
 * a word boundary).  Only whole aligned words are read: a String's bytes
 * start on a word boundary of its cell, so the word holding its first or
 * last byte lies in the same eight aligned bytes (never across a page, the
 * reasoning g_strCompare's last word rests on).  Bytes of the first word
 * below the start are forced to 0xff, which no test below flags and which
 * borrows nothing; a hit at or past the end is cut to the end. */
#if defined(__BYTE_ORDER__) && __BYTE_ORDER__ == __ORDER_LITTLE_ENDIAN__ && UINTPTR_MAX > UINT32_MAX
#define SCAN_WORDS 1
static const uint64_t scan_ones = 0x0101010101010101ull, scan_highs = 0x8080808080808080ull;
static inline uint64_t scan_word(const uint8_t *p, uw w0) {
  uint64_t w;
  __builtin_memcpy(&w, p + w0, 8);
  return w;
}
#endif
/* the first k in [i, end) with p[k] == c, else end.  A byte of w equal to c
 * is a zero byte of w ^ pat, and the lowest flagged byte of
 * (x - 0x01..) & ~x & 0x80.. is exactly the first zero byte (a borrow only
 * flags bytes above a zero one). */
static uw scan_byte(const uint8_t *p, uw i, uw end, uint8_t c) {
  if (i >= end) return end; /* no word to read: i may be past the bytes */
#ifdef SCAN_WORDS
  if (!((uw)p & 7)) {
    const uint64_t pat = scan_ones * c;
    uw w0 = i & ~(uw)7;
    uint64_t x = (scan_word(p, w0) ^ pat) | ((1ull << ((i & 7) * 8)) - 1);
    for (;;) {
      uint64_t z = (x - scan_ones) & ~x & scan_highs;
      if (z) {
        uw k = w0 + ((uw)__builtin_ctzll(z) >> 3);
        return k < end ? k : end;
      }
      w0 += 8;
      if (w0 >= end) return end;
      x = scan_word(p, w0) ^ pat;
    }
  }
#endif
  for (; i < end; i++) if (p[i] == c) return i;
  return end;
}
/* the first k in [i, end) that isSpace holds for (32, or 9..13), else end.
 * A word's bytes below 33 are flagged by (w - 0x21..) & ~w & 0x80.. (the
 * lowest flagged one exactly, as above); each is then tested itself. */
static uw scan_space(const uint8_t *p, uw i, uw end) {
  if (i >= end) return end; /* no word to read: i may be past the bytes */
#ifdef SCAN_WORDS
  if (!((uw)p & 7)) {
    uw w0 = i & ~(uw)7;
    uint64_t x = scan_word(p, w0) | ((1ull << ((i & 7) * 8)) - 1);
    for (;;) {
      uint64_t z = (x - scan_ones * 33) & ~x & scan_highs;
      while (z) {
        uw k = w0 + ((uw)__builtin_ctzll(z) >> 3);
        if (k >= end) return end;
        uint8_t b = p[k];
        if (b == 32 || (uint8_t)(b - 9) <= 4) return k;
        /* not a space: look again above it, with it and all below it
         * forced to 0xff (no flag, no borrow) */
        uw sh = (k - w0 + 1) * 8;
        if (sh >= 64) { z = 0; break; }
        x |= (1ull << sh) - 1;
        z = (x - scan_ones * 33) & ~x & scan_highs;
      }
      w0 += 8;
      if (w0 >= end) return end;
      x = scan_word(p, w0);
    }
  }
#endif
  for (; i < end; i++) {
    uint8_t b = p[i];
    if (b == 32 || (uint8_t)(b - 9) <= 4) return i;
  }
  return end;
}
/* strFindByte s c i n (std/string _charFrom): where byte c first occurs at or
 * after i (before n), or -1 */
static V g_strFindByte(V sv, V cv, V iv, V nv) {
  sw i = fpr_int_near(iv), n = fpr_int_near(nv), c = fpr_int_near(cv);
  if (i >= n) return TAG(-1);
  str_t *s = scan_str(sv);
  if (i < 0) fpr_trap_at("String.at", iv, s->len);
  uw end = (uw)n < s->len ? (uw)n : s->len;
  if (c >= 0 && c <= 255) {
    uw k = scan_byte(s->bytes, (uw)i, end, (uint8_t)c);
    if (k < end) return TAG((sw)k);
  }
  if ((uw)n > s->len) fpr_trap_at_n("String.at", (sw)s->len, s->len);
  return TAG(-1);
}
/* strFindSpace s pos n (std/string _wordEnd): the first byte at or after pos
 * (before n) that isSpace holds for (32, or 9..13), or n */
static V g_strFindSpace(V sv, V posv, V nv) {
  sw pos = fpr_int_near(posv), n = fpr_int_near(nv);
  if (pos >= n) return nv;
  str_t *s = scan_str(sv);
  if (pos < 0) fpr_trap_at("String.at", posv, s->len);
  uw end = (uw)n < s->len ? (uw)n : s->len;
  uw k = scan_space(s->bytes, (uw)pos, end);
  if (k < end) return TAG((sw)k);
  if ((uw)n > s->len) fpr_trap_at_n("String.at", (sw)s->len, s->len);
  return nv;
}
/* strDigits s i n (std/string _digitsGo s i n 0): the decimal digits of
 * [i, n) accumulated NEGATIVELY (so the most negative Int is reachable),
 * or 1 at a byte that is not a digit, or 2 when the value would pass the
 * Int.  The same tests, in the same order, as _digitsGo's FP-RISC. */
static V g_strDigits(V sv, V iv, V nv) {
  sw i = fpr_int_near(iv), n = fpr_int_near(nv), acc = 0;
  if (i >= n) return TAG(0);
  str_t *s = scan_str(sv);
  if (i < 0) fpr_trap_at("String.at", iv, s->len);
  const sw lo = INT_MIN_TAGGED, lo10 = lo / 10; /* intMin Unit */
  /* acc is never above 0 (it starts there and only goes down), so of the
   * range tests only acc < (intMin + d) / 10 can fail, and only once acc is
   * at or below intMin / 10 */
  uw end = (uw)n < s->len ? (uw)n : s->len;
  for (uw k = (uw)i; k < end; k++) {
    sw d = (sw)s->bytes[k] - 48;
    if ((uw)d > 9) return TAG(1);
    if (acc <= lo10 && acc < (lo + d) / 10) return TAG(2);
    acc = acc * 10 - d;
  }
  if ((uw)n > s->len) fpr_trap_at_n("String.at", (sw)s->len, s->len);
  return TAG(acc);
}
/* $fnIs f g: f is the function value g -- the same code, nothing captured
 * (Reuse lookupTwins: a map lookup's comparator, against the one the unit's
 * empty maps all carry).  Anything else answers False, and the caller takes
 * its general path. */
static V g_fn_is(V f, V g) {
  if (ISINT(f) || ISINT(g) || !f || !g || TID(f) != T_PAP || TID(g) != T_PAP) return V_FALSE;
  pap_t *a = (pap_t *)f, *b = (pap_t *)g;
  return a->fn == b->fn && a->nargs == 0 && b->nargs == 0 && a->arity == b->arity ? V_TRUE : V_FALSE;
}
/* ---- nodeGet / nodeWith / nodeSet: a constructor cell read and written
 * by field NUMBER (std/hashmap's trie node: sixteen children, the one to
 * take chosen by four bits of a hash).  A cell is its 8-byte header, which is
 * two words on a 32-bit target, and then its fields, a word each: counting the
 * header as one word there puts a child over the constructor number, which only
 * a walker (a send, a region's copy) reads.  nodeGet i x reads field i.  nodeWith n i x v is
 * a fresh copy of x, a cell of n fields, with field i replaced: the
 * persistent update.  nodeSet i x v stores into x itself and answers x: the
 * compiler puts it where it has shown x has one holder (Reuse's owned maps),
 * never the source.  The field number is the caller's to get right, as a
 * constructor's own field offsets are. */
/* The compiler lets only std/hashmap name these (Compile.hs
 * privilegedBuiltins), so x is std/hashmap's node by construction.  The one
 * guard on every call is the field number: at most TAG(NODE_MAX_FIELDS - 1),
 * one unsigned compare (a negative or too-large Int, or a pointer, fails
 * it), so a std bug cannot index far past a cell.  FPR_NODE_CHECK adds
 * the full checks -- x a constructor cell (not a tagged Int, null, or a
 * runtime-internal string/closure/vector cell) and the field number inside
 * x's own layout (a layout-table lookup).  The cell checks alone, without
 * the lookup, added 3.1% to treemap_hashmap's instructions under callgrind
 * (3.128G -> 3.226G), too dear for the trie's hot path by default. */
#define NODE_MAX_FIELDS 64
static inline void node_check(const char *who, V i, V x) {
  if ((uw)i > (uw)TAG(NODE_MAX_FIELDS - 1)) fpr_cpanic(who);
#ifdef FPR_NODE_CHECK
  if (!ISINT(i) || !x || ISINT(x) || (TID(x) >= T_STR && TID(x) <= T_BIGINT)) fpr_cpanic(who);
  if ((uw)UNTAG(i) >= fpr_layout_fields(TID(x), ((hdr_t *)x)->var)) fpr_cpanic(who);
#else
  (void)x;
#endif
}
static inline V *node_fields(V x) { return (V *)((char *)x + sizeof(hdr_t)); }
static V g_nodeGet(V i, V x) {
  node_check("nodeGet: not a constructor cell, or field number out of range", i, x);
  return node_fields(x)[UNTAG(i)];
}
static V g_nodeWith(V n, V i, V x, V v) {
  node_check("nodeWith: not a constructor cell, or field number out of range", i, x);
  if ((uw)n > (uw)TAG(NODE_MAX_FIELDS) || (uw)i >= (uw)n) fpr_cpanic("nodeWith: field count out of range");
#ifdef FPR_NODE_CHECK
  if ((uw)UNTAG(n) != fpr_layout_fields(TID(x), ((hdr_t *)x)->var)) fpr_cpanic("nodeWith: field count is not the cell's");
#endif
  uw fields = (uw)UNTAG(n);
  V c = fpr_alloc(sizeof(hdr_t) + fields * sizeof(V));
  *(hdr_t *)c = *(hdr_t *)x;
  /* a word loop: freestanding images link no memcpy */
  for (uw f = 0; f < fields; f++) node_fields(c)[f] = node_fields(x)[f];
  node_fields(c)[UNTAG(i)] = v;
  return c;
}
static V g_nodeSet(V i, V x, V v) {
  node_check("nodeSet: not a constructor cell, or field number out of range", i, x);
  node_fields(x)[UNTAG(i)] = v;
  return x;
}
static V g_arcLive(V d) {
  (void)d;
  if (fpr_plane_memory) return TAG((sw)fpr_plane_memory->arc_live());
  return TAG(fpr_arc_live());
}



/* ---- panic ---------------------------------------------------------- */
/* The core writes '\n' and nothing else.  Whether a line also needs a
 * carriage return is a fact about the DEVICE -- a raw 16550 does, a posix
 * stream does not -- so it is hal_putc's to add (machine/virt, machine/builtin).
 * It used to be inserted here, which made every hosted program's stdout
 * CRLF and every check pipe its output through `tr -d '\r'`. */
/* Diagnostics -- a panic's last words, and [warn]/[ERR] log echo -- go to
 * hal_eputc.  On a board with one console it IS hal_putc (this weak
 * default); a hosted target (machine/posix) defines it to write stderr, so
 * a program's stdout carries only what the program printed and a pipeline
 * never mistakes a panic for data.  FPR_DIAG_STDOUT=1 restores the old
 * single-stream behaviour there (roadmap #39, item C). */
__attribute__((weak)) void hal_console_bytes(const char *bytes, uw len) {
  for (uw i = 0; i < len; i++) hal_putc(bytes[i]);
}
__attribute__((weak)) void hal_eputc(char c) { hal_putc(c); }
/* a console with no buffer of its own has nothing to write out */
__attribute__((weak)) void hal_console_flush(void) {}
__attribute__((weak)) void hal_diag_bytes(const char *bytes, uw len) {
  for (uw i = 0; i < len; i++) hal_eputc(bytes[i]);
}
static void praw(const char *s) {
  while (*s) hal_eputc(*s++);
}

extern uw fpr_current_id(void);
static void pdec(uw u) {
  char b[24]; int i = 23;
  if (u == 0) b[i--] = '0';
  while (u) { b[i--] = '0' + (u % 10); u /= 10; }
  for (int j = i + 1; j <= 23; j++) hal_eputc(b[j]);
}
void fpr_logput(int sev, const char *b, uw n);
/* #24: last-words persistence.  A hosted target (qosp via entry.c)
 * points this at its storage syscall, so a crash-restart loop stops
 * destroying its own evidence: the record lands as "sys/panic\n<msg>"
 * in the append-only kv log, visible to Disk.qa on the next boot.
 * NULL everywhere else -- a machine boot cannot run the storage
 * actor's RPC from panic context, and honesty beats a fake hook. */
void (*fpr_panic_persist)(const char *msg, uw n);
#ifndef FPR_BUILTIN
/* the message is (bytes, length), not a C string: a user's `error` text is
 * printed from its own String, whole, with no copy into a shared buffer */
void fpr_cpanic_n(const char *m, uw n) {
  static int in_panic;
  if (!in_panic) {
    in_panic = 1;
    fpr_logput(2, m, n); /* the error ring keeps the last words */
    if (fpr_panic_persist) fpr_panic_persist(m, n);
  }
  praw("\n*** FPRISC PANIC [actor ");
  pdec(fpr_current_id());
  praw("]: ");
  for (uw i = 0; i < n; i++) hal_eputc(m[i]);
  praw(" ***\n");
  hal_poweroff(1); /* QEMU: exit 1; real HW: no-op, park below */
  for (;;) FPR_PARK();
}
void fpr_cpanic(const char *m) {
  uw n = 0;
  while (m[n]) n++;
  fpr_cpanic_n(m, n);
}

#endif

/* the `error` builtin's V-taking twin: funnel through fpr_cpanic so a
 * user-level panic reaches the error ring and the persist hook exactly
 * like a runtime one (it previously printed raw and died -- last words
 * that never made /logs/errors). */
void fpr_panic(V s) {
  if (!ISINT(s) && TID(s) == T_STR) {
    str_t *t = (str_t *)s;
    fpr_trap_n((const char *)t->bytes, t->len);
  }
  fpr_trap("error: its reason is not a String");
}

/* A trap is the program's own failure: `error`, an Int overflow, a division
 * by zero (docs/2026-10-15-HARDENING-DIRECTION.md, 1).  On an actor other
 * than 0 it is that actor's failure, not the machine's: the reason is logged
 * and kept on the actor, the actor dies and its watchers hear "dead actor:
 * <reason>" (receiveFromRes, std/actor's askSure), and everything else keeps
 * running.  A LOADED PROCESS on the shared plane fails through the plane's
 * fail-stop (the launcher reports the root; QOS tools/error-process-check.sh).
 * Actor 0 is the program: a trap there panics as before, and a machine
 * invariant (fpr_cpanic) always does.  Builtin images have no actor plane. */
void fpr_trap_n(const char *m, uw n) {
#ifndef FPR_BUILTIN
  if (!fpr_plane_actors && fpr_actor_is_program()) fpr_cpanic_n(m, n); /* the whole text, however long */
  char why[FPR_WHY_BYTES + 80];
  uw k = n < sizeof why - 1 ? n : sizeof why - 1;
  for (uw i = 0; i < k; i++) why[i] = m[i];
  why[k] = 0;
  fpr_actor_fail(why);
#else
  fpr_cpanic_n(m, n);
#endif
}
void fpr_trap(const char *m) {
  uw n = 0;
  while (m[n]) n++;
  fpr_trap_n(m, n);
}

volatile uint32_t fpr_shutdown; /* hart loops park when set */

void fpr_exit(V result) {
  extern void fpr_render_to_uart(V v); /* below */
  __atomic_store_n(&fpr_shutdown, 1, __ATOMIC_RELEASE);
#if defined(FPR_POSIX) && !defined(FPR_QOSAPP)
  /* the Base profile (machine/posix): an ordinary process.  Nothing is
   * echoed; main's Int result is the exit status (0..255), any other
   * result exits 0.  Sys.exit is the early way out. */
  hal_poweroff(ISINT(result) ? (int)(UNTAG(result) & 255) : 0);
#else
  praw("\n[fpr] main => ");
  fpr_render_to_uart(result);
  praw("\n");
  hal_poweroff(0); /* QEMU: clean exit 0; real HW: no-op, park below */
#endif
  for (;;) FPR_PARK();
}

/* ---- generic apply --------------------------------------------------- */
/* A function value is a PAP: code addr + arity + args collected so far.
 * Saturation calls through an arity-dispatched cast; otherwise we copy
 * the PAP with one more arg (PAPs are immutable -- statics get shared). */
typedef V (*F1)(V);
typedef V (*F2)(V, V);
typedef V (*F3)(V, V, V);
typedef V (*F4)(V, V, V, V);
typedef V (*F5)(V, V, V, V, V);
typedef V (*F6)(V, V, V, V, V, V);
typedef V (*F7)(V, V, V, V, V, V, V);
typedef V (*F8)(V, V, V, V, V, V, V, V);

static V callf(uw fn, uw ar, V *a) {
  switch (ar) {
    case 1: return ((F1)fn)(a[0]);
    case 2: return ((F2)fn)(a[0], a[1]);
    case 3: return ((F3)fn)(a[0], a[1], a[2]);
    case 4: return ((F4)fn)(a[0], a[1], a[2], a[3]);
    case 5: return ((F5)fn)(a[0], a[1], a[2], a[3], a[4]);
    case 6: return ((F6)fn)(a[0], a[1], a[2], a[3], a[4], a[5]);
#if defined(FPR_POSIX) && defined(__x86_64__)
    /* x64 lowering convention: args 7/8 travel in TLS cells, not SysV
     * stack slots -- that keeps generated tail calls to arity-7/8
     * functions plain jmps (TCO intact).  This C boundary fills the
     * cells and calls through the 6-register cast; the lowered callee
     * reads the cells in its prologue (see compiler/X64.hs). */
    case 7: {
#ifndef FPR_QOSAPP
      extern FPR_TLS uw fpr_x64_a6;
#endif
      fpr_x64_a6 = (uw)a[6];
      return ((F6)fn)(a[0], a[1], a[2], a[3], a[4], a[5]);
    }
    case 8: {
#ifndef FPR_QOSAPP
      extern FPR_TLS uw fpr_x64_a6, fpr_x64_a7;
#endif
      fpr_x64_a6 = (uw)a[6];
      fpr_x64_a7 = (uw)a[7];
      return ((F6)fn)(a[0], a[1], a[2], a[3], a[4], a[5]);
    }
#else
    case 7: return ((F7)fn)(a[0], a[1], a[2], a[3], a[4], a[5], a[6]);
    case 8: return ((F8)fn)(a[0], a[1], a[2], a[3], a[4], a[5], a[6], a[7]);
#endif
  }
  /* WIDE ARITY (9..8+FPR_ARGSPILL): args 8+ travel in the caller's
   * hart argspill cells -- the same convention generated call sites
   * use, so a lowered wide callee reads them in its prologue exactly
   * as if a generated caller had stored them.  Safe here for the same
   * reason it is safe there: nothing between these stores and the
   * call is a safepoint, and the callee copies the cells into its
   * frame before its fuel check. */
  if (ar > 8 && ar <= 8 + FPR_ARGSPILL) {
    fpr_hart_t *h = fpr_hart();
    for (uw i = 8; i < ar; i++) h->argspill[i - 8] = (sw)a[i];
#if defined(FPR_POSIX) && defined(__x86_64__)
#ifndef FPR_QOSAPP
    extern FPR_TLS uw fpr_x64_a6, fpr_x64_a7;
#endif
    fpr_x64_a6 = (uw)a[6];
    fpr_x64_a7 = (uw)a[7];
    return ((F6)fn)(a[0], a[1], a[2], a[3], a[4], a[5]);
#else
    return ((F8)fn)(a[0], a[1], a[2], a[3], a[4], a[5], a[6], a[7]);
#endif
  }
  fpr_cpanic("apply: arity > 64 (8 registers + FPR_ARGSPILL)");
}

V fpr_apply(V f, V a) {
  if (ISINT(f)) fpr_trap("apply: applied an integer");
  if (!ISPTR(f)) fpr_trap("apply: not a function value");
  pap_t *p = (pap_t *)f;
  if (p->tid != T_PAP) fpr_trap("apply: not a function value");
  uw n = p->nargs;
  if (n + 1 == p->arity) {
    V args[8 + FPR_ARGSPILL];
    for (uw i = 0; i < n; i++) args[i] = p->args[i];
    args[n] = a;
    return callf(p->fn, p->arity, args);
  }
  pap_t *q = (pap_t *)fpr_alloc(sizeof(pap_t) + p->arity * sizeof(V));
  q->tid = T_PAP;
  q->var = 0;
  q->fn = p->fn;
  q->arity = p->arity;
  q->nargs = n + 1;
  for (uw i = 0; i < n; i++) q->args[i] = p->args[i];
  q->args[n] = a;
  return (V)q;
}

/* ---- sortListWith: List.sortWith's engine (std/list.fpr) ---------------
 * A STABLE merge sort over an array of the list's elements, then one fresh
 * list.  std/list's Ordering-returning comparator is called through its
 * closure, once per comparison, exactly as the FP-RISC merge sort did; only
 * the merging and the cells move to C.  Stable: the right run's element
 * goes first only when strictly Less, so equal elements keep their input
 * order.
 *   comparisons  <= n * ceil(log2 n)   (one fewer per merge; a merge whose
 *                                      runs are already in order costs one)
 *   cells        n fresh cons cells (16 + 8 bytes each), the input's Nil reused
 *   scratch      3n words of raw pool memory (elements, permutation, merge
 *                buffer), freed before returning
 * The comparator answers std/order's Ordering (Less | Equal | Greater): a
 * nullary constructor, a static whose `var` is its index, 0 for Less.  An
 * immediate (tagged) answer is refused rather than guessed at. */
static int apply_builds(V f);
V fpr_apply2(V f, V a, V b) {
  if (!ISINT(f) && TID(f) == T_PAP) {
    pap_t *p = (pap_t *)f;
    if (p->nargs == 0 && p->arity == 2) return ((F2)p->fn)(a, b);
    if (p->nargs == 1 && p->arity == 3) return ((F3)p->fn)(p->args[0], a, b);
    if (p->nargs == 2 && p->arity == 4) return ((F4)p->fn)(p->args[0], p->args[1], a, b);
    if (p->nargs + 2 == p->arity) {
      V args[8 + FPR_ARGSPILL];
      for (uw i = 0; i < p->nargs; i++) args[i] = p->args[i];
      args[p->nargs] = a;
      args[p->nargs + 1] = b;
      return callf(p->fn, p->arity, args);
    }
  }
  int built = apply_builds(f);
  V pf = fpr_apply(f, a);
  V r = fpr_apply(pf, b);
  if (built) fpr_free(pf);
  return r;
}
/* f a where f takes more than one more argument: the partial application
 * fpr_apply builds is churn the caller frees after its last use; any other
 * result (f's own answer) may be held elsewhere and is never freed here */
static int apply_builds(V f) {
  return !ISINT(f) && TID(f) == T_PAP && ((pap_t *)f)->nargs + 1 < ((pap_t *)f)->arity;
}
/* three arguments at once (MapLin.fold): no partial applications built */
V fpr_apply3(V f, V a, V b, V c) {
  if (!ISINT(f) && TID(f) == T_PAP) {
    pap_t *p = (pap_t *)f;
    if (p->nargs + 3 == p->arity) {
      V args[8 + FPR_ARGSPILL];
      for (uw i = 0; i < p->nargs; i++) args[i] = p->args[i];
      args[p->nargs] = a; args[p->nargs + 1] = b; args[p->nargs + 2] = c;
      return callf(p->fn, p->arity, args);
    }
  }
  int built = apply_builds(f);
  V p1 = fpr_apply(f, a);
  V r = fpr_apply2(p1, b, c);
  if (built) fpr_free(p1);
  return r;
}
static inline V apply2(V f, V a, V b) { return fpr_apply2(f, a, b); }
/* A comparator called n log n times is resolved ONCE: when it is a function
 * value that takes exactly two more arguments and holds at most two, its
 * code pointer and captured arguments are kept and every comparison is a
 * direct call (std/map's `_linByKey cmp` holds one).  Anything else goes
 * through fpr_apply2 each time.  The callee's entry tick charges its fuel
 * either way, exactly as callf's call does. */
typedef struct { V f; uw fn, held; V c0, c1; } call2_t;
static inline void call2_init(call2_t *c, V f) {
  c->f = f; c->fn = 0; c->held = 3; c->c0 = c->c1 = 0;
  if (ISINT(f) || TID(f) != T_PAP) return;
  pap_t *p = (pap_t *)f;
  if (p->nargs + 2 != p->arity || p->nargs > 2) return;
  c->fn = p->fn; c->held = p->nargs;
  if (p->nargs > 0) c->c0 = p->args[0];
  if (p->nargs > 1) c->c1 = p->args[1];
}
/* `held` is a constant at every call (the merges below are instantiated per
 * case), so the switch folds away and each comparison is one direct call */
static inline __attribute__((always_inline)) V call2k(const call2_t *c, uw held, V a, V b) {
  switch (held) {
  case 0: return ((F2)c->fn)(a, b);
  case 1: return ((F3)c->fn)(c->c0, a, b);
  case 2: return ((F4)c->fn)(c->c0, c->c1, a, b);
  default: return fpr_apply2(c->f, a, b);
  }
}
/* cmp b a answers Less: b goes first.  The argument order is the FP-RISC
 * merge's (`cmp y x`, y from the right run): the comparator sees its
 * arguments in the same roles.  For a comparator that is a total preorder
 * the result is exactly the old merge's; one that is not may see fewer
 * questions (the in-order shortcut) and so may order differently. */
static inline __attribute__((always_inline)) int sort_lt(const call2_t *cmp, uw held, V b, V a) {
  V r = call2k(cmp, held, b, a);
  if (ISINT(r)) fpr_trap("sortWith: the comparator did not answer an Ordering");
  return ((hdr_t *)r)->var == 0;
}
/* how many elements ahead of each run's cursor the merge prefetches */
#ifndef SORT_AHEAD
#define SORT_AHEAD 24 /* records, 1M three-key sort on an M4: none 0.206 s, 6 0.195, 12 0.187, 24 0.183, 48 0.185 */
#endif
/* merge runs src[lo..mid) and src[mid..hi) of indices into keys, to dst */
static inline __attribute__((always_inline)) void sort_merge_k(const call2_t *cmp0, uw held, const V *keys, const uw *src, uw *dst, uw lo, uw mid, uw hi) {
  const call2_t c = *cmp0, *cmp = &c; /* a local copy: its fields stay in registers across the calls */
  uw i = lo, j = mid, k = lo;
  if (mid > lo && mid < hi && !sort_lt(cmp, held, keys[src[mid]], keys[src[mid - 1]])) {
    for (; k < hi; k++) dst[k] = src[k]; /* already in order: one comparison */
    return;
  }
  while (i < mid && j < hi) {
    if (i + SORT_AHEAD < mid) __builtin_prefetch((const void *)keys[src[i + SORT_AHEAD]]);
    if (j + SORT_AHEAD < hi) __builtin_prefetch((const void *)keys[src[j + SORT_AHEAD]]);
    dst[k++] = sort_lt(cmp, held, keys[src[j]], keys[src[i]]) ? src[j++] : src[i++];
  }
  while (i < mid) dst[k++] = src[i++];
  while (j < hi) dst[k++] = src[j++];
}
static void sort_merge(const call2_t *cmp, const V *keys, const uw *src, uw *dst, uw lo, uw mid, uw hi) {
  switch (cmp->held) {
  case 0: sort_merge_k(cmp, 0, keys, src, dst, lo, mid, hi); break;
  case 1: sort_merge_k(cmp, 1, keys, src, dst, lo, mid, hi); break;
  case 2: sort_merge_k(cmp, 2, keys, src, dst, lo, mid, hi); break;
  default: sort_merge_k(cmp, 3, keys, src, dst, lo, mid, hi); break;
  }
}
/* merge runs src[lo..mid) and src[mid..hi) of element values directly, to dst */
static inline __attribute__((always_inline)) void sort_merge_vals_k(const call2_t *cmp0, uw held, const V *src, V *dst, uw lo, uw mid, uw hi) {
  const call2_t c = *cmp0, *cmp = &c; /* a local copy: its fields stay in registers across the calls */
  uw i = lo, j = mid, k = lo;
  if (mid > lo && mid < hi && !sort_lt(cmp, held, src[mid], src[mid - 1])) {
    for (; k < hi; k++) dst[k] = src[k]; /* already in order: one comparison */
    return;
  }
  while (i < mid && j < hi) {
    /* the next elements of both runs are known: fetch their cells ahead
     * (once the runs are sorted, consecutive elements lie anywhere in
     * memory, and every comparison would wait on two cache misses) */
    if (i + SORT_AHEAD < mid) __builtin_prefetch((const void *)src[i + SORT_AHEAD]);
    if (j + SORT_AHEAD < hi) __builtin_prefetch((const void *)src[j + SORT_AHEAD]);
    dst[k++] = sort_lt(cmp, held, src[j], src[i]) ? src[j++] : src[i++];
  }
  while (i < mid) dst[k++] = src[i++];
  while (j < hi) dst[k++] = src[j++];
}
static void sort_merge_vals(const call2_t *cmp, const V *src, V *dst, uw lo, uw mid, uw hi) {
  switch (cmp->held) {
  case 0: sort_merge_vals_k(cmp, 0, src, dst, lo, mid, hi); break;
  case 1: sort_merge_vals_k(cmp, 1, src, dst, lo, mid, hi); break;
  case 2: sort_merge_vals_k(cmp, 2, src, dst, lo, mid, hi); break;
  default: sort_merge_vals_k(cmp, 3, src, dst, lo, mid, hi); break;
  }
}
/* The stable order of keys[0..n) under cmp, as a permutation: answers the
 * buffer (idx or tmp, both n words) holding perm, keys[perm[0]] first.
 * Bottom-up: runs of width w merged into runs of 2w, ceil(log2 n) passes.
 * Shared by Vector.sortWith (vec.c), which moves every column by the same
 * permutation. */
uw *fpr_sort_perm(V cmpv, const V *keys, uw *idx, uw *tmp, uw n) {
  call2_t cmp0, *cmp = &cmp0;
  call2_init(cmp, cmpv);
  for (uw i = 0; i < n; i++) idx[i] = i;
  uw *src = idx, *dst = tmp;
  for (uw w = 1; w < n; w *= 2) {
    for (uw lo = 0; lo < n; lo += 2 * w) {
      uw mid = lo + w < n ? lo + w : n;
      uw hi = lo + 2 * w < n ? lo + 2 * w : n;
      sort_merge(cmp, keys, src, dst, lo, mid, hi);
    }
    uw *t = src; src = dst; dst = t;
  }
  return src;
}
static V g_sortListWith(V cmp, V list) {
  uw n = 0;
  V c = list;
  for (; is_cons(c); c = ((V *)((char *)c + 8))[1]) n++;
  V nil = c; /* the input's own Nil: shared, it carries nothing */
  if (n < 2) return list; /* a list of 0 or 1 is its own sort (persistent: shared) */
  V *buf = (V *)fpr_alloc_raw((V)(2 * n * sizeof(V)));
  V *src = buf, *dst = buf + n;
  uw i = 0;
  for (c = list; is_cons(c); c = ((V *)((char *)c + 8))[1]) src[i++] = ((V *)((char *)c + 8))[0];
  call2_t c2;
  call2_init(&c2, cmp);
  for (uw w = 1; w < n; w *= 2) {
    for (uw lo = 0; lo < n; lo += 2 * w) {
      uw mid = lo + w < n ? lo + w : n;
      uw hi = lo + 2 * w < n ? lo + 2 * w : n;
      sort_merge_vals(&c2, src, dst, lo, mid, hi);
    }
    V *t = src; src = dst; dst = t;
  }
  V acc = nil;
  for (uw k = n; k > 0; k--) {
    hdr_t *cell = (hdr_t *)fpr_alloc(8 + 2 * sizeof(uw));
    cell->tid = T_LIST;
    cell->var = 1;
    *(V *)((char *)cell + 8) = src[k - 1];
    *(V *)((char *)cell + 8 + sizeof(uw)) = acc;
    acc = (V)cell;
  }
  fpr_free_raw((V)buf);
  return acc;
}

/* whole-spine application: rargs points at the LAST argument, with each
 * argument 16 bytes apart going UP (the codegen push discipline).
 * Saturating allocates nothing; under-saturation builds exactly ONE
 * pap; over-saturation loops.  This is why a tight FPRISC loop over
 * 2-ary HAL prims (charAt in strEq in hasCap in svcPollKey) allocates
 * zero bytes instead of a 48-byte PAP per argument. */
V fpr_applyN(V f, uw n, V *rargs) {
#define RARG(i) (rargs[(16 / sizeof(uw)) * (n - 1 - (i))]) /* 16-byte push stride */
  for (;;) {
    if (ISINT(f)) fpr_trap("apply: applied an integer");
    if (!ISPTR(f)) fpr_trap("apply: not a function value");
    pap_t *p = (pap_t *)f;
    if (p->tid != T_PAP) fpr_trap("apply: not a function value");
    uw have = p->nargs, need = p->arity - have;
    if (n < need) { /* still partial: ONE pap with everything so far */
      pap_t *q = (pap_t *)fpr_alloc(sizeof(pap_t) + p->arity * sizeof(V));
      q->tid = T_PAP;
      q->var = 0;
      q->fn = p->fn;
      q->arity = p->arity;
      q->nargs = have + n;
      for (uw i = 0; i < have; i++) q->args[i] = p->args[i];
      for (uw i = 0; i < n; i++) q->args[have + i] = RARG(i);
      return (V)q;
    }
    V args[8 + FPR_ARGSPILL];
    for (uw i = 0; i < have; i++) args[i] = p->args[i];
    for (uw i = 0; i < need; i++) args[have + i] = RARG(i);
    V r = callf(p->fn, p->arity, args);
    if (n == need) return r;
    /* over-saturated: the result must itself be applicable */
    n -= need;
    // could (void) to silence
    rargs = rargs; /* remaining logical args are 0..n-1: same base */
    f = r;
  }
#undef RARG
}

static V g_sys_harts(V d) { (void)d; return TAG((sw)fpr_live_harts); }
FPR_FN(fpr_g_Sys_x2eharts, g_sys_harts, 1);

int fpr_list_ints(V list, uw *out, uw n) {
  for (uw i = 0; i < n; i++) {
    if (!ISPTR(list)) return 0;
    hdr_t *c = (hdr_t *)list;
    if (c->tid != T_LIST || c->var != 1) return 0; /* Nil before n, or not a list */
    V *f = (V *)((char *)c + 8);
    if (!ISINT(f[0])) return 0;
    out[i] = (uw)UNTAG(f[0]);
    list = f[1];
  }
  return 1;
}

/* builtin Result constructors for C-side service code */
V fpr_mkresultn(uw variant, const char *s, uw n) {
  hdr_t *h = (hdr_t *)fpr_alloc(8 + sizeof(uw));
  h->tid = T_RESULT;
  h->var = (uint32_t)variant;
  *(V *)((char *)h + 8) = (V)fpr_mkstr((const uint8_t *)s, n);
  return (V)h;
}
V fpr_mkresult(uw variant, const char *s) {
  uw n = 0;
  while (s[n]) n++;
  return fpr_mkresultn(variant, s, n);
}

/* ---- strings --------------------------------------------------------- */
str_t *fpr_mkstr(const uint8_t *src, uw n) {
  str_t *s = (str_t *)fpr_alloc(sizeof(str_t) + n);
  s->tid = T_STR;
  s->var = 0;
  s->len = n;
  str_copy(s->bytes, src, n);
  return s;
}

/* ---- core prims ------------------------------------------------------ */
/* Int arithmetic TRAPS on overflow (docs/2026-10-12-INT-OVERFLOW.md): the
 * mathematical result must fit the tagged Int, -2^(W-2) .. 2^(W-2)-1 for
 * a W-bit word.  Nothing wraps silently; I64 is the type that wraps, by
 * contract.  The inline fast paths (Codegen inlineTable, genU) check the
 * same condition and come HERE for the panic, which names the operands. */
static char *put_dec(char *p, sw n) {
  uw m = n < 0 ? (uw)0 - (uw)n : (uw)n;
  char d[24]; int k = 0;
  do { d[k++] = (char)('0' + m % 10); m /= 10; } while (m);
  if (n < 0) *p++ = '-';
  while (k) *p++ = d[--k];
  return p;
}
static char *put_str(char *p, const char *s) { while (*s) *p++ = *s++; return p; }
void fpr_cpanic_num(const char *pre, sw n, const char *post) {
  static char buf[192]; char *p = buf;
  p = put_str(p, pre); p = put_dec(p, n); p = put_str(p, post);
  fpr_cpanic_n(buf, (uw)(p - buf));
}
/* A refusal of a VALUE -- an index past the end, a code that is not a byte, a
 * divisor of zero, a full buffer -- is the program's own failure, so it is a
 * trap: it ends the actor that asked, with the reason, and not the machine
 * (fpr_trap_n; on actor 0 it is the panic it always was).  A value of the
 * wrong TYPE cannot reach a primitive from a typed program: that stays a
 * machine invariant (fpr_cpanic). */
void fpr_trap_num(const char *pre, sw n, const char *post) {
  char buf[192]; char *p = buf;
  p = put_str(p, pre); p = put_dec(p, n); p = put_str(p, post);
  fpr_trap_n(buf, (uw)(p - buf));
}
/* "<what> (<index>, length <len>)": which index, against what */
void fpr_trap_range(const char *what, sw k, uw len) {
  char buf[192]; char *p = buf;
  p = put_str(p, what); p = put_str(p, " ("); p = put_dec(p, k);
  p = put_str(p, ", length "); p = put_dec(p, (sw)len); p = put_str(p, ")");
  fpr_trap_n(buf, (uw)(p - buf));
}
/* An index is an Int, and an Int has no largest value: one past the small range
 * is past every end.  It is the same refusal, with the same words, and never the
 * address of its cell; only the end of a very long number is left out. */
static str_t *bi_to_str(const bigint_t *b);
static char *put_int(char *p, V k) {
  if (ISINT(k)) return put_dec(p, UNTAG(k));
  const str_t *s = bi_to_str((const bigint_t *)k);
  uw n = s->len <= 48 ? s->len : 45;
  for (uw i = 0; i < n; i++) *p++ = (char)s->bytes[i];
  return n == s->len ? p : put_str(p, "...");
}
static void trap_int(const char *before, V k, const char *after) __attribute__((noreturn));
static void trap_int(const char *before, V k, const char *after) {
  char buf[256]; char *p = buf;
  p = put_str(p, before); p = put_int(p, k); p = put_str(p, after);
  fpr_trap_n(buf, (uw)(p - buf));
}
void fpr_trap_index(const char *what, V k, uw len) {
  char buf[192]; char *p = buf;
  p = put_str(p, what); p = put_str(p, " ("); p = put_int(p, k);
  p = put_str(p, ", length "); p = put_dec(p, (sw)len); p = put_str(p, ")");
  fpr_trap_n(buf, (uw)(p - buf));
}
/* An index outside what it reads is a failed precondition, in the words of
 * every other one (v1.0 semantics §7, decided 2026-12-25). Compiled code tests
 * an open index itself and names the function that asked; these are for the
 * reads it cannot test there: a linear vector, an operation passed as a value. */
static void trap_at(const char *op, V k, int small, sw kn, uw len) __attribute__((noreturn));
static void trap_at(const char *op, V k, int small, sw kn, uw len) {
  char buf[256]; char *p = buf;
  p = put_str(p, "precondition violated: "); p = put_str(p, op);
  p = put_str(p, " requires (i >= 0 and i < "); p = put_dec(p, (sw)len);
  p = put_str(p, "), got i="); p = small ? put_dec(p, kn) : put_int(p, k);
  fpr_trap_n(buf, (uw)(p - buf));
}
void fpr_trap_at(const char *op, V k, uw len) { trap_at(op, k, 0, 0, len); }
void fpr_trap_at_n(const char *op, sw k, uw len) { trap_at(op, 0, 1, k, len); }
static int fits_int(sw n) { return ((sw)((uw)n << 1) >> 1) == n; }
static void int_overflow(const char *op, sw a, sw b) __attribute__((noreturn));
static void int_overflow(const char *op, sw a, sw b) {
  static char buf[192]; char *p = buf;
  p = put_str(p, "Int overflow: "); p = put_dec(p, a); p = put_str(p, " "); p = put_str(p, op);
  p = put_str(p, " "); p = put_dec(p, b); p = put_str(p, " does not fit an Int (");
  p = put_dec(p, INT_MIN_TAGGED); p = put_str(p, ".."); p = put_dec(p, INT_MAX_TAGGED);
  p = put_str(p, "); I64 is the type that wraps");
  fpr_trap_n(buf, (uw)(p - buf));
}
/* the traps of the unboxed vector kernels (Codegen genU, the NEON lanes):
 * entries, not strings, so a kernel links alone against a probe */
void fpr_int_overflow_kernel(void) {
  static char buf[160]; char *p = buf;
  p = put_str(p, "Int overflow in a vector kernel: the result does not fit an Int (");
  p = put_dec(p, INT_MIN_TAGGED); p = put_str(p, ".."); p = put_dec(p, INT_MAX_TAGGED);
  p = put_str(p, "); I64 is the type that wraps");
  fpr_trap_n(buf, (uw)(p - buf));
}
void fpr_div_zero_kernel(void) { fpr_trap("division by zero"); }
#include "bigint.inc"

V fpr_prim_fn__x2b(V a, V b) {
  if (ISINT(a) && ISINT(b)) {
    sw x = UNTAG(a), y = UNTAG(b), r;
    if (!__builtin_add_overflow(x, y, &r) && fits_int(r)) return TAG(r);
  }
  return bi_add(a, b);
}
V fpr_prim_fn__x2d(V a, V b) {
  if (ISINT(a) && ISINT(b)) {
    sw x = UNTAG(a), y = UNTAG(b), r;
    if (!__builtin_sub_overflow(x, y, &r) && fits_int(r)) return TAG(r);
  }
  return bi_sub(a, b);
}
V fpr_prim_fn__x2a(V a, V b) {
  if (ISINT(a) && ISINT(b)) {
    sw x = UNTAG(a), y = UNTAG(b), r;
    if (!__builtin_mul_overflow(x, y, &r) && fits_int(r)) return TAG(r);
  }
  return bi_mul(a, b);
}
V fpr_prim_fn__x2f(V a, V b) {
  if (ISINT(a) && ISINT(b)) {
    sw x = UNTAG(a), y = UNTAG(b);
    if (y == 0) fpr_trap("division by zero");
    if (!(x == INT_MIN_TAGGED && y == -1)) {
      sw q = x / y;
      sw rem = x % y;
      if (rem != 0 && ((rem < 0) != (y < 0))) q -= 1;
      if (fits_int(q)) return TAG(q);
    }
  }
  return bi_div_floor(a, b);
}
V fpr_prim_fn__x3c(V a, V b) { return BOOL(bi_cmp(a, b) < 0); }
V fpr_prim_fn__x3e(V a, V b) { return BOOL(bi_cmp(a, b) > 0); }
V fpr_prim_fn__x3c_x3d(V a, V b) { return BOOL(bi_cmp(a, b) <= 0); }
V fpr_prim_fn__x3e_x3d(V a, V b) { return BOOL(bi_cmp(a, b) >= 0); }

/* == : ints by value, strings by content, and DEEP over the fields of
 * lists, tuples, constructors and records.
 *
 * This used to stop at the header ("enough for bools/units/nullary
 * tags"), on the stated grounds that deep equality needs per-type field
 * counts.  It does -- and the allocation header has carried them all
 * along: the deep copier derives a cell's field count from its total
 * size (dc_size's default arm), so equality derives it the same way.
 * The old behaviour was not a missing feature but a WRONG ANSWER:
 * `(1, 2) == (3, 4)` and `[1, 2] == [3, 4]` were both True, because two
 * tuples share a tid and a var, and nothing else was read.  Every
 * program comparing structured values was silently wrong.
 *
 * The rules, in order:
 *   ints            by value
 *   same pointer    equal (and the cheap exit for shared structure)
 *   tid/var differ  not equal
 *   String          by content
 *   opaque/bulk     by IDENTITY -- a Vector is linear and an actor
 *                   handle, PAP, device or register is a thing, not a
 *                   value; walking their innards is meaningless
 *   anything else   field by field, when BOTH sides carry an allocation
 *                   preheader.  A static literal has no preheader (its
 *                   size is not recorded), so two statics keep the old
 *                   header-only answer rather than a wild read.
 * There is NO depth cap.  The first deep `==` recursed per field and
 * answered "equal" at depth 64 as a cycle guard -- so two lists that
 * differed only past their 64th element compared True, with no error
 * anywhere.  The walk is a worklist now: fields are pushed last-first so
 * they pop in order, which keeps a list of ANY length at two pending
 * pairs, and a structure nested deeply through a non-final field moves
 * the worklist from the C stack to a heap block that doubles.  The bound
 * is memory, and running out of it is the allocator's named panic, never
 * a wrong answer.  (Nothing in the language builds a cyclic value; if
 * that changes, the guard belongs here as a panic, not as a `True`.) */
#define VEQ_INLINE 32 /* pending pairs on the C stack before the heap block */
typedef struct { V a, b; } veq_pair_t;
static uint64_t u64(V);
/* Uniform boundaries use boxed float leaves on either word size. Ordinary
 * RV64 float primitives still use raw bits, so their dbits/fbits helpers must
 * not be used to interpret one of these managed objects. */
static double boxed_dbits(V v) {
  union { uint64_t u; double d; } c = {((fpr_num64_t *)v)->val};
  return c.d;
}
static float boxed_fbits(V v) {
  union { uint32_t u; float f; } c = {(uint32_t)((bits_t *)v)->val};
  return c.f;
}
#ifdef FPR_BUILTIN_RAW
extern uw fpr_builtin_field_count(V);
extern char fpr_builtin_field_kind(V,uw);
#endif
/* one pair, without descending: 0 differ, 1 equal, 2 compare the fields */
/* Arity of a product from its typetag, or 0 if this is not a tuple.
 * T_TUP2..T_TUP8 and T_TUPN+n are fixed shapes: == does not need the
 * constructor layout table (PREHEADER / layout_total / fpr_layout_fields)
 * to know how many fields to walk. The fields visited, and the IEEE /
 * tagged-Int rules applied to them, are unchanged. */
static inline uw tuple_arity(uw tid) {
  if (tid == T_TUP2) return 2;
  if (tid == T_TUP3) return 3;
  if (tid >= T_TUP4 && tid <= T_TUP8) return (tid - T_TUP4) + 4;
  if (tid >= T_TUPN && tid < T_TUPN_END) return tid - T_TUPN;
  return 0;
}

static int veq_shallow(V a, V b) {
  if (ISINT(a) || ISINT(b) || ISIMM(a) || ISIMM(b)) return a == b;
  /* IEEE equality also applies when both references name the same NaN. */
  if (a && b && TID(a) == T_BITS && TID(b) == T_BITS &&
      ((hdr_t *)a)->var == ((hdr_t *)b)->var) {
    if (((hdr_t *)a)->var == 5) return boxed_dbits(a) == boxed_dbits(b);
    if (((hdr_t *)a)->var == 6) return boxed_fbits(a) == boxed_fbits(b);
  }
  if (a == b) {
#ifdef FPR_BUILTIN_RAW
    /* A shared ADT may contain NaN, so identity cannot skip numeric equality. */
    if (!fpr_in_heap(a) || !fpr_builtin_field_count(a)) return 1;
#elif UINTPTR_MAX <= 0xFFFFFFFFu
    /* RV32 aggregates contain boxed numeric leaves. Even a value compared
     * with itself must visit those leaves: NaN remains unequal to itself.
     * Opaque handles, vectors and scalar leaves keep identity equality. */
    if (!fpr_in_heap(a)) return 1;
    switch (TID(a)) {
      case T_STR: case T_BIGINT: case T_BITS: case T_VEC: case T_ACTOR: case T_PAP:
      case T_DEVICE: case T_REGISTER: return 1;
      default: break;
    }
#else
    return 1;
#endif
  }
  if (!a || !b) return 0;
  hdr_t *x = (hdr_t *)a, *y = (hdr_t *)b;
  if (x->tid != y->tid || x->var != y->var) return 0;
  if (x->tid == T_STR) {
    str_t *s = (str_t *)a, *t = (str_t *)b;
    if (s->len != t->len) return 0;
    for (uw i = 0; i < s->len; i++)
      if (s->bytes[i] != t->bytes[i]) return 0;
    return 1;
  }
  if (x->tid == T_BIGINT) {
    const bigint_t *s = (const bigint_t *)a, *t = (const bigint_t *)b;
    if (s->len != t->len) return 0;
    for (uw i = 0; i < s->len; i++)
      if (s->limbs[i] != t->limbs[i]) return 0;
    return 1;
  }
  if (x->tid == T_BITS && x->var == 4) return u64(a) == u64(b);
  if (x->tid == T_BITS && x->var == 7)
    return (uint32_t)((bits_t *)a)->val == (uint32_t)((bits_t *)b)->val;
  if (x->tid == T_BITS && (x->var == 2 || x->var == 3)) /* Word, Addr */
    return ((bits_t *)a)->val == ((bits_t *)b)->val;
  switch (x->tid) {
    case T_VEC: case T_ACTOR: case T_PAP:
    case T_DEVICE: case T_REGISTER: case T_BITS:
      return 0; /* identity only, and a == b was already taken above */
    default: break;
  }
  if (!fpr_in_heap(a) || !fpr_in_heap(b)) return 1; /* statics: no counts */
  return 2;
}
static int veq(V a0, V b0) {
  veq_pair_t inl[VEQ_INLINE], *st = inl;
  uw n = 0, cap = VEQ_INLINE;
  V spill = 0; /* the worklist once it outgrows inl: an fpr_alloc block */
  int eq = 1;
  st[n++] = (veq_pair_t){a0, b0};
  while (n) {
    V a = st[n - 1].a, b = st[n - 1].b;
    n--;
    int r = veq_shallow(a, b);
    if (r == 0) { eq = 0; break; }
    if (r == 1) continue;
#ifdef FPR_BUILTIN_RAW
    uw nf = fpr_builtin_field_count(a);
    if (nf != fpr_builtin_field_count(b)) { eq = 0; break; }
#else
    uw nf;
    if (TID(a) == T_STORED_LIST) {
      nf = spine_payloads(a) + 1;
    } else if (TID(a) == T_LIST) {
      /* Cons has exactly two fields. A coalescing allocator can give equal
       * lists different capacities when a free block is too small to split;
       * capacity and zero padding are not part of a list's value. */
      nf = ((hdr_t *)a)->var == 1 ? 2 : 0;
    } else if (TID(a) == T_PVEC) {
      nf = ((hdr_t *)a)->var; /* the length agrees (veq_shallow); padding is not a field */
    } else if ((nf = tuple_arity(TID(a))) != 0) {
      /* typetag already agrees (veq_shallow); skip the layout table. */
    } else {
      uw ta = PREHEADER(a), tb = PREHEADER(b);
      if (ta != tb) { eq = 0; break; }
      if (ta < 24) continue;
      nf = (ta - FPR_MANAGED_PREFIX - 8) / sizeof(uw);
    }
#endif
    if (n + nf > cap) {
      uw ncap = cap;
      while (n + nf > ncap) ncap *= 2;
      if (spill) spill = fpr_realloc_raw(spill, (V)(ncap * sizeof(veq_pair_t)));
      else {
        spill = fpr_alloc_raw((V)(ncap * sizeof(veq_pair_t)));
        for (uw i = 0; i < n; i++) ((veq_pair_t *)spill)[i] = inl[i];
      }
      st = (veq_pair_t *)spill;
      cap = ncap;
    }
    V *fa = (V *)((char *)a + 8), *fb = (V *)((char *)b + 8);
#ifndef FPR_BUILTIN_RAW
    uw f32 = 0, i64m = 0, raw = cell_raw(a) ? fpr_layout_raw_mask(TID(a), ((hdr_t *)a)->var, &f32, &i64m) : 0;
#endif
    for (uw i = nf; i-- > 0;) { /* last first, so field 0 pops first */
#ifndef FPR_BUILTIN_RAW
      if (RAW_FIELD(raw, i)) { /* a float field: IEEE equality, as the builtin profile's 'd'/'f' kinds */
        int same;
        if (RAW_FIELD(i64m, i)) same = fa[i] == fb[i]; /* an I64 field (C6 stage 3c): its bits */
        else if (RAW_FIELD(f32, i)) { union { uint32_t u; float f; } x = {(uint32_t)fa[i]}, y = {(uint32_t)fb[i]}; same = x.f == y.f; }
        else { union { V u; double d; } x = {fa[i]}, y = {fb[i]}; same = x.d == y.d; }
        if (!same) { eq = 0; goto done; }
        continue;
      }
#endif
#ifdef FPR_BUILTIN_RAW
      char k = fpr_builtin_field_kind(a, i);
      if (k != fpr_builtin_field_kind(b, i)) { eq = 0; goto done; }
      if (k == 'd') { union { V u; double d; } x = {fa[i]}, y = {fb[i]}; if (x.d != y.d) { eq = 0; goto done; } continue; }
      if (k == 'f') { union { uint32_t u; float f; } x = {(uint32_t)fa[i]}, y = {(uint32_t)fb[i]}; if (x.f != y.f) { eq = 0; goto done; } continue; }
      if (k != 't') { if (fa[i] != fb[i]) { eq = 0; goto done; } continue; }
#endif
      if (ISINT(fa[i]) || ISINT(fb[i])) { /* the common leaf: no push */
        if (fa[i] != fb[i]) { eq = 0; goto done; }
        continue;
      }
      st[n++] = (veq_pair_t){fa[i], fb[i]};
    }
  }
done:
  if (spill) fpr_free_raw(spill);
  return eq;
}
V fpr_prim_fn__x3d_x3d(V a, V b) { return BOOL(veq(a, b)); }
V fpr_prim_fn__x21_x3d(V a, V b) { return BOOL(!veq(a, b)); }

/* ---- render: matches the host evaluator's `render` output ----------- */
/* Lists "[1, 2]", atoms ":done", bools, unit "()", tuples via the
 * generic "<t.v fields>" form for known-arity builtins, bare "<t.v>"
 * for user types and record shapes (no field counts in headers yet). */
/* A render can park in bigint conversion. Keep the cursor on the actor's
 * stack. When a value outgrows the short buffer, finish counting and
 * replay into the exact destination, with no retained high-water mark. */
typedef struct { uint8_t *bytes; uw capacity, used; } render_sink;
static void render_bytes(render_sink *dst, const void *src, uw len) {
  if (len > ~(uw)0 - sizeof(str_t) - dst->used) fpr_trap("str/print: size overflow");
  if (dst->used + len <= dst->capacity && len)
    __builtin_memcpy(dst->bytes + dst->used, src, len);
  dst->used += len;
}
static void remit(render_sink *dst, char c) { render_bytes(dst, &c, 1); }
static void remits(render_sink *dst, const char *s) {
  uw len = 0;
  while (s[len]) len++;
  render_bytes(dst, s, len);
}
/* Sizing an integer piece needs only its decimal width. */
static uw decimal_width(sw value) {
  uw magnitude = value < 0 ? (uw)0 - (uw)value : (uw)value;
  uw width = 1 + (value < 0);
  while (magnitude >= 10000) {
    magnitude /= 10000;
    width += 4;
  }
  return width + (magnitude >= 10) + (magnitude >= 100) + (magnitude >= 1000);
}
/* two digits a step from a table (half the divisions of a digit a step);
 * the digits end at dest + width, as decimal_width sized them */
static const char decimal_pairs[200] =
  "00010203040506070809101112131415161718192021222324252627282930313233343536373839"
  "40414243444546474849505152535455565758596061626364656667686970717273747576777879"
  "8081828384858687888990919293949596979899";
static inline __attribute__((always_inline)) void write_decimal(uint8_t *dest, uw width, sw value) {
  uw magnitude = value < 0 ? (uw)0 - (uw)value : (uw)value;
  while (magnitude >= 100) {
    uw pair = magnitude % 100;
    magnitude /= 100;
    width -= 2;
    __builtin_memcpy(dest + width, decimal_pairs + 2 * pair, 2);
  }
  if (magnitude >= 10) __builtin_memcpy(dest + width - 2, decimal_pairs + 2 * magnitude, 2);
  else dest[width - 1] = (uint8_t)('0' + magnitude);
  if (value < 0) dest[0] = '-';
}

static void rdec(render_sink *dst, sw n) {
  uint8_t digits[24];
  uw width = decimal_width(n);
  write_decimal(digits, width, n);
  render_bytes(dst, digits, width);
}
static void rdec64(render_sink *dst, int64_t n) {
  char b[24]; int i = 24;
  uint64_t m = n < 0 ? (uint64_t)0 - (uint64_t)n : (uint64_t)n;
  do { b[--i] = (char)('0' + m % 10u); m /= 10u; } while (m);
  if (n < 0) b[--i] = '-';
  render_bytes(dst, b + i, (uw)(24 - i));
}
static void render(render_sink *dst, V v);
static uw dtoa(char *,double,int);
/* C6 stage 3b: a raw field of a user constructor, by its mask: 'd' (F64),
 * 'f' (F32), 'w' (I64, stage 3c) or 0 (a word to render by its tag) */
static char raw_field_kind(V obj,uw i) {
  if (ISINT(obj) || !cell_raw(obj)) return 0;
  uw f32, i64m, raw = fpr_layout_raw_mask(TID(obj), ((hdr_t *)obj)->var, &f32, &i64m);
  return RAW_FIELD(raw, i) ? (RAW_FIELD(i64m, i) ? 'w' : RAW_FIELD(f32, i) ? 'f' : 'd') : 0;
}
static void renderField(render_sink *dst, V obj,uw i) {
  V v=((V *)(obj+8))[i];
#ifndef FPR_BUILTIN_RAW
  char rk=raw_field_kind(obj,i);
  if(rk=='w') { rdec64(dst, (int64_t)v); return; } /* an I64 field: a signed decimal, as a boxed I64 prints */
  if(rk) {
    union { V u; double d; } d={v}; union { uint32_t u; float f; } f={(uint32_t)v};
    char b[40]; uw n=dtoa(b,rk=='d'?d.d:(double)f.f,rk=='d'?15:7);
    render_bytes(dst, b, n);
    return;
  }
#endif
#ifdef FPR_BUILTIN_RAW
  char k=fpr_in_heap(obj)?fpr_builtin_field_kind(obj,i):'t';
  if(k=='w'||k=='a') { rdec(dst, (sw)v); return; }
  if(k=='d'||k=='f') {
    union { V u; double d; } d={v}; union { uint32_t u; float f; } f={(uint32_t)v};
    char b[40]; uw n=dtoa(b,k=='d'?d.d:(double)f.f,k=='d'?15:7);
    render_bytes(dst, b, n);
    return;
  }
#endif
  render(dst, v);
}
/* ---- constructor names --------------------------------------------------
 * The root unit of a program carries a table of every constructor in the
 * image (Compile.hs conTab): typeid, variant, arity, name.  This weak empty
 * one serves an image without (a library unit, a plugin).  With it a value
 * prints the way it is written: `Some 42`, `Node 1 Leaf Leaf`, `Err bad`. */
typedef struct { uw tid, var, arity; const char *name; } fpr_con_t;
__attribute__((weak)) const fpr_con_t fpr_contab[1] = {{0, 0, 0, 0}};

static const fpr_con_t *con_find(uw tid, uw var) {
  const fpr_con_t *volatile t = fpr_contab; /* (volatile: the weak [1] bound is not the real one) */
  int shape = tid >= 0x10000u && tid < 0x10000000u; /* a record: one row per shape */
  for (const fpr_con_t *c = t; c->name; c++)
    if (c->tid == tid && (shape || c->var == var)) return c;
  return 0;
}
static void render(render_sink *dst, V v);
/* an argument of a constructor: parenthesized when it is itself an application */
static void renderArg(render_sink *dst, V obj, int i) {
  V f = ((V *)((char *)obj + 8))[i];
  int paren = 0;
#ifndef FPR_BUILTIN_RAW
  char rk = raw_field_kind(obj, i);
  if (rk) paren = rk == 'd' || rk == 'w' ? (sw)f < 0 : (int32_t)(uint32_t)f < 0; /* the sign bit: -1.5 as (-1.5), an I64 -3 as (-3) */
  else
#endif
  if (ISINT(f)) paren = UNTAG(f) < 0;
  else if (ISIMM(f)) paren = 0;
  else {
    hdr_t *fh = (hdr_t *)f;
    const fpr_con_t *c = fh->tid >= 0x20000000u ? con_find(fh->tid, fh->var) : 0;
    paren = fh->tid == T_RESULT || (fh->tid == T_OPTION && fh->var == 1) || (c && c->arity > 0) ||
            (fh->tid == T_BIGINT && fh->var != 0) ||
            (fh->tid == T_BITS && fh->var == 4 && (int64_t)u64(f) < 0) ||
            (fh->tid == T_BITS && fh->var == 7 &&
             (int32_t)(uint32_t)((bits_t *)f)->val < 0);
  }
  if (paren) remit(dst, '(');
  renderField(dst, obj, i);
  if (paren) remit(dst, ')');
}
static void rfields(render_sink *dst, V obj, int n) { /* "<t.v f1 f2>" tail */
  for (int i = 0; i < n; i++) { remit(dst, ' '); renderField(dst, obj,i); }
}
static void render(render_sink *dst, V v) {
  if (ISINT(v)) { rdec(dst, UNTAG(v)); return; }
  if (ISIMM(v)) {
    switch (IMM_CODE(v)) {
      case IMM_UNIT: remits(dst, "()"); return;
      case IMM_BOOL: remits(dst, IMM_PAYLOAD(v) ? "True" : "False"); return;
      case IMM_NIL:  remits(dst, "[]"); return;
      case IMM_NONE: remits(dst, "None"); return;
      case IMM_BYTE: rdec(dst, (sw)IMM_PAYLOAD(v)); return;
      default: remits(dst, "<imm>"); return;
    }
  }
  hdr_t *h = (hdr_t *)v;
  switch (h->tid) {
    case T_STR: {
      str_t *s = (str_t *)v;
      render_bytes(dst, s->bytes, s->len);
      break;
    }
    case T_BOOL: remits(dst, h->var ? "True" : "False"); break;
    case T_UNIT: remits(dst, "()"); break;
    case T_ATOM: remit(dst, ':'); renderField(dst, v,0); break;
    case T_LIST:
      if (h->var == 0) { remits(dst, "[]"); break; }
      remit(dst, '[');
      for (V c = v;;) {
        V *cf = (V *)((char *)c + 8);
        renderField(dst, c,0);
        c = cf[1];
        if (!ISPTR(c) || ((hdr_t *)c)->tid != T_LIST || ((hdr_t *)c)->var != 1) break;
        remits(dst, ", ");
      }
      remit(dst, ']');
      break;
    case T_RESULT: remits(dst, h->var ? "Err " : "Ok "); renderArg(dst, v, 0); break;
    case T_OPTION: if (h->var) { remits(dst, "Some "); renderArg(dst, v, 0); } else { remits(dst, "None"); } break;
    case T_TUP2:
      remit(dst, '('); renderField(dst, v,0); remits(dst, ", "); renderField(dst, v,1); remit(dst, ')');
      break;
    case T_TUP3:
      remit(dst, '('); renderField(dst, v,0); remits(dst, ", "); renderField(dst, v,1); remits(dst, ", ");
      renderField(dst, v,2); remit(dst, ')');
      break;
    case T_TUP4: case T_TUP5: case T_TUP6: case T_TUP7: case T_TUP8: {
      uw ta = 4 + (h->tid - T_TUP4);
      remit(dst, '(');
      for (uw i = 0; i < ta; i++) { if (i) remits(dst, ", "); renderField(dst, v,i); }
      remit(dst, ')');
      break;
    }
    case T_BIGINT: {
      str_t *s = bi_to_str((const bigint_t *)v);
      render_bytes(dst, s->bytes, s->len);
      break;
    }
    case T_BITS:
      if (h->var == 4) rdec64(dst, (int64_t)u64(v));
      else if (h->var == 7) rdec64(dst, (int32_t)(uint32_t)((bits_t *)v)->val);
      else if (h->var == 5 || h->var == 6) {
        char b[40];
        uw n = dtoa(b, h->var == 5 ? boxed_dbits(v) : (double)boxed_fbits(v), h->var == 5 ? 15 : 7);
        render_bytes(dst, b, n);
      }
      else rdec(dst, (sw)((bits_t *)v)->val);
      break;
    case T_PAP: remits(dst, "<fn>"); break;
    case T_PVEC:
      remits(dst, "Vector [");
      for (uw i = 0; i < h->var; i++) { if (i) remits(dst, ", "); renderField(dst, v,i); }
      remit(dst, ']');
      break;
    default:
      if (h->tid > T_TUPN && h->tid < T_TUPN_END) { /* a wide tuple: its arity is in its typeid */
        remit(dst, '(');
        for (uw i = 0; i < h->tid - T_TUPN; i++) { if (i) remits(dst, ", "); renderField(dst, v,i); }
        remit(dst, ')');
        break;
      }
      {
        const fpr_con_t *c = con_find(h->tid, h->var);
        if (c && h->tid < 0x10000000u) { /* a record: {a = 1, b = x} */
          const char *n = c->name;
          remit(dst, '{');
          for (uw i = 0; i < c->arity; i++) {
            if (i) remits(dst, ", ");
            const char *start = n;
            while (*n && *n != ',') n++;
            render_bytes(dst, start, (uw)(n - start));
            if (*n) n++;
            remits(dst, " = ");
            renderField(dst, v, i);
          }
          remit(dst, '}');
          break;
        }
        if (c) {
          remits(dst, c->name);
          for (uw i = 0; i < c->arity; i++) { remit(dst, ' '); renderArg(dst, v, (int)i); }
          break;
        }
      }
      remit(dst, '<'); rdec(dst, h->tid); remit(dst, '.'); rdec(dst, h->var); remit(dst, '>'); break;
  }
}

static uw render_into(V v, uint8_t *bytes, uw capacity) {
  render_sink dst = {bytes, capacity, 0};
  render(&dst, v);
  return dst.used;
}

static inline str_t *alloc_string_bytes(uw bytes) {
#ifndef FPR_BUILTIN
  V cell = alloc_window(fpr_hart(), bytes);
  if (cell) return (str_t *)cell;
#endif
  return (str_t *)fpr_alloc(bytes);
}

V fpr_prim_fn_str(V v) {
  /* a String renders as itself: return it unchanged rather than
   * copying it through a temporary buffer. This is what makes
   * "{s}" safe for strings of any size (and it saves the copy). */
  if (ISINT(v)) {
    sw value = UNTAG(v);
    if (value >= 0 && value <= 9) return (V)&byte_strings['0' + value];
    uw width = decimal_width(value);
    str_t *out = alloc_string_bytes(sizeof(str_t) + width);
    out->tid = T_STR; out->var = 0; out->len = width;
    write_decimal(out->bytes, width, value);
    return (V)out;
  }
  if (TID(v) == T_STR) return v;
  if (TID(v) == T_BIGINT) return (V)bi_to_str((const bigint_t *)v);
  uint8_t small[256];
  uw n = render_into(v, small, sizeof small);
  if (n <= sizeof small) return (V)fpr_mkstr(small, n);
  str_t *out = alloc_string_bytes(sizeof(str_t) + n);
  out->tid = T_STR; out->var = 0; out->len = n;
  if (render_into(v, out->bytes, n) != n) fpr_trap("str: unstable render");
  return (V)out;
}

/* An interpolation's pieces in one tuple (Core.Opt.Pipeline buildStrings):
 * one String and one copy, however many pieces, where a strcat chain made
 * a String per piece and copied the front again at every step.  A String
 * piece is copied; anything else renders as str would, twice (to size, then
 * to copy): render is deterministic and writes directly
 * into the result on the second pass. */
static uw pieces_arity(V t) {
  if (ISINT(t)) fpr_trap("string pieces: not a tuple");
  uw tid = TID(t);
  if (tid == T_TUP2) return 2;
  if (tid == T_TUP3) return 3;
  if (tid >= T_TUP4 && tid <= T_TUP8) return tid - T_TUP4 + 4;
  if (tid > T_TUPN && tid < T_TUPN_END) return tid - T_TUPN;
  fpr_trap("string pieces: not a tuple");
  return 0;
}
#define PIECES_KEPT 16 /* the sizing pass keeps this many pieces' widths */
/* The pieces from p[0..n): inline into each entry, so a fixed-count entry
 * ($strcat3, $strcat4) is unrolled for its count. The sizing pass notes
 * each kept piece's kind and width; the copy pass dispatches on the note
 * instead of testing the tag and type again. */
enum { PIECE_INT, PIECE_STR, PIECE_OTHER };
static inline __attribute__((always_inline)) V strcat_pieces(const V *p, uw n) {
  uw total = 0;
  uw kept[PIECES_KEPT]; /* each piece's width, so the copy pass need not size it again */
  uint8_t kind[PIECES_KEPT];
#pragma GCC unroll 4
  for (uw i = 0; i < n; i++) {
    V v = p[i];
    uw len;
    uint8_t k = PIECE_OTHER;
    if (ISINT(v)) { len = decimal_width(UNTAG(v)); k = PIECE_INT; }
    else if (TID(v) == T_STR) { len = ((str_t *)v)->len; k = PIECE_STR; }
    else if (TID(v) == T_BIGINT) len = bi_to_str((const bigint_t *)v)->len;
    else len = render_into(v, 0, 0);
    if (i < PIECES_KEPT) { kept[i] = len; kind[i] = k; }
    if (len > ~(uw)0 - sizeof(str_t) - total) fpr_trap("string pieces: size overflow");
    total += len;
  }
  str_t *out = alloc_string_bytes(sizeof(str_t) + total);
  out->tid = T_STR;
  out->var = 0;
  out->len = total;
  uint8_t *at = out->bytes;
#pragma GCC unroll 4
  for (uw i = 0; i < n; i++) {
    V v = p[i];
    uint8_t k = i < PIECES_KEPT ? kind[i] : (ISINT(v) ? PIECE_INT : TID(v) == T_STR ? PIECE_STR : PIECE_OTHER);
    if (k == PIECE_INT) {
      sw value = UNTAG(v);
      uw width = i < PIECES_KEPT ? kept[i] : decimal_width(value);
      write_decimal(at, width, value);
      at += width;
    } else if (k == PIECE_STR) {
      str_t *x = (str_t *)v;
      str_copy(at, x->bytes, x->len);
      at += x->len;
    } else if (TID(v) == T_BIGINT) {
      str_t *x = bi_to_str((const bigint_t *)v);
      str_copy(at, x->bytes, x->len);
      at += x->len;
    } else {
      uw remaining = total - (uw)(at - out->bytes);
      uw width = render_into(v, at, remaining);
      if (width > remaining) fpr_trap("string pieces: unstable render");
      at += width;
    }
  }
  return (V)out;
}
V fpr_prim_fn__x24strcatT(V t) {
  uw n = pieces_arity(t);
  return strcat_pieces((const V *)((char *)t + 8), n);
}
/* Three or four pieces come as arguments: no tuple is built for them
 * (Core.Opt.Pipeline buildStrings), and the count is known here. */
V fpr_prim_fn__x24strcat3(V a, V b, V c) {
  V p[3] = {a, b, c};
  return strcat_pieces(p, 3);
}
V fpr_prim_fn__x24strcat4(V a, V b, V c, V d) {
  V p[4] = {a, b, c, d};
  return strcat_pieces(p, 4);
}

fpr_lock_t fpr_con_lock; /* console: one LINE at a time across harts */

