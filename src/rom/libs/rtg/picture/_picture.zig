// SPDX-License-Identifier: MPL-2.0
//! What the library keeps of a picture laid over a buffer (`LayPicture`),
//! and the three ways it reaches the glass.
//!
//! **Laid as the picture is made.** Each board keeps its pictures on a
//! list (`Private.pictures`), changed - and each picture's pixels changed
//! - with the board's compose lock held, under which every picture of the
//! board is made (`_compose.zig` `lines`) and every capture read. A row of
//! a buffer that a picture lies over is taken from the picture there
//! (`row`): straight from it where it covers all the row asked for, else
//! from the buffer with the picture's part laid over it. Nothing is
//! copied into the buffer, so a window's frame goes to the glass in one
//! copy, not two.
//!
//! **Copied into the buffer** where the library makes no picture of it:
//! on a board it composes nothing for, whose display reads the buffer
//! itself, and where a band shows the buffer scaled, whose rows are mixed
//! from the buffer's (`copiesInto`, `flatten`). That is the copy a caller
//! would have made anyway.
//!
//! **On a plane of the board's** (`RtgPictureOps`), on a flipped board:
//! the picture scanned out by the display itself, over the board's
//! picture, and nothing copied at all. A plane takes a picture only where
//! the board shows its buffer once, unscaled and unturned, the picture's
//! place wholly inside that band, with no pointer, overlay or film of the
//! library's on the board (`placeOf`). The frames task hands pictures to
//! planes and takes them back as it makes its pictures (`_flip.zig`): one
//! leaving its plane is made in the frame first, and the plane let go
//! once that frame is on the glass, so it is never seen without it. A
//! picture on a plane is not made in the frames, which keep what the
//! buffer has there; a capture still has it. The display reads past the
//! caches: what changed of a picture is written out of them before a
//! plane is shown it - what changed since that picture was last shown,
//! kept for each of the last few pictures a caller turns between
//! (`Seen`), and all of one it has not seen.

const sdk = @import("sdk");
const exec = sdk.exec;
const rtg = sdk.rtg;
const err = rtg.errors;
const RtgBase = @import("../rtg.zig").RtgBase;
const boards = @import("../board/_board.zig");
const composer = @import("../compose/_compose.zig");
const captures = @import("../capture/_capture.zig");
const damage = @import("../compose/_damage.zig");

/// A rectangle of the display, inside it, as the damage has it.
fn boxOf(rect: rtg.RtgRect) damage.Box {
    return .{
        .left = @intCast(rect.x),
        .top = @intCast(rect.y),
        .right = @intCast(rect.x + rect.width),
        .end = @intCast(rect.y + rect.height),
    };
}

/// How many of a caller's pictures what changed is kept for: the two of a
/// swapchain, and room for a third.
const seen_kept = 4;

/// What was changed in a picture's place since a picture was last handed
/// to a plane, for the pictures a caller turns between: what is written
/// out of the caches when it is handed on again.
const Seen = struct {
    pixels: ?[*]u8 = null,
    pending: rtg.RtgRect = .{},
};

/// A picture as the library keeps it: the handle the caller has, and how
/// it is shown.
pub const Picture = struct {
    /// What LayPicture hands out; first, so the handle is the block.
    picture: rtg.RtgPicture,
    /// On its board's `pictures`.
    node: exec.Node = .{},
    board: *rtg.RtgBoard,
    /// The caller's picture as it was handed over: its fields are read
    /// from here, so the caller may fill its own in for the next one.
    surface: rtg.Surface,
    /// The bytes a pixel takes.
    bytes: u32,
    /// A plane shows it: which, and where on the display.
    on_plane: bool = false,
    unit: u32 = 0,
    place: rtg.RtgRect = .{},
    /// It left its plane for this picture: the plane is shown it again at
    /// its new place, or let go, once the frame is on the glass.
    leaving: bool = false,
    /// A plane would not read it: it is made in the frames from now on.
    refused: bool = false,
    /// The frames task is handing it to a plane, or showing it on its
    /// plane again (`afterFlip`): a change waits for that.
    entering: bool = false,
    seen: [seen_kept]Seen = [_]Seen{.{}} ** seen_kept,
    /// Which `seen` is replaced next.
    next_seen: u32 = 0,
};

