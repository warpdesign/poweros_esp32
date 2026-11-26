// SPDX-License-Identifier: MIT
//! dos.library, safely: the program's output, and the return codes. The
//! whole library is [`sys::interface::dos::DosBase`]'s methods.

use core::fmt;

use crate::exec::{Exec, OpenLibrary};
use crate::sys;

pub use crate::sys::dos::FileHandle;
pub use crate::sys::interface::dos::DosBase;

/// What a command answers (dos.h): it went well, a warning, an error, a
/// failure. The shell's `IF WARN` and `FAILAT` go by them.
pub const RETURN_OK: i32 = sys::dos::RETURN_OK;
pub const RETURN_WARN: i32 = sys::dos::RETURN_WARN;
pub const RETURN_ERROR: i32 = sys::dos::RETURN_ERROR;
pub const RETURN_FAIL: i32 = sys::dos::RETURN_FAIL;

/// The name dos.library is opened by.
pub const DOSNAME: &core::ffi::CStr = sys::dos::DOSNAME;

/// dos.library, opened.
pub struct Dos {
    lib: OpenLibrary,
}

impl Dos {
    /// dos.library opened, any version; closed again when this is dropped.
    pub fn open(exec: &Exec) -> Option<Dos> {
        exec.open_library(DOSNAME, 0).map(|lib| Dos { lib })
    }

    /// dos's base, every one of whose calls is a method of it.
    pub fn sys(&self) -> &DosBase {
        // SAFETY: this is dos.library, opened.
        unsafe { self.lib.sys::<DosBase>() }
    }

    /// The program's output - the shell's console, or where the shell
    /// sent it - to write to, with `write!` and `writeln!`.
    pub fn output(&self) -> Output<'_> {
        // SAFETY: no arguments; it answers the process's output or null.
        let file = unsafe { self.sys().Output() };
        Output { dos: self, file }
    }

    /// `bytes` written to `file`: how many were, or None for an error
    /// (IoErr says which).
    ///
    /// # Safety
    ///
    /// `file` is an open file, or null - which writes nothing.
    pub unsafe fn write(&self, file: *mut FileHandle, bytes: &[u8]) -> Option<usize> {
        // SAFETY: the file is the caller's; the bytes are there.
        let wrote = unsafe { self.sys().Write(file, bytes.as_ptr(), bytes.len() as isize) };
        usize::try_from(wrote).ok()
    }
}

/// The program's output, to write to with `write!` and `writeln!`. No
/// output at all - a program started with none - takes everything and
/// shows nothing.
pub struct Output<'a> {
    dos: &'a Dos,
    file: *mut FileHandle,
}

impl Output<'_> {
    /// The file it writes to: null when the program has no output.
    pub fn file(&self) -> *mut FileHandle {
        self.file
    }
}

impl fmt::Write for Output<'_> {
    fn write_str(&mut self, s: &str) -> fmt::Result {
        if self.file.is_null() {
            return Ok(());
        }
        let mut rest = s.as_bytes();
        while !rest.is_empty() {
            // SAFETY: the program's output, which dos keeps open while it
            // runs.
            match unsafe { self.dos.write(self.file, rest) } {
                Some(0) | None => return Err(fmt::Error),
                Some(wrote) => rest = &rest[wrote.min(rest.len())..],
            }
        }
        Ok(())
    }
}
