// uialpha - clear the alpha byte of the goggles' UI layers (VOP0 plane 5 gfx0
// and plane 6 gfx1), so the video plane (order 0) shows through.
//
// The stock UI repaints gfx0 with alpha 255 every time a button is pressed,
// which hides our video. The alpha keeper in mirror.sh runs
//   uialpha 1 0             once (e.g. while streaming)
// every two seconds, or
//   uialpha 6 1000          six passes, one per second (after leaving the menu).
//
// Usage: uialpha [passes] [interval_ms]      (defaults: 1 and 0)
//
// Build (NDK r27c):
//   CC=.../aarch64-linux-android30-clang
//   $CC -O2 -o uialpha uialpha.c

#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>

#define PLANES_FIRST 5
#define PLANES_LAST 6

struct plane {
    const char *name;
    unsigned long phy;
    int w, h;
    int found;
};

static struct plane g_planes[2] = {
    { "gfx0", 0, 0, 0, 0 },
    { "gfx1", 0, 0, 0, 0 },
};

/* /proc/display/plane has "plane N - name:" blocks with "res: WxH" and
 * "phy: 0x...". The address changes when the display is reconfigured, so it is
 * read fresh on every pass. */
static void read_planes(void)
{
    FILE *f = fopen("/proc/display/plane", "r");
    if (!f)
        return;
    char line[512];
    int cur = -1;
    for (int i = 0; i < 2; i++) {
        g_planes[i].found = 0;
        g_planes[i].phy = 0;
        g_planes[i].w = g_planes[i].h = 0;
    }
    while (fgets(line, sizeof(line), f)) {
        int n = -1;
        char name[32];
        if (sscanf(line, " plane %d - %31[^: ]", &n, name) == 2) {
            cur = -1;
            if (n >= PLANES_FIRST && n <= PLANES_LAST) {
                for (int i = 0; i < 2; i++)
                    if (strcmp(name, g_planes[i].name) == 0) { cur = i; break; }
            }
            continue;
        }
        if (cur < 0)
            continue;
        struct plane *p = &g_planes[cur];
        /* "frame : res: 1920x1080, fmt: argb8888, idx: 0, phy: 0x..." is one
         * line, so both fields are read from it. */
        char *at = strstr(line, "res: ");
        if (at)
            sscanf(at + 5, "%dx%d", &p->w, &p->h);
        at = strstr(line, "phy: 0x");
        if (at) {
            p->phy = strtoul(at + 7, NULL, 16);
            p->found = p->phy != 0 && p->w > 0 && p->h > 0;
        }
    }
    fclose(f);
}

static void clear_plane(struct plane *p)
{
    size_t bytes = (size_t)p->w * (size_t)p->h * 4;
    int fd = open("/dev/mem", O_RDWR | O_DSYNC | O_CLOEXEC);
    if (fd < 0) {
        fprintf(stderr, "uialpha: open /dev/mem: %s\n", strerror(errno));
        exit(1);
    }
    void *map = mmap(NULL, bytes, PROT_READ | PROT_WRITE, MAP_SHARED, fd, (off_t)p->phy);
    close(fd);
    if (map == MAP_FAILED) {
        fprintf(stderr, "uialpha: mmap %s 0x%lx: %s\n", p->name, p->phy, strerror(errno));
        exit(1);
    }
    uint8_t *px = (uint8_t *)map;
    for (size_t i = 3; i < bytes; i += 4)
        px[i] = 0;
    __sync_synchronize();
    munmap(map, bytes);
}

static void do_pass(int pass)
{
    read_planes();
    for (int i = 0; i < 2; i++) {
        struct plane *p = &g_planes[i];
        if (!p->found) {
            fprintf(stderr, "uialpha: %s: no frame\n", p->name);
            continue;
        }
        clear_plane(p);
        printf("uialpha: %s 0x%lx alpha cleared (pass %d)\n", p->name, p->phy, pass);
    }
    fflush(stdout);
}

int main(int argc, char **argv)
{
    int passes = argc > 1 ? atoi(argv[1]) : 1;
    int interval_ms = argc > 2 ? atoi(argv[2]) : 0;
    if (passes < 1)
        passes = 1;
    if (interval_ms < 0)
        interval_ms = 0;
    for (int i = 1; i <= passes; i++) {
        do_pass(i);
        if (i < passes && interval_ms > 0)
            usleep((useconds_t)interval_ms * 1000);
    }
    return 0;
}
