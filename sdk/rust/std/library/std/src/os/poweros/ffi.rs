//! PowerOS's `OsStr` and `OsString` as the bytes they are: dos's names are
//! bytes, handed to it as they are.
//!
//! ```ignore
//! use std::ffi::OsStr;
//! use std::os::poweros::ffi::OsStrExt;
//!
//! let name = OsStr::from_bytes(b"SYS:C");
//! assert_eq!(name.as_bytes(), b"SYS:C");
//! ```

#![stable(feature = "rust1", since = "1.0.0")]

#[path = "../unix/ffi/os_str.rs"]
mod os_str;

#[stable(feature = "rust1", since = "1.0.0")]
pub use self::os_str::{OsStrExt, OsStringExt};
