//! Random bytes: crypto.library's `RandomBytes`, the machine's own
//! generator - the Raspberry Pi's RNG200, the JH7110's TRNG, an x86-64
//! core's `rdrand` - with no generator of std's in between. QEMU's virt
//! has none, and gets bytes from timing jitter there, which is not fit
//! for keys (its kernel says so as it starts).
//!
//! The library is opened on the first call and closed when the program
//! ends.

use crate::ptr;
use crate::sync::atomic::Ordering;
use crate::sys::pal::abi;

pub fn fill_bytes(bytes: &mut [u8]) {
    let mut crypto = abi::CRYPTO.load(Ordering::Acquire);
    if crypto.is_null() {
        // SAFETY: crypto.library, by its name.
        let opened = unsafe { abi::open_library(c"crypto.library", 0) };
        if opened.is_null() {
            rtabort!("no crypto.library for random bytes");
        }
        match abi::CRYPTO.compare_exchange(ptr::null_mut(), opened, Ordering::AcqRel, Ordering::Acquire) {
            Ok(_) => crypto = opened,
            Err(theirs) => {
                // SAFETY: the one just opened, which another call beat.
                unsafe { abi::close_library(opened) };
                crypto = theirs;
            }
        }
    }
    for chunk in bytes.chunks_mut(u32::MAX as usize) {
        // SAFETY: crypto.library, and a buffer of its length.
        unsafe { abi::random_bytes(crypto, chunk.as_mut_ptr(), chunk.len() as u32) };
    }
}