/// The library's record of a picture.
///
/// INPUTS:
/// - `handle` - what LayPicture handed out.
pub fn of(handle: *rtg.RtgPicture) *Picture {
    return @fieldParentPtr("picture", handle);
}

/// The picture a link in its board's list belongs to.
///
/// INPUTS:
/// - `node` - the picture's `node`.
pub fn ofNode(node: *exec.Node) *Picture {
    return @fieldParentPtr("node", node);
}

/// Whether a picture covers buffer row `line`.
inline fn coversLine(one: *const Picture, line: u32) bool {
    const area = one.picture.area;
    return line >= area.y and line < @as(u32, @intCast(area.y + area.height));
}

/// Whether a picture is to be laid now: always for a capture
/// (`planes`), else unless a plane shows it.
inline fn laid(one: *const Picture, planes: bool) bool {
    return planes or !one.on_plane;
}

/// Whether any picture is laid over a buffer.
///
/// INPUTS:
/// - `private` - the board; its compose lock is held.
/// - `bitmap` - the buffer.
pub fn over(private: *boards.Private, bitmap: *const rtg.RtgBitMap) bool {
    if (private.picture_count == 0) return false;
    var node = private.pictures.first();
    while (node) |n| : (node = n.next()) {
        if (ofNode(n).picture.bitmap == bitmap) return true;
    }
    return false;
}

/// Whether any picture is laid over a buffer the bands show: something of
/// the library's over the picture, which the display does not read itself.
///
/// INPUTS:
/// - `private` - the board; its compose lock is held.
/// - `bands` - the bands.
pub fn overBands(private: *boards.Private, bands: []const rtg.RtgBand) bool {
    if (private.picture_count == 0) return false;
    for (bands) |*band| {
        if (over(private, band.bitmap)) return true;
    }
    return false;
}

/// `columns` pixels of a picture's buffer row `line` from column `left`,
/// all inside the picture, into `out`.
fn copyRow(sys: *sdk.interface.exec.ExecBase, one: *const Picture, line: u32, left: u32, columns: u32, out: [*]u8) void {
    const area = one.picture.area;
    const y: usize = line - @as(u32, @intCast(area.y));
    const x: usize = left - @as(u32, @intCast(area.x));
    const from = one.surface.pixels.? + y * one.surface.pitch + x * one.bytes;
    sys.CopyMem(from, out, @as(usize, columns) * one.bytes);
}

/// Row `line` of a buffer, `columns` pixels from column `left`, into
/// `out`, with the pictures laid over the buffer taken in place of its
/// own where they lie: from a picture alone where one covers all of it,
/// else from the buffer at `from` and each picture's part over that.
///
/// INPUTS:
/// - `sys` - exec.
/// - `private` - the board; its compose lock is held.
/// - `bitmap` - the buffer, shown at its own size.
/// - `line` - the row.
/// - `left`, `columns` - the columns, inside the buffer.
/// - `bytes` - the bytes a pixel takes.
/// - `from` - the buffer's row at `left`.
/// - `out` - where the pixels go.
/// - `planes` - whether a picture a plane shows is laid as well: for a
///   capture, which has what the glass has.
///
/// RESULT:
/// The pixels taken from pictures, for the board's counters.
pub fn row(sys: *sdk.interface.exec.ExecBase, private: *boards.Private, bitmap: *const rtg.RtgBitMap, line: u32, left: u32, columns: u32, bytes: u32, from: [*]const u8, out: [*]u8, planes: bool) u32 {
    const right = left + columns;
    // The last picture laid is the one seen where two overlap: the one
    // that covers the whole row is looked for from the list's end.
    var node = private.pictures.last();
    while (node) |n| : (node = if (n.pred.?.pred == null) null else n.pred) {
        const one = ofNode(n);
        if (one.picture.bitmap != bitmap or !laid(one, planes) or !coversLine(one, line)) continue;
        const area = one.picture.area;
        if (area.x <= left and right <= @as(u32, @intCast(area.x + area.width))) {
            copyRow(sys, one, line, left, columns, out);
            return columns;
        }
        break;
    }
    sys.CopyMem(from, out, @as(usize, columns) * bytes);
    var taken: u32 = 0;
    node = private.pictures.first();
    while (node) |n| : (node = n.next()) {
        const one = ofNode(n);
        if (one.picture.bitmap != bitmap or !laid(one, planes) or !coversLine(one, line)) continue;
        const area = one.picture.area;
        const first = @max(left, @as(u32, @intCast(area.x)));
        const end = @min(right, @as(u32, @intCast(area.x + area.width)));
        if (first >= end) continue;
        copyRow(sys, one, line, first, end - first, out + @as(usize, first - left) * bytes);
        taken += end - first;
    }
    return taken;
}

