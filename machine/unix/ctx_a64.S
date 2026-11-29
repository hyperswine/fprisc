/* ctx_a64.S — fpr_ctx_switch for AArch64 AAPCS64.  x0=save x1=load.
 * Layout: 0 = resume pc, 1 = sp, 4..11 = x19..x26, 14 = x29 (slots 12
 * and 13 are padding); d8-d15 in slots 16..23.  AAPCS64 makes them callee-saved,
 * and clang uses them for INTEGER values too: QOS apps once kept a 16-word
 * integer-only context, and a7f4fd6's a_spawn_inbox lost its result header
 * (clang held the constant in d8 across a park; the actor resumed on another
 * hart with that hart's d8).  So every context saves them, QOS apps included
 * (docs/2026-11-06-QOSAPP-A64-FP-CONTEXT.md).
 *
 * x28 is DELIBERATELY NOT in the frame: under the QOS-app
 * convention x28 is the hosted world's tp -- the hart pointer, set
 * once per hart thread by fpr_set_tp and never a per-context value.
 * Not saving it is what makes it survive actor switches AND cross-
 * hart migration with the current hart's value, exactly the way tp
 * behaves on bare metal.  (Generated code never allocates x28 -- the
 * IR map is x19..x27 + x29 -- and ALL C that runs on an actor's stack must be
 * compiled with -ffixed-x28: QOS apps, QOS Portable's host, and posix builds
 * (compiler/Build.hs, the Makefile's posix target).  A posix build without it
 * crashed under load: the compiler kept a global's address in x28 across a
 * spawn that waited on the memory actor.) */
#ifdef __APPLE__
#define SYM(x) _##x
#else
#define SYM(x) x
#endif
    .text
    .balign 16
    .globl SYM(fpr_ctx_switch)
SYM(fpr_ctx_switch):
    mov x9, sp
    str x30, [x0, #0]          // resume pc: our return address
    str x9,  [x0, #8]
    stp x19, x20, [x0, #32]
    stp x21, x22, [x0, #48]
    stp x23, x24, [x0, #64]
    stp x25, x26, [x0, #80]
    // slot 12 (#96) is unused: x27 is the hart thread's fuel counter and x28
    // its hart register, neither a per-context value
    str x29, [x0, #112]
#ifndef FPR_CTX_A64_BENCH_INTEGER /* tools/bench-a64-context.py only: no build selects it */
    stp d8, d9, [x0, #128]
    stp d10, d11, [x0, #144]
    stp d12, d13, [x0, #160]
    stp d14, d15, [x0, #176]
#endif

    ldr x9,  [x1, #8]
    mov sp, x9
    ldp x19, x20, [x1, #32]
    ldp x21, x22, [x1, #48]
    ldp x23, x24, [x1, #64]
    ldp x25, x26, [x1, #80]
    ldr x29, [x1, #112]
#ifndef FPR_CTX_A64_BENCH_INTEGER /* tools/bench-a64-context.py only: no build selects it */
    ldp d8, d9, [x1, #128]
    ldp d10, d11, [x1, #144]
    ldp d12, d13, [x1, #160]
    ldp d14, d15, [x1, #176]
#endif
    ldr x30, [x1, #0]
    ret

#ifdef FPR_POSIX_EMBED
/* From the host ABI, x27 and x28 are callee-saved. FP-RISC uses them
 * for fuel and the hart pointer, including on abnormal POSIX return. */
    .p2align 2
    .globl SYM(fpr_embed_run)
SYM(fpr_embed_run):
    stp x29, x30, [sp, #-32]!
    mov x29, sp
    stp x27, x28, [sp, #16]
    bl SYM(fpr_embed_run_worker)
    ldp x27, x28, [sp, #16]
    ldp x29, x30, [sp], #32
    ret
#endif
