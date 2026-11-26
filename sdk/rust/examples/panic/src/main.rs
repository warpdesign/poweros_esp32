// SPDX-License-Identifier: MIT
//! A failed check in Rust - an index past the end of a slice - and the
//! Guru it becomes (poweros::rt): `AN_ProgramPanic`, the file and line of
//! the check and what failed, and the shell holding the task, as with a
//! Zig program's (sdk/docs/guides/programs.md, "When a check fails").
//!
//! `RustPanic <n>` reads the nth of three numbers; 3 and up is past the
//! end.

#![no_std]
#![no_main]

use core::fmt::Write;

use poweros::dos::{self, Dos};
use poweros::exec::Exec;

poweros::entry!(main);
poweros::version!("RustPanic", "1.0", "26.11.2026");

fn main(sys: &Exec, args: &[u8]) -> i32 {
    let Some(dos) = Dos::open(sys) else { return dos::RETURN_FAIL };
    let mut out = dos.output();
    let numbers = [10, 20, 30];
    let index = core::str::from_utf8(args).ok().and_then(|text| text.trim().parse::<usize>().ok()).unwrap_or(3);
    let _ = writeln!(out, "Reading number {} of {}...", index, numbers.len());
    let _ = writeln!(out, "It is {}", numbers[core::hint::black_box(index)]);
    dos::RETURN_OK
}