/// Whether a picture is to be copied into its buffer as it changes: the
/// library makes no picture of the buffer - the board composes nothing,
/// or a band shows the buffer scaled, mixed from its own rows.
///
/// INPUTS:
/// - `board` - the buffer's board.
/// - `one` - the picture.
pub fn copiesInto(board: *rtg.RtgBoard, one: *const Picture) bool {
    if (!composer.composes(board)) return true;
    const private = boards.privateOf(board);
    const state = &private.compose;
    for (private.bands[0..private.band_count]) |*band| {
        if (band.bitmap == one.picture.bitmap and band.bitmap.width != state.width) return true;
    }
    return false;
}

/// A rectangle of a picture copied into its buffer, as the caller would
/// have copied it.
///
/// INPUTS:
/// - `rb` - the library.
/// - `one` - the picture.
/// - `rect` - the rectangle, in the buffer's coordinates, inside the
///   picture's area.
pub fn flatten(rb: *RtgBase, one: *const Picture, rect: rtg.RtgRect) void {
    if (rect.width <= 0 or rect.height <= 0) return;
    const sys = rb.sys_base;
    const bitmap = one.picture.bitmap;
    const into = bitmap.pixels orelse return;
    var y: u32 = @intCast(rect.y);
    const end: u32 = @intCast(rect.y + rect.height);
    const x: u32 = @intCast(rect.x);
    const columns: u32 = @intCast(rect.width);
    while (y < end) : (y += 1) copyRow(sys, one, y, x, columns, into + @as(usize, y) * bitmap.pitch + @as(usize, x) * one.bytes);
}

/// The part of a rectangle inside another, or an empty one.
pub fn cut(a: rtg.RtgRect, b: rtg.RtgRect) rtg.RtgRect {
    const left = @max(a.x, b.x);
    const top = @max(a.y, b.y);
    const right = @min(@as(i64, a.x) + a.width, @as(i64, b.x) + b.width);
    const bottom = @min(@as(i64, a.y) + a.height, @as(i64, b.y) + b.height);
    if (left >= right or top >= bottom) return .{};
    return .{ .x = left, .y = top, .width = @intCast(right - left), .height = @intCast(bottom - top) };
}

/// The smallest rectangle holding both; an empty one adds nothing.
fn unionOf(a: rtg.RtgRect, b: rtg.RtgRect) rtg.RtgRect {
    if (a.width <= 0 or a.height <= 0) return b;
    if (b.width <= 0 or b.height <= 0) return a;
    const left = @min(a.x, b.x);
    const top = @min(a.y, b.y);
    const right = @max(a.x + a.width, b.x + b.width);
    const bottom = @max(a.y + a.height, b.y + b.height);
    return .{ .x = left, .y = top, .width = right - left, .height = bottom - top };
}

// --- planes -----------------------------------------------------------------------

/// Where a plane would show a picture on the display now, or null where
/// none may: the board has no planes for pictures, mirrors or darkens its
/// picture, lays a pointer, an overlay or a film itself, or shows the
/// buffer otherwise than once, at its own size and with the picture's
/// place inside the band.
///
/// INPUTS:
/// - `board` - the board; its compose lock is held.
/// - `one` - the picture.
pub fn placeOf(board: *rtg.RtgBoard, one: *const Picture) ?rtg.RtgRect {
    const ops = board.ops orelse return null;
    const planes = ops.pictures orelse return null;
    if (planes.count == 0 or ops.flip == null) return null;
    const private = boards.privateOf(board);
    const state = &private.compose;
    if (state.mirror_x or state.mirror_y or state.dark or state.bytes == 0) return null;
    if (composer.laysPointer(board) and board.pointer != null) return null;
    if (composer.laysOverlay(board) and board.overlay != null) return null;
    if (private.video_layers != 0) return null;
    const area = one.picture.area;
    const bands = private.bands[0..private.band_count];
    var found: ?rtg.RtgRect = null;
    for (bands, 0..) |*band, i| {
        if (band.bitmap != one.picture.bitmap) continue;
        if (found != null) return null;
        if (band.flags != 0 or band.bitmap.width != state.width) return null;
        const band_end: i64 = if (i + 1 < bands.len) bands[i + 1].line else state.height;
        const top = @as(i64, area.y) + band.origin;
        if (top < band.line or top + area.height > band_end) return null;
        if (area.x < 0 or @as(i64, area.x) + area.width > state.width) return null;
        found = .{ .x = area.x, .y = @intCast(top), .width = area.width, .height = area.height };
    }
    return found;
}

