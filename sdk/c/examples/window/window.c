/* SPDX-License-Identifier: MIT */
/*
 * CWindow: a window painted pixel by pixel through <poweros/window.h> - a
 * gradient that moves, painted again at the window's size when it is
 * sized, with a square where each click was. The close gadget, `q` or
 * Ctrl-C end it; `CWindow 100` ends it by itself after 100 frames. Each
 * event is said on the output.
 */
#include <poweros/window.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <time.h>

static const char version[] __attribute__((section(".version"), used)) =
    "\0$VER: CWindow 1.0 (03.12.2026)\r\n";

static int width = 480, height = 320;
static uint32_t *pixels;

struct dot {
    int x, y;
};
static struct dot dots[64];
static int n_dots;

static double now(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return ts.tv_sec + ts.tv_nsec / 1e9;
}

/* One frame into `pixels`, BGRA in memory: 0xAARRGGBB as a word. */
static void paint(int frame)
{
    for (int y = 0; y < height; y++) {
        uint32_t *row = pixels + (size_t)y * width;
        for (int x = 0; x < width; x++) {
            unsigned r = (unsigned)(x * 255 / width + frame) & 0xFF;
            unsigned g = (unsigned)(y * 255 / height) & 0xFF;
            unsigned b = (unsigned)(255 - ((x + y + frame * 2) & 0xFF));
            row[x] = 0xFF000000u | r << 16 | g << 8 | b;
        }
    }
    for (int i = 0; i < n_dots; i++) {
        for (int y = dots[i].y - 5; y <= dots[i].y + 5; y++)
            for (int x = dots[i].x - 5; x <= dots[i].x + 5; x++)
                if (x >= 0 && y >= 0 && x < width && y < height)
                    pixels[(size_t)y * width + x] = 0xFFFFFFFFu;
    }
}

int main(int argc, char **argv)
{
    int frames = argc > 1 ? atoi(argv[1]) : -1;
    poweros_window *w = poweros_window_open("C paints", width, height, POWEROS_WINDOW_RESIZABLE);
    if (!w) {
        fprintf(stderr, "CWindow: no window\n");
        return 20;
    }
    poweros_window_size(w, &width, &height);
    printf("window %dx%d\n", width, height);
    pixels = malloc((size_t)width * height * 4);
    double start = now();
    int frame = 0;
    for (; frames < 0 || frame < frames; frame++) {
        paint(frame);
        poweros_window_blit(w, pixels, (size_t)width * 4, POWEROS_PIXEL_BGRA32, 0, 0, width, height);
        struct poweros_event e;
        int quit = 0;
        while (poweros_window_next_event(w, &e, frames < 0 ? 16 : 0)) {
            switch (e.type) {
            case POWEROS_EVENT_CLOSE:
                printf("close\n");
                quit = 1;
                break;
            case POWEROS_EVENT_RESIZE:
                printf("resize %dx%d\n", e.x, e.y);
                width = e.x;
                height = e.y;
                free(pixels);
                pixels = malloc((size_t)width * height * 4);
                break;
            case POWEROS_EVENT_MOUSE_BUTTON:
                printf("button 0x%x at %d,%d\n", e.code, e.x, e.y);
                if (e.code == POWEROS_BUTTON_LEFT_DOWN && n_dots < 64)
                    dots[n_dots++] = (struct dot){ e.x, e.y };
                break;
            case POWEROS_EVENT_WHEEL:
                printf("wheel %d,%d\n", e.wheel_x, e.wheel_y);
                break;
            case POWEROS_EVENT_KEY:
                printf("key 0x%x qualifier 0x%x\n", e.code, e.qualifier);
                break;
            case POWEROS_EVENT_CHAR:
                printf("char '%c'\n", e.code);
                if (e.code == 'q')
                    quit = 1;
                break;
            case POWEROS_EVENT_ACTIVE:
                printf("active\n");
                break;
            case POWEROS_EVENT_INACTIVE:
                printf("inactive\n");
                break;
            default:
                break;
            }
            fflush(stdout);
            if (quit)
                break;
        }
        if (quit)
            break;
    }
    double took = now() - start;
    printf("%d frames of %dx%d in %.2f s: %.1f a second\n", frame, width, height, took, took > 0 ? frame / took : 0);
    poweros_window_close(w);
    free(pixels);
    return 0;
}
