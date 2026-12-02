//! std::net on PowerOS: bsdsocket.library's TCP and UDP sockets, IPv4 and
//! IPv6.
//!
//! Every socket call is made on one task of std's, the net task
//! (`server`): a library base is its opener's task's own, and a socket
//! here goes from thread to thread. A call that waits - a read with
//! nothing come yet, an accept, a connect - waits on the net task, which
//! goes on with every other call meanwhile, so two threads may read and
//! write one stream at once. A timeout (`set_read_timeout`, ...) is the
//! net task's too: a call out of time answers `WouldBlock`, as on Unix.
//!
//! A name is looked up (`lookup_host`, `ToSocketAddrs`) on the thread
//! that asks, with a base of its own for the one call: the lookup may
//! wait for the name servers, and the net task does not wait.
//!
//! What the stack has not: an IPv4 socket's TTL, which `set_ttl` and
//! `ttl` say is unsupported; and a linger with a time, since closing then
//! waits on the net task - `set_linger(Some(Duration::ZERO))`, a reset,
//! is there.

mod server;

pub use self::server::end;
use self::server::{Event, Interest, Step};
use super::each_addr;
use crate::ffi::CString;
use crate::fmt;
use crate::io::{self, BorrowedCursor, IoSlice, IoSliceMut};
use crate::net::{Ipv4Addr, Ipv6Addr, Shutdown, SocketAddr, SocketAddrV4, SocketAddrV6, ToSocketAddrs};
use crate::sync::Arc;
use crate::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use crate::sys::pal::{abi, exit};
use crate::time::Duration;
use crate::{ptr, slice, vec};

// --- addresses ---------------------------------------------------------------

/// `address` as the library has it, and its length.
fn raw_of(address: &SocketAddr) -> (abi::SockAddr, u32) {
    let mut raw = abi::SockAddr::new();
    let bytes = &mut raw.bytes;
    match address {
        SocketAddr::V4(address) => {
            bytes[0] = 16;
            bytes[1] = abi::AF_INET;
            bytes[2..4].copy_from_slice(&address.port().to_be_bytes());
            bytes[4..8].copy_from_slice(&address.ip().octets());
            (raw, 16)
        }
        SocketAddr::V6(address) => {
            bytes[0] = 28;
            bytes[1] = abi::AF_INET6;
            bytes[2..4].copy_from_slice(&address.port().to_be_bytes());
            bytes[4..8].copy_from_slice(&address.flowinfo().to_ne_bytes());
            bytes[8..24].copy_from_slice(&address.ip().octets());
            bytes[24..28].copy_from_slice(&address.scope_id().to_ne_bytes());
            (raw, 28)
        }
    }
}

/// The address the library wrote in `bytes`.
fn address_of(bytes: &[u8]) -> io::Result<SocketAddr> {
    let word = |at: usize| u32::from_ne_bytes([bytes[at], bytes[at + 1], bytes[at + 2], bytes[at + 3]]);
    match bytes.get(1) {
        Some(&abi::AF_INET) if bytes.len() >= 8 => {
            let port = u16::from_be_bytes([bytes[2], bytes[3]]);
            let ip = Ipv4Addr::new(bytes[4], bytes[5], bytes[6], bytes[7]);
            Ok(SocketAddr::V4(SocketAddrV4::new(ip, port)))
        }
        Some(&abi::AF_INET6) if bytes.len() >= 28 => {
            let port = u16::from_be_bytes([bytes[2], bytes[3]]);
            let mut octets = [0u8; 16];
            octets.copy_from_slice(&bytes[8..24]);
            Ok(SocketAddr::V6(SocketAddrV6::new(Ipv6Addr::from(octets), port, word(4), word(24))))
        }
        _ => Err(io::const_error!(io::ErrorKind::InvalidInput, "an address of another family")),
    }
}

fn family_of(address: &SocketAddr) -> u8 {
    if address.is_ipv4() { abi::AF_INET } else { abi::AF_INET6 }
}

// --- calls ---------------------------------------------------------------------

fn os_error(code: i32) -> io::Error {
    io::Error::from_raw_os_error(code)
}

/// A call's result: what it answered, or the base's error number.
fn check(sb: abi::Base, answer: i32) -> Result<i32, i32> {
    if answer < 0 {
        // SAFETY: the base the call was made with, on its task.
        Err(unsafe { abi::socket_errno(sb) })
    } else {
        Ok(answer)
    }
}

/// A call that does not wait: `call` on the net task.
fn once<T: Send>(call: impl FnOnce(abi::Base) -> Result<T, i32> + Send) -> io::Result<T> {
    let mut call = Some(call);
    let mut answer: Option<io::Result<T>> = None;
    server::run(None, &mut |sb, event| {
        answer = Some(match (event, call.take()) {
            (Event::First, Some(call)) => call(sb).map_err(os_error),
            _ => Err(server::ending()),
        });
        Step::Done
    })?;
    answer.unwrap_or_else(|| Err(server::ending()))
}

