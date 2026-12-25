/* ---- the /logs substrate: C's lines, staged -------------------------
 * The rings are FP-RISC: a log actor in core/prelude.fpr keeps each
 * severity's last lines as a List (as many as Sys.logKeep says, any width),
 * echoes FP-RISC lines to the console and answers Sys.logSeq/logSnap.
 * What stays here is for writers that cannot message an actor: a panic,
 * an actor failing, a hosted program's host threads (QOS Portable's
 * entry.c, severity 3).  fpr_logput STAGES their line, which the log
 * actor drains before every answer, and echoes it at once, so the console
 * never waits on an actor.  Severities: 0 normal, 1 warn, 2 error, 3 host. */
#define LOG_SEVS 4
/* C's lines between two drains.  Fixed, because a host thread or a panic
 * cannot allocate; a line that does not fit is COUNTED (the log actor
 * reports the count), never cut. */
#define STAGE_BYTES (32u * 1024u)
#define STAGE_HDR 5u /* severity byte + 32-bit length */
static unsigned char stage[STAGE_BYTES];
static uw stage_used, stage_dropped;
static fpr_lock_t log_lock;

/* #25: C's console echo is rate-limited BY SEQUENCE, not by time
 * (runtime.c has no clock): 16 echoes per 64 lines.  At human rates
 * everything echoes; a storm gets a bounded 25% plus one honest summary
 * line when suppression ends.  Staging is never limited by the echo.
 * (The log actor applies the same rule to FP-RISC's lines.) */
#define ECHO_WIN 64
#define ECHO_ALLOW 16
static uw echo_total, echo_win_base, echo_used, echo_suppressed;

void fpr_logput(int sev, const char *b, uw n) {
  if (sev < 0) sev = 0;
  if (sev >= LOG_SEVS) sev = LOG_SEVS - 1;
  uw do_echo, supp_note = 0;
  fpr_lock(&log_lock);
  if (n <= STAGE_BYTES - STAGE_HDR && stage_used <= STAGE_BYTES - STAGE_HDR - n) {
    unsigned char *d = stage + stage_used;
    d[0] = (unsigned char)sev;
    d[1] = (unsigned char)n; d[2] = (unsigned char)(n >> 8);
    d[3] = (unsigned char)(n >> 16); d[4] = (unsigned char)(n >> 24);
    if (n) __builtin_memcpy(d + STAGE_HDR, b, n);
    stage_used += STAGE_HDR + n;
  } else stage_dropped++;
  echo_total++;
  if (echo_total - echo_win_base >= ECHO_WIN) { echo_win_base = echo_total; echo_used = 0; }
  do_echo = echo_used < ECHO_ALLOW;
  if (do_echo) {
    echo_used++;
    if (echo_suppressed) { supp_note = echo_suppressed; echo_suppressed = 0; }
  } else echo_suppressed++;
  fpr_unlock(&log_lock);
  if (!do_echo) return;
  /* echo, prefixed -- the console remains the zeroth debugging tool */
  static const char *pre[LOG_SEVS] = {"[log] ", "[warn] ", "[ERR] ", "[host] "};
  fpr_lock(&fpr_con_lock);
  if (supp_note) { /* about the log, not output of the program's own */
    static const char head[] = "[log] (console echo suppressed ", tail[] = " line(s); rings intact)\n";
    char db[24]; unsigned di = sizeof db; uw u = supp_note;
    do { db[--di] = (char)('0' + (u % 10)); u /= 10; } while (u);
    hal_diag_bytes(head, sizeof head - 1);
    hal_diag_bytes(db + di, sizeof db - di);
    hal_diag_bytes(tail, sizeof tail - 1);
  }
  void (*out)(const char *, uw) = sev == 1 || sev == 2 ? hal_diag_bytes : hal_console_bytes;
  static const uw prefix_len[LOG_SEVS] = {6, 7, 6, 7};
  out(pre[sev], prefix_len[sev]);
  if (n) out(b, n);
  out("\n", 1);
  fpr_unlock(&fpr_con_lock);
}

/* Sys.logStage sev line: an FP-RISC line by C's path -- what `log` falls
 * back to when the log actor has ended */
static V g_logStage(V sevv, V sv) {
  if (!ISINT(sevv)) fpr_trap("Sys.logStage: severity must be an Int");
  if (ISINT(sv) || TID(sv) != T_STR) fpr_trap("Sys.logStage: not a String");
  str_t *t = (str_t *)sv;
  fpr_logput((int)UNTAG(sevv), (const char *)t->bytes, t->len);
  return V_UNIT;
}

/* List Nil is the 010 immediate V_NIL (fpr.h). */

