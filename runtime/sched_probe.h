/* Optional scheduler qualification hooks. Include after fpr.h.
 * Ordinary builds have no calls, state, clocks or extra branches. A probe
 * build supplies fpr_sched_probe; the observer must not allocate, block or
 * call back into the actor runtime. This is diagnostic, not a time bound. */
#ifndef FPR_SCHED_PROBE_H
#define FPR_SCHED_PROBE_H
/* RACE: this hart is where another may meet it, a few instructions wide: about to
 * block, to wake or stop somebody, to take an actor up or let it go. An observer
 * may take its time here, so that they do meet. */
enum { FPR_SCHED_DISPATCH = 1, FPR_SCHED_RETURN = 2, FPR_SCHED_FUEL = 3, FPR_SCHED_RACE = 4 };
#ifdef FPR_SCHED_PROBE
void fpr_sched_probe(unsigned event, uw hart, uw actor);
/* A probe may also decide what a schedule is made of, and so repeat one exactly
 * on one hart (tests/assurance/actors/schedule.c). actors.c holds the runtime's
 * own answers, which stand for every name the probe leaves out. */
sw fpr_sched_slice(uw hart, sw usual);   /* the ticks of the time slice that begins */
uw fpr_sched_rank(uw hart, uw actor);    /* the ready actor of the highest rank runs next; all 0: the scheduler chooses */
uw fpr_sched_home(uw hart);              /* where an actor starts that nobody has pinned: `hart` is its parent's */
uint64_t fpr_sched_mtime(void);          /* the runtime's clock, its alarm and its sleep */
void fpr_sched_timer_arm(uw hart, uint64_t delta);
void fpr_sched_wfi(void);
#define FPR_SCHED_EVENT(event, hart, actor) fpr_sched_probe(event, hart, actor)
#define FPR_SCHED_SLICE(hart, usual) fpr_sched_slice(hart, usual)
#define FPR_SCHED_RANK(hart, actor) fpr_sched_rank(hart, actor)
#define FPR_SCHED_HOME(hart) fpr_sched_home(hart)
#define FPR_SCHED_RANKED 1
#else
#define FPR_SCHED_EVENT(event, hart, actor) ((void)0)
#define FPR_SCHED_SLICE(hart, usual) (usual)
#define FPR_SCHED_RANK(hart, actor) ((uw)0)
#define FPR_SCHED_HOME(hart) (hart)
#define FPR_SCHED_RANKED 0
#endif
#endif