/// `attempt` on the net task, and again each time `sock` is ready for
/// `interest`, until it no longer says EWOULDBLOCK - at once, if the
/// socket does not wait - or `timeout` (µs, 0 for none) has passed.
fn waiting<T: Send>(
    sock: &Sock,
    interest: Interest,
    timeout: u64,
    mut attempt: impl FnMut(abi::Base) -> Result<T, i32> + Send,
) -> io::Result<T> {
    let nonblocking = sock.nonblocking.load(Ordering::Relaxed);
    let deadline = (timeout != 0).then(|| abi::uptime_us().saturating_add(timeout));
    let fd = sock.fd;
    let mut answer: Option<io::Result<T>> = None;
    server::run(deadline, &mut |sb, event| {
        answer = Some(match event {
            Event::First | Event::Ready => match attempt(sb) {
                Err(abi::EWOULDBLOCK) if !nonblocking => return Step::Wait(fd, interest),
                done => done.map_err(os_error),
            },
            Event::TimedOut => Err(os_error(abi::EWOULDBLOCK)),
            Event::Ending => Err(server::ending()),
        });
        Step::Done
    })?;
    answer.unwrap_or_else(|| Err(server::ending()))
}

fn micros(duration: Duration) -> u64 {
    duration.as_micros().clamp(1, u64::MAX as u128) as u64
}

fn timeout_of(us: u64) -> Option<Duration> {
    (us != 0).then(|| Duration::from_micros(us))
}

fn zero_timeout() -> io::Error {
    io::const_error!(io::ErrorKind::InvalidInput, "cannot set a 0 duration timeout")
}

fn no_ttl() -> io::Error {
    io::const_error!(io::ErrorKind::Unsupported, "an IPv4 socket's TTL is the stack's own on PowerOS")
}

/// A socket: its descriptor in the net task's table, and what std keeps
/// for it - whether it waits, and its timeouts. Its clones (`duplicate`)
/// share it; the last one closes it.
struct Sock {
    fd: i32,
    family: u8,
    nonblocking: AtomicBool,
    read_timeout: AtomicU64,
    write_timeout: AtomicU64,
    /// Handed out as a raw socket (`into_raw_socket`): no longer std's to
    /// close.
    released: AtomicBool,
}

impl Sock {
    /// A new socket of `socket_type` in `family`'s domain.
    fn new(family: u8, socket_type: i32) -> io::Result<Sock> {
        let fd = once(|sb| {
            // SAFETY: the base, on its task.
            let fd = check(sb, unsafe { abi::socket(sb, family as i32, socket_type, 0) })?;
            nonblocking(sb, fd)?;
            Ok(fd)
        })?;
        Ok(Sock::of(fd, family))
    }

    fn of(fd: i32, family: u8) -> Sock {
        Sock {
            fd,
            family,
            nonblocking: AtomicBool::new(false),
            read_timeout: AtomicU64::new(0),
            write_timeout: AtomicU64::new(0),
            released: AtomicBool::new(false),
        }
    }

    /// A socket made some other way (`from_raw_socket`): its family as
    /// the library says.
    fn of_raw(fd: i32) -> Sock {
        let family = once(move |sb| {
            let mut raw = abi::SockAddr::new();
            let mut length = raw.bytes.len() as u32;
            // SAFETY: the base, on its task; room for an address.
            check(sb, unsafe { abi::get_sock_name(sb, fd, &mut raw, &mut length) })?;
            Ok(raw.bytes[1])
        });
        Sock::of(fd, family.ok().filter(|&family| family == abi::AF_INET6).unwrap_or(abi::AF_INET))
    }

    /// The descriptor given up: std neither closes it nor, if this was
    /// the last of its clones, keeps anything of it.
    fn into_raw(sock: Arc<Sock>) -> i32 {
        let fd = sock.fd;
        sock.released.store(true, Ordering::Relaxed);
        fd
    }

    fn set_option(&self, level: i32, option: i32, value: &[u8]) -> io::Result<()> {
        let fd = self.fd;
        once(move |sb| {
            // SAFETY: the base, on its task; the value's bytes.
            check(sb, unsafe { abi::set_sock_opt(sb, fd, level, option, value.as_ptr(), value.len() as u32) }).map(drop)
        })
    }

    fn set_int(&self, level: i32, option: i32, value: i32) -> io::Result<()> {
        self.set_option(level, option, &value.to_ne_bytes())
    }

    fn get_option<const N: usize>(&self, level: i32, option: i32) -> io::Result<[u8; N]> {
        let fd = self.fd;
        once(move |sb| {
            let mut value = [0u8; N];
            let mut length = N as u32;
            // SAFETY: the base, on its task; room for the value.
            check(sb, unsafe { abi::get_sock_opt(sb, fd, level, option, value.as_mut_ptr(), &mut length) })?;
            Ok(value)
        })
    }

    fn get_int(&self, level: i32, option: i32) -> io::Result<i32> {
        self.get_option::<4>(level, option).map(i32::from_ne_bytes)
    }

    /// Its own address, or its peer's.
    fn name(&self, peer: bool) -> io::Result<SocketAddr> {
        let fd = self.fd;
        let (raw, length) = once(move |sb| {
            let mut raw = abi::SockAddr::new();
            let mut length = raw.bytes.len() as u32;
            // SAFETY: the base, on its task; room for an address.
            let answer = unsafe {
                if peer { abi::get_peer_name(sb, fd, &mut raw, &mut length) } else { abi::get_sock_name(sb, fd, &mut raw, &mut length) }
            };
            check(sb, answer)?;
            Ok((raw, length))
        })?;
        address_of(&raw.bytes[..(length as usize).min(raw.bytes.len())])
    }

    fn bind(&self, address: &SocketAddr) -> io::Result<()> {
        let (raw, length) = raw_of(address);
        let fd = self.fd;
        // SAFETY: the base, on its task; the address.
        once(move |sb| check(sb, unsafe { abi::bind(sb, fd, &raw, length) }).map(drop))
    }

