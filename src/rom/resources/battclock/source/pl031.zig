// SPDX-License-Identifier: MPL-2.0
//! ARM's PrimeCell PL031 as the clock - QEMU's AArch64 virt machine's: a
//! count of seconds since 1 January 1970 that counts up from the value
//! last loaded. QEMU starts it at the host's time (UTC, unless `-rtc base=`
//! says otherwise), and it is lost with the machine.
//!
//! Its registers (ARM DDI 0224): RTCDR at 0x00, the count, read; RTCLR at
//! 0x08, loaded with a count it goes on from; RTCCR at 0x0C, bit 0 the
//! counter's start, which once set stays so. The match register and its
//! interrupt, an alarm, are not used.

const RTCDR = 0x00;
const RTCLR = 0x08;
const RTCCR = 0x0C;

/// The seconds from 1 January 1970 to 1 January 1978.
pub const unix_1978: u32 = 252_460_800;

fn reg(base: usize, offset: usize) *volatile u32 {
    return @ptrFromInt(base + offset);
}

/// The counter started, if it was not: whether it counts.
pub fn start(base: usize) bool {
    if (reg(base, RTCCR).* & 1 == 0) reg(base, RTCCR).* = 1;
    return reg(base, RTCCR).* & 1 != 0;
}

/// The seconds since 1978 the count is; null before 1978 - a clock that
/// holds no date.
pub fn secondsNow(base: usize) ?u32 {
    const count = reg(base, RTCDR).*;
    return if (count < unix_1978) null else count - unix_1978;
}

/// The count set to `seconds` since 1978: its last second, in 2106, for a
/// date past what 32 bits since 1970 hold.
pub fn setSeconds(base: usize, seconds: u32) void {
    reg(base, RTCLR).* = seconds +| unix_1978;
}
