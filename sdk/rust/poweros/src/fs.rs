// SPDX-License-Identifier: MIT
//! Files and directories, safely: dos.library's `Open`, `Read`, `Write`,
//! `Seek` and `Close`, its locks and `Examine`/`ExNext`, as Rust types
//! that close and unlock themselves when dropped.
//!
//! A path is dos's - `RAM:notes`, `SYS:C/Dir`, `Work:a/b` - given as a
//! `&str`: a volume or an assign before a colon, `/` between the parts,
//! and a part that is empty going up a level (`/x` is `x` in the parent).
//! It is made into the C string dos takes on the stack, and refused
//! (`ERROR_LINE_TOO_LONG`) if it is longer than [`PATH_MAX`].
//!
//! An error is dos's own code ([`Error`]), what `IoErr` said; it prints
//! as dos says it (`Fault`): "object not found".

use core::ffi::c_void;
use core::fmt;
use core::ptr::{self, NonNull};

use crate::dos::{Dos, FileHandle};
use crate::sys;
use crate::sys::dos::{DateStamp, FileInfoBlock};
use crate::sys::libs::dos::dosextens::FileLock;

/// The longest path a call here takes, in bytes.
pub const PATH_MAX: usize = 511;

/// A dos error: its code, as `IoErr` gives it (`ERROR_*`, sys::dos). It
/// prints as dos's text for it.
#[derive(Clone, Copy, PartialEq, Eq)]
pub struct Error(pub i32);

impl Error {
    /// What `IoErr` says now, as the error of a call that just failed.
    fn last(dos: &Dos) -> Error {
        // SAFETY: no arguments.
        Error(unsafe { dos.sys().IoErr() })
    }

    /// The code (`ERROR_*`).
    pub fn code(self) -> i32 {
        self.0
    }

    /// Whether it is `ERROR_OBJECT_NOT_FOUND`.
    pub fn is_not_found(self) -> bool {
        self.0 == sys::dos::ERROR_OBJECT_NOT_FOUND
    }
}

impl fmt::Display for Error {
    /// dos's text for the code (`Fault`), from the dos.library the
    /// program's exec opens for it; "error <n>" without one.
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        let mut text = [0u8; 96];
        let mut len = 0;
        if let Some(base) = NonNull::new(crate::rt::sys()) {
            // SAFETY: what the entry kept, exec's base.
            let exec = unsafe { crate::exec::Exec::from_raw(base) };
            if let Some(dos) = Dos::open(&exec) {
                // SAFETY: a buffer of its size; no header.
                let wrote = unsafe { dos.sys().Fault(self.0, ptr::null(), text.as_mut_ptr(), text.len() as i32) };
                len = usize::try_from(wrote).unwrap_or(0).min(text.len());
            }
        }
        match core::str::from_utf8(&text[..len]) {
            Ok(said) if !said.is_empty() => f.write_str(said),
            _ => write!(f, "error {}", self.0),
        }
    }
}

impl fmt::Debug for Error {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "Error({}: {})", self.0, self)
    }
}

/// What a call here answers.
pub type Result<T> = core::result::Result<T, Error>;

/// `path` as a C string on the stack, for `f`.
fn with_path<T>(path: &str, f: impl FnOnce(*const u8) -> Result<T>) -> Result<T> {
    let mut buffer = [0u8; PATH_MAX + 1];
    let bytes = path.as_bytes();
    if bytes.len() > PATH_MAX || bytes.contains(&0) {
        return Err(Error(sys::dos::ERROR_LINE_TOO_LONG));
    }
    buffer[..bytes.len()].copy_from_slice(bytes);
    f(buffer.as_ptr())
}

/// Where [`File::seek`] counts from.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SeekFrom {
    /// From the start, forward.
    Start(u64),
    /// From where the file is now, either way.
    Current(i64),
    /// From the end, back (dos does not go past it).
    End(i64),
}

/// An open file, closed when it is dropped.
pub struct File<'a> {
    dos: &'a Dos,
    handle: NonNull<FileHandle>,
}

