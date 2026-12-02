//! Files and drawers: dos's.
//!
//! A `File` is a dos file handle (`Open`), read and written by `Read` and
//! `Write` - nothing buffered on the way - moved in by `Seek`, cut by
//! `SetFileSize`. What std asks of a name - its metadata, its drawer's
//! entries - is a lock on it (`Lock`) and `Examine`/`ExNext`. Every name
//! is handed to dos as it is, a C string: `SYS:C/Dir`, `RAM:x`, a name
//! from the current drawer, `/` for its parent (sys/path/poweros.rs).
//!
//! **Opening.** dos has three modes: an existing file (`MODE_OLDFILE`), a
//! new or emptied one (`MODE_NEWFILE`), and one that may be either, as it
//! is (`MODE_READWRITE`). `OpenOptions` choose among them as POSIX's flags
//! would: `create_new` and an open without `create` look first whether
//! the file is there. dos lets every handle read and write; `File` keeps
//! to what it was opened for, and opens no file to write whose protection
//! forbids it. Appending moves to the end before each write. dos deletes
//! and renames over no file that is open.
//!
//! **What is kept.** A file and a drawer being read hold dos's objects -
//! a handle, a lock - which the program's end gives back if they are
//! still open then (sys/pal/poweros/open.rs).
//!
//! **Metadata.** The size, the date (dos keeps one, the time of the last
//! change, which is the last access's too; there is no creation date),
//! and the protection bits: `readonly` is the write and delete
//! bits being set, which forbid them. A drawer, a file and a soft link are
//! told by dos's entry type. There are no hard links std can make, nor
//! soft ones. A file opened new is its handle's alone until it is closed
//! - no lock, no other handle, no delete or rename: its metadata is read
//! from its drawer's entries.

use crate::ffi::OsString;
use crate::fmt;
use crate::fs::TryLockError;
use crate::hash::{Hash, Hasher};
use crate::io::{self, BorrowedCursor, IoSlice, IoSliceMut, SeekFrom};
use crate::os::poweros::ffi::OsStringExt;
use crate::path::{Path, PathBuf};
pub use crate::sys::fs::common::{Dir, ExtraHomeDirs, ExtraMediaDirs};
use crate::sys::helpers::run_path_with_cstr;
use crate::sys::pal::abi;
use crate::sys::pal::open::{self, Kind};
use crate::sys::time::SystemTime;
use crate::sys::unsupported;

// dos's entry types (sdk/libs/dos/dos.zig's ST_*): a drawer above 0, a
// file below.
const ST_SOFTLINK: i32 = 3;

// The protection bits: the low four forbid what they name.
const FIBF_DELETE: u32 = 1 << 0;
const FIBF_WRITE: u32 = 1 << 2;

const ERROR_OBJECT_IN_USE: i32 = 202;
const ERROR_OBJECT_EXISTS: i32 = 203;
const ERROR_WRITE_PROTECTED: i32 = 223;
const ERROR_OBJECT_NOT_FOUND: i32 = 205;
const ERROR_NO_MORE_ENTRIES: i32 = 232;

fn last_error() -> io::Error {
    io::Error::last_os_error()
}

fn dos_error(code: i32) -> io::Error {
    io::Error::from_raw_os_error(code)
}

/// `f` with `path` as dos takes a name.
fn with_name<T>(path: &Path, f: &dyn Fn(*const u8) -> io::Result<T>) -> io::Result<T> {
    run_path_with_cstr(path, &|name| f(name.as_ptr().cast()))
}

/// A lock on `name`, given back when it goes.
struct Lock(abi::FileLock);

impl Lock {
    fn take(name: *const u8, mode: i32) -> io::Result<Lock> {
        // SAFETY: a C string.
        let lock = unsafe { abi::lock(name, mode) };
        if lock.is_null() { Err(last_error()) } else { Ok(Lock(lock)) }
    }

