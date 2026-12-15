// SPDX-License-Identifier: MPL-2.0
//! signal <number> <C|D|E|F>: a task sent one of its break signals, as
//! dos's Break sends a CLI's - Ctrl-C to Ctrl-F, SIGBREAKF_CTRL_C up -
//! by the task's number (`Task.id`, as `memowners`, `tasks` and `locks`
//! show it): for a task with no CLI, a C program's own commands among
//! them. A C program takes Ctrl-E as the call for its memory report
//! (sdk/c/poweros/memory.zig, with CMEM set).
const sdk = @import("sdk");
const _shell = @import("../shell.zig");
const _task = @import("../../task/_task.zig");
const Shell = _shell.Shell;
const Args = _shell.Args;

pub const name = "signal";
pub const usage = "signal <number> <C|D|E|F>";
pub const help =
    \\  signal <number> <C|D|E|F>  send a task Ctrl-C to Ctrl-F, as dos's Break does
    \\
;

pub fn run(shell: *Shell, args: *Args) anyerror!void {
    const base = shell.base;
    const id = try args.number();
    const which = args.next() orelse {
        shell.print("signal: which - C, D, E or F\n", .{});
        return;
    };
    const mask: u32 = switch (which[0] | 0x20) {
        'c' => sdk.exec.SIGBREAKF_CTRL_C,
        'd' => sdk.exec.SIGBREAKF_CTRL_D,
        'e' => sdk.exec.SIGBREAKF_CTRL_E,
        'f' => sdk.exec.SIGBREAKF_CTRL_F,
        else => {
            shell.print("signal: which - C, D, E or F\n", .{});
            return;
        },
    };
    // As kill finds it: each core's lists in turn, the task read before
    // it is used.
    const task = _task.findById(base, id) orelse {
        shell.print("signal: no task #%u\n", .{id});
        return;
    };
    base.iface().Signal(task, mask);
}
