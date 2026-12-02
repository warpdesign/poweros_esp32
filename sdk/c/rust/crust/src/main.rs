// SPDX-License-Identifier: MIT
//! CRust: Rust's std for aarch64-poweros-linux-musl - std's Linux side,
//! on musl and the PowerOS layer, as Ladybird's crates have it. Each check
//! says PASS or FAIL; the return code is how many failed.

use std::cell::Cell;
use std::collections::HashMap;
use std::io::{Read, Write};
use std::os::fd::{AsRawFd, FromRawFd, OwnedFd};
use std::os::unix::net::UnixStream;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Condvar, Mutex, RwLock, mpsc};
use std::time::{Duration, Instant, SystemTime};

#[used]
#[unsafe(link_section = ".version")]
static VERSION: [u8; 31] = *b"\0$VER: CRust 1.0 (02.12.2026)\r\n";

static FAILED: AtomicUsize = AtomicUsize::new(0);

fn check(ok: bool, what: &str) {
    println!("{} {}", if ok { "PASS" } else { "FAIL" }, what);
    if !ok {
        FAILED.fetch_add(1, Ordering::Relaxed);
    }
}

thread_local!(static N: Cell<u32> = const { Cell::new(0) });

fn threads() {
    N.with(|n| n.set(5));
    let t = std::thread::spawn(|| N.with(|n| n.get()));
    check(t.join().unwrap() == 0 && N.with(|n| n.get()) == 5, "thread_local!: one per thread");

    let counter = Arc::new(Mutex::new(0u64));
    let handles: Vec<_> = (0..4)
        .map(|_| {
            let c = counter.clone();
            std::thread::spawn(move || {
                for _ in 0..10000 {
                    *c.lock().unwrap() += 1;
                }
            })
        })
        .collect();
    for h in handles {
        h.join().unwrap();
    }
    check(*counter.lock().unwrap() == 40000, "Mutex: 4 threads, 40000 increments");

    let pair = Arc::new((Mutex::new(false), Condvar::new()));
    let p2 = pair.clone();
    std::thread::spawn(move || {
        std::thread::sleep(Duration::from_millis(50));
        *p2.0.lock().unwrap() = true;
        p2.1.notify_one();
    });
    let (lock, cv) = &*pair;
    let g = cv.wait_while(lock.lock().unwrap(), |ready| !*ready).unwrap();
    check(*g, "Condvar: woken by another thread");
    drop(g);
    let (g, timeout) = cv.wait_timeout(lock.lock().unwrap(), Duration::from_millis(30)).unwrap();
    check(timeout.timed_out() && *g, "Condvar: a wait that times out");
    drop(g);

    let rw = RwLock::new(1);
    check(*rw.read().unwrap() == 1 && { *rw.write().unwrap() = 2; *rw.read().unwrap() == 2 }, "RwLock");

    let (tx, rx) = mpsc::channel();
    for i in 0..3 {
        let tx = tx.clone();
        std::thread::spawn(move || tx.send(i).unwrap());
    }
    drop(tx);
    let mut got: Vec<i32> = rx.iter().collect();
    got.sort();
    check(got == [0, 1, 2], "mpsc: three senders");

    let r = std::panic::catch_unwind(|| panic!("a panic that is caught"));
    check(r.is_err(), "catch_unwind");
    let t = std::thread::spawn(|| panic!("a thread's panic"));
    check(t.join().is_err(), "a thread's panic comes back from join");
    check(std::thread::available_parallelism().map(|n| n.get()).unwrap_or(0) >= 1, "available_parallelism");
}

fn time() {
    let t0 = Instant::now();
    std::thread::sleep(Duration::from_millis(100));
    let took = t0.elapsed();
    check(took >= Duration::from_millis(100) && took < Duration::from_millis(1000), "sleep 100 ms, by Instant");
    check(SystemTime::now().duration_since(SystemTime::UNIX_EPOCH).is_ok(), "SystemTime");
}

fn files() {
    let dir = std::path::Path::new("/tmp/crust");
    let _ = std::fs::remove_dir_all(dir);
    check(std::fs::create_dir_all(dir.join("a/b")).is_ok(), "create_dir_all");
    let f = dir.join("a/file.txt");
    check(std::fs::write(&f, b"hello file").is_ok(), "fs::write");
    check(std::fs::read_to_string(&f).map(|s| s == "hello file").unwrap_or(false), "fs::read_to_string");
    let mut o = std::fs::OpenOptions::new().append(true).open(&f).unwrap();
    o.write_all(b", more").unwrap();
    drop(o);
    check(std::fs::metadata(&f).map(|m| m.len() == 16 && m.is_file()).unwrap_or(false), "append, metadata");
    let mut names: Vec<String> = std::fs::read_dir(dir.join("a")).unwrap().map(|e| e.unwrap().file_name().into_string().unwrap()).collect();
    names.sort();
    check(names == ["b", "file.txt"], "read_dir");
    check(std::fs::rename(&f, dir.join("moved.txt")).is_ok() && !f.exists(), "rename");
    check(std::fs::read("/tmp/crust/none").map_err(|e| e.kind()) == Err(std::io::ErrorKind::NotFound), "NotFound");
    check(std::fs::remove_dir_all(dir).is_ok() && !dir.exists(), "remove_dir_all");
    check(std::env::current_dir().is_ok(), "current_dir");
}

fn env() {
    unsafe { std::env::set_var("CRUST_VAR", "value") };
    check(std::env::var("CRUST_VAR").as_deref() == Ok("value"), "env::set_var, var");
    let mut m = HashMap::new();
    m.insert("k", 1);
    check(m["k"] == 1, "HashMap (random keys)");
}

