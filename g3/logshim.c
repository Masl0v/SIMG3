// logshim - make Android log output visible without logcat.
//
// The goggles image has no /system/bin/logcat, and the OMX components report
// every failure through __android_log_print. Preloading this shim puts those
// messages on stderr instead, which is the only way to see what the display
// sink or the decoder refuses to do.
//
// build: $CC -shared -fPIC -O2 -o liblogshim.so logshim.c
// use:   LD_PRELOAD=/data/local/tmp/libfake_inotify.so:/data/local/tmp/liblogshim.so
#define _GNU_SOURCE
#include <stdarg.h>
#include <stdio.h>
#include <string.h>

static const char *prio_name(int p)
{
    switch (p) {
    case 2: return "V";
    case 3: return "D";
    case 4: return "I";
    case 5: return "W";
    case 6: return "E";
    case 7: return "F";
    default: return "?";
    }
}

static void emit(int prio, const char *tag, const char *msg)
{
    fprintf(stderr, "LOGCAT %s/%-24s %s\n", prio_name(prio),
            tag ? tag : "-", msg ? msg : "");
}

int __android_log_print(int prio, const char *tag, const char *fmt, ...)
{
    char buf[4096];
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(buf, sizeof buf, fmt, ap);
    va_end(ap);
    emit(prio, tag, buf);
    return (int)strlen(buf);
}

int __android_log_write(int prio, const char *tag, const char *msg)
{
    emit(prio, tag, msg);
    return msg ? (int)strlen(msg) : 0;
}

int __android_log_vprint(int prio, const char *tag, const char *fmt, va_list ap)
{
    char buf[4096];
    vsnprintf(buf, sizeof buf, fmt, ap);
    emit(prio, tag, buf);
    return (int)strlen(buf);
}

int __android_log_buf_write(int bufid, int prio, const char *tag,
                            const char *msg)
{
    (void)bufid;
    emit(prio, tag, msg);
    return msg ? (int)strlen(msg) : 0;
}

int __android_log_buf_print(int bufid, int prio, const char *tag,
                            const char *fmt, ...)
{
    (void)bufid;
    char buf[4096];
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(buf, sizeof buf, fmt, ap);
    va_end(ap);
    emit(prio, tag, buf);
    return (int)strlen(buf);
}
