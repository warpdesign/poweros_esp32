# Ladybird on PowerOS

The Ladybird browser, built for PowerOS on AArch64 and run on a
Raspberry Pi 4B or in QEMU's virt machine. It is two repositories at
commits that go together:

| What | Repository | Branch | Commit |
|---|---|---|---|
| PowerOS, its C/C++ SDK and the Linux layer Ladybird runs on | warpdesign/poweros_esp32 | `ladybird-try` | this one |
| Ladybird with its PowerOS window (`UI/PowerOS`) | warpdesign/ladybird | `poweros` | the `ladybird` submodule's |

`ladybird-try` holds the second as a submodule, so one clone has both at
the right commits.

## What the Mac needs

macOS on Apple silicon (the toolchains and vcpkg's host tools are the
Mac's), about 20 GB free, and:

```sh
brew install llvm lld cmake ninja autoconf autoconf-archive automake libtool nasm pkg-config qemu
curl https://sh.rustup.rs -sSf | sh        # rustup, if it isn't there
```

The rest the scripts fetch themselves, at pinned versions: Zig (`./zig`
downloads it on first use), musl 1.2.6, LLVM's compiler-rt and libc++ at
Homebrew clang's version, Linux's headers, OpenSSL 3.6.5, curl 8.23.0 and
the libraries under it, vcpkg at Ladybird's baseline with everything
Ladybird's `vcpkg.json` lists, Mozilla's root certificates, and the Rust
toolchain Ladybird pins (1.98.0, with its sources).

## Building

```sh
git clone --recurse-submodules -b ladybird-try https://github.com/warpdesign/poweros_esp32.git poweros
cd poweros
scripts/build-ladybird-all.sh --disk ~/ladybird.bin        # for QEMU
```

or, for a board, a folder to serve it from (`<url>` is the address the
board fetches it at):

```sh
scripts/build-ladybird-all.sh ~/cardwork http://<mac>:8000
```

It takes a couple of hours the first time, most of it Ladybird's
dependencies and Ladybird. It can be run again after a failure: what was
built is kept. Its steps, which can be run one by one:

| Step | What it makes |
|---|---|
| `scripts/build-c-toolchain.sh` | the sysroot, `toolchain/c-poweros`: musl, compiler-rt, libunwind, libc++ |
| `scripts/fetch-c-ports.sh` | the ports' sources, `toolchain/c-src/ports` |
| `./zig build c-sysroot` | the PowerOS layer, `libpoweros.a`, into the sysroot |
| `scripts/build-c-ports.sh` | zlib, brotli, zstd, nghttp2, OpenSSL and curl, `toolchain/c-ports` |
| `scripts/build-ladybird-deps.sh` | Ladybird's dependencies by vcpkg, `toolchain/c-vcpkg` |
| `scripts/fetch-certs.sh` | the root certificates, `SYS:Certificates/cert.pem` on the disks |
| `scripts/build-ladybird.sh <targets>` | Ladybird's programs, `ladybird/Build/poweros/bin` |
| `scripts/ladybird-tree.sh` | those as PowerOS runs them: load files, resources, fetch scripts or a disk |

After a change to the layer (`sdk/c/poweros/`), `./zig build c-sysroot`
and a relink: ninja doesn't see `libpoweros.a` change, so delete
`ladybird/Build/poweros/bin/ladybird*` and run `scripts/build-ladybird.sh`
with the same targets as `build-ladybird-all.sh`.

## In QEMU

```sh
./zig build virt64-display -Dc -Dvirt-ui=cocoa -Dvirt-mem=3G -Dvirt-drive=$HOME/ladybird.bin
```

boots PowerOS in a window, with the network and the Ladybird disk as the
volume `Ladybird:` (`-Dvirt-drive` needs an absolute path). In a shell -
the dock's, or the terminal's: `newshell` at its `s3>` prompt - type the
two lines of [Running it](#running-it). QEMU emulates the CPU, so the
first page takes a few minutes.

## On a Raspberry Pi 4B

The board needs PowerOS with the C programs and the certificates
(`-Dc`), and the Raspberry Pi firmware's files, from the `boot/` folder of
[raspberrypi/firmware](https://github.com/raspberrypi/firmware). Its
Wi-Fi needs the radio's firmware on the disk; Ethernet doesn't:

```sh
scripts/fetch-cyw43455.sh                  # Wi-Fi's firmware
scripts/fetch-icons.sh; scripts/fetch-fonts.sh   # optional: the desktop's icons, the fonts
F=<firmware's boot folder>
./zig build card -Dboard=rpi4b -Dc -Dcard-size=1024 -Dboot=$F/start4.elf -Dboot=$F/fixup4.dat \
    -Dboot=$F/bcm2711-rpi-4-b.dtb -Dboot=overlays/disable-bt.dtbo=$F/overlays/disable-bt.dtbo
```

writes `release/card-rpi4b.img` for the card
([install guide](../docs/guides/install.md)). Ladybird goes on its Work:
volume over the network: serve the folder `build-ladybird-all.sh` made,

```sh
cd ~/cardwork && python3 -m http.server 8000
```

and on the Pi, with the network up:

```
C:net/HTTPGet http://<mac>:8000/fetchall.script TO RAM:fetchall.script
Execute RAM:fetchall.script
Assign Ladybird: Work:Ladybird
```

(the assign in `S:User-Startup` keeps it). Later builds:
`fetchbin.script` fetches the programs alone, with ICU's data
(`share/icu/icudt78l.dat`, which the programs map rather than each
holding a copy), after `Delete Work:Ladybird/bin/#?`. A system built again goes on without a new
card: `./zig build package -Dboard=rpi4b -Dc -Dboot=...` makes
`release/package-rpi4b/`; served too, it is installed by

```
Update FROM http://<mac>:8000/package-rpi4b/ BOOT CHECK
Update FROM http://<mac>:8000/package-rpi4b/ BOOT RESTART
```

## Running it

```
SetEnv FONTCONFIG_FILE /Ladybird/share/fontconfig/fonts.conf
Run Ladybird:bin/ladybird --disable-sandbox --temporary-profile --disable-sql-database --disable-http-disk-cache --disable-content-blocker --certificate=/SYS/Certificates/cert.pem
```

A URL at the end opens that page in place of `about:welcome`.

- `--certificate` is the CA bundle `-Dc` puts on the system, for https.
- The other flags turn off what PowerOS doesn't have yet: process
  sandboxing, SQLite's shared file maps (the profile, its database and the
  HTTP disk cache) and the content blocker's lists.

In the window: Ctrl-Q quits, Alt-Left/Right go back and forward, Ctrl-R or
F5 reloads, Ctrl-L goes to the address, Ctrl-T opens a tab, Ctrl-W closes
it, Ctrl-Tab and Ctrl-Shift-Tab turn the tabs, Ctrl-1 to Ctrl-9 pick one.

## Known limits

- About 18 s to the welcome page on the Pi 4B, most of it reading the
  programs from the card. Programs started again share their code.
- No GPU: Skia paints on the CPU, and there is no WebGL.
- No sandbox, no SQLite (so no profile kept), no disk cache.