    fn examine(&self) -> io::Result<FileAttr> {
        let mut fib = crate::boxed::Box::new(abi::FileInfoBlock::new());
        // SAFETY: the lock, and a block for what it locks.
        if unsafe { abi::examine(self.0, &mut *fib) } { Ok(FileAttr::of(&fib)) } else { Err(last_error()) }
    }
}

impl Drop for Lock {
    fn drop(&mut self) {
        // SAFETY: taken by `take`, given back once.
        unsafe { abi::unlock(self.0) };
    }
}

/// What `name` is, if there is anything there. A file opened new
/// (`MODE_NEWFILE`: `create_new`, `truncate`) is its handle's alone until
/// it is closed, and refuses a lock: it is read from its drawer's entries
/// instead, as `List` reads it.
fn attr_of(name: *const u8) -> io::Result<FileAttr> {
    match Lock::take(name, abi::SHARED_LOCK) {
        Ok(lock) => lock.examine(),
        Err(e) if e.raw_os_error() == Some(ERROR_OBJECT_IN_USE) => in_drawer(name).unwrap_or(Err(e)),
        Err(e) => Err(e),
    }
}

/// `name`'s entry among its drawer's, if its drawer can be read and has
/// it - the last part of the name, matched as dos matches, letters' case
/// aside.
fn in_drawer(name: *const u8) -> Option<io::Result<FileAttr>> {
    // SAFETY: a C string.
    let full = unsafe { crate::ffi::CStr::from_ptr(name.cast()) }.to_bytes();
    let cut = full.iter().rposition(|&b| b == b'/' || b == b':').map_or(0, |at| at + 1);
    let leaf = &full[cut..];
    if leaf.is_empty() {
        return None;
    }
    // The slash before the last part goes, unless it is a parent's: at
    // the start, or after a colon or another slash.
    let end = if cut >= 2 && full[cut - 1] == b'/' && !matches!(full[cut - 2], b'/' | b':') { cut - 1 } else { cut };
    let mut drawer = full[..end].to_vec();
    drawer.push(0);
    let lock = Lock::take(drawer.as_ptr(), abi::SHARED_LOCK).ok()?;
    let mut fib = crate::boxed::Box::new(abi::FileInfoBlock::new());
    // SAFETY: the lock, and the block ExNext goes on from.
    if !unsafe { abi::examine(lock.0, &mut *fib) } || !FileType(fib.entry_type).is_dir() {
        return None;
    }
    // SAFETY: as above.
    while unsafe { abi::ex_next(lock.0, &mut *fib) } {
        if fib.name().eq_ignore_ascii_case(leaf) {
            return Some(Ok(FileAttr::of(&fib)));
        }
    }
    None
}

/// Whether `name` is there: an error other than its not being there is
/// one.
fn there(name: *const u8) -> io::Result<bool> {
    // SAFETY: a C string.
    let lock = unsafe { abi::lock(name, abi::SHARED_LOCK) };
    if !lock.is_null() {
        // SAFETY: the lock just taken.
        unsafe { abi::unlock(lock) };
        return Ok(true);
    }
    match abi::io_err() {
        ERROR_OBJECT_NOT_FOUND | 204 | 218 => Ok(false),
        // Its handle's alone (`attr_of`): there.
        ERROR_OBJECT_IN_USE => Ok(true),
        code => Err(dos_error(code)),
    }
}

pub struct File {
    handle: abi::FileHandle,
    read: bool,
    write: bool,
    append: bool,
}

// SAFETY: a dos file handle may be used from any task, one at a time: the
// handler takes its packets in turn.
unsafe impl Send for File {}
unsafe impl Sync for File {}

#[derive(Clone)]
pub struct FileAttr {
    size: u64,
    entry_type: i32,
    protection: u32,
    date: abi::DateStamp,
}

impl FileAttr {
    fn of(fib: &abi::FileInfoBlock) -> FileAttr {
        FileAttr { size: fib.size(), entry_type: fib.entry_type, protection: fib.protection, date: fib.date }
    }