static V log_tup2(V a, V b) {
  hdr_t *t = (hdr_t *)fpr_alloc(8 + 2 * sizeof(uw));
  t->tid = T_TUP2;
  t->var = 0;
  FPR_FLD(t, 0) = a;
  FPR_FLD(t, 1) = b;
  return (V)t;
}
/* Sys.logStaged () -> (dropped, [(sev, line)] newest first): take what C
 * staged since the last call.  The copy is taken BEFORE the lock is held
 * for it, and the List built after it is let go: an allocation may wait on
 * the memory actor, and a writer on this hart would spin on the lock. */
static V g_logStaged(V u) {
  (void)u;
  fpr_confined_refuse("Sys.logStaged (the system log)");
  static const struct { hdr_t hdr; V dropped, entries; } empty = {
    {T_TUP2, 0}, TAG(0), V_NIL
  };
  unsigned char *buf = 0;
  uw n, dropped, cap = 0;
  for (;;) {
    uw want = __atomic_load_n(&stage_used, __ATOMIC_RELAXED);
    if (want > cap) {
      if (buf) fpr_free_raw((V)buf);
      buf = (unsigned char *)fpr_alloc_raw((V)want);
      cap = want;
    }
    fpr_lock(&log_lock);
    if (stage_used > cap) { fpr_unlock(&log_lock); continue; }
    n = stage_used;
    if (n) __builtin_memcpy(buf, stage, n);
    dropped = stage_dropped;
    stage_used = 0;
    stage_dropped = 0;
    fpr_unlock(&log_lock);
    break;
  }
  if (!n && !dropped) {
    if (buf) fpr_free_raw((V)buf);
    return (V)&empty;
  }
  V list = V_NIL;
  for (uw at = 0; at < n;) { /* oldest first, consed: the head is newest */
    uw len = (uw)buf[at + 1] | (uw)buf[at + 2] << 8 | (uw)buf[at + 3] << 16 | (uw)buf[at + 4] << 24;
    V line = (V)fpr_mkstr(buf + at + STAGE_HDR, len);
    V *cell = (V *)fpr_alloc(sizeof(hdr_t) + 2 * sizeof(V));
    ((hdr_t *)cell)->tid = T_LIST;
    ((hdr_t *)cell)->var = 1;
    FPR_FLD(cell, 0) = log_tup2(TAG((sw)buf[at]), line);
    FPR_FLD(cell, 1) = list;
    list = (V)cell;
    at += STAGE_HDR + len;
  }
  if (buf) fpr_free_raw((V)buf);
  return log_tup2(TAG((sw)dropped), list);
}

/* the log actor: installed once, like the interrupt router */
static V log_actor; /* an actor value; 0 until installed */
static V g_logInstall(V av) {
  fpr_confined_refuse("Sys.logInstall (the system logger)");
  if (ISINT(av) || TID(av) != T_ACTOR) fpr_cpanic("Sys.logInstall: not an actor");
  V none = 0;
  return __atomic_compare_exchange_n(&log_actor, &none, av, 0, __ATOMIC_SEQ_CST, __ATOMIC_SEQ_CST)
             ? V_TRUE : V_FALSE;
}
/* a confined process holds no system actor: it is shown a log actor that
 * has ended, and the prelude's `log` then takes C's way -- the line is
 * staged for the system log and echoed on the program's own console */
static V g_logger(V u) {
  (void)u;
  if (fpr_actor_confined()) return fpr_ended_actor();
  V a = __atomic_load_n(&log_actor, __ATOMIC_ACQUIRE);
  return a ? a : TAG(0);
}
FPR_FN(fpr_g_Sys_x2elogStage, g_logStage, 2);
FPR_FN(fpr_g_Sys_x2elogStaged, g_logStaged, 1);
FPR_FN(fpr_g_Sys_x2elogInstall, g_logInstall, 1);
FPR_FN(fpr_g_Sys_x2elogger, g_logger, 1);

/* Shared Base policy uses the same implementation without the QOS interface. */
FPR_FN(fpr_g_BaseHost_x2elogStage, g_logStage, 2);
FPR_FN(fpr_g_BaseHost_x2elogStaged, g_logStaged, 1);
FPR_FN(fpr_g_BaseHost_x2elogInstall, g_logInstall, 1);
FPR_FN(fpr_g_BaseHost_x2elogger, g_logger, 1);

/* Sys.memStats () -> (grows, mib): the arena growth ledger */
static V g_memstats(V u) {
  (void)u;
  V *t = (V *)fpr_alloc(sizeof(hdr_t) + 2 * sizeof(V));
  ((hdr_t *)t)->tid = T_TUP2;
  ((hdr_t *)t)->var = 0;
  FPR_FLD(t, 0) = TAG((sw)__atomic_load_n(&fpr_grow_count, __ATOMIC_RELAXED));
  FPR_FLD(t, 1) = TAG((sw)(__atomic_load_n(&fpr_grow_bytes, __ATOMIC_RELAXED) >> 20));
  return (V)t;
}
FPR_FN(fpr_g_Sys_x2ememStats, g_memstats, 1);

