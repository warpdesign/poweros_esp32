//! What std's `thread` module can do on PowerOS before it starts threads
//! of its own: sleep (dos's `Delay`, in ticks of 1/50 s, then the
//! system counter for the rest), yield, and say how many cores there are.

use crate::io;
use crate::num::NonZero;
use crate::time::{Duration, Instant};

pub fn sleep(dur: Duration) {
    let deadline = Instant::now() + dur;
    // Whole ticks give the core away; what is left under one is waited
    // for on the counter.
    let ticks = dur.as_millis() / 20;
    if ticks > 0 {
        crate::sys::pal::abi::delay(ticks.min(u32::MAX as u128) as u32);
    }
    while Instant::now() < deadline {
        crate::hint::spin_loop();
    }
}

pub fn yield_now() {
    crate::sys::pal::abi::delay(0);
}

pub fn available_parallelism() -> io::Result<NonZero<usize>> {
    NonZero::new(crate::sys::pal::abi::core_count() as usize).ok_or(io::Error::UNSUPPORTED_PLATFORM)
}
