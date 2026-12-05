// hibefilog: disk-independent log sink for hibernate tests (iter38).
// Locked in RAM; reads /dev/kmsg from "now", keeps lines that match a keyword
// list, and writes them in ~900-byte chunks to EFI variables HibLogNNN-<GUID>.
// After a hibernate resume is detected (CLOCK_REALTIME jumps against
// CLOCK_MONOTONIC) it also records NVMe/GPU sysfs state at a few time points.
// Needs no disk I/O after start. Read back + delete with hibefilog-read.sh.
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <time.h>
#include <unistd.h>

#define GUID "5b1c0de5-4849-424c-4f47-000000000038"
#define VARDIR "/sys/firmware/efi/efivars/"
#define CHUNK 900
#define MAXVARS 44

static const char *keys[] = { "surface-hib", "cold-init", "NVRM", "nvme", "Xid", "Oops",
    "Unable to handle", "BUG", "arm-smmu", "PM: ", "hibernat", "pcieport", "AER",
    "nvidia", "ITS", "blk_", "I/O error", "Call trace", "pc :", "lr :", "watchdog", "xhci", NULL };
static const char *deny[] = { "mtk-soundwire", "mtk_sdw", "callbacks suppressed",
    // iter40: hibsess39a filled all 44 variables with pm_print_times lines before the freeze ended
    "PM: calling ", " returned 0 after ", "_kgspLogRatsCrashBuffer", "gpuHandleSanityCheckRegReadError",
    "kflcnCoreDump", "RPC history", "entry function", "GSP_RM_ALLOC", "nv_drm_connector_detect", "ksec2DumpDebugState", "disables this message", "Tainted:", NULL };
#define PRE_RESUME_MAXVARS 10   /* budget before the resume is detected */
#define SNAP_RESERVE 10         /* variables kept free for the #SNAP records */
static int resumed_g, in_snap;

// iter40: at most CAPN lines per message prefix (text before the first ':' after "NVRM: "), except surface-hib/cold-init
#define CAPN 6
static struct { unsigned h; int n; } capt[512];
static int capped(const char *msg)
{
    if (strstr(msg, "surface-hib") || strstr(msg, "cold-init") || msg[0] == '#') return 0;
    const char *b = msg; if (!strncmp(b, "NVRM: ", 6)) b += 6; if (!strncmp(b, "GPU0 ", 5)) b += 5;
    unsigned h = 2166136261u; int i;
    for (i = 0; b[i] && b[i] != ':' && b[i] != '+' && i < 48; i++) h = (h ^ (unsigned char)b[i]) * 16777619u;
    if (b[0] == ' ') h = 1;                       /* stack trace lines share one bucket (cap below) */
    for (i = 0; i < 512; i++) {
        int j = (h + i) & 511;
        if (capt[j].n == 0 || capt[j].h == h) { capt[j].h = h; return ++capt[j].n > (h == 1 ? 60 : CAPN); }
    }
    return 1;
}

static char buf[CHUNK + 4];
static int blen, nvar;

static void flush(void)
{
    char path[256], out[CHUNK + 8];
    int lim = in_snap ? MAXVARS : (resumed_g ? MAXVARS - SNAP_RESERVE : PRE_RESUME_MAXVARS);
    if (!blen || nvar >= lim) { blen = 0; return; }
    snprintf(path, sizeof path, VARDIR "HibLog%03d-" GUID, nvar);
    out[0] = 7; out[1] = out[2] = out[3] = 0;   // NV | BS | RT
    memcpy(out + 4, buf, blen);
    int fd = open(path, O_WRONLY | O_CREAT, 0644);
    if (fd >= 0) { if (write(fd, out, blen + 4) > 0) nvar++; close(fd); }
    blen = 0;
}

static void add(const char *s, int n)
{
    while (n > 0) {
        int room = CHUNK - blen, c = n < room ? n : room;
        memcpy(buf + blen, s, c); blen += c; s += c; n -= c;
        if (blen >= CHUNK) flush();
    }
}