impl<'a> File<'a> {
    fn open_mode(dos: &'a Dos, path: &str, mode: i32) -> Result<File<'a>> {
        with_path(path, |name| {
            // SAFETY: a C string and a mode: what Open takes.
            let handle = unsafe { dos.sys().Open(name, mode) };
            NonNull::new(handle).map(|handle| File { dos, handle }).ok_or_else(|| Error::last(dos))
        })
    }

    /// An existing file, to read and write from its start
    /// (`MODE_OLDFILE`).
    pub fn open(dos: &'a Dos, path: &str) -> Result<File<'a>> {
        Self::open_mode(dos, path, sys::dos::MODE_OLDFILE)
    }

    /// A new file, or an existing one emptied (`MODE_NEWFILE`).
    pub fn create(dos: &'a Dos, path: &str) -> Result<File<'a>> {
        Self::open_mode(dos, path, sys::dos::MODE_NEWFILE)
    }

    /// An existing file or a new one, shared with others who open it so
    /// (`MODE_READWRITE`).
    pub fn open_shared(dos: &'a Dos, path: &str) -> Result<File<'a>> {
        Self::open_mode(dos, path, sys::dos::MODE_READWRITE)
    }

    /// The handle, for a dos call this has no method for. It stays this
    /// file's: closing it is the drop's.
    pub fn handle(&self) -> *mut FileHandle {
        self.handle.as_ptr()
    }

    /// Up to `buf.len()` bytes read into `buf`: how many, 0 at the end.
    pub fn read(&mut self, buf: &mut [u8]) -> Result<usize> {
        // SAFETY: this open file, and a buffer of its length.
        let got = unsafe { self.dos.sys().Read(self.handle(), buf.as_mut_ptr(), buf.len() as isize) };
        usize::try_from(got).map_err(|_| Error::last(self.dos))
    }

    /// `buf` filled, or `ERROR_SEEK_ERROR` if the file ends first.
    pub fn read_exact(&mut self, mut buf: &mut [u8]) -> Result<()> {
        while !buf.is_empty() {
            match self.read(buf)? {
                0 => return Err(Error(sys::dos::ERROR_SEEK_ERROR)),
                got => buf = &mut buf[got..],
            }
        }
        Ok(())
    }

    /// The rest of the file, added to `out`: how many bytes that was.
    #[cfg(feature = "alloc")]
    pub fn read_to_end(&mut self, out: &mut alloc::vec::Vec<u8>) -> Result<usize> {
        let start = out.len();
        let mut chunk = [0u8; 4096];
        loop {
            match self.read(&mut chunk)? {
                0 => return Ok(out.len() - start),
                got => out.extend_from_slice(&chunk[..got]),
            }
        }
    }

    /// Up to `buf.len()` bytes of `buf` written: how many.
    pub fn write(&mut self, buf: &[u8]) -> Result<usize> {
        // SAFETY: this open file, and the bytes there.
        let wrote = unsafe { self.dos.sys().Write(self.handle(), buf.as_ptr(), buf.len() as isize) };
        usize::try_from(wrote).map_err(|_| Error::last(self.dos))
    }

    /// All of `buf` written.
    pub fn write_all(&mut self, mut buf: &[u8]) -> Result<()> {
        while !buf.is_empty() {
            match self.write(buf)? {
                0 => return Err(Error::last(self.dos)),
                wrote => buf = &buf[wrote..],
            }
        }
        Ok(())
    }

    /// Moves to a place in the file: the place it is at afterwards,
    /// counted from the start.
    pub fn seek(&mut self, to: SeekFrom) -> Result<u64> {
        let (offset, mode) = match to {
            SeekFrom::Start(at) => (at as i64, sys::dos::OFFSET_BEGINNING),
            SeekFrom::Current(by) => (by, sys::dos::OFFSET_CURRENT),
            SeekFrom::End(by) => (by, sys::dos::OFFSET_END),
        };
        // SAFETY: this open file; Seek answers the old place, -1 on error.
        let old = unsafe { self.dos.sys().Seek(self.handle(), offset, mode) };
        if old < 0 {
            return Err(Error::last(self.dos));
        }
        self.position()
    }

    /// Where the file is, counted from its start.
    pub fn position(&mut self) -> Result<u64> {
        // SAFETY: as in seek; a move of nothing answers the place.
        let at = unsafe { self.dos.sys().Seek(self.handle(), 0, sys::dos::OFFSET_CURRENT) };
        u64::try_from(at).map_err(|_| Error::last(self.dos))
    }

    /// What dos knows of the file: its name, size, date, protection.
    pub fn metadata(&self) -> Result<Metadata> {
        let fib = Fib::new(self.dos)?;
        // SAFETY: this open file, and a FIB to fill.
        if !unsafe { self.dos.sys().ExamineFH(self.handle(), fib.ptr.as_ptr()) } {
            return Err(Error::last(self.dos));
        }
        Ok(fib.metadata())
    }

    /// Its size in bytes.
    pub fn len(&self) -> Result<u64> {
        self.metadata().map(|m| m.size)
    }

    /// Whether it is empty.
    pub fn is_empty(&self) -> Result<bool> {
        self.len().map(|len| len == 0)
    }
}

impl Drop for File<'_> {
    fn drop(&mut self) {
        // SAFETY: this file, closed once. A failure to close has no one
        // to tell; the handle is freed all the same.
        unsafe { self.dos.sys().Close(self.handle()) };
    }
}

impl fmt::Write for File<'_> {
    fn write_str(&mut self, s: &str) -> fmt::Result {
        self.write_all(s.as_bytes()).map_err(|_| fmt::Error)
    }
}

/// A FileInfoBlock of dos's (`AllocDosObject(DOS_FIB)`), freed when it
/// is dropped.
struct Fib<'a> {
    dos: &'a Dos,
    ptr: NonNull<FileInfoBlock>,
}

impl<'a> Fib<'a> {
    fn new(dos: &'a Dos) -> Result<Fib<'a>> {
        // SAFETY: a type and no tags.
        let ptr = unsafe { dos.sys().AllocDosObject(sys::dos::DOS_FIB, ptr::null()) };
        NonNull::new(ptr.cast()).map(|ptr| Fib { dos, ptr }).ok_or(Error(sys::dos::ERROR_NO_FREE_STORE))
    }

    fn get(&self) -> &FileInfoBlock {
        // SAFETY: dos's FIB, as dos filled it.
        unsafe { self.ptr.as_ref() }
    }

    fn metadata(&self) -> Metadata {
        let fib = self.get();
        let name_len = fib.file_name.iter().position(|&b| b == 0).unwrap_or(fib.file_name.len());
        let mut name = [0u8; 256];
        name[..name_len].copy_from_slice(&fib.file_name[..name_len]);
        Metadata {
            name,
            name_len,
            size: fib.size.get(),
            entry_type: fib.entry_type,
            protection: fib.protection,
            date: fib.date,
        }
    }
}

impl Drop for Fib<'_> {
    fn drop(&mut self) {
        // SAFETY: the FIB this allocated, freed once.
        unsafe { self.dos.sys().FreeDosObject(sys::dos::DOS_FIB, self.ptr.as_ptr().cast::<c_void>()) };
    }
}

/// What dos knows of a file or a directory.
#[derive(Clone, Copy)]
pub struct Metadata {
    name: [u8; 256],
    name_len: usize,
    /// Its size in bytes; 0 for a directory.
    pub size: u64,
    /// dos's type of it: `ST_FILE`, `ST_USERDIR`, `ST_ROOT`, a link's.
    pub entry_type: i32,
    /// Its protection bits (`FIBF_*`), as `Protect` sets them.
    pub protection: u32,
    /// When it was last changed: days since 1 January 1978, minutes into
    /// the day, ticks (1/50 s) into the minute.
    pub date: DateStamp,
}

impl Metadata {
    /// Its name, without the directory it is in.
    pub fn name(&self) -> &str {
        core::str::from_utf8(&self.name[..self.name_len]).unwrap_or("?")
    }

