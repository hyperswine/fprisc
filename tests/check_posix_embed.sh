#!/bin/sh
# Run against a rebuilt local compiler on Apple Silicon.
set -eu
cd "$(dirname "$0")/.."
if [ "$(uname -s)/$(uname -m)" != Darwin/arm64 ]; then
    printf '%s\n' 'SKIP: POSIX embedding requires Apple Silicon'
    exit 0
fi
fpr=${FPR:-./fpr}
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
export XDG_CACHE_HOME=${XDG_CACHE_HOME:-"$work/cache"}

cat > "$work/main.fpr" <<'FPR'
unsafe extbase.
P = use "std/program".
Proc = use "std/proc".
main = case P.args Unit of
    ["exit"] -> P.fail 23 "requested error"
  | ["panic"] -> error "hosted panic"
  | ["spawn"] -> (case Proc.runWithin 2000 ["/bin/echo", "hello"] of
      Ok r -> if r.status == 0 and r.out == "hello\n" and r.err == "" then 7 else 6
    | Err why -> P.fail 5 why)
  | ["timeout"] -> (case Proc.runWithin 50 ["/bin/sh", "-c", "exec 1>&- 2>&-; exec /bin/sleep 2"] of
      Err why -> if why == "timed out after 50 ms" then 7 else 5
    | _ -> 6)
  | ["exec"] -> (case Os.exec ["/bin/false"] of Err _ -> 7 | _ -> 6)
  | _ -> 7.
FPR
cat > "$work/host.c" <<'C'
#include "embed.h"
#include <assert.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

int main(int argc, char **argv) {
    assert(argc == 3);
    const char *mode = argv[1];
    int expected = atoi(argv[2]);
    if (!strcmp(mode, "bad-heap")) assert(setenv("FPR_HEAP_MB", "bad", 1) == 0);
    else assert(unsetenv("FPR_HEAP_MB") == 0);
    assert(signal(SIGPIPE, SIG_DFL) != SIG_ERR);

    assert(fpr_embed_run(0, NULL) == FPR_EMBED_INVALID_ARGUMENT);
    const char *args[] = {argv[0], mode, NULL};
    assert(fpr_embed_run(2, args) == expected);
    assert(fpr_embed_run(2, args) == FPR_EMBED_ALREADY_RUN);
    struct sigaction action;
    assert(sigaction(SIGPIPE, NULL, &action) == 0 && action.sa_handler == SIG_DFL);
    printf("Host survived %s; FP-RISC returned %d and preserved SIGPIPE\n", mode, expected);
}
C

"$fpr" build "$work/main.fpr" --embed -o "$work/libEmbedded.dylib"
cc -I machine/unix "$work/host.c" -L "$work" -lEmbedded -Wl,-rpath,@executable_path -o "$work/host"
"$work/host" normal 7
"$work/host" exit 23
"$work/host" panic 1
"$work/host" spawn 7
"$work/host" timeout 7
"$work/host" exec 7
"$work/host" bad-heap 2