static void addf(const char *fmt, ...)
{
    char t[700]; va_list ap; va_start(ap, fmt);
    int n = vsnprintf(t, sizeof t, fmt, ap); va_end(ap);
    if (n > (int)sizeof t - 1) n = sizeof t - 1;
    add(t, n);
}

static double now(clockid_t c) { struct timespec t; clock_gettime(c, &t); return t.tv_sec + t.tv_nsec / 1e9; }

static void cat1(const char *tag, const char *path)
{
    char t[200]; int fd = open(path, O_RDONLY | O_NONBLOCK), n = -1;
    if (fd >= 0) { n = read(fd, t, sizeof t - 1); close(fd); }
    if (n < 0) { addf(" %s=ERR%d", tag, errno); return; }
    while (n > 0 && (t[n - 1] == '\n' || t[n - 1] == ' ')) n--;
    t[n] = 0; addf(" %s=%s", tag, t);
}

static void cfg(const char *tag, const char *path)
{
    unsigned char t[64]; int fd = open(path, O_RDONLY), n = -1;
    if (fd >= 0) { n = read(fd, t, sizeof t); close(fd); }
    addf(" %s=", tag);
    if (n < 0) { addf("ERR%d", errno); return; }
    for (int i = 0; i < n && i < 40; i++) addf("%02x", t[i]);
}

static void irqs(void)
{
    static char big[262144];
    int fd = open("/proc/interrupts", O_RDONLY), n = 0, r;
    if (fd < 0) return;
    while ((r = read(fd, big + n, sizeof big - 1 - n)) > 0) n += r;
    close(fd); big[n] = 0;
    unsigned long long q0 = 0, io = 0; int nq = 0;
    for (char *l = strtok(big, "\n"); l; l = strtok(NULL, "\n")) {
        char *q = strstr(l, "nvme0q"); if (!q) continue;
        char *p = strchr(l, ':'); if (!p) continue;
        unsigned long long sum = 0; char *e; p++;
        for (;;) { unsigned long long v = strtoull(p, &e, 10); if (e == p) break; sum += v; p = e; }
        if (atoi(q + 6) == 0) q0 = sum; else { io += sum; nq++; }
    }
    addf(" nvme_irq_admin=%llu nvme_irq_io=%llu(%dq)", q0, io, nq);
}

#include <dirent.h>
static void stacks(void)
{
    DIR *d = opendir("/proc"); struct dirent *e; int found = 0;
    static char st[4096];
    if (!d) return;
    while ((e = readdir(d)) && found < 3) {
        if (e->d_name[0] < '0' || e->d_name[0] > '9') continue;
        char p[64]; snprintf(p, sizeof p, "/proc/%s/stack", e->d_name);
        int fd = open(p, O_RDONLY), n = 0; if (fd < 0) continue;
        n = read(fd, st, sizeof st - 1); close(fd); if (n <= 0) continue; st[n] = 0;
        if (!strstr(st, "nvme_") && !strstr(st, "pci_pm_")) continue;
        found++;
        char cm[32] = "?"; snprintf(p, sizeof p, "/proc/%s/comm", e->d_name);
        fd = open(p, O_RDONLY); if (fd >= 0) { int c = read(fd, cm, sizeof cm - 1); close(fd); if (c > 0) cm[c - 1] = 0; }
        addf("\n#STACK pid=%s comm=%s:", e->d_name, cm);
        int lines = 0;
        for (char *l = strtok(st, "\n"); l && lines < 14; l = strtok(NULL, "\n"), lines++) {
            char *b = strchr(l, ']'); b = b ? b + 2 : l; char *pl = strchr(b, '+'); if (pl) *pl = 0;
            addf(" %s", b);
        }
    }
    closedir(d);
    if (!found) addf(" #STACK none-in-nvme");
}

