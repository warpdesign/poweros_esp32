// SPDX-License-Identifier: MPL-2.0
//! UnlayPicture: the buffer seen again where a picture lay.

const sdk = @import("sdk");
const rtg = sdk.rtg;
const RtgBase = @import("../rtg.zig").RtgBase;
const boards = @import("../board/_board.zig");
const composer = @import("../compose/_compose.zig");
const pictures = @import("_picture.zig");

/// Takes a picture off its buffer.
///
/// SYNOPSIS:
/// ```zig
/// fn UnlayPicture(rb: *RtgBase, laid: ?*rtg.RtgPicture) void
/// ```
///
/// SINCE: 1.57. LVO -276.
///
/// INPUTS:
/// - `laid` - what `LayPicture` answered, or null, which does nothing.
///
/// RESULT:
/// Nothing.
///
/// BEHAVIOR:
/// From the next frame the buffer is seen where the picture lay, as it
/// is: a caller that wants the picture to stay puts it into the buffer
/// first. A plane that showed the picture is let go once a frame made of
/// the buffer is on the glass, so nothing else is seen between. A
/// display that reads the buffer itself where nothing of the library's
/// lies over it does so again.
///
/// When this returns nothing reads the picture: the plane, the library or
/// a capture.
///
/// CONTEXT:
/// - Waits: for the board's lock, its flip lock and its compose lock, and
///   for the display where a plane showed the picture.
/// - Interrupts: no.
/// - Locks: no spinlock may be held.
/// - Process: a Task will do.
///
/// OWNERSHIP:
/// The answer of `LayPicture` is freed: it is not to be used again.
///
/// BUGS:
/// None known.
///
/// SEE ALSO:
/// `LayPicture`, `ChangePicture`
///
/// EXAMPLES:
/// ```zig
/// // The last frame kept in the buffer, and the picture taken off it.
/// copyInto(screen_buffer, &frame, area);
/// rb.UnlayPicture(laid);
/// ```
pub fn UnlayPicture(rb: *RtgBase, laid: ?*rtg.RtgPicture) void {
    const handle = laid orelse return;
    const sys = rb.sys_base;
    const one = pictures.of(handle);
    const board = one.board;
    const bitmap = handle.bitmap;
    const area = handle.area;
    const private = boards.privateOf(board);

    // No plane has it, and the board is shown as it is to be shown without
    // it: the compose lock alone, and nothing waits for the board's frames.
    composer.obtain(rb, board);
    if (pictures.quiet(one)) {
        // Where it was, to be put back in its place among the others.
        const before = one.node.pred.?;
        sys.Remove(&one.node);
        _ = @atomicRmw(u32, &private.picture_count, .Sub, 1, .release);
        if (composer.settled(board)) {
            composer.release(rb, board);
            pictures.handOn(rb, board, bitmap, area);
            sys.FreeMem(one, @sizeOf(pictures.Picture));
            return;
        }
        sys.Insert(&private.pictures, &one.node, if (before.pred == null) null else before);
        _ = @atomicRmw(u32, &private.picture_count, .Add, 1, .release);
    }
    composer.release(rb, board);

    boards.obtain(rb, board);
    composer.obtainWhole(rb, board);
    sys.Remove(&one.node);
    _ = @atomicRmw(u32, &private.picture_count, .Sub, 1, .release);
    const was_on_plane = one.on_plane;
    if (was_on_plane) {
        // Its place made of the buffer in the next frame, and the plane
        // let go once that is on the glass.
        composer.release(rb, board);
        pictures.leaveNow(rb, board, one, false);
        composer.obtain(rb, board);
    } else if (one.leaving) {
        // It left its plane for the frame just made, which has it: the
        // plane goes now, and the buffer comes in the next one.
        composer.release(rb, board);
        pictures.letGo(board, one);
        composer.obtain(rb, board);
    }
    _ = composer.resettle(rb, board);
    composer.releaseWhole(rb, board);
    boards.release(rb, board);

    if (was_on_plane) {
        pictures.told(rb, board, bitmap, area);
    } else {
        pictures.handOn(rb, board, bitmap, area);
    }
    sys.FreeMem(one, @sizeOf(pictures.Picture));
}
