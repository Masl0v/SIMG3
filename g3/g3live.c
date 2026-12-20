// g3live - drive the goggles' hardware H.264/H.265 decoder from our own process
//          and render the pictures into the visor (VOP0 plane 4).
//
// Codec: ./g3live PORT [avc|hevc] [component]
//
// Context: system/etc/simulator_pipe.json shows the stock PC-video pipeline
//   OMX.dji.video_reader.avc.mdc -> OMX.dji.video_decoder.avc.vc8000d
//   -> OMX.dji.iv_renderer.yuv.overlay
// We do not need the MDC source: this probe opens the decoder alone, feeds it
// an Annex-B H.264 file and dumps the first decoded NV12 frame, so we can
// compare it with the same file decoded on the Mac.
//
// Facts this probe relies on (measured on the goggles):
//   * nVersion in every OMX structure must be 0x00000001, not Khronos 0x00000101.
//   * libOmxCore.so exports Khronos names for core calls (OMX_Init, OMX_GetHandle)
//     and legacy names for the component dispatch (OMXGetParameter, OMXSendCommand,
//     OMXAllocateBuffer, OMXEmptyThisBuffer, OMXFillThisBuffer, ...).
//   * decoder ports: 0 = in  (H.264  1920x1080, 3 buffers),
//                    1 = out (NV12   1920x1080, 4 buffers).
//
// build:
//   CC=/tmp/ndk/android-ndk-r27c/toolchains/llvm/prebuilt/darwin-x86_64/bin/aarch64-linux-android28-clang
//   $CC -O2 -I/tmp/omxhdr/openmax -o probe_dec probe_dec.c -ldl -lpthread
// run (on the goggles, as root):
//   /data/local/tmp/probe_dec /data/local/tmp/test1080.h264 /data/local/tmp/dec_out.nv12

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include <dlfcn.h>
#include <pthread.h>
#include <unistd.h>
#include <setjmp.h>
#include <signal.h>
#include <sys/socket.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <arpa/inet.h>
#include <errno.h>

#include <OMX_Types.h>
#include <OMX_Core.h>
#include <OMX_Component.h>
#include <OMX_IVCommon.h>
#include <OMX_Video.h>

/* ---- stack_hack ---- */
/* --- async stack dumper: no debuggerd, no ptrace; tgkill + _Unwind --- */
#include <unwind.h>
#include <ucontext.h>
#include <signal.h>
#include <sys/syscall.h>
#include <dlfcn.h>
#include <dirent.h>
#include <fcntl.h>
#include <stdio.h>

static volatile int g_dump_on;
static char g_out[64 * 1024];
static int g_off;
static __thread int g_dumping;

static void wputs(const char *s)
{
    size_t n = strlen(s);
    if (g_off + (int)n < (int)sizeof(g_out) - 1) {
        memcpy(g_out + g_off, s, n);
        g_off += (int)n;
    }
}
static void whex(uint64_t v)
{
    char b[20];
    int i = 0;
    b[i++] = '0'; b[i++] = 'x';
    for (int k = 56; k >= 0; k -= 4) {
        unsigned d = (unsigned)((v >> k) & 0xf);
        b[i++] = (char)(d < 10 ? '0' + d : 'a' + d - 10);
    }
    b[i] = 0;
    wputs(b);
}
static void wl_dl(uintptr_t pc)
{
    Dl_info di;
    if (dladdr((void *)pc, &di) && di.dli_fname) {
        const char *b = strrchr(di.dli_fname, '/');
        wputs(b ? b + 1 : di.dli_fname);
        wputs("+");
        whex(pc - (uintptr_t)di.dli_fbase);
        if (di.dli_sname) { wputs(" "); wputs(di.dli_sname); }
    } else {
        wputs("? ");
        whex(pc);
    }
    wputs("\n");
}
struct ucb { int n; };
static _Unwind_Reason_Code ucb_fn(struct _Unwind_Context *ctx, void *arg)
{
    struct ucb *u = arg;
    uintptr_t ip = (uintptr_t)_Unwind_GetIP(ctx);
    if (ip) {
        wputs("      ");
        wl_dl(ip);
        if (++u->n >= 14) return _URC_END_OF_STACK;
    }
    return _URC_NO_REASON;
}
static void dump_sig(int sig, siginfo_t *si, void *uctx)
{
    (void)sig; (void)si;
    if (g_dumping) return;
    g_dumping = 1;
    ucontext_t *uc = (ucontext_t *)uctx;
    uintptr_t pc = 0;
#if defined(__aarch64__)
    pc = (uintptr_t)uc->uc_mcontext.pc;
#endif
    wputs("\n===== thread ");
    whex((uint64_t)syscall(SYS_gettid));
    wputs(" (");
    {
        char pth[64], nm[32];
        long tid = (long)syscall(SYS_gettid);
        int n = 0;
        const char *pfx = "/proc/self/task/";
        for (const char *q = pfx; *q; q++) pth[n++] = *q;
        char nb[16]; int k = 0;
        long t = tid;
        char rev[16]; int r = 0;
        if (!t) rev[r++] = '0';
        while (t) { rev[r++] = (char)('0' + t % 10); t /= 10; }
        while (r) nb[k++] = rev[--r];
        for (int i = 0; i < k; i++) pth[n++] = nb[i];
        pth[n++] = '/'; pth[n++] = 'c'; pth[n++] = 'o'; pth[n++] = 'm'; pth[n++] = 'm';
        pth[n] = 0;
        int fd = open(pth, 0);
        if (fd >= 0) {
            int got = read(fd, nm, sizeof nm - 1);
            close(fd);
            if (got > 0) {
                if (nm[got - 1] == '\n') got--;
                nm[got] = 0;
                wputs(nm);
            }
        }
    }
    wputs(") ");
    wputs(" pc: ");
    wl_dl(pc);
    struct ucb u = { 0 };
    _Unwind_Backtrace(ucb_fn, &u);
    g_dumping = 0;
}
static void dump_all_threads(void)
{
    g_off = 0;
    long tids[128];
    int n = 0;
    DIR *dp = opendir("/proc/self/task");
    if (dp) {
        struct dirent *de;
        while ((de = readdir(dp)) && n < 128) {
            if (de->d_name[0] >= '0' && de->d_name[0] <= '9') {
                long v = 0;
                for (char *q = de->d_name; *q >= '0' && *q <= '9'; q++)
                    v = v * 10 + (*q - '0');
                tids[n++] = v;
            }
        }
        closedir(dp);
    }
    pid_t me = (pid_t)syscall(SYS_gettid);
    for (int i = 0; i < n; i++)
        if (tids[i] != (long)me)
            syscall(SYS_tgkill, getpid(), (pid_t)tids[i], SIGUSR1);
    usleep(400000);
    ssize_t w = write(2, g_out, (size_t)g_off);
    (void)w;
}
static void *watchdog(void *arg)
{
    (void)arg;
    for (int i = 0; i < 300; i++) {
        if (g_dump_on) break;
        usleep(10000);
    }
    if (g_dump_on) {
        static const char msg[] = "\n===== WATCHDOG: dumping all threads =====\n";
        ssize_t w = write(2, msg, sizeof msg - 1); (void)w;
        dump_all_threads();
    }
    return NULL;
}

