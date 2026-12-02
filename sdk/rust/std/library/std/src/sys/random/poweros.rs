//! Random bytes: crypto.library's `RandomBytes`, the machine's own
//! generator - the Raspberry Pi's RNG200, the JH7110's TRNG, an x86-64
//! core's `rdrand` - with no generator of std's in between. QEMU's virt
//! has none, and gets bytes from timing jitter there, which is not fit
//! for keys (its kernel says so as it starts).
//!
//! The library is opened on the first call and closed when the program
//! ends.
//!
//! The `getrandom` crate - rand's, and many another crate's - has no
//! backend for PowerOS: built with `--cfg getrandom_backend="custom"`
//! (sdk/rust/std/.cargo/config.toml) it calls a function the program
//! defines, which std defines here for every program, for its 0.3 and
//! its 0.2 (whose `custom` feature a program turns on itself).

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

/// getrandom 0.3's `Error`: a struct of one `NonZeroI32`, the same shape,
/// which the same compiler lays out the same.
#[derive(Clone, Copy)]
pub struct GetrandomError(#[allow(dead_code)] crate::num::NonZeroI32);

/// `len` random bytes at `dest`, for getrandom 0.3's custom backend.
///
/// # Safety
///
/// `dest` is `len` bytes the caller may write, initialized or not.
#[unsafe(no_mangle)]
pub unsafe fn __getrandom_v03_custom(dest: *mut u8, len: usize) -> Result<(), GetrandomError> {
    // SAFETY: the caller's; the bytes are given a value before they are
    // a slice.
    unsafe {
        ptr::write_bytes(dest, 0, len);
        fill_bytes(crate::slice::from_raw_parts_mut(dest, len));
    }
    Ok(())
}

/// `len` random bytes at `dest`, for getrandom 0.2's custom backend: 0,
/// for no error.
///
/// # Safety
///
/// `dest` is `len` initialized bytes the caller may write.
#[unsafe(no_mangle)]
pub unsafe fn __getrandom_custom(dest: *mut u8, len: usize) -> u32 {
    // SAFETY: the caller's.
    fill_bytes(unsafe { crate::slice::from_raw_parts_mut(dest, len) });
    0
}
