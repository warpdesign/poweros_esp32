# PowerOS's overlay ports

vcpkg's own ports, as they are at Ladybird's baseline, changed for what a
Linux system has and PowerOS has not. `scripts/build-ladybird-deps.sh`
takes these before Ladybird's overlay ports and vcpkg's.

- `ncurses` - `libncurses.a` beside `libncursesw.a`, as a Linux system
  has libncurses for ncursesw, and its headers in include/ as well:
  what libedit links with and includes.
- `libedit` - ncurses among its dependencies, so it is built first; on
  Linux vcpkg takes the system's.