/* ---- end stack_hack ---- */

#include <time.h>
static double now_s(void)
{
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return (double)t.tv_sec + (double)t.tv_nsec / 1e9;
}

#define OMX_VER 0x00000001u

static void *g_core;
static OMX_ERRORTYPE (*p_Init)(void);
static OMX_ERRORTYPE (*p_Deinit)(void);
static OMX_ERRORTYPE (*p_GetHandle)(OMX_HANDLETYPE *, OMX_STRING, OMX_PTR,
                                    OMX_CALLBACKTYPE *);
static OMX_ERRORTYPE (*p_FreeHandle)(OMX_HANDLETYPE);
static OMX_ERRORTYPE (*p_GetParameter)(OMX_HANDLETYPE, OMX_INDEXTYPE, OMX_PTR);
static OMX_ERRORTYPE (*p_SetParameter)(OMX_HANDLETYPE, OMX_INDEXTYPE, OMX_PTR);
static OMX_ERRORTYPE (*p_GetState)(OMX_HANDLETYPE, OMX_STATETYPE *);
static OMX_ERRORTYPE (*p_SendCommand)(OMX_HANDLETYPE, OMX_COMMANDTYPE, OMX_U32,
                                      OMX_PTR);
static OMX_ERRORTYPE (*p_AllocateBuffer)(OMX_HANDLETYPE,
                                         OMX_BUFFERHEADERTYPE **, OMX_U32,
                                         OMX_PTR, OMX_U32);
static OMX_ERRORTYPE (*p_FreeBuffer)(OMX_HANDLETYPE, OMX_U32,
                                     OMX_BUFFERHEADERTYPE *);
static OMX_ERRORTYPE (*p_EmptyThisBuffer)(OMX_HANDLETYPE,
                                          OMX_BUFFERHEADERTYPE *);
static OMX_ERRORTYPE (*p_FillThisBuffer)(OMX_HANDLETYPE,
                                         OMX_BUFFERHEADERTYPE *);

static void *sym2(const char *a, const char *b)
{
    void *f = dlsym(g_core, a);
    if (!f && b) f = dlsym(g_core, b);
    if (!f) fprintf(stderr, "missing symbol %s / %s\n", a, b ? b : "-");
    return f;
}

static const char *errname(OMX_ERRORTYPE e)
{
    switch (e) {
    case OMX_ErrorNone: return "none";
    case OMX_ErrorInsufficientResources: return "insufficient-resources";
    case OMX_ErrorUndefined: return "undefined";
    case OMX_ErrorInvalidComponentName: return "invalid-component-name";
    case OMX_ErrorComponentNotFound: return "component-not-found";
    case OMX_ErrorBadParameter: return "bad-parameter";
    case OMX_ErrorNotImplemented: return "not-implemented";
    case OMX_ErrorUnsupportedSetting: return "unsupported-setting";
    case OMX_ErrorUnsupportedIndex: return "unsupported-index";
    case OMX_ErrorBadPortIndex: return "bad-port-index";
    case OMX_ErrorVersionMismatch: return "version-mismatch";
    case OMX_ErrorInvalidState: return "invalid-state";
    case OMX_ErrorNotReady: return "not-ready";
    case OMX_ErrorHardware: return "hardware";
    default: return "other";
    }
}

static void hdr(void *p, size_t sz)
{
    memset(p, 0, sz);
    *(uint32_t *)p = (uint32_t)sz;
    *(uint32_t *)((char *)p + 4) = OMX_VER;
}

static OMX_HANDLETYPE g_h;
static pthread_mutex_t g_lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t g_cond = PTHREAD_COND_INITIALIZER;
static int g_idle_reached, g_exec_reached;
static OMX_BUFFERHEADERTYPE *g_done[16];
static int g_ndone;
static volatile int g_busy[8];
static OMX_BUFFERHEADERTYPE *g_inhdr[8];
static int g_inhdr_n;

static OMX_ERRORTYPE cb_Event(OMX_HANDLETYPE h, OMX_PTR a, OMX_EVENTTYPE e,
                              OMX_U32 d1, OMX_U32 d2, OMX_PTR d)
{
    (void)h; (void)a; (void)d;
    pthread_mutex_lock(&g_lock);
    if (e == OMX_EventCmdComplete && d1 == OMX_CommandStateSet) {
        printf("   [event] state -> %u\n", (unsigned)d2);
        if (d2 == OMX_StateIdle) g_idle_reached = 1;
        if (d2 == OMX_StateExecuting) g_exec_reached = 1;
        pthread_cond_broadcast(&g_cond);
    } else if (e == OMX_EventError) {
        printf("   [event] ERROR 0x%x (lib 0x%x)\n", (unsigned)d1, (unsigned)d2);
        pthread_cond_broadcast(&g_cond);
    } else if (e == OMX_EventPortSettingsChanged) {
        printf("   [event] port settings changed port=%u\n", (unsigned)d1);
        pthread_cond_broadcast(&g_cond);
    } else {
        printf("   [event] %d %u %u\n", (int)e, (unsigned)d1, (unsigned)d2);
    }
    pthread_mutex_unlock(&g_lock);
    return OMX_ErrorNone;
}

static OMX_ERRORTYPE cb_Empty(OMX_HANDLETYPE h, OMX_PTR a,
                              OMX_BUFFERHEADERTYPE *b)
{
    (void)h; (void)a;
    for (int i = 0; i < g_inhdr_n; i++)
        if (g_inhdr[i] == b) g_busy[i] = 0;
    return OMX_ErrorNone;
}

static OMX_HANDLETYPE g_rend;
static int g_rend_n;
static int g_rend_idle, g_rend_done;
static OMX_BUFFERHEADERTYPE *g_dec_out[8];
static OMX_BUFFERHEADERTYPE *g_rend_out[8];
static OMX_BUFFERHEADERTYPE *g_pending[8];
static int g_out_n;
static unsigned long g_push_ok, g_push_err, g_rend_ret, g_drop;
/* The renderer hands a picture back only when it takes the next one: the
 * last picture is never returned while the stream is idle (measured: 879 AUs
 * in, 878 shown).  So the hold is "wait for the panel's latch" plus one whole
 * presentation, and the release gap shows how fast pictures come back.  Only
 * the wait is latency the eye sees. */
