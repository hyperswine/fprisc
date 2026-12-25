/* Intent: decides the schedule of a run from its number, so that a run can be had
 * again. Compiled into native.fpr with -DFPR_SCHED_PROBE (runtime/sched_probe.h);
 * without that flag the runtime schedules by itself and `begin` does nothing.
 *
 * On one hart everything that a schedule is made of is decided here: who runs next,
 * for how long, and what the clock says, which is a number that only goes on when
 * somebody reads it or when nobody can run. The same number and program then give
 * the same run, and `trace` is a digest of what was decided, to tell. With more
 * harts they race each other, and no run comes twice: here it is decided on which hart
 * an actor starts, and where one waits a moment for another to come across it. The clock
 * is the real one, but goes faster, so that a deadline is a short wait. */
#include "fpr.h"
#include "sched_probe.h"

#ifdef FPR_SCHED_PROBE
static uw run;                     /* the number of this run, from 1 */
static uint64_t trace;
static uw first;                   /* actors from here on belong to this run */
static uw highest;                 /* the last actor that has run */
/* how this run goes: the longest slice, for how many turns an actor keeps its rank
 * (0: no ranks, the runtime chooses), the longest step of the clock, and how often
 * in 4 an actor may be handed the hart directly */
static uw slice = 100000, reign, step = 1, handoffs = 4;
static uint64_t now = 10000000, alarm;
#define FASTER 20

/* a hart's own draws: seeded again when a run begins */
static _Thread_local struct { uint64_t state; uw run, turns, went; } mine;
static uint64_t mixed(uint64_t z) { /* splitmix64 */
  z = (z ^ (z >> 30)) * 0xbf58476d1ce4e5b9ull;
  z = (z ^ (z >> 27)) * 0x94d049bb133111ebull;
  return z ^ (z >> 31);
}
static uint64_t draw(void) {
  uw r = __atomic_load_n(&run, __ATOMIC_ACQUIRE);
  if (mine.run != r) { mine.run = r; mine.state = mixed((uint64_t)r * 64 + fpr_hart()->id); mine.turns = mine.went = 0; }
  return mixed(mine.state += 0x9e3779b97f4a7c15ull);
}
static int alone(void) { return fpr_live_harts == 1; }
static void note(uint64_t what) { if (alone()) trace = mixed(trace ^ what); }
/* the same actor has the same name however many ran before this run */
static uw name(uw actor) { return actor < first ? ~actor : actor - first; }

/* up to some ten microseconds, mostly much less */
static void pause(void) {
  uint64_t z = draw();
  if (z & 3) return;
  for (volatile uw left = (uw)1 << (z >> 8) % 14; left; left--) {}
}
void fpr_sched_probe(unsigned event, uw hart, uw actor) {
  (void)hart;
  if (event == FPR_SCHED_RACE && !alone()) pause();
  if (event != FPR_SCHED_DISPATCH) return;
  if (alone() && actor > highest) highest = actor;
  if (draw() % 4 >= handoffs) fpr_hart()->direct_run = ~(uw)0 >> 1;
  mine.turns++;
  note(name(actor));
}
/* An actor starts where its parent runs, and moves only when that hart has too much to
 * do: a few actors would never race. */
uw fpr_sched_home(uw hart) {
  if (alone()) return hart;
  uint64_t z = draw();
  return z & 1 ? hart : (uw)(z >> 8) % fpr_live_harts;
}
sw fpr_sched_slice(uw hart, sw usual) {
  (void)hart; (void)usual;
  sw ticks = 1 + (sw)(draw() % slice);
  note((uint64_t)ticks);
  return ticks;
}
/* Somebody who waits for room in a mailbox asks again and again. When nobody will make
 * room, the run would never end: so, in thousands of turns, how long no script has gone
 * on. First it is the runtime's own choice who runs, which is fair, so that everybody
 * who can go on does; after that the clock goes faster and faster, until the run's time
 * is over. */
static uw idle(void) { return (mine.turns - mine.went) / 1000; }
uw fpr_sched_rank(uw hart, uw actor) {
  (void)hart;
  uint64_t age = draw();
  if (!reign || idle() >= 10) return 0;
  return (uw)mixed(mixed((uint64_t)run + mine.turns / reign) ^ (reign == 1 ? age : name(actor))) | 1;
}
/* It always moves on, for a wait may do nothing but look at it. */
uint64_t fpr_sched_mtime(void) {
  if (!alone()) return hal_mtime() * FASTER;
  uw late = idle();
  uint64_t most = late < 20 ? step : step + ((uint64_t)1 << (late < 54 ? late - 20 : 34));
  return now += 1 + draw() % most;
}
void hal_timer_arm(uw hart, uint64_t delta);
void hal_wfi(void);
void fpr_sched_timer_arm(uw hart, uint64_t delta) {
  if (alone()) alarm = now + delta; else hal_timer_arm(hart, delta / FASTER + 1);
}
void fpr_sched_wfi(void) {
  if (!alone()) hal_wfi();
  else if (alarm > now) now = alarm;
}
#endif

static V begin(V number) {
#ifdef FPR_SCHED_PROBE
  static const uw slices[] = {2, 10, 60, 400, 3000, 100000}, reigns[] = {0, 1, 4, 20, 100, 1000};
  static const uw steps[] = {1, 30, 2000, 20000, 60000, 200000, 1000000}, often[] = {0, 2, 4};
  uw n = (uw)UNTAG(number);
  uint64_t z = mixed((uint64_t)n + 1);
  slice = slices[z % 6];
  reign = reigns[(z >> 8) % 6];
  step = steps[(z >> 16) % 7];
  handoffs = often[(z >> 24) % 3];
  first = highest + 1;
  trace = 0;
  fpr_hart()->lcg = (uint32_t)(z >> 32);
  fpr_hart()->handoff_run = 0;
  __atomic_store_n(&run, n + 1, __ATOMIC_RELEASE);
#else
  (void)number;
#endif
  return V_UNIT;
}
static V going(V unit) {
#ifdef FPR_SCHED_PROBE
  mine.went = mine.turns;
#endif
  return unit;
}
static V digest(V unit) {
  (void)unit;
#ifdef FPR_SCHED_PROBE
  return TAG((sw)(trace >> 3 & 0x3fffffff));
#else
  return TAG(0);
#endif
}
static V is_alone(V unit) {
  (void)unit;
#ifdef FPR_SCHED_PROBE
  return TAG(alone());
#else
  return TAG(0);
#endif
}
FPR_FN(fpr_g_Schedule_x2ealone, is_alone, 1);
FPR_FN(fpr_g_Schedule_x2ebegin, begin, 1);
FPR_FN(fpr_g_Schedule_x2egoing, going, 1);
FPR_FN(fpr_g_Schedule_x2etrace, digest, 1);
