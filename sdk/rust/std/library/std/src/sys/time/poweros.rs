//! Time. `Instant` is the AArch64 system counter (`CNTVCT_EL0`), at the
//! rate the firmware set (`CNTFRQ_EL0`): one count shared by every core,
//! which goes on whatever the date does. `SystemTime` is dos's date
//! (`DateStamp`): days since 1 January 1978, minutes, and ticks of 1/50 s,
//! made into a time since 1970. dos keeps the machine's own time, which
//! is local; it is taken as it is.

use crate::time::Duration;

#[derive(Copy, Clone, PartialEq, Eq, PartialOrd, Ord, Debug, Hash)]
pub struct Instant(Duration);

#[derive(Copy, Clone, PartialEq, Eq, PartialOrd, Ord, Debug, Hash)]
pub struct SystemTime(Duration);

pub const UNIX_EPOCH: SystemTime = SystemTime(Duration::from_secs(0));

/// Days from 1 January 1970 to 1 January 1978: eight years, 1972's and
/// 1976's leap days among them.
const DAYS_1970_TO_1978: u64 = 8 * 365 + 2;

impl Instant {
    pub fn now() -> Instant {
        let count: u64;
        let rate: u64;
        // SAFETY: reads the system counter and its rate, nothing more.
        unsafe {
            crate::arch::asm!("isb", "mrs {count}, cntvct_el0", "mrs {rate}, cntfrq_el0", count = out(reg) count, rate = out(reg) rate, options(nomem, nostack, preserves_flags));
        }
        let rate = rate.max(1);
        let seconds = count / rate;
        let nanos = (count % rate) as u128 * 1_000_000_000 / rate as u128;
        Instant(Duration::new(seconds, nanos as u32))
    }

    pub fn checked_sub_instant(&self, other: &Instant) -> Option<Duration> {
        self.0.checked_sub(other.0)
    }

    pub fn checked_add_duration(&self, other: &Duration) -> Option<Instant> {
        Some(Instant(self.0.checked_add(*other)?))
    }

    pub fn checked_sub_duration(&self, other: &Duration) -> Option<Instant> {
        Some(Instant(self.0.checked_sub(*other)?))
    }
}

impl SystemTime {
    pub const MAX: SystemTime = SystemTime(Duration::MAX);

    pub const MIN: SystemTime = SystemTime(Duration::ZERO);

    pub fn now() -> SystemTime {
        let date = crate::sys::pal::abi::date_stamp();
        let days = DAYS_1970_TO_1978 + date.days.max(0) as u64;
        let seconds = days * 86_400 + date.minute.max(0) as u64 * 60 + date.tick.max(0) as u64 / 50;
        let nanos = (date.tick.max(0) as u32 % 50) * 20_000_000;
        SystemTime(Duration::new(seconds, nanos))
    }

    pub fn sub_time(&self, other: &SystemTime) -> Result<Duration, Duration> {
        self.0.checked_sub(other.0).ok_or_else(|| other.0 - self.0)
    }

    pub fn checked_add_duration(&self, other: &Duration) -> Option<SystemTime> {
        Some(SystemTime(self.0.checked_add(*other)?))
    }

    pub fn checked_sub_duration(&self, other: &Duration) -> Option<SystemTime> {
        Some(SystemTime(self.0.checked_sub(*other)?))
    }
}
