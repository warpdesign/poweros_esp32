//! Pipes: dos's PIPE: handler, a channel by name that one reader and one
//! writer meet on (src/rom/handler/pipe/pipe.zig). `pipe()` makes a
//! channel of its own, `PIPE:std-<task>-<n>`, and opens both of its ends:
//! a read on it waits while the writer holds its end, and gives 0 - the
//! end - once the writer has closed it.
//!
//! An end may also be opened by its name by someone else - the shell, for
//! a command's errors (`*>PIPE:...`, sys/process/poweros.rs). Until that
//! writer has opened it, a read finds no writer and the end of nothing:
//! such a reader knows when the writer is done for good (`writer_done`),
//! and reads again until then.

use crate::ffi::CString;
use crate::fmt;
use crate::io::{self, BorrowedCursor, IoSlice, IoSliceMut};
use crate::sync::Arc;
use crate::sync::atomic::{AtomicBool, AtomicU32, Ordering};
use crate::sys::pal::abi;
use crate::sys::pal::open::{self, Kind};

pub struct Pipe {
    handle: abi::FileHandle,
    /// For a reader whose writer opens the channel by its name: set once
    /// the writer has gone for good, until which an end read is none.
    writer_done: Option<Arc<AtomicBool>>,
}

// SAFETY: a dos file handle may be used from any task, one at a time.
unsafe impl Send for Pipe {}
unsafe impl Sync for Pipe {}

/// A name no other channel has: the task's number and a count.
pub fn new_name() -> CString {
    static COUNT: AtomicU32 = AtomicU32::new(0);
    let n = COUNT.fetch_add(1, Ordering::Relaxed);
    // SAFETY: the caller's own Task.
    let task = unsafe { abi::task_id(abi::find_self()) };
    CString::new(crate::format!("PIPE:std-{task}-{n}")).unwrap()
}

/// `name` opened in `mode`.
fn open_end(name: &CString, mode: i32) -> io::Result<abi::FileHandle> {
    // SAFETY: a C string.
    let handle = unsafe { abi::open(name.as_ptr().cast(), mode) };
    if handle.is_null() {
        return Err(io::Error::last_os_error());
    }
    open::opened(Kind::File, handle);
    Ok(handle)
}

pub fn pipe() -> io::Result<(Pipe, Pipe)> {
    let name = new_name();
    let writer = Pipe { handle: open_end(&name, abi::MODE_NEWFILE)?, writer_done: None };
    let reader = Pipe { handle: open_end(&name, abi::MODE_OLDFILE)?, writer_done: None };
    Ok((reader, writer))
}

impl Pipe {
    /// The reading end of `name`, whose writer someone else opens by the
    /// name, and which is done for good once `writer_done` is set.
    pub(crate) fn reader_for(name: &CString, writer_done: Arc<AtomicBool>) -> io::Result<Pipe> {
        Ok(Pipe { handle: open_end(name, abi::MODE_OLDFILE)?, writer_done: Some(writer_done) })
    }

    /// The dos handle, for a command's stream.
    pub(crate) fn handle(&self) -> abi::FileHandle {
        self.handle
    }

    pub fn try_clone(&self) -> io::Result<Self> {
        Err(io::Error::UNSUPPORTED_PLATFORM)
    }

    pub fn read(&self, buf: &mut [u8]) -> io::Result<usize> {
        loop {
            // A writer that is done before the read began has written all
            // this read can find.
            let done = self.writer_done.as_ref().is_none_or(|done| done.load(Ordering::Acquire));
            // SAFETY: the handle, a buffer of that length.
            let got = unsafe { abi::read(self.handle, buf.as_mut_ptr(), buf.len().min(isize::MAX as usize) as isize) };
            let got = usize::try_from(got).map_err(|_| io::Error::last_os_error())?;
            if got > 0 || done || buf.is_empty() {
                return Ok(got);
            }
            // No writer yet: a tick, and again.
            abi::delay(1);
        }
    }

    pub fn read_buf(&self, cursor: BorrowedCursor<'_, u8>) -> io::Result<()> {
        crate::io::default_read_buf(|buf| self.read(buf), cursor)
    }

    pub fn read_vectored(&self, bufs: &mut [IoSliceMut<'_>]) -> io::Result<usize> {
        crate::io::default_read_vectored(|buf| self.read(buf), bufs)
    }

    pub fn is_read_vectored(&self) -> bool {
        false
    }

    pub fn read_to_end(&self, buf: &mut Vec<u8>) -> io::Result<usize> {
        let start = buf.len();
        let mut chunk = [0u8; 1024];
        loop {
            match self.read(&mut chunk) {
                Ok(0) => return Ok(buf.len() - start),
                Ok(n) => buf.extend_from_slice(&chunk[..n]),
                Err(e) if e.is_interrupted() => {}
                Err(e) => return Err(e),
            }
        }
    }

    pub fn write(&self, buf: &[u8]) -> io::Result<usize> {
        // SAFETY: the handle, and the bytes there.
        let wrote = unsafe { abi::write(self.handle, buf.as_ptr(), buf.len().min(isize::MAX as usize) as isize) };
        usize::try_from(wrote).map_err(|_| io::Error::last_os_error())
    }

    pub fn write_vectored(&self, bufs: &[IoSlice<'_>]) -> io::Result<usize> {
        crate::io::default_write_vectored(|buf| self.write(buf), bufs)
    }

    pub fn is_write_vectored(&self) -> bool {
        false
    }

    pub fn diverge(&self) -> ! {
        panic!("a pipe is not uninhabited on PowerOS")
    }
}

impl Drop for Pipe {
    fn drop(&mut self) {
        open::closed(self.handle);
        // SAFETY: the handle open_end made, closed once.
        unsafe { abi::close(self.handle) };
    }
}

impl fmt::Debug for Pipe {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("Pipe").field("handle", &self.handle).finish()
    }
}
