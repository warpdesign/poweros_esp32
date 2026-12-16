// SPDX-License-Identifier: MIT
//! Pictures laid over a buffer: a caller's picture seen in place of part
//! of a buffer the board shows, without being copied into it.
//!
//! A window that shows frames made somewhere else - a browser's page, a
//! swapchain's image - would copy each frame into the screen's buffer,
//! and the board would copy the screen's buffer on to the glass after.
//! A picture laid over the buffer (`LayPicture`) is read from where it
//! is instead: the library takes its pixels in place of the buffer's
//! over the part it covers, as it makes the board's picture, and a board
//! with a plane to spare (`RtgPictureOps`) scans it out itself, with
//! nothing copied at all.
//!
//! Whatever the board does, the picture is seen where it lies - on a
//! board the library makes no picture for, or one that shows the buffer
//! scaled, it is copied into the buffer as it changes - so the caller
//! needs no second way. Its part of the buffer is the picture's while it
//! lies there: what is drawn into the buffer under it is not seen.
//!
//! A display capture sees it as the glass does. A capture of the buffer
//! itself sees the buffer with the picture laid over it.

const bitmaps = @import("bitmaps.zig");

/// A picture laid over a buffer, as LayPicture hands it out. Every field
/// is for the caller to read and the library to write.
pub const RtgPicture = extern struct {
    /// The buffer it lies over.
    bitmap: *bitmaps.RtgBitMap,
    /// The picture: its pixels are read from here.
    picture: *const bitmaps.Surface,
    /// Where it lies in the buffer, in the buffer's coordinates, cut to
    /// the buffer and to the picture's size: the picture's top left is
    /// the rectangle's.
    area: bitmaps.RtgRect = .{},
    /// `RTGPICF_*`.
    flags: u32 = 0,
};

/// RtgPicture.flags: a plane of the board's shows it now, and nothing of
/// it is copied.
pub const RTGPICF_PLANE: u32 = 1 << 0;