/// A rectangle of a picture's pixels written out of the caches, for a
/// plane that reads past them: whole rows in one stretch where it is at
/// least half the rows' width, else a row at a time.
///
/// INPUTS:
/// - `rb` - the library.
/// - `one` - the picture.
/// - `rect` - in the picture's own coordinates.
fn writeBack(rb: *RtgBase, one: *const Picture, rect: rtg.RtgRect) void {
    const sys = rb.sys_base;
    const area = cut(rect, .{ .width = one.picture.area.width, .height = one.picture.area.height });
    if (area.width <= 0 or area.height <= 0) return;
    const pixels = one.surface.pixels orelse return;
    const pitch = one.surface.pitch;
    const wide = @as(u32, @intCast(area.width)) * one.bytes;
    const first = @intFromPtr(pixels) + @as(usize, @intCast(area.y)) * pitch + @as(usize, @intCast(area.x)) * one.bytes;
    const rows: u32 = @intCast(area.height);
    if (wide * 2 >= pitch) {
        var bytes: u32 = (rows - 1) * pitch + wide;
        _ = sys.CachePreDMA(@ptrFromInt(first), &bytes, 0);
        return;
    }
    var y: u32 = 0;
    while (y < rows) : (y += 1) {
        var bytes: u32 = wide;
        _ = sys.CachePreDMA(@ptrFromInt(first + @as(usize, y) * pitch), &bytes, 0);
    }
}

/// What of a picture is written out of the caches before a plane is
/// shown it: what changed since it was last handed on, `changed` with it
/// - all of it where it was not seen - and `changed` noted for the others.
///
/// INPUTS:
/// - `one` - the picture, its new pixels in `surface`.
/// - `changed` - what differs from the picture before it, in the
///   picture's coordinates.
fn dueFor(one: *Picture, changed: rtg.RtgRect) rtg.RtgRect {
    const pixels = one.surface.pixels;
    var due: ?rtg.RtgRect = null;
    for (&one.seen) |*kept| {
        if (kept.pixels == null) continue;
        if (kept.pixels == pixels) {
            due = unionOf(kept.pending, changed);
            kept.pending = .{};
        } else {
            kept.pending = unionOf(kept.pending, changed);
        }
    }
    if (due) |known| return known;
    one.seen[one.next_seen] = .{ .pixels = pixels };
    one.next_seen = (one.next_seen + 1) % seen_kept;
    return .{ .width = one.picture.area.width, .height = one.picture.area.height };
}

/// The planes forgotten: every picture is written back whole the next
/// time it is handed on.
fn forget(one: *Picture) void {
    one.seen = [_]Seen{.{}} ** seen_kept;
    one.next_seen = 0;
}

/// A free plane, taken: null where every one is busy.
fn takeUnit(private: *boards.Private, count: u32) ?u32 {
    var unit: u32 = 0;
    while (unit < count and unit < 32) : (unit += 1) {
        const bit = @as(u32, 1) << @intCast(unit);
        if (private.picture_planes & bit == 0) {
            private.picture_planes |= bit;
            return unit;
        }
    }
    return null;
}

fn giveUnit(private: *boards.Private, unit: u32) void {
    private.picture_planes &= ~(@as(u32, 1) << @intCast(unit));
}

/// Before a picture is made in a frame: each picture whose plane may no
/// longer show it where it is - no longer to be shown on one, or now
/// somewhere else - is made in this frame, its old place and its new
/// noted in `boxes`, and is shown again, or its plane let go, once the
/// frame is on the glass (`afterFlip`).
///
/// INPUTS:
/// - `board` - a flipped board; its flip lock and compose lock are held.
/// - `boxes` - what this picture is made of.
pub fn beforeFlip(board: *rtg.RtgBoard, boxes: *damage.Damage) void {
    const private = boards.privateOf(board);
    var node = private.pictures.first();
    while (node) |n| : (node = n.next()) {
        const one = ofNode(n);
        if (!one.on_plane) continue;
        const now = placeOf(board, one);
        if (now) |place| if (place.x == one.place.x and place.y == one.place.y and place.width == one.place.width and place.height == one.place.height) continue;
        one.on_plane = false;
        one.leaving = true;
        one.picture.flags &= ~rtg.RTGPICF_PLANE;
        boxes.add(boxOf(one.place));
        if (now) |place| boxes.add(boxOf(place));
    }
}

