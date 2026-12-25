/* mod.c — dynamic dispatch over the compile-time module table.
 *
 * Codegen emits `fpr_modtab`: schema header followed by zero-terminated
 * (hash, name, PAP, checked-interface) word rows, one per remote-callable export.  `Mod.fn hash name`
 * resolves a function value from a module HASH and an export name —
 * the same (hash, name) pair FPRLive ships over the wire, so a remote
 * call and a local one go through the identical lookup.  The hash of a
 * used module is at hand because the module alias itself evaluates to
 * its hash string:
 *
 *     M = use "mymod#4f2a...".
 *     f = Mod.fn M "double".      # == M.double, resolved at runtime
 *
 * Pinned hashes make this safe to do late: the table can only ever
 * contain the exact code the hash names.
 */
#include "fpr.h"

/* weak empty-table default: only the root unit of a build with modules
 * emits a real fpr_modtab (strong .globl data from Codegen); a
 * module-free image overrides nothing and just sees this empty table.
 * (A plain `extern ... weak` declaration with no definition anywhere
 * is what Apple's ld refuses to leave unresolved in a main executable
 * -- an actual weak definition is required, coalesced the same way on
 * both ELF and Mach-O.) */
__attribute__((weak)) const uw fpr_modtab[1] = {0};

/* Layouts cannot borrow plugin rodata: a message can survive its sender's
 * image. Copy numeric rows into a grow-only hash index. Readers need no lock;
 * writers publish a slot's tid last, and old indices survive growth for any
 * reader that already loaded their address. Only doubling allocates an index,
 * so retained logical capacity stays below twice the current capacity.
 * Buddy minimum-block rounding adds overhead to small indices. */
__attribute__((weak)) const uw fpr_layout_table[1] = {0};
__attribute__((weak)) const uw fpr_layout_raw[1] = {0};
/* raw: the C6 stage 3a mask of fields that hold raw words (fpr_layout_raw),
 * f32: those of them that are F32, i64: those that are I64 (stage 3c; the
 * rest are F64); 0, the conservative answer, until the image's mask rows
 * are applied. */
typedef struct { uw tid_plus_one, variant, fields, raw, f32, i64; } layout_slot;
typedef struct { uw capacity, used; layout_slot slots[]; } layout_index;
static layout_index *layouts;
static fpr_lock_t layout_lock;

static uw layout_hash(uw tid, uw variant) {
  return (tid * (uw)2654435761u) ^ (variant * (uw)2246822519u);
}
static layout_slot *layout_find(layout_index *index, uw tid, uw variant) {
  uw at=layout_hash(tid,variant)&(index->capacity-1);
  for (;;) {
    layout_slot *slot=&index->slots[at];
    uw key=__atomic_load_n(&slot->tid_plus_one,__ATOMIC_ACQUIRE);
    if (!key || (key==tid+1 && slot->variant==variant)) return slot;
    at=(at+1)&(index->capacity-1);
  }
}
static void layout_insert(layout_index *index, uw tid, uw variant, uw fields, uw raw, uw f32, uw i64) {
  layout_slot *slot=layout_find(index,tid,variant);
  if (slot->tid_plus_one) return;
  slot->variant=variant;
  slot->fields=fields;
  slot->raw=raw;
  slot->f32=f32;
  slot->i64=i64;
  __atomic_store_n(&slot->tid_plus_one,tid+1,__ATOMIC_RELEASE);
  index->used++;
}
/* Caller holds layout_lock. Reject the whole table before publishing any
 * conflicting row. Tables are strictly sorted by (type, variant), matching
 * compiler emission; this also makes duplicate validation linear. */