    /// Connected to `address`, waiting `timeout` (µs, 0 for none) at most
    /// for a stream's connection to stand.
    fn connect(&self, address: &SocketAddr, timeout: u64) -> io::Result<()> {
        let (raw, length) = raw_of(address);
        let fd = self.fd;
        let deadline = (timeout != 0).then(|| abi::uptime_us().saturating_add(timeout));
        let mut answer: Option<io::Result<()>> = None;
        server::run(deadline, &mut |sb, event| {
            answer = Some(match event {
                // SAFETY: the base, on its task; the address.
                Event::First => match check(sb, unsafe { abi::connect(sb, fd, &raw, length) }) {
                    Ok(_) => Ok(()),
                    Err(abi::EINPROGRESS) => return Step::Wait(fd, Interest::Write),
                    Err(code) => Err(os_error(code)),
                },
                // Writable: the connection stands, or SO_ERROR says why not.
                Event::Ready => {
                    let mut error = 0i32;
                    let mut size = 4u32;
                    // SAFETY: the base, on its task; room for an i32.
                    match check(sb, unsafe {
                        abi::get_sock_opt(sb, fd, abi::SOL_SOCKET, abi::SO_ERROR, (&raw mut error).cast(), &mut size)
                    }) {
                        Ok(_) if error == 0 => Ok(()),
                        Ok(_) => Err(os_error(error)),
                        Err(code) => Err(os_error(code)),
                    }
                }
                Event::TimedOut => Err(io::const_error!(io::ErrorKind::TimedOut, "connection timed out")),
                Event::Ending => Err(server::ending()),
            });
            Step::Done
        })?;
        answer.unwrap_or_else(|| Err(server::ending()))
    }

    /// Into `buf`, from the peer or with where it came from.
    fn recv(&self, buf: &mut [u8], flags: u32, from: bool) -> io::Result<(usize, Option<SocketAddr>)> {
        let fd = self.fd;
        let length = buf.len().min(i32::MAX as usize) as u32;
        let timeout = self.read_timeout.load(Ordering::Relaxed);
        let (got, raw, raw_length) = waiting(self, Interest::Read, timeout, |sb| {
            let mut raw = abi::SockAddr::new();
            let mut raw_length = raw.bytes.len() as u32;
            let (address, size) = if from { (&raw mut raw, &raw mut raw_length) } else { (ptr::null_mut(), ptr::null_mut()) };
            // SAFETY: the base, on its task; the buffer, and room for an
            // address.
            let got = check(sb, unsafe { abi::recv_from(sb, fd, buf.as_mut_ptr(), length, flags, address, size) })?;
            Ok((got as usize, raw, raw_length))
        })?;
        let address = if from { Some(address_of(&raw.bytes[..(raw_length as usize).min(raw.bytes.len())])?) } else { None };
        Ok((got, address))
    }

    /// `buf` to the peer, or to `to`.
    fn send(&self, buf: &[u8], to: Option<&SocketAddr>) -> io::Result<usize> {
        let fd = self.fd;
        let length = buf.len().min(i32::MAX as usize) as u32;
        let raw = to.map(raw_of);
        let timeout = self.write_timeout.load(Ordering::Relaxed);
        waiting(self, Interest::Write, timeout, |sb| {
            let (address, size) = match &raw {
                Some((raw, size)) => (raw as *const abi::SockAddr, *size),
                None => (ptr::null(), 0),
            };
            // SAFETY: the base, on its task; the bytes and the address.
            check(sb, unsafe { abi::send_to(sb, fd, buf.as_ptr(), length, 0, address, size) }).map(|sent| sent as usize)
        })
    }

    fn set_timeout(slot: &AtomicU64, timeout: Option<Duration>) -> io::Result<()> {
        match timeout {
            Some(timeout) if timeout.is_zero() => Err(zero_timeout()),
            Some(timeout) => Ok(slot.store(micros(timeout), Ordering::Relaxed)),
            None => Ok(slot.store(0, Ordering::Relaxed)),
        }
    }

    fn take_error(&self) -> io::Result<Option<io::Error>> {
        let error = self.get_int(abi::SOL_SOCKET, abi::SO_ERROR)?;
        Ok((error != 0).then(|| os_error(error)))
    }

    fn set_nonblocking(&self, nonblocking: bool) -> io::Result<()> {
        self.nonblocking.store(nonblocking, Ordering::Relaxed);
        Ok(())
    }

    fn set_hop_limit_v6(&self, option: i32, limit: u8) -> io::Result<()> {
        self.set_int(abi::IPPROTO_IPV6, option, limit as i32)
    }

    fn hop_limit_v6(&self, option: i32) -> io::Result<u8> {
        self.get_int(abi::IPPROTO_IPV6, option).map(|limit| limit as u8)
    }
}

/// `fd` made not to wait: the net task waits for it.
fn nonblocking(sb: abi::Base, fd: i32) -> Result<(), i32> {
    let mut on = 1i32;
    // SAFETY: the base, on its task; FIONBIO's i32.
    if let Err(code) = check(sb, unsafe { abi::ioctl_socket(sb, fd, abi::FIONBIO, (&raw mut on).cast()) }) {
        // SAFETY: the socket just made.
        unsafe { abi::close_socket(sb, fd) };
        return Err(code);
    }
    Ok(())
}

impl Drop for Sock {
    fn drop(&mut self) {
        if self.released.load(Ordering::Relaxed) {
            return;
        }
        let fd = self.fd;
        // Once the program is ending, the library has closed it.
        // SAFETY: the base, on its task; its descriptor, closed once.
        let _ = once(move |sb| Ok(unsafe { abi::close_socket(sb, fd) }));
    }
}