/* Sys.memInfo () -> [arenaKiB, freeKiB, requests, waits, direct,
 * frees, denied, inline]: the memory actor's ledger (fpr.h).  arena
 * and free are the buddy's own numbers (0 without a buddy: a loaded
 * process on grants); requests/waits count takes queued on the actor
 * and how often one had to park; direct counts the takes that
 * bypassed it with no actor to park (boot, the reaper, the actor
 * itself); inline counts the takes served on the spot because the
 * buddy was uncontended. */
static V g_meminfo(V u) {
  (void)u;
  /* build the cells FIRST: the list itself may be the caller's first
   * allocation, and the numbers should include the slab that costs */
  V list = V_NIL;
  V *cells[8];
  for (int i = 7; i >= 0; i--) {
    V *cell = (V *)fpr_alloc(sizeof(hdr_t) + 2 * sizeof(V));
    ((hdr_t *)cell)->tid = T_LIST;
    ((hdr_t *)cell)->var = 1;
    FPR_FLD(cell, 1) = list;
    list = (V)cell;
    cells[i] = cell;
  }
  uw vals[8] = {fpr_mem_own ? buddy_arena_size() >> 10 : 0,
                fpr_mem_own ? (buddy_free_bytes() + fpr_mem_cached_bytes()) >> 10 : 0,
                fpr_mem_reqs, fpr_mem_waits, fpr_mem_direct, fpr_mem_frees,
                fpr_mem_denied, fpr_mem_inline};
  for (int i = 0; i < 8; i++) FPR_FLD(cells[i], 0) = TAG((sw)vals[i]);
  return list;
}
FPR_FN(fpr_g_Sys_x2ememInfo, g_meminfo, 1);

/* Sys.growLog () -> newest-first list of formatted grow events (fresh
 * copies in the caller's pool). The ring
 * write above is lock-free at the allocation site; formatting and
 * allocation happen HERE, in ordinary code the caller runs.  A torn
 * slot (seq changed while copying) is skipped rather than lied about. */
static V g_growlog(V u) {
  (void)u;
  V list = V_NIL;
  uw newest = __atomic_load_n(&fpr_grow_count, __ATOMIC_RELAXED);
  uw have = newest < GROWLOG_N ? newest : GROWLOG_N;
  /* build oldest -> newest by consing, so the head is newest */
  for (uw s = newest - have; s < newest; s++) {
    growev_t *e = &growlog[s % GROWLOG_N];
    uw seq1 = __atomic_load_n(&e->seq, __ATOMIC_ACQUIRE);
    if (seq1 != s + 1) continue;
    growev_t c = *e;
    uw seq2 = __atomic_load_n(&e->seq, __ATOMIC_ACQUIRE);
    if (seq2 != s + 1) continue; /* torn or overwritten */
    char line[96];
    int p = 0;
    const char *fmt[] = {"#", " ", " a", " want ", "K got ", "K"};
    const char *nm = fpr_growsite_name(c.site);
    /* "#<seq> <site> a<actor> want <K>K got <K>K" -- freestanding fmt */
    uw vals[] = {c.seq, 0, c.actor, c.want >> 10, c.got >> 10, 0};
    for (int i = 0; i < 6; i++) {
      for (const char *t = fmt[i]; *t && p < 90; t++) line[p++] = *t;
      if (i == 1) {
        for (const char *t = nm; *t && p < 90; t++) line[p++] = *t;
        continue;
      }
      if (i == 5) break;
      char d[24];
      int di = 23;
      uw v = vals[i];
      if (v == 0) d[di--] = '0';
      while (v && di >= 0) { d[di--] = '0' + (v % 10); v /= 10; }
      for (int j = di + 1; j <= 23 && p < 90; j++) line[p++] = d[j];
    }
    V str = (V)fpr_mkstr((const uint8_t *)line, (uw)p);
    V *cell = (V *)fpr_alloc(sizeof(hdr_t) + 2 * sizeof(V));
    ((hdr_t *)cell)->tid = T_LIST;
    ((hdr_t *)cell)->var = 1;
    FPR_FLD(cell, 0) = str;
    FPR_FLD(cell, 1) = list;
    list = (V)cell;
  }
  return list;
}
FPR_FN(fpr_g_Sys_x2egrowLog, g_growlog, 1);