static int layout_add(const uw *table) {
  layout_index *old=layouts;
  uw count=table?table[0]:0, extra=0;
  if (count>((uw)-1-1)/3) return -1;
  for (uw i=0;i<count;i++) {
    const uw *r=table+1+3*i;
    if (r[0]>UINT32_MAX || r[0]==(uw)-1 || r[1]>UINT32_MAX ||
        r[2]>((uw)-1-8-FPR_MANAGED_PREFIX-15)/sizeof(V)) return -1;
    if (r[0]==T_STORED_LIST && r[2]!=2+(r[1]&7)) return -1;
    if (r[0]>T_TUPN && r[0]<T_TUPN_END && (r[1] || r[2]!=r[0]-T_TUPN)) return -1;
    layout_slot *found=old?layout_find(old,r[0],r[1]):0;
    if (found && found->tid_plus_one) {
      if (found->fields!=r[2]) return -1;
    } else extra++;
    if (i) {
      const uw *prior=table+1+3*(i-1);
      if (prior[0]>r[0] || (prior[0]==r[0] && prior[1]>=r[1])) return -1;
    }
  }
  uw used=old?old->used:0;
  if (extra>(uw)-1-used) return -2;
  uw need=used+extra, capacity=old?old->capacity:8;
  while (need>capacity/2) {
    if (capacity>((uw)-1)/2) return -2;
    capacity*=2;
  }
  layout_index *index=old;
  if (!old || old->capacity!=capacity) {
    if (capacity>((uw)-1-sizeof *index)/sizeof(layout_slot)) return -2;
    uw bytes=sizeof *index+capacity*sizeof(layout_slot);
    if (fpr_mem_own) index=buddy_alloc(bytes);
    else if (fpr_grow_memory) {
      fpr_grant_t grant=fpr_grow_memory(bytes);
      index=grant.size>=bytes?grant.ptr:0;
    } else index=0;
    if (!index) return -2;
    __builtin_memset(index,0,bytes);
    index->capacity=capacity;
    if (old) for (uw i=0;i<old->capacity;i++) {
      layout_slot *r=&old->slots[i];
      if (r->tid_plus_one) layout_insert(index,r->tid_plus_one-1,r->variant,r->fields,__atomic_load_n(&r->raw,__ATOMIC_ACQUIRE),r->f32,r->i64);
    }
  }
  for (uw i=0;i<count;i++) {
    const uw *r=table+1+3*i;
    layout_insert(index,r[0],r[1],r[2],0,0,0);
  }
  if (index!=old) __atomic_store_n(&layouts,index,__ATOMIC_RELEASE);
  return 0;
}
/* C6 stage 3a. Caller holds layout_lock, after the image's own layout rows
 * are in. Every mask row must name a registered constructor and only fields
 * it has; the whole table is checked before any mask is published, and a
 * refused table leaves every mask 0. A mask is published once, release, so a
 * reader on another hart sees either 0 (walk the fields conservatively, as
 * before) or the whole mask. */
int fpr_layout_any_raw; /* some constructor has a raw-field mask: walkers ask */
/* one bit per hash of a (tid, variant) that has a mask: a walker asks the
 * table only when its constructor's bit is set, so cells of types without
 * float fields pay a load and a bit test */