static uint64_t g_rel_last;
static double g_rel_sum;
static uint64_t g_rel_n;
static int g_hold_hist_on;

/* ---- end-to-end telemetry -----------------------------------------------
 * Protocol 2 puts two stamps after every access unit:
 *   [u32 BE 0x80000000 | length][Annex-B AU][u64 capture_ns][u64 send_ns]
 * Both are the sender's CLOCK_MONOTONIC.  The goggles' clock is unrelated, so
 * the constant offset is estimated as the minimum of (arrival - send) over a
 * rolling window: the fastest frame crossed USB with almost no delay.  Every
 * frame then carries three numbers that add up to the whole path, short of
 * that minimum transit (~1 ms):
 *   A = send - capture      Mac: pacer wait + encode
 *   B = release - arrival   goggles: decode + display
 *   e2e = A + B + (arrival - send - offset)
 */
struct frame_info {
    uint64_t capture;
    uint64_t send;
    uint64_t arrival;
    uint64_t submit;                 /* when the renderer got the picture */
    int dup;
};

static uint64_t mono_ns(void)
{
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return (uint64_t)t.tv_sec * 1000000000ull + (uint64_t)t.tv_nsec;
}

/* VC8000D does not hand back the timestamp we put on an access unit (its
 * output header carries a re-timed value, measured ~50 ms behind the frame
 * being fed), so the mapping is ours: one entry pushed per picture AU, one
 * popped per decoded frame.  Decode order is display order for this stream —
 * the sender's encoder runs with frame reordering off. */
#define TS_FIFO 64
static struct frame_info g_fifo[TS_FIFO];
static int g_fifo_head, g_fifo_tail;
static pthread_mutex_t g_fifo_lock = PTHREAD_MUTEX_INITIALIZER;
static unsigned long g_fifo_overrun, g_fifo_empty;

static void fi_push(const struct frame_info *fi)
{
    int next;
    pthread_mutex_lock(&g_fifo_lock);
    next = (g_fifo_head + 1) % TS_FIFO;
    if (next == g_fifo_tail) {          /* the decoder returned fewer frames */
        g_fifo_tail = (g_fifo_tail + 1) % TS_FIFO;
        g_fifo_overrun++;
    }
    g_fifo[g_fifo_head] = *fi;
    g_fifo_head = next;
    pthread_mutex_unlock(&g_fifo_lock);
}

static int fi_pop(struct frame_info *out)
{
    int ok = 0;
    pthread_mutex_lock(&g_fifo_lock);
    if (g_fifo_tail != g_fifo_head) {
        *out = g_fifo[g_fifo_tail];
        g_fifo_tail = (g_fifo_tail + 1) % TS_FIFO;
        ok = 1;
    } else {
        g_fifo_empty++;
    }
    pthread_mutex_unlock(&g_fifo_lock);
    return ok;
}

static void fi_reset(void)
{
    pthread_mutex_lock(&g_fifo_lock);
    g_fifo_head = g_fifo_tail = 0;
    pthread_mutex_unlock(&g_fifo_lock);
}

static struct frame_info g_slot_info[8];
static uint64_t g_last_capture;
static long long g_off_min;          /* ns, (arrival - send) of the fastest frame */
static int g_off_set;
static uint64_t g_off_at_ns;

static uint64_t g_win_au, g_win_dup, g_win_show, g_win_dec, g_win_ab;
static uint64_t g_win_e2e, g_win_drop, g_win_ret;
static double g_dec_sum, g_dec_max, g_a_sum, g_b_sum;
static double g_e2e_sum, g_e2e_max, g_net_sum, g_net_max;
/* The renderer leg: hand-off to the component until it gives the picture back.
 * B minus decode minus this is the time between the decoder producing a frame
 * and our handing it over, which should stay near zero. */
static double g_hold_sum, g_hold_min, g_hold_max;
static uint64_t g_win_hold;
static int g_inflight_max;
/* One-millisecond buckets of the render hold: a flat spread means the frame
 * waits for the panel's own cadence, a few spikes mean queueing. */
static unsigned g_hold_hist[33];
static uint64_t g_win_start_ns;
static unsigned long g_untimed;
static int g_proto_seen;

/* One line per two seconds: what arrived, how much of it was new, how the path
 * splits between the Mac and the goggles, and the total.  This is the only
 * place where the goggles' half of the latency and its drops are visible. */
static void stats_line(uint64_t now)
{
    double dt, dec_avg = 0, a_avg = 0, b_avg = 0, e2e_avg = 0, net_avg = 0;
    uint64_t shown = g_rend_ret >= g_win_ret ? g_rend_ret - g_win_ret : 0;
    if (g_win_start_ns == 0) { g_win_start_ns = now; return; }
    dt = (double)(now - g_win_start_ns) / 1e9;
    if (dt <= 0.0) return;
    if (g_win_dec)  dec_avg = g_dec_sum / (double)g_win_dec;
    if (g_win_ab) {
        a_avg = g_a_sum / (double)g_win_ab;
        b_avg = g_b_sum / (double)g_win_ab;
    }
    if (g_win_e2e) {
        e2e_avg = g_e2e_sum / (double)g_win_e2e;
        net_avg = g_net_sum / (double)g_win_e2e;
    }
    printf("g3live: %.1f AU/s (%.1f new), %.1f shown/s, drop %lu, untimed %lu\n",
           (double)g_win_au / dt, (double)(g_win_au - g_win_dup) / dt,
           (double)shown / dt,
           g_drop >= g_win_drop ? g_drop - g_win_drop : 0, g_untimed);
    printf("        timing: decode %.1f/%.1fms | A mac %.1fms, B glasses %.1fms, "
           "e2e %.1f/%.1fms, net +%.1fms | fifo over %lu empty %lu\n",
           dec_avg, g_dec_max, a_avg, b_avg, e2e_avg, g_e2e_max, net_avg,
           g_fifo_overrun, g_fifo_empty);
    if (g_win_hold) {
        printf("        render: hold %.1f/%.1f/%.1fms, release gap %.1fms, "
               "in flight %d\n",
               g_hold_min, g_hold_sum / (double)g_win_hold, g_hold_max,
               g_rel_n ? g_rel_sum / (double)g_rel_n : 0.0, g_inflight_max);
        if (g_hold_hist_on) {
            printf("        hold ms:");
            for (int i = 0; i <= 32; i++)
                if (g_hold_hist[i]) printf(" %d:%u", i, g_hold_hist[i]);
            printf("\n");
        }
    }

    g_win_au = g_win_dec = g_win_show = g_win_ab = g_win_e2e = g_win_dup = 0;
    g_win_drop = g_drop;
    g_win_ret = g_rend_ret;
    g_dec_sum = g_dec_max = 0;
    g_a_sum = g_b_sum = 0;
    g_e2e_sum = g_e2e_max = g_net_sum = g_net_max = 0;
    g_hold_sum = g_hold_min = g_hold_max = 0;
    g_win_hold = 0;
    memset(g_hold_hist, 0, sizeof g_hold_hist);
    g_rel_sum = 0;
    g_rel_n = 0;
    g_inflight_max = 0;
    g_win_start_ns = now;
}