static void console_value(V v, int newline) {
  uint8_t small[256];
  const uint8_t *out = small;
  V scratch = 0;
  uw n;
  if (!ISINT(v) && TID(v) == T_STR) {
    out = ((str_t *)v)->bytes;
    n = ((str_t *)v)->len;
  } else {
    n = render_into(v, small, sizeof small);
    if (n > sizeof small) {
      scratch = fpr_alloc_raw(n);
      out = (uint8_t *)scratch;
      if (render_into(v, (uint8_t *)scratch, n) != n) fpr_trap("print: unstable render");
    }
  }
  fpr_lock(&fpr_con_lock);
  hal_console_bytes((const char *)out, n);
  if (newline) hal_putc('\n');
  fpr_unlock(&fpr_con_lock);
  if (scratch) fpr_free_raw(scratch);
}
V fpr_prim_fn_print(V v) {
  console_value(v, 1);
  return V_UNIT;
}

/* String.len -- mangled: '.' = _x2e */
V fpr_prim_fn_String_x2elen(V s) {
  str_t *t = (str_t *)s;
  if (ISINT(s) || t->tid != T_STR) fpr_trap("String.len: not a string");
  return TAG(t->len);
}

/* ! : list lookup, 0-based */
V fpr_prim_fn__x21(V xs, V iv) {
  sw i = ISINT(iv) ? UNTAG(iv) : -1; /* no list is as long as an Int past the small range */
  V c = xs;
  for (;;) {
    if (i < 0 || !ISPTR(c) || TID(c) != T_LIST || ((hdr_t *)c)->var != 1) {
      /* the words of every failed precondition (v1.0 semantics §7); the function
         that asked is not known here, and the length only by walking */
      char buf[112]; char *p = put_str(buf, "precondition violated: (!) requires (i >= 0 and i < len xs), got i=");
      p = put_int(p, iv);
      fpr_trap_n(buf, (uw)(p - buf));
    }
    V *f = (V *)((char *)c + 8);
    if (i == 0) return f[0];
    c = f[1];
    i--;
  }
}

V fpr_prim_fn_strcat(V a, V b) {
  str_t *x = (str_t *)a, *y = (str_t *)b;
  if (ISINT(a) || ISINT(b) || x->tid != T_STR || y->tid != T_STR)
    fpr_trap("String.cat: not strings");
  if (!x->len || !y->len) {
    str_t *piece = x->len ? x : y;
    if (!piece->len) return (V)&empty_string;
    if (piece->len == 1) return (V)&byte_strings[piece->bytes[0]];
    if (!fpr_in_heap((V)piece)) return (V)piece;
    return (V)fpr_mkstr(piece->bytes, piece->len);
  }
  if (x->len > ~(uw)0 - sizeof(str_t) ||
      y->len > ~(uw)0 - sizeof(str_t) - x->len)
    fpr_trap("String.cat: size overflow");
  str_t *s = (str_t *)fpr_alloc(sizeof(str_t) + x->len + y->len);
  s->tid = T_STR;
  s->var = 0;
  s->len = x->len + y->len;
  /* memcpy, not a byte loop: s is a fresh allocation, so nothing overlaps.
   * The byte loop ran at one byte a cycle at best, and at half that when
   * the arena put source and destination at an unlucky distance (a
   * load/store aliasing stall): tests/bench/strbuild.fpr's 20,000 appends
   * took 50 ms longer depending on where a call region's slab landed
   * (docs/2026-10-26-PERFORMANCE-REGRESSIONS.md).  Short pieces go as
   * words (str_copy), longer ones to memcpy. */
  str_copy(s->bytes, x->bytes, x->len);
  str_copy(s->bytes + x->len, y->bytes, y->len);
  return (V)s;
}

V fpr_prim_fn_error(V s) { fpr_panic(s); }

void fpr_render_to_uart(V v) {
  console_value(v, 0);
}

/* string helpers exposed through the fpr_g_ contract (0-based) */
static V g_charAt(V s, V i) {
  str_t *t = (str_t *)s;
  if (ISINT(s) || t->tid != T_STR) fpr_trap("String.at: not a string");
  if (!ISINT(i) || UNTAG(i) < 0 || (uw)UNTAG(i) >= t->len) fpr_trap_at("String.at", i, t->len);
  return TAG(t->bytes[UNTAG(i)]);
}
static V g_strlen(V s) {
  str_t *t = (str_t *)s;
  if (ISINT(s) || t->tid != T_STR) fpr_trap("String.len: not a string");
  return TAG(t->len);
}

/* chr : Int -> String -- the inverse of charAt. One byte. The line
 * editor and path splitter build strings incrementally with this. */
/* the Int's bounds on this word, as primitives: a 63-bit literal is refused
 * where the Int is narrower, and a module cannot name a prelude constant */
static V g_chr(V c) {
  /* chr makes ONE BYTE; a value outside 0..255 used to be truncated
   * silently (chr 1114112 was a replacement character) */
  if (!ISINT(c) || UNTAG(c) < 0 || UNTAG(c) > 255)
    trap_int("String.fromCode: ", c, " is not a byte (0..255)");
  return (V)&byte_strings[(uw)UNTAG(c)];
}