uw fpr_layout_raw_filter[FPR_LAYOUT_RAW_FILTER_WORDS];
/* a row: (tid, variant, raw mask, F32 mask, I64 mask) */
#define LAYOUT_RAW_ROW 5
static int layout_raw_add(const uw *table) {
  layout_index *index=layouts;
  uw count=table?table[0]:0;
  if (!count) return 0;
  if (!index || count>((uw)-1-1)/LAYOUT_RAW_ROW) return -1;
  for (uw i=0;i<count;i++) {
    const uw *r=table+1+LAYOUT_RAW_ROW*i;
    if (r[0]==(uw)-1 || !r[2] || (r[3]&~r[2]) || (r[4]&~r[2]) || (r[3]&r[4])) return -1;
    layout_slot *found=layout_find(index,r[0],r[1]);
    if (found->tid_plus_one!=r[0]+1) return -1;
    if (found->fields<8*sizeof(uw) && (r[2]>>found->fields)) return -1;
    if (found->raw && (found->raw!=r[2] || found->f32!=r[3] || found->i64!=r[4])) return -1;
    if (i) {
      const uw *prior=table+1+LAYOUT_RAW_ROW*(i-1);
      if (prior[0]>r[0] || (prior[0]==r[0] && prior[1]>=r[1])) return -1;
    }
  }
  /* kinds first: a reader that sees the raw mask (acquire) sees its F32 and
   * I64 masks */
  for (uw i=0;i<count;i++) {
    const uw *r=table+1+LAYOUT_RAW_ROW*i;
    layout_slot *slot=layout_find(index,r[0],r[1]);
    slot->f32=r[3];
    slot->i64=r[4];
    __atomic_store_n(&slot->raw,r[2],__ATOMIC_RELEASE);
    uw bit=FPR_LAYOUT_RAW_FILTER_BIT(r[0],r[1]);
    __atomic_fetch_or(&fpr_layout_raw_filter[bit/(8*sizeof(uw))],(uw)1<<(bit%(8*sizeof(uw))),__ATOMIC_RELEASE);
  }
  __atomic_store_n(&fpr_layout_any_raw,1,__ATOMIC_RELEASE);
  return 0;
}
int fpr_layout_register(const uw *table) {
#ifdef FPR_COMPACT_CELLS
  if (fpr_plane_memory) return fpr_plane_memory->layout_register(table?table:fpr_layout_table);
#endif
  fpr_lock(&layout_lock);
  int fresh=!layouts;
  int result=fresh?layout_add(fpr_layout_table):0;
  if (!result && fresh) {
    /* The weak default is one word, so a compiler that inlines the reader
     * may treat rows past it as out of bounds; the image's strong table is
     * longer. Hide the pointer's origin. */
    const uw *raw=fpr_layout_raw;
    __asm__("" : "+r"(raw));
    result=layout_raw_add(raw);
  }
  if (!result && table!=fpr_layout_table) result=layout_add(table);
  fpr_unlock(&layout_lock);
  return result;
}
#ifdef FPR_COMPACT_CELLS /* 64-bit words: the entry packs into one */
#define LAYOUT_RECENT 64
static uw layout_recent[LAYOUT_RECENT];
#endif
uw fpr_layout_fields(uw tid, uw variant) {
  if (tid==T_TUP2) return 2; /* and an answer, which has a variant of its own (fpr.h FPR_ANSWER) */
  if (tid==T_STORED_LIST) return 2+(variant&7);
  /* Wide tuples encode their arity in the reserved type-id range. They
   * are synthesized during erasure and need no image-owned table row. */
  if (tid>T_TUPN && tid<T_TUPN_END) {
    if (variant) fpr_cpanic("layout check: invalid wide tuple variant");
    return tid-T_TUPN;
  }
#ifdef FPR_COMPACT_CELLS
  if (fpr_plane_memory) return fpr_plane_memory->layout_fields(tid,variant);
  /* A copy or a sizing walk asks this once per cell, and a structure has a
   * handful of constructors: the recent answers, one word each (the key in
   * the high 48 bits, the field count in the low 16), ahead of the hash
   * probe.  An entry is a fact of the grow-only table, read and written
   * whole, so harts need no lock and a lost write only costs a probe. */
  uw cached=(tid*31+variant)&(LAYOUT_RECENT-1);
  int small=tid<((uw)1<<24)-1 && variant<((uw)1<<24);
  if (small) {
    uw entry=__atomic_load_n(&layout_recent[cached],__ATOMIC_RELAXED);
    if ((entry>>16)==(((tid+1)<<24)|variant)) return entry&0xffff;
  }
#endif
  layout_index *index=__atomic_load_n(&layouts,__ATOMIC_ACQUIRE);
  if (!index) {
    if (fpr_layout_register(0)) fpr_cpanic("layout table: cannot initialize constructor metadata");
    index=__atomic_load_n(&layouts,__ATOMIC_ACQUIRE);
  }
  layout_slot *found=layout_find(index,tid,variant);
  if (__atomic_load_n(&found->tid_plus_one,__ATOMIC_ACQUIRE)!=tid+1 || found->variant!=variant)
    fpr_cpanic("layout check: the layout table has no entry for this constructor");
#ifdef FPR_COMPACT_CELLS
  if (small && found->fields<=0xffff)
    __atomic_store_n(&layout_recent[cached],(((tid+1)<<24)|variant)<<16|found->fields,__ATOMIC_RELAXED);
#endif
  return found->fields;
}