// --- TCP -------------------------------------------------------------------------

pub struct TcpStream {
    sock: Arc<Sock>,
}

impl TcpStream {
    pub fn connect<A: ToSocketAddrs>(address: A) -> io::Result<TcpStream> {
        each_addr(address, |address| TcpStream::connect_to(address, 0))
    }

    pub fn connect_timeout(address: &SocketAddr, timeout: Duration) -> io::Result<TcpStream> {
        if timeout.is_zero() {
            return Err(zero_timeout());
        }
        TcpStream::connect_to(address, micros(timeout))
    }

    fn connect_to(address: &SocketAddr, timeout: u64) -> io::Result<TcpStream> {
        let sock = Sock::new(family_of(address), abi::SOCK_STREAM)?;
        sock.connect(address, timeout)?;
        Ok(TcpStream { sock: Arc::new(sock) })
    }

    pub fn set_read_timeout(&self, timeout: Option<Duration>) -> io::Result<()> {
        Sock::set_timeout(&self.sock.read_timeout, timeout)
    }

    pub fn set_write_timeout(&self, timeout: Option<Duration>) -> io::Result<()> {
        Sock::set_timeout(&self.sock.write_timeout, timeout)
    }

    pub fn read_timeout(&self) -> io::Result<Option<Duration>> {
        Ok(timeout_of(self.sock.read_timeout.load(Ordering::Relaxed)))
    }

    pub fn write_timeout(&self) -> io::Result<Option<Duration>> {
        Ok(timeout_of(self.sock.write_timeout.load(Ordering::Relaxed)))
    }

    pub fn peek(&self, buf: &mut [u8]) -> io::Result<usize> {
        self.sock.recv(buf, abi::MSG_PEEK, false).map(|(got, _)| got)
    }

    pub fn read(&self, buf: &mut [u8]) -> io::Result<usize> {
        self.sock.recv(buf, 0, false).map(|(got, _)| got)
    }

    pub fn read_buf(&self, cursor: BorrowedCursor<'_, u8>) -> io::Result<()> {
        crate::io::default_read_buf(|buf| self.read(buf), cursor)
    }

    pub fn read_vectored(&self, bufs: &mut [IoSliceMut<'_>]) -> io::Result<usize> {
        crate::io::default_read_vectored(|buf| self.read(buf), bufs)
    }

    pub fn is_read_vectored(&self) -> bool {
        false
    }

    pub fn write(&self, buf: &[u8]) -> io::Result<usize> {
        self.sock.send(buf, None)
    }

    pub fn write_vectored(&self, bufs: &[IoSlice<'_>]) -> io::Result<usize> {
        crate::io::default_write_vectored(|buf| self.write(buf), bufs)
    }

    pub fn is_write_vectored(&self) -> bool {
        false
    }

    pub fn peer_addr(&self) -> io::Result<SocketAddr> {
        self.sock.name(true)
    }

    pub fn socket_addr(&self) -> io::Result<SocketAddr> {
        self.sock.name(false)
    }

    pub fn shutdown(&self, how: Shutdown) -> io::Result<()> {
        let how = match how {
            Shutdown::Read => abi::SHUT_RD,
            Shutdown::Write => abi::SHUT_WR,
            Shutdown::Both => abi::SHUT_RDWR,
        };
        let fd = self.sock.fd;
        // SAFETY: the base, on its task.
        once(move |sb| check(sb, unsafe { abi::shutdown(sb, fd, how) }).map(drop))
    }

    pub fn duplicate(&self) -> io::Result<TcpStream> {
        Ok(TcpStream { sock: self.sock.clone() })
    }

    pub fn set_linger(&self, linger: Option<Duration>) -> io::Result<()> {
        let (on, seconds) = match linger {
            None => (0i32, 0i32),
            Some(time) if time.is_zero() => (1, 0),
            Some(_) => {
                return Err(io::const_error!(
                    io::ErrorKind::Unsupported,
                    "a linger with a time, which PowerOS's std does not wait for: only None or a reset (zero)",
                ));
            }
        };
        let mut value = [0u8; 8];
        value[..4].copy_from_slice(&on.to_ne_bytes());
        value[4..].copy_from_slice(&seconds.to_ne_bytes());
        self.sock.set_option(abi::SOL_SOCKET, abi::SO_LINGER, &value)
    }

    pub fn linger(&self) -> io::Result<Option<Duration>> {
        let value = self.sock.get_option::<8>(abi::SOL_SOCKET, abi::SO_LINGER)?;
        let on = i32::from_ne_bytes([value[0], value[1], value[2], value[3]]);
        let seconds = i32::from_ne_bytes([value[4], value[5], value[6], value[7]]);
        Ok((on != 0).then(|| Duration::from_secs(seconds.max(0) as u64)))
    }

    pub fn set_keepalive(&self, keepalive: bool) -> io::Result<()> {
        self.sock.set_int(abi::SOL_SOCKET, abi::SO_KEEPALIVE, keepalive as i32)
    }

    pub fn keepalive(&self) -> io::Result<bool> {
        self.sock.get_int(abi::SOL_SOCKET, abi::SO_KEEPALIVE).map(|on| on != 0)
    }

    pub fn set_nodelay(&self, nodelay: bool) -> io::Result<()> {
        self.sock.set_int(abi::IPPROTO_TCP, abi::TCP_NODELAY, nodelay as i32)
    }

    pub fn nodelay(&self) -> io::Result<bool> {
        self.sock.get_int(abi::IPPROTO_TCP, abi::TCP_NODELAY).map(|on| on != 0)
    }

    pub fn set_ttl(&self, _: u32) -> io::Result<()> {
        Err(no_ttl())
    }

    pub fn ttl(&self) -> io::Result<u32> {
        Err(no_ttl())
    }

    pub fn set_hop_limit_v6(&self, limit: u8) -> io::Result<()> {
        self.sock.set_hop_limit_v6(abi::IPV6_UNICAST_HOPS, limit)
    }

    pub fn hop_limit_v6(&self) -> io::Result<u8> {
        self.sock.hop_limit_v6(abi::IPV6_UNICAST_HOPS)
    }

    pub fn take_error(&self) -> io::Result<Option<io::Error>> {
        self.sock.take_error()
    }

    pub fn set_nonblocking(&self, nonblocking: bool) -> io::Result<()> {
        self.sock.set_nonblocking(nonblocking)
    }
}

impl fmt::Debug for TcpStream {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        let mut out = f.debug_struct("TcpStream");
        if let Ok(address) = self.socket_addr() {
            out.field("addr", &address);
        }
        if let Ok(peer) = self.peer_addr() {
            out.field("peer", &peer);
        }
        out.field("fd", &self.sock.fd).finish()
    }
}

pub struct TcpListener {
    sock: Arc<Sock>,
}

impl TcpListener {
    pub fn bind<A: ToSocketAddrs>(address: A) -> io::Result<TcpListener> {
        each_addr(address, |address| {
            let sock = Sock::new(family_of(address), abi::SOCK_STREAM)?;
            // As on Unix: a port whose last connection is still in
            // TIME_WAIT may be listened on again.
            sock.set_int(abi::SOL_SOCKET, abi::SO_REUSEADDR, 1)?;
            sock.bind(address)?;
            let fd = sock.fd;
            // SAFETY: the base, on its task.
            once(move |sb| check(sb, unsafe { abi::listen(sb, fd, 128) }).map(drop))?;
            Ok(TcpListener { sock: Arc::new(sock) })
        })
    }

