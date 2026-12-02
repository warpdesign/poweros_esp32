// SPDX-License-Identifier: MIT
//! crates.io's crates on PowerOS, as they are: each check uses one and
//! prints a line, and the program ends with RETURN_OK only if every one
//! held. A check a crate cannot make on PowerOS yet prints `n/a`: the
//! crate, not std, is missing it.
//!
//! regex, serde and serde_json, clap, anyhow, walkdir, rand (getrandom's
//! custom backend, which std answers), sha2, flate2, chrono, rayon,
//! crossbeam-channel, tiny_http, log and env_logger, tempfile, itertools,
//! tokio (its runtimes, timers, tasks and channels), uuid, toml and
//! parking_lot (its locks contended, and whether its waiting threads
//! sleep).
//!
//! `RustCrates --only <name>` runs one check; `--list` names them;
//! `--get <url>` fetches a page with ureq (plain HTTP: the host of QEMU's
//! user network, `http://10.0.2.2:8000/`).

use std::io::{Read, Seek, Write};
use std::net::TcpStream;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::time::{Duration, Instant};

use anyhow::Context;
use clap::Parser;
use itertools::Itertools;
use rand::Rng;
use rand::seq::SliceRandom;
use rayon::prelude::*;
use serde::{Deserialize, Serialize};
use sha2::Digest;

#[used]
#[unsafe(link_section = ".version")]
static VERSION: [u8; 37] = *b"\0$VER: RustCrates 1.0 (01.12.2026)\r\n\0";

static FAILED: AtomicUsize = AtomicUsize::new(0);

fn check(what: &str, ok: bool, detail: impl std::fmt::Debug) {
    println!("{} {what}: {detail:?}", if ok { "ok  " } else { "FAIL" });
    if !ok {
        FAILED.fetch_add(1, Ordering::Relaxed);
    }
}

/// What the program takes: clap's own test, too.
#[derive(Parser, Debug)]
#[command(name = "RustCrates", version, about = "crates.io's crates on PowerOS")]
struct Args {
    /// Only this check.
    #[arg(long)]
    only: Option<String>,
    /// The checks' names.
    #[arg(long)]
    list: bool,
    /// A page fetched with ureq instead, and its first line printed.
    #[arg(long)]
    get: Option<String>,
}

fn regex() {
    let date = regex::Regex::new(r"(?<y>\d{4})-(?<m>\d{2})-(?<d>\d{2})").unwrap();
    let found = date.captures("released on 2026-12-01, at last").map(|c| (c["y"].to_owned(), c["m"].to_owned(), c["d"].to_owned()));
    check("regex: named captures", found == Some(("2026".into(), "12".into(), "01".into())), &found);
    let words = regex::Regex::new(r"\b\w+\b").unwrap().find_iter("Ünïcode wörds here").count();
    check("regex: Unicode words", words == 3, words);
}

#[derive(Serialize, Deserialize, Debug, PartialEq)]
struct Machine {
    name: String,
    cores: u32,
    boards: Vec<String>,
    clock: Option<f64>,
}