static void snap(const char *nvme, const char *gpu, double since)
{
    in_snap = 1; flush();
    char p[300];
    addf("\n#SNAP +%.0fs mono=%.1f:", since, now(CLOCK_MONOTONIC));
    cat1("nvme_state", "/sys/class/nvme/nvme0/state");
    cat1("inflight", "/sys/block/nvme0n1/inflight");
    snprintf(p, sizeof p, "%s/power/runtime_status", nvme); cat1("nvme_rpm", p);
    snprintf(p, sizeof p, "%s/config", nvme); cfg("nvme_cfg", p);
    snprintf(p, sizeof p, "%s/../config", nvme); cfg("nvme_bridge_cfg", p);
    snprintf(p, sizeof p, "%s/config", gpu); cfg("gpu_cfg", p);
    irqs();
    if ((since > 5 && since < 20) || (since > 50 && since < 80)) stacks();
    add("\n", 1); flush(); in_snap = 0;
}

int main(int argc, char **argv)
{
    const char *nvme = argc > 1 ? argv[1] : "/sys/bus/pci/devices/0002:01:00.0";
    const char *gpu = argc > 2 ? argv[2] : "/sys/bus/pci/devices/000f:01:00.0";
    int maxsec = argc > 3 ? atoi(argv[3]) : 900;
    static const int pts[] = { 2, 10, 30, 60, 100, 115, 0 };
    int pi = 0, resumed = 0;
    mlockall(MCL_CURRENT | MCL_FUTURE);
    int k = open("/dev/kmsg", O_RDONLY | O_NONBLOCK);
    if (k < 0) { perror("kmsg"); return 1; }
    lseek(k, 0, SEEK_END);
    double off0 = now(CLOCK_REALTIME) - now(CLOCK_MONOTONIC), t0 = now(CLOCK_MONOTONIC), tres = 0, lastflush = t0;
    addf("#hibefilog start mono=%.1f\n", t0);
    snap(nvme, gpu, 0);
    if (getenv("HIBEFILOG_TEST")) snap(nvme, gpu, 10);
    static char rec[8192];
    for (;;) {
        struct pollfd pf = { k, POLLIN, 0 };
        poll(&pf, 1, 500);
        for (;;) {
            int n = read(k, rec, sizeof rec - 1);
            if (n < 0) { if (errno == EPIPE) continue; break; }
            rec[n] = 0;
            char *msg = strchr(rec, ';'); if (!msg) continue;
            msg++;
            char *nl = strchr(msg, '\n'); if (nl) *nl = 0;
            int hit = 0;
            /* iter43: the wall clock does not jump on this machine after a restore, so the
               offset test below never fired (no #RESUME/#SNAP in 40a/42a). Use the SMMU restore line. */
            if (!resumed && strstr(msg, "hib restore-after")) {
                resumed = resumed_g = 1; tres = now(CLOCK_MONOTONIC);
                addf("#RESUME detected (kmsg) mono=%.1f\n", tres);
            }
            for (int i = 0; deny[i]; i++) if (strstr(msg, deny[i])) { hit = -1; break; }
            if (hit) continue;
            for (int i = 0; keys[i]; i++) if (strstr(msg, keys[i])) { hit = 1; break; }
            if (!hit || capped(msg)) continue;
            unsigned long long us = 0; char *c1 = strchr(rec, ','), *c2 = c1 ? strchr(c1 + 1, ',') : NULL;
            if (c2) us = strtoull(c2 + 1, NULL, 10);
            int ml = strlen(msg); if (ml > 230) ml = 230;
            addf("%llu.%03llu %.*s\n", us / 1000000, (us / 1000) % 1000, ml, msg);
        }
        double m = now(CLOCK_MONOTONIC), off = now(CLOCK_REALTIME) - m;
        if (!resumed && (off - off0 > 5 || off0 - off > 5)) {
            resumed = resumed_g = 1; tres = m;
            addf("#RESUME detected mono=%.1f jump=%.0fs\n", m, off - off0);
        }
        if (resumed && pts[pi] && m - tres >= pts[pi]) { snap(nvme, gpu, m - tres); pi++; }
        if (m - lastflush > 3) { flush(); lastflush = m; }
        if (m - t0 > maxsec || (nvar >= MAXVARS - SNAP_RESERVE && !pts[pi])) break;
    }
    addf("#end vars=%d\n", nvar); flush();
    return 0;
}
