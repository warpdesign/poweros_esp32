// SPDX-License-Identifier: MIT
//! exec.library, safely: opening and closing libraries, memory and
//! alerts. The whole library is [`ExecBase`]'s methods
//! (`sys::interface::exec`); this is the part a program uses most,
//! without `unsafe`.

use core::ffi::{CStr, c_void};
use core::marker::PhantomData;
use core::ptr::NonNull;

use crate::sys;

pub use crate::sys::interface::exec::ExecBase;
pub use crate::sys::libs::exec::libraries::Library;

/// Memory of any kind.
pub const MEMF_ANY: u32 = sys::exec::MEMF_ANY;
/// Memory cleared to zeros.
pub const MEMF_CLEAR: u32 = sys::exec::MEMF_CLEAR;
/// An alert that does not come back: the Guru, and the task held.
pub const AT_DEAD_END: u32 = sys::exec::AT_DeadEnd;
/// A program's failed check - a panic.
pub const AN_PROGRAM_PANIC: u32 = sys::exec::AN_ProgramPanic;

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

    /// exec's base, for a call this crate has no safe function for:
    /// every one of exec's calls is a method of it.
    pub fn sys(&self) -> &ExecBase {
        // SAFETY: exec's base lives as long as the machine runs.
        unsafe { self.base.as_ref() }
    }

    /// exec's base as a pointer.
    pub fn as_ptr(&self) -> *mut ExecBase {
        self.base.as_ptr()
    }

    /// The library `name`, of `version` or newer, opened: closed again
    /// when what is answered is dropped. None if there is no such library,
    /// or it is older.
    pub fn open_library(&self, name: &CStr, version: u32) -> Option<OpenLibrary> {
        // SAFETY: a name, a version: what OpenLibrary takes.
        let base = unsafe { self.sys().OpenLibrary(name.as_ptr().cast(), version) };
        NonNull::new(base).map(|base| OpenLibrary { exec: *self, base, _not_send: PhantomData })
    }

    /// A block of `size` bytes with `requirements` (`MEMF_*`), which
    /// remembers its size: aligned to `MEM_BLOCKSIZE`, 16 bytes. Null for
    /// 0 bytes, or when there is no memory.
    pub fn alloc_vec(&self, size: usize, requirements: u32) -> *mut c_void {
        // SAFETY: a size and requirements: what AllocVec takes.
        unsafe { self.sys().AllocVec(size, requirements) }
    }

    /// A block from [`alloc_vec`](Exec::alloc_vec) given back; null does
    /// nothing.
    ///
    /// # Safety
    ///
    /// `block` is null or a block `alloc_vec` gave and not yet given back.
    pub unsafe fn free_vec(&self, block: *mut c_void) {
        // SAFETY: the caller's.
        unsafe { self.sys().FreeVec(block) }
    }

    /// The bytes free in memory of `requirements` (`MEMF_*`): all of it
    /// with `MEMF_ANY`.
    pub fn avail_mem(&self, requirements: u32) -> usize {
        // SAFETY: requirements: what AvailMem takes.
        unsafe { self.sys().AvailMem(requirements) }
    }

    /// A Guru: `alert` (an `AN_*`, with [`AT_DEAD_END`] for one that does
    /// not come back), `where` its second number - the address the alert is
    /// about, which exec names as a file and an offset - and `text` printed
    /// with it.
    pub fn alert_at(&self, alert: u32, r#where: usize, text: Option<&CStr>) {
        let text = text.map_or(core::ptr::null(), |text| text.as_ptr().cast());
        // SAFETY: a number, an address, a string or null: what AlertAt
        // takes.
        unsafe { self.sys().AlertAt(alert, r#where, text) }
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

    /// The library's base as its interface's type - `DosBase`,
    /// `IntuitionBase` - whose methods are its calls, for as long as it is
    /// open.
    ///
    /// # Safety
    ///
    /// `T` is the base type of this library: the interface whose `NAME`
    /// it was opened by (`sys::interface::<lib>`).
    pub unsafe fn sys<T>(&self) -> &T {
        // SAFETY: the caller's; the base lives as long as it is open.
        unsafe { &*self.base.as_ptr().cast::<T>() }
    }

    /// The library's `Library` header: its name, version and revision.
    pub fn library(&self) -> &Library {
        // SAFETY: an open library's header.
        unsafe { self.base.as_ref() }
    }

    /// The exec it was opened with.
    pub fn exec(&self) -> Exec {
        self.exec
    }
}

impl Drop for OpenLibrary {
    fn drop(&mut self) {
        // SAFETY: the library this opened, closed once.
        unsafe { self.exec.sys().CloseLibrary(self.base.as_ptr()) }
    }
}