/// After a picture was flipped to: the planes of the pictures that left
/// them shown at their new place or let go, and each picture a plane may
/// show, and that has none, handed to a free one. What is to be done is
/// worked out under the compose lock, each picture it touches marked
/// `entering` - which sends a change or a taking off of it the way that
/// takes the flip lock, and so waits for this - then done with the
/// compose lock let go: the driver waits for the display. Called with
/// the flip lock held, which keeps every picture it touches from being
/// freed.
///
/// INPUTS:
/// - `rb` - the library.
/// - `board` - a flipped board.
pub fn afterFlip(rb: *RtgBase, board: *rtg.RtgBoard) void {
    const private = boards.privateOf(board);
    if (@atomicLoad(u32, &private.picture_count, .acquire) == 0) return;
    const ops = board.ops orelse return;
    const planes = ops.pictures orelse return;
    const Step = struct {
        one: *Picture,
        /// Where a plane is to show it; null: its plane let go.
        where: ?rtg.RtgRect,
        /// It has a plane already, which left it for the frame.
        had: bool,
    };
    var steps: [8]Step = undefined;
    var count: usize = 0;
    composer.obtain(rb, board);
    var node = private.pictures.first();
    while (node) |n| : (node = n.next()) {
        if (count == steps.len) break;
        const one = ofNode(n);
        if (one.leaving) {
            one.leaving = false;
            one.entering = true;
            steps[count] = .{ .one = one, .where = placeOf(board, one), .had = true };
            count += 1;
            continue;
        }
        if (one.on_plane or one.refused) continue;
        const where = placeOf(board, one) orelse continue;
        const unit = takeUnit(private, planes.count) orelse continue;
        one.unit = unit;
        one.entering = true;
        steps[count] = .{ .one = one, .where = where, .had = false };
        count += 1;
    }
    composer.release(rb, board);

    for (steps[0..count]) |step| {
        const one = step.one;
        var shown = false;
        if (step.where) |where| {
            if (!step.had) forget(one);
            writeBack(rb, one, dueFor(one, .{}));
            shown = planes.show(board, one.unit, one.surface.pixels.?, one.surface.pitch, &where) == err.RTGERR_OK;
        }
        if (!shown and step.had) planes.hide(board, one.unit);
        composer.obtain(rb, board);
        one.entering = false;
        if (shown) {
            one.on_plane = true;
            one.place = step.where.?;
            one.picture.flags |= rtg.RTGPICF_PLANE;
        } else {
            giveUnit(private, one.unit);
            // A plane that would not read it is not asked again.
            one.refused = step.where != null;
        }
        composer.release(rb, board);
    }
}

/// Whether a change to a picture, or its taking off, may be made with the
/// compose lock alone: no plane shows it, is leaving it or is being
/// handed it, so the frames task touches nothing of it but under the
/// compose lock.
///
/// INPUTS:
/// - `one` - the picture; the board's compose lock is held.
pub fn quiet(one: *const Picture) bool {
    return !one.on_plane and !one.leaving and !one.entering;
}

/// A picture a plane shows handed its next pixels: what changed written
/// out of the caches, and the plane shown them. False where the plane
/// will not read them, which leaves it showing the ones before.
///
/// INPUTS:
/// - `rb` - the library.
/// - `board` - the board; its flip lock is held, its compose lock not.
/// - `one` - the picture, on a plane, its new pixels in `surface`.
/// - `changed` - what differs from the ones before, in the picture's
///   coordinates.
pub fn showNext(rb: *RtgBase, board: *rtg.RtgBoard, one: *Picture, changed: rtg.RtgRect) bool {
    const planes = board.ops.?.pictures.?;
    writeBack(rb, one, dueFor(one, changed));
    if (planes.show(board, one.unit, one.surface.pixels.?, one.surface.pitch, &one.place) != err.RTGERR_OK) return false;
    const private = boards.privateOf(board);
    _ = @atomicRmw(u32, &private.compose.flip.plane_changes, .Add, 1, .monotonic);
    return true;
}

