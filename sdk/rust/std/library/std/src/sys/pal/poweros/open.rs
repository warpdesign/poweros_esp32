//! What the program has open of dos's - its files, the drawers it reads,
//! its current drawer - kept so that the program's end gives it all back,
//! whatever was not closed: a file left open when `exit` was called, or a
//! thread ended holding one. dos would otherwise keep each locked for as
//! long as the machine runs, as it keeps nothing of a program's own.

use crate::sync::Mutex;
use crate::sync::atomic::{AtomicPtr, Ordering};
use crate::sys::pal::abi;
use crate::vec::Vec;

/// What one is.
#[derive(Clone, Copy, PartialEq)]
pub enum Kind {
    File,
    Lock,
}

/// Every one open now, by its address.
static OPEN: Mutex<Vec<(Kind, usize)>> = Mutex::new(Vec::new());

/// The drawer the main task started in, while it is in another
/// (`set_current_dir`): the shell's, which it gets back at the end.
static FIRST_DIR: AtomicPtr<crate::ffi::c_void> = AtomicPtr::new(crate::ptr::null_mut());

/// dos's longest path, and its NUL.
const NAME_BYTES: usize = 1024 + 1;

/// The whole name of the object `lock` locks, as dos gives it
/// (`NameFromLock`).
pub fn name_of(lock: abi::FileLock) -> crate::io::Result<crate::path::PathBuf> {
    use crate::os::poweros::ffi::OsStringExt;
    let mut name = crate::vec![0u8; NAME_BYTES];
    // SAFETY: a lock of the caller's, a buffer of that length.
    if !unsafe { abi::name_from_lock(lock, name.as_mut_ptr(), NAME_BYTES as u32) } {
        return Err(crate::io::Error::last_os_error());
    }
    let len = name.iter().position(|&b| b == 0).unwrap_or(name.len());
    name.truncate(len);
    Ok(crate::path::PathBuf::from(crate::ffi::OsString::from_vec(name)))
}

/// `what` noted as open.
pub fn opened(kind: Kind, what: *mut crate::ffi::c_void) {
    let mut open = OPEN.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
    open.push((kind, what.addr()));
}

/// `what` noted as given back: the caller closes it.
pub fn closed(what: *mut crate::ffi::c_void) {
    let mut open = OPEN.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
    if let Some(at) = open.iter().position(|&(_, addr)| addr == what.addr()) {
        open.swap_remove(at);
    }
}

/// The calling task's current drawer made `lock`, which is the task's
/// from now on. The main task's first one is kept, to be put back at the
/// end; any other is given back.
pub fn set_current_dir(lock: abi::FileLock) {
    // SAFETY: a lock of the caller's, which the process takes over.
    let old = unsafe { abi::current_dir(lock) };
    if super::threads::on_main() && FIRST_DIR.load(Ordering::Acquire).is_null() {
        FIRST_DIR.store(if old.is_null() { crate::ptr::without_provenance_mut(1) } else { old }, Ordering::Release);
    } else if !old.is_null() {
        // SAFETY: the process's own lock, which CurrentDir handed back.
        unsafe { abi::unlock(old) };
    }
}

/// The program's end, on the main task, every thread gone: what is still
/// open closed, and the main task back in the drawer it started in.
pub fn close_all() {
    // A thread the end killed may have been holding the list: then what is
    // on it stays open, rather than the end waiting for it for good.
    let left = match OPEN.try_lock() {
        Ok(mut open) => crate::mem::take(&mut *open),
        Err(crate::sync::TryLockError::Poisoned(poisoned)) => crate::mem::take(&mut *poisoned.into_inner()),
        Err(crate::sync::TryLockError::WouldBlock) => Vec::new(),
    };
    for (kind, addr) in left {
        let what = crate::ptr::with_exposed_provenance_mut(addr);
        // SAFETY: open, and nobody's any more: every task that used it has
        // gone.
        unsafe {
            match kind {
                Kind::File => {
                    abi::close(what);
                }
                Kind::Lock => abi::unlock(what),
            }
        }
    }
    let first = FIRST_DIR.swap(crate::ptr::null_mut(), Ordering::AcqRel);
    if !first.is_null() {
        let first = if first.addr() == 1 { crate::ptr::null_mut() } else { first };
        // SAFETY: the drawer the main task started in, and the one it is in,
        // which is the program's.
        unsafe {
            let ours = abi::current_dir(first);
            if !ours.is_null() {
                abi::unlock(ours);
            }
        }
    }
}