    pub fn size(&self) -> u64 {
        self.size
    }

    pub fn perm(&self) -> FilePermissions {
        FilePermissions(self.protection)
    }

    pub fn file_type(&self) -> FileType {
        FileType(self.entry_type)
    }

    pub fn modified(&self) -> io::Result<SystemTime> {
        Ok(SystemTime::from_date_stamp(&self.date))
    }

    /// The last change's date: dos keeps no other, so the last access is
    /// taken to be that, as a file system mounted without access times
    /// has it.
    pub fn accessed(&self) -> io::Result<SystemTime> {
        self.modified()
    }

    /// None: dos keeps no creation date, and the last change's is not
    /// one - an error, as on a file system without birth times.
    pub fn created(&self) -> io::Result<SystemTime> {
        unsupported()
    }
}

/// dos's protection bits (`FIBF_*`).
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub struct FilePermissions(u32);

impl FilePermissions {
    pub fn readonly(&self) -> bool {
        self.0 & FIBF_WRITE != 0
    }

    pub fn set_readonly(&mut self, readonly: bool) {
        if readonly { self.0 |= FIBF_WRITE | FIBF_DELETE } else { self.0 &= !(FIBF_WRITE | FIBF_DELETE) }
    }
}

/// dos keeps one date, the last change's.
#[derive(Copy, Clone, Debug, Default)]
pub struct FileTimes {
    modified: Option<SystemTime>,
}

impl FileTimes {
    pub fn set_accessed(&mut self, _t: SystemTime) {}

    pub fn set_modified(&mut self, t: SystemTime) {
        self.modified = Some(t);
    }
}

/// dos's entry type (`ST_*`).
#[derive(Copy, Clone, PartialEq, Eq, Hash, Debug)]
pub struct FileType(i32);

impl FileType {
    pub fn is_dir(&self) -> bool {
        self.0 > 0 && self.0 != ST_SOFTLINK
    }

    pub fn is_file(&self) -> bool {
        self.0 < 0
    }

    pub fn is_symlink(&self) -> bool {
        self.0 == ST_SOFTLINK
    }
}

/// A drawer being read: a lock on it, and the block `ExNext` fills, which
/// says where it got to.
pub struct ReadDir {
    lock: abi::FileLock,
    fib: crate::boxed::Box<abi::FileInfoBlock>,
    root: PathBuf,
    done: bool,
}

// SAFETY: the lock and the block are this one's alone.
unsafe impl Send for ReadDir {}
unsafe impl Sync for ReadDir {}

impl Drop for ReadDir {
    fn drop(&mut self) {
        open::closed(self.lock);
        // SAFETY: the lock readdir took, given back once.
        unsafe { abi::unlock(self.lock) };
    }
}

impl ReadDir {
    pub fn dir(&self) -> io::Result<Dir> {
        Dir::open_for_traversal(&self.root)
    }
}

impl fmt::Debug for ReadDir {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        fmt::Debug::fmt(&*self.root, f)
    }
}

impl Iterator for ReadDir {
    type Item = io::Result<DirEntry>;

    fn next(&mut self) -> Option<io::Result<DirEntry>> {
        if self.done {
            return None;
        }
        // SAFETY: the drawer's lock, and the block Examine began with.
        if !unsafe { abi::ex_next(self.lock, &mut *self.fib) } {
            self.done = true;
            return match abi::io_err() {
                ERROR_NO_MORE_ENTRIES => None,
                code => Some(Err(dos_error(code))),
            };
        }
        let name = OsString::from_vec(self.fib.name().to_vec());
        Some(Ok(DirEntry { root: self.root.clone(), name, attr: FileAttr::of(&self.fib) }))
    }
}

/// One entry of a drawer, with what `ExNext` said of it.
pub struct DirEntry {
    root: PathBuf,
    name: OsString,
    attr: FileAttr,
}

impl DirEntry {
    pub fn path(&self) -> PathBuf {
        self.root.join(&self.name)
    }