/* C6 stage 3a: the raw-field mask of a constructor (bit i: field i holds a
 * raw word, never a pointer), 0 when nothing is known; *f32 (when asked)
 * gets the mask of those fields that are F32 and *i64 of those that are I64
 * (C6 stage 3c), the rest being F64. 0 is always a
 * safe answer: it is how every field was walked before the masks existed.
 * No walker reads it yet. */
uw fpr_layout_raw_mask(uw tid, uw variant, uw *f32, uw *i64) {
  if (f32) *f32=0;
  if (i64) *i64=0;
#ifdef FPR_COMPACT_CELLS
  if (fpr_plane_memory) return 0; /* the plane's table carries no masks yet */
#endif
  layout_index *index=__atomic_load_n(&layouts,__ATOMIC_ACQUIRE);
  if (!index) {
    if (fpr_layout_register(0)) fpr_cpanic("layout table: cannot initialize constructor metadata");
    index=__atomic_load_n(&layouts,__ATOMIC_ACQUIRE);
  }
  layout_slot *found=layout_find(index,tid,variant);
  if (__atomic_load_n(&found->tid_plus_one,__ATOMIC_ACQUIRE)!=tid+1 || found->variant!=variant) return 0;
  uw raw=__atomic_load_n(&found->raw,__ATOMIC_ACQUIRE);
  if (raw && f32) *f32=found->f32;
  if (raw && i64) *i64=found->i64;
  return raw;
}

/* ---- attached tables: DYNAMICALLY LOADED module tables --------------
 * A loaded plugin image (qos_abi.h's plugin slot) carries its own
 * checked module table; fpr_mod_attach registers it.  This file is the
 * REGISTRY and a ROW READER, nothing more: which table to search, in
 * which order, what counts as a match and when two versions are
 * compatible is FP-RISC in core/prelude.fpr (Mod.find, Mod.findAt,
 * Mod.resolve, Mod.has, Mod.compatAt).  Table -1 is the image's own
 * static table; 0.. are attachments in attach order.
 *
 * Attach and detach take a lock; readers on any hart load the count
 * with acquire, and an attach publishes the slot and the array before
 * the count.  A replaced array is never freed: a reader may still be
 * walking it, and doubling wastes at most the final array again.
 *
 * The arrays are buddy blocks charged to no one, never fpr_alloc: the
 * registry is the whole program's, but fpr_alloc takes from the calling
 * actor's heap, and a table attached from inside a confined process or
 * a receive turn would have had its slot array reclaimed under the
 * registry when that heap went (QOS's Editor policy check: a child that
 * exhausted its budget, then a fault reading slot 0x3, the tagged 1 that
 * reused the array's memory).
 *
 * fpr_mod_detach empties the slot of a table whose image is going away
 * (a launched plugin whose process ended).  The slot stays: indices are
 * what the prelude's readers hold between calls, so they never shift; an
 * empty slot reads as a table of no rows.  A slot is 16 bytes, kept for
 * the life of the program, per image that was ever attached.
 *
 * One table can hold several slots.  fpr_mod_attach never adds a second
 * one, but the host's live reload does (fpr_mod_attach_newest): a program
 * that goes back to earlier text is handed the image it already has, and
 * NEWEST ATTACHMENT WINS (Mod.find), so that table must become the newest
 * again, which costs one more slot each time.  fpr_mod_detach empties every
 * slot a table holds. */
static const uw **xtabs; /* doubles: a program attaches as many libraries as it has memory for */
static uw *xrows;        /* row count of each attached table, counted once at attach */
static int nxtabs, capxtabs;
static fpr_lock_t xlock;