/// A picture taken off its plane at once, outside the frames task: its
/// place made in the next frame from what now lies there - the picture,
/// or the buffer once it is off the list - flipped to and waited for,
/// then the plane let go.
///
/// INPUTS:
/// - `rb` - the library.
/// - `board` - a flipped board; its flip lock is held, its compose lock
///   not.
/// - `one` - the picture, on a plane.
/// - `refused` - whether a plane is not to be tried for it again.
pub fn leaveNow(rb: *RtgBase, board: *rtg.RtgBoard, one: *Picture, refused: bool) void {
    const flips = @import("../compose/_flip.zig");
    const private = boards.privateOf(board);
    composer.obtain(rb, board);
    one.on_plane = false;
    one.refused = refused;
    one.picture.flags &= ~rtg.RTGPICF_PLANE;
    flips.note(rb, board, &.{one.place});
    _ = flips.makeNow(rb, board);
    composer.release(rb, board);
    flips.awaitFrame(rb, board);
    board.ops.?.pictures.?.hide(board, one.unit);
    giveUnit(private, one.unit);
}

/// A plane that left a picture for a frame already made let go now,
/// without waiting for the frame task: the picture is going.
///
/// INPUTS:
/// - `board` - the board; its flip lock is held, its compose lock not.
/// - `one` - the picture, `leaving`.
pub fn letGo(board: *rtg.RtgBoard, one: *Picture) void {
    one.leaving = false;
    board.ops.?.pictures.?.hide(board, one.unit);
    giveUnit(boards.privateOf(board), one.unit);
}

// --- what changed, handed on ------------------------------------------------------

/// A rectangle of a buffer the pictures over it changed, told to the
/// board's captures alone: a plane shows it, and the frames have none of
/// it.
///
/// INPUTS:
/// - `rb` - the library.
/// - `board` - the buffer's board.
/// - `bitmap` - the buffer.
/// - `rect` - the rectangle, inside the buffer.
pub fn told(rb: *RtgBase, board: *rtg.RtgBoard, bitmap: *rtg.RtgBitMap, rect: rtg.RtgRect) void {
    if (rect.width <= 0 or rect.height <= 0) return;
    captures.written(rb, board, bitmap, &rect);
}

/// A rectangle of a buffer the pictures over it changed, handed on as a
/// drawing in it is (`RefreshRect`): to the captures, and to the board -
/// noted for its next picture, or delivered - whatever the buffer's own
/// hook would say, which a buffer shown has none of.
///
/// INPUTS:
/// - `rb` - the library.
/// - `board` - the buffer's board.
/// - `bitmap` - the buffer.
/// - `rect` - the rectangle, inside the buffer.
pub fn handOn(rb: *RtgBase, board: *rtg.RtgBoard, bitmap: *rtg.RtgBitMap, rect: rtg.RtgRect) void {
    if (rect.width <= 0 or rect.height <= 0) return;
    captures.written(rb, board, bitmap, &rect);
    _ = composer.handOn(rb, board, bitmap, &rect);
}

// --- tests (host: ./zig build test) -----------------------------------------

const fixture = @import("../_testing.zig");
const testing = fixture.testing;
const flips_mod = @import("../compose/_flip.zig");

const rgb565 = @intFromEnum(rtg.PixelFormat.rgb565);
const displayable = rtg.bitmaps.RTGBMF_DISPLAYABLE;

/// A screen's buffer shown on `board`, painted with mark 1, and two
/// pictures 8 by 6 painted with marks 2 and 3.
const Scene = struct {
    screen: *rtg.RtgBitMap,
    first: *rtg.RtgBitMap,
    second: *rtg.RtgBitMap,

    fn make(rb: *RtgBase, board: *rtg.RtgBoard) !Scene {
        const b = fixture.base(rb);
        const scene = Scene{
            .screen = b.AllocBitMap(board, 16, 12, rgb565, displayable).?,
            .first = b.AllocBitMap(board, 8, 6, rgb565, 0).?,
            .second = b.AllocBitMap(board, 8, 6, rgb565, 0).?,
        };
        fixture.paint(scene.screen, 1);
        fixture.paint(scene.first, 2);
        fixture.paint(scene.second, 3);
        try testing.expectEqual(err.RTGERR_OK, b.ShowBitMap(board, scene.screen));
        return scene;
    }

    fn free(scene: Scene, rb: *RtgBase, board: *rtg.RtgBoard) void {
        const b = fixture.base(rb);
        _ = b.ShowBitMap(board, null);
        b.FreeBitMap(scene.second);
        b.FreeBitMap(scene.first);
        b.FreeBitMap(scene.screen);
    }
};

