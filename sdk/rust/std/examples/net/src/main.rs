// SPDX-License-Identifier: MIT
//! std::net on PowerOS: bsdsocket.library's sockets. Each check prints a
//! line, and the program ends with RETURN_OK only if every one held.
//!
//! With no argument it runs on the machine itself (lo0), needing no
//! network: a TCP echo over IPv4 and IPv6, two threads reading and writing
//! one stream at once, a read's timeout, a socket that does not wait, a
//! connection refused, a port in use and one listened on again past
//! TIME_WAIT, a stream shut for writing, a peek, UDP datagrams, the
//! options, a lookup of `localhost`, `std::os::poweros::net`'s poll and
//! raw sockets, and threads left waiting in an accept and a read as the
//! program ends.
//!
//! - `RustNet connect <address:port> [text]` sends the text (or a line of
//!   its own) to an echo server and checks what comes back: the host at
//!   10.0.2.2 on QEMU's user network.
//! - `RustNet serve <port>` echoes one connection, for the other way.
//! - `RustNet lookup <name>` prints the name's addresses.
//! - `RustNet exit` has a thread end the program, with 7, while the main
//!   task waits in an accept.

#![feature(gethostname, tcp_keepalive)]

use std::io::{ErrorKind, Read, Write};
use std::net::{Ipv4Addr, Shutdown, SocketAddr, TcpListener, TcpStream, ToSocketAddrs, UdpSocket};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::thread;
use std::time::{Duration, Instant};

#[used]
#[unsafe(link_section = ".version")]
static VERSION: [u8; 34] = *b"\0$VER: RustNet 1.0 (01.12.2026)\r\n\0";

static FAILED: AtomicUsize = AtomicUsize::new(0);

fn check(what: &str, ok: bool, detail: impl std::fmt::Debug) {
    println!("{} {what}: {detail:?}", if ok { "ok  " } else { "FAIL" });
    if !ok {
        FAILED.fetch_add(1, Ordering::Relaxed);
    }
}

fn text(bytes: Vec<u8>) -> String {
    String::from_utf8_lossy(&bytes).into_owned()
}

/// A listener on `address`, and a thread that echoes each connection it
/// takes until the peer shuts it.
fn echo_server(address: &str) -> std::io::Result<SocketAddr> {
    let listener = TcpListener::bind(address)?;
    let at = listener.local_addr()?;
    thread::spawn(move || {
        for stream in listener.incoming() {
            let Ok(mut stream) = stream else { break };
            thread::spawn(move || {
                let mut buf = [0u8; 4096];
                loop {
                    match stream.read(&mut buf) {
                        Ok(0) | Err(_) => break,
                        Ok(n) => {
                            if stream.write_all(&buf[..n]).is_err() {
                                break;
                            }
                        }
                    }
                }
            });
        }
    });
    Ok(at)
}

/// A line sent to an echo server at `address`, and what came back.
fn echo_once(address: SocketAddr, line: &[u8]) -> std::io::Result<Vec<u8>> {
    let mut stream = TcpStream::connect(address)?;
    stream.write_all(line)?;
    let mut back = vec![0u8; line.len()];
    stream.read_exact(&mut back)?;
    Ok(back)
}