fn unix_sockets() {
    let (mut a, mut b) = UnixStream::pair().unwrap();
    a.write_all(b"ping").unwrap();
    let mut buf = [0u8; 4];
    b.read_exact(&mut buf).unwrap();
    check(&buf == b"ping", "UnixStream::pair");

    // A descriptor sent along, as Ladybird's IPC sends them.
    let (p_read, p_write) = {
        let mut fds = [0i32; 2];
        unsafe { pipe(fds.as_mut_ptr()) };
        unsafe { (OwnedFd::from_raw_fd(fds[0]), OwnedFd::from_raw_fd(fds[1])) }
    };
    let ok = send_fd(a.as_raw_fd(), p_write.as_raw_fd());
    drop(p_write);
    let got = recv_fd(b.as_raw_fd());
    let mut w = unsafe { std::fs::File::from_raw_fd(got) };
    w.write_all(b"via").unwrap();
    drop(w);
    let mut r = std::fs::File::from(p_read);
    let mut s = String::new();
    r.read_to_string(&mut s).unwrap();
    check(ok && s == "via", "SCM_RIGHTS: a pipe's end sent and written to");

    let path = "/tmp/crust.sock";
    let _ = std::fs::remove_file(path);
    let l = std::os::unix::net::UnixListener::bind(path).unwrap();
    let t = std::thread::spawn(move || {
        let (mut c, _) = l.accept().unwrap();
        let mut buf = [0u8; 5];
        c.read_exact(&mut buf).unwrap();
        c.write_all(&buf).unwrap();
    });
    let mut c = UnixStream::connect(path).unwrap();
    c.write_all(b"echo!").unwrap();
    let mut buf = [0u8; 5];
    c.read_exact(&mut buf).unwrap();
    t.join().unwrap();
    check(&buf == b"echo!", "UnixListener: bound, accepted on a thread, echoed");
    let _ = std::fs::remove_file(path);
}

unsafe extern "C" {
    fn pipe(fds: *mut i32) -> i32;
    fn sendmsg(fd: i32, msg: *const MsgHdr, flags: i32) -> isize;
    fn recvmsg(fd: i32, msg: *mut MsgHdr, flags: i32) -> isize;
}

#[repr(C)]
struct IoVec {
    base: *mut u8,
    len: usize,
}

#[repr(C)]
struct MsgHdr {
    name: *mut u8,
    namelen: u32,
    _pad1: u32,
    iov: *mut IoVec,
    iovlen: i32,
    _pad2: u32,
    control: *mut u8,
    controllen: u32,
    _pad3: u32,
    flags: i32,
}

#[repr(C, align(8))]
struct Cmsg {
    len: u32,
    _pad: u32,
    level: i32,
    kind: i32,
    fd: i32,
    _tail: u32,
}

fn send_fd(sock: i32, fd: i32) -> bool {
    let mut byte = b'x';
    let mut iov = IoVec { base: &mut byte, len: 1 };
    let mut c = Cmsg { len: 20, _pad: 0, level: 1, kind: 1, fd, _tail: 0 };
    let msg = MsgHdr { name: std::ptr::null_mut(), namelen: 0, _pad1: 0, iov: &mut iov, iovlen: 1, _pad2: 0, control: &mut c as *mut Cmsg as *mut u8, controllen: 24, _pad3: 0, flags: 0 };
    unsafe { sendmsg(sock, &msg, 0) == 1 }
}

fn recv_fd(sock: i32) -> i32 {
    let mut byte = 0u8;
    let mut iov = IoVec { base: &mut byte, len: 1 };
    let mut c = Cmsg { len: 0, _pad: 0, level: 0, kind: 0, fd: -1, _tail: 0 };
    let mut msg = MsgHdr { name: std::ptr::null_mut(), namelen: 0, _pad1: 0, iov: &mut iov, iovlen: 1, _pad2: 0, control: &mut c as *mut Cmsg as *mut u8, controllen: 24, _pad3: 0, flags: 0 };
    if unsafe { recvmsg(sock, &mut msg, 0) } != 1 { return -1; }
    c.fd
}

fn tcp() {
    use std::net::{TcpListener, TcpStream};
    let l = TcpListener::bind("127.0.0.1:0").unwrap();
    let addr = l.local_addr().unwrap();
    let t = std::thread::spawn(move || {
        let (mut c, _) = l.accept().unwrap();
        let mut v = Vec::new();
        c.read_to_end(&mut v).unwrap();
        v.len()
    });
    let mut s = TcpStream::connect(addr).unwrap();
    s.write_all(&vec![7u8; 100_000]).unwrap();
    drop(s);
    check(t.join().unwrap() == 100_000, "TCP on 127.0.0.1: 100000 bytes to a thread");
}

fn command() {
    let out = std::process::Command::new("C:test/CRust").arg("child").output();
    check(out.as_ref().map(|o| o.status.code() == Some(3) && o.stdout == b"from the child\n").unwrap_or(false), "Command: output and return code");
}

fn main() {
    let args: Vec<String> = std::env::args().collect();
    if args.get(1).map(String::as_str) == Some("child") {
        println!("from the child");
        std::process::exit(3);
    }
    println!("CRust: {:?}", args);
    // A panic's message would go between the checks.
    std::panic::set_hook(Box::new(|_| {}));
    threads();
    time();
    files();
    env();
    unix_sockets();
    tcp();
    command();
    let failed = FAILED.load(Ordering::Relaxed);
    println!("{failed} failed");
    std::process::exit(failed as i32);
}
