//! PowerOS's sockets as they are under `std::net`, for what std has no
//! function for: a crate's own socket calls (socket2's), and one wait on
//! many sockets (mio's poll, so tokio's `net`).
//!
//! A socket is a descriptor in the table of one task of std's, the net
//! task: a bsdsocket.library base is its opener's task's own, and std
//! makes every socket call there. A descriptor ([`RawSocket`]) means
//! something only there, so a call of one's own is made there too -
//! [`on_net_task`], with the base, or [`when_ready`] for one that would
//! wait. The net task waits for nothing itself: every socket on it is
//! non-blocking (`FIONBIO`) - one made with [`raw::socket`] must be made
//! so before anything waits on it - and a call that would wait answers
//! `EWOULDBLOCK`, to be made again when the socket is ready.
//!
//! A [`Poller`] waits until any of several sockets is ready, or another
//! thread wakes it.

#![stable(feature = "rust1", since = "1.0.0")]

use crate::ffi::c_void;
use crate::io;
use crate::net::{TcpListener, TcpStream, UdpSocket};
use crate::sys::net as imp;
use crate::sys::{AsInner, FromInner, IntoInner, abi};
use crate::time::Duration;

/// A socket's descriptor in the net task's table.
#[stable(feature = "rust1", since = "1.0.0")]
pub type RawSocket = i32;

/// A socket's descriptor.
#[stable(feature = "rust1", since = "1.0.0")]
pub trait AsRawSocket {
    /// The descriptor, which this still owns.
    #[stable(feature = "rust1", since = "1.0.0")]
    fn as_raw_socket(&self) -> RawSocket;
}

/// A socket made from a descriptor.
#[stable(feature = "rust1", since = "1.0.0")]
pub trait FromRawSocket {
    /// The socket that owns `socket` from now on, and closes it when it
    /// is dropped.
    ///
    /// # Safety
    ///
    /// `socket` is an open descriptor of the net task's table, of this
    /// kind of socket, non-blocking, and owned by nothing else.
    #[stable(feature = "rust1", since = "1.0.0")]
    unsafe fn from_raw_socket(socket: RawSocket) -> Self;
}

/// A socket's descriptor, given up.
#[stable(feature = "rust1", since = "1.0.0")]
pub trait IntoRawSocket {
    /// The descriptor, the caller's to close. A clone made with
    /// `try_clone` shares it, and is the caller's to keep from using it
    /// once it is closed.
    #[stable(feature = "rust1", since = "1.0.0")]
    fn into_raw_socket(self) -> RawSocket;
}

macro_rules! raw_socket {
    ($($kind:ident),*) => {$(
        #[stable(feature = "rust1", since = "1.0.0")]
        impl AsRawSocket for $kind {
            fn as_raw_socket(&self) -> RawSocket {
                self.as_inner().raw_socket()
            }
        }

        #[stable(feature = "rust1", since = "1.0.0")]
        impl FromRawSocket for $kind {
            unsafe fn from_raw_socket(socket: RawSocket) -> $kind {
                $kind::from_inner(imp::$kind::from_raw_socket(socket))
            }
        }

        #[stable(feature = "rust1", since = "1.0.0")]
        impl IntoRawSocket for $kind {
            fn into_raw_socket(self) -> RawSocket {
                self.into_inner().into_raw_socket()
            }
        }
    )*};
}

raw_socket!(TcpStream, TcpListener, UdpSocket);

/// `call` made on the net task, with its bsdsocket.library base: what it
/// answers. It must not wait - the net task goes on with every other
/// socket only when it returns.
///
/// An error is the net task's: the library could not be opened, or the
/// program is ending.
#[stable(feature = "rust1", since = "1.0.0")]
pub fn on_net_task<T: Send>(call: impl FnOnce(*mut c_void) -> T + Send) -> io::Result<T> {
    imp::on_net_task(call)
}

/// What a socket is waited for.
#[stable(feature = "rust1", since = "1.0.0")]
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Interest {
    /// Data to read, a connection to accept, or the end.
    #[stable(feature = "rust1", since = "1.0.0")]
    Readable,
    /// Room to write, or a connection made.
    #[stable(feature = "rust1", since = "1.0.0")]
    Writable,
}