#define MOD_MAGIC ((uw)0x4650524d)
#define MOD_SCHEMA ((uw)2)
#define MOD_HEADER 5
#define MOD_ROW 4
static const uw *rows(const uw *tab) {
  if (!tab || !tab[0]) return 0;
  if (tab[0] != MOD_MAGIC || tab[1] != MOD_SCHEMA || tab[4] != FPR_MANAGED_PREFIX)
    fpr_cpanic("module table: unsupported interface schema (rebuild image)");
  return tab + MOD_HEADER;
}
static uw count_rows(const uw *tab) {
  uw n = 0;
  for (const uw *p = rows(tab); p && p[0]; p += MOD_ROW) n++;
  return n;
}
static int ntabs(void) { return __atomic_load_n(&nxtabs, __ATOMIC_ACQUIRE); }

/* again: give the table a slot even when it holds one (see the note on
 * several slots above) */
static int mod_attach(const uw *tab, int again) {
  /* Reject legacy tables before publishing or walking their old row layout. */
  if (!tab || tab[0] != MOD_MAGIC || tab[1] != MOD_SCHEMA || tab[4] != FPR_MANAGED_PREFIX) return -1;
  if (!tab[2] || ISINT(tab[2]) || TID(tab[2]) != T_STR) return -1;
  int layout_status = fpr_layout_register((const uw *)tab[3]);
  if (layout_status) return layout_status;
  uw nrows = count_rows(tab);
  fpr_lock(&xlock);
  if (!again)
    for (int i = 0; i < nxtabs; i++)
      if (xtabs[i] == tab) { fpr_unlock(&xlock); return 0; } /* re-attach: idempotent */
  if (nxtabs == capxtabs) {
    int cap = capxtabs ? capxtabs * 2 : 8;
    const uw **t = (const uw **)buddy_alloc((uw)cap * sizeof *t);
    uw *r = (uw *)buddy_alloc((uw)cap * sizeof *r);
    if (!t || !r) {
      if (t) buddy_free((void *)t);
      if (r) buddy_free(r);
      fpr_unlock(&xlock);
      return -2; /* no memory for the registry: the image is not attached */
    }
    for (int i = 0; i < nxtabs; i++) { t[i] = xtabs[i]; r[i] = xrows[i]; }
    __atomic_store_n(&xrows, r, __ATOMIC_RELEASE);
    __atomic_store_n(&xtabs, t, __ATOMIC_RELEASE);
    capxtabs = cap;
  }
  xtabs[nxtabs] = tab;
  xrows[nxtabs] = nrows;
  __atomic_store_n(&nxtabs, nxtabs + 1, __ATOMIC_RELEASE);
  fpr_unlock(&xlock);
  return 0;
}
int fpr_mod_attach(const uw *tab) { return mod_attach(tab, 0); }
/* Always one more slot, the newest: 0, or what fpr_mod_attach answers when it
 * refuses. */
int fpr_mod_attach_newest(const uw *tab) { return mod_attach(tab, 1); }

/* Empty the slot of an attached table (its image is going away).  The
 * caller frees the image only after this returns: a walk that holds the
 * lock (Mod.fn) finishes first. */
void fpr_mod_detach(const uw *tab) {
  if (!tab) return;
  fpr_lock(&xlock);
  for (int i = 0; i < nxtabs; i++)
    if (xtabs[i] == tab) {
      __atomic_store_n(&xrows[i], 0, __ATOMIC_RELEASE);
      __atomic_store_n(&xtabs[i], (const uw *)0, __ATOMIC_RELEASE);
    }
  fpr_unlock(&xlock);
}

/* table t's rows and their count; 0 for an index that names no table or
 * an emptied slot (the pointer decides: a count read before a detach
 * never walks a table that is gone) */
