/* libhudshim.so - keeps the built-in navigation's own cluster/HUD frames off the micom UART while
 * CarPlay directions are on the cluster/HUD (iap2bt src/hud.rs).
 *
 * The built-in nav hands its cluster frames to micommanager (D-Bus NavigationTxMessageRequest),
 * which writes them to /dev/ttyS1 in the micom's framing; iap2bt writes CarPlay's frames to the same
 * UART itself. While the nav is idle it still sends "no guidance" (0x4CC 08 ..., 0x4E8 ff ff ff ..)
 * on every heading change, and whatever reached the cluster last is drawn: the CarPlay arrow blinks.
 *
 * micommanager_userspace imports write() and loads libdlt.so.2 before libpthread, so this library,
 * bind-mounted over libdlt.so.2.17.0 just while micommanager restarts, interposes write(). It
 * carries none of libdlt itself: it needs a copy of the genuine file by absolute path (the same
 * trick as libcpaac.so), which provides every dlt_* symbol. In micommanager only, a write to the
 * micom UART is split into frames (AA <cat> <op> <n> <n bytes> <xor>); while iap2bt keeps the flag
 * file fresh (touched every second while it guides), frames for the nav's own CAN ids are left
 * out. Anything that does not parse as whole frames is written untouched. In every other process
 * that loads it during that window it only passes write() on.
 * Log: /rw_data/om/hud-shim.log (the first UART writes in hex, then what was left out). */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <sys/sysmacros.h>
#include <time.h>
#include <unistd.h>

#ifndef SHIM_FLAG
#define SHIM_FLAG "/run/om_hud_own"
#endif
#ifndef SHIM_OFF
#define SHIM_OFF "/run/iap2bt/hudshim.off"
#endif
#ifndef SHIM_LOG
#define SHIM_LOG "/run/iap2bt/hud-shim.log"
#endif
#ifndef SHIM_TTY
#define SHIM_TTY "/dev/ttyS1"
#endif
#define FRESH_S 3      /* the flag counts while touched within this many seconds */
#define SHOW_WRITES 40 /* UART writes logged in hex after loading */
#define LOG_MAX (256u * 1024u)
#define MAX_BUF 4096

#define EXPORT __attribute__((visibility("default")))

typedef ssize_t (*write_fn)(int, const void *, size_t);
static write_fn real_write;
static int active;
static dev_t tty_rdev;
static int logfd = -1;
static unsigned shown, unparsed, owned_now;
static unsigned long dropped, passed;
static time_t last_summary;

/* 3gen (IONIQ 5/6, EV6): 0x4CC/0x4E8/0x63E/0x640/0x641/0x642 + TP 0x6E7/0x680/0x681
 * 2D classic (Inster):   0x115/0x123/0x1E7/0x1E8             + TP 0x49B/0x4E1/0x4CF
 * Note: 0x4E8 is NOT in NAV_TP because on 2D it carries radio text TP. */
static const uint16_t NAV_CAN[] = {
    0x4CC, 0x4E8, 0x63E, 0x640, 0x641, 0x642,
    0x115, 0x123, 0x1E7, 0x1E8,
};
static const uint16_t NAV_TP[] = {
    0x6E7, 0x680, 0x681,
    0x49B, 0x4E1, 0x4CF,
};

/* stat/fstat as system calls: the unit's glibc 2.25 exports only __xstat/__fxstat (its stat() is
 * an inline wrapper in libc_nonshared.a); on x86-64 the kernel's struct stat is glibc's */
static int st_path(const char *p, struct stat *st) { return (int)syscall(SYS_stat, p, st); }
static int st_fd(int fd, struct stat *st) { return (int)syscall(SYS_fstat, fd, st); }

static ssize_t raw_write(int fd, const void *b, size_t n) {
    write_fn fn = __atomic_load_n(&real_write, __ATOMIC_ACQUIRE);
    if (!fn) {
        fn = (write_fn)dlsym(RTLD_NEXT, "write");
        if (fn)
            __atomic_store_n(&real_write, fn, __ATOMIC_RELEASE);
    }
    if (fn)
        return fn(fd, b, n);
    return syscall(SYS_write, fd, b, n);
}

