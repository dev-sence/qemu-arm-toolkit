/*
 * stub_template.c — LD_PRELOAD stub library template for ARM binary emulation
 *
 * This template provides a framework for intercepting system calls and library
 * functions from an ARM32 binary running on aarch64 QEMU. Customize the
 * function overrides and stubs for your target application.
 *
 * Compile (inside armhf Alpine chroot):
 *   CC1DIR=$(dirname $(find /usr -name cc1))
 *   gcc -B"$CC1DIR" -fPIC -c -o stub.o stub.c
 *   ld -shared -o libstub.so stub.o /path/to/target/libc.so.6
 */

#define _GNU_SOURCE
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <fcntl.h>
#include <signal.h>
#include <sys/mman.h>
#include <sys/ioctl.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/syscall.h>
#include <errno.h>
#include <stdarg.h>

/* ===== Logging ===== */
static char _logbuf[512];
#define STUB_LOG(fmt, ...) do { \
    snprintf(_logbuf, sizeof(_logbuf), "[STUB] " fmt "\n", ##__VA_ARGS__); \
    write(STDERR_FILENO, _logbuf, strlen(_logbuf)); \
} while(0)

/* ===== ARM32 raw SVC syscall ===== */
/* Bypasses glibc syscall() to avoid recursion when overriding it */
static inline long raw_svc(long nr, long a0, long a1, long a2,
                           long a3, long a4, long a5) {
    register long r0 __asm__("r0") = a0;
    register long r1 __asm__("r1") = a1;
    register long r2 __asm__("r2") = a2;
    register long r3 __asm__("r3") = a3;
    register long r4 __asm__("r4") = a4;
    register long r5 __asm__("r5") = a5;
    register long r7 __asm__("r7") = nr;
    __asm__ __volatile__(
        "svc 0"
        : "=r"(r0)
        : "0"(r0), "r"(r1), "r"(r2), "r"(r3), "r"(r4), "r"(r5), "r"(r7)
        : "memory"
    );
    if (r0 > -4096UL) {
        errno = -r0;
        return -1;
    }
    return r0;
}

/* ===== Signal handler ===== */
/* Catches SIGSEGV/SIGILL/SIGBUS and attempts recovery by skipping
 * the faulting instruction. Useful for binaries that intentionally
 * crash (e.g., assertion handlers that dereference NULL). */

/* ARM ucontext structure for signal handler */
struct arm_sigcontext {
    unsigned long trap_no, error_code, oldmask;
    unsigned long arm_r0, arm_r1, arm_r2, arm_r3;
    unsigned long arm_r4, arm_r5, arm_r6, arm_r7;
    unsigned long arm_r8, arm_r9, arm_r10, arm_fp;
    unsigned long arm_ip, arm_sp, arm_lr, arm_pc;
    unsigned long arm_cpsr, fault_address;
};

struct arm_ucontext {
    unsigned long uc_flags;
    void *uc_link;
    unsigned long ss_sp, ss_flags, ss_size;
    struct arm_sigcontext uc_mcontext;
};

static int g_fault_count = 0;

static void fault_handler(int sig, siginfo_t *info, void *ucontext) {
    struct arm_ucontext *uc = (struct arm_ucontext *)ucontext;
    g_fault_count++;

    unsigned long pc = uc->uc_mcontext.arm_pc;
    unsigned long lr = uc->uc_mcontext.arm_lr;

    if (g_fault_count <= 50) {
        const char *signame = (sig == SIGSEGV) ? "SIGSEGV" :
                              (sig == SIGILL)  ? "SIGILL"  :
                              (sig == SIGBUS)  ? "SIGBUS"  : "SIG??";
        STUB_LOG("%s #%d PC=0x%lx LR=0x%lx addr=%p",
                 signame, g_fault_count, pc, lr, info->si_addr);
    }

    if (g_fault_count > 100000) {
        STUB_LOG("Too many faults, giving up");
        _exit(99);
    }

    /* Skip the faulting instruction */
    int thumb = (uc->uc_mcontext.arm_cpsr & 0x20) != 0;
    uc->uc_mcontext.arm_pc += thumb ? 2 : 4;
}

/* ===== Device interception template ===== */
/* Override open() to intercept access to specific device files */

/* TODO: Set your target device path */
static const char *TARGET_DEVICE = "/dev/YOUR_DEVICE";
static int g_device_fd = -1;
#define FAKE_DEVICE_FD 777

static int is_target_device(const char *path) {
    return path && strcmp(path, TARGET_DEVICE) == 0;
}

int open(const char *path, int flags, ...) {
    if (is_target_device(path)) {
        g_device_fd = FAKE_DEVICE_FD;
        STUB_LOG("open(%s) => fake fd %d", path, g_device_fd);
        return g_device_fd;
    }
    if (flags & 0100) { /* O_CREAT */
        va_list ap;
        va_start(ap, flags);
        int mode = va_arg(ap, int);
        va_end(ap);
        return raw_svc(__NR_open, (long)path, flags, mode, 0, 0, 0);
    }
    return raw_svc(__NR_open, (long)path, flags, 0, 0, 0, 0);
}

int close(int fd) {
    if (fd == FAKE_DEVICE_FD) {
        STUB_LOG("close(fake_device) => suppressed");
        return 0;
    }
    return raw_svc(__NR_close, fd, 0, 0, 0, 0, 0);
}

int ioctl(int fd, int request, ...) {
    va_list ap;
    va_start(ap, request);
    void *arg = va_arg(ap, void *);
    va_end(ap);
    if (fd == FAKE_DEVICE_FD) {
        STUB_LOG("ioctl(device, 0x%x, %p) => 0", (unsigned)request, arg);
        /* TODO: Handle device-specific ioctls here */
        return 0;
    }
    return raw_svc(__NR_ioctl, fd, request, (long)arg, 0, 0, 0);
}

/* ===== Override signal() ===== */
/* Prevent the target binary from resetting our fault handlers */
typedef void (*sighandler_t)(int);
sighandler_t signal(int signum, sighandler_t handler) {
    if (signum == SIGSEGV || signum == SIGILL || signum == SIGBUS) {
        return SIG_DFL; /* block reset, keep our handler */
    }
    struct sigaction sa, old;
    memset(&sa, 0, sizeof(sa));
    sa.sa_handler = handler;
    sigemptyset(&sa.sa_mask);
    if (sigaction(signum, &sa, &old) < 0) return (sighandler_t)-1;
    return old.sa_handler;
}

/* ===== Constructor ===== */
/* Runs when the library is loaded via LD_PRELOAD */
__attribute__((constructor))
static void stub_init(void) {
    const char msg[] = "[STUB] Library loaded via LD_PRELOAD\n";
    write(STDERR_FILENO, msg, sizeof(msg) - 1);

    /* Install fault handlers */
    struct sigaction sa;
    memset(&sa, 0, sizeof(sa));
    sa.sa_sigaction = fault_handler;
    sa.sa_flags = SA_SIGINFO | SA_NODEFER;
    sigemptyset(&sa.sa_mask);
    sigaction(SIGSEGV, &sa, NULL);
    sigaction(SIGILL, &sa, NULL);
    sigaction(SIGBUS, &sa, NULL);
    STUB_LOG("Fault handlers installed");
}