    pub fn file_name(&self) -> OsString {
        self.name.clone()
    }

    pub fn metadata(&self) -> io::Result<FileAttr> {
        Ok(self.attr.clone())
    }

    pub fn file_type(&self) -> io::Result<FileType> {
        Ok(self.attr.file_type())
    }
}

#[derive(Clone, Debug)]
pub struct OpenOptions {
    read: bool,
    write: bool,
    append: bool,
    truncate: bool,
    create: bool,
    create_new: bool,
}

impl OpenOptions {
    pub fn new() -> OpenOptions {
        OpenOptions { read: false, write: false, append: false, truncate: false, create: false, create_new: false }
    }

    pub fn read(&mut self, read: bool) {
        self.read = read;
    }
    pub fn write(&mut self, write: bool) {
        self.write = write;
    }
    pub fn append(&mut self, append: bool) {
        self.append = append;
    }
    pub fn truncate(&mut self, truncate: bool) {
        self.truncate = truncate;
    }
    pub fn create(&mut self, create: bool) {
        self.create = create;
    }
    pub fn create_new(&mut self, create_new: bool) {
        self.create_new = create_new;
    }

    /// dos's mode for these options, and whether the file must be there
    /// first, as POSIX's `open` would have it.
    fn mode(&self) -> io::Result<(i32, Must)> {
        let writes = self.write || self.append;
        if !self.read && !writes {
            return Err(io::const_error!(io::ErrorKind::InvalidInput, "neither read nor write asked for"));
        }
        if !writes && (self.truncate || self.create || self.create_new) {
            return Err(io::const_error!(io::ErrorKind::InvalidInput, "creating or truncating without writing"));
        }
        if self.append && self.truncate && !self.create_new {
            return Err(io::const_error!(io::ErrorKind::InvalidInput, "appending and truncating at once"));
        }
        Ok(if self.create_new {
            (abi::MODE_NEWFILE, Must::BeAbsent)
        } else if self.truncate {
            (abi::MODE_NEWFILE, if self.create { Must::Nothing } else { Must::BeThere })
        } else if !writes {
            (abi::MODE_OLDFILE, Must::Nothing)
        } else {
            (abi::MODE_READWRITE, if self.create { Must::Nothing } else { Must::BeThere })
        })
    }
}

/// What `open` looks for before it opens.
#[derive(Clone, Copy, PartialEq)]
enum Must {
    Nothing,
    BeThere,
    BeAbsent,
}

impl File {
    /// The dos handle, for a command's stream.
    pub(crate) fn handle(&self) -> abi::FileHandle {
        self.handle
    }

    pub fn open(path: &Path, opts: &OpenOptions) -> io::Result<File> {
        let (mode, must) = opts.mode()?;
        with_name(path, &|name| {
            match must {
                Must::BeThere if !there(name)? => return Err(dos_error(ERROR_OBJECT_NOT_FOUND)),
                Must::BeAbsent if there(name)? => return Err(dos_error(ERROR_OBJECT_EXISTS)),
                _ => {}
            }
            // A file whose protection forbids writing is not opened to be
            // written, whatever its handler would let through.
            if opts.write || opts.append {
                match attr_of(name) {
                    Ok(attr) if attr.protection & FIBF_WRITE != 0 => return Err(dos_error(ERROR_WRITE_PROTECTED)),
                    _ => {}
                }
            }
            // SAFETY: a C string.
            let handle = unsafe { abi::open(name, mode) };
            if handle.is_null() {
                return Err(last_error());
            }
            open::opened(Kind::File, handle);
            let file = File { handle, read: opts.read, write: opts.write || opts.append, append: opts.append };
            if file.attr()?.file_type().is_dir() {
                return Err(io::const_error!(io::ErrorKind::IsADirectory, "a drawer, not a file"));
            }
            Ok(file)
        })
    }