static OMX_ERRORTYPE cb_rend_empty(OMX_HANDLETYPE h, OMX_PTR a,
                                   OMX_BUFFERHEADERTYPE *b)
{
    (void)h; (void)a;
    g_rend_ret++;
    for (int i = 0; i < g_out_n; i++) {
        if (g_rend_out[i] == b) {
            OMX_BUFFERHEADERTYPE *d = g_pending[i];
            g_pending[i] = NULL;
            /* The display has released the picture: the last moment we can
             * time.  B is the goggles' half; A comes from the sender's own
             * stamps, and the transport excess closes the path. */
            {
                struct frame_info fi = g_slot_info[i];
                memset(&g_slot_info[i], 0, sizeof fi);
                g_win_show++;
                uint64_t rel_now = mono_ns();
                if (g_rel_last && rel_now > g_rel_last) {
                    double gap = (double)(rel_now - g_rel_last) / 1e6;
                    if (gap > 4.0 && gap < 40.0) { g_rel_sum += gap; g_rel_n++; }
                }
                g_rel_last = rel_now;
                if (fi.submit) {
                    double h = (double)(rel_now - fi.submit) / 1e6;
                    int bin = (int)h;
                    if (bin > 32) bin = 32;
                    g_hold_hist[bin]++;
                    g_win_hold++;
                    g_hold_sum += h;
                    if (h > g_hold_max) g_hold_max = h;
                    if (g_hold_min == 0.0 || h < g_hold_min) g_hold_min = h;
                }
                if (fi.capture && !fi.dup) {
                    uint64_t now = mono_ns();
                    double a = (double)(fi.send - fi.capture) / 1e6;
                    double b = (double)(now - fi.arrival) / 1e6;
                    g_win_ab++;
                    g_a_sum += a;
                    g_b_sum += b;
                    if (g_off_set) {
                        double net = (double)((long long)fi.arrival -
                                              (long long)fi.send - g_off_min) / 1e6;
                        if (net < 0) net = 0;
                        g_net_sum += net;
                        if (net > g_net_max) g_net_max = net;
                        g_e2e_sum += a + b + net;
                        if (a + b + net > g_e2e_max) g_e2e_max = a + b + net;
                        g_win_e2e++;
                    }
                }
            }
            if (d) {
                /* The decoder only sends the picture back to VSI when the
                 * header it gets is empty (processDsDecoderBuffer tests
                 * nFilledLen == 0); otherwise it bounces the buffer straight
                 * back to the app, which looks like "the decoder repeats the
                 * last frame" and starves the picture pool. */
                d->nFilledLen = 0;
                d->nOffset = 0;
                d->nFlags = 0;
                p_FillThisBuffer(g_h, d);
            }
            return OMX_ErrorNone;
        }
    }
    return OMX_ErrorNone;
}

static OMX_ERRORTYPE cb_rend_fill(OMX_HANDLETYPE h, OMX_PTR a,
                                  OMX_BUFFERHEADERTYPE *b)
{
    (void)h; (void)a; (void)b;
    return OMX_ErrorNone;
}

static OMX_ERRORTYPE cb_Fill(OMX_HANDLETYPE h, OMX_PTR a,
                             OMX_BUFFERHEADERTYPE *b)
{
    (void)h; (void)a;
    if (b->nFilledLen == 0 || !b->pPlatformPrivate) {
        p_FillThisBuffer(g_h, b);
        return OMX_ErrorNone;
    }
    /* Hand the frame to the renderer through its own header for the same
     * picture slot, exactly as probe_fwd does: the renderer's processBuffer()
     * reads the duss frame buffer out of pPlatformPrivate, so the picture stays
     * where the decoder wrote it (no copy, no CPU touch).  The header comes
     * back through EmptyBufferDone, and only then is the picture returned to
     * the decoder, so the display never scans a buffer that is being rewritten.
     * If this slot is still on the lenses, the frame is dropped. */
    int idx = -1;
    for (int i = 0; i < g_out_n; i++)
        if (g_dec_out[i] == b) { idx = i; break; }
    OMX_BUFFERHEADERTYPE *rh = idx >= 0 ? g_rend_out[idx] : NULL;
    /* The decoder has produced a picture: this is where the decode leg ends.
     * The frame's own record comes from our FIFO, not from the header — the
     * component re-times the timestamps. */
    if (idx >= 0) {
        struct frame_info fi;
        if (fi_pop(&fi)) {
            double d_ms = (double)(mono_ns() - fi.arrival) / 1e6;
            g_dec_sum += d_ms;
            if (d_ms > g_dec_max) g_dec_max = d_ms;
            g_win_dec++;
            g_slot_info[idx] = fi;
        } else {
            memset(&g_slot_info[idx], 0, sizeof(g_slot_info[idx]));
            g_untimed++;
        }
    }
    if (!rh || g_pending[idx]) {
        /* This picture slot is still on the lenses: dropping is better than
         * queueing, because a queue only adds delay (measured with render:). */
        g_drop++;
        b->nFilledLen = 0;
        p_FillThisBuffer(g_h, b);
        return OMX_ErrorNone;
    }
    rh->nFilledLen = b->nFilledLen;
    rh->nOffset = 0;
    rh->nFlags = 0;
    rh->nTimeStamp = b->nTimeStamp;
    rh->nInputPortIndex = 0;
    rh->pPlatformPrivate = b->pPlatformPrivate;
    g_pending[idx] = b;
    g_slot_info[idx].submit = mono_ns();
    {
        int inflight = 0;
        for (int i = 0; i < g_out_n && i < 8; i++)
            if (g_pending[i]) inflight++;
        if (inflight > g_inflight_max) g_inflight_max = inflight;
    }
    OMX_ERRORTYPE e = p_EmptyThisBuffer(g_rend, rh);
    if (e != OMX_ErrorNone) {
        g_pending[idx] = NULL;
        g_push_err++;
        printf("forward: %s\n", errname(e));
        b->nFilledLen = 0;
        p_FillThisBuffer(g_h, b);
    } else {
        g_push_ok++;
        g_rend_done++;
    }
    return OMX_ErrorNone;
}

