// Puntatore virtuale Wayland per scripts/gui-check.sh.
// Uso: vp [larghezza altezza] (default 1000 700)
// Comandi su stdin:
//   m <x> <y>   spostamento assoluto
//   d / u       pulsante sinistro (BTN_LEFT) giù / su
//   rd / ru     pulsante destro (BTN_RIGHT) giù / su
//   w <dy>      rotella verticale
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <wayland-client.h>
#include "vp.h"

static struct wl_seat *seat;
static struct zwlr_virtual_pointer_manager_v1 *mgr;

static void on_global(void *d, struct wl_registry *r, uint32_t n, const char *iface, uint32_t v) {
    (void)d;
    (void)v;
    if (!strcmp(iface, "wl_seat"))
        seat = wl_registry_bind(r, n, &wl_seat_interface, 1);
    else if (!strcmp(iface, "zwlr_virtual_pointer_manager_v1"))
        mgr = wl_registry_bind(r, n, &zwlr_virtual_pointer_manager_v1_interface, 1);
}

static void on_remove(void *d, struct wl_registry *r, uint32_t n) {
    (void)d;
    (void)r;
    (void)n;
}

static const struct wl_registry_listener reg_listener = { on_global, on_remove };

int main(int argc, char **argv) {
    uint32_t ext_w = 1000, ext_h = 700;
    if (argc >= 3) {
        ext_w = (uint32_t)atoi(argv[1]);
        ext_h = (uint32_t)atoi(argv[2]);
    }
    struct wl_display *d = wl_display_connect(NULL);
    if (!d) return 1;
    wl_registry_add_listener(wl_display_get_registry(d), &reg_listener, NULL);
    wl_display_roundtrip(d);
    if (!mgr) return 2;

    struct zwlr_virtual_pointer_v1 *p = zwlr_virtual_pointer_manager_v1_create_virtual_pointer(mgr, seat);
    wl_display_roundtrip(d);

    char line[64];
    unsigned t = 1;
    int x = 0, y = 0, dy = 0;
    while (fgets(line, sizeof line, stdin)) {
        if (sscanf(line, "m %d %d", &x, &y) == 2) {
            zwlr_virtual_pointer_v1_motion_absolute(p, t++, (uint32_t)x, (uint32_t)y, ext_w, ext_h);
        } else if (line[0] == 'r' && line[1] == 'd') {
            zwlr_virtual_pointer_v1_button(p, t++, 0x111, 1);
        } else if (line[0] == 'r' && line[1] == 'u') {
            zwlr_virtual_pointer_v1_button(p, t++, 0x111, 0);
        } else if (line[0] == 'd') {
            zwlr_virtual_pointer_v1_button(p, t++, 0x110, 1);
        } else if (line[0] == 'u') {
            zwlr_virtual_pointer_v1_button(p, t++, 0x110, 0);
        } else if (sscanf(line, "w %d", &dy) == 1) {
            zwlr_virtual_pointer_v1_axis(p, t++, 0, wl_fixed_from_int(dy));
        } else {
            continue;
        }
        zwlr_virtual_pointer_v1_frame(p);
        wl_display_roundtrip(d);
        usleep(12000);
    }
    return 0;
}
