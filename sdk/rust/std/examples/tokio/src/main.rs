// SPDX-License-Identifier: MIT
//! tokio's net on PowerOS: mio's selector over std's `Poller`, socket2
//! over std's raw sockets (std::os::poweros::net). Each check prints a
//! line, and the program ends with RETURN_OK only if every one held. It
//! runs on the machine itself (lo0) and needs no network.
//!
//! - **echo**: a TCP echo server and many clients at once, on the
//!   multi-threaded runtime;
//! - **bulk**: a mebibyte through the echo, both ways at once (split);
//! - **refused**: a connect to a port nobody listens on;
//! - **timeout**: a read that nothing answers, ended by tokio's timer;
//! - **udp**: datagrams both ways, and `recv_from`'s sender;
//! - **socket**: `TcpSocket` (socket2) - options, bind, listen, connect -
//!   and `SockRef`'s linger on a stream;
//! - **wake**: a task woken from a thread outside the runtime, and the
//!   current-thread runtime's own echo.
//!
//! `RustTokio <name>` runs one check; `RustTokio latency` prints one
//! client's round trip through tokio and through std's blocking calls.

use std::sync::atomic::{AtomicUsize, Ordering};
use std::time::{Duration, Instant};

use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{TcpListener, TcpSocket, TcpStream, UdpSocket};

#[used]
#[unsafe(link_section = ".version")]
static VERSION: [u8; 36] = *b"\0$VER: RustTokio 1.0 (02.12.2026)\r\n\0";

static FAILED: AtomicUsize = AtomicUsize::new(0);

fn check(what: &str, ok: bool, detail: impl std::fmt::Debug) {
    println!("{} {what}: {detail:?}", if ok { "ok  " } else { "FAIL" });
    if !ok {
        FAILED.fetch_add(1, Ordering::Relaxed);
    }
}

/// An echo server on lo0: each connection echoed by a task of its own.
async fn echo_server() -> std::net::SocketAddr {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let address = listener.local_addr().unwrap();
    tokio::spawn(async move {
        loop {
            let Ok((mut stream, _)) = listener.accept().await else { break };
            // Each echo at once: with Nagle's wait, a line answered while
            // the last one's ACK is delayed waits for it.
            let _ = stream.set_nodelay(true);
            tokio::spawn(async move {
                let (mut reader, mut writer) = stream.split();
                let _ = tokio::io::copy(&mut reader, &mut writer).await;
            });
        }
    });
    address
}

async fn echo() {
    let address = echo_server().await;
    let started = Instant::now();
    let clients: Vec<_> = (0..16)
        .map(|client| {
            tokio::spawn(async move {
                let mut stream = TcpStream::connect(address).await?;
                stream.set_nodelay(true)?;
                for round in 0..20 {
                    let line = format!("client {client} round {round}\n");
                    stream.write_all(line.as_bytes()).await?;
                    let mut back = vec![0u8; line.len()];
                    stream.read_exact(&mut back).await?;
                    if back != line.as_bytes() {
                        return Err(std::io::Error::other("echoed wrong"));
                    }
                }
                Ok::<_, std::io::Error>(())
            })
        })
        .collect();
    let mut held = 0;
    for client in clients {
        held += matches!(client.await, Ok(Ok(()))) as usize;
    }
    check("echo: 16 clients at once, 20 lines each", held == 16, (held, started.elapsed()));
}

async fn bulk() {
    let address = echo_server().await;
    let stream = TcpStream::connect(address).await.unwrap();
    let (mut reader, mut writer) = stream.into_split();
    let data: Vec<u8> = (0..1 << 20).map(|i: u32| (i.wrapping_mul(2_654_435_761) >> 24) as u8).collect();
    let sent = data.clone();
    let started = Instant::now();
    let writing = tokio::spawn(async move {
        writer.write_all(&sent).await?;
        writer.shutdown().await
    });
    let mut back = Vec::with_capacity(data.len());
    let read = reader.read_to_end(&mut back).await;
    let took = started.elapsed();
    let written = writing.await;
    let mib_s = data.len() as f64 / (1 << 20) as f64 / took.as_secs_f64();
    check(
        "bulk: a mebibyte echoed, written and read at once",
        matches!(written, Ok(Ok(()))) && read.is_ok() && back == data,
        (back.len(), took, format!("{mib_s:.1} MiB/s")),
    );
}

