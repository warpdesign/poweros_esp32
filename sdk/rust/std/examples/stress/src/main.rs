// SPDX-License-Identifier: MIT
//! One kind of what RustThreads does, over and over, a line for each
//! round: when a machine stops while RustThreads runs, this says which
//! kind of work stops it, and after how much of it.
//!
//!   RustStress <kind> [rounds]
//!
//! Without rounds it goes on until it is stopped (Ctrl-C between two
//! rounds). The kinds, each with every core busy:
//!
//! - `spawn`: threads started and joined, 8 a round - exec's tasks made
//!   and ended;
//! - `tasks`: the same with the `poweros` crate's tasks, not std's;
//! - `mutex`: 4 threads taking one `Mutex` 2000 times each - futex waits
//!   and wakes, `WaitForAny` and `SignalWaitable`;
//! - `condvar`: two threads handing a turn back and forth 500 times;
//! - `sleep`: 4 threads sleeping 1 ms 20 times each - `WaitForAny`'s time
//!   limits, the tick;
//! - `park`: 4 threads parked with a time limit of 1 ms, and unparked;
//! - `print`: 4 threads printing 10 lines each - the console;
//! - `alloc`: 4 threads allocating and freeing 500 blocks each - the
//!   memory pool's semaphore;
//! - `panic`: a thread that panics, joined - the unwinder;
//! - `spin`: sums on every core, nothing asked of the system - the
//!   scheduler and the timer alone;
//! - `all`: each of the above in turn, a round each.

use std::io::Write;
use std::sync::{Arc, Condvar, Mutex};
use std::thread;
use std::time::{Duration, Instant};

#[used]
#[unsafe(link_section = ".version")]
static VERSION: [u8; 37] = *b"\0$VER: RustStress 1.1 (07.12.2026)\r\n\0";

const KINDS: [&str; 10] = ["spawn", "tasks", "mutex", "condvar", "sleep", "park", "print", "alloc", "panic", "spin"];

fn main() {
    let mut args = std::env::args().skip(1);
    let kind = args.next().unwrap_or_default();
    let rounds: u64 = args.next().and_then(|n| n.parse().ok()).unwrap_or(0);
    if kind != "all" && !KINDS.contains(&kind.as_str()) {
        eprintln!("RustStress <kind> [rounds]: kind is one of {} or all", KINDS.join(", "));
        std::process::exit(10);
    }
    let cores = thread::available_parallelism().map(|n| n.get()).unwrap_or(1);
    println!("RustStress {kind}: {cores} cores, {}", if rounds == 0 { "until stopped".to_owned() } else { format!("{rounds} rounds") });
    // A thread's panic is expected here: its message kept quiet.
    std::panic::set_hook(Box::new(|_| {}));
    let dos = poweros_dos();
    let started = Instant::now();
    let mut round = 0u64;
    while rounds == 0 || round < rounds {
        // Ctrl-C, typed in its console or sent by Break: asked for
        // between two rounds, so a round is never cut short.
        // SAFETY: dos.library open, CheckSignal of this task's own.
        if unsafe { dos.sys().CheckSignal(poweros::sys::libs::exec::SIGBREAKF_CTRL_C) } != 0 {
            println!("***Break");
            break;
        }
        let this = if kind == "all" { KINDS[(round % KINDS.len() as u64) as usize] } else { kind.as_str() };
        // Said before the round, so that a round that never ends is named.
        print!("{this} {round} at {:.1} s ... ", started.elapsed().as_secs_f64());
        let _ = std::io::stdout().flush();
        let took = Instant::now();
        run(this, cores, &dos);
        println!("{:?}", took.elapsed());
        round += 1;
    }
    println!("RustStress {kind}: {round} rounds in {:.1} s", started.elapsed().as_secs_f64());
}