    pub fn socket_addr(&self) -> io::Result<SocketAddr> {
        self.sock.name(false)
    }

    pub fn accept(&self) -> io::Result<(TcpStream, SocketAddr)> {
        let listener = self.sock.fd;
        let (fd, raw, length) = waiting(&self.sock, Interest::Read, 0, |sb| {
            let mut raw = abi::SockAddr::new();
            let mut length = raw.bytes.len() as u32;
            // SAFETY: the base, on its task; room for an address.
            let fd = check(sb, unsafe { abi::accept(sb, listener, &mut raw, &mut length) })?;
            nonblocking(sb, fd)?;
            Ok((fd, raw, length))
        })?;
        let stream = TcpStream { sock: Arc::new(Sock::of(fd, self.sock.family)) };
        let peer = address_of(&raw.bytes[..(length as usize).min(raw.bytes.len())])?;
        Ok((stream, peer))
    }

    pub fn duplicate(&self) -> io::Result<TcpListener> {
        Ok(TcpListener { sock: self.sock.clone() })
    }

    pub fn set_ttl(&self, _: u32) -> io::Result<()> {
        Err(no_ttl())
    }

    pub fn ttl(&self) -> io::Result<u32> {
        Err(no_ttl())
    }

    pub fn set_hop_limit_v6(&self, limit: u8) -> io::Result<()> {
        self.sock.set_hop_limit_v6(abi::IPV6_UNICAST_HOPS, limit)
    }

    pub fn hop_limit_v6(&self) -> io::Result<u8> {
        self.sock.hop_limit_v6(abi::IPV6_UNICAST_HOPS)
    }

    pub fn set_only_v6(&self, only: bool) -> io::Result<()> {
        self.sock.set_int(abi::IPPROTO_IPV6, abi::IPV6_V6ONLY, only as i32)
    }

    pub fn only_v6(&self) -> io::Result<bool> {
        self.sock.get_int(abi::IPPROTO_IPV6, abi::IPV6_V6ONLY).map(|on| on != 0)
    }

    pub fn take_error(&self) -> io::Result<Option<io::Error>> {
        self.sock.take_error()
    }

    pub fn set_nonblocking(&self, nonblocking: bool) -> io::Result<()> {
        self.sock.set_nonblocking(nonblocking)
    }
}

impl fmt::Debug for TcpListener {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        let mut out = f.debug_struct("TcpListener");
        if let Ok(address) = self.socket_addr() {
            out.field("addr", &address);
        }
        out.field("fd", &self.sock.fd).finish()
    }
}

// --- UDP -------------------------------------------------------------------------

pub struct UdpSocket {
    sock: Arc<Sock>,
}

impl UdpSocket {
    pub fn bind<A: ToSocketAddrs>(address: A) -> io::Result<UdpSocket> {
        each_addr(address, |address| {
            let sock = Sock::new(family_of(address), abi::SOCK_DGRAM)?;
            sock.bind(address)?;
            Ok(UdpSocket { sock: Arc::new(sock) })
        })
    }

    pub fn peer_addr(&self) -> io::Result<SocketAddr> {
        self.sock.name(true)
    }

    pub fn socket_addr(&self) -> io::Result<SocketAddr> {
        self.sock.name(false)
    }

    pub fn recv_from(&self, buf: &mut [u8]) -> io::Result<(usize, SocketAddr)> {
        let (got, from) = self.sock.recv(buf, 0, true)?;
        Ok((got, from.unwrap()))
    }

