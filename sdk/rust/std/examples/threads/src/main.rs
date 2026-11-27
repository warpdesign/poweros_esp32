// SPDX-License-Identifier: MIT
//! std's threads on PowerOS: each check prints a line, and the program
//! ends with RETURN_OK only if every one held.
//!
//! It starts threads and joins them, shares a counter behind a `Mutex`,
//! sends through a channel, waits on a `Condvar` (with a time limit too),
//! meets at a `Barrier`, reads behind an `RwLock`, starts once with
//! `OnceLock` and `LazyLock`, parks and unparks, borrows from the stack
//! with `thread::scope`, keeps `thread_local!`s whose destructors run as
//! a thread ends, names its threads, panics in one and gets the panic back
//! from its join, starts tasks with the `poweros` crate that use std as
//! threads do, and times work spread over every core against the same
//! work on one.
//!
//! With an argument it ends in other ways:
//!
//! - `RustThreads detach`: leaves a thread running when `main` returns,
//!   which the program's end stops;
//! - `RustThreads exit`: `std::process::exit(3)` with threads running;
//! - `RustThreads exit-busy`, `exit-join`, `exit-sleep`, `exit-read`: a
//!   thread's `exit` (4 to 7), with the main task computing, waiting in a
//!   join, asleep, or reading a line - the program ends once it has one;
//! - `RustThreads exit-task`: a `poweros` crate task's `exit` (8), the
//!   main task waiting for the task to end;
//! - `RustThreads panic`: a panic on main, which ends the program with
//!   101, as on other systems.

use std::cell::{Cell, RefCell};
use std::collections::HashSet;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::mpsc;
use std::sync::{Arc, Barrier, Condvar, LazyLock, Mutex, OnceLock, RwLock};
use std::thread;
use std::time::{Duration, Instant};

#[used]
#[unsafe(link_section = ".version")]
static VERSION: [u8; 38] = *b"\0$VER: RustThreads 1.0 (27.11.2026)\r\n\0";

/// How many checks failed.
static FAILED: AtomicUsize = AtomicUsize::new(0);

fn check(what: &str, ok: bool, detail: impl std::fmt::Display) {
    println!("{} {what}: {detail}", if ok { "ok  " } else { "FAIL" });
    if !ok {
        FAILED.fetch_add(1, Ordering::Relaxed);
    }
}

/// How many thread-local values have been dropped, in any thread.
static DROPPED: AtomicUsize = AtomicUsize::new(0);

struct Noisy(u32);

impl Drop for Noisy {
    fn drop(&mut self) {
        DROPPED.fetch_add(self.0 as usize, Ordering::SeqCst);
    }
}

thread_local! {
    static COUNT: Cell<u32> = const { Cell::new(0) };
    static NOISY: RefCell<Option<Noisy>> = const { RefCell::new(None) };
}

static CONFIG: OnceLock<String> = OnceLock::new();
static TABLE: LazyLock<Vec<u64>> = LazyLock::new(|| (0..64u64).map(|n| n * n).collect());

/// exec, as std has it, and dos.library opened, for the poweros crate.
fn poweros_libraries() -> (poweros::exec::Exec, poweros::dos::Dos) {
    let base = std::ptr::NonNull::new(std::os::poweros::exec_base().cast()).expect("exec's base");
    // SAFETY: exec's base, which std was handed.
    let exec = unsafe { poweros::exec::Exec::from_raw(base) };
    poweros::rt::set_exec(&exec);
    let dos = poweros::dos::Dos::open(&exec).expect("dos.library");
    (exec, dos)
}

/// Work for one core: a sum that takes a while.
#[inline(never)]
fn work(from: u64, to: u64) -> u64 {
    let mut sum = 0u64;
    for n in from..to {
        sum = sum.wrapping_add(n.wrapping_mul(n) ^ (n >> 3));
    }
    sum
}