fn serde() {
    let machine = Machine { name: "PowerOS".into(), cores: 4, boards: vec!["rpi4b".into(), "virt64".into()], clock: Some(1.8) };
    let text = serde_json::to_string(&machine).unwrap();
    let back: Result<Machine, _> = serde_json::from_str(&text);
    check("serde_json: a struct there and back", back.as_ref().is_ok_and(|b| *b == machine), &text);
    let value: serde_json::Value = serde_json::from_str(r#"{"a":[1,2,{"b":null}],"c":"é"}"#).unwrap();
    check("serde_json: a Value", value["a"][2]["b"].is_null() && value["c"] == "é", &value);
}

fn clap() {
    let parsed = Args::try_parse_from(["RustCrates", "--only", "regex"]);
    check("clap: derive", parsed.as_ref().is_ok_and(|a| a.only.as_deref() == Some("regex")), &parsed);
    let wrong = Args::try_parse_from(["RustCrates", "--nope"]);
    check("clap: an unknown flag refused", wrong.is_err(), wrong.err().map(|e| e.kind()));
}

fn anyhow() {
    let failed = std::fs::read("NOSUCHVOLUME:file").context("reading the settings");
    let said = failed.as_ref().map_err(|e| format!("{e:#}"));
    check(
        "anyhow: context on a dos error",
        said.as_ref().is_err_and(|s| s.starts_with("reading the settings: ")),
        &said,
    );
}

fn files() {
    let dir = tempfile::tempdir();
    check("tempfile: a drawer", dir.is_ok(), dir.as_ref().map(|d| d.path().to_owned()));
    let Ok(dir) = dir else { return };
    for sub in ["a", "a/b", "c"] {
        std::fs::create_dir_all(dir.path().join(sub)).unwrap();
        std::fs::write(dir.path().join(sub).join("f.json"), b"{}").unwrap();
    }
    let walked: Vec<_> = walkdir::WalkDir::new(dir.path()).into_iter().filter_map(Result::ok).filter(|e| e.file_type().is_file()).collect();
    check("walkdir: every file", walked.len() == 3, walked.iter().map(|e| e.path().to_owned()).collect::<Vec<_>>());

    // tempfile's named files are its unix.rs or windows.rs; other systems
    // get a stub (file/imp/other.rs) that refuses them.
    let named = tempfile::NamedTempFile::new_in(dir.path());
    let named = match named {
        Err(e) if e.to_string().contains("operation not supported on this platform") => {
            println!("n/a  tempfile: a named file: the crate has no backend for PowerOS");
            None
        }
        named => {
            check("tempfile: a named file", named.is_ok(), named.as_ref().map(|n| n.path().to_owned()));
            named.ok()
        }
    };
    if let Some(mut named) = named {
        serde_json::to_writer_pretty(&mut named, &vec![1, 2, 3]).unwrap();
        // Read back through its own handle: dos opens a file being made
        // to nobody else.
        named.flush().unwrap();
        named.seek(std::io::SeekFrom::Start(0)).unwrap();
        let back: Result<Vec<u32>, _> = serde_json::from_reader(&mut named);
        check("tempfile: a named file, JSON in it", back.as_ref().is_ok_and(|v| *v == [1, 2, 3]), &back);
        named_files(dir.path(), named);
    }
    let path = dir.path().to_owned();
    drop(dir);
    check("tempfile: the drawer gone with it", !path.exists(), &path);
}

/// What a tempfile with a backend for PowerOS (std::fs's) does: dos opens
/// a file being made to nobody else, deletes and renames no open file, and
/// has no hard links.
fn named_files(dir: &std::path::Path, named: tempfile::NamedTempFile) {
    let at = named.path().to_owned();
    drop(named);
    check("tempfile: a named file, deleted when dropped", !at.exists(), &at);
    let kept = tempfile::NamedTempFile::new_in(dir).unwrap();
    let to = dir.join("kept.txt");
    let persisted = kept.into_temp_path().persist(&to);
    check("tempfile: a TempPath persisted", persisted.is_ok() && to.exists(), persisted.map_err(|e| e.error.to_string()));
    let open = tempfile::NamedTempFile::new_in(dir).unwrap();
    let busy = open.persist(dir.join("busy.txt"));
    check("tempfile: persist while open, refused by dos", busy.is_err(), busy.as_ref().err().map(|e| e.error.to_string()));
    drop(busy); // the error holds the file
    let noclobber = tempfile::NamedTempFile::new_in(dir).unwrap().into_temp_path().persist_noclobber(dir.join("nc.txt"));
    check("tempfile: persist_noclobber, no hard links", noclobber.is_err(), noclobber.err().map(|e| e.error.to_string()));
    let unnamed = tempfile::tempfile();
    check("tempfile: tempfile(), refused", unnamed.is_err(), unnamed.as_ref().err().map(|e| e.to_string()));
    let reopened = tempfile::NamedTempFile::new_in(dir).unwrap().reopen();
    check("tempfile: reopen, refused", reopened.is_err(), reopened.err().map(|e| e.to_string()));
    let leftovers: Vec<_> = std::fs::read_dir(dir).unwrap().filter_map(Result::ok).filter(|e| e.path().is_file()).map(|e| e.file_name()).collect();
    check("tempfile: nothing left but what was kept", leftovers == [std::ffi::OsString::from("kept.txt")], &leftovers);
}

fn rand() {
    let mut rng = rand::rng();
    let a: u64 = rng.random();
    let b: u64 = rng.random();
    let mut cards: Vec<u32> = (0..52).collect();
    cards.shuffle(&mut rng);
    let sorted = cards.iter().copied().sorted().collect::<Vec<_>>();
    check("rand: numbers, a shuffle", a != b && cards != sorted && sorted == (0..52).collect::<Vec<_>>(), (a, b));
    let mut bytes = [0u8; 16];
    let got = getrandom::fill(&mut bytes);
    check("getrandom: std's bytes", got.is_ok() && bytes != [0; 16], bytes);
}

fn digests() {
    let hash = hex(&sha2::Sha256::digest(b"abc"));
    check("sha2: SHA-256 of abc", hash == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad", &hash);
    let data: Vec<u8> = (0..200_000u32).map(|i| (i % 97) as u8).collect();
    let mut gz = flate2::write::GzEncoder::new(Vec::new(), flate2::Compression::default());
    gz.write_all(&data).unwrap();
    let packed = gz.finish().unwrap();
    let mut unpacked = Vec::new();
    flate2::read::GzDecoder::new(&packed[..]).read_to_end(&mut unpacked).unwrap();
    check("flate2: gzip there and back", unpacked == data && packed.len() < data.len() / 10, (data.len(), packed.len()));
}

fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}

fn time() {
    // The machine's clock, whatever it says - virt64's is never set, and
    // starts at dos's epoch, 1978.
    let now = chrono::Utc::now();
    let std_now = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_secs() as i64;
    check("chrono: Utc::now, as std has it", (now.timestamp() - std_now).abs() < 2, now.to_rfc3339());
    let parsed = chrono::DateTime::parse_from_rfc3339("2026-12-01T18:30:00+01:00").map(|d| d.with_timezone(&chrono::Utc).to_rfc3339());
    check("chrono: a date parsed", parsed.as_deref() == Ok("2026-12-01T17:30:00+00:00"), &parsed);
    let local = chrono::Local::now();
    check("chrono: Local::now", (local.timestamp() - now.timestamp()).abs() < 5, local.to_rfc3339());
}

fn threads() {
    let sum: u64 = (1..=1_000_000u64).into_par_iter().map(|n| n * 2).sum();
    check("rayon: a parallel sum", sum == 1_000_001_000_000, (sum, rayon::current_num_threads()));
    let mut sorted: Vec<u32> = (0..100_000).rev().collect();
    sorted.par_sort();
    check("rayon: a parallel sort", sorted.windows(2).all(|w| w[0] <= w[1]), sorted.len());

    let (tx, rx) = crossbeam_channel::bounded::<u32>(4);
    let (done_tx, done_rx) = crossbeam_channel::unbounded::<&str>();
    let producers: Vec<_> = (0..3)
        .map(|n| {
            let tx = tx.clone();
            std::thread::spawn(move || (0..100).for_each(|i| tx.send(n * 1000 + i).unwrap()))
        })
        .collect();
    drop(tx);
    std::thread::spawn(move || {
        std::thread::sleep(Duration::from_millis(20));
        let _ = done_tx.send("timer");
    });
    let mut got = 0;
    let mut timer = false;
    loop {
        crossbeam_channel::select! {
            recv(rx) -> n => match n { Ok(_) => got += 1, Err(_) => break },
            recv(done_rx) -> _ => timer = true,
        }
    }
    producers.into_iter().for_each(|p| p.join().unwrap());
    check("crossbeam-channel: bounded, select!", got == 300, (got, timer));
}

fn http() {
    let server = tiny_http::Server::http("127.0.0.1:0").unwrap();
    let at = server.server_addr().to_ip().unwrap();
    let serving = std::thread::spawn(move || {
        for _ in 0..2 {
            let Ok(request) = server.recv() else { break };
            let body = format!("{} {}", request.method(), request.url());
            let _ = request.respond(tiny_http::Response::from_string(body));
        }
    });
    let mut answers = Vec::new();
    for path in ["/", "/hello?x=1"] {
        let mut stream = TcpStream::connect(at).unwrap();
        write!(stream, "GET {path} HTTP/1.1\r\nHost: poweros\r\nConnection: close\r\n\r\n").unwrap();
        let mut answer = String::new();
        let _ = stream.read_to_string(&mut answer);
        answers.push(answer);
    }
    serving.join().unwrap();
    check(
        "tiny_http: two requests served",
        answers[0].starts_with("HTTP/1.1 200") && answers[1].ends_with("GET /hello?x=1"),
        answers.iter().map(|a| a.lines().next().unwrap_or("").to_owned()).collect::<Vec<_>>(),
    );
}

fn logging() {
    let set = env_logger::Builder::new().filter_level(log::LevelFilter::Info).format_timestamp(None).try_init();
    log::info!("a line from env_logger, on the error output");
    log::debug!("not shown");
    check("log, env_logger", set.is_ok() && log::log_enabled!(log::Level::Info) && !log::log_enabled!(log::Level::Debug), set);
}

fn small() {
    let id = uuid::Uuid::new_v4();
    check("uuid: a v4", id.get_version_num() == 4 && id != uuid::Uuid::new_v4(), id);
    let table: Result<toml::Table, _> = "[machine]\nname = \"PowerOS\"\ncores = 4\n".parse();
    check("toml: a table", table.as_ref().is_ok_and(|t| t["machine"]["cores"].as_integer() == Some(4)), &table);
}

/// parking_lot's locks, contended: its threads park when a lock is held -
/// a spin on PowerOS with the crate's generic parker, a sleep with one on
/// std's `thread::park`. The times say which.
fn locks() {
    use parking_lot::{Condvar, Mutex, RwLock};
    use std::sync::Arc;
    let lock = Arc::new(Mutex::new(0u32));
    let started = Instant::now();
    let workers: Vec<_> = (0..8)
        .map(|_| {
            let lock = lock.clone();
            std::thread::spawn(move || {
                for _ in 0..20_000 {
                    let mut held = lock.lock();
                    *held += 1;
                    std::hint::black_box(&mut *held);
                }
            })
        })
        .collect();
    workers.into_iter().for_each(|w| w.join().unwrap());
    let total = *lock.lock();
    check("parking_lot: a Mutex, 8 threads", total == 160_000, (total, started.elapsed()));

    let table = Arc::new(RwLock::new(vec![0u32; 64]));
    let started = Instant::now();
    let readers: Vec<_> = (0..6)
        .map(|_| {
            let table = table.clone();
            std::thread::spawn(move || (0..5_000).map(|i| table.read()[i % 64] as u64).sum::<u64>())
        })
        .collect();
    let writers: Vec<_> = (0..2)
        .map(|_| {
            let table = table.clone();
            std::thread::spawn(move || (0..5_000).for_each(|i| table.write()[i % 64] += 1))
        })
        .collect();
    readers.into_iter().for_each(|r| drop(r.join().unwrap()));
    writers.into_iter().for_each(|w| w.join().unwrap());
    let sum: u32 = table.read().iter().sum();
    check("parking_lot: an RwLock, 6 readers and 2 writers", sum == 10_000, (sum, started.elapsed()));

    // A ping-pong: each side waits on the Condvar for the other's turn.
    let turn = Arc::new((Mutex::new(0u32), Condvar::new()));
    let other = turn.clone();
    let started = Instant::now();
    let pong = std::thread::spawn(move || {
        let (lock, changed) = &*other;
        for n in (1..2000).step_by(2) {
            let mut at = lock.lock();
            while *at != n {
                changed.wait(&mut at);
            }
            *at += 1;
            changed.notify_one();
        }
    });
    {
        let (lock, changed) = &*turn;
        for n in (0..2000).step_by(2) {
            let mut at = lock.lock();
            while *at != n {
                changed.wait(&mut at);
            }
            *at += 1;
            changed.notify_one();
        }
    }
    pong.join().unwrap();
    check("parking_lot: a Condvar ping-pong, 2000 turns", *turn.0.lock() == 2000, started.elapsed());

    let (lock, changed) = &*turn;
    let mut held = lock.lock();
    let started = Instant::now();
    let waited = changed.wait_for(&mut held, Duration::from_millis(50));
    let took = started.elapsed();
    check(
        "parking_lot: a Condvar's wait_for times out",
        waited.timed_out() && took >= Duration::from_millis(45) && took < Duration::from_secs(1),
        took,
    );
    drop(held);
    let free = lock.try_lock_for(Duration::from_millis(10));
    check("parking_lot: try_lock_for", free.is_some(), free.map(|g| *g));

    // Work timed alone, then while six threads wait on a Condvar: threads
    // that sleep leave it the cores.
    fn work() -> Duration {
        let started = Instant::now();
        let mut x = 1u64;
        for i in 0..20_000_000u64 {
            x = std::hint::black_box(x.wrapping_mul(6364136223846793005).wrapping_add(i));
        }
        started.elapsed()
    }
    let alone = work();
    let gate = Arc::new((Mutex::new(false), Condvar::new()));
    let waiters: Vec<_> = (0..6)
        .map(|_| {
            let gate = gate.clone();
            std::thread::spawn(move || {
                let mut open = gate.0.lock();
                while !*open {
                    gate.1.wait(&mut open);
                }
            })
        })
        .collect();
    std::thread::sleep(Duration::from_millis(50));
    let beside = work();
    *gate.0.lock() = true;
    gate.1.notify_all();
    waiters.into_iter().for_each(|w| w.join().unwrap());
    let ratio = beside.as_secs_f64() / alone.as_secs_f64();
    if ratio < 1.5 {
        check("parking_lot: waiting threads sleep", true, (alone, beside));
    } else {
        println!("n/a  parking_lot: waiting threads spin (the crate's generic parker): the work took {ratio:.1} times as long ({alone:?}, {beside:?})");
    }
}

fn get(url: &str) {
    match ureq::get(url).call() {
        Ok(mut answer) => {
            let status = answer.status();
            let body = answer.body_mut().read_to_string().unwrap_or_default();
            check("ureq: a page", status == 200, (status.as_u16(), body.lines().next().unwrap_or("").to_owned(), body.len()));
        }
        Err(e) => check("ureq: a page", false, e.to_string()),
    }
}

fn tokio() {
    let runtime = tokio::runtime::Builder::new_multi_thread().worker_threads(2).enable_time().build();
    check("tokio: a multi-thread runtime", runtime.is_ok(), runtime.as_ref().err());
    let Ok(runtime) = runtime else { return };
    let started = Instant::now();
    let (sum, took) = runtime.block_on(async {
        let (tx, mut rx) = tokio::sync::mpsc::channel::<u64>(8);
        for n in 0..10u64 {
            let tx = tx.clone();
            tokio::spawn(async move {
                tokio::time::sleep(Duration::from_millis(20 + n * 5)).await;
                tx.send(n).await.unwrap();
            });
        }
        drop(tx);
        let mut sum = 0;
        while let Some(n) = rx.recv().await {
            sum += n;
        }
        (sum, started.elapsed())
    });
    check("tokio: tasks, sleeps, a channel", sum == 45 && took >= Duration::from_millis(60) && took < Duration::from_secs(2), (sum, took));
    let timed_out = runtime.block_on(async { tokio::time::timeout(Duration::from_millis(30), std::future::pending::<()>()).await });
    check("tokio: a timeout", timed_out.is_err(), timed_out.map_err(|_| "elapsed"));
    drop(runtime);

    let local = tokio::runtime::Builder::new_current_thread().enable_time().build().unwrap();
    let joined = local.block_on(async {
        let a = tokio::spawn(async { 20 });
        let b = tokio::task::spawn_blocking(|| 22);
        tokio::join!(a, b)
    });
    check("tokio: current_thread, spawn_blocking", matches!(joined, (Ok(20), Ok(22))), joined);
}

const CHECKS: [(&str, fn()); 14] = [
    ("regex", regex),
    ("serde", serde),
    ("clap", clap),
    ("anyhow", anyhow),
    ("files", files),
    ("rand", rand),
    ("digests", digests),
    ("time", time),
    ("threads", threads),
    ("http", http),
    ("logging", logging),
    ("small", small),
    ("locks", locks),
    ("tokio", tokio),
];

fn main() {
    let args = Args::parse();
    if let Some(url) = &args.get {
        get(url);
    } else if args.list {
        println!("{}", CHECKS.iter().map(|(name, _)| name).join(", "));
        return;
    } else {
        for (name, run) in CHECKS {
            if args.only.as_deref().is_none_or(|only| only == name) {
                run();
            }
        }
    }
    let failed = FAILED.load(Ordering::Relaxed);
    println!("{}", if failed == 0 { "all held".to_owned() } else { format!("{failed} failed") });
    if failed != 0 {
        std::process::exit(10);
    }
}