fn tcp() {
    let server = echo_server("127.0.0.1:0");
    check("a listener on 127.0.0.1, port 0", server.as_ref().is_ok_and(|a| a.port() != 0), &server);
    let Ok(server) = server else { return };

    let back = echo_once(server, b"hello, lo0\n");
    check("TCP echo over IPv4", back.as_deref().ok() == Some(&b"hello, lo0\n"[..]), back.map(text));

    // Its addresses.
    let stream = TcpStream::connect(server).unwrap();
    let local = stream.local_addr();
    let peer = stream.peer_addr();
    check(
        "local_addr and peer_addr",
        peer.as_ref().ok() == Some(&server) && local.as_ref().is_ok_and(|l| l.ip() == Ipv4Addr::LOCALHOST && l.port() != server.port()),
        (local, peer),
    );

    // One thread writes 256 KiB while another reads them back: both wait
    // on the net task at once, the rings full.
    let mut writer = stream.try_clone().unwrap();
    let mut reader = stream;
    const TOTAL: usize = 256 * 1024;
    let started = Instant::now();
    let sending = thread::spawn(move || {
        let block: Vec<u8> = (0..TOTAL).map(|i| (i % 251) as u8).collect();
        writer.write_all(&block).map(|_| writer)
    });
    let mut got = Vec::with_capacity(TOTAL);
    let mut buf = [0u8; 8192];
    while got.len() < TOTAL {
        match reader.read(&mut buf) {
            Ok(0) | Err(_) => break,
            Ok(n) => got.extend_from_slice(&buf[..n]),
        }
    }
    let sent = sending.join().unwrap();
    let same = got.len() == TOTAL && got.iter().enumerate().all(|(i, &b)| b == (i % 251) as u8);
    check("256 KiB written and read by two threads at once", sent.is_ok() && same, (got.len(), started.elapsed()));

    // A read's timeout.
    reader.set_read_timeout(Some(Duration::from_millis(200))).unwrap();
    let started = Instant::now();
    let timed = reader.read(&mut buf);
    let took = started.elapsed();
    check(
        "a read times out",
        timed.as_ref().is_err_and(|e| e.kind() == ErrorKind::WouldBlock) && took >= Duration::from_millis(180) && took < Duration::from_secs(2),
        (timed.map_err(|e| e.kind()), took),
    );
    check("read_timeout", reader.read_timeout().ok() == Some(Some(Duration::from_millis(200))), reader.read_timeout());
    let zero = reader.set_read_timeout(Some(Duration::ZERO));
    check("a zero timeout refused", zero.as_ref().is_err_and(|e| e.kind() == ErrorKind::InvalidInput), zero);
    reader.set_read_timeout(None).unwrap();

    // A socket that does not wait.
    reader.set_nonblocking(true).unwrap();
    let started = Instant::now();
    let nothing = reader.read(&mut buf);
    check(
        "set_nonblocking: WouldBlock at once",
        nothing.as_ref().is_err_and(|e| e.kind() == ErrorKind::WouldBlock) && started.elapsed() < Duration::from_millis(100),
        nothing.map_err(|e| e.kind()),
    );
    reader.set_nonblocking(false).unwrap();

    // Options.
    let nodelay = reader.set_nodelay(true).and_then(|_| reader.nodelay());
    check("nodelay", nodelay.as_ref().ok() == Some(&true), nodelay);
    let keepalive = reader.set_keepalive(true).and_then(|_| reader.keepalive());
    check("keepalive", keepalive.as_ref().ok() == Some(&true), keepalive);
    let ttl = reader.set_ttl(64);
    check("set_ttl: unsupported", ttl.as_ref().is_err_and(|e| e.kind() == ErrorKind::Unsupported), ttl);
    check("take_error: none", matches!(reader.take_error(), Ok(None)), reader.take_error());

    // Peek, then read the same.
    reader.write_all(b"peek").unwrap();
    let mut peeked = [0u8; 4];
    let mut tries = 0;
    let mut seen = 0;
    while seen < 4 && tries < 50 {
        seen = reader.peek(&mut peeked).unwrap_or(0);
        tries += 1;
    }
    let mut read = [0u8; 4];
    let read_back = reader.read_exact(&mut read);
    check("peek, then read", &peeked == b"peek" && read_back.is_ok() && &read == b"peek", (peeked, read));

    // Shut for writing: the peer's echo ends, and so does the read.
    let shut = reader.shutdown(Shutdown::Write);
    let mut rest = Vec::new();
    let end = reader.read_to_end(&mut rest);
    check("shutdown(Write): the end of the stream", shut.is_ok() && end.is_ok_and(|n| n == 0), (shut, rest.len()));

    // A port nobody listens on.
    let free = TcpListener::bind("127.0.0.1:0").unwrap().local_addr().unwrap();
    let refused = TcpStream::connect(free);
    check(
        "a connection refused",
        refused.as_ref().is_err_and(|e| e.kind() == ErrorKind::ConnectionRefused),
        refused.as_ref().map_err(|e| e.to_string()),
    );
    let timeout = TcpStream::connect_timeout(&server, Duration::from_secs(2));
    check("connect_timeout", timeout.is_ok(), timeout.map(|s| s.peer_addr()));

    // A listener that does not wait.
    let quiet = TcpListener::bind("127.0.0.1:0").unwrap();
    quiet.set_nonblocking(true).unwrap();
    let none = quiet.accept();
    check("accept that does not wait", none.as_ref().is_err_and(|e| e.kind() == ErrorKind::WouldBlock), none.map_err(|e| e.kind()));

    // The port in use.
    let again = TcpListener::bind(quiet.local_addr().unwrap());
    check("a port in use", again.as_ref().is_err_and(|e| e.kind() == ErrorKind::AddrInUse), again.map_err(|e| e.kind()));

    // A server that closes first leaves its end in TIME_WAIT on the port,
    // and listens there again.
    let first = TcpListener::bind("127.0.0.1:0").unwrap();
    let port = first.local_addr().unwrap();
    let mut client = TcpStream::connect(port).unwrap();
    let (served, _) = first.accept().unwrap();
    drop(served);
    let mut rest = Vec::new();
    let _ = client.read_to_end(&mut rest);
    drop(client);
    drop(first);
    thread::sleep(Duration::from_millis(50));
    let again = TcpListener::bind(port);
    check("listening again past TIME_WAIT", again.is_ok(), again.map(|l| l.local_addr()));
}

