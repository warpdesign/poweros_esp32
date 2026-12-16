// SPDX-License-Identifier: MPL-2.0
//! LayPicture: a caller's picture laid over part of a buffer, seen there
//! in place of the buffer's pixels without being copied into it.

const sdk = @import("sdk");
const exec = sdk.exec;
const rtg = sdk.rtg;
const RtgBase = @import("../rtg.zig").RtgBase;
const boards = @import("../board/_board.zig");
const composer = @import("../compose/_compose.zig");
const pictures = @import("_picture.zig");

/// Lays a picture over part of a buffer.
///
/// SYNOPSIS:
/// ```zig
/// fn LayPicture(rb: *RtgBase, bitmap: *rtg.RtgBitMap, picture: *const rtg.Surface, area: *const rtg.RtgRect) ?*rtg.RtgPicture
/// ```
///
/// SINCE: 1.57. LVO -268.
///
/// INPUTS:
/// - `bitmap` - the buffer, one of a board's: a screen's, which the board
///   shows.
/// - `picture` - the picture, in the buffer's format.
/// - `area` - where in the buffer, in its coordinates, wholly inside it:
///   the picture's top left lands on the area's. Cut to the picture's
///   size.
///
/// RESULT:
/// The picture as it lies, or null: a buffer of no board or without
/// pixels, a picture in another format or without pixels, an area not
/// wholly inside the buffer or empty, a format whose pixels are not
/// whole bytes, or no memory.
///
/// BEHAVIOR:
/// From the next frame the picture is seen over `area` wherever the
/// buffer is, in place of what the buffer holds there: read from where
/// it is, by a plane of the board where one is free and nothing else
/// lies over the place (`RTGPICF_PLANE` in the answer's `flags` while it
/// does), else as the library makes the board's picture. Where it makes
/// none of the buffer - a display that reads the buffer itself, a band
/// that shows it scaled - the picture is copied into the buffer, now and
/// as it changes. A capture of the display, or of the buffer, has it as
/// the glass does.
///
/// What is drawn into the buffer under the picture is not seen while it
/// lies there. Pictures laid over one another show the one laid last.
///
/// CONTEXT:
/// - Waits: for the board's lock, its flip lock and its compose lock, and
///   for the display where a plane takes the picture.
/// - Interrupts: no.
/// - Locks: no spinlock may be held.
/// - Process: a Task will do.
///
/// OWNERSHIP:
/// The answer is the caller's until `UnlayPicture`, which comes before
/// the buffer is freed and before the board goes. The picture's pixels
/// are read for as long as it lies there, from any task: they are not to
/// be drawn in meanwhile - `ChangePicture` hands over the next ones. The
/// caller's `Surface` is copied: it may be filled in again for the next.
///
/// NOTES:
/// - A plane reads the picture past the caches; the library writes what
///   changed out of them before it hands a plane the picture.
///
/// BUGS:
/// None known.
///
/// SEE ALSO:
/// `ChangePicture`, `UnlayPicture`, `RefreshRect`
///
/// EXAMPLES:
/// ```zig
/// // A page's frame shown in a screen's buffer, then the next one.
/// const laid = rb.LayPicture(screen_buffer, &frame, &.{ .x = left, .y = top, .width = w, .height = h }) orelse return copyInstead();
/// _ = rb.ChangePicture(laid, &next_frame, &damage);
/// rb.UnlayPicture(laid);
/// ```
pub fn LayPicture(rb: *RtgBase, bitmap: *rtg.RtgBitMap, picture: *const rtg.Surface, area: *const rtg.RtgRect) ?*rtg.RtgPicture {
    const sys = rb.sys_base;
    const board: *rtg.RtgBoard = @ptrCast(@alignCast(bitmap.board orelse return null));
    if (bitmap.pixels == null or picture.pixels == null) return null;
    if (picture.format != bitmap.format or !composer.takes(rb, bitmap.format)) return null;
    if (area.x < 0 or area.y < 0 or area.width <= 0 or area.height <= 0) return null;
    if (@as(i64, area.x) + area.width > bitmap.width or @as(i64, area.y) + area.height > bitmap.height) return null;
    const reach = rtg.RtgRect{
        .x = area.x,
        .y = area.y,
        .width = @min(area.width, @as(i32, @intCast(@min(picture.width, 0x7FFF_FFFF)))),
        .height = @min(area.height, @as(i32, @intCast(@min(picture.height, 0x7FFF_FFFF)))),
    };
    if (reach.width <= 0 or reach.height <= 0) return null;

    const memory = sys.AllocMem(@sizeOf(pictures.Picture), exec.MEMF_ANY | exec.MEMF_CLEAR) orelse return null;
    // The board's, not the task's that happened to lay it.
    _ = sys.SetMemOwner(memory, null);
    const one: *pictures.Picture = @ptrCast(@alignCast(memory));
    one.* = .{
        .picture = .{ .bitmap = bitmap, .picture = picture, .area = reach },
        .board = board,
        .surface = picture.*,
        .bytes = rb.iface().RtgFormatBits(@intFromEnum(bitmap.format)) / 8,
    };

    const private = boards.privateOf(board);
    // Where the board is shown as it is to be shown with the picture
    // there - the library's picture already - the compose lock alone, and
    // nothing waits for the board's frames.
    composer.obtain(rb, board);
    sys.AddTail(&private.pictures, &one.node);
    _ = @atomicRmw(u32, &private.picture_count, .Add, 1, .release);
    const settled = composer.settled(board);
    if (settled and pictures.copiesInto(board, one)) pictures.flatten(rb, one, reach);
    if (!settled) {
        sys.Remove(&one.node);
        _ = @atomicRmw(u32, &private.picture_count, .Sub, 1, .release);
    }
    composer.release(rb, board);
    if (!settled) {
        // A display that read the buffer itself now shows the library's
        // picture: the board is shown again, under all its locks.
        boards.obtain(rb, board);
        composer.obtainWhole(rb, board);
        sys.AddTail(&private.pictures, &one.node);
        _ = @atomicRmw(u32, &private.picture_count, .Add, 1, .release);
        _ = composer.resettle(rb, board);
        if (pictures.copiesInto(board, one)) pictures.flatten(rb, one, reach);
        composer.releaseWhole(rb, board);
        boards.release(rb, board);
    }
    pictures.handOn(rb, board, bitmap, reach);
    return &one.picture;
}
