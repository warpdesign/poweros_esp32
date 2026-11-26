// SPDX-License-Identifier: MIT
//! dos.library: the program's output and the return codes
//! (sdk/fd/dos_lib.fd, sdk/libs/dos/).

use core::ffi::c_void;
use core::fmt;
use core::marker::{PhantomData, PhantomPinned};

use crate::exec::{Exec, OpenLibrary};
use crate::library::vector;

/// What a command answers (dos.h): it went well, a warning, an error, a
/// failure. The shell's `IF WARN` and `FAILAT` go by them.
pub const RETURN_OK: i32 = 0;
pub const RETURN_WARN: i32 = 5;
pub const RETURN_ERROR: i32 = 10;
pub const RETURN_FAIL: i32 = 20;

/// The name dos.library is opened by.
pub const DOSNAME: &core::ffi::CStr = c"dos.library";

/// An open file, a console's or one on a disk; only ever behind a pointer.
#[repr(C)]
pub struct FileHandle {
    _opaque: [u8; 0],
    _pinned: PhantomData<(*mut u8, PhantomPinned)>,
}

/// Each function's vector in dos's jump table, as sdk/interface/dos.zig
/// numbers them.
mod lvo {
    pub const WRITE: usize = 50;
    pub const OUTPUT: usize = 53;
}

type WriteFn = unsafe extern "C" fn(*mut c_void, *mut FileHandle, *const u8, isize) -> isize;
type OutputFn = unsafe extern "C" fn(*mut c_void) -> *mut FileHandle;

/// dos.library, opened.
pub struct Dos {
    lib: OpenLibrary,
}

impl Dos {
    /// dos.library opened, any version; closed again when this is dropped.
    pub fn open(exec: &Exec) -> Option<Dos> {
        exec.open_library(DOSNAME, 0).map(|lib| Dos { lib })
    }

    /// The program's output - the shell's console, or where the shell
    /// sent it - to write to, with `write!` and `writeln!`.
    pub fn output(&self) -> Output<'_> {
        // SAFETY: dos's vector, of Output's type (dos_lib.fd).
        let file = unsafe {
            let f: OutputFn = vector(self.lib.base(), lvo::OUTPUT);
            f(self.lib.base())
        };
        Output { dos: self, file }
    }

    /// `bytes` written to `file`: how many were, or None for an error
    /// (IoErr says which).
    ///
    /// # Safety
    ///
    /// `file` is an open file, or null - which writes nothing.
    pub unsafe fn write(&self, file: *mut FileHandle, bytes: &[u8]) -> Option<usize> {
        // SAFETY: dos's vector, of Write's type (dos_lib.fd); the file is
        // the caller's.
        let wrote = unsafe {
            let f: WriteFn = vector(self.lib.base(), lvo::WRITE);
            f(self.lib.base(), file, bytes.as_ptr(), bytes.len() as isize)
        };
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
