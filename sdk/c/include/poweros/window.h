/* SPDX-License-Identifier: MIT */
/*
 * <poweros/window.h>: a window of PowerOS's screen to put pixels in, and
 * what happens to it - for a program that paints its own, with no toolkit
 * in between. The layer answers it (sdk/c/poweros/window.zig), over
 * intuition.library and graphics.library.
 *
 *     poweros_window *w = poweros_window_open("Hello", 640, 480, POWEROS_WINDOW_RESIZABLE);
 *     poweros_window_blit(w, pixels, 640 * 4, POWEROS_PIXEL_BGRA32, 0, 0, 640, 480);
 *     struct poweros_event e;
 *     while (poweros_window_next_event(w, &e, -1) && e.type != POWEROS_EVENT_CLOSE)
 *         ;
 *     poweros_window_close(w);
 *
 * Coordinates are the inside's: (0, 0) is its top left corner, inside the
 * border. The windows a program leaves open are closed when it ends.
 */
#ifndef POWEROS_WINDOW_H
#define POWEROS_WINDOW_H

#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct poweros_window poweros_window;

/* poweros_window_open's flags: a size gadget, the user may size it. */
#define POWEROS_WINDOW_RESIZABLE 1u

/* Pixel formats, 32 bits each: the bytes in memory, first to last. */
#define POWEROS_PIXEL_RGBA32 0
#define POWEROS_PIXEL_BGRA32 1

/* What happened (struct poweros_event's type). */
enum {
    POWEROS_EVENT_NONE = 0,
    /* The close gadget: the window is not closed, that is the program's. */
    POWEROS_EVENT_CLOSE = 1,
    /* Its inside is now x by y. */
    POWEROS_EVENT_RESIZE = 2,
    /* The pointer at x, y. */
    POWEROS_EVENT_MOUSE_MOVE = 3,
    /* A button: code POWEROS_BUTTON_*. */
    POWEROS_EVENT_MOUSE_BUTTON = 4,
    /* The wheel turned: wheel_y notches down (up negative), wheel_x right. */
    POWEROS_EVENT_WHEEL = 5,
    /* A key: code its raw key, POWEROS_KEY_UP set when it went up. */
    POWEROS_EVENT_KEY = 6,
    /* A key that types a character: code the character, Latin-1. */
    POWEROS_EVENT_CHAR = 7,
    /* It became the active window, or stopped being it. */
    POWEROS_EVENT_ACTIVE = 8,
    POWEROS_EVENT_INACTIVE = 9,
};

/* The buttons, down and up. */
#define POWEROS_BUTTON_LEFT_DOWN 0x68
#define POWEROS_BUTTON_LEFT_UP 0xE8
#define POWEROS_BUTTON_RIGHT_DOWN 0x69
#define POWEROS_BUTTON_RIGHT_UP 0xE9
#define POWEROS_BUTTON_MIDDLE_DOWN 0x6A
#define POWEROS_BUTTON_MIDDLE_UP 0xEA

/* A raw key's code that went up. */
#define POWEROS_KEY_UP 0x80

/* The qualifiers held (struct poweros_event's qualifier). */
#define POWEROS_QUAL_LSHIFT 0x0001
#define POWEROS_QUAL_RSHIFT 0x0002
#define POWEROS_QUAL_CAPSLOCK 0x0004
#define POWEROS_QUAL_CONTROL 0x0008
#define POWEROS_QUAL_LALT 0x0010
#define POWEROS_QUAL_RALT 0x0020
#define POWEROS_QUAL_LCOMMAND 0x0040
#define POWEROS_QUAL_RCOMMAND 0x0080

struct poweros_event {
    int type;
    unsigned code;
    unsigned qualifier;
    /* Where the pointer was; the new size for POWEROS_EVENT_RESIZE. */
    int x, y;
    int wheel_x, wheel_y;
};

/* A window on the default screen, its inside width by height, in the
 * middle of the screen; null when it could not be opened. */
poweros_window *poweros_window_open(const char *title, int width, int height, unsigned flags);
void poweros_window_close(poweros_window *window);

/* A new title for it (copied). */
void poweros_window_set_title(poweros_window *window, const char *title);

/* Its inside's size now. */
void poweros_window_size(poweros_window *window, int *width, int *height);

/* width by height pixels from `pixels`, rows `pitch` bytes apart, put at
 * (x, y) of the inside and cut to it. */
void poweros_window_blit(poweros_window *window, const void *pixels, size_t pitch, int format, int x, int y, int width, int height);

/* The next thing that happened, waiting up to timeout_ms for it (-1 as
 * long as it takes, 0 not at all): 1 with *event filled in, 0 when
 * nothing did. */
int poweros_window_next_event(poweros_window *window, struct poweros_event *event, int timeout_ms);

#ifdef __cplusplus
}
#endif

#endif
