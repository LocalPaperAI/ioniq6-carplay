/* cpr_wm - asks the head unit's window manager (weston ivi-window-manager.so, through the unit's own
 * libivi-window-manager-api) to show a surface: the receiver's video surface has no app behind it, so
 * nobody else brings it to the foreground (AppProjection made it a child of its Qt window instead).
 *   cpr_wm fg <display> <surface>      request foreground (display 1 = the main screen)
 *   cpr_wm fga <display> <app-id>      request foreground for an app's own surface (e.g. AppHomeScreen)
 *   cpr_wm vis <surface> <0|1>         visibility
 *   cpr_wm top <surface>               top of its layer
 * Built against the unit's glibc 2.25 and libraries (build.sh); the calls were read from the library. */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

/* the host headers map atoi to a C23 symbol the unit's glibc 2.25 lacks */
static int num(const char *s)
{
	int n = 0, neg = *s == '-';
	for (s += neg; *s >= '0' && *s <= '9'; s++) n = n * 10 + (*s - '0');
	return neg ? -n : n;
}

int iwm_init(void *display);
int iwm_deinit(void);
int iwm_request_fg(int display, int surface);
int iwm_request_fg_with_app_id(int display, const char *app_id);
int iwm_set_surface_visible(int surface, int visible);
int iwm_set_surface_to_top_order_within_layer(int surface);

int main(int argc, char **argv)
{
	if (argc < 3) {
		fprintf(stderr, "usage: cpr_wm fg <display> <surface> | fga <display> <app-id> | vis <surface> <0|1> | top <surface>\n");
		return 2;
	}
	if (!iwm_init(NULL)) {
		fprintf(stderr, "cpr_wm: iwm_init failed (no Wayland display?)\n");
		return 1;
	}
	int a = num(argv[2]), b = argc > 3 ? num(argv[3]) : 0, rc = 0;
	if (!strcmp(argv[1], "fg") && argc > 3) rc = iwm_request_fg(a, b);
	else if (!strcmp(argv[1], "fga") && argc > 3) rc = iwm_request_fg_with_app_id(a, argv[3]);
	else if (!strcmp(argv[1], "vis") && argc > 3) rc = iwm_set_surface_visible(a, b);
	else if (!strcmp(argv[1], "top")) rc = iwm_set_surface_to_top_order_within_layer(a);
	else { fprintf(stderr, "cpr_wm: unknown command %s\n", argv[1]); return 2; }
	usleep(200000); /* the request is flushed; give the compositor a moment before the connection goes */
	iwm_deinit();
	printf("cpr_wm %s %d %d -> %d\n", argv[1], a, b, rc);
	return rc ? 0 : 1;
}