static const uw *tab_rows(sw t, uw *count) {
  static uw static_rows = (uw)-1; /* the image's own table never changes: a race only recounts it */
  if (t == -1) {
    if (static_rows == (uw)-1) static_rows = count_rows(fpr_modtab);
    *count = static_rows;
    return rows(fpr_modtab);
  }
  if (t < 0 || t >= ntabs()) { *count = 0; return 0; }
  uw n = __atomic_load_n(&__atomic_load_n(&xrows, __ATOMIC_ACQUIRE)[t], __ATOMIC_ACQUIRE);
  const uw *tab = __atomic_load_n(&__atomic_load_n(&xtabs, __ATOMIC_ACQUIRE)[t], __ATOMIC_ACQUIRE);
  *count = tab ? n : 0;
  return tab ? rows(tab) : 0;
}
/* row i of table t, or 0 */
static const uw *row_at(V tv, V iv, const char *who) {
  if (!ISINT(tv) || !ISINT(iv)) fpr_cpanic(who);
  uw n;
  const uw *p = tab_rows(UNTAG(tv), &n);
  sw i = UNTAG(iv);
  return (p && i >= 0 && (uw)i < n) ? p + (uw)i * MOD_ROW : 0;
}
static V empty_str(void) { return (V)fpr_mkstr((const unsigned char *)"", 0); }

/* Mod.plugs () -> the number of attached tables */
static V h_modplugs(V u) { (void)u; return TAG(ntabs()); }
/* Mod.rows t -> the number of rows in table t (0 for no such table) */
static V h_modrows(V tv) {
  if (!ISINT(tv)) fpr_trap("Mod.rows: table not an Int");
  uw n;
  tab_rows(UNTAG(tv), &n);
  return TAG((sw)n);
}
/* a row's module hash, export name and checked interface; "" for no row
 * (and for a row with no checked interface) */
static V h_modrowhash(V t, V i) { const uw *p = row_at(t, i, "Mod.rowHash: indices must be Ints"); return p ? (V)p[0] : empty_str(); }
static V h_modrowname(V t, V i) { const uw *p = row_at(t, i, "Mod.rowName: indices must be Ints"); return p ? (V)p[1] : empty_str(); }
static V h_modrowiface(V t, V i) {
  const uw *p = row_at(t, i, "Mod.rowIface: indices must be Ints");
  return (p && p[3] && !ISINT(p[3]) && TID(p[3]) == T_STR) ? (V)p[3] : empty_str();
}
/* a row's function value and its arity; for no row, 0 -- the placeholder a
 * miss has always carried in `(0, 0)` */
static V h_modrowfn(V t, V i) { const uw *p = row_at(t, i, "Mod.rowFn: indices must be Ints"); return p ? (V)p[2] : TAG(0); }
static V h_modrowarity(V t, V i) {
  const uw *p = row_at(t, i, "Mod.rowArity: indices must be Ints");
  return p ? TAG((sw)((const pap_t *)p[2])->arity) : TAG(0);
}

/* Root source identity from a trusted compiled image. Empty means invalid index. */
static V h_modhashat(V iv) {
  if (!ISINT(iv)) fpr_trap("Mod.hashAt: index not an Int");
  sw i = UNTAG(iv);
  if (i < 0 || i >= ntabs()) return empty_str();
  const uw *tab = __atomic_load_n(&__atomic_load_n(&xtabs, __ATOMIC_ACQUIRE)[i], __ATOMIC_ACQUIRE);
  return tab ? (V)tab[2] : empty_str();
}

/* Mod.fn hash name: the LOUD lookup, for a caller who pinned a hash and
 * considers absence a bug.  It stays here only because `fn` is a keyword,
 * so a prelude structure cannot have a field of that name; Mod.resolve
 * in the prelude is the same search with the miss as data. */
