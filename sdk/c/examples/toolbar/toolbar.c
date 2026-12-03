/* SPDX-License-Identifier: MIT */
/*
 * CToolbar: a browser's window through <poweros/sys.h> alone - the SDK's
 * own calls from C. A window object (windowclass) holds a layout: a row
 * of Back, Forward and Reload buttons and an address field, and under it
 * a canvas the program paints - a gradient where a page would be. What
 * happens is said on the output: the buttons, an address entered, the
 * pointer pressed, dragged and let go on the canvas, its moves over it,
 * the wheel, the keys, the window sized (the canvas is made anew at its
 * size and painted again). The close gadget ends it.
 */
#include <poweros/sys.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

static const char version[] __attribute__((section(".version"), used)) =
    "\0$VER: CToolbar 1.0 (03.12.2026)\r\n";

enum { ID_BACK = 1, ID_FORWARD, ID_RELOAD, ID_ADDRESS, ID_CANVAS };

static struct IntuitionBase *ib;
static struct GraphicsBase *gb;

#define TAG(t, d) { (t), (uintptr_t)(d) }
#define END { TAG_DONE, 0 }

static struct Object *button(const char *label, int id)
{
    struct TagItem tags[] = { TAG(GA_Text, label), TAG(GA_ID, id), TAG(GA_RelVerify, 1), END };
    return NewObjectTagList(ib, NULL, FRBUTTONCLASS, tags);
}

static uintptr_t attr(uint32_t tag, struct Object *o)
{
    uintptr_t value = 0;
    GetAttr(ib, tag, o, &value);
    return value;
}

/* The canvas's picture painted again, all of it: a gradient, moved on by
 * `frame`, BGRA as the screen takes it. */
static void paint(struct Object *canvas, struct Window *window, int frame)
{
    int w = (int)attr(CANVAS_Width, canvas), h = (int)attr(CANVAS_Height, canvas);
    struct RastPort *rp = (struct RastPort *)attr(CANVAS_RastPort, canvas);
    static uint32_t row[4096];
    if (w > 4096)
        w = 4096;
    for (int y = 0; y < h; y++) {
        for (int x = 0; x < w; x++)
            row[x] = 0xFF000000u | (uint32_t)((x * 255 / (w ? w : 1) + frame) & 0xFF) << 16 | (uint32_t)(y * 255 / (h ? h : 1)) << 8 | 0x80;
        struct graphics_Rect line = { 0, y, w, y + 1 };
        WritePixelArray(gb, rp, (const uint8_t *)row, w * 4, PixelFormat_bgra32, 0, 0, &line);
    }
    QueueGadgetRefresh(ib, canvas);
    (void)window;
}

