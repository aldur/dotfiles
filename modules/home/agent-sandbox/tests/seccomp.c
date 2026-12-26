/* Harmless policy probes: no real terminal or keyring is ever accessed. */
#include <errno.h>
#include <linux/ioprio.h>
#include <seccomp.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/resource.h>
#include <sys/syscall.h>
#include <unistd.h>

int main(int argc, char **argv) {
    /* The builder can already return EPERM. Give ioctl(-1) a distinct
     * error so that only the inner filter can produce the expected EPERM. */
    if (argc == 2 && strcmp(argv[1], "fixture") == 0) {
        scmp_filter_ctx ctx = seccomp_init(SCMP_ACT_ALLOW);
        if (!ctx || seccomp_rule_add(ctx, SCMP_ACT_ERRNO(EACCES), SCMP_SYS(ioctl), 1,
                                    SCMP_A0_64(SCMP_CMP_MASKED_EQ, UINT32_MAX, UINT32_MAX)) < 0 ||
            seccomp_export_bpf(ctx, STDOUT_FILENO) < 0)
            return 1;
        seccomp_release(ctx);
        return 0;
    }
    int expected = argc == 2 && strcmp(argv[1], "baseline") == 0 ? EACCES : EPERM;
    const unsigned long requests[] = {
        TIOCSTI, TIOCLINUX, TIOCSPGRP,
#if UINTPTR_MAX > UINT32_MAX
        (1UL << 32) | TIOCSTI, (1UL << 32) | TIOCLINUX,
        (1UL << 32) | TIOCSPGRP,
#endif
    };
    for (size_t i = 0; i < sizeof(requests) / sizeof(requests[0]); i++) {
        errno = 0;
        long result = syscall(SYS_ioctl, -1, requests[i], NULL);
        if (result != -1 || errno != expected) {
            fprintf(stderr, "ioctl policy: expected %s, got %s\n",
                    strerror(expected), strerror(errno));
            return 1;
        }
    }
    if (expected == EPERM) {
        /* Syd reports unavailable system calls before the outer filter. */
        int blocked = argc == 2 && strcmp(argv[1], "syd") == 0 ? ENOSYS : EPERM;
        errno = 0;
        if (syscall(SYS_kill, 0, 0) != -1 || errno != EPERM) {
            fputs("inherited process-group signals must return EPERM\n", stderr);
            return 1;
        }
        errno = 0;
        if (syscall(SYS_setpriority, PRIO_PGRP, 0, 0) != -1 || errno != blocked) {
            fputs("unexpected process-group priority result\n", stderr);
            return 1;
        }
        errno = 0;
        if (syscall(SYS_ioprio_set, IOPRIO_WHO_PGRP, 0, 0) != -1 || errno != blocked) {
            fputs("unexpected process-group I/O priority result\n", stderr);
            return 1;
        }
        errno = 0;
        if (syscall(SYS_keyctl, -1, 0, 0, 0, 0) != -1 || errno != blocked) {
            fputs("unexpected keyring result\n", stderr);
            return 1;
        }
    }
    return 0;
}
