// SPDX-License-Identifier: MIT
//! std::fs on PowerOS: each check prints a line, and the program ends
//! with RETURN_OK only if every one held. It works in a drawer of its own
//! in T: (`T:RustStdFiles`), which it makes and leaves empty.
//!
//! It writes a file and reads it back, appends to it, moves in it and
//! cuts it, reads its metadata and a drawer's entries, renames over a
//! file that is there, makes and removes drawers, changes the current
//! drawer, makes a file read-only, looks at a file still being made, and
//! asks for what is not there - each
//! error's kind is std's, its text dos's. It joins dos paths with std's
//! `Path`.
//!
//! - `RustStdFiles <drawer>`: the same in `<drawer>/RustStdFiles` -
//!   `Work:`, say, which is posfs where T: is the RAM disk;
//! - `RustStdFiles leave`: opens a file and ends with `exit`, the file
//!   still open: the program's end closes it, so the next run can delete
//!   it.

use std::fs::{self, File, OpenOptions};
use std::io::{ErrorKind, Read, Seek, SeekFrom, Write};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::time::{Duration, SystemTime};

#[used]
#[unsafe(link_section = ".version")]
static VERSION: [u8; 39] = *b"\0$VER: RustStdFiles 1.0 (01.12.2026)\r\n\0";

static FAILED: AtomicUsize = AtomicUsize::new(0);

fn check(what: &str, ok: bool, detail: impl std::fmt::Debug) {
    println!("{} {what}: {detail:?}", if ok { "ok  " } else { "FAIL" });
    if !ok {
        FAILED.fetch_add(1, Ordering::Relaxed);
    }
}

