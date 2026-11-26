//! [`sys`] is the whole of the system's API, generated from the SDK's
//! own types and interfaces: every structure, constant and library call,
//! raw. Over it sit safe wrappers for what a program uses most ([`exec`],
//! [`dos`]), the entry and the panic handler ([`rt`]), and the heap
//! ([`heap`]), which gives a program `alloc`'s `Box`, `Vec`, `String` and
//! `format!`.

// SPDX-License-Identifier: MIT
//! PowerOS's API for programs written in Rust.
//!
//! A program is a function `_program_entry` that gets exec's base, as a
//! Zig program is (sdk/docs/guides/programs.md); [`entry!`] makes it from
//! a `main` of the program's own. The libraries are opened by name and
//! called through their jump tables ([`library`]), each call a plain C
//! call with the library's base as its first argument.
//!
//! ```ignore
//! #![no_std]
//! #![no_main]
//!
//! use core::fmt::Write;
//! use poweros::{dos::{self, Dos}, exec::Exec};
//!
//! poweros::entry!(main);
//! poweros::version!("Hello", "1.0", "26.11.2026");
//!
//! fn main(sys: &Exec, _args: &[u8]) -> i32 {
//!     let Some(dos) = Dos::open(sys) else { return dos::RETURN_FAIL };
//!     let _ = writeln!(dos.output(), "Hello, world!");
//!     dos::RETURN_OK
//! }
//! ```
//!
//! What is here so far is the start: exec's libraries, memory and
//! alerts, dos's output, the entry, the panic handler and the heap
//! ([`heap`]), which gives a program `alloc`'s `Box`, `Vec`, `String` and
//! `format!`. The rest of the API is to be
//! made from the same .fd files the Zig SDK's interfaces are
//! (sdk/fd/*.fd).

#![no_std]

pub mod dos;
pub mod exec;
pub mod heap;
pub mod library;
pub mod rt;

/// The whole of the system's API as the SDK has it, generated from the
/// SDK's own types and interfaces (sdk/tools/rustgen): every structure,
/// constant and library call, by the Zig SDK's names and paths -
/// `sys::dos::FileHandle`, `sys::interface::dos::DosBase::Open`. Raw:
/// pointers, and `unsafe` calls.
#[allow(
    non_camel_case_types,
    non_snake_case,
    non_upper_case_globals,
    dead_code,
    unused_imports,
    clippy::all
)]
pub mod sys;
