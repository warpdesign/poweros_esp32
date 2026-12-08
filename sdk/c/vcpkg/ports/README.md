# PowerOS's overlay ports

vcpkg's own ports, as they are at Ladybird's baseline, changed for what a
Linux system has and PowerOS has not. `scripts/build-ladybird-deps.sh`
takes these before Ladybird's overlay ports and vcpkg's.

- `ncurses` - `libncurses.a` beside `libncursesw.a`, as a Linux system
  has libncurses for ncursesw, and its headers in include/ as well:
  what libedit links with and includes.
- `libedit` - ncurses among its dependencies, so it is built first; on
  Linux vcpkg takes the system's.
- `dbus` - libdbus static (vcpkg's port is dynamic only), without the
  daemon and its tools: PowerOS runs no bus, and libdbus finds none to
  connect to, as on a Linux system without one.
- `openssl` - the CPU's features from getauxval's AT_HWCAP on musl as
  on glibc (`musl-getauxval.patch`), not from instructions tried under
  a SIGILL handler, which PowerOS does not deliver yet.
- `mimalloc` - Ladybird's overlay port, with `MI_LIBC_MUSL` on, so a
  thread's id is a thread-local's address and not TPIDR_EL0, which on
  PowerOS is the exception vectors' scratch and no thread's own; and
  `MI_NO_OPT_ARCH` on, so it is built for the Cortex-A72 as the rest is,
  not for ARMv8.1, whose atomics the Raspberry Pi 4 does not have.