async fn refused() {
    let port = {
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        listener.local_addr().unwrap().port()
    };
    let started = Instant::now();
    let answer = TcpStream::connect(("127.0.0.1", port)).await;
    check(
        "refused: a port nobody listens on",
        matches!(&answer, Err(e) if e.kind() == std::io::ErrorKind::ConnectionRefused),
        (answer.map(|_| ()).map_err(|e| e.kind()), started.elapsed()),
    );
}

async fn timeout() {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let address = listener.local_addr().unwrap();
    let mut stream = TcpStream::connect(address).await.unwrap();
    let (_served, _) = listener.accept().await.unwrap();
    let started = Instant::now();
    let mut byte = [0u8; 1];
    let answer = tokio::time::timeout(Duration::from_millis(150), stream.read(&mut byte)).await;
    let took = started.elapsed();
    check(
        "timeout: a read nothing answers, ended at 150 ms",
        answer.is_err() && took >= Duration::from_millis(150) && took < Duration::from_secs(2),
        took,
    );
    let slept = Instant::now();
    tokio::time::sleep(Duration::from_millis(100)).await;
    check("timeout: a sleep of 100 ms", (Duration::from_millis(100)..Duration::from_secs(1)).contains(&slept.elapsed()), slept.elapsed());
}

async fn udp() {
    let one = UdpSocket::bind("127.0.0.1:0").await.unwrap();
    let other = UdpSocket::bind("127.0.0.1:0").await.unwrap();
    let (one_at, other_at) = (one.local_addr().unwrap(), other.local_addr().unwrap());
    let receiving = tokio::spawn(async move {
        let mut buf = [0u8; 64];
        let mut got = Vec::new();
        for _ in 0..10 {
            let (length, from) = other.recv_from(&mut buf).await?;
            got.push((buf[..length].to_vec(), from));
            other.send_to(&buf[..length], from).await?;
        }
        Ok::<_, std::io::Error>(got)
    });
    let mut echoed = 0;
    for n in 0..10u8 {
        one.send_to(&[n; 8], other_at).await.unwrap();
        let mut buf = [0u8; 64];
        let answer = tokio::time::timeout(Duration::from_secs(2), one.recv_from(&mut buf)).await;
        if let Ok(Ok((8, from))) = answer {
            echoed += (from == other_at && buf[..8] == [n; 8]) as usize;
        }
    }
    let got = receiving.await;
    let senders_right = matches!(&got, Ok(Ok(got)) if got.len() == 10 && got.iter().all(|(_, from)| *from == one_at));
    check("udp: 10 datagrams there and back, each sender as it was", echoed == 10 && senders_right, echoed);
}

async fn socket() {
    let socket = TcpSocket::new_v4().unwrap();
    let options = (socket.set_reuseaddr(true), socket.reuseaddr(), socket.set_recv_buffer_size(32 * 1024), socket.recv_buffer_size(), socket.set_nodelay(true), socket.nodelay());
    check(
        "socket: reuseaddr, the receive buffer and nodelay set and read back",
        options.0.is_ok() && matches!(options.1, Ok(true)) && options.2.is_ok() && matches!(options.3, Ok(n) if n > 0) && options.4.is_ok() && matches!(options.5, Ok(true)),
        (options.1.map_err(|e| e.kind()), options.3.map_err(|e| e.kind()), options.5.map_err(|e| e.kind())),
    );
    socket.bind("127.0.0.1:0".parse().unwrap()).unwrap();
    let address = socket.local_addr().unwrap();
    let listener = socket.listen(16).unwrap();
    let accepting = tokio::spawn(async move { listener.accept().await });
    let client = TcpSocket::new_v4().unwrap();
    let mut stream = client.connect(address).await.unwrap();
    let accepted = accepting.await;
    let Ok(Ok((mut served, peer))) = accepted else {
        return check("socket: TcpSocket's listener and connect", false, accepted.map(|a| a.map(|_| ()).map_err(|e| e.kind())));
    };
    stream.write_all(b"socket2").await.unwrap();
    let mut back = [0u8; 7];
    served.read_exact(&mut back).await.unwrap();
    check("socket: TcpSocket's listener and connect", &back == b"socket2" && peer == stream.local_addr().unwrap(), peer);
    #[allow(deprecated)]
    let linger = (served.set_linger(Some(Duration::ZERO)), served.linger());
    check("socket: a stream's linger by SockRef", linger.0.is_ok() && matches!(linger.1, Ok(Some(d)) if d.is_zero()), linger.1.map_err(|e| e.kind()));
}