fn tcp6() {
    match echo_server("[::1]:0") {
        Ok(server) => {
            let back = echo_once(server, b"hello, ::1\n");
            check("TCP echo over IPv6", back.as_deref().ok() == Some(&b"hello, ::1\n"[..]), back.map(text));
        }
        Err(e) => check("a listener on [::1]", false, e),
    }
}

fn udp() {
    let a = UdpSocket::bind("127.0.0.1:0").unwrap();
    let b = UdpSocket::bind("127.0.0.1:0").unwrap();
    let a_at = a.local_addr().unwrap();
    let b_at = b.local_addr().unwrap();
    let sent = a.send_to(b"datagram", b_at);
    let mut buf = [0u8; 64];
    let got = b.recv_from(&mut buf);
    check(
        "UDP send_to, recv_from",
        sent.as_ref().ok() == Some(&8) && got.as_ref().is_ok_and(|(n, from)| &buf[..*n] == b"datagram" && *from == a_at),
        got,
    );

    let connected = b.connect(a_at).and_then(|_| b.send(b"back"));
    let got = a.recv(&mut buf);
    check("UDP connect, send, recv", connected.is_ok() && got.as_ref().is_ok_and(|n| &buf[..*n] == b"back"), got);
    check("UDP peer_addr", b.peer_addr().ok() == Some(a_at), b.peer_addr());

    a.set_read_timeout(Some(Duration::from_millis(100))).unwrap();
    let started = Instant::now();
    let none = a.recv_from(&mut buf);
    check(
        "UDP recv times out",
        none.as_ref().is_err_and(|e| e.kind() == ErrorKind::WouldBlock) && started.elapsed() >= Duration::from_millis(90),
        (none.map_err(|e| e.kind()), started.elapsed()),
    );
    let broadcast = a.set_broadcast(true).and_then(|_| a.broadcast());
    check("UDP broadcast", broadcast.as_ref().ok() == Some(&true), broadcast);
}

fn names() {
    let local: Result<Vec<SocketAddr>, _> = "localhost:80".to_socket_addrs().map(|a| a.collect());
    check(
        "localhost looked up",
        local.as_ref().is_ok_and(|a| a.iter().any(|a| a.ip().is_loopback() && a.port() == 80)),
        &local,
    );
    let numeric: Result<Vec<SocketAddr>, _> = "10.0.2.2:7".to_socket_addrs().map(|a| a.collect());
    check("an address as text, not looked up", numeric.as_ref().is_ok_and(|a| a.len() == 1), &numeric);
    let host = std::net::hostname();
    check("hostname", host.as_ref().is_ok_and(|h| !h.is_empty()), host);
}

