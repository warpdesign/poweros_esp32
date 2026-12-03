// SPDX-License-Identifier: MIT
//! Windows for C programs: <poweros/window.h> (sdk/c/include), over
//! intuition.library's windows and graphics.library's WritePixelArray - a
//! program that paints its own pixels, a browser's or a game's, puts them
//! in a window of the screen's and hears what happens to it, with no
//! toolkit in between.
//!
//! - `poweros_window_open` opens one on the default public screen, its
//!   inside the size asked for, with a close gadget, a drag bar, a depth
//!   gadget and - when asked - a size gadget; it hears the close gadget,
//!   its size changing, the pointer, the buttons, the wheel and the keys.
//! - `poweros_window_blit` puts a rectangle of 32-bit pixels in it, in
//!   the inside's coordinates, converted to the screen's format.
//! - `poweros_window_next_event` answers what happened, waiting as long
//!   as it is told to: each of the window's messages is taken, copied and
//!   replied to at once.
//!
//! The libraries are opened with the first window and closed at the
//! program's end, and the windows still open closed with them. A window
//! may be used from any thread, one at a time; its messages signal the
//! task that opened it, but are looked for, not waited for, so another
//! thread may take them.

const std = @import("std");
const rt = @import("poweros.zig");
const futex = @import("futex.zig");
const sdk = @import("sdk");
const exec = sdk.exec;
const utility = sdk.utility;
const graphics = sdk.graphics;
const layers = sdk.layers;
const wn = sdk.intuition.windows;
const IntuitionBase = sdk.interface.intuition.IntuitionBase;
const GraphicsBase = sdk.interface.graphics.GraphicsBase;
const LayersBase = sdk.interface.layers.LayersBase;

var intuition: ?*IntuitionBase = null;
var gfx: *GraphicsBase = undefined;
var lay: *LayersBase = undefined;
var lock: exec.SignalSemaphore = .{};
var lock_ready = false;
var windows: ?*Window = null;

/// One of the program's windows: what C holds as `poweros_window *`.
const Window = struct {
    next: ?*Window,
    window: *wn.Window,
    /// The title, which intuition keeps a pointer to.
    title: [128]u8,
};

/// The header's event types (POWEROS_EVENT_*).
const Event = extern struct {
    type: c_int,
    code: c_uint,
    qualifier: c_uint,
    x: c_int,
    y: c_int,
    wheel_x: c_int,
    wheel_y: c_int,
};

const EV_NONE = 0;
const EV_CLOSE = 1;
const EV_RESIZE = 2;
const EV_MOUSE_MOVE = 3;
const EV_MOUSE_BUTTON = 4;
const EV_WHEEL = 5;
const EV_KEY = 6;
const EV_CHAR = 7;
const EV_ACTIVE = 8;
const EV_INACTIVE = 9;

const RESIZABLE = 1;

/// The three libraries, the first time: false when one is not there.
fn openLibraries() bool {
    if (intuition != null) return true;
    const i = rt.sys.OpenLibrary(sdk.intuition.INTUITIONNAME, 0) orelse return false;
    const g = rt.sys.OpenLibrary(graphics.GRAPHICSNAME, 0) orelse {
        rt.sys.CloseLibrary(i);
        return false;
    };
    const l = rt.sys.OpenLibrary(layers.LAYERSNAME, 0) orelse {
        rt.sys.CloseLibrary(g);
        rt.sys.CloseLibrary(i);
        return false;
    };
    gfx = @ptrCast(@alignCast(g));
    lay = @ptrCast(@alignCast(l));
    intuition = @ptrCast(@alignCast(i));
    return true;
}

fn obtain() void {
    if (!@atomicLoad(bool, &lock_ready, .acquire)) {
        rt.sys.InitSemaphore(&lock);
        @atomicStore(bool, &lock_ready, true, .release);
    }
    rt.sys.ObtainSemaphore(&lock);
}

fn release() void {
    rt.sys.ReleaseSemaphore(&lock);
}

fn attr(w: *wn.Window, tag: utility.Tag) usize {
    var value: usize = 0;
    const list = [_]utility.TagItem{ .{ .tag = tag, .data = @intFromPtr(&value) }, .{} };
    intuition.?.GetWindowAttrs(w, &list);
    return value;
}

