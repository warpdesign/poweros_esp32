// SPDX-License-Identifier: MIT
//! Tasks on every core (`poweros::task`), and a `Mutex` between them
//! (`poweros::sync`).
//!
//! - A sum split across eight tasks, which run wherever a core is free:
//!   each answers its part and the core it ran on, and the parts add up
//!   to the sum worked out in one go.
//! - Four tasks counting into one `Mutex<u64>` 10000 times each: 40000,
//!   none lost.
//! - One task kept to each core (`Builder::core`), each saying it ran
//!   there.
//! - `try_lock` while another task holds the lock: None.
//! - Each task writing to the program's output through a dos.library of
//!   its own.
//!
//! It says what each step found and returns `RETURN_ERROR` if any was
//! wrong.

#![no_std]
#![no_main]

extern crate alloc;

use alloc::sync::Arc;
use alloc::vec::Vec;
use core::fmt::Write;

use poweros::dos::{self, Dos, Output};
use poweros::exec::Exec;
use poweros::sync::Mutex;
use poweros::task::{self, Builder};

poweros::entry!(main);
poweros::version!("RustTasks", "1.0", "26.11.2026");

/// The sum each part adds to: n * n, wrapping, for n in `range`.
fn sum(range: core::ops::Range<u64>) -> u64 {
    range.fold(0u64, |acc, n| acc.wrapping_add(n.wrapping_mul(n) ^ (n >> 3)))
}

fn check(out: &mut Output, what: &str, good: bool) -> usize {
    let _ = writeln!(out, "{}: {}", what, if good { "right" } else { "WRONG" });
    usize::from(!good)
}

fn main(sys: &Exec, _args: &[u8]) -> i32 {
    let Some(dos) = Dos::open(sys) else { return dos::RETURN_FAIL };
    let mut out = dos.output();
    match run(sys, &dos, &mut out) {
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

fn run(sys: &Exec, dos: &Dos, out: &mut Output) -> poweros::fs::Result<usize> {
    let mut wrong = 0;
    let cores = task::core_count();
    let _ = writeln!(out, "{} cores; this task is on core {}", cores, task::current_core());

    // A sum in eight parts.
    const TOTAL: u64 = 4_000_000;
    const PARTS: u64 = 8;
    let handles: Vec<_> = (0..PARTS)
        .map(|part| {
            let range = part * TOTAL / PARTS..(part + 1) * TOTAL / PARTS;
            Builder::new().name(c"RustTasks sum").spawn(dos, move || (sum(range), task::current_core()))
        })
        .collect::<Result<_, _>>()?;
    let mut total = 0u64;
    let mut seen = [false; 4];
    for (part, handle) in handles.into_iter().enumerate() {
        let (value, core) = handle.join();
        let _ = writeln!(out, "  part {} on core {}", part, core);
        total = total.wrapping_add(value);
        if let Some(slot) = seen.get_mut(core as usize) {
            *slot = true;
        }
    }
    let used = seen.iter().filter(|&&s| s).count();
    wrong += check(out, "eight parts add up to the whole", total == sum(0..TOTAL));
    let _ = writeln!(out, "  the parts ran on {} of the {} cores", used, cores);

    // One counter, four tasks.
    let counter = Arc::new(Mutex::new(0u64));
    let handles: Vec<_> = (0..4)
        .map(|_| {
            let counter = counter.clone();
            task::spawn(dos, move || {
                for _ in 0..10_000 {
                    *counter.lock() += 1;
                }
            })
        })
        .collect::<Result<_, _>>()?;
    for handle in handles {
        handle.join();
    }
    let counted = *counter.lock();
    wrong += check(out, "four tasks counted 40000 under the Mutex", counted == 40_000);

    // A task on each core.
    let mut pinned = true;
    for core in 0..cores {
        let ran = Builder::new().name(c"RustTasks pinned").core(core).spawn(dos, task::current_core)?.join();
        let _ = writeln!(out, "  kept to core {}: ran on {}", core, ran);
        pinned &= ran == core;
    }
    wrong += check(out, "each pinned task ran on its core", pinned);

    // try_lock while another task holds the lock.
    let lock = Arc::new(Mutex::new(()));
    let held = lock.clone();
    let guard = lock.lock();
    let tried = task::spawn(dos, move || held.try_lock().is_none())?.join();
    drop(guard);
    wrong += check(out, "try_lock while another task holds it is None", tried);
    wrong += check(out, "and it is free again after", lock.try_lock().is_some());

    // Output from tasks, each through its own dos.library.
    let exec = *sys;
    let handles: Vec<_> = (0..3)
        .map(|n| {
            task::spawn(dos, move || {
                let Some(dos) = Dos::open(&exec) else { return false };
                writeln!(dos.output(), "  hello from task {}", n).is_ok()
            })
        })
        .collect::<Result<_, _>>()?;
    let wrote = handles.into_iter().all(|h| h.join());
    wrong += check(out, "three tasks wrote to the output", wrote);
    Ok(wrong)
}
