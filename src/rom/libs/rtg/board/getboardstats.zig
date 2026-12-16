// SPDX-License-Identifier: MPL-2.0
//! GetBoardStats: What a board that refreshes itself has been through.

const sdk = @import("sdk");
const rtg = sdk.rtg;
const RtgBase = @import("../rtg.zig").RtgBase;
const frames = @import("../frame/_frame.zig");
const copyOut = _board.copyOut;
const privateOf = _board.privateOf;
const _board = @import("_board.zig");

/// Reads what a board that refreshes itself has been through.
///
/// SYNOPSIS:
/// ```zig
/// fn GetBoardStats(_: *RtgBase, board: *rtg.RtgBoard, stats: *rtg.RtgBoardStats, size: u32) u32
/// ```
///
/// SINCE: 1.0. LVO -32.
///
/// INPUTS:
/// - `board` - the board.
/// - `stats` - where the answer goes.
/// - `size` - how many bytes `stats` has: `@sizeOf(RtgBoardStats)`.
///
/// RESULT:
/// How many bytes were written, as for `GetBoardInfo`.
///
/// BEHAVIOR:
/// The driver fills in what it counts - frames sent, frames late - and the
/// library adds what it counts itself: how many times a buffer was shown,
/// the frames the driver said ended (`blanks`, `FrameDone`), and on a
/// board it composes the pictures it made, the pixels it fetched into
/// them and the time that took, the pixels taken from pictures laid over
/// a buffer, and the planes' changes - each going up from the board's
/// making, so a caller reads them twice and takes the difference. All
/// zeroes but those for a board that counts nothing.
/// `BoardControl(RTGCTRL_RESET_STATS)` starts the counts again, except
/// the frames', which only go up.
///
/// CONTEXT:
/// - Waits: no.
/// - Interrupts: no.
/// - Locks: none needed.
/// - Process: a Task will do.
///
/// OWNERSHIP:
/// Nothing is allocated.
///
/// BUGS:
/// None known.
///
/// SEE ALSO:
/// `GetBoardInfo`, `BoardControl`, `WaitVBlank`
///
/// EXAMPLES:
/// ```zig
/// var stats: rtg.RtgBoardStats = .{};
/// _ = rb.GetBoardStats(board, &stats, @sizeOf(rtg.RtgBoardStats));
/// ```
pub fn GetBoardStats(_: *RtgBase, board: *rtg.RtgBoard, stats: *rtg.RtgBoardStats, size: u32) u32 {
    var whole: rtg.RtgBoardStats = .{};
    if (board.ops) |ops| {
        if (ops.stats) |read| read(board, &whole);
    }
    const private = privateOf(board);
    whole.buffer_swaps = private.buffer_swaps;
    whole.blanks = frames.count(&private.frames);
    const flip = &private.compose.flip;
    whole.frames_made = flip.pictures;
    whole.direct_flips = flip.direct_flips;
    whole.composed_kpixels = @truncate(@atomicLoad(u64, &flip.composed_pixels, .monotonic) / 1000);
    whole.compose_ms = @truncate(@atomicLoad(u64, &flip.compose_us, .monotonic) / 1000);
    whole.laid_kpixels = @truncate(@atomicLoad(u64, &flip.laid_pixels, .monotonic) / 1000);
    whole.plane_changes = @atomicLoad(u32, &flip.plane_changes, .monotonic);
    return copyOut(rtg.RtgBoardStats, &whole, stats, size);
}