async fn wake() {
    let (sender, receiver) = tokio::sync::oneshot::channel();
    let started = Instant::now();
    std::thread::spawn(move || {
        std::thread::sleep(Duration::from_millis(80));
        let _ = sender.send(Instant::now());
    });
    let sent = receiver.await;
    let late = sent.map(|at| at.elapsed());
    check("wake: woken by a thread outside the runtime", matches!(late, Ok(late) if late < Duration::from_millis(500)) && started.elapsed() >= Duration::from_millis(80), late);
}

fn current_thread() {
    let runtime = tokio::runtime::Builder::new_current_thread().enable_all().build().unwrap();
    let held = runtime.block_on(async {
        let address = echo_server().await;
        let mut stream = TcpStream::connect(address).await?;
        stream.write_all(b"one thread").await?;
        let mut back = [0u8; 10];
        stream.read_exact(&mut back).await?;
        Ok::<_, std::io::Error>(&back == b"one thread")
    });
    check("wake: the current-thread runtime's echo", matches!(held, Ok(true)), held.map_err(|e| e.kind()));
}

/// One client's round trip, tokio's and std's blocking one.
async fn latency() {
    let address = echo_server().await;
    let mut stream = TcpStream::connect(address).await.unwrap();
    stream.set_nodelay(true).unwrap();
    let mut times = Vec::new();
    for _ in 0..50 {
        let started = Instant::now();
        stream.write_all(b"ping").await.unwrap();
        let mut back = [0u8; 4];
        stream.read_exact(&mut back).await.unwrap();
        times.push(started.elapsed());
    }
    times.sort();
    let std_times = tokio::task::spawn_blocking(|| {
        use std::io::{Read, Write};
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let address = listener.local_addr().unwrap();
        std::thread::spawn(move || {
            let (mut s, _) = listener.accept().unwrap();
            s.set_nodelay(true).unwrap();
            let mut b = [0u8; 4];
            while s.read_exact(&mut b).is_ok() { if s.write_all(&b).is_err() { break } }
        });
        let mut s = std::net::TcpStream::connect(address).unwrap();
        s.set_nodelay(true).unwrap();
        let mut times = Vec::new();
        for _ in 0..50 {
            let started = Instant::now();
            s.write_all(b"ping").unwrap();
            let mut b = [0u8; 4];
            s.read_exact(&mut b).unwrap();
            times.push(started.elapsed());
        }
        times.sort();
        times
    }).await.unwrap();
    println!("latency tokio: min {:?} median {:?} max {:?}", times[0], times[25], times[49]);
    println!("latency std:   min {:?} median {:?} max {:?}", std_times[0], std_times[25], std_times[49]);
}

const CHECKS: [&str; 8] = ["echo", "bulk", "refused", "timeout", "udp", "socket", "wake", "latency"];

fn main() {
    let only: Option<String> = std::env::args().nth(1);
    if only.as_deref().is_some_and(|only| !CHECKS.contains(&only)) {
        println!("RustTokio [{}]", CHECKS.join("|"));
        std::process::exit(10);
    }
    let runs = |name: &str| only.as_deref().is_none_or(|only| only == name);
    let runtime = tokio::runtime::Builder::new_multi_thread().worker_threads(4).enable_all().build().unwrap();
    runtime.block_on(async {
        if runs("echo") {
            echo().await;
        }
        if runs("bulk") {
            bulk().await;
        }
        if runs("refused") {
            refused().await;
        }
        if runs("timeout") {
            timeout().await;
        }
        if runs("udp") {
            udp().await;
        }
        if runs("socket") {
            socket().await;
        }
        if runs("wake") {
            wake().await;
        }
        if only.as_deref() == Some("latency") {
            latency().await;
        }
    });
    runtime.shutdown_timeout(Duration::from_secs(1));
    if runs("wake") {
        current_thread();
    }
    let failed = FAILED.load(Ordering::Relaxed);
    println!("{}", if failed == 0 { "all held".to_owned() } else { format!("{failed} failed") });
    if failed != 0 {
        std::process::exit(10);
    }
}
