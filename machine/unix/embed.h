#ifndef FPR_POSIX_EMBED_H
#define FPR_POSIX_EMBED_H

#ifdef __cplusplus
extern "C" {
#endif

enum { FPR_EMBED_INVALID_ARGUMENT = -1, FPR_EMBED_ALREADY_RUN = -2 };

/* Run the linked Base/ExtBase program once on the calling thread.
 * The host should dedicate a worker thread. The program's normal Int result
 * or explicit POSIX exit is returned as 0..255. argv is borrowed until
 * return and includes argv[0]. Keep the library loaded for the process's
 * lifetime. Use host-provided effects for process-global facilities. */
int fpr_embed_run(int argc, const char *const *argv);

#ifdef __cplusplus
}
#endif
#endif