export fn poweros_window_open(title: ?[*:0]const u8, width: c_int, height: c_int, flags: c_uint) callconv(.c) ?*Window {
    if (width <= 0 or height <= 0) return null;
    obtain();
    defer release();
    if (!openLibraries()) return null;
    const self: *Window = @ptrCast(@alignCast(rt.alloc(@sizeOf(Window)) orelse return null));
    self.next = null;
    const name = if (title) |t| std.mem.span(t) else "";
    const n = @min(name.len, self.title.len - 1);
    @memcpy(self.title[0..n], name[0..n]);
    self.title[n] = 0;
    const resizable: usize = @intFromBool(flags & RESIZABLE != 0);
    const tags = [_]utility.TagItem{
        .{ .tag = wn.WA_Title, .data = @intFromPtr(&self.title) },
        .{ .tag = wn.WA_InnerWidth, .data = @intCast(width) },
        .{ .tag = wn.WA_InnerHeight, .data = @intCast(height) },
        .{ .tag = wn.WA_Position, .data = wn.WPOS_CENTERSCREEN },
        .{ .tag = wn.WA_AutoAdjust, .data = 1 },
        .{ .tag = wn.WA_CloseGadget, .data = 1 },
        .{ .tag = wn.WA_DragBar, .data = 1 },
        .{ .tag = wn.WA_DepthGadget, .data = 1 },
        .{ .tag = wn.WA_SizeGadget, .data = resizable },
        .{ .tag = wn.WA_MinWidth, .data = 64 },
        .{ .tag = wn.WA_MinHeight, .data = 48 },
        .{ .tag = wn.WA_MaxWidth, .data = @bitCast(@as(isize, -1)) },
        .{ .tag = wn.WA_MaxHeight, .data = @bitCast(@as(isize, -1)) },
        .{ .tag = wn.WA_Activate, .data = 1 },
        .{ .tag = wn.WA_ReportMouse, .data = 1 },
        .{ .tag = wn.WA_RMBTrap, .data = 1 },
        .{ .tag = wn.WA_NoCareRefresh, .data = 1 },
        .{ .tag = wn.WA_IDCMP, .data = wn.IDCMP_CLOSEWINDOW | wn.IDCMP_NEWSIZE | wn.IDCMP_MOUSEMOVE | wn.IDCMP_MOUSEBUTTONS |
            wn.IDCMP_MOUSEWHEEL | wn.IDCMP_RAWKEY | wn.IDCMP_VANILLAKEY | wn.IDCMP_ACTIVEWINDOW | wn.IDCMP_INACTIVEWINDOW },
        .{},
    };
    self.window = intuition.?.OpenWindowTagList(&tags) orelse {
        rt.free(@ptrCast(self), @sizeOf(Window));
        return null;
    };
    self.next = windows;
    windows = self;
    return self;
}

export fn poweros_window_close(self: ?*Window) callconv(.c) void {
    const w = self orelse return;
    obtain();
    var link = &windows;
    while (link.*) |x| : (link = &x.next) {
        if (x == w) {
            link.* = w.next;
            break;
        }
    }
    release();
    intuition.?.CloseWindow(w.window);
    rt.free(@ptrCast(w), @sizeOf(Window));
}

export fn poweros_window_size(self: *Window, width: ?*c_int, height: ?*c_int) callconv(.c) void {
    if (width) |p| p.* = @intCast(attr(self.window, wn.WA_InnerWidth));
    if (height) |p| p.* = @intCast(attr(self.window, wn.WA_InnerHeight));
}

/// A new title, copied into the record intuition reads it from (cut to
/// its room); the screen's title left as it is.
export fn poweros_window_set_title(self: *Window, title: ?[*:0]const u8) callconv(.c) void {
    const name = if (title) |t| std.mem.span(t) else "";
    const n = @min(name.len, self.title.len - 1);
    @memcpy(self.title[0..n], name[0..n]);
    self.title[n] = 0;
    intuition.?.SetWindowTitles(self.window, @ptrCast(&self.title), wn.TITLE_UNCHANGED);
}