static int wait_flag(int *flag, int ms)
{
    struct timespec ts;
    clock_gettime(CLOCK_REALTIME, &ts);
    ts.tv_sec += ms / 1000;
    ts.tv_nsec += (long)(ms % 1000) * 1000000L;
    if (ts.tv_nsec >= 1000000000L) { ts.tv_sec++; ts.tv_nsec -= 1000000000L; }
    int ok = 0;
    pthread_mutex_lock(&g_lock);
    while (!*flag) {
        if (pthread_cond_timedwait(&g_cond, &g_lock, &ts) != 0) break;
    }
    ok = *flag;
    pthread_mutex_unlock(&g_lock);
    return ok;
}

/* ---------------------------------------------------------------- Annex B */
struct nal { const uint8_t *p; size_t n; };

static int split_nals(const uint8_t *d, size_t n, struct nal *out, int max)
{
    int cnt = 0;
    size_t i = 0;
    size_t start = (size_t)-1;
    size_t sc = 0;
    while (i + 2 < n) {
        if (d[i] == 0 && d[i + 1] == 0 && d[i + 2] == 1) {
            size_t code = 3;
            if (i > 0 && d[i - 1] == 0) { code = 4; i--; }
            if (start != (size_t)-1 && cnt < max) {
                out[cnt].p = d + start;
                out[cnt].n = i - start;
                cnt++;
            }
            i += code;
            start = i;
            sc = code;
            (void)sc;
            continue;
        }
        i++;
    }
    if (start != (size_t)-1 && cnt < max) {
        out[cnt].p = d + start;
        out[cnt].n = n - start;
        cnt++;
    }
    return cnt;
}

static sigjmp_buf g_crash;
static volatile sig_atomic_t g_armed;
static void on_crash(int sig)
{
    if (!g_armed) {           /* a real crash: let it die, do not loop */
        signal(sig, SIG_DFL);
        raise(sig);
        return;
    }
    g_armed = 0;
    siglongjmp(g_crash, 1);
}
#define GUARD() (g_armed = 1, sigsetjmp(g_crash, 1))

/* Copy one access unit (or the codec-config blob) into a free decoder input
 * buffer and hand it over.  Returns 0 on success, -1 when the decoder stopped
 * returning input buffers, -2 when EmptyThisBuffer failed.  `capture_ns` is the
 * sender's capture stamp from the frame tail (0 when there is none): it becomes
 * the header timestamp, so the decoded picture carries its own age all the way
 * to the renderer. */
static int feed_decoder(const uint8_t *data, size_t n, OMX_U32 flags,
                        uint64_t capture_ns, const struct frame_info *push_fi)
{
    int slot = -1;
    for (int t = 0; t < 3000 && slot < 0; t++) {
        for (int i = 0; i < g_inhdr_n; i++)
            if (!g_busy[i]) { slot = i; break; }
        if (slot < 0) usleep(200);
    }
    if (slot < 0) return -1;
    OMX_BUFFERHEADERTYPE *b = g_inhdr[slot];
    memcpy(b->pBuffer, data, n);
    b->nFilledLen = (OMX_U32)n;
    b->nOffset = 0;
    b->nFlags = flags;
    b->nTimeStamp = (OMX_TICKS)(capture_ns ? capture_ns / 1000ull : mono_ns() / 1000ull);
    if (push_fi) fi_push(push_fi);
    g_busy[slot] = 1;
    OMX_ERRORTYPE e = p_EmptyThisBuffer(g_h, b);
    if (e != OMX_ErrorNone) {
        g_busy[slot] = 0;
        return -2;
    }
    return 0;
}

