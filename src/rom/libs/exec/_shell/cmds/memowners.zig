// SPDX-License-Identifier: MPL-2.0
//! memowners [<number>]: who holds the memory. Every region is walked and
//! its blocks summed by owner (`sdk.exec.memowners`): the system, each
//! task by its number and name, and the numbers of tasks that have ended -
//! what they left behind. With a number, that owner's largest blocks, the
//! largest first.
//!
//! The walk is made with exec's memory list locked and the names are taken
//! under Disable; what is printed was copied out first.

const sdk = @import("sdk");
const _shell = @import("../shell.zig");
const Shell = _shell.Shell;
const Args = _shell.Args;

pub const name = "memowners";
pub const usage = "memowners [<number>]";
pub const help =
    \\  memowners [<number>] who holds the memory: the system, each task, the ended ones;
    \\                       with a task's number, its blocks
    \\
;

/// How many owners one look keeps apart; the rest are counted together.
const max_owners = 48;
/// How many of one owner's blocks are listed: its largest.
const max_blocks = 48;

pub fn run(shell: *Shell, args: *Args) anyerror!void {
    const sys = shell.base.iface();
    if (args.peek() != null) return blocksOf(shell, try args.number());

    var tally: sdk.exec.memowners.Tally(max_owners) = .{};
    tally.take(sys);
    tally.name(sys);
    tally.sort();
    shell.print("owner  task                      blocks       bytes     private\n", .{});
    for (tally.owners[0..tally.used]) |*owner| {
        if (owner.system()) {
            shell.print("system                          %6u  %10zu  %10zu\n", .{ owner.blocks, owner.bytes, owner.private_bytes });
            continue;
        }
        const task: [*:0]const u8 = if (owner.living) @ptrCast(&owner.name) else "(ended)";
        shell.print("%5u  %-24s  %6u  %10zu  %10zu\n", .{ owner.id, task, owner.blocks, owner.bytes, owner.private_bytes });
    }
    if (tally.rest_owners != 0) {
        shell.print("%5u  more owners               %6u  %10zu  %10zu\n", .{ tally.rest_owners, tally.rest.blocks, tally.rest.bytes, tally.rest.private_bytes });
    }
    shell.print("free   in %u chunks                       %10zu\n", .{ tally.free_chunks, tally.free_bytes });
    // Of the system's: exec's VM pool, the memory behind reservations'
    // pages - what of it no page uses.
    shell.print("  of the system's, exec's VM pool has %10zu free\n", .{@import("../../vm/_vm.zig").freePages() * 4096});
    if (comptime @import("../../../../../arch/arch.zig").vm) |vm| {
        const c = vm.census();
        shell.print("  the window's tables: %zu, %zu and %zu of levels 1 to 3; pages with the pool's memory %zu, with callers' %zu\n", .{ c.l1, c.l2, c.l3, c.pages, c.foreign });
    }
    if (tally.damaged) |at| {
        shell.print("%u regions, %u blocks - damaged at 0x%08zx, the rest of that region not counted\n", .{ tally.regions, tally.blocks, at });
    } else {
        shell.print("%u regions, %u blocks, every one readable\n", .{ tally.regions, tally.blocks });
    }
}

/// One block of the owner asked about, copied out under the lock.
const Block = struct {
    address: usize,
    bytes: usize,
    private: bool,
};

/// The blocks of owner `id`, address and size: the `max_blocks` largest,
/// the largest first.
fn blocksOf(shell: *Shell, id: u32) void {
    const sys = shell.base.iface();
    var blocks: [max_blocks]Block = undefined;
    var count: usize = 0;
    var more: u32 = 0;
    var bytes: usize = 0;
    // By size: below 64 KiB, below 1 MiB, below 2 MiB, exactly exec's VM
    // pool's blocks (a granule and a page), and larger.
    var sizes: [5]struct { count: u32 = 0, bytes: usize = 0 } = @splat(.{});
    const list = sys.LockExecList(sdk.exec.EXECLIST_MEMORY).?;
    var it = list.iterator();
    while (it.next()) |node| {
        const region: *const sdk.exec.MemHeader = @fieldParentPtr("node", node);
        var walk = sdk.exec.RegionWalk.init(region);
        while (walk.next()) |stretch| {
            if (stretch.free or stretch.owner != id) continue;
            bytes += stretch.bytes;
            const block: Block = .{ .address = stretch.start + sdk.exec.MEM_BLOCKSIZE, .bytes = stretch.bytes - sdk.exec.MEM_BLOCKSIZE, .private = stretch.private };
            const pool_block = sdk.exec.VM_GRANULE + 4096;
            const bucket: usize = if (block.bytes < 64 * 1024) 0 else if (block.bytes < 1 << 20) 1 else if (block.bytes < pool_block) 2 else if (block.bytes < pool_block + sdk.exec.MEM_BLOCKSIZE * 4) 3 else 4;
            sizes[bucket].count += 1;
            sizes[bucket].bytes += block.bytes;
            if (count < blocks.len) {
                blocks[count] = block;
                count += 1;
                continue;
            }
            // Full: in the place of the smallest kept, when larger.
            more += 1;
            var least: usize = 0;
            for (blocks[1..], 1..) |b, i| {
                if (b.bytes < blocks[least].bytes) least = i;
            }
            if (block.bytes > blocks[least].bytes) blocks[least] = block;
        }
    }
    sys.UnlockExecList(sdk.exec.EXECLIST_MEMORY);

    // The largest first: an insertion sort of a few dozen.
    var i: usize = 1;
    while (i < count) : (i += 1) {
        const b = blocks[i];
        var j = i;
        while (j > 0 and blocks[j - 1].bytes < b.bytes) : (j -= 1) blocks[j] = blocks[j - 1];
        blocks[j] = b;
    }
    shell.print("block       size        private\n", .{});
    for (blocks[0..count]) |*block| {
        const private: [*:0]const u8 = if (block.private) "private" else "";
        shell.print("0x%08zx  %10zu  %s\n", .{ block.address, block.bytes, private });
    }
    if (more != 0) shell.print("... and %u smaller\n", .{more});
    const names = [_][*:0]const u8{ "below 64 KiB", "64 KiB to 1 MiB", "1 to 2 MiB", "the VM pool's", "larger" };
    for (sizes, names) |b, n| {
        if (b.count != 0) shell.print("  %-16s %6u blocks  %10zu bytes\n", .{ n, b.count, b.bytes });
    }
    shell.print("%u blocks, %zu bytes with their MemBlocks\n", .{ @as(u32, @intCast(count)) + more, bytes });
}