    pub fn peek_from(&self, buf: &mut [u8]) -> io::Result<(usize, SocketAddr)> {
        let (got, from) = self.sock.recv(buf, abi::MSG_PEEK, true)?;
        Ok((got, from.unwrap()))
    }

    pub fn send_to(&self, buf: &[u8], to: &SocketAddr) -> io::Result<usize> {
        self.sock.send(buf, Some(to))
    }

    pub fn duplicate(&self) -> io::Result<UdpSocket> {
        Ok(UdpSocket { sock: self.sock.clone() })
    }

    pub fn set_read_timeout(&self, timeout: Option<Duration>) -> io::Result<()> {
        Sock::set_timeout(&self.sock.read_timeout, timeout)
    }

    pub fn set_write_timeout(&self, timeout: Option<Duration>) -> io::Result<()> {
        Sock::set_timeout(&self.sock.write_timeout, timeout)
    }

    pub fn read_timeout(&self) -> io::Result<Option<Duration>> {
        Ok(timeout_of(self.sock.read_timeout.load(Ordering::Relaxed)))
    }

    pub fn write_timeout(&self) -> io::Result<Option<Duration>> {
        Ok(timeout_of(self.sock.write_timeout.load(Ordering::Relaxed)))
    }

    pub fn set_broadcast(&self, broadcast: bool) -> io::Result<()> {
        self.sock.set_int(abi::SOL_SOCKET, abi::SO_BROADCAST, broadcast as i32)
    }

    pub fn broadcast(&self) -> io::Result<bool> {
        self.sock.get_int(abi::SOL_SOCKET, abi::SO_BROADCAST).map(|on| on != 0)
    }

    pub fn set_multicast_loop_v4(&self, on: bool) -> io::Result<()> {
        self.sock.set_int(abi::IPPROTO_IP, abi::IP_MULTICAST_LOOP, on as i32)
    }

    pub fn multicast_loop_v4(&self) -> io::Result<bool> {
        self.sock.get_int(abi::IPPROTO_IP, abi::IP_MULTICAST_LOOP).map(|on| on != 0)
    }

    pub fn set_multicast_ttl_v4(&self, ttl: u32) -> io::Result<()> {
        self.sock.set_int(abi::IPPROTO_IP, abi::IP_MULTICAST_TTL, ttl as i32)
    }

    pub fn multicast_ttl_v4(&self) -> io::Result<u32> {
        self.sock.get_int(abi::IPPROTO_IP, abi::IP_MULTICAST_TTL).map(|ttl| ttl as u32)
    }

    pub fn set_multicast_loop_v6(&self, on: bool) -> io::Result<()> {
        self.sock.set_int(abi::IPPROTO_IPV6, abi::IPV6_MULTICAST_LOOP, on as i32)
    }

    pub fn multicast_loop_v6(&self) -> io::Result<bool> {
        self.sock.get_int(abi::IPPROTO_IPV6, abi::IPV6_MULTICAST_LOOP).map(|on| on != 0)
    }

    fn membership_v4(&self, option: i32, group: &Ipv4Addr, interface: &Ipv4Addr) -> io::Result<()> {
        let mut request = [0u8; 8];
        request[..4].copy_from_slice(&group.octets());
        request[4..].copy_from_slice(&interface.octets());
        self.sock.set_option(abi::IPPROTO_IP, option, &request)
    }

    fn membership_v6(&self, option: i32, group: &Ipv6Addr, interface: u32) -> io::Result<()> {
        let mut request = [0u8; 20];
        request[..16].copy_from_slice(&group.octets());
        request[16..].copy_from_slice(&interface.to_ne_bytes());
        self.sock.set_option(abi::IPPROTO_IPV6, option, &request)
    }

    pub fn join_multicast_v4(&self, group: &Ipv4Addr, interface: &Ipv4Addr) -> io::Result<()> {
        self.membership_v4(abi::IP_ADD_MEMBERSHIP, group, interface)
    }

    pub fn join_multicast_v6(&self, group: &Ipv6Addr, interface: u32) -> io::Result<()> {
        self.membership_v6(abi::IPV6_JOIN_GROUP, group, interface)
    }

    pub fn leave_multicast_v4(&self, group: &Ipv4Addr, interface: &Ipv4Addr) -> io::Result<()> {
        self.membership_v4(abi::IP_DROP_MEMBERSHIP, group, interface)
    }

    pub fn leave_multicast_v6(&self, group: &Ipv6Addr, interface: u32) -> io::Result<()> {
        self.membership_v6(abi::IPV6_LEAVE_GROUP, group, interface)
    }

    pub fn set_ttl(&self, _: u32) -> io::Result<()> {
        Err(no_ttl())
    }

    pub fn ttl(&self) -> io::Result<u32> {
        Err(no_ttl())
    }

    pub fn set_hop_limit_v6(&self, limit: u8) -> io::Result<()> {
        self.sock.set_hop_limit_v6(abi::IPV6_UNICAST_HOPS, limit)
    }

    pub fn hop_limit_v6(&self) -> io::Result<u8> {
        self.sock.hop_limit_v6(abi::IPV6_UNICAST_HOPS)
    }

    pub fn set_multicast_hop_limit_v6(&self, limit: u8) -> io::Result<()> {
        self.sock.set_hop_limit_v6(abi::IPV6_MULTICAST_HOPS, limit)
    }

    pub fn multicast_hop_limit_v6(&self) -> io::Result<u8> {
        self.sock.hop_limit_v6(abi::IPV6_MULTICAST_HOPS)
    }