static int str_eq(const str_t *a, const str_t *b) {
  if (a->len != b->len) return 0;
  for (uw i = 0; i < a->len; i++)
    if (a->bytes[i] != b->bytes[i]) return 0;
  return 1;
}
static V h_modfn(V hash, V name) {
  if (ISINT(hash) || TID(hash) != T_STR) fpr_trap("Mod.fn: hash not a String");
  if (ISINT(name) || TID(name) != T_STR) fpr_trap("Mod.fn: name not a String");
  const str_t *h = (const str_t *)hash, *n = (const str_t *)name;
  /* under the registry lock: a detach (and the image's release after it)
   * waits for the walk, which only compares strings */
  fpr_lock(&xlock);
  for (sw t = -1; t < ntabs(); t++) {
    uw c;
    const uw *p = tab_rows(t, &c);
    for (uw i = 0; i < c; i++, p += MOD_ROW)
      if (str_eq((const str_t *)p[0], h) && str_eq((const str_t *)p[1], n)) {
        V f = (V)p[2];
        fpr_unlock(&xlock);
        return f;
      }
  }
  fpr_unlock(&xlock);
  fpr_trap("Mod.fn: no such (hash, name) in the module table");
}

/* Mod.detachLast: pop the NEWEST attachment out of the registry --
 * the refuse path of the live-reload gate.  The plugin image stays
 * mapped (no unload in v1; the sub-slot is spent), but resolution
 * falls back to the previous version, which is the property that
 * matters: a refused swap leaves every binding exactly as it was. */
static V h_moddetachlast(V u) {
  (void)u;
  fpr_confined_refuse("Mod.detachLast (the module registry)");
  fpr_lock(&xlock);
  if (nxtabs > 0) __atomic_store_n(&nxtabs, nxtabs - 1, __ATOMIC_RELEASE);
  fpr_unlock(&xlock);
  return V_UNIT;
}

FPR_FN(fpr_g_Mod_x2efn, h_modfn, 2);
FPR_FN(fpr_g_Mod_x2eplugs, h_modplugs, 1);
FPR_FN(fpr_g_Mod_x2ehashAt, h_modhashat, 1);
FPR_FN(fpr_g_Mod_x2erows, h_modrows, 1);
FPR_FN(fpr_g_Mod_x2erowHash, h_modrowhash, 2);
FPR_FN(fpr_g_Mod_x2erowName, h_modrowname, 2);
FPR_FN(fpr_g_Mod_x2erowIface, h_modrowiface, 2);
FPR_FN(fpr_g_Mod_x2erowFn, h_modrowfn, 2);
FPR_FN(fpr_g_Mod_x2erowArity, h_modrowarity, 2);
FPR_FN(fpr_g_Mod_x2edetachLast, h_moddetachlast, 1);

/* Shared Base policy uses the same implementation without the QOS interface. */
FPR_FN(fpr_g_BaseHost_x2eplugs, h_modplugs, 1);
FPR_FN(fpr_g_BaseHost_x2ehashAt, h_modhashat, 1);
FPR_FN(fpr_g_BaseHost_x2erows, h_modrows, 1);
FPR_FN(fpr_g_BaseHost_x2erowHash, h_modrowhash, 2);
FPR_FN(fpr_g_BaseHost_x2erowName, h_modrowname, 2);
FPR_FN(fpr_g_BaseHost_x2erowIface, h_modrowiface, 2);
FPR_FN(fpr_g_BaseHost_x2erowFn, h_modrowfn, 2);
FPR_FN(fpr_g_BaseHost_x2erowArity, h_modrowarity, 2);
FPR_FN(fpr_g_BaseHost_x2edetachLast, h_moddetachlast, 1);

#ifdef FPR_POSIX_EMBED
void fpr_embed_reset_modules(void) {
  layouts = 0;
  __builtin_memset(&layout_lock, 0, sizeof layout_lock);
#ifdef FPR_COMPACT_CELLS
  __builtin_memset(layout_recent, 0, sizeof layout_recent);
#endif
  fpr_layout_any_raw = 0;
  __builtin_memset(fpr_layout_raw_filter, 0, sizeof fpr_layout_raw_filter);
  xtabs = 0;
  xrows = 0;
  nxtabs = capxtabs = 0;
  __builtin_memset(&xlock, 0, sizeof xlock);
}
#endif
