// SPDX-License-Identifier: MIT
//! std::process::Command on PowerOS: each check prints a line, and the
//! program ends with RETURN_OK only if every one held.
//!
//! It runs the shell's own commands and the other test programs: their
//! output read back through a pipe, their return code, a line written to
//! one's input, another's errors kept apart from its output, an argument
//! with spaces, quotes and stars, a variable set for one, a drawer to run
//! one in, NIL: for an output, and one started, left running and waited
//! for.

use std::io::{Read, Write};
use std::process::{Command, Stdio};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::time::{Duration, Instant};

#[used]
#[unsafe(link_section = ".version")]
static VERSION: [u8; 38] = *b"\0$VER: RustCommand 1.0 (01.12.2026)\r\n\0";

static FAILED: AtomicUsize = AtomicUsize::new(0);

fn check(what: &str, ok: bool, detail: impl std::fmt::Debug) {
    println!("{} {what}: {detail:?}", if ok { "ok  " } else { "FAIL" });
    if !ok {
        FAILED.fetch_add(1, Ordering::Relaxed);
    }
}

fn text(bytes: &[u8]) -> String {
    String::from_utf8_lossy(bytes).into_owned()
}

fn main() {
    // A built-in's output, read back.
    let echo = Command::new("Echo").arg("hello").output();
    check(
        "Echo's output",
        echo.as_ref().is_ok_and(|o| o.status.success() && text(&o.stdout) == "hello\n"),
        echo.as_ref().map(|o| (o.status.code(), text(&o.stdout))),
    );

    // An argument the shell and ReadArgs would otherwise take apart.
    let odd = "say \"hi\" to *you* ; $HOME > there";
    let quoted = Command::new("Echo").arg(odd).output();
    check(
        "an argument with spaces, quotes, stars",
        quoted.as_ref().is_ok_and(|o| text(&o.stdout) == format!("{odd}\n")),
        quoted.as_ref().map(|o| text(&o.stdout)),
    );

    // A program's return code.
    let exit = Command::new("C:test/RustStd").args(["exit", "3"]).stdout(Stdio::null()).status();
    check("a return code", exit.as_ref().is_ok_and(|s| s.code() == Some(3) && !s.success()), exit);

    // A line written to a command's input.
    let child = Command::new("C:test/RustStd").arg("ask").stdin(Stdio::piped()).stdout(Stdio::piped()).spawn();
    let asked = child.and_then(|mut child| {
        child.stdin.take().unwrap().write_all(b"from a pipe\n")?;
        let mut out = String::new();
        child.stdout.take().unwrap().read_to_string(&mut out)?;
        Ok((child.wait()?, out))
    });
    check(
        "a line to its input",
        asked.as_ref().is_ok_and(|(status, out)| status.success() && out.contains("from a pipe")),
        asked.as_ref().map(|(_, out)| out.trim_end().to_owned()),
    );

    // Its errors apart from its output.
    let failing = Command::new("Dir").arg("NOSUCHVOLUME:").output();
    check(
        "errors apart from the output",
        failing.as_ref().is_ok_and(|o| !o.status.success() && o.stdout.is_empty() && !o.stderr.is_empty()),
        failing.as_ref().map(|o| (o.status.code(), text(&o.stdout), text(&o.stderr).trim_end().to_owned())),
    );

    // A variable for it.
    let get = Command::new("Get").arg("RUSTGREETING").env("RUSTGREETING", "hi there").output();
    check(
        "a variable set for it",
        get.as_ref().is_ok_and(|o| text(&o.stdout).trim_end() == "hi there"),
        get.as_ref().map(|o| text(&o.stdout)),
    );

    // A drawer to run it in.
    let cd = Command::new("CD").current_dir("RAM:").output();
    check(
        "current_dir",
        cd.as_ref().is_ok_and(|o| text(&o.stdout).trim_end().ends_with(':')),
        cd.as_ref().map(|o| text(&o.stdout).trim_end().to_owned()),
    );
    let here = std::env::current_dir();
    check("the program's own drawer unchanged", here.is_ok(), here);

    // NIL: for its output.
    let quiet = Command::new("Echo").arg("not seen").stdout(Stdio::null()).output();
    check("NIL: for its output", quiet.as_ref().is_ok_and(|o| o.status.success() && o.stdout.is_empty()), quiet.map(|o| o.stdout.len()));

    // Started, left running, waited for.
    let started = Instant::now();
    let mut sleeper = Command::new("Wait").arg("1").spawn().expect("Wait");
    let running = sleeper.try_wait();
    let status = sleeper.wait();
    let took = started.elapsed();
    check(
        "spawn, try_wait, wait",
        matches!(running, Ok(None)) && status.as_ref().is_ok_and(|s| s.success()) && took >= Duration::from_millis(900),
        (running.map(|r| r.map(|s| s.code())), took),
    );

    // Asked to stop: Ctrl-C, which Wait looks for.
    let started = Instant::now();
    let mut long = Command::new("Wait").arg("30").stdout(Stdio::null()).spawn().expect("Wait");
    std::thread::sleep(Duration::from_millis(300));
    let killed = long.kill();
    let status = long.wait();
    let took = started.elapsed();
    check("kill: Ctrl-C", killed.is_ok() && status.is_ok() && took < Duration::from_secs(10), (status.map(|s| s.code()), took));

    // Its output into a file.
    let path = std::env::temp_dir().join("RustCommand.txt");
    let file = std::fs::File::create(&path).unwrap();
    let to_file = Command::new("Echo").arg("into a file").stdout(file).status();
    let in_file = std::fs::read_to_string(&path);
    let _ = std::fs::remove_file(&path);
    check("its output into a file", to_file.is_ok() && in_file.as_deref().ok() == Some("into a file\n"), in_file);

    let failed = FAILED.load(Ordering::Relaxed);
    println!("{}", if failed == 0 { "all held".to_owned() } else { format!("{failed} failed") });
    if failed != 0 {
        std::process::exit(10);
    }
}