/// `width` by `height` pixels of `pixels` (rows `pitch` bytes apart, in
/// `format`, an rtg PixelFormat: POWEROS_PIXEL_*) at (x, y) of the inside,
/// cut to it.
export fn poweros_window_blit(self: *Window, pixels: [*]const u8, pitch: usize, format: c_int, x: c_int, y: c_int, width: c_int, height: c_int) callconv(.c) void {
    if (width <= 0 or height <= 0) return;
    const w = self.window;
    const rp: *graphics.RastPort = @ptrFromInt(attr(w, wn.WA_RastPort));
    const layer: *layers.Layer = @ptrFromInt(attr(w, wn.WA_Layer));
    const left: i32 = @intCast(attr(w, wn.WA_BorderLeft));
    const top: i32 = @intCast(attr(w, wn.WA_BorderTop));
    const inner_w: i32 = @intCast(attr(w, wn.WA_InnerWidth));
    const inner_h: i32 = @intCast(attr(w, wn.WA_InnerHeight));
    // Cut to the inside: nothing on the border.
    const x0 = @max(x, 0);
    const y0 = @max(y, 0);
    const x1 = @min(x + width, inner_w);
    const y1 = @min(y + height, inner_h);
    if (x1 <= x0 or y1 <= y0) return;
    const area: graphics.Rect = .{ .min_x = left + x0, .min_y = top + y0, .max_x = left + x1, .max_y = top + y1 };
    lay.LockLayer(layer);
    gfx.BeginDraw(rp);
    gfx.WritePixelArray(rp, pixels, @intCast(pitch), @intCast(format), x0 - x, y0 - y, &area);
    gfx.EndDraw(rp);
    lay.UnlockLayer(layer);
}

/// The next thing that happened to the window, waiting up to `timeout_ms`
/// for it (-1: as long as it takes, 0: not at all): 1 with `event` filled
/// in, 0 when nothing did.
export fn poweros_window_next_event(self: *Window, event: *Event, timeout_ms: c_int) callconv(.c) c_int {
    const w = self.window;
    var waited: u64 = 0;
    var nap: u64 = 1000;
    while (true) {
        while (intuition.?.GetIMsg(w)) |msg| {
            const ok = translate(w, msg, event);
            intuition.?.ReplyIMsg(msg);
            if (ok) return 1;
        }
        if (timeout_ms >= 0 and waited >= @as(u64, @intCast(timeout_ms)) * 1000) return 0;
        // Looked for again soon, then less often while nothing comes.
        const left: u64 = if (timeout_ms < 0) nap else @min(nap, @as(u64, @intCast(timeout_ms)) * 1000 - waited);
        futex.sleep(left);
        waited += left;
        nap = @min(nap * 2, 8000);
    }
}

fn translate(w: *wn.Window, msg: *sdk.intuition.IntuiMessage, e: *Event) bool {
    const left: i32 = @intCast(attr(w, wn.WA_BorderLeft));
    const top: i32 = @intCast(attr(w, wn.WA_BorderTop));
    e.* = .{
        .type = EV_NONE,
        .code = msg.code,
        .qualifier = msg.qualifier,
        .x = msg.mouse_x - left,
        .y = msg.mouse_y - top,
        .wheel_x = 0,
        .wheel_y = 0,
    };
    e.type = switch (msg.class) {
        wn.IDCMP_CLOSEWINDOW => EV_CLOSE,
        wn.IDCMP_NEWSIZE => blk: {
            e.x = @intCast(attr(w, wn.WA_InnerWidth));
            e.y = @intCast(attr(w, wn.WA_InnerHeight));
            break :blk EV_RESIZE;
        },
        wn.IDCMP_MOUSEMOVE => EV_MOUSE_MOVE,
        wn.IDCMP_MOUSEBUTTONS => EV_MOUSE_BUTTON,
        wn.IDCMP_MOUSEWHEEL => blk: {
            e.wheel_x = wn.wheelAcross(msg.code);
            e.wheel_y = wn.wheelDown(msg.code);
            break :blk EV_WHEEL;
        },
        wn.IDCMP_RAWKEY => EV_KEY,
        wn.IDCMP_VANILLAKEY => EV_CHAR,
        wn.IDCMP_ACTIVEWINDOW => EV_ACTIVE,
        wn.IDCMP_INACTIVEWINDOW => EV_INACTIVE,
        else => return false,
    };
    return true;
}

/// The program's end: its windows closed, the libraries with them.
pub fn endAll() void {
    const i = intuition orelse return;
    while (windows) |w| {
        windows = w.next;
        i.CloseWindow(w.window);
    }
    rt.sys.CloseLibrary(@ptrCast(@alignCast(lay)));
    rt.sys.CloseLibrary(@ptrCast(@alignCast(gfx)));
    rt.sys.CloseLibrary(@ptrCast(@alignCast(i)));
    intuition = null;
}