    fn attr(&self) -> io::Result<FileAttr> {
        let mut fib = crate::boxed::Box::new(abi::FileInfoBlock::new());
        // SAFETY: the handle, and a block for what it is.
        if unsafe { abi::examine_fh(self.handle, &mut *fib) } { Ok(FileAttr::of(&fib)) } else { Err(last_error()) }
    }

    pub fn file_attr(&self) -> io::Result<FileAttr> {
        self.attr()
    }

    pub fn fsync(&self) -> io::Result<()> {
        self.flush()
    }

    pub fn datasync(&self) -> io::Result<()> {
        self.flush()
    }

    pub fn lock(&self) -> io::Result<()> {
        unsupported()
    }

    pub fn lock_shared(&self) -> io::Result<()> {
        unsupported()
    }

    pub fn try_lock(&self) -> Result<(), TryLockError> {
        Err(TryLockError::Error(io::Error::UNSUPPORTED_PLATFORM))
    }

    pub fn try_lock_shared(&self) -> Result<(), TryLockError> {
        Err(TryLockError::Error(io::Error::UNSUPPORTED_PLATFORM))
    }

    pub fn unlock(&self) -> io::Result<()> {
        unsupported()
    }

    pub fn truncate(&self, size: u64) -> io::Result<()> {
        let size = i64::try_from(size).map_err(|_| io::const_error!(io::ErrorKind::InvalidInput, "too large"))?;
        // SAFETY: the handle.
        if unsafe { abi::set_file_size(self.handle, size, abi::OFFSET_BEGINNING) } < 0 { Err(last_error()) } else { Ok(()) }
    }

    pub fn read(&self, buf: &mut [u8]) -> io::Result<usize> {
        if !self.read {
            return Err(io::const_error!(io::ErrorKind::PermissionDenied, "not opened for reading"));
        }
        // SAFETY: the handle, a buffer of that length.
        let got = unsafe { abi::read(self.handle, buf.as_mut_ptr(), buf.len().min(isize::MAX as usize) as isize) };
        usize::try_from(got).map_err(|_| last_error())
    }