fn surfaceOf(bitmap: *rtg.RtgBitMap) *const rtg.Surface {
    return @ptrCast(bitmap);
}

/// Whether the glass shows the buffer marked 1 but for the picture marked
/// `mark` at (4, 3), 8 by 6 - or nowhere for mark 0.
fn glassHas(board: *rtg.RtgBoard, mark: u16) bool {
    var y: u32 = 0;
    while (y < 12) : (y += 1) {
        var x: u32 = 0;
        while (x < 16) : (x += 1) {
            const inside = mark != 0 and x >= 4 and x < 12 and y >= 3 and y < 9;
            const want = if (inside) fixture.painted(mark, x - 4, y - 3) else fixture.painted(1, x, y);
            if (fixture.glassAt(board, x, y) != want) return false;
        }
    }
    return true;
}

test "a picture handle over a flipped board's buffer is taken from where it is, the buffer untouched" {
    const rb = try fixture.setUp();
    defer fixture.kexec.deinit();
    const b = fixture.base(rb);
    const board = try fixture.makeFlipped(rb, 16, 12);
    const scene = try Scene.make(rb, board);
    const private = boards.privateOf(board);

    // Laid: the next picture has it, and the buffer has what it had.
    const handle = b.LayPicture(scene.screen, surfaceOf(scene.first), &.{ .x = 4, .y = 3, .width = 8, .height = 6 }).?;
    try testing.expectEqual(rtg.RtgRect{ .x = 4, .y = 3, .width = 8, .height = 6 }, handle.area);
    try testing.expectEqual(@as(u32, 0), handle.flags & rtg.RTGPICF_PLANE);
    flips_mod.service(rb, board);
    try testing.expect(glassHas(board, 2));
    const line: [*]const u16 = @ptrCast(@alignCast(scene.screen.pixels.? + 4 * scene.screen.pitch));
    try testing.expectEqual(fixture.painted(1, 5, 4), line[5]);
    try testing.expect(private.compose.flip.laid_pixels >= 48);

    // The next picture, all of it different: both frames have it in turn.
    try testing.expectEqual(err.RTGERR_OK, b.ChangePicture(handle, surfaceOf(scene.second), &.{ .x = 0, .y = 0, .width = 16, .height = 12 }));
    flips_mod.service(rb, board);
    try testing.expect(glassHas(board, 3));
    // Refused, and the one before still handle: another format, too small.
    var small = scene.second.*;
    small.width = 4;
    try testing.expectEqual(err.RTGERR_BOUNDS, b.ChangePicture(handle, @ptrCast(&small), null));
    var other = scene.second.*;
    other.format = .bgra32;
    try testing.expectEqual(err.RTGERR_BAD_FORMAT, b.ChangePicture(handle, @ptrCast(&other), null));

    // Taken off: the buffer is seen again, in both frames.
    b.UnlayPicture(handle);
    flips_mod.service(rb, board);
    try testing.expect(glassHas(board, 0));
    try testing.expectEqual(@as(u32, 0), private.picture_count);

    // Refused outright: outside the buffer, another format.
    try testing.expect(b.LayPicture(scene.screen, surfaceOf(scene.first), &.{ .x = 12, .y = 3, .width = 8, .height = 6 }) == null);
    try testing.expect(b.LayPicture(scene.screen, @ptrCast(&other), &.{ .x = 4, .y = 3, .width = 8, .height = 6 }) == null);

    scene.free(rb, board);
    fixture.driverBase(rb).DeleteBoard(board);
    try fixture.tearDown(rb);
}

