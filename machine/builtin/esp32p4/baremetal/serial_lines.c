/* Drive a serial adapter's DTR and RTS lines, for the P4 checks in Sol.
 *
 *   serial_lines PORT STEP...
 *
 * Each STEP runs in order: dtr=0, dtr=1, rts=0 or rts=1 changes one line
 * (pyserial's setDTR/setRTS), lines=DR sets both at once (lines=01 is DTR
 * off, RTS on), and ms=N sleeps N milliseconds. Sol's Serial API has no
 * modem-control operation, so check.sol, check_ble.sol, check_flash.sol and
 * flash_bench.sol compile this file with the host cc and run it on the port
 * they hold open: the lines belong to the device, not to one descriptor.
 * Exit status: 0 done, 1 failure, 2 usage. */
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <termios.h>
#include <time.h>
#include <unistd.h>

static int fail(const char *port, const char *what) {
    fprintf(stderr, "serial_lines: %s: %s: %s\n", port, what, strerror(errno));
    return 1;
}

static int usage(const char *step) {
    fprintf(stderr, "serial_lines: bad step '%s'\n"
            "usage: serial_lines PORT {dtr=0|dtr=1|rts=0|rts=1|lines=DR|ms=N}...\n", step);
    return 2;
}

static int bit(char c) {
    return c == '0' ? 0 : c == '1' ? 1 : -1;
}

int main(int argc, char **argv) {
    if (argc < 3) {
        fprintf(stderr, "usage: serial_lines PORT {dtr=0|dtr=1|rts=0|rts=1|lines=DR|ms=N}...\n");
        return 2;
    }
    /* Check every step before touching the port. */
    for (int i = 2; i < argc; i++) {
        const char *s = argv[i];
        if ((!strncmp(s, "dtr=", 4) || !strncmp(s, "rts=", 4)) && bit(s[4]) >= 0 && !s[5]) continue;
        if (!strncmp(s, "lines=", 6) && bit(s[6]) >= 0 && bit(s[7]) >= 0 && !s[8]) continue;
        if (!strncmp(s, "ms=", 3) && s[3]) {
            char *end;
            long ms = strtol(s + 3, &end, 10);
            if (!*end && ms >= 0 && ms <= 60000) continue;
        }
        return usage(s);
    }
    const char *port = argv[1];
    int fd = open(port, O_RDWR | O_NOCTTY | O_NONBLOCK);
    if (fd < 0) return fail(port, "open");
    for (int i = 2; i < argc; i++) {
        const char *s = argv[i];
        if (!strncmp(s, "ms=", 3)) {
            long ms = strtol(s + 3, NULL, 10);
            struct timespec t = { ms / 1000, (ms % 1000) * 1000000L };
            while (nanosleep(&t, &t) < 0 && errno == EINTR) {}
        } else if (!strncmp(s, "lines=", 6)) {
            int bits;
            if (ioctl(fd, TIOCMGET, &bits) < 0) return fail(port, "TIOCMGET");
            bits = (bits & ~(TIOCM_DTR | TIOCM_RTS)) |
                   (bit(s[6]) ? TIOCM_DTR : 0) | (bit(s[7]) ? TIOCM_RTS : 0);
            if (ioctl(fd, TIOCMSET, &bits) < 0) return fail(port, "TIOCMSET");
        } else {
            int line = s[0] == 'd' ? TIOCM_DTR : TIOCM_RTS;
            if (ioctl(fd, bit(s[4]) ? TIOCMBIS : TIOCMBIC, &line) < 0) return fail(port, s);
        }
    }
    close(fd);
    return 0;
}
