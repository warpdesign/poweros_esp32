//! PowerOS-specific definitions: the libraries std opened for the
//! program, for a call std has no function for - through the `poweros`
//! crate (sdk/rust/poweros), with its default features off, or a jump
//! table of the program's own.
//!
//! ```ignore
//! use std::ptr::NonNull;
//! use poweros::exec::Exec;
//!
//! let base = NonNull::new(std::os::poweros::exec_base().cast()).unwrap();
//! // SAFETY: exec's base.
//! let exec = unsafe { Exec::from_raw(base) };
//! ```
//!
//! A task the program starts some other way than `std::thread` - with the
//! `poweros` crate's `task::spawn`, say - may use std as a thread does:
//! `println!`, `thread::current` and thread-locals work there too.

#![stable(feature = "rust1", since = "1.0.0")]
#![doc(cfg(target_os = "poweros"))]
#![forbid(unsafe_op_in_unsafe_fn)]

pub mod ffi;
pub mod net;

use crate::ffi::c_void;
use crate::sys::abi;

/// exec.library's base, as dos handed it to the program's entry: there
/// as long as the machine runs.
#[stable(feature = "rust1", since = "1.0.0")]
pub fn exec_base() -> *mut c_void {
    abi::sys()
}

/// dos.library's base, which std opened for the program: open until the
/// program ends.
#[stable(feature = "rust1", since = "1.0.0")]
pub fn dos_base() -> *mut c_void {
    abi::dos()
}