    /// Its name's bytes, as they are on the disk.
    pub fn name_bytes(&self) -> &[u8] {
        &self.name[..self.name_len]
    }

    /// Whether it is a directory (a volume's root, or a link to one,
    /// too): dos's types above 0 are.
    pub fn is_dir(&self) -> bool {
        self.entry_type > 0
    }

    /// Whether it is a file.
    pub fn is_file(&self) -> bool {
        self.entry_type < 0
    }
}

impl fmt::Debug for Metadata {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("Metadata")
            .field("name", &self.name())
            .field("size", &self.size)
            .field("entry_type", &self.entry_type)
            .field("protection", &self.protection)
            .finish()
    }
}

/// A lock on a file or a directory, held as long as this is: a shared
/// one, which others may take too.
pub struct Lock<'a> {
    dos: &'a Dos,
    lock: NonNull<FileLock>,
}

impl<'a> Lock<'a> {
    /// A shared lock on `path`.
    pub fn shared(dos: &'a Dos, path: &str) -> Result<Lock<'a>> {
        Self::take(dos, path, sys::dos::SHARED_LOCK)
    }

    /// An exclusive lock on `path`: no one else's while this is held.
    pub fn exclusive(dos: &'a Dos, path: &str) -> Result<Lock<'a>> {
        Self::take(dos, path, sys::dos::EXCLUSIVE_LOCK)
    }

    fn take(dos: &'a Dos, path: &str, mode: i32) -> Result<Lock<'a>> {
        with_path(path, |name| {
            // SAFETY: a C string and a mode: what Lock takes.
            let lock = unsafe { dos.sys().Lock(name, mode) };
            NonNull::new(lock).map(|lock| Lock { dos, lock }).ok_or_else(|| Error::last(dos))
        })
    }

    /// The lock, for a dos call this has no method for. It stays this
    /// one's: unlocking it is the drop's.
    pub fn as_ptr(&self) -> *mut FileLock {
        self.lock.as_ptr()
    }

    /// What dos knows of the locked object.
    pub fn metadata(&self) -> Result<Metadata> {
        let fib = Fib::new(self.dos)?;
        // SAFETY: this lock, and a FIB to fill.
        if !unsafe { self.dos.sys().Examine(self.as_ptr(), fib.ptr.as_ptr()) } {
            return Err(Error::last(self.dos));
        }
        Ok(fib.metadata())
    }

    /// The object's whole path (`Work:a/b`) written into `buf`: the part
    /// of it that is the name.
    pub fn name<'b>(&self, buf: &'b mut [u8]) -> Result<&'b str> {
        // SAFETY: this lock, and a buffer of its length.
        if !unsafe { self.dos.sys().NameFromLock(self.as_ptr(), buf.as_mut_ptr(), buf.len() as u32) } {
            return Err(Error::last(self.dos));
        }
        let len = buf.iter().position(|&b| b == 0).unwrap_or(buf.len());
        core::str::from_utf8(&buf[..len]).map_err(|_| Error(sys::dos::ERROR_OBJECT_WRONG_TYPE))
    }

    /// The entries of the locked directory, one at a time.
    pub fn read_dir(&self) -> Result<ReadDir<'_>> {
        let fib = Fib::new(self.dos)?;
        // SAFETY: this lock, and a FIB to fill: Examine comes before ExNext.
        if !unsafe { self.dos.sys().Examine(self.as_ptr(), fib.ptr.as_ptr()) } {
            return Err(Error::last(self.dos));
        }
        if fib.get().dir_entry_type <= 0 {
            return Err(Error(sys::dos::ERROR_OBJECT_WRONG_TYPE));
        }
        Ok(ReadDir { lock: self, fib, done: false })
    }
}

