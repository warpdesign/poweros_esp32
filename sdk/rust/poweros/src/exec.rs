// SPDX-License-Identifier: MIT
//! exec.library: opening and closing libraries, and alerts
//! (sdk/fd/exec_lib.fd, sdk/libs/exec/).

use core::ffi::{CStr, c_char, c_void};
use core::marker::{PhantomData, PhantomPinned};
use core::ptr::NonNull;

use crate::library::vector;

/// exec's base, which a program is handed at its entry. Only ever behind a
/// pointer: what is in it is exec's own.
#[repr(C)]
pub struct ExecBase {
    _opaque: [u8; 0],
    _pinned: PhantomData<(*mut u8, PhantomPinned)>,
}

/// A library's base (exec/libraries.h's `Library`), only ever behind a
/// pointer.
#[repr(C)]
pub struct Library {
    _opaque: [u8; 0],
    _pinned: PhantomData<(*mut u8, PhantomPinned)>,
}

/// Each function's vector in exec's jump table (its LVO's index), as
/// sdk/interface/exec.zig numbers them.
mod lvo {
    pub const OPEN_LIBRARY: usize = 7;
    pub const CLOSE_LIBRARY: usize = 8;
    pub const AVAIL_MEM: usize = 28;
    pub const ALLOC_VEC: usize = 72;
    pub const FREE_VEC: usize = 73;
    pub const ALERT_AT: usize = 115;
}

type OpenLibraryFn = unsafe extern "C" fn(*mut ExecBase, *const c_char, u32) -> *mut Library;
type CloseLibraryFn = unsafe extern "C" fn(*mut ExecBase, *mut Library);
type AlertAtFn = unsafe extern "C" fn(*mut ExecBase, u32, usize, *const c_char);
type AllocVecFn = unsafe extern "C" fn(*mut ExecBase, usize, u32) -> *mut c_void;
type FreeVecFn = unsafe extern "C" fn(*mut ExecBase, *mut c_void);
type AvailMemFn = unsafe extern "C" fn(*mut ExecBase, u32) -> usize;

/// Memory of any kind (exec/memory.h's MEMF_ANY).
pub const MEMF_ANY: u32 = 0;
/// Memory cleared to zeros.
pub const MEMF_CLEAR: u32 = 1 << 16;

/// An alert that does not come back: the Guru, and the task held
/// (sdk/libs/exec/alerts.zig).
pub const AT_DEAD_END: u32 = 0x8000_0000;
/// A program's failed check - a panic.
pub const AN_PROGRAM_PANIC: u32 = 0x0100_0101;

/// exec, as the program was handed it. Every task shares the one exec, on
/// every core, and its calls may be made from any of them.
#[derive(Clone, Copy)]
pub struct Exec {
    base: NonNull<ExecBase>,
}

// exec's calls hold on every core: what they change is under exec's own
// locks.
unsafe impl Send for Exec {}
unsafe impl Sync for Exec {}

impl Exec {
    /// exec at `base`.
    ///
    /// # Safety
    ///
    /// `base` is exec's base - what `_program_entry` is handed.
    pub const unsafe fn from_raw(base: NonNull<ExecBase>) -> Exec {
        Exec { base }
    }

    /// exec's base, for a call this crate has no function for yet.
    pub fn as_ptr(&self) -> *mut ExecBase {
        self.base.as_ptr()
    }

    /// The library `name`, of `version` or newer, opened: closed again
    /// when what is answered is dropped. None if there is no such library,
    /// or it is older.
    pub fn open_library(&self, name: &CStr, version: u32) -> Option<OpenLibrary> {
        // SAFETY: exec's vector, of OpenLibrary's type (exec_lib.fd).
        let base = unsafe {
            let f: OpenLibraryFn = vector(self.base.as_ptr().cast(), lvo::OPEN_LIBRARY);
            f(self.base.as_ptr(), name.as_ptr(), version)
        };
        NonNull::new(base).map(|base| OpenLibrary { exec: *self, base, _not_send: PhantomData })
    }

    /// A block of `size` bytes with `requirements` (`MEMF_*`), which
    /// remembers its size: aligned to `MEM_BLOCKSIZE`, 16 bytes. Null for
    /// 0 bytes, or when there is no memory.
    pub fn alloc_vec(&self, size: usize, requirements: u32) -> *mut c_void {
        // SAFETY: exec's vector, of AllocVec's type (exec_lib.fd).
        unsafe {
            let f: AllocVecFn = vector(self.base.as_ptr().cast(), lvo::ALLOC_VEC);
            f(self.base.as_ptr(), size, requirements)
        }
    }

    /// A block from [`alloc_vec`](Exec::alloc_vec) given back; null does
    /// nothing.
    ///
    /// # Safety
    ///
    /// `block` is null or a block `alloc_vec` gave and not yet given back.
    pub unsafe fn free_vec(&self, block: *mut c_void) {
        // SAFETY: exec's vector, of FreeVec's type (exec_lib.fd); the block
        // is the caller's.
        unsafe {
            let f: FreeVecFn = vector(self.base.as_ptr().cast(), lvo::FREE_VEC);
            f(self.base.as_ptr(), block);
        }
    }

    /// The bytes free in memory of `requirements` (`MEMF_*`): all of it
    /// with `MEMF_ANY`.
    pub fn avail_mem(&self, requirements: u32) -> usize {
        // SAFETY: exec's vector, of AvailMem's type (exec_lib.fd).
        unsafe {
            let f: AvailMemFn = vector(self.base.as_ptr().cast(), lvo::AVAIL_MEM);
            f(self.base.as_ptr(), requirements)
        }
    }

    /// A Guru: `alert` (an `AN_*`, with [`AT_DEAD_END`] for one that does
    /// not come back), `where` its second number - the address the alert is
    /// about, which exec names as a file and an offset - and `text` printed
    /// with it.
    pub fn alert_at(&self, alert: u32, r#where: usize, text: Option<&CStr>) {
        // SAFETY: exec's vector, of AlertAt's type (exec_lib.fd).
        unsafe {
            let f: AlertAtFn = vector(self.base.as_ptr().cast(), lvo::ALERT_AT);
            f(self.base.as_ptr(), alert, r#where, text.map_or(core::ptr::null(), CStr::as_ptr));
        }
    }
}

/// An opened library, closed when it is dropped. It is the opening task's:
/// a library is closed by whoever opened it.
pub struct OpenLibrary {
    exec: Exec,
    base: NonNull<Library>,
    _not_send: PhantomData<*mut Library>,
}

impl OpenLibrary {
    /// The library's base, which its calls take first.
    pub fn base(&self) -> *mut c_void {
        self.base.as_ptr().cast()
    }

    /// The exec it was opened with.
    pub fn exec(&self) -> Exec {
        self.exec
    }
}

impl Drop for OpenLibrary {
    fn drop(&mut self) {
        // SAFETY: exec's vector, of CloseLibrary's type (exec_lib.fd), and
        // the library this opened.
        unsafe {
            let f: CloseLibraryFn = vector(self.exec.as_ptr().cast(), lvo::CLOSE_LIBRARY);
            f(self.exec.as_ptr(), self.base.as_ptr());
        }
    }
}
