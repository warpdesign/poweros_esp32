// SPDX-License-Identifier: MIT
//! Files and directories through `poweros::fs`.
//!
//! `RustFiles` alone works in `RAM:rusttest`: it makes the directory,
//! writes three files - one with `writeln!` - reads them back, seeks,
//! lists the directory, renames a file, opens one that is not there and
//! prints dos's text for the error, and removes it all again. It says
//! what each step found and returns `RETURN_ERROR` if any was wrong.
//!
//! `RustFiles <dir>` lists that directory instead: each entry's size,
//! or `(dir)`, and its name.

#![no_std]
#![no_main]

extern crate alloc;

use alloc::vec::Vec;
use core::fmt::Write;

use poweros::dos::{self, Dos, Output};
use poweros::exec::Exec;
use poweros::fs::{self, File, Lock, SeekFrom};

poweros::entry!(main);
poweros::version!("RustFiles", "1.0", "26.11.2026");

const DIR: &str = "RAM:rusttest";

fn main(sys: &Exec, args: &[u8]) -> i32 {
    let Some(dos) = Dos::open(sys) else { return dos::RETURN_FAIL };
    let mut out = dos.output();
    let args = core::str::from_utf8(args).unwrap_or("").trim();
    if !args.is_empty() {
        return list(&dos, &mut out, args);
    }
    match self_test(&dos, &mut out) {
        Ok(0) => {
            let _ = writeln!(out, "All right.");
            dos::RETURN_OK
        }
        Ok(wrong) => {
            let _ = writeln!(out, "{} WRONG.", wrong);
            dos::RETURN_ERROR
        }
        Err(err) => {
            let _ = writeln!(out, "Failed: {}", err);
            dos::RETURN_FAIL
        }
    }
}

fn list(dos: &Dos, out: &mut Output, path: &str) -> i32 {
    let listed = (|| -> fs::Result<usize> {
        let lock = Lock::shared(dos, path)?;
        let mut name = [0u8; 256];
        let _ = writeln!(out, "{}:", lock.name(&mut name)?);
        let mut count = 0;
        for entry in lock.read_dir()? {
            let entry = entry?;
            if entry.is_dir() {
                let _ = writeln!(out, "{:>10}  {}", "(dir)", entry.name());
            } else {
                let _ = writeln!(out, "{:>10}  {}", entry.size, entry.name());
            }
            count += 1;
        }
        Ok(count)
    })();
    match listed {
        Ok(count) => {
            let _ = writeln!(out, "{} entries", count);
            dos::RETURN_OK
        }
        Err(err) => {
            let _ = writeln!(out, "{}: {}", path, err);
            dos::RETURN_ERROR
        }
    }
}

/// Checks one thing, saying what it found: 1 if it was wrong, 0 if not.
fn check(out: &mut Output, what: &str, good: bool) -> usize {
    let _ = writeln!(out, "{}: {}", what, if good { "right" } else { "WRONG" });
    usize::from(!good)
}

fn self_test(dos: &Dos, out: &mut Output) -> fs::Result<usize> {
    let mut wrong = 0;

    // A fresh directory: what an earlier run left goes first.
    if let Ok(lock) = Lock::shared(dos, DIR) {
        let names: Vec<Vec<u8>> = lock.read_dir()?.filter_map(|e| e.ok()).map(|e| e.name_bytes().to_vec()).collect();
        drop(lock);
        for name in names {
            let path = alloc::format!("{}/{}", DIR, core::str::from_utf8(&name).unwrap_or(""));
            fs::remove(dos, &path)?;
        }
        fs::remove(dos, DIR)?;
    }
    fs::create_dir(dos, DIR)?;
    wrong += check(out, "made RAM:rusttest", fs::metadata(dos, DIR)?.is_dir());

    // Three files: bytes, text written with writeln!, nothing at all.
    fs::write(dos, "RAM:rusttest/bytes", b"0123456789abcdef")?;
    {
        let mut file = File::create(dos, "RAM:rusttest/text")?;
        for n in 1..=3 {
            let _ = writeln!(file, "line {} of 3", n);
        }
    }
    drop(File::create(dos, "RAM:rusttest/empty")?);

    let bytes = fs::read(dos, "RAM:rusttest/bytes")?;
    wrong += check(out, "read back 16 bytes", bytes == b"0123456789abcdef");
    let text = fs::read(dos, "RAM:rusttest/text")?;
    wrong += check(out, "read back the lines", text == b"line 1 of 3\nline 2 of 3\nline 3 of 3\n");
    wrong += check(out, "the empty file is empty", File::open(dos, "RAM:rusttest/empty")?.is_empty()?);

    // Seeking: from the start, from where it is, from the end.
    let mut file = File::open(dos, "RAM:rusttest/bytes")?;
    let mut five = [0u8; 5];
    let at = file.seek(SeekFrom::Start(6))?;
    file.read_exact(&mut five)?;
    wrong += check(out, "seek to 6 and read 5", at == 6 && &five == b"6789a");
    let at = file.seek(SeekFrom::Current(-3))?;
    file.read_exact(&mut five[..2])?;
    wrong += check(out, "back 3 and read 2", at == 8 && &five[..2] == b"89");
    let at = file.seek(SeekFrom::End(-4))?;
    let got = file.read(&mut five)?;
    wrong += check(out, "4 before the end, to the end", at == 12 && got == 4 && &five[..4] == b"cdef");
    wrong += check(out, "its size is 16", file.len()? == 16);
    drop(file);

    // The directory's entries.
    let lock = Lock::shared(dos, DIR)?;
    let mut names: Vec<(Vec<u8>, u64)> = lock.read_dir()?.map(|e| e.map(|e| (e.name_bytes().to_vec(), e.size))).collect::<fs::Result<_>>()?;
    names.sort();
    drop(lock);
    let expected: [(&[u8], u64); 3] = [(b"bytes", 16), (b"empty", 0), (b"text", 36)];
    wrong += check(out, "the directory lists its 3 files", names.len() == 3 && names.iter().zip(expected.iter()).all(|((n, s), (en, es))| n == en && s == es));

    // Renamed, and the old name gone.
    fs::rename(dos, "RAM:rusttest/text", "RAM:rusttest/lines")?;
    let moved = fs::metadata(dos, "RAM:rusttest/lines").map(|m| m.size == 36).unwrap_or(false);
    let gone = matches!(fs::metadata(dos, "RAM:rusttest/text"), Err(e) if e.is_not_found());
    wrong += check(out, "renamed text to lines", moved && gone);

    // An error, in dos's words.
    match File::open(dos, "RAM:rusttest/nothing") {
        Ok(_) => wrong += check(out, "opening a file that is not there fails", false),
        Err(err) => {
            let _ = writeln!(out, "opening RAM:rusttest/nothing: {} (code {})", err, err.code());
            wrong += check(out, "and the error is object not found", err.is_not_found());
        }
    }

    // All of it removed again.
    for name in ["bytes", "empty", "lines"] {
        fs::remove(dos, &alloc::format!("{}/{}", DIR, name))?;
    }
    fs::remove(dos, DIR)?;
    wrong += check(out, "removed it all", fs::metadata(dos, DIR).is_err());
    Ok(wrong)
}
