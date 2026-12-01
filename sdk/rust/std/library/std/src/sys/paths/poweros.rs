//! The current drawer, the program's own name, and where temporary files
//! go: dos's.
//!
//! Every thread is a dos process with a current drawer of its own, which
//! it starts in as the thread that started it was (`CreateNewProc` hands
//! it a copy). So `set_current_dir` changes the calling thread's alone,
//! and the threads it starts after. The main task's is the shell's - a
//! command runs on the shell's own process - so the drawer the program
//! started in is put back as the program ends (`pal::poweros`).

use crate::ffi::{OsStr, OsString};
use crate::marker::PhantomData;
use crate::os::poweros::ffi::OsStrExt;
use crate::path::{self, Path, PathBuf};
use crate::sys::helpers::run_path_with_cstr;
use crate::sys::pal::{self as pal, abi, unsupported};
use crate::sys::pal::open::name_of;
use crate::{fmt, io};

pub fn getcwd() -> io::Result<PathBuf> {
    // A lock of "" is one of the current drawer.
    // SAFETY: a C string.
    let here = unsafe { abi::lock(c"".as_ptr().cast(), abi::SHARED_LOCK) };
    if here.is_null() {
        return Err(io::Error::last_os_error());
    }
    let name = name_of(here);
    // SAFETY: the lock just taken.
    unsafe { abi::unlock(here) };
    name
}

pub fn chdir(path: &path::Path) -> io::Result<()> {
    let lock = run_path_with_cstr(path, &|name| {
        // SAFETY: a C string.
        let lock = unsafe { abi::lock(name.as_ptr().cast(), abi::SHARED_LOCK) };
        if lock.is_null() { Err(io::Error::last_os_error()) } else { Ok(lock) }
    })?;
    let mut fib = crate::boxed::Box::new(abi::FileInfoBlock::new());
    // SAFETY: the lock just taken, a block for what it is.
    let examined = unsafe { abi::examine(lock, &mut *fib) };
    if !examined || fib.dir_entry_type <= 0 || fib.dir_entry_type == ST_SOFTLINK {
        let error = if examined {
            io::const_error!(io::ErrorKind::NotADirectory, "not a drawer")
        } else {
            io::Error::last_os_error()
        };
        // SAFETY: the lock just taken.
        unsafe { abi::unlock(lock) };
        return Err(error);
    }
    pal::set_current_dir(lock);
    Ok(())
}

const ST_SOFTLINK: i32 = 3;

pub struct SplitPaths<'a>(!, PhantomData<&'a ()>);
pub struct SplitPathsRef<'a>(!, PhantomData<&'a ()>);

pub fn split_paths(_unparsed: &OsStr) -> SplitPaths<'_> {
    panic!("unsupported")
}

pub fn split_paths_ref(_unparsed: &OsStr) -> Option<SplitPathsRef<'_>> {
    None
}

impl<'a> Iterator for SplitPaths<'a> {
    type Item = PathBuf;
    fn next(&mut self) -> Option<PathBuf> {
        self.0
    }
}

impl<'a> Iterator for SplitPathsRef<'a> {
    type Item = &'a Path;
    fn next(&mut self) -> Option<&'a Path> {
        self.0
    }
}

#[derive(Debug)]
pub struct JoinPathsError;

pub fn join_paths<I, T>(_paths: I) -> Result<OsString, JoinPathsError>
where
    I: Iterator<Item = T>,
    T: AsRef<OsStr>,
{
    Err(JoinPathsError)
}

impl fmt::Display for JoinPathsError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        "not supported on this platform yet".fmt(f)
    }
}

impl crate::error::Error for JoinPathsError {}

/// The program's load file: the drawer it was loaded from (PROGDIR:) and
/// the name it was started as, its last part.
pub fn current_exe() -> io::Result<PathBuf> {
    let drawer = abi::get_program_dir();
    if drawer.is_null() {
        return unsupported();
    }
    let mut path = name_of(drawer)?;
    let mut name = [0u8; 256];
    // SAFETY: a buffer of that length.
    if !unsafe { abi::get_program_name(name.as_mut_ptr(), name.len() as u32) } {
        return unsupported();
    }
    let len = name.iter().position(|&b| b == 0).unwrap_or(name.len());
    let whole = &name[..len];
    let last = whole.iter().rposition(|&b| b == b'/' || b == b':').map_or(whole, |at| &whole[at + 1..]);
    path.push(OsStr::from_bytes(last));
    Ok(path)
}

/// `T:`, the drawer every program keeps its temporary files in.
pub fn temp_dir() -> PathBuf {
    PathBuf::from("T:")
}

pub fn home_dir() -> Option<PathBuf> {
    None
}