int main(void)
{
    struct Library *il = OpenLibrary(SysBase, INTUITIONNAME, 0);
    struct Library *gl = OpenLibrary(SysBase, GRAPHICSNAME, 0);
    struct Library *sl = OpenLibrary(SysBase, STRING_LIBRARY, 0);
    struct Library *cl = OpenLibrary(SysBase, CANVAS_LIBRARY, 0);
    if (!il || !gl || !sl || !cl) {
        fprintf(stderr, "CToolbar: intuition, graphics, string.gadget and canvas.gadget wanted\n");
        return 20;
    }
    ib = (struct IntuitionBase *)il;
    gb = (struct GraphicsBase *)gl;

    char address[512] = "https://ladybird.org";
    struct TagItem field_tags[] = {
        TAG(GA_ID, ID_ADDRESS), TAG(GA_RelVerify, 1), TAG(STRINGA_MaxChars, sizeof address - 1), TAG(STRINGA_TextVal, address), END
    };
    struct Object *field = NewObjectTagList(ib, NULL, STRING_CLASS, field_tags);
    struct TagItem bar_tags[] = {
        TAG(LAYOUTA_Orientation, LORIENT_HORIZ), TAG(LAYOUTA_Spacing, 4),
        TAG(LAYOUTA_AddChild, button("<", ID_BACK)), TAG(CHILDA_WeightWidth, 0),
        TAG(LAYOUTA_AddChild, button(">", ID_FORWARD)), TAG(CHILDA_WeightWidth, 0),
        TAG(LAYOUTA_AddChild, button("Reload", ID_RELOAD)), TAG(CHILDA_WeightWidth, 0),
        TAG(LAYOUTA_AddChild, field),
        END
    };
    struct TagItem canvas_tags[] = {
        TAG(GA_ID, ID_CANVAS), TAG(GA_RelVerify, 1), TAG(GA_MenuButton, 1),
        TAG(CANVAS_Width, 640), TAG(CANVAS_Height, 400), TAG(ICA_TARGET, ICTARGET_IDCMP), END
    };
    struct Object *canvas = NewObjectTagList(ib, NULL, CANVAS_CLASS, canvas_tags);
    struct TagItem layout_tags[] = {
        TAG(LAYOUTA_Orientation, LORIENT_VERT), TAG(LAYOUTA_Margin, 4), TAG(LAYOUTA_Spacing, 4),
        TAG(LAYOUTA_AddChild, NewObjectTagList(ib, NULL, LAYOUTGCLASS, bar_tags)), TAG(CHILDA_WeightHeight, 0),
        TAG(LAYOUTA_AddChild, canvas),
        END
    };
    struct Object *layout = NewObjectTagList(ib, NULL, LAYOUTGCLASS, layout_tags);
    struct TagItem window_tags[] = {
        TAG(WA_Title, "C toolbar"), TAG(WA_DragBar, 1), TAG(WA_DepthGadget, 1), TAG(WA_CloseGadget, 1),
        TAG(WA_SizeGadget, 1), TAG(WA_Activate, 1), TAG(WA_ReportMouse, 1),
        TAG(WA_IDCMP, IDCMP_NEWSIZE | IDCMP_MOUSEMOVE | IDCMP_MOUSEWHEEL | IDCMP_RAWKEY | IDCMP_IDCMPUPDATE),
        TAG(WINDOWA_Layout, layout), END
    };
    struct Object *object = NewObjectTagList(ib, NULL, WINDOWCLASS, window_tags);
    struct WmOpen open = { WM_OPEN };
    struct Window *window = object ? (struct Window *)intuition_SendMessage(ib, object, (struct Msg *)&open) : NULL;
    if (!window) {
        fprintf(stderr, "CToolbar: no window\n");
        return 20;
    }
    struct Gadget *box = (struct Gadget *)canvas;
    printf("window open, canvas %dx%d at %d,%d\n", (int)attr(CANVAS_Width, canvas), (int)attr(CANVAS_Height, canvas), box->left, box->top);
    paint(canvas, window, 0);

    int pressed = 0, frame = 0, done = 0;
    while (!done) {
        WaitIMsg(ib, window, 0);
        uint32_t code = 0;
        struct WmHandleInput handle = { WM_HANDLEINPUT, &code };
        uintptr_t word;
        while (!done && (word = intuition_SendMessage(ib, object, (struct Msg *)&handle)) != WMHI_LASTMSG) {
            switch (word & WMHI_CLASSMASK) {
            case WMHI_CLOSEWINDOW:
                printf("close\n");
                done = 1;
                break;
            case WMHI_GADGETUP:
                switch (word & WMHI_GADGETMASK) {
                case ID_BACK: printf("back\n"); break;
                case ID_FORWARD: printf("forward\n"); break;
                case ID_RELOAD:
                    printf("reload\n");
                    paint(canvas, window, frame += 40);
                    break;
                case ID_ADDRESS: printf("go to %s\n", (const char *)attr(STRINGA_TextVal, field)); break;
                case ID_CANVAS:
                    printf("let go at %d,%d\n", (int)(intptr_t)attr(CANVAS_X, canvas), (int)(intptr_t)attr(CANVAS_Y, canvas));
                    pressed = 0;
                    break;
                }
                break;
            case WMHI_IDCMPUPDATE:
                if (attr(WINDOWA_GadgetID, object) == ID_CANVAS) {
                    int x = (int)(intptr_t)attr(CANVAS_X, canvas), y = (int)(intptr_t)attr(CANVAS_Y, canvas);
                    printf("%s at %d,%d (%s button)\n", pressed ? "dragged" : "pressed", x, y, attr(CANVAS_Button, canvas) == CANVAS_MENU ? "menu" : "select");
                    pressed = 1;
                }
                break;
            case WMHI_MOUSEMOVE: {
                int x = (int)(intptr_t)attr(WINDOWA_MouseX, object) - box->left, y = (int)(intptr_t)attr(WINDOWA_MouseY, object) - box->top;
                if (x >= 0 && y >= 0 && x < box->width && y < box->height)
                    printf("over the canvas at %d,%d\n", x, y);
                break;
            }
            case WMHI_MOUSEWHEEL:
                /* Notches down in the low half, right in the high one (windows.wheelDown). */
                printf("wheel %d,%d\n", (int16_t)(code >> 16), (int16_t)(code & 0xFFFF));
                break;
            case WMHI_VANILLAKEY:
                printf("char 0x%x qualifier 0x%x\n", (unsigned)(word & WMHI_KEYMASK), (unsigned)attr(WINDOWA_Qualifier, object));
                break;
            case WMHI_RAWKEY:
                printf("key 0x%x\n", (unsigned)(word & WMHI_KEYMASK));
                break;
            case WMHI_NEWSIZE: {
                /* The picture made anew at the canvas's new size. */
                struct TagItem size[] = { TAG(CANVAS_Width, 0), TAG(CANVAS_Height, 0), END };
                SetGadgetAttrsTagList(ib, canvas, window, size);
                printf("sized: canvas %dx%d\n", (int)attr(CANVAS_Width, canvas), (int)attr(CANVAS_Height, canvas));
                paint(canvas, window, frame);
                break;
            }
            }
            fflush(stdout);
        }
    }
    DisposeObject(ib, object);
    CloseLibrary(SysBase, cl);
    CloseLibrary(SysBase, sl);
    CloseLibrary(SysBase, gl);
    CloseLibrary(SysBase, il);
    return 0;
}
