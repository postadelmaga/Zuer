// Tastiera virtuale Wayland per scripts/gui-check.sh.
// Legge righe da stdin:
//   k <evdev>   pressione + rilascio
//   d <evdev>   pressione
//   u <evdev>   rilascio
//   m <mask>    modificatori xkb (1=Shift, 4=Ctrl)
// Compila la keymap US in memoria tramite libxkbcommon (nessun file .xkb nel repo).
#define _GNU_SOURCE
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <sys/mman.h>
#include <wayland-client.h>
#include <xkbcommon/xkbcommon.h>
#include "vk.h"

static struct wl_seat *seat;
static struct zwp_virtual_keyboard_manager_v1 *mgr;

static void on_global(void *d, struct wl_registry *r, uint32_t n, const char *iface, uint32_t v) {
    (void)d;
    (void)v;
    if (!strcmp(iface, "wl_seat"))
        seat = wl_registry_bind(r, n, &wl_seat_interface, 1);
    else if (!strcmp(iface, "zwp_virtual_keyboard_manager_v1"))
        mgr = wl_registry_bind(r, n, &zwp_virtual_keyboard_manager_v1_interface, 1);
}

static void on_remove(void *d, struct wl_registry *r, uint32_t n) {
    (void)d;
    (void)r;
    (void)n;
}

static const struct wl_registry_listener reg_listener = { on_global, on_remove };

int main(void) {
    struct wl_display *d = wl_display_connect(NULL);
    if (!d) return 1;
    wl_registry_add_listener(wl_display_get_registry(d), &reg_listener, NULL);
    wl_display_roundtrip(d);
    if (!seat || !mgr) return 2;

    struct xkb_context *ctx = xkb_context_new(XKB_CONTEXT_NO_FLAGS);
    if (!ctx) return 3;
    struct xkb_rule_names names = { .layout = "us" };
    struct xkb_keymap *km = xkb_keymap_new_from_names(ctx, &names, XKB_KEYMAP_COMPILE_NO_FLAGS);
    if (!km) return 4;
    char *km_str = xkb_keymap_get_as_string(km, XKB_KEYMAP_FORMAT_TEXT_V1);
    if (!km_str) return 5;
    size_t km_len = strlen(km_str) + 1;

    int fd = memfd_create("zuer-gui-check-km", 0);
    if (fd < 0) return 6;
    if (write(fd, km_str, km_len) != (ssize_t)km_len) return 7;
    free(km_str);
    xkb_keymap_unref(km);
    xkb_context_unref(ctx);

    struct zwp_virtual_keyboard_v1 *k = zwp_virtual_keyboard_manager_v1_create_virtual_keyboard(mgr, seat);
    zwp_virtual_keyboard_v1_keymap(k, 1, fd, (uint32_t)km_len);
    close(fd);
    wl_display_roundtrip(d);

    char line[64];
    unsigned t = 1;
    int val = 0;
    while (fgets(line, sizeof line, stdin)) {
        if (sscanf(line, "k %d", &val) == 1) {
            zwp_virtual_keyboard_v1_key(k, t++, (uint32_t)val, 1);
            wl_display_roundtrip(d);
            usleep(12000);
            zwp_virtual_keyboard_v1_key(k, t++, (uint32_t)val, 0);
            wl_display_roundtrip(d);
        } else if (sscanf(line, "d %d", &val) == 1) {
            zwp_virtual_keyboard_v1_key(k, t++, (uint32_t)val, 1);
            wl_display_roundtrip(d);
        } else if (sscanf(line, "u %d", &val) == 1) {
            zwp_virtual_keyboard_v1_key(k, t++, (uint32_t)val, 0);
            wl_display_roundtrip(d);
        } else if (sscanf(line, "m %d", &val) == 1) {
            zwp_virtual_keyboard_v1_modifiers(k, (uint32_t)val, 0, 0, 0);
            wl_display_roundtrip(d);
        }
    }
    return 0;
}
