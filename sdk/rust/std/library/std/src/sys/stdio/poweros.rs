//! stdin, stdout and stderr: the program's input, output and error
//! output, as dos keeps them for its process (`Input`, `Output`,
//! `ErrorOutput`) - the shell's console, or where the shell sent them. A
//! program without an error output writes its errors to its output; one
//! without either writes nothing, and is not told so.

use crate::io;
use crate::sys::pal::abi;

pub struct Stdin;
pub struct Stdout;
pub struct Stderr;

fn read(file: abi::FileHandle, buf: &mut [u8]) -> io::Result<usize> {
    if file.is_null() {
        return Ok(0);
    }
    // SAFETY: the process's own stream, and a buffer of its length.
    let got = unsafe { abi::read(file, buf.as_mut_ptr(), buf.len() as isize) };
    usize::try_from(got).map_err(|_| io::Error::from_raw_os_error(abi::io_err()))
}

fn write(file: abi::FileHandle, buf: &[u8]) -> io::Result<usize> {
    if file.is_null() {
        return Ok(buf.len());
    }
    // SAFETY: the process's own stream, and the bytes there.
    let wrote = unsafe { abi::write(file, buf.as_ptr(), buf.len() as isize) };
    usize::try_from(wrote).map_err(|_| io::Error::from_raw_os_error(abi::io_err()))
}

impl Stdin {
    pub const fn new() -> Stdin {
        Stdin
    }
}

impl io::Read for Stdin {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        read(abi::input(), buf)
    }
}

impl Stdout {
    pub const fn new() -> Stdout {
        Stdout
    }
}

impl io::Write for Stdout {
    fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
        write(abi::output(), buf)
    }

    fn flush(&mut self) -> io::Result<()> {
        Ok(())
    }
}

impl Stderr {
    pub const fn new() -> Stderr {
        Stderr
    }
}

impl io::Write for Stderr {
    fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
        let file = abi::error_output();
        write(if file.is_null() { abi::output() } else { file }, buf)
    }

    fn flush(&mut self) -> io::Result<()> {
        Ok(())
    }
}

pub const STDIN_BUF_SIZE: usize = 1024;

pub fn is_ebadf(_err: &io::Error) -> bool {
    false
}

pub fn panic_output() -> Option<impl io::Write> {
    if abi::dos().is_null() { None } else { Some(Stderr::new()) }
}
