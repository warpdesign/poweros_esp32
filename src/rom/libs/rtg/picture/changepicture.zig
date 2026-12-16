// SPDX-License-Identifier: MPL-2.0
//! ChangePicture: the next picture laid in place of the one before, or
//! the same one drawn in, and what differs handed on.

const sdk = @import("sdk");
const rtg = sdk.rtg;
const err = rtg.errors;
const RtgBase = @import("../rtg.zig").RtgBase;
const composer = @import("../compose/_compose.zig");
const flips = @import("../compose/_flip.zig");
const pictures = @import("_picture.zig");

/// Lays another picture where one lies, or says the one there changed.
///
/// SYNOPSIS:
/// ```zig
/// fn ChangePicture(rb: *RtgBase, laid: *rtg.RtgPicture, picture: ?*const rtg.Surface, changed: ?*const rtg.RtgRect) i32
/// ```
///
/// SINCE: 1.57. LVO -272.
///
/// INPUTS:
/// - `laid` - what `LayPicture` answered.
/// - `picture` - the next picture, in the buffer's format and at least
///   the area's size; null for the one laid, drawn in.
/// - `changed` - where it differs from the one seen until now, in the
///   buffer's coordinates; cut to the area. Null for nowhere.
///
/// RESULT:
/// RTGERR_OK; RTGERR_BAD_FORMAT for a picture in another format,
/// RTGERR_BOUNDS for one smaller than the area, RTGERR_BAD_ARG for one
/// without pixels - the one before still laid.
///
/// BEHAVIOR:
/// The next picture is seen from the next frame: what `changed` covers is
/// made again from it, and the rest is taken to be what was seen before.
/// A plane that shows it is handed the new pixels, what changed in them
/// since it last had them written out of the caches first; a plane that
/// will not read them gives the picture back to the library's picture
/// for good. Where the library makes no picture of the buffer, `changed`
/// is copied into it.
///
/// It returns once the picture before is no longer read - by the plane,
/// the library or a capture - so the caller may draw in it again. Where
/// no plane shows the picture that is at once: nothing waits for the
/// board's frames.
///
/// CONTEXT:
/// - Waits: for the board's flip lock and its compose lock, and for the
///   display where a plane shows the picture.
/// - Interrupts: no.
/// - Locks: no spinlock may be held.
/// - Process: a Task will do.
///
/// OWNERSHIP:
/// As `LayPicture`'s: the new picture's pixels are read until the next
/// change or `UnlayPicture`, and the caller's `Surface` is copied.
///
/// BUGS:
/// None known.
///
/// SEE ALSO:
/// `LayPicture`, `UnlayPicture`
///
/// EXAMPLES:
/// ```zig
/// // A swapchain's next image, of which only a caret's place changed.
/// _ = rb.ChangePicture(laid, &images[next], &caret);
/// ```
pub fn ChangePicture(rb: *RtgBase, laid: *rtg.RtgPicture, picture: ?*const rtg.Surface, changed: ?*const rtg.RtgRect) i32 {
    const one = pictures.of(laid);
    const board = one.board;
    const area = laid.area;
    if (picture) |next| {
        if (next.pixels == null) return err.RTGERR_BAD_ARG;
        if (next.format != one.surface.format) return err.RTGERR_BAD_FORMAT;
        if (next.width < area.width or next.height < area.height) return err.RTGERR_BOUNDS;
    }
    const what: rtg.RtgRect = if (changed) |rect| pictures.cut(rect.*, area) else .{};
    const differs = what.width > 0 and what.height > 0;

    // No plane has it: the compose lock alone, which every picture the
    // library makes is made under, and nothing waits for a frame.
    composer.obtain(rb, board);
    if (pictures.quiet(one)) {
        if (picture) |next| {
            one.surface = next.*;
            laid.picture = next;
        }
        if (differs and pictures.copiesInto(board, one)) pictures.flatten(rb, one, what);
        composer.release(rb, board);
        if (differs) pictures.handOn(rb, board, laid.bitmap, what);
        return err.RTGERR_OK;
    }
    composer.release(rb, board);

    flips.obtain(rb, board);
    composer.obtain(rb, board);
    if (picture) |next| {
        one.surface = next.*;
        laid.picture = next;
    }
    const on_plane = one.on_plane;
    if (!on_plane and differs and pictures.copiesInto(board, one)) pictures.flatten(rb, one, what);
    composer.release(rb, board);
    if (on_plane and (picture != null or differs)) {
        const local = rtg.RtgRect{ .x = what.x - area.x, .y = what.y - area.y, .width = what.width, .height = what.height };
        if (!pictures.showNext(rb, board, one, local)) pictures.leaveNow(rb, board, one, true);
    }
    flips.release(rb, board);

    if (!differs) return err.RTGERR_OK;
    if (on_plane) {
        // The frames have none of it; the captures have.
        pictures.told(rb, board, laid.bitmap, what);
        return err.RTGERR_OK;
    }
    pictures.handOn(rb, board, laid.bitmap, what);
    return err.RTGERR_OK;
}