/// `attempt` made on the net task, with its base, and again each time
/// `socket` is ready as `interest` says, until it answers other than
/// `Err(EWOULDBLOCK)` (35): its answer, an error number as an
/// `io::Error`. After `timeout`, `WouldBlock`.
///
/// It is how a call that waits is made: `accept`, `connect` and `recv`
/// on a non-blocking socket answer EWOULDBLOCK (`connect`: EINPROGRESS,
/// then the socket is writable once it is connected), and the net task
/// goes on with every other socket meanwhile.
#[stable(feature = "rust1", since = "1.0.0")]
pub fn when_ready<T: Send>(
    socket: RawSocket,
    interest: Interest,
    timeout: Option<Duration>,
    attempt: impl FnMut(*mut c_void) -> Result<T, i32> + Send,
) -> io::Result<T> {
    imp::when_ready(socket, interest == Interest::Writable, timeout, attempt)
}

/// A socket a [`Poller`] waits for, and what it found.
#[stable(feature = "rust1", since = "1.0.0")]
#[repr(transparent)]
#[derive(Clone, Copy, Debug)]
pub struct PollSocket(imp::PollEntry);

impl PollSocket {
    /// `socket`, waited for to be readable, writable, or either.
    #[stable(feature = "rust1", since = "1.0.0")]
    pub fn new(socket: RawSocket, readable: bool, writable: bool) -> PollSocket {
        PollSocket(imp::PollEntry { fd: socket, read: readable, write: writable, readable: false, writable: false })
    }

    /// The socket.
    #[stable(feature = "rust1", since = "1.0.0")]
    pub fn socket(&self) -> RawSocket {
        self.0.fd
    }

    /// Whether the last poll found it readable: data, a connection, the
    /// end, or an error.
    #[stable(feature = "rust1", since = "1.0.0")]
    pub fn is_readable(&self) -> bool {
        self.0.readable
    }

    /// Whether the last poll found it writable: room, a connection made,
    /// or an error.
    #[stable(feature = "rust1", since = "1.0.0")]
    pub fn is_writable(&self) -> bool {
        self.0.writable
    }
}

/// One wait on many sockets, which another thread may end.
///
/// A poll looks at its sockets as they are (level, not edge): one still
/// readable is found readable again. A socket the library no longer
/// knows - closed meanwhile - is found ready, for its read or write to
/// say why.
#[stable(feature = "rust1", since = "1.0.0")]
pub struct Poller(imp::Poller);

impl Poller {
    #[stable(feature = "rust1", since = "1.0.0")]
    #[rustc_const_stable(feature = "rust1", since = "1.0.0")]
    pub const fn new() -> Poller {
        Poller(imp::Poller::new())
    }

    /// Until one of `sockets` is ready for what it is waited for,
    /// [`wake`](Poller::wake) is called, or `timeout` has passed (`None`:
    /// no end; zero: a look, no wait): how many are ready, each marked.
    /// A socket past the 256 a poll's set holds is refused.
    #[stable(feature = "rust1", since = "1.0.0")]
    pub fn poll(&self, sockets: &mut [PollSocket], timeout: Option<Duration>) -> io::Result<usize> {
        // SAFETY: PollSocket is its entry alone (repr(transparent)).
        let entries = unsafe { &mut *(sockets as *mut [PollSocket] as *mut [imp::PollEntry]) };
        self.0.poll(entries, timeout)
    }

    /// The poll waiting now ended, or else the next one, at once: from
    /// any thread.
    #[stable(feature = "rust1", since = "1.0.0")]
    pub fn wake(&self) {
        self.0.wake()
    }
}

#[stable(feature = "rust1", since = "1.0.0")]
impl Default for Poller {
    fn default() -> Poller {
        Poller::new()
    }
}

/// bsdsocket.library's calls (sdk/fd/bsdsocket_lib.fd), with the net
/// task's base: on the net task alone ([`on_net_task`], [`when_ready`]).
/// An address is a `sockaddr_in` or `sockaddr_in6`, its length first
/// (BSD's layout); a call answers -1 and leaves its error in
/// [`errno`](raw::errno).
///
/// # Safety
///
/// Each is the library's call: the base the net task gave, on the net
/// task, and pointers to as much as the call reads or writes.
#[stable(feature = "rust1", since = "1.0.0")]
#[allow(missing_docs)]
pub mod raw {
    use super::abi;
    use crate::ffi::c_void;

    #[stable(feature = "rust1", since = "1.0.0")]
    pub unsafe fn socket(base: *mut c_void, domain: i32, kind: i32, protocol: i32) -> i32 {
        // SAFETY: the caller's.
        unsafe { abi::socket(base, domain, kind, protocol) }
    }