    pub fn take_error(&self) -> io::Result<Option<io::Error>> {
        self.sock.take_error()
    }

    pub fn set_nonblocking(&self, nonblocking: bool) -> io::Result<()> {
        self.sock.set_nonblocking(nonblocking)
    }

    pub fn recv(&self, buf: &mut [u8]) -> io::Result<usize> {
        self.sock.recv(buf, 0, false).map(|(got, _)| got)
    }

    pub fn peek(&self, buf: &mut [u8]) -> io::Result<usize> {
        self.sock.recv(buf, abi::MSG_PEEK, false).map(|(got, _)| got)
    }

    pub fn send(&self, buf: &[u8]) -> io::Result<usize> {
        self.sock.send(buf, None)
    }

    pub fn connect<A: ToSocketAddrs>(&self, address: A) -> io::Result<()> {
        each_addr(address, |address| self.sock.connect(address, 0))
    }
}

impl fmt::Debug for UdpSocket {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        let mut out = f.debug_struct("UdpSocket");
        if let Ok(address) = self.socket_addr() {
            out.field("addr", &address);
        }
        out.field("fd", &self.sock.fd).finish()
    }
}

// --- names ---------------------------------------------------------------------

pub struct LookupHost {
    addresses: vec::IntoIter<SocketAddr>,
}

impl Iterator for LookupHost {
    type Item = SocketAddr;
    fn next(&mut self) -> Option<SocketAddr> {
        self.addresses.next()
    }
}

/// bsdsocket.library opened on the caller's task, for one call, and
/// closed after: `call` with its base.
pub(crate) fn with_own_base<T>(call: impl FnOnce(abi::Base) -> io::Result<T>) -> io::Result<T> {
    // The main task does not leave with the library open.
    let _stay = exit::stay();
    // SAFETY: a library, by its name.
    let sb = unsafe { abi::open_library(abi::BSDSOCKET_NAME, 1) };
    if sb.is_null() {
        return Err(io::const_error!(io::ErrorKind::Unsupported, "bsdsocket.library could not be opened"));
    }
    let answer = call(sb);
    // SAFETY: opened above, on this task.
    unsafe { abi::close_library(sb) };
    answer
}

/// What GetAddrInfo's EAI_* code says.
fn lookup_failed(code: i32) -> io::Error {
    let why = match code {
        2 => "no name server answered",
        4 => "no name server to ask, or an answer that made no sense",
        6 => "out of memory",
        8 => "no such host is known",
        _ => "the lookup failed",
    };
    io::Error::new(io::ErrorKind::Uncategorized, crate::format!("failed to look up address information: {why}"))
}

pub fn lookup_host(host: &str, port: u16) -> io::Result<LookupHost> {
    let node = CString::new(host).map_err(|_| io::const_error!(io::ErrorKind::InvalidInput, "a host name with a NUL in it"))?;
    with_own_base(|sb| {
        // One entry per address: the stream's.
        let hints = abi::AddrInfo {
            flags: 0,
            family: abi::AF_UNSPEC as i32,
            socktype: abi::SOCK_STREAM,
            protocol: 0,
            addrlen: 0,
            canonname: ptr::null_mut(),
            addr: ptr::null_mut(),
            next: ptr::null_mut(),
        };
        let mut list = ptr::null_mut();
        // SAFETY: the base, on its task; a C string and the hints.
        let code = unsafe { abi::get_addr_info(sb, node.as_ptr().cast(), ptr::null(), &hints, &mut list) };
        let mut addresses = Vec::new();
        let mut at = list;
        while !at.is_null() {
            // SAFETY: an entry of the list GetAddrInfo made, its address
            // `addrlen` bytes.
            let entry = unsafe { &*at };
            if !entry.addr.is_null() {
                let bytes = unsafe { slice::from_raw_parts(entry.addr.cast::<u8>(), entry.addrlen as usize) };
                if let Ok(mut address) = address_of(bytes) {
                    address.set_port(port);
                    addresses.push(address);
                }
            }
            at = entry.next;
        }
        if !list.is_null() {
            // SAFETY: the list GetAddrInfo made, given back once.
            unsafe { abi::free_addr_info(sb, list) };
        }
        if code != 0 {
            return Err(lookup_failed(code));
        }
        Ok(LookupHost { addresses: addresses.into_iter() })
    })
}

// --- raw sockets and polls (std::os::poweros::net) ------------------------------

macro_rules! raw_sockets {
    ($($kind:ident),*) => {$(
        impl $kind {
            /// The descriptor, in the net task's table.
            pub fn raw_socket(&self) -> i32 {
                self.sock.fd
            }

            /// A descriptor of the net task's table as this kind of
            /// socket, which closes it when it is dropped.
            pub fn from_raw_socket(fd: i32) -> $kind {
                $kind { sock: Arc::new(Sock::of_raw(fd)) }
            }

            /// The descriptor, no longer closed by std; a clone
            /// (`try_clone`) shares it, and is the caller's to keep from
            /// using it once it is closed.
            pub fn into_raw_socket(self) -> i32 {
                Sock::into_raw(self.sock)
            }
        }
    )*};
}

raw_sockets!(TcpStream, TcpListener, UdpSocket);

/// `call` on the net task, with its library base.
pub fn on_net_task<T: Send>(call: impl FnOnce(abi::Base) -> T + Send) -> io::Result<T> {
    once(|sb| Ok(call(sb)))
}