/// A thread left waiting in an accept, and one in a read: the program's
/// end ends them, the net task closes their sockets.
/// `std::os::poweros::net::Poller`: a wait on several sockets, ended by
/// one that is ready, by its time, or by another thread's wake.
fn poller() {
    use std::os::poweros::net::{AsRawSocket, PollSocket, Poller};
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let address = listener.local_addr().unwrap();
    let poller = Poller::new();

    let mut sockets = [PollSocket::new(listener.as_raw_socket(), true, false)];
    let started = Instant::now();
    let ready = poller.poll(&mut sockets, Some(Duration::from_millis(80)));
    let took = started.elapsed();
    check("poll: nothing ready, its time out", matches!(ready, Ok(0)) && took >= Duration::from_millis(80), (ready.map_err(|e| e.kind()), took));

    let ready = poller.poll(&mut sockets, Some(Duration::ZERO));
    check("poll: a look, no wait", matches!(ready, Ok(0)), ready.map_err(|e| e.kind()));

    let client = TcpStream::connect(address).unwrap();
    let ready = poller.poll(&mut sockets, Some(Duration::from_secs(5)));
    check("poll: a listener readable with a connection", matches!(ready, Ok(1)) && sockets[0].is_readable(), ready.map_err(|e| e.kind()));
    let (served, _) = listener.accept().unwrap();

    // The accepted stream: writable, not readable until the client writes.
    let mut sockets = [PollSocket::new(served.as_raw_socket(), true, true), PollSocket::new(listener.as_raw_socket(), true, false)];
    let ready = poller.poll(&mut sockets, Some(Duration::from_secs(5)));
    let marks = (sockets[0].is_readable(), sockets[0].is_writable(), sockets[1].is_readable());
    check("poll: a stream writable, nothing to read, no other connection", matches!(ready, Ok(1)) && marks == (false, true, false), (ready.map_err(|e| e.kind()), marks));
    let mut sockets = [PollSocket::new(served.as_raw_socket(), true, false)];
    let writer = thread::spawn({
        let mut client = client.try_clone().unwrap();
        move || {
            thread::sleep(Duration::from_millis(50));
            client.write_all(b"ready").unwrap();
        }
    });
    let ready = poller.poll(&mut sockets, None);
    check("poll: readable once the other side wrote", matches!(ready, Ok(1)) && sockets[0].is_readable(), ready.map_err(|e| e.kind()));
    writer.join().unwrap();

    // A wake from another thread ends a poll with no end; one before it
    // ends the next at once.
    let mut idle = [PollSocket::new(listener.as_raw_socket(), true, false)];
    let started = Instant::now();
    let ready = thread::scope(|scope| {
        scope.spawn(|| {
            thread::sleep(Duration::from_millis(60));
            poller.wake();
        });
        poller.poll(&mut idle, None)
    });
    let took = started.elapsed();
    check("poll: ended by another thread's wake", matches!(ready, Ok(0)) && took >= Duration::from_millis(60) && took < Duration::from_secs(2), took);
    poller.wake();
    let started = Instant::now();
    let ready = poller.poll(&mut idle, Some(Duration::from_secs(5)));
    check("poll: a wake before it ends it at once", matches!(ready, Ok(0)) && started.elapsed() < Duration::from_secs(1), started.elapsed());
    let ready = poller.poll(&mut idle, Some(Duration::from_millis(30)));
    check("poll: the wake taken once", matches!(ready, Ok(0)), ready.map_err(|e| e.kind()));

    // A socket closed meanwhile: found ready, for its read to say why.
    let gone = TcpStream::connect(address).unwrap();
    let raw = gone.as_raw_socket();
    drop(gone);
    let mut sockets = [PollSocket::new(raw, true, false)];
    let ready = poller.poll(&mut sockets, Some(Duration::from_secs(2)));
    check("poll: a socket closed meanwhile is ready", matches!(ready, Ok(1)), ready.map_err(|e| e.kind()));
    drop((client, served));
}

/// `std::os::poweros::net`'s raw calls: a socket made on the net task, a
/// connect that does not wait, then a std stream of it.
fn raw_sockets() {
    use std::os::poweros::net::{FromRawSocket, Interest, IntoRawSocket, on_net_task, raw, when_ready};
    const AF_INET: i32 = 2;
    const SOCK_STREAM: i32 = 1;
    const FIONBIO: u32 = 0x8004_667E;
    const EINPROGRESS: i32 = 36;
    const SOL_SOCKET: i32 = 0xFFFF;
    const SO_ERROR: i32 = 0x1007;
    let address = echo_server("127.0.0.1:0").unwrap();
    let SocketAddr::V4(v4) = address else { unreachable!() };
    let mut sockaddr = [0u8; 16];
    sockaddr[0] = 16;
    sockaddr[1] = AF_INET as u8;
    sockaddr[2..4].copy_from_slice(&v4.port().to_be_bytes());
    sockaddr[4..8].copy_from_slice(&v4.ip().octets());

    let made = on_net_task(|base| unsafe {
        let fd = raw::socket(base, AF_INET, SOCK_STREAM, 0);
        let mut on = 1i32;
        if fd < 0 || raw::ioctl(base, fd, FIONBIO, (&raw mut on).cast()) < 0 {
            return Err(raw::errno(base));
        }
        let answer = raw::connect(base, fd, sockaddr.as_ptr().cast(), 16);
        Ok((fd, if answer < 0 { raw::errno(base) } else { 0 }))
    });
    let Ok(Ok((fd, connecting))) = made else { return check("raw: a socket made, connecting", false, made) };
    check("raw: a socket made, its connect not waiting", connecting == EINPROGRESS || connecting == 0, connecting);
    // Connected once the peer has a name; until then (ENOTCONN) made
    // again when the socket is writable.
    const EWOULDBLOCK: i32 = 35;
    const ENOTCONN: i32 = 57;
    let connected = when_ready(fd, Interest::Writable, Some(Duration::from_secs(5)), |base| unsafe {
        let mut error = 0i32;
        let mut length = 4u32;
        raw::getsockopt(base, fd, SOL_SOCKET, SO_ERROR, (&raw mut error).cast(), &mut length);
        if error != 0 {
            return Err(error);
        }
        let mut peer = [0u8; 28];
        let mut length = peer.len() as u32;
        if raw::getpeername(base, fd, peer.as_mut_ptr().cast(), &mut length) < 0 {
            let error = raw::errno(base);
            return Err(if error == ENOTCONN { EWOULDBLOCK } else { error });
        }
        Ok(0)
    });
    check("raw: connected once writable", matches!(connected, Ok(0)), connected.map_err(|e| e.kind()));
    let mut stream = unsafe { TcpStream::from_raw_socket(fd) };
    let mut back = [0u8; 4];
    let echoed = stream.write_all(b"raw\n").and_then(|()| stream.read_exact(&mut back));
    check("raw: a std stream of it echoes", echoed.is_ok() && &back == b"raw\n", text(back.to_vec()));
    check("raw: its peer as std has it", stream.peer_addr().ok() == Some(address), stream.peer_addr().ok());
    let fd = stream.into_raw_socket();
    let closed = on_net_task(|base| unsafe { raw::close(base, fd) });
    check("raw: given up by std, closed by its owner", matches!(closed, Ok(0)), closed.map_err(|e| e.kind()));
}