static void lg(const char *fmt, ...) {
    if (logfd < 0)
        return;
    off_t sz = lseek(logfd, 0, SEEK_END);
    if (sz >= (off_t)LOG_MAX)
        return;
    char b[600];
    struct timespec ts;
    clock_gettime(CLOCK_REALTIME, &ts);
    struct tm tm;
    localtime_r(&ts.tv_sec, &tm);
    int n = snprintf(b, sizeof b, "[%02d:%02d:%02d] ", tm.tm_hour, tm.tm_min, tm.tm_sec);
    va_list ap;
    va_start(ap, fmt);
    n += vsnprintf(b + n, sizeof b - n - 1, fmt, ap);
    va_end(ap);
    if (n > (int)sizeof b - 2)
        n = sizeof b - 2;
    b[n++] = '\n';
    syscall(SYS_write, logfd, b, n);
}

static void hexlog(const char *what, const uint8_t *b, size_t n) {
    char h[3 * 64 + 8];
    size_t m = n < 64 ? n : 64, k = 0;
    for (size_t i = 0; i < m; i++)
        k += snprintf(h + k, sizeof h - k, "%02x ", b[i]);
    lg("%s %zu bytes: %s%s", what, n, h, n > m ? "..." : "");
}

__attribute__((constructor)) static void init(void) {
    char exe[256];
    ssize_t n = readlink("/proc/self/exe", exe, sizeof exe - 1);
    if (n <= 0)
        return;
    exe[n] = 0;
    const char *base = strrchr(exe, '/');
    if (!base || strcmp(base + 1, "micommanager_userspace") != 0)
        return;
    struct stat st;
    logfd = open(SHIM_LOG, O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC, 0644);
    if (st_path(SHIM_TTY, &st) != 0 || !S_ISCHR(st.st_mode)) {
        lg("loaded into pid %d but %s is not there - passing everything on", getpid(), SHIM_TTY);
        return;
    }
    tty_rdev = st.st_rdev;
    active = 1;
    lg("loaded into micommanager_userspace pid %d: %s (%u:%u); nav frames are left out while %s is fresh",
       getpid(), SHIM_TTY, major(tty_rdev), minor(tty_rdev), SHIM_FLAG);
}

/* iap2bt guides right now */
static int owned(void) {
    struct stat st;
    if (st_path(SHIM_OFF, &st) == 0)
        return 0;
    if (st_path(SHIM_FLAG, &st) != 0)
        return 0;
    time_t now = time(NULL);
    return now - st.st_mtime <= FRESH_S && st.st_mtime - now <= FRESH_S;
}

static int listed(uint16_t id, const uint16_t *ids, size_t n) {
    for (size_t i = 0; i < n; i++)
        if (ids[i] == id)
            return 1;
    return 0;
}

/* the nav's own cluster frame (CAN or the micom's ISO-TP text) */
static int nav_frame(const uint8_t *f, size_t len) {
    if (len < 7 || f[1] != 0x04)
        return 0;
    uint16_t id = (uint16_t)(f[4] << 8 | f[5]);
    if (f[2] == 0x00)
        return listed(id, NAV_CAN, sizeof NAV_CAN / sizeof *NAV_CAN);
    if (f[2] == 0x03)
        return listed(id, NAV_TP, sizeof NAV_TP / sizeof *NAV_TP);
    return 0;
}

/* whole frames AA <cat> <op> <n> <n bytes> <xor of all before>: their count, 0 if b is not that */
static size_t frames(const uint8_t *b, size_t n, size_t *ends, size_t max) {
    size_t i = 0, k = 0;
    while (i < n) {
        if (k == max || n - i < 5 || b[i] != 0xAA)
            return 0;
        size_t len = (size_t)b[i + 3] + 5;
        if (len > n - i)
            return 0;
        uint8_t x = 0;
        for (size_t j = i; j < i + len - 1; j++)
            x ^= b[j];
        if (x != b[i + len - 1])
            return 0;
        i += len;
        ends[k++] = i;
    }
    return k;
}