fn main() {
    let arg = std::env::args().nth(1);
    let base = match arg.as_deref() {
        None | Some("leave") => std::env::temp_dir(),
        Some(drawer) => PathBuf::from(drawer),
    };
    let root = base.join("RustStdFiles");
    let left = root.join("left open");
    if arg.as_deref() == Some("leave") {
        let _ = fs::create_dir(&root);
        let mut file = File::create(&left).expect("a file to leave open");
        file.write_all(b"still open").unwrap();
        println!("leaving {} open", left.display());
        std::process::exit(0);
    }

    // dos paths with std's Path.
    check("RAM: joined with x", Path::new("RAM:").join("x") == Path::new("RAM:x"), Path::new("RAM:").join("x"));
    check("a volume's path replaces", Path::new("RAM:x").join("SYS:C") == Path::new("SYS:C"), Path::new("RAM:x").join("SYS:C"));
    check(
        "absolute or not",
        Path::new("SYS:C").is_absolute() && Path::new(":x").is_absolute() && !Path::new("C/Dir").is_absolute(),
        (Path::new("SYS:C").is_absolute(), Path::new("C/Dir").is_absolute()),
    );
    check("temp_dir", std::env::temp_dir() == Path::new("T:"), std::env::temp_dir());

    // A file left open by the last `RustStdFiles leave`, closed by its end.
    if fs::exists(&left).unwrap_or(false) {
        check("a file the last run left open, deleted", fs::remove_file(&left).is_ok(), &left);
    }

    // A drawer of its own.
    if fs::exists(&root).unwrap_or(false) {
        fs::remove_dir_all(&root).expect("the last run's drawer");
    }
    fs::create_dir(&root).expect("T:RustStdFiles");
    let made = fs::metadata(&root);
    check("create_dir, a drawer", made.as_ref().is_ok_and(|m| m.is_dir()), made.as_ref().map(|m| m.file_type()));

    // Written, read back.
    let notes = root.join("notes.txt");
    fs::write(&notes, "first line\n").unwrap();
    let back = fs::read_to_string(&notes);
    check("write and read back", back.as_deref().ok() == Some("first line\n"), &back);
    let meta = fs::metadata(&notes).unwrap();
    check("its size and kind", meta.len() == 11 && meta.is_file() && !meta.is_dir(), (meta.len(), meta.file_type()));
    let age = meta.modified().ok().and_then(|t| SystemTime::now().duration_since(t).ok());
    check("its date, just now", age.is_some_and(|age| age < Duration::from_secs(120)), age);
    check("accessed is that date; created is none", meta.accessed().ok() == meta.modified().ok() && meta.created().is_err(), meta.created().map_err(|e| e.kind()));

    // Appended to, moved in, cut.
    let mut file = OpenOptions::new().append(true).open(&notes).unwrap();
    file.write_all(b"second line\n").unwrap();
    drop(file);
    check("append", fs::read_to_string(&notes).unwrap() == "first line\nsecond line\n", fs::read_to_string(&notes));
    let mut file = OpenOptions::new().read(true).write(true).open(&notes).unwrap();
    let at = file.seek(SeekFrom::Start(6)).unwrap();
    let mut word = [0u8; 4];
    file.read_exact(&mut word).unwrap();
    check("seek and read", at == 6 && &word == b"line", (at, String::from_utf8_lossy(&word)));
    let end = file.seek(SeekFrom::End(0)).unwrap();
    check("seek to the end", end == 23, end);
    file.seek(SeekFrom::Start(0)).unwrap();
    file.write_all(b"FIRST").unwrap();
    file.set_len(10).unwrap();
    drop(file);
    check("write over, set_len", fs::read_to_string(&notes).unwrap() == "FIRST line", fs::read_to_string(&notes));
    let only_read = File::open(&notes).unwrap();
    let refused = (&only_read).write(b"x");
    check("a file opened to read is not written", refused.is_err(), refused.map_err(|e| e.kind()));
    // dos deletes and renames over no file that is open.
    drop(only_read);

    // A drawer's entries.
    fs::create_dir(root.join("inner")).unwrap();
    fs::write(root.join("b.bin"), [1u8, 2, 3]).unwrap();
    let mut names: Vec<(String, bool)> = fs::read_dir(&root)
        .unwrap()
        .map(|entry| {
            let entry = entry.unwrap();
            (entry.file_name().to_string_lossy().into_owned(), entry.file_type().unwrap().is_dir())
        })
        .collect();
    names.sort();
    let want = [("b.bin".to_owned(), false), ("inner".to_owned(), true), ("notes.txt".to_owned(), false)];
    check("read_dir", names == want, &names);
    let paths: Vec<PathBuf> = fs::read_dir(&root).unwrap().map(|e| e.unwrap().path()).collect();
    check("an entry's path", paths.iter().all(|p| p.starts_with(&root)), paths.first());

    // Renamed, over a file that is there.
    fs::rename(root.join("b.bin"), root.join("inner/c.bin")).unwrap();
    fs::write(root.join("other"), "other").unwrap();
    let over = fs::rename(&notes, root.join("other"));
    check(
        "rename into a drawer, and over a file",
        over.is_ok() && fs::read(root.join("inner/c.bin")).unwrap() == [1, 2, 3] && fs::read_to_string(root.join("other")).unwrap() == "FIRST line",
        over,
    );
    check("copy", fs::copy(root.join("other"), root.join("copied")).ok() == Some(10), fs::read_to_string(root.join("copied")));

    // Errors: std's kinds, dos's texts.
    let missing = File::open(root.join("not there"));
    let error = missing.as_ref().err();
    check("open what is not there: NotFound", error.map(|e| e.kind()) == Some(ErrorKind::NotFound), error.map(|e| e.to_string()));
    let again = File::create_new(root.join("other"));
    check("create_new over a file: AlreadyExists", again.as_ref().err().map(|e| e.kind()) == Some(ErrorKind::AlreadyExists), again.err().map(|e| e.to_string()));
    // A file being made is its handle's alone: dos locks it to nobody
    // else, and std reads its metadata from its drawer.
    let making = root.join("being made");
    let mut new = File::create_new(&making).unwrap();
    new.write_all(b"half").unwrap();
    let meta = fs::metadata(&making);
    check("a file being made: its metadata", meta.as_ref().is_ok_and(|m| m.is_file() && m.len() == 4), meta.as_ref().map(|m| m.len()));
    check("a file being made: there", fs::exists(&making).ok() == Some(true) && making.exists(), fs::exists(&making));
    let twice = File::create_new(&making);
    check("a file being made: create_new again, AlreadyExists", twice.as_ref().err().map(|e| e.kind()) == Some(ErrorKind::AlreadyExists), twice.err().map(|e| e.to_string()));
    let busy = fs::remove_file(&making);
    check("a file being made: not deleted, ResourceBusy", busy.as_ref().err().map(|e| e.kind()) == Some(ErrorKind::ResourceBusy), busy.err().map(|e| e.to_string()));
    drop(new);
    check("a file being made, closed: deleted", fs::remove_file(&making).is_ok(), &making);
    let full = fs::remove_dir(root.join("inner"));
    check("remove_dir of a full drawer: DirectoryNotEmpty", full.as_ref().err().map(|e| e.kind()) == Some(ErrorKind::DirectoryNotEmpty), full.err().map(|e| e.to_string()));
    let not_a_file = fs::remove_file(root.join("inner"));
    check("remove_file of a drawer: IsADirectory", not_a_file.as_ref().err().map(|e| e.kind()) == Some(ErrorKind::IsADirectory), not_a_file.err());
    let volume = File::open("NOSUCHVOLUME:x");
    check("a volume that is not there", volume.is_err(), volume.err().map(|e| (e.kind(), e.to_string())));

    // Read-only.
    let copied = root.join("copied");
    let mut perm = fs::metadata(&copied).unwrap().permissions();
    perm.set_readonly(true);
    fs::set_permissions(&copied, perm.clone()).unwrap();
    let readonly = fs::metadata(&copied).unwrap().permissions().readonly();
    let written = OpenOptions::new().write(true).open(&copied).and_then(|mut f| f.write_all(b"x"));
    let deleted = fs::remove_file(&copied);
    check("read-only: not written, not deleted", readonly && written.is_err() && deleted.is_err(), (written.err().map(|e| e.kind()), deleted.err().map(|e| e.kind())));
    perm.set_readonly(false);
    fs::set_permissions(&copied, perm).unwrap();

    // The current drawer.
    let before = std::env::current_dir();
    std::env::set_current_dir(&root).unwrap();
    let here = std::env::current_dir();
    let relative = fs::read_to_string("other");
    check("set_current_dir, a name from there", relative.as_deref().ok() == Some("FIRST line"), (&here, &relative));
    std::env::set_current_dir(before.as_ref().unwrap()).unwrap();
    check("current_dir back", std::env::current_dir().ok() == before.ok(), std::env::current_dir());
    check("canonicalize", fs::canonicalize(&root).is_ok(), fs::canonicalize(&root));
    check("current_exe", std::env::current_exe().is_ok_and(|p| p.ends_with("RustStdFiles")), std::env::current_exe());

    // create_dir_all, remove_dir_all, and nothing left.
    fs::create_dir_all(root.join("a/b/c")).unwrap();
    check("create_dir_all", fs::metadata(root.join("a/b/c")).is_ok_and(|m| m.is_dir()), root.join("a/b/c"));
    fs::remove_dir_all(&root).unwrap();
    check("remove_dir_all", !fs::exists(&root).unwrap(), &root);

    let failed = FAILED.load(Ordering::Relaxed);
    println!("{}", if failed == 0 { "all held".to_owned() } else { format!("{failed} failed") });
    if failed != 0 {
        std::process::exit(10);
    }
}
