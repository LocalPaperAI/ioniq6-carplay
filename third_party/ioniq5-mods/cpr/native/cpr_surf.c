/* cpr_surf - a full-screen IVI surface with a plain shared-memory picture, which logs the touches it gets.
 * The probe for "can a process of ours own the screen": the head unit's compositor is weston's ivi-shell
 * (no wl_shell, so the unit's waylandsink cannot show anything); a client gets an IVI surface id from
 * ivi_application, then asks the window manager for the foreground (iwm_request_fg, as cpr_wm does).
 *   cpr_surf <ivi-surface-id> [seconds] [rgb-hex]
 * No Wayland headers on the build host or in the firmware: the requests are the core protocol's opcodes,
 * the interfaces are the ones libwayland-client / libwayland-ivi export. Built against the unit's libs. */
#include <errno.h>
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/syscall.h>
#include <time.h>
#include <unistd.h>
#include <sys/select.h>

struct wl_interface { const char *name; int version; };
struct wl_proxy;
struct wl_display;
extern const struct wl_interface wl_registry_interface, wl_compositor_interface, wl_shm_interface,
	wl_shm_pool_interface, wl_buffer_interface, wl_surface_interface, wl_seat_interface, wl_touch_interface;
extern const struct wl_interface ivi_application_interface, ivi_surface_interface;
struct wl_display *wl_display_connect(const char *name);
int wl_display_roundtrip(struct wl_display *);
int wl_display_dispatch(struct wl_display *);
int wl_display_flush(struct wl_display *);
int wl_display_get_fd(struct wl_display *);
int wl_display_dispatch_pending(struct wl_display *);
struct wl_proxy *wl_proxy_marshal_constructor(struct wl_proxy *, uint32_t opcode, const struct wl_interface *, ...);
struct wl_proxy *wl_proxy_marshal_constructor_versioned(struct wl_proxy *, uint32_t opcode,
							 const struct wl_interface *, uint32_t version, ...);
void wl_proxy_marshal(struct wl_proxy *, uint32_t opcode, ...);
int wl_proxy_add_listener(struct wl_proxy *, void (**impl)(void), void *data);
int iwm_init(void *display);
int iwm_request_fg(int display, int surface);
int iwm_set_surface_to_top_order_within_layer(int surface);

static struct wl_proxy *compositor, *shm, *ivi_app, *seat;
static unsigned touches;

static double now(void)
{
	struct timespec t;
	clock_gettime(CLOCK_MONOTONIC, &t);
	return t.tv_sec + t.tv_nsec / 1e9;
}

static void global(void *d, struct wl_proxy *reg, uint32_t name, const char *iface, uint32_t ver)
{
	(void)d;
	if (!strcmp(iface, "wl_compositor")) compositor = wl_proxy_marshal_constructor_versioned(reg, 0, &wl_compositor_interface, 1, name, iface, 1, NULL);
	else if (!strcmp(iface, "wl_shm")) shm = wl_proxy_marshal_constructor_versioned(reg, 0, &wl_shm_interface, 1, name, iface, 1, NULL);
	else if (!strcmp(iface, "ivi_application")) ivi_app = wl_proxy_marshal_constructor_versioned(reg, 0, &ivi_application_interface, 1, name, iface, 1, NULL);
	else if (!strcmp(iface, "wl_seat") && !seat) seat = wl_proxy_marshal_constructor_versioned(reg, 0, &wl_seat_interface, ver < 3 ? ver : 3, name, iface, ver < 3 ? ver : 3, NULL);
}
static void global_remove(void *d, struct wl_proxy *reg, uint32_t name) { (void)d; (void)reg; (void)name; }
static void *registry_listener[] = {(void *)global, (void *)global_remove};

/* wl_touch events: down, up, motion, frame, cancel */
static void t_down(void *d, struct wl_proxy *t, uint32_t serial, uint32_t time, struct wl_proxy *s, int32_t id, int32_t x, int32_t y)
{ (void)d; (void)t; (void)serial; (void)s; touches++; printf("touch down id %d at %.1f,%.1f (t %u)\n", id, x / 256.0, y / 256.0, time); fflush(stdout); }
static void t_up(void *d, struct wl_proxy *t, uint32_t serial, uint32_t time, int32_t id)
{ (void)d; (void)t; (void)serial; printf("touch up id %d (t %u)\n", id, time); fflush(stdout); }
static void t_motion(void *d, struct wl_proxy *t, uint32_t time, int32_t id, int32_t x, int32_t y)
{ (void)d; (void)t; (void)time; printf("touch motion id %d %.1f,%.1f\n", id, x / 256.0, y / 256.0); }
static void t_frame(void *d, struct wl_proxy *t) { (void)d; (void)t; }
static void t_cancel(void *d, struct wl_proxy *t) { (void)d; (void)t; printf("touch cancel\n"); }
static void *touch_listener[] = {(void *)t_down, (void *)t_up, (void *)t_motion, (void *)t_frame, (void *)t_cancel, NULL, NULL};