fn run(kind: &str, cores: usize, dos: &poweros::dos::Dos) {
    match kind {
        "spawn" => {
            let handles: Vec<_> = (0..8u64).map(|n| thread::spawn(move || n * 2)).collect();
            let sum: u64 = handles.into_iter().map(|h| h.join().unwrap()).sum();
            assert_eq!(sum, 56);
        }
        "tasks" => {
            let tasks: Vec<_> = (0..8u32).map(|n| poweros::task::spawn(dos, move || n * 2).unwrap()).collect();
            let sum: u32 = tasks.into_iter().map(|t| t.join()).sum();
            assert_eq!(sum, 56);
        }
        "mutex" => {
            let counter = Arc::new(Mutex::new(0u64));
            let handles: Vec<_> = (0..4)
                .map(|_| {
                    let counter = Arc::clone(&counter);
                    thread::spawn(move || {
                        for _ in 0..2000 {
                            *counter.lock().unwrap() += 1;
                        }
                    })
                })
                .collect();
            handles.into_iter().for_each(|h| h.join().unwrap());
            assert_eq!(*counter.lock().unwrap(), 8000);
        }
        "condvar" => {
            let turn = Arc::new((Mutex::new(0u32), Condvar::new()));
            let other = Arc::clone(&turn);
            let handle = thread::spawn(move || {
                let (lock, cvar) = &*other;
                for n in 0..500u32 {
                    let mut at = cvar.wait_while(lock.lock().unwrap(), |at| *at != 2 * n + 1).unwrap();
                    *at += 1;
                    cvar.notify_one();
                }
            });
            let (lock, cvar) = &*turn;
            for n in 0..500u32 {
                let mut at = cvar.wait_while(lock.lock().unwrap(), |at| *at != 2 * n).unwrap();
                *at += 1;
                cvar.notify_one();
            }
            handle.join().unwrap();
        }
        "sleep" => {
            let handles: Vec<_> = (0..4)
                .map(|_| {
                    thread::spawn(|| {
                        for _ in 0..20 {
                            thread::sleep(Duration::from_millis(1));
                        }
                    })
                })
                .collect();
            handles.into_iter().for_each(|h| h.join().unwrap());
        }
        "park" => {
            let handles: Vec<_> = (0..4)
                .map(|_| {
                    thread::spawn(|| {
                        for _ in 0..20 {
                            thread::park_timeout(Duration::from_millis(1));
                        }
                    })
                })
                .collect();
            for _ in 0..20 {
                for h in &handles {
                    h.thread().unpark();
                }
                thread::sleep(Duration::from_micros(500));
            }
            handles.into_iter().for_each(|h| h.join().unwrap());
        }
        "print" => {
            let handles: Vec<_> = (0..4)
                .map(|t| {
                    thread::spawn(move || {
                        for n in 0..10 {
                            println!("  thread {t} line {n}");
                        }
                    })
                })
                .collect();
            handles.into_iter().for_each(|h| h.join().unwrap());
        }
        "alloc" => {
            let handles: Vec<_> = (0..4usize)
                .map(|t| {
                    thread::spawn(move || {
                        let mut kept = Vec::new();
                        for n in 0..500usize {
                            kept.push(vec![t as u8; 16 + (n * 37) % 4000]);
                            if n % 3 == 0 {
                                kept.swap_remove(n % kept.len());
                            }
                        }
                        kept.len()
                    })
                })
                .collect();
            handles.into_iter().for_each(|h| {
                h.join().unwrap();
            });
        }
        "panic" => {
            let joined = thread::spawn(|| panic!("on purpose")).join();
            assert!(joined.is_err());
        }
        "spin" => {
            thread::scope(|s| {
                for c in 0..cores as u64 {
                    s.spawn(move || std::hint::black_box(work(c, 30_000_000)));
                }
            });
        }
        _ => unreachable!(),
    }
}

/// Work for one core: a sum that takes a while.
#[inline(never)]
fn work(from: u64, count: u64) -> u64 {
    let mut sum = 0u64;
    for n in from..from + count {
        sum = sum.wrapping_add(n.wrapping_mul(n) ^ (n >> 3));
    }
    sum
}

/// dos.library opened through the `poweros` crate, for its tasks.
fn poweros_dos() -> poweros::dos::Dos {
    let base = std::ptr::NonNull::new(std::os::poweros::exec_base().cast()).expect("exec's base");
    // SAFETY: exec's base, which std was handed.
    let exec = unsafe { poweros::exec::Exec::from_raw(base) };
    poweros::rt::set_exec(&exec);
    poweros::dos::Dos::open(&exec).expect("dos.library")
}