fn left_waiting() {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let at = listener.local_addr().unwrap();
    thread::spawn(move || {
        let _ = listener.accept();
    });
    let server = echo_server("127.0.0.1:0").unwrap();
    let stream = TcpStream::connect(server).unwrap();
    thread::spawn(move || {
        let mut stream = stream;
        let mut buf = [0u8; 16];
        let _ = stream.read(&mut buf);
    });
    thread::sleep(Duration::from_millis(100));
    check("threads left waiting in accept and read", true, at);
}

fn connect(address: &str, said: Option<&str>) {
    let line = said.map_or_else(|| "a line from RustNet\n".to_owned(), |t| format!("{t}\n"));
    let address: Vec<SocketAddr> = match address.to_socket_addrs() {
        Ok(a) => a.collect(),
        Err(e) => return check("the address", false, e),
    };
    let back = echo_once(address[0], line.as_bytes());
    check("an echo from the server", back.as_deref().ok() == Some(line.as_bytes()), back.map(text));
}

fn serve(port: u16) {
    let listener = match TcpListener::bind((Ipv4Addr::UNSPECIFIED, port)) {
        Ok(l) => l,
        Err(e) => return check("a listener", false, e),
    };
    println!("listening on {:?}", listener.local_addr());
    let (mut stream, peer) = match listener.accept() {
        Ok(s) => s,
        Err(e) => return check("a connection", false, e),
    };
    let mut total = 0;
    let mut buf = [0u8; 4096];
    loop {
        match stream.read(&mut buf) {
            Ok(0) => break,
            Ok(n) => {
                total += n;
                if stream.write_all(&buf[..n]).is_err() {
                    break;
                }
            }
            Err(e) => return check("the echo", false, e),
        }
    }
    check("a connection echoed", true, (peer, total));
}

fn lookup(name: &str) {
    match (name, 0).to_socket_addrs() {
        Ok(addresses) => {
            let addresses: Vec<_> = addresses.map(|a| a.ip()).collect();
            check("looked up", !addresses.is_empty(), addresses);
        }
        Err(e) => check("looked up", false, e.to_string()),
    }
}

/// A thread ends the program while the main task waits in an accept.
fn exit_while_waiting() -> ! {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    thread::spawn(|| {
        thread::sleep(Duration::from_millis(200));
        println!("a thread exits with 7");
        std::process::exit(7);
    });
    let _ = listener.accept();
    println!("FAIL: the accept answered");
    std::process::exit(10);
}

fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    match args.first().map(String::as_str) {
        Some("connect") if args.len() >= 2 => connect(&args[1], args.get(2).map(String::as_str)),
        Some("serve") if args.len() == 2 => serve(args[1].parse().expect("a port")),
        Some("lookup") if args.len() == 2 => lookup(&args[1]),
        Some("exit") => exit_while_waiting(),
        None => {
            tcp();
            tcp6();
            udp();
            names();
            poller();
            raw_sockets();
            left_waiting();
        }
        _ => {
            eprintln!("RustNet [connect ADDRESS:PORT [TEXT] | serve PORT | lookup NAME | exit]");
            std::process::exit(20);
        }
    }
    let failed = FAILED.load(Ordering::Relaxed);
    println!("{}", if failed == 0 { "all held".to_owned() } else { format!("{failed} failed") });
    if failed != 0 {
        std::process::exit(10);
    }
}
