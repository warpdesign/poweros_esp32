// SPDX-License-Identifier: MIT
//! std::env on PowerOS: dos's variables. Each check prints a line, and the
//! program ends with RETURN_OK only if every one held.
//!
//! It sets, reads, lists and removes local variables, reads a global one
//! (ENV:) and hides it behind a local one of its name, hands its variables
//! to a thread and to a command, and leaves the shell's as they were:
//! `RustEnv` twice in a row finds nothing of the first run's, and a
//! `RUSTENV_SHELL` the shell had, which it changes, is the shell's again.

use std::env;
use std::process::Command;
use std::sync::atomic::{AtomicUsize, Ordering};

#[used]
#[unsafe(link_section = ".version")]
static VERSION: [u8; 34] = *b"\0$VER: RustEnv 1.0 (01.12.2026)\r\n\0";

static FAILED: AtomicUsize = AtomicUsize::new(0);

fn check(what: &str, ok: bool, detail: impl std::fmt::Debug) {
    println!("{} {what}: {detail:?}", if ok { "ok  " } else { "FAIL" });
    if !ok {
        FAILED.fetch_add(1, Ordering::Relaxed);
    }
}

fn shell(line: &str) {
    let mut words = line.split(' ');
    let command = words.next().unwrap();
    let _ = Command::new(command).args(words).status();
}

fn main() {
    // Nothing left of a run before.
    check("nothing of the last run", env::var("RUSTENV_LOCAL").is_err(), env::var("RUSTENV_LOCAL"));

    // A local variable.
    // SAFETY: the program's one thread, here.
    unsafe { env::set_var("RUSTENV_LOCAL", "a value with spaces") };
    check("set_var, var", env::var("RUSTENV_LOCAL").as_deref() == Ok("a value with spaces"), env::var("RUSTENV_LOCAL"));
    let listed = env::vars().find(|(k, _)| k == "RUSTENV_LOCAL");
    check("vars lists it", listed.as_ref().is_some_and(|(_, v)| v == "a value with spaces"), listed);
    let long = "x".repeat(1000);
    // SAFETY: as above.
    unsafe { env::set_var("RUSTENV_LONG", &long) };
    check("a long value", env::var("RUSTENV_LONG").is_ok_and(|v| v == long), env::var("RUSTENV_LONG").map(|v| v.len()));
    // SAFETY: as above.
    unsafe { env::remove_var("RUSTENV_LONG") };
    check("remove_var", env::var("RUSTENV_LONG").is_err(), env::var("RUSTENV_LONG").map(|v| v.len()));

    // A thread starts with the variables of the one that started it.
    let seen = std::thread::spawn(|| env::var("RUSTENV_LOCAL")).join().unwrap();
    check("a thread sees it", seen.as_deref() == Ok("a value with spaces"), seen);
    // And so does a command.
    let got = Command::new("Get").arg("RUSTENV_LOCAL").output();
    check(
        "a command sees it",
        got.as_ref().is_ok_and(|o| String::from_utf8_lossy(&o.stdout).trim_end() == "a value with spaces"),
        got.map(|o| String::from_utf8_lossy(&o.stdout).into_owned()),
    );

    // A global variable, in ENV:, behind a local one of its name.
    shell("Setenv RUSTENV_GLOBAL global");
    check("a global variable", env::var("RUSTENV_GLOBAL").as_deref() == Ok("global"), env::var("RUSTENV_GLOBAL"));
    check("vars lists it", env::vars().any(|(k, v)| k == "RUSTENV_GLOBAL" && v == "global"), ());
    // SAFETY: as above.
    unsafe { env::set_var("RUSTENV_GLOBAL", "local") };
    check("a local one hides it", env::var("RUSTENV_GLOBAL").as_deref() == Ok("local"), env::var("RUSTENV_GLOBAL"));
    // SAFETY: as above.
    unsafe { env::remove_var("RUSTENV_GLOBAL") };
    check("removed, it is gone", env::var("RUSTENV_GLOBAL").is_err() && !env::vars().any(|(k, _)| k == "RUSTENV_GLOBAL"), env::var("RUSTENV_GLOBAL"));
    shell("Unsetenv RUSTENV_GLOBAL");

    // The shell's own, changed here, is the shell's again after the end.
    if env::var("RUSTENV_SHELL").is_ok() {
        // SAFETY: as above.
        unsafe { env::set_var("RUSTENV_SHELL", "changed by RustEnv") };
        check("the shell's own, changed", env::var("RUSTENV_SHELL").as_deref() == Ok("changed by RustEnv"), env::var("RUSTENV_SHELL"));
    }

    let failed = FAILED.load(Ordering::Relaxed);
    println!("{}", if failed == 0 { "all held".to_owned() } else { format!("{failed} failed") });
    if failed != 0 {
        std::process::exit(10);
    }
}