impl Drop for Lock<'_> {
    fn drop(&mut self) {
        // SAFETY: this lock, given back once.
        unsafe { self.dos.sys().UnLock(self.as_ptr()) };
    }
}

/// A directory's entries, in dos's order (`ExNext`).
pub struct ReadDir<'a> {
    lock: &'a Lock<'a>,
    fib: Fib<'a>,
    done: bool,
}

impl Iterator for ReadDir<'_> {
    type Item = Result<Metadata>;

    fn next(&mut self) -> Option<Result<Metadata>> {
        if self.done {
            return None;
        }
        // SAFETY: the lock and the FIB Examine was called with.
        if unsafe { self.lock.dos.sys().ExNext(self.lock.as_ptr(), self.fib.ptr.as_ptr()) } {
            return Some(Ok(self.fib.metadata()));
        }
        self.done = true;
        match Error::last(self.lock.dos) {
            Error(sys::dos::ERROR_NO_MORE_ENTRIES) => None,
            err => Some(Err(err)),
        }
    }
}

/// `path`'s file deleted, or its directory if empty.
pub fn remove(dos: &Dos, path: &str) -> Result<()> {
    with_path(path, |name| {
        // SAFETY: a C string.
        if unsafe { dos.sys().DeleteFile(name) } { Ok(()) } else { Err(Error::last(dos)) }
    })
}

/// `from` renamed, or moved, to `to` on the same volume.
pub fn rename(dos: &Dos, from: &str, to: &str) -> Result<()> {
    with_path(from, |from| {
        with_path(to, |to| {
            // SAFETY: two C strings.
            if unsafe { dos.sys().Rename(from, to) } { Ok(()) } else { Err(Error::last(dos)) }
        })
    })
}

/// A new directory at `path`.
pub fn create_dir(dos: &Dos, path: &str) -> Result<()> {
    with_path(path, |name| {
        // SAFETY: a C string; CreateDir answers an exclusive lock on it.
        let lock = unsafe { dos.sys().CreateDir(name) };
        if lock.is_null() {
            return Err(Error::last(dos));
        }
        // SAFETY: the lock CreateDir gave, given back.
        unsafe { dos.sys().UnLock(lock) };
        Ok(())
    })
}

/// What dos knows of `path`.
pub fn metadata(dos: &Dos, path: &str) -> Result<Metadata> {
    Lock::shared(dos, path)?.metadata()
}

/// The whole of `path`'s file.
#[cfg(feature = "alloc")]
pub fn read(dos: &Dos, path: &str) -> Result<alloc::vec::Vec<u8>> {
    let mut out = alloc::vec::Vec::new();
    File::open(dos, path)?.read_to_end(&mut out)?;
    Ok(out)
}

/// `path`'s file made to hold `bytes`, created if it was not there.
pub fn write(dos: &Dos, path: &str, bytes: &[u8]) -> Result<()> {
    File::create(dos, path)?.write_all(bytes)
}
