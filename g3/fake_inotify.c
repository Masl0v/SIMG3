// fake_inotify - LD_PRELOAD stub for libcodec_debug_hub.so.
//
// The decoder's debug hub calls inotify_add_watch() while starting and aborts
// the process if the call fails. We do not use its dump hook, so the call is
// simply made to succeed and nothing else happens.
//
// Build: $CC -shared -fPIC -O2 -o libfake_inotify.so fake_inotify.c
// Use:   LD_PRELOAD=/data/local/tmp/libfake_inotify.so:/data/local/tmp/liblogshim.so

#define _GNU_SOURCE
#include <stdint.h>

int inotify_add_watch(int fd, const char *pathname, uint32_t mask)
{
    (void)fd;
    (void)pathname;
    (void)mask;
    return 1;
}

int inotify_rm_watch(int fd, int wd)
{
    (void)fd;
    (void)wd;
    return 0;
}