int main(int argc, char **argv)
{
    setvbuf(stdout, NULL, _IONBF, 0);
    struct sigaction su;
    memset(&su, 0, sizeof(su));
    su.sa_sigaction = dump_sig;
    su.sa_flags = SA_SIGINFO | SA_RESTART;
    sigaction(SIGUSR1, &su, NULL);
    pthread_t g_wd;
    pthread_create(&g_wd, NULL, watchdog, NULL);
    struct sigaction sa;
    memset(&sa, 0, sizeof(sa));
    sa.sa_handler = on_crash;
    sigaction(SIGSEGV, &sa, NULL);
    sigaction(SIGBUS, &sa, NULL);
    {
        const char *hist = getenv("G3_HOLD_HIST");
        if (hist && *hist && strcmp(hist, "0") != 0) g_hold_hist_on = 1;
    }
    const char *inpath = argc > 1 ? argv[1] : "/data/local/tmp/test1080.h264";
    const char *outpath = argc > 2 ? argv[2] : "/data/local/tmp/dec_out.nv12";

    g_core = dlopen("libOmxCore.so", RTLD_NOW | RTLD_GLOBAL);
    if (!g_core) { fprintf(stderr, "dlopen: %s\n", dlerror()); return 1; }
    p_Init = (void *)sym2("OMX_Init", NULL);
    p_Deinit = (void *)sym2("OMX_Deinit", NULL);
    p_GetHandle = (void *)sym2("OMX_GetHandle", NULL);
    p_FreeHandle = (void *)sym2("OMX_FreeHandle", NULL);
    p_GetParameter = (void *)sym2("OMX_GetParameter", "OMXGetParameter");
    p_SetParameter = (void *)sym2("OMX_SetParameter", "OMXSetParameter");
    p_GetState = (void *)sym2("OMX_GetState", "OMXGetState");
    p_SendCommand = (void *)sym2("OMX_SendCommand", "OMXSendCommand");
    p_AllocateBuffer = (void *)sym2("OMX_AllocateBuffer", "OMXAllocateBuffer");
    p_FreeBuffer = (void *)sym2("OMX_FreeBuffer", "OMXFreeBuffer");
    p_EmptyThisBuffer = (void *)sym2("OMX_EmptyThisBuffer", "OMXEmptyThisBuffer");
    p_FillThisBuffer = (void *)sym2("OMX_FillThisBuffer", "OMXFillThisBuffer");
    if (!p_Init || !p_GetHandle || !p_SetParameter || !p_AllocateBuffer) {
        fprintf(stderr, "core API incomplete\n");
        return 1;
    }

    /* Every DUSS entry point needs duss_hal_initialize once. Its argument is a
     * library-private config object; libduml_hal itself passes the static
     * instance at offset 0x100080 (see duss_hal_acquire_qos). We cannot build
     * that struct, but we can hand over the library's own object: the base is
     * dlsym(duss_hal_initialize) - 0x2463c. */
    void *hal = dlopen("libduml_hal.so", RTLD_NOW | RTLD_GLOBAL);
    if (hal) {
        void *pInitHal = dlsym(hal, "duss_hal_initialize");
        if (pInitHal) {
            void *cfg = (char *)pInitHal - 0x2463c + 0x100080;
            int (*pHalInit)(const void *) = (int (*)(const void *))pInitHal;
            if (GUARD() != 0) {
                printf("duss_hal_initialize(lib cfg): crashed\n");
            } else {
                int r = pHalInit(cfg);
                printf("duss_hal_initialize(lib cfg @%p): %d\n", cfg, r);
            }
        }
    } else {
        printf("libduml_hal.so: %s\n", dlerror());
    }

    OMX_ERRORTYPE e = p_Init();
    printf("OMX_Init: %s\n", errname(e));
    if (e != OMX_ErrorNone) return 2;

    OMX_CALLBACKTYPE cbs = { cb_Event, cb_Empty, cb_Fill };
    /* argv[2] selects the codec ("avc" or "hevc"); argv[3] can still override
     * the OMX component name (legacy probe_dec behaviour).  The codec also
     * goes into /data/local/tmp/g3live.codec so mirror.sh can tell whether the
     * running receiver matches the requested one. */
    const char *codec_arg = argc > 2 ? argv[2] : "avc";
    int use_hevc = strcmp(codec_arg, "hevc") == 0;
    const char *comp = argc > 3 ? argv[3]
                                : (use_hevc ? "OMX.dji.video_decoder.hevc.vc8000d"
                                            : "OMX.dji.video_decoder.avc.vc8000d");
    {
        FILE *cf = fopen("/data/local/tmp/g3live.codec", "w");
        if (cf) { fprintf(cf, "%s\n", use_hevc ? "hevc" : "avc"); fclose(cf); }
    }
    printf("g3live: codec=%s component=%s\n",
           use_hevc ? "H.265/HEVC" : "H.264/AVC", comp);
    e = p_GetHandle(&g_h, (OMX_STRING)comp, NULL, &cbs);
    printf("GetHandle %s: %s\n", comp, errname(e));
    if (e != OMX_ErrorNone) return 3;

    /* ports: 0 in (H.264), 1 out (NV12). Ask for the full 1080p geometry and
     * the buffer counts the component already declares. */
    OMX_PARAM_PORTDEFINITIONTYPE pd;
    hdr(&pd, sizeof(pd));
    pd.nPortIndex = 0;
    e = p_GetParameter(g_h, OMX_IndexParamPortDefinition, &pd);
    printf("get port0: %s (%ux%u buf %u size %u)\n", errname(e),
           (unsigned)pd.format.video.nFrameWidth,
           (unsigned)pd.format.video.nFrameHeight,
           (unsigned)pd.nBufferCountActual, (unsigned)pd.nBufferSize);
    OMX_U32 in_bufs = pd.nBufferCountActual;
    OMX_U32 in_size = pd.nBufferSize;

    /* 4 picture buffers are not enough for the VC8000D DPB: the component
     * never decodes with 4 (probe_dec: 4 stalls, 5+ works). Keep 6. */
    OMX_U32 out_bufs = 6, out_size = 0;
    OMX_U32 out_want = argc > 4 ? (OMX_U32)atoi(argv[4]) : 0;
    hdr(&pd, sizeof(pd));
    pd.nPortIndex = 1;
    e = p_GetParameter(g_h, OMX_IndexParamPortDefinition, &pd);
    printf("get port1: %s buf %u size %u\n", errname(e),
           (unsigned)pd.nBufferCountActual, (unsigned)pd.nBufferSize);
    out_size = pd.nBufferSize;
    if (out_want && out_want < 16) out_bufs = out_want;
    printf("out buffers requested: %u x %u\n", (unsigned)out_bufs,
           (unsigned)out_size);

    /* re-state both ports with the geometry we want */
    hdr(&pd, sizeof(pd));
    pd.nPortIndex = 0;
    pd.eDir = OMX_DirInput;
    pd.nBufferCountActual = in_bufs;
    pd.nBufferSize = in_size;
    pd.bEnabled = OMX_TRUE;
    pd.bPopulated = OMX_FALSE;
    pd.eDomain = OMX_PortDomainVideo;
    pd.format.video.nFrameWidth = 1920;
    pd.format.video.nFrameHeight = 1080;
    pd.format.video.nStride = 1920;
    pd.format.video.eCompressionFormat = use_hevc ? OMX_VIDEO_CodingHEVC
                                                  : OMX_VIDEO_CodingAVC;
    pd.format.video.eColorFormat = OMX_COLOR_FormatUnused;
    e = p_SetParameter(g_h, OMX_IndexParamPortDefinition, &pd);
    printf("set port0: %s\n", errname(e));

    hdr(&pd, sizeof(pd));
    pd.nPortIndex = 1;
    pd.eDir = OMX_DirOutput;
    pd.nBufferCountActual = out_bufs;
    pd.nBufferSize = out_size;
    pd.bEnabled = OMX_TRUE;
    pd.bPopulated = OMX_FALSE;
    pd.eDomain = OMX_PortDomainVideo;
    pd.format.video.nFrameWidth = 1920;
    pd.format.video.nFrameHeight = 1080;
    pd.format.video.nStride = 1920;
    pd.format.video.eCompressionFormat = OMX_VIDEO_CodingUnused;
    pd.format.video.eColorFormat = OMX_COLOR_FormatYUV420SemiPlanar;
    e = p_SetParameter(g_h, OMX_IndexParamPortDefinition, &pd);
    printf("set port1: %s\n", errname(e));

    /* Buffers first: in OMX IL the Loaded->Idle transition waits for every
     * non-tunneled port to have its buffers. */
    static OMX_BUFFERHEADERTYPE *inb[8], *outb[8];
    static uint32_t frames_done;
    for (OMX_U32 i = 0; i < in_bufs && i < 8; i++) {
        e = p_AllocateBuffer(g_h, &inb[i], 0, (OMX_PTR)(uintptr_t)i, in_size);
        if (e != OMX_ErrorNone) {
            printf("alloc in[%u]: %s\n", (unsigned)i, errname(e));
            in_bufs = i;
            break;
        }
    }
    for (OMX_U32 i = 0; i < out_bufs && i < 8; i++) {
        e = p_AllocateBuffer(g_h, &outb[i], 1, (OMX_PTR)(uintptr_t)i, out_size);
        if (e != OMX_ErrorNone) {
            printf("alloc out[%u]: %s\n", (unsigned)i, errname(e));
            out_bufs = i;
            break;
        }
    }
    g_inhdr_n = (int)in_bufs;
    for (OMX_U32 i = 0; i < in_bufs; i++) g_inhdr[i] = inb[i];
    g_out_n = (int)out_bufs;
    for (OMX_U32 i = 0; i < out_bufs && i < 8; i++) g_dec_out[i] = outb[i];
    printf("buffers: in %u x %u, out %u x %u\n", (unsigned)in_bufs,
           (unsigned)in_size, (unsigned)out_bufs, (unsigned)out_size);
    if (!in_bufs || !out_bufs) return 4;

    e = p_SendCommand(g_h, OMX_CommandStateSet, OMX_StateIdle, NULL);
    printf("-> Idle: %s\n", errname(e));
    if (!wait_flag(&g_idle_reached, 5000)) printf("   idle timeout\n");

    e = p_SendCommand(g_h, OMX_CommandStateSet, OMX_StateExecuting, NULL);
    printf("-> Executing: %s\n", errname(e));
    if (!wait_flag(&g_exec_reached, 3000)) printf("   executing timeout\n");

    /* ---- renderer: display plane 4 (video, NV12) with hardware CSC ---- */
    const char *rend_comp = getenv("G3_REND_COMP");
    if (!rend_comp || !*rend_comp) rend_comp = "OMX.dji.iv_renderer.yuv.overlay";
    printf("renderer component: %s\n", rend_comp);
    OMX_CALLBACKTYPE rcb = { cb_Event, cb_rend_empty, cb_rend_fill };
    e = p_GetHandle(&g_rend, (OMX_STRING)rend_comp,
                    NULL, &rcb);
    printf("GetHandle renderer: %s\n", errname(e));
    if (e != OMX_ErrorNone) return 7;

    OMX_PARAM_PORTDEFINITIONTYPE rp;
    hdr(&rp, sizeof(rp));
    rp.nPortIndex = 0;
    e = p_GetParameter(g_rend, OMX_IndexParamPortDefinition, &rp);
    printf("renderer port0: %s (%ux%u buf %u size %u)\n", errname(e),
           (unsigned)rp.format.video.nFrameWidth,
           (unsigned)rp.format.video.nFrameHeight,
           (unsigned)rp.nBufferCountActual, (unsigned)rp.nBufferSize);

    hdr(&rp, sizeof(rp));
    rp.nPortIndex = 0;
    rp.eDir = OMX_DirInput;
    rp.nBufferCountActual = out_bufs;
    rp.nBufferSize = 1920u * 1088u * 3u / 2u;
    rp.bEnabled = OMX_TRUE;
    rp.bPopulated = OMX_FALSE;
    rp.eDomain = OMX_PortDomainVideo;
    rp.format.video.nFrameWidth = 1920;
    rp.format.video.nFrameHeight = 1080;
    rp.format.video.nStride = 1920;
    rp.format.video.eCompressionFormat = OMX_VIDEO_CodingUnused;
    rp.format.video.eColorFormat = OMX_COLOR_FormatYUV420SemiPlanar;
    e = p_SetParameter(g_rend, OMX_IndexParamPortDefinition, &rp);
    printf("set renderer port0: %s\n", errname(e));

    static OMX_BUFFERHEADERTYPE *rb[8];
    for (OMX_U32 i = 0; i < out_bufs; i++) {
        e = p_AllocateBuffer(g_rend, &rb[i], 0, (OMX_PTR)(uintptr_t)i,
                             1920u * 1088u * 3u / 2u);
        if (e != OMX_ErrorNone) {
            printf("alloc rend[%u]: %s\n", (unsigned)i, errname(e));
            break;
        }
        g_rend_out[i] = rb[i];
        g_rend_n = (int)i + 1;
    }
    g_exec_reached = 0;
    p_SendCommand(g_rend, OMX_CommandStateSet, OMX_StateIdle, NULL);
    if (!wait_flag(&g_exec_reached, 5000)) printf("   renderer idle timeout\n");
    g_exec_reached = 0;
    p_SendCommand(g_rend, OMX_CommandStateSet, OMX_StateExecuting, NULL);
    if (!wait_flag(&g_exec_reached, 3000)) printf("   renderer exec timeout\n");
    printf("renderer running\n");

    /* Prime every picture buffer: the decoder only starts decoding when it has
     * empty output buffers to write into, otherwise it holds the input AUs
     * forever (looks like "decoder stopped returning input buffers"). */
    for (OMX_U32 i = 0; i < out_bufs; i++) p_FillThisBuffer(g_h, outb[i]);
    printf("primed %u output buffers\n", (unsigned)out_bufs);

    /* ---- live TCP feed: [u32 BE length][Annex-B access unit] ---- */
    int srv = socket(AF_INET, SOCK_STREAM, 0);
    int one = 1;
    setsockopt(srv, SOL_SOCKET, SO_REUSEADDR, &one, sizeof one);
    struct sockaddr_in addr;
    memset(&addr, 0, sizeof addr);
    addr.sin_family = AF_INET;
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    addr.sin_port = htons((uint16_t)(argc > 1 ? atoi(argv[1]) : 9100));
    if (bind(srv, (struct sockaddr *)&addr, sizeof addr) < 0) {
        perror("g3live: bind");
        return 6;
    }
    listen(srv, 1);
    printf("g3live: listening on 127.0.0.1:%d\n", ntohs(addr.sin_port));

    static uint8_t au[1024 * 1024];
    unsigned long long frames = 0, aus = 0;
    double t_first = 0, t_last = 0;

    for (;;) {
        int fd = accept(srv, NULL, NULL);
        if (fd < 0) {
            if (errno == EINTR) continue;
            break;
        }
        setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof one);
        int rcv = 4 * 1024 * 1024;
        setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &rcv, sizeof rcv);
        fi_reset();
        printf("g3live: sender connected\n");

        for (;;) {
            uint8_t lb[4];
            size_t got = 0;
            while (got < 4) {
                ssize_t r = recv(fd, lb + got, 4 - got, 0);
                if (r <= 0) goto closed;
                got += (size_t)r;
            }
            uint32_t w = ((uint32_t)lb[0] << 24) | ((uint32_t)lb[1] << 16) |
                         ((uint32_t)lb[2] << 8) | lb[3];
            /* The top two bits carry the wire protocol: 2 means an 8-byte
             * capture stamp follows the AU.  Protocol 1 (no bits) still works,
             * just without timing. */
            int proto = (int)(w >> 30);
            uint32_t n = w & 0x3FFFFFFFu;
            if (n == 0 || n > sizeof au) {
                printf("g3live: bad AU length %u\n", n);
                goto closed;
            }
            if (proto != g_proto_seen) {
                g_proto_seen = proto;
                printf("g3live: wire protocol %d (%s)\n", proto,
                       proto == 2 ? "capture stamps, timing on" : "no stamps, timing off");
            }
            got = 0;
            while (got < n) {
                ssize_t r = recv(fd, au + got, n - got, 0);
                if (r <= 0) goto closed;
                got += (size_t)r;
            }
            struct frame_info fi;
            int have_fi = 0;
            uint64_t capture_ns = 0;
            uint64_t arrival_ns = mono_ns();
            memset(&fi, 0, sizeof fi);
            if (proto == 2) {
                uint8_t tb[16];
                uint64_t send_ns = 0;
                got = 0;
                while (got < 16) {
                    ssize_t r = recv(fd, tb + got, 16 - got, 0);
                    if (r <= 0) goto closed;
                    got += (size_t)r;
                }
                for (int k = 0; k < 8; k++) capture_ns = (capture_ns << 8) | tb[k];
                for (int k = 8; k < 16; k++) send_ns = (send_ns << 8) | tb[k];
                g_win_au++;
                if (capture_ns) {
                    fi.capture = capture_ns;
                    fi.send = send_ns ? send_ns : capture_ns;
                    fi.arrival = arrival_ns;
                    fi.dup = (capture_ns == g_last_capture);
                    g_last_capture = capture_ns;
                    have_fi = 1;
                    if (fi.dup) {
                        g_win_dup++;
                    } else {
                        /* The offset is the clock difference plus the fastest
                         * transit seen; the window restarts every 10 s so a
                         * slow clock drift cannot poison it forever. */
                        long long d = (long long)arrival_ns - (long long)fi.send;
                        if (!g_off_set || d < g_off_min ||
                            arrival_ns - g_off_at_ns > 10000000000ull) {
                            g_off_min = d;
                            g_off_set = 1;
                            g_off_at_ns = arrival_ns;
                        }
                    }
                }
            } else {
                g_win_au++;
            }

            /* HEVC: parameter sets go in their own codec-config buffer, the
             * way Android hands CSD to a decoder.  VC8000D's HEVC instance does
             * not pick VPS/SPS/PPS out of a picture buffer: with the default
             * dji.omx.vdec.stream.check=0 every AU fails with
             * DUSS_VDEC_PARAM_SET_ERROR, and with the check enabled it only
             * logs "checkResFromStream: vdec not started now".  A buffer with
             * OMX_BUFFERFLAG_CODECCONFIG makes the component run its
             * processDsDecoderBuffer path, which is where the VPS/SPS/PPS are
             * parsed.  AVC keeps the old in-band parameter sets. */
            static uint8_t cfg[4096];
            size_t cfg_n = 0;
            int is_key = 0;
            if (use_hevc) {
                struct nal list[64];
                int nl = split_nals(au, n, list, 64);
                for (int k = 0; k < nl; k++) {
                    if (list[k].n < 2) continue;
                    int t = (list[k].p[0] >> 1) & 0x3F;
                    if (t >= 16 && t <= 23) is_key = 1;
                    if (t < 32 || t > 34) continue;
                    if (cfg_n + 4 + list[k].n > sizeof cfg) break;
                    cfg[cfg_n++] = 0; cfg[cfg_n++] = 0;
                    cfg[cfg_n++] = 0; cfg[cfg_n++] = 1;
                    memcpy(cfg + cfg_n, list[k].p, list[k].n);
                    cfg_n += list[k].n;
                }
            } else {
                /* AVC: an IDR slice is NAL type 5 (0x65 / 0x45 ...). */
                for (size_t i = 0; i + 3 < n; i++)
                    if (au[i] == 0 && au[i + 1] == 0 && au[i + 2] == 1 &&
                        (au[i + 3] & 0x1F) == 5) { is_key = 1; break; }
            }
            /* Stamps are paired with decoded pictures by count, so an AU the
             * component swallows (the priming pair, a picture it cannot decode
             * yet) shifts every later arrival by one frame: measured decode
             * 13 ms instead of 3 ms at 100 fps, for the life of the process.
             * A keyframe is the one place where the pairing is certain, so the
             * queue restarts from it; the few pictures already inside the
             * decoder show up as untimed instead of as bogus timings. */
            if (is_key) fi_reset();
            if (cfg_n && feed_decoder(cfg, cfg_n,
                                      OMX_BUFFERFLAG_CODECCONFIG, 0, NULL) < 0) {
                printf("g3live: decoder stopped returning input buffers\n");
                goto closed;
            }

            /* HEVC pictures are marked as complete frames; the AVC instance
             * batches differently and holds three frames when told the same
             * (measured: 51 ms decode instead of 18), so it keeps the flagless
             * path. */
            /* VC8000D's HEVC instance throws the first codec-config + IRAP pair
             * away while it starts the decoder ("Directly Start Decoder!"), so
             * the stream would stay black until the next keyframe (30 s with
             * the default GOP).  Feed that first pair a second time.
             *
             * The FIFO entry belongs to the copy: the throw-away pair produces
             * no picture, so a stamp pushed with it would shift every later
             * arrival->decode pairing by one frame (measured: decode 13 ms
             * instead of 3 ms at 100 fps, for as long as the process lives). */
            static int hevc_primed;
            int fr;
            if (use_hevc && !hevc_primed && cfg_n) {
                hevc_primed = 1;
                printf("g3live: priming HEVC decoder (codec config + keyframe twice)\n");
                feed_decoder(cfg, cfg_n, OMX_BUFFERFLAG_CODECCONFIG, 0, NULL);
                feed_decoder(au, n, OMX_BUFFERFLAG_ENDOFFRAME, capture_ns, NULL);
                fr = feed_decoder(au, n, OMX_BUFFERFLAG_ENDOFFRAME,
                                  capture_ns, have_fi ? &fi : NULL);
            } else {
                fr = feed_decoder(au, n,
                                  use_hevc ? OMX_BUFFERFLAG_ENDOFFRAME : 0,
                                  capture_ns, have_fi ? &fi : NULL);
            }
            if (fr == -1) {
                printf("g3live: decoder stopped returning input buffers\n");
                goto closed;
            }
            if (fr == -2) printf("g3live: EmptyThisBuffer failed\n");
            aus++;
            if (aus == 1) t_first = now_s();
            t_last = now_s();
            if (arrival_ns - g_win_start_ns >= 2000000000ull)
                stats_line(arrival_ns);
        }
closed:
        close(fd);
        printf("g3live: sender disconnected (%llu AUs, %d frames shown)\n",
               aus, g_rend_done);
    }

    p_SendCommand(g_h, OMX_CommandStateSet, OMX_StateIdle, NULL);
    usleep(200000);
    for (int i = 0; i < g_inhdr_n; i++) p_FreeBuffer(g_h, 0, g_inhdr[i]);
    p_FreeHandle(g_h);
    if (g_rend) p_FreeHandle(g_rend);
    p_Deinit();
    return 0;
}