test "a plane takes a picture handle where nothing else lies, and gives it back through a frame of the buffer" {
    const rb = try fixture.setUp();
    defer fixture.kexec.deinit();
    const fk = fixture.fakeOf(rb);
    const b = fixture.base(rb);
    fk.picture_plane = true;
    const board = try fixture.makeFlipped(rb, 16, 12);
    fk.picture_plane = false;
    const scene = try Scene.make(rb, board);

    // Laid: a plane shows it at its place on the display, its pixels
    // the picture's own.
    const handle = b.LayPicture(scene.screen, surfaceOf(scene.first), &.{ .x = 4, .y = 3, .width = 8, .height = 6 }).?;
    flips_mod.service(rb, board);
    try testing.expectEqual(@as(u32, 1), fk.log.plane_shows);
    try testing.expectEqual(scene.first.pixels.?, @constCast(fk.log.plane_pixels.?));
    try testing.expectEqual(rtg.RtgRect{ .x = 4, .y = 3, .width = 8, .height = 6 }, fk.log.plane_place);
    try testing.expect(handle.flags & rtg.RTGPICF_PLANE != 0);

    // The next one goes to the plane, and no frame is made for it.
    const flips_before = fk.log.flips;
    try testing.expectEqual(err.RTGERR_OK, b.ChangePicture(handle, surfaceOf(scene.second), &.{ .x = 5, .y = 4, .width = 2, .height = 2 }));
    flips_mod.service(rb, board);
    try testing.expectEqual(@as(u32, 2), fk.log.plane_shows);
    try testing.expectEqual(scene.second.pixels.?, @constCast(fk.log.plane_pixels.?));
    try testing.expectEqual(flips_before, fk.log.flips);
    try testing.expectEqual(@as(u32, 1), boards.privateOf(board).compose.flip.plane_changes);

    // A capture has it where the plane shows it.
    const capture = b.OpenDisplayCapture(board, null).?;
    var into: [16 * 12]u16 = undefined;
    const surface = rtg.Surface{ .pixels = @ptrCast(&into), .width = 16, .height = 12, .pitch = 32, .size_bytes = @sizeOf(@TypeOf(into)), .format = .rgb565 };
    _ = b.ReadDisplayCapture(capture, &surface, null, rtg.RTGCRF_WHOLE);
    try testing.expectEqual(fixture.painted(3, 1, 1), into[4 * 16 + 5]);
    try testing.expectEqual(fixture.painted(1, 0, 0), into[0]);
    b.CloseDisplayCapture(capture);

    // Taken off: a frame of the buffer is flipped to before the plane
    // is let go, so the buffer is on the glass when the plane goes.
    b.UnlayPicture(handle);
    try testing.expectEqual(@as(u32, 1), fk.log.plane_hides);
    try testing.expect(fk.log.plane_flips_hidden > flips_before);
    try testing.expect(glassHas(board, 0));

    // A plane that will not read a picture leaves it to the frames.
    fk.plane_answer = err.RTGERR_NOT_SUPPORTED;
    const refused = b.LayPicture(scene.screen, surfaceOf(scene.first), &.{ .x = 4, .y = 3, .width = 8, .height = 6 }).?;
    flips_mod.service(rb, board);
    try testing.expectEqual(@as(u32, 0), refused.flags & rtg.RTGPICF_PLANE);
    try testing.expect(glassHas(board, 2));
    b.UnlayPicture(refused);
    fk.plane_answer = err.RTGERR_OK;

    scene.free(rb, board);
    fixture.driverBase(rb).DeleteBoard(board);
    try fixture.tearDown(rb);
}

test "on a board whose display reads the buffer itself, a picture is copied into the buffer" {
    const rb = try fixture.setUp();
    defer fixture.kexec.deinit();
    const b = fixture.base(rb);
    const board = try fixture.makeDisplay(rb, 16, 12);
    const scene = try Scene.make(rb, board);

    const handle = b.LayPicture(scene.screen, surfaceOf(scene.first), &.{ .x = 4, .y = 3, .width = 8, .height = 6 }).?;
    const line: [*]const u16 = @ptrCast(@alignCast(scene.screen.pixels.? + 4 * scene.screen.pitch));
    try testing.expectEqual(fixture.painted(2, 1, 1), line[5]);
    try testing.expectEqual(err.RTGERR_OK, b.ChangePicture(handle, surfaceOf(scene.second), &.{ .x = 4, .y = 4, .width = 2, .height = 1 }));
    try testing.expectEqual(fixture.painted(3, 1, 1), line[5]);
    // Outside what changed, the buffer keeps the picture before.
    try testing.expectEqual(fixture.painted(2, 2, 1), line[6]);
    b.UnlayPicture(handle);

    scene.free(rb, board);
    fixture.driverBase(rb).DeleteBoard(board);
    try fixture.tearDown(rb);
}