fn main() {
    let arg = std::env::args().nth(1).unwrap_or_default();
    let cores = thread::available_parallelism().map(|n| n.get()).unwrap_or(1);
    println!("RustThreads: {cores} cores, main is {:?} {:?}", thread::current().id(), thread::current().name());

    // Spawn and join, with results.
    let handles: Vec<_> = (0..8u64).map(|n| thread::spawn(move || n * 10)).collect();
    let results: Vec<u64> = handles.into_iter().map(|h| h.join().unwrap()).collect();
    check("spawn and join 8 threads", results == [0, 10, 20, 30, 40, 50, 60, 70], format!("{results:?}"));

    // A counter behind a Mutex, from every core at once.
    let counter = Arc::new(Mutex::new(0u64));
    let handles: Vec<_> = (0..4)
        .map(|_| {
            let counter = Arc::clone(&counter);
            thread::spawn(move || {
                for _ in 0..10_000 {
                    *counter.lock().unwrap() += 1;
                }
            })
        })
        .collect();
    for h in handles {
        h.join().unwrap();
    }
    let total = *counter.lock().unwrap();
    check("Mutex counter, 4 threads x 10000", total == 40_000, total);

    // A channel: producers on other threads, the consumer here.
    let (tx, rx) = mpsc::channel();
    for id in 0..4u32 {
        let tx = tx.clone();
        thread::spawn(move || {
            for n in 0..100u32 {
                tx.send(id * 1000 + n).unwrap();
            }
        });
    }
    drop(tx);
    let got: Vec<u32> = rx.iter().collect();
    let distinct: HashSet<_> = got.iter().collect();
    check("mpsc, 4 producers x 100", got.len() == 400 && distinct.len() == 400, got.len());

    // A rendezvous channel, and a time limit that runs out.
    let (tx, rx) = mpsc::sync_channel::<u32>(0);
    let t = thread::spawn(move || tx.send(42).unwrap());
    check("sync_channel(0)", rx.recv() == Ok(42), "42");
    t.join().unwrap();
    let (_keep, rx) = mpsc::channel::<u32>();
    let started = Instant::now();
    let timed_out = rx.recv_timeout(Duration::from_millis(100)).is_err();
    let waited = started.elapsed();
    check("recv_timeout(100 ms)", timed_out && waited >= Duration::from_millis(100), format!("{waited:?}"));

    // Ping-pong: two threads hand a number back and forth, each waiting
    // for the other every time.
    let (to_other, from_main) = mpsc::sync_channel::<u32>(0);
    let (to_main, from_other) = mpsc::sync_channel::<u32>(0);
    let started = Instant::now();
    let echo = thread::spawn(move || {
        while let Ok(n) = from_main.recv() {
            to_main.send(n + 1).unwrap();
        }
    });
    let mut n = 0;
    for _ in 0..5_000 {
        to_other.send(n).unwrap();
        n = from_other.recv().unwrap();
    }
    drop(to_other);
    echo.join().unwrap();
    check("ping-pong, 5000 round trips", n == 5_000, format!("{:?}", started.elapsed()));

    // A Condvar: a flag set on another thread.
    let pair = Arc::new((Mutex::new(false), Condvar::new()));
    let other = Arc::clone(&pair);
    thread::spawn(move || {
        thread::sleep(Duration::from_millis(50));
        *other.0.lock().unwrap() = true;
        other.1.notify_one();
    });
    let (lock, cvar) = &*pair;
    let ready = cvar.wait_while(lock.lock().unwrap(), |ready| !*ready).unwrap();
    check("Condvar notify", *ready, "woken");
    drop(ready);
    let started = Instant::now();
    let (_guard, result) = cvar.wait_timeout(lock.lock().unwrap(), Duration::from_millis(80)).unwrap();
    check("Condvar wait_timeout(80 ms)", result.timed_out(), format!("{:?}", started.elapsed()));

    // A Barrier: every thread waits for the last.
    let barrier = Arc::new(Barrier::new(5));
    let passed = Arc::new(AtomicUsize::new(0));
    let handles: Vec<_> = (0..4)
        .map(|_| {
            let (barrier, passed) = (Arc::clone(&barrier), Arc::clone(&passed));
            thread::spawn(move || {
                barrier.wait();
                passed.fetch_add(1, Ordering::SeqCst);
            })
        })
        .collect();
    thread::sleep(Duration::from_millis(20));
    let before = passed.load(Ordering::SeqCst);
    barrier.wait();
    for h in handles {
        h.join().unwrap();
    }
    check("Barrier of 5", before == 0 && passed.load(Ordering::SeqCst) == 4, "all through together");

    // An RwLock: readers together, a writer alone.
    let data = Arc::new(RwLock::new(vec![1, 2, 3]));
    let readers: Vec<_> = (0..3)
        .map(|_| {
            let data = Arc::clone(&data);
            thread::spawn(move || data.read().unwrap().iter().sum::<i32>())
        })
        .collect();
    data.write().unwrap().push(4);
    let sums: Vec<i32> = readers.into_iter().map(|h| h.join().unwrap()).collect();
    check("RwLock", sums.iter().all(|&s| s == 6 || s == 10) && data.read().unwrap().len() == 4, format!("{sums:?}"));

    // Once only, whoever comes first.
    let handles: Vec<_> = (0..4)
        .map(|n| thread::spawn(move || CONFIG.get_or_init(|| format!("set by {n}")).clone()))
        .collect();
    let seen: HashSet<String> = handles.into_iter().map(|h| h.join().unwrap()).collect();
    let squares = thread::spawn(|| TABLE[12]).join().unwrap();
    check("OnceLock and LazyLock", seen.len() == 1 && squares == 144, CONFIG.get().unwrap());

    // Park and unpark.
    let flag = Arc::new(AtomicBool::new(false));
    let parked = {
        let flag = Arc::clone(&flag);
        thread::spawn(move || {
            while !flag.load(Ordering::Acquire) {
                thread::park();
            }
            true
        })
    };
    thread::sleep(Duration::from_millis(20));
    flag.store(true, Ordering::Release);
    parked.thread().unpark();
    check("park and unpark", parked.join().unwrap(), "unparked");
    let started = Instant::now();
    thread::park_timeout(Duration::from_millis(30));
    check("park_timeout(30 ms)", started.elapsed() >= Duration::from_millis(30), format!("{:?}", started.elapsed()));

    // Scoped threads borrow from here.
    let mut numbers = [1u64, 2, 3, 4, 5, 6, 7, 8];
    let (left, right) = numbers.split_at_mut(4);
    thread::scope(|s| {
        s.spawn(|| left.iter_mut().for_each(|n| *n *= 10));
        s.spawn(|| right.iter_mut().for_each(|n| *n *= 100));
    });
    check("thread::scope", numbers == [10, 20, 30, 40, 500, 600, 700, 800], format!("{numbers:?}"));

    // Thread-locals: one value each, and destructors at a thread's end.
    COUNT.with(|c| c.set(7));
    let others: Vec<u32> = (1..=3u32)
        .map(|n| {
            thread::spawn(move || {
                COUNT.with(|c| c.set(c.get() + n));
                NOISY.with(|v| *v.borrow_mut() = Some(Noisy(n)));
                COUNT.with(|c| c.get())
            })
        })
        .map(|h| h.join().unwrap())
        .collect();
    let dropped = DROPPED.load(Ordering::SeqCst);
    check("thread_local!, own values", others == [1, 2, 3] && COUNT.with(|c| c.get()) == 7, format!("{others:?}"));
    check("thread_local! destructors at the end", dropped == 6, dropped);

    // Names and ids.
    let named = thread::Builder::new()
        .name("Rust worker".into())
        .stack_size(256 * 1024)
        .spawn(|| (thread::current().name().map(str::to_owned), thread::current().id()))
        .unwrap();
    let (name, id) = named.join().unwrap();
    check("Builder name and stack", name.as_deref() == Some("Rust worker") && id != thread::current().id(), format!("{name:?}"));

    // A panic in a thread: its stack unwound - its locals dropped, the
    // Mutex it held poisoned - and its join an Err with the message. The
    // panic's own lines are kept quiet here.
    let default_hook = std::panic::take_hook();
    std::panic::set_hook(Box::new(|_| {}));
    let shared = Arc::new(Mutex::new(0u32));
    let held = Arc::clone(&shared);
    let before = DROPPED.load(Ordering::SeqCst);
    let joined = thread::Builder::new()
        .name("Rust panics".into())
        .spawn(move || {
            let _guard = held.lock().unwrap();
            let _noisy = Noisy(100);
            panic!("a panic in a thread, on purpose");
        })
        .unwrap()
        .join();
    let message = joined.as_ref().err().and_then(|payload| payload.downcast_ref::<&str>()).copied();
    check("a panic in a thread: its join an Err", message == Some("a panic in a thread, on purpose"), format!("{message:?}"));
    let unwound = DROPPED.load(Ordering::SeqCst) - before;
    check("... its locals dropped, its Mutex poisoned", unwound == 100 && shared.lock().is_err(), unwound);
    let caught = std::panic::catch_unwind(|| -> u32 { panic!("caught on main") });
    check("catch_unwind on main", caught.is_err(), "caught");
    std::panic::set_hook(default_hook);

    // Tasks std did not start - the poweros crate's - using std as a
    // thread does: println!, thread::current, a thread-local of their own,
    // a Mutex. Twice, so that the first ones' blocks are freed once they
    // have gone.
    let (_exec, dos) = poweros_libraries();
    let seen = Arc::new(Mutex::new(Vec::new()));
    for round in 0..2u32 {
        let tasks: Vec<_> = (1..=3u32)
            .map(|n| {
                let seen = Arc::clone(&seen);
                poweros::task::spawn(&dos, move || {
                    COUNT.with(|c| c.set(c.get() + n));
                    if n == 1 && round == 0 {
                        println!("     (a poweros task, {:?})", thread::current().id());
                    }
                    seen.lock().unwrap().push((COUNT.with(|c| c.get()), thread::current().id()));
                    n
                })
                .unwrap()
            })
            .collect();
        let _ = tasks.into_iter().map(|task| task.join()).sum::<u32>();
    }
    let seen = seen.lock().unwrap();
    let ids: HashSet<_> = seen.iter().map(|&(_, id)| id).collect();
    let counts: Vec<u32> = seen.iter().map(|&(count, _)| count).collect();
    check(
        "poweros tasks with std",
        ids.len() == 6 && !ids.contains(&thread::current().id()) && counts.iter().all(|&c| (1..=3).contains(&c)),
        format!("{} ids, {counts:?}", ids.len()),
    );

    // The same work on one core, then over every core.
    // black_box keeps the compiler from moving the sums past the clock.
    let n = std::hint::black_box(8_000_000u64);
    let started = Instant::now();
    let one = std::hint::black_box(work(0, n));
    let alone = started.elapsed();
    let started = Instant::now();
    let parts = cores as u64;
    let all: u64 = thread::scope(|s| {
        let handles: Vec<_> = (0..parts).map(|p| s.spawn(move || work(n * p / parts, n * (p + 1) / parts))).collect();
        handles.into_iter().map(|h| h.join().unwrap()).fold(0u64, u64::wrapping_add)
    });
    let all = std::hint::black_box(all);
    let spread = started.elapsed();
    let speedup = alone.as_secs_f64() / spread.as_secs_f64();
    check(
        "the same sum over every core",
        one == all && (cores == 1 || speedup > 1.5),
        format!("{alone:?} on one, {spread:?} on {cores}: {speedup:.1}x"),
    );

    match arg.as_str() {
        "detach" => {
            thread::Builder::new()
                .name("Rust forever".into())
                .spawn(|| loop {
                    thread::sleep(Duration::from_millis(10));
                })
                .unwrap();
            println!("leaving a thread running");
        }
        "exit" => {
            thread::spawn(|| loop {
                std::hint::spin_loop();
            });
            println!("exit 3, with a thread spinning");
            std::process::exit(3);
        }
        // A thread's exit, with the main task in its own code, waiting in
        // a join, asleep, or reading the console - which it finishes first.
        "exit-busy" | "exit-join" | "exit-sleep" | "exit-read" => {
            let started = Instant::now();
            let code = match arg.as_str() {
                "exit-busy" => 4,
                "exit-join" => 5,
                "exit-sleep" => 6,
                _ => 7,
            };
            thread::spawn(move || {
                thread::sleep(Duration::from_millis(50));
                println!("a thread exits with {code}, {:?} in", started.elapsed());
                std::process::exit(code);
            });
            match arg.as_str() {
                "exit-busy" => loop {
                    std::hint::black_box(work(0, 1000));
                },
                "exit-join" => {
                    let _ = thread::spawn(|| loop {
                        thread::park();
                    })
                    .join();
                }
                "exit-sleep" => thread::sleep(Duration::from_secs(10)),
                _ => {
                    let mut line = String::new();
                    let _ = std::io::stdin().read_line(&mut line);
                    loop {
                        std::hint::black_box(work(0, 1000));
                    }
                }
            }
            println!("FAIL the main task went on");
        }
        // A poweros task's exit, the main task waiting for it to end.
        "exit-task" => {
            let (_exec, dos) = poweros_libraries();
            let task = poweros::task::spawn(&dos, || {
                thread::sleep(Duration::from_millis(50));
                std::process::exit(8);
            })
            .unwrap();
            task.join();
            println!("FAIL the main task went on");
        }
        "panic" => {
            println!("a panic on main: the program's return code is 101");
            panic!("asked to panic, on main");
        }
        _ => {}
    }

    let failed = FAILED.load(Ordering::Relaxed);
    println!("{}", if failed == 0 { "all held".to_owned() } else { format!("{failed} failed") });
    if failed != 0 {
        std::process::exit(10);
    }
}
