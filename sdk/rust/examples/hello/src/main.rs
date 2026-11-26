// SPDX-License-Identifier: MIT
//! Hello, world - in the shell: the Zig guide's first program
//! (sdk/docs/guides/programs.md), in Rust. It opens dos.library, writes
//! to the program's output and says what it was given.

#![no_std]
#![no_main]

use core::fmt::Write;

use poweros::dos::{self, Dos};
use poweros::exec::Exec;

poweros::entry!(main);
poweros::version!("Hello", "1.0", "26.11.2026");

fn main(sys: &Exec, args: &[u8]) -> i32 {
    let Some(dos) = Dos::open(sys) else { return dos::RETURN_FAIL };
    let mut out = dos.output();
    let _ = writeln!(out, "Hello, world, from Rust!");

    // The rest of the command line, as the shell gave it, its newline
    // left off.
    let args = args.strip_suffix(b"\n").unwrap_or(args);
    match core::str::from_utf8(args) {
        Ok(text) if !text.trim().is_empty() => {
            let _ = writeln!(out, "Arguments: {}", text.trim());
        }
        Ok(_) => {}
        Err(_) => {
            let _ = writeln!(out, "Arguments: {} bytes, not UTF-8", args.len());
        }
    }
    dos::RETURN_OK
}