    pub fn read_vectored(&self, bufs: &mut [IoSliceMut<'_>]) -> io::Result<usize> {
        crate::io::default_read_vectored(|buf| self.read(buf), bufs)
    }

    pub fn is_read_vectored(&self) -> bool {
        false
    }

    pub fn read_buf(&self, cursor: BorrowedCursor<'_, u8>) -> io::Result<()> {
        crate::io::default_read_buf(|buf| self.read(buf), cursor)
    }

    pub fn write(&self, buf: &[u8]) -> io::Result<usize> {
        if !self.write {
            return Err(io::const_error!(io::ErrorKind::PermissionDenied, "not opened for writing"));
        }
        if self.append {
            // SAFETY: the handle.
            if unsafe { abi::seek(self.handle, 0, abi::OFFSET_END) } < 0 {
                return Err(last_error());
            }
        }
        // SAFETY: the handle, and the bytes there.
        let wrote = unsafe { abi::write(self.handle, buf.as_ptr(), buf.len().min(isize::MAX as usize) as isize) };
        usize::try_from(wrote).map_err(|_| last_error())
    }

    pub fn write_vectored(&self, bufs: &[IoSlice<'_>]) -> io::Result<usize> {
        crate::io::default_write_vectored(|buf| self.write(buf), bufs)
    }

    pub fn is_write_vectored(&self) -> bool {
        false
    }

    pub fn flush(&self) -> io::Result<()> {
        // SAFETY: the handle.
        if unsafe { abi::flush(self.handle) } { Ok(()) } else { Err(last_error()) }
    }

    pub fn seek(&self, pos: SeekFrom) -> io::Result<u64> {
        let (by, mode) = match pos {
            SeekFrom::Start(at) => {
                (i64::try_from(at).map_err(|_| io::const_error!(io::ErrorKind::InvalidInput, "too far"))?, abi::OFFSET_BEGINNING)
            }
            SeekFrom::Current(by) => (by, abi::OFFSET_CURRENT),
            SeekFrom::End(by) => (by, abi::OFFSET_END),
        };
        // SAFETY: the handle.
        if unsafe { abi::seek(self.handle, by, mode) } < 0 {
            return Err(last_error());
        }
        self.tell()
    }

    pub fn size(&self) -> Option<io::Result<u64>> {
        Some(self.attr().map(|attr| attr.size()))
    }

    pub fn tell(&self) -> io::Result<u64> {
        // SAFETY: the handle; a move of 0 answers where it is.
        let at = unsafe { abi::seek(self.handle, 0, abi::OFFSET_CURRENT) };
        u64::try_from(at).map_err(|_| last_error())
    }

    pub fn duplicate(&self) -> io::Result<File> {
        unsupported()
    }

    /// The file's whole name, as dos gives it (`NameFromFH`).
    fn name(&self) -> io::Result<crate::vec::Vec<u8>> {
        let mut name = crate::vec![0u8; 1025];
        // SAFETY: the handle, a buffer of that length.
        if !unsafe { abi::name_from_fh(self.handle, name.as_mut_ptr(), name.len() as u32) } {
            return Err(last_error());
        }
        let len = name.iter().position(|&b| b == 0).unwrap_or(name.len());
        name.truncate(len + 1);
        Ok(name)
    }

    pub fn set_permissions(&self, perm: FilePermissions) -> io::Result<()> {
        let name = self.name()?;
        // SAFETY: a C string.
        if unsafe { abi::set_protection(name.as_ptr(), perm.0) } { Ok(()) } else { Err(last_error()) }
    }

    pub fn set_times(&self, times: FileTimes) -> io::Result<()> {
        let Some(modified) = times.modified else { return Ok(()) };
        let name = self.name()?;
        let date = modified.to_date_stamp();
        // SAFETY: a C string, and a date.
        if unsafe { abi::set_file_date(name.as_ptr(), &date) } { Ok(()) } else { Err(last_error()) }
    }
}

impl Drop for File {
    fn drop(&mut self) {
        open::closed(self.handle);
        // SAFETY: the handle open made, closed once.
        unsafe { abi::close(self.handle) };
    }
}

impl fmt::Debug for File {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        let mut b = f.debug_struct("File");
        if let Ok(name) = self.name() {
            b.field("path", &crate::string::String::from_utf8_lossy(&name[..name.len() - 1]));
        }
        b.field("read", &self.read).field("write", &self.write).finish()
    }
}

#[derive(Debug)]
pub struct DirBuilder {}

impl DirBuilder {
    pub fn new() -> DirBuilder {
        DirBuilder {}
    }

