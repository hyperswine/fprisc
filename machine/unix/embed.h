#ifndef FPR_POSIX_EMBED_H
#define FPR_POSIX_EMBED_H

#ifdef __cplusplus
extern "C" {
#endif

enum {
    FPR_EMBED_INVALID_ARGUMENT = -1,
    FPR_EMBED_ALREADY_RUN = -2,
    FPR_EMBED_TEARDOWN_FAILED = -3
};

#define FPR_EMBED_RESTARTABLE 1

/* Run a single-hart Base/ExtBase session on the calling thread. The host
 * keeps the library loaded and argv borrowed until return. A normal return
 * permits another session after successful teardown. Concurrent calls and
 * calls after an abrupt exit or failed teardown return ALREADY_RUN. */
int fpr_embed_run(int argc, const char *const *argv);

#ifdef __cplusplus
}
#endif
#endif
