// SPDX-License-Identifier: MPL-2.0
//! ChangeLayerPicture: the next picture of a swapchain in place of the
//! one a layer shows, of which only what changed is copied on to the
//! display - a browser's page, whose frames tell what of them is new.

const sdk = @import("sdk");
const graphics = sdk.graphics;
const rtg = sdk.rtg;

const _layerinfo = @import("../layerinfo/_layerinfo.zig");
const Layer = _layerinfo.Layer;
const compose = @import("_compose.zig");
const _locks = @import("../locks/_locks.zig");
const LayersBase = @import("../layers.zig").LayersBase;

/// Shows another picture in place of the one a layer shows, copying to
/// the display only the part that differs.
///
/// SYNOPSIS:
/// ```zig
/// fn ChangeLayerPicture(lb: *LayersBase, layer: *Layer, picture: *const rtg.Surface, changed: ?*const graphics.Rect) bool
/// ```
///
/// SINCE: 0.22. LVO -156.
///
/// INPUTS:
/// - `layer` - the layer, showing a picture (`ShowLayerPicture`).
/// - `picture` - the new picture, in the display's pixels, at least as
///   large as the area the picture before it was shown over.
/// - `changed` - where it differs from the picture before it, in the
///   **layer's** coordinates; null where nothing does.
///
/// RESULT:
/// True when the new picture is shown. False, and the picture before it
/// still shown, for a layer that shows no picture, a picture not in the
/// display's pixels, or one smaller than the area.
///
/// BEHAVIOR:
/// The new picture is shown over the same area as the one before it,
/// whose place it takes: what of `changed` can be seen is copied from it
/// on to the display at once, and all of it is copied whenever that part
/// of the layer is shown again - uncovered, moved, brought forward. What
/// is outside `changed` is taken to be on the display already, as the
/// picture before it had it: a frame that differs from the one before
/// only where it says costs a copy of that, not of the area.
///
/// CONTEXT:
/// - Waits: yes, while another task holds the layer.
/// - Interrupts: no. It may wait.
/// - Locks: the layer's, taken here; no spinlock may be held.
/// - Process: a Task will do.
///
/// OWNERSHIP:
/// As `ShowLayerPicture`'s: the new picture is read by whichever task
/// shows the layer until another takes its place or `ShowLayerPicture`
/// is called with null. The picture before it is read no more once this
/// has returned true, and may be drawn into again. `changed` is only
/// read.
///
/// NOTES:
/// - Two pictures that take turns - one shown while the next is drawn -
///   each differ from the one before by what was drawn into the next; a
///   change left out shows the picture before it there until that part
///   of the layer is shown again.
///
/// BUGS:
/// None known.
///
/// SEE ALSO:
/// `ShowLayerPicture`
///
/// EXAMPLES:
/// ```zig
/// // The next frame of a page, of which a spinner's square is new.
/// const spinner = graphics.Rect{ .min_x = left + 8, .min_y = top + 8, .max_x = left + 24, .max_y = top + 24 };
/// if (!lb.ChangeLayerPicture(layer, &next, &spinner)) _ = lb.ShowLayerPicture(layer, &next, &inside);
/// ```
pub fn ChangeLayerPicture(lb: *LayersBase, layer: *Layer, picture: *const rtg.Surface, changed: ?*const graphics.Rect) bool {
    if (!compose.on(layer.info) or layer.super != null) return false;
    _locks.holdOne(lb, layer);
    defer _locks.releaseOne(lb, layer);
    if (layer.own == null) return false;
    return compose.changePicture(lb, layer, picture, if (changed) |c| c.* else null);
}