    pub fn mkdir(&self, p: &Path) -> io::Result<()> {
        with_name(p, &|name| {
            // SAFETY: a C string.
            let lock = unsafe { abi::create_dir(name) };
            if lock.is_null() {
                return Err(last_error());
            }
            // SAFETY: the lock CreateDir answered with, which is ours.
            unsafe { abi::unlock(lock) };
            Ok(())
        })
    }
}

pub fn readdir(p: &Path) -> io::Result<ReadDir> {
    let lock = with_name(p, &|name| Lock::take(name, abi::SHARED_LOCK))?;
    let mut fib = crate::boxed::Box::new(abi::FileInfoBlock::new());
    // SAFETY: the lock, and the block ExNext goes on from.
    if !unsafe { abi::examine(lock.0, &mut *fib) } {
        return Err(last_error());
    }
    if !FileType(fib.entry_type).is_dir() {
        return Err(io::const_error!(io::ErrorKind::NotADirectory, "not a drawer"));
    }
    let lock = crate::mem::ManuallyDrop::new(lock).0;
    open::opened(Kind::Lock, lock);
    Ok(ReadDir { lock, fib, root: p.to_path_buf(), done: false })
}

pub fn unlink(p: &Path) -> io::Result<()> {
    with_name(p, &|name| {
        if attr_of(name)?.file_type().is_dir() {
            return Err(io::const_error!(io::ErrorKind::IsADirectory, "a drawer, not a file"));
        }
        // SAFETY: a C string.
        if unsafe { abi::delete_file(name) } { Ok(()) } else { Err(last_error()) }
    })
}

/// `old` named `new`, which goes if it is a file there already - as
/// POSIX's `rename` - since dos's own will not replace anything.
pub fn rename(old: &Path, new: &Path) -> io::Result<()> {
    with_name(old, &|from| {
        with_name(new, &|to| {
            // SAFETY: C strings.
            if unsafe { abi::rename(from, to) } {
                return Ok(());
            }
            let code = abi::io_err();
            if code != ERROR_OBJECT_EXISTS {
                return Err(dos_error(code));
            }
            let moving = attr_of(from)?;
            let there = attr_of(to)?;
            if moving.file_type().is_dir() || there.file_type().is_dir() {
                return Err(dos_error(code));
            }
            // SAFETY: C strings.
            unsafe {
                if !abi::delete_file(to) || !abi::rename(from, to) {
                    return Err(last_error());
                }
            }
            Ok(())
        })
    })
}

pub fn rename_noreplace(old: &Path, new: &Path) -> io::Result<()> {
    with_name(old, &|from| {
        // SAFETY: C strings.
        with_name(new, &|to| if unsafe { abi::rename(from, to) } { Ok(()) } else { Err(last_error()) })
    })
}

pub fn set_perm(p: &Path, perm: FilePermissions) -> io::Result<()> {
    // SAFETY: a C string.
    with_name(p, &|name| if unsafe { abi::set_protection(name, perm.0) } { Ok(()) } else { Err(last_error()) })
}

pub fn set_perm_nofollow(p: &Path, perm: FilePermissions) -> io::Result<()> {
    set_perm(p, perm)
}

pub fn set_times(p: &Path, times: FileTimes) -> io::Result<()> {
    let Some(modified) = times.modified else { return Ok(()) };
    let date = modified.to_date_stamp();
    // SAFETY: a C string, and a date.
    with_name(p, &|name| if unsafe { abi::set_file_date(name, &date) } { Ok(()) } else { Err(last_error()) })
}

pub fn set_times_nofollow(p: &Path, times: FileTimes) -> io::Result<()> {
    set_times(p, times)
}

pub fn rmdir(p: &Path) -> io::Result<()> {
    with_name(p, &|name| {
        if !attr_of(name)?.file_type().is_dir() {
            return Err(io::const_error!(io::ErrorKind::NotADirectory, "not a drawer"));
        }
        // SAFETY: a C string.
        if unsafe { abi::delete_file(name) } { Ok(()) } else { Err(last_error()) }
    })
}

pub fn remove_dir_all(path: &Path) -> io::Result<()> {
    crate::sys::fs::common::remove_dir_all(path)
}

pub fn exists(path: &Path) -> io::Result<bool> {
    with_name(path, &|name| there(name))
}

pub fn readlink(_p: &Path) -> io::Result<PathBuf> {
    unsupported()
}

pub fn symlink(_original: &Path, _link: &Path) -> io::Result<()> {
    unsupported()
}

pub fn link(_src: &Path, _dst: &Path) -> io::Result<()> {
    unsupported()
}

pub fn stat(p: &Path) -> io::Result<FileAttr> {
    with_name(p, &|name| attr_of(name))
}

pub fn lstat(p: &Path) -> io::Result<FileAttr> {
    stat(p)
}

/// The whole name dos gives the object (`NameFromLock`): its volume's
/// name first, `Ram Disk:x` for `RAM:x`.
pub fn canonicalize(p: &Path) -> io::Result<PathBuf> {
    let lock = with_name(p, &|name| Lock::take(name, abi::SHARED_LOCK))?;
    open::name_of(lock.0)
}

pub fn copy(from: &Path, to: &Path) -> io::Result<u64> {
    crate::sys::fs::common::copy(from, to)
}