/* wl_seat events: capabilities, name */
static struct wl_proxy *touch;
static void seat_caps(void *d, struct wl_proxy *s, uint32_t caps)
{
	(void)d;
	printf("seat capabilities 0x%x\n", caps);
	if ((caps & 4) && !touch) { /* WL_SEAT_CAPABILITY_TOUCH */
		touch = wl_proxy_marshal_constructor(s, 2, &wl_touch_interface, NULL);
		wl_proxy_add_listener(touch, (void (**)(void))touch_listener, NULL);
	}
}
static void seat_name(void *d, struct wl_proxy *s, const char *n) { (void)d; (void)s; printf("seat %s\n", n); }
static void *seat_listener[] = {(void *)seat_caps, (void *)seat_name};

static unsigned hexval(const char *s)
{
	unsigned v = 0;
	for (; *s; s++) v = v * 16 + (unsigned)(*s <= '9' ? *s - '0' : (*s | 32) - 'a' + 10);
	return v;
}
static int decnum(const char *s) { int n = 0; for (; *s >= '0' && *s <= '9'; s++) n = n * 10 + *s - '0'; return n; }

int main(int argc, char **argv)
{
	if (argc < 2) { fprintf(stderr, "usage: cpr_surf <ivi-surface-id> [seconds] [rgb-hex]\n"); return 2; }
	int id = decnum(argv[1]), secs = argc > 2 ? decnum(argv[2]) : 20;
	unsigned rgb = argc > 3 ? hexval(argv[3]) : 0x203040;
	const int W = 1920, H = 720, stride = W * 4, size = stride * H;
	struct wl_display *dpy = wl_display_connect(NULL);
	if (!dpy) { printf("no Wayland display (XDG_RUNTIME_DIR?)\n"); return 1; }
	struct wl_proxy *reg = wl_proxy_marshal_constructor((struct wl_proxy *)dpy, 1, &wl_registry_interface, NULL);
	wl_proxy_add_listener(reg, (void (**)(void))registry_listener, NULL);
	wl_display_roundtrip(dpy);
	printf("globals: compositor %s, shm %s, ivi_application %s, seat %s\n", compositor ? "yes" : "NO",
	       shm ? "yes" : "NO", ivi_app ? "yes" : "NO", seat ? "yes" : "NO");
	if (!compositor || !shm || !ivi_app) return 1;
	if (seat) wl_proxy_add_listener(seat, (void (**)(void))seat_listener, NULL);
	int fd = (int)syscall(SYS_memfd_create, "cpr_surf", 0);
	if (fd < 0 || ftruncate(fd, size) < 0) { printf("memfd failed: %s\n", strerror(errno)); return 1; }
	uint32_t *px = mmap(NULL, (size_t)size, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
	if (px == MAP_FAILED) return 1;
	for (int y = 0; y < H; y++)
		for (int x = 0; x < W; x++) /* the colour with a white frame and a cross, to see it is all on screen */
			px[y * W + x] = (x < 8 || y < 8 || x >= W - 8 || y >= H - 8 || x == y * W / H || x == W - 1 - y * W / H) ? 0xffffffffu : (0xff000000u | rgb);
	struct wl_proxy *pool = wl_proxy_marshal_constructor(shm, 0, &wl_shm_pool_interface, NULL, fd, size);
	struct wl_proxy *buf = wl_proxy_marshal_constructor(pool, 0, &wl_buffer_interface, NULL, 0, W, H, stride, 0 /* ARGB8888 */);
	struct wl_proxy *surf = wl_proxy_marshal_constructor(compositor, 0, &wl_surface_interface, NULL);
	struct wl_proxy *isurf = wl_proxy_marshal_constructor(ivi_app, 0, &ivi_surface_interface, (uint32_t)id, surf, NULL);
	(void)isurf;
	wl_proxy_marshal(surf, 1, buf, 0, 0);	/* attach */
	wl_proxy_marshal(surf, 2, 0, 0, W, H);	/* damage */
	wl_proxy_marshal(surf, 6);		/* commit */
	wl_display_roundtrip(dpy);
	printf("surface %d committed %dx%d\n", id, W, H);
	if (iwm_init(NULL)) {
		iwm_request_fg(1, id);
		iwm_set_surface_to_top_order_within_layer(id);
		printf("requested foreground on display 1\n");
	} else printf("iwm_init failed - no foreground request\n");
	fflush(stdout);
	double end = now() + secs;
	while (now() < end) {
		wl_display_flush(dpy);
		struct timeval tv = {0, 200000};
		fd_set r;
		FD_ZERO(&r);
		FD_SET(wl_display_get_fd(dpy), &r);
		if (select(wl_display_get_fd(dpy) + 1, &r, NULL, NULL, &tv) > 0) wl_display_dispatch(dpy);
		else wl_display_dispatch_pending(dpy);
	}
	printf("done after %d s, %u touches\n", secs, touches);
	return 0;
}