    #[stable(feature = "rust1", since = "1.0.0")]
    pub unsafe fn bind(base: *mut c_void, socket: i32, address: *const c_void, length: u32) -> i32 {
        // SAFETY: the caller's.
        unsafe { abi::bind(base, socket, address.cast(), length) }
    }

    #[stable(feature = "rust1", since = "1.0.0")]
    pub unsafe fn connect(base: *mut c_void, socket: i32, address: *const c_void, length: u32) -> i32 {
        // SAFETY: the caller's.
        unsafe { abi::connect(base, socket, address.cast(), length) }
    }

    #[stable(feature = "rust1", since = "1.0.0")]
    pub unsafe fn listen(base: *mut c_void, socket: i32, backlog: i32) -> i32 {
        // SAFETY: the caller's.
        unsafe { abi::listen(base, socket, backlog) }
    }

    #[stable(feature = "rust1", since = "1.0.0")]
    pub unsafe fn accept(base: *mut c_void, socket: i32, address: *mut c_void, length: *mut u32) -> i32 {
        // SAFETY: the caller's.
        unsafe { abi::accept(base, socket, address.cast(), length) }
    }

    #[stable(feature = "rust1", since = "1.0.0")]
    pub unsafe fn getsockname(base: *mut c_void, socket: i32, address: *mut c_void, length: *mut u32) -> i32 {
        // SAFETY: the caller's.
        unsafe { abi::get_sock_name(base, socket, address.cast(), length) }
    }

    #[stable(feature = "rust1", since = "1.0.0")]
    pub unsafe fn getpeername(base: *mut c_void, socket: i32, address: *mut c_void, length: *mut u32) -> i32 {
        // SAFETY: the caller's.
        unsafe { abi::get_peer_name(base, socket, address.cast(), length) }
    }

    #[stable(feature = "rust1", since = "1.0.0")]
    pub unsafe fn getsockopt(base: *mut c_void, socket: i32, level: i32, option: i32, value: *mut c_void, length: *mut u32) -> i32 {
        // SAFETY: the caller's.
        unsafe { abi::get_sock_opt(base, socket, level, option, value.cast(), length) }
    }

    #[stable(feature = "rust1", since = "1.0.0")]
    pub unsafe fn setsockopt(base: *mut c_void, socket: i32, level: i32, option: i32, value: *const c_void, length: u32) -> i32 {
        // SAFETY: the caller's.
        unsafe { abi::set_sock_opt(base, socket, level, option, value.cast(), length) }
    }

    #[stable(feature = "rust1", since = "1.0.0")]
    pub unsafe fn shutdown(base: *mut c_void, socket: i32, how: i32) -> i32 {
        // SAFETY: the caller's.
        unsafe { abi::shutdown(base, socket, how) }
    }

    #[stable(feature = "rust1", since = "1.0.0")]
    pub unsafe fn close(base: *mut c_void, socket: i32) -> i32 {
        // SAFETY: the caller's.
        unsafe { abi::close_socket(base, socket) }
    }

    #[stable(feature = "rust1", since = "1.0.0")]
    pub unsafe fn ioctl(base: *mut c_void, socket: i32, request: u32, argument: *mut c_void) -> i32 {
        // SAFETY: the caller's.
        unsafe { abi::ioctl_socket(base, socket, request, argument.cast()) }
    }

    /// `length` bytes to `to` (`to_length` long), or to the connected
    /// peer with a null one.
    #[stable(feature = "rust1", since = "1.0.0")]
    pub unsafe fn sendto(base: *mut c_void, socket: i32, data: *const u8, length: u32, flags: u32, to: *const c_void, to_length: u32) -> i32 {
        // SAFETY: the caller's.
        unsafe { abi::send_to(base, socket, data, length, flags, to.cast(), to_length) }
    }

    /// Up to `length` bytes, and who sent them into `from` unless it is
    /// null.
    #[stable(feature = "rust1", since = "1.0.0")]
    pub unsafe fn recvfrom(base: *mut c_void, socket: i32, buffer: *mut u8, length: u32, flags: u32, from: *mut c_void, from_length: *mut u32) -> i32 {
        // SAFETY: the caller's.
        unsafe { abi::recv_from(base, socket, buffer, length, flags, from.cast(), from_length) }
    }

    /// The error number of the base's last call that failed.
    #[stable(feature = "rust1", since = "1.0.0")]
    pub unsafe fn errno(base: *mut c_void) -> i32 {
        // SAFETY: the caller's.
        unsafe { abi::socket_errno(base) }
    }
}