/// `attempt` on the net task, and again each time socket `fd` is ready
/// for reading (or writing, `write`), until it no longer answers
/// EWOULDBLOCK, or `timeout` has passed: then `WouldBlock`, as a call out
/// of time answers.
pub fn when_ready<T: Send>(
    fd: i32,
    write: bool,
    timeout: Option<Duration>,
    mut attempt: impl FnMut(abi::Base) -> Result<T, i32> + Send,
) -> io::Result<T> {
    let interest = if write { Interest::Write } else { Interest::Read };
    let deadline = timeout.map(|timeout| abi::uptime_us().saturating_add(micros(timeout)));
    let mut answer: Option<io::Result<T>> = None;
    server::run(deadline, &mut |sb, event| {
        answer = Some(match event {
            Event::First | Event::Ready => match attempt(sb) {
                Err(abi::EWOULDBLOCK) => return Step::Wait(fd, interest),
                done => done.map_err(os_error),
            },
            Event::TimedOut => Err(os_error(abi::EWOULDBLOCK)),
            Event::Ending => Err(server::ending()),
        });
        Step::Done
    })?;
    answer.unwrap_or_else(|| Err(server::ending()))
}

/// A socket a poll asks about: what it waits for, and what it found.
#[derive(Clone, Copy, Debug)]
pub struct PollEntry {
    pub fd: i32,
    pub read: bool,
    pub write: bool,
    pub readable: bool,
    pub writable: bool,
}

/// One wait on many sockets, which another thread may end (`wake`).
pub struct Poller {
    woken: AtomicBool,
}

impl Poller {
    pub const fn new() -> Poller {
        Poller { woken: AtomicBool::new(false) }
    }

    /// The poll waiting now, or the next one, ended.
    pub fn wake(&self) {
        self.woken.store(true, Ordering::Release);
        server::wake();
    }

    /// Until one of `entries` is ready for what it waits for, `wake` is
    /// called, or `timeout` has passed (none: no end; zero: a look, no
    /// wait): how many are ready, each marked.
    pub fn poll(&self, entries: &mut [PollEntry], timeout: Option<Duration>) -> io::Result<usize> {
        let mut list = Vec::with_capacity(entries.len() * 2);
        for entry in entries.iter_mut() {
            entry.readable = false;
            entry.writable = false;
            if entry.read {
                list.push((entry.fd, Interest::Read));
            }
            if entry.write {
                list.push((entry.fd, Interest::Write));
            }
        }
        if list.iter().any(|&(fd, _)| !(0..abi::FD_SETSIZE as i32).contains(&fd)) {
            return Err(io::const_error!(io::ErrorKind::InvalidInput, "a socket past what a poll's set holds"));
        }
        let look = timeout.is_some_and(|timeout| timeout.is_zero());
        let deadline = timeout.filter(|timeout| !timeout.is_zero()).map(|timeout| abi::uptime_us().saturating_add(micros(timeout)));
        let list = &list[..];
        let woken = &self.woken;
        let mut answer: Option<io::Result<(abi::FdSet, abi::FdSet)>> = None;
        server::run_woken(deadline, woken, &mut |sb, event| {
            answer = Some(match event {
                Event::First | Event::Ready => {
                    let (read, write, count) = ready_now(sb, list);
                    if count == 0 && !woken.swap(false, Ordering::AcqRel) && !look {
                        return Step::WaitAny(list);
                    }
                    Ok((read, write))
                }
                Event::TimedOut => Ok((abi::FdSet::new(), abi::FdSet::new())),
                Event::Ending => Err(server::ending()),
            });
            Step::Done
        })?;
        let (read, write) = answer.unwrap_or_else(|| Err(server::ending()))?;
        let mut ready = 0;
        for entry in entries.iter_mut() {
            entry.readable = entry.read && read.has(entry.fd);
            entry.writable = entry.write && write.has(entry.fd);
            ready += (entry.readable || entry.writable) as usize;
        }
        Ok(ready)
    }
}

/// Which of `list` are ready now, and how many: a WaitSelect that does
/// not wait. A socket the library refuses in a set - closed, say - is
/// taken as ready, for its read or write to tell why.
fn ready_now(sb: abi::Base, list: &[(i32, Interest)]) -> (abi::FdSet, abi::FdSet, usize) {
    let select = |each: &[(i32, Interest)], read: &mut abi::FdSet, write: &mut abi::FdSet| {
        let mut count = 0;
        for &(fd, interest) in each {
            match interest {
                Interest::Read => read.set(fd),
                Interest::Write => write.set(fd),
            }
            count = count.max(fd + 1);
        }
        let mut time = abi::TimeVal { secs: 0, micro: 0 };
        let mut signals = 0u32;
        // SAFETY: the base, on its task; its sets and its time.
        unsafe { abi::wait_select(sb, count, read, write, &mut time, &mut signals) }
    };
    let (mut read, mut write) = (abi::FdSet::new(), abi::FdSet::new());
    let ready = select(list, &mut read, &mut write);
    if ready >= 0 {
        return (read, write, ready as usize);
    }
    let (mut read, mut write, mut count) = (abi::FdSet::new(), abi::FdSet::new(), 0);
    for &(fd, interest) in list {
        let (mut one_read, mut one_write) = (abi::FdSet::new(), abi::FdSet::new());
        let answer = select(&[(fd, interest)], &mut one_read, &mut one_write);
        let set = if interest == Interest::Read { &mut read } else { &mut write };
        if answer != 0 {
            set.set(fd);
            count += 1;
        }
    }
    (read, write, count)
}