static ssize_t write_all(int fd, const uint8_t *b, size_t n) {
    size_t done = 0;
    while (done < n) {
        ssize_t w = raw_write(fd, b + done, n - done);
        if (w < 0 && errno == EINTR)
            continue;
        if (w <= 0)
            return -1;
        done += (size_t)w;
    }
    return 0;
}

/* the filter itself, also used by the desk test: returns the bytes to write in out (*out_n) */
EXPORT int hudshim_filter(const uint8_t *b, size_t n, int own, uint8_t *out, size_t *out_n) {
    size_t ends[MAX_BUF / 5];
    size_t k = n <= MAX_BUF ? frames(b, n, ends, sizeof ends / sizeof *ends) : 0;
    if (!k)
        return -1;
    size_t start = 0, o = 0;
    int left_out = 0;
    for (size_t i = 0; i < k; i++) {
        size_t len = ends[i] - start;
        if (own && nav_frame(b + start, len)) {
            left_out++;
        } else {
            memcpy(out + o, b + start, len);
            o += len;
        }
        start = ends[i];
    }
    *out_n = o;
    return left_out;
}

EXPORT ssize_t write(int fd, const void *buf, size_t n) {
    const uint8_t *b = buf;
    if (!active || n < 5)
        return raw_write(fd, buf, n);
    struct stat st;
    if (st_fd(fd, &st) != 0 || !S_ISCHR(st.st_mode) || st.st_rdev != tty_rdev)
        return raw_write(fd, buf, n);
    if (__atomic_load_n(&shown, __ATOMIC_RELAXED) < SHOW_WRITES &&
        __atomic_fetch_add(&shown, 1u, __ATOMIC_RELAXED) < SHOW_WRITES)
        hexlog("uart write", b, n);
    uint8_t out[MAX_BUF];
    size_t out_n = 0;
    int left_out = hudshim_filter(b, n, 0, out, &out_n);
    if (left_out < 0) {
        if (__atomic_load_n(&unparsed, __ATOMIC_RELAXED) < 10 &&
            __atomic_fetch_add(&unparsed, 1u, __ATOMIC_RELAXED) < 10)
            hexlog("not whole micom frames, written as is:", b, n);
        return raw_write(fd, buf, n);
    }
    /* any nav frame at all? only then look at the flag */
    size_t ends[MAX_BUF / 5], k = frames(b, n, ends, sizeof ends / sizeof *ends), start = 0;
    const uint8_t *first_nav = NULL;
    for (size_t i = 0; i < k; start = ends[i++]) {
        if (nav_frame(b + start, ends[i] - start)) {
            first_nav = b + start;
            break;
        }
    }
    if (!first_nav)
        return raw_write(fd, buf, n);
    int own = owned();
    unsigned prev_own = __atomic_exchange_n(&owned_now, (unsigned)own, __ATOMIC_ACQ_REL);
    if (own != (int)prev_own) {
        lg(own ? "CarPlay guides: the built-in nav's cluster frames are left out"
               : "CarPlay stopped guiding: the built-in nav's cluster frames go through again");
    }
    if (!own) {
        __atomic_add_fetch(&passed, 1ul, __ATOMIC_RELAXED);
        return raw_write(fd, buf, n);
    }
    left_out = hudshim_filter(b, n, 1, out, &out_n);
    if (__atomic_fetch_add(&dropped, 1ul, __ATOMIC_RELAXED) < 20)
        lg("left out %d nav frame(s) of 0x%02x%02x (%zu bytes written of %zu)",
           left_out, first_nav[4], first_nav[5], out_n, n);
    time_t now = time(NULL);
    time_t prev_sum = __atomic_load_n(&last_summary, __ATOMIC_RELAXED);
    if (now - prev_sum >= 60 &&
        __atomic_compare_exchange_n(&last_summary, &prev_sum, now, 0, __ATOMIC_ACQ_REL, __ATOMIC_RELAXED)) {
        unsigned long d_total = __atomic_load_n(&dropped, __ATOMIC_RELAXED);
        unsigned long p_total = __atomic_load_n(&passed, __ATOMIC_RELAXED);
        lg("%lu nav write(s) left out so far, %lu passed while CarPlay was not guiding", d_total, p_total);
    }
    if (out_n && write_all(fd, out, out_n) < 0)
        return -1;
    return (ssize_t)n;
}
