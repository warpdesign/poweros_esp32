// SPDX-License-Identifier: MIT
//! What every program has: its entry, its `$VER:` string and its panic
//! handler.
//!
//! **The entry.** dos calls a loaded program's `_program_entry` with
//! exec's base and the rest of the command line, on a stack of its own
//! (`CLI_DEFAULT_STACK`, 32 KiB on the 64-bit boards, or what the shell's
//! `Stack` says), and takes what it returns as the command's return code.
//! [`entry!`](crate::entry) writes that function around the program's
//! `main`.
//!
//! **The panic handler.** A panic - a failed check, an index out of
//! bounds, an `unwrap` of None - is a dead-end Guru, `AN_ProgramPanic`,
//! as a Zig program's is (sdk/libs/exec/panic.zig): its text says where
//! and what, and the shell holds the task and asks about it. exec's base
//! comes from what the entry kept - not from `AbsExecBase`, whose address
//! is the board's (0x401F_F000 on the A76 boards, 0x001F_F000 on the
//! Raspberry Pi 4), while the program is the same on every one.

use core::ptr::NonNull;
use core::sync::atomic::{AtomicPtr, Ordering};

use crate::exec::{Exec, ExecBase};

/// exec's base, kept by the entry for the panic handler.
static SYS: AtomicPtr<ExecBase> = AtomicPtr::new(core::ptr::null_mut());

/// exec's base as the entry kept it, null before the entry ran: for what
/// is handed no `Exec`, the allocator and the panic handler.
pub fn sys() -> *mut ExecBase {
    SYS.load(Ordering::Acquire)
}

/// exec kept as the entry keeps it, by a program whose entry is not
/// [`entry!`](crate::entry)'s - a std program, whose std has exec's base
/// (`std::os::poweros::exec_base`): for what is handed no `Exec`, the
/// error texts (`fs::Error`).
pub fn set_exec(exec: &Exec) {
    SYS.store(exec.as_ptr(), Ordering::Release);
}

/// Makes `_program_entry`, which dos starts the program at, calling
/// `$main` with exec and the arguments - the rest of the command line, as
/// the shell gave it - and returning what it does as the return code.
///
/// ```ignore
/// poweros::entry!(main);
///
/// fn main(sys: &poweros::exec::Exec, args: &[u8]) -> i32 {
///     poweros::dos::RETURN_OK
/// }
/// ```
#[macro_export]
macro_rules! entry {
    ($main:path) => {
        #[unsafe(no_mangle)]
        pub unsafe extern "C" fn _program_entry(
            sys: *mut $crate::exec::ExecBase,
            args: *const u8,
            len: usize,
        ) -> i32 {
            let main: fn(&$crate::exec::Exec, &[u8]) -> i32 = $main;
            // SAFETY: what dos hands a program it starts.
            unsafe { $crate::rt::start(sys, args, len, main) }
        }
    };
}

/// Makes the program's `$VER:` string - the name, the version and the
/// date (day.month.year) - which `Version <file>` finds in the load file
/// and the shell's `Version` answers with.
///
/// ```ignore
/// poweros::version!("Hello", "1.0", "26.11.2026");
/// ```
#[macro_export]
macro_rules! version {
    ($name:expr, $version:expr, $date:expr) => {
        #[used]
        #[unsafe(link_section = ".version")]
        static VERSION_TAG: [u8; $crate::rt::version_len(concat!("\0$VER: ", $name, " ", $version, " (", $date, ")\r\n"))] =
            $crate::rt::version_bytes(concat!("\0$VER: ", $name, " ", $version, " (", $date, ")\r\n"));
    };
}

/// The bytes of a `$VER:` string's array: the string and a 0.
#[doc(hidden)]
pub const fn version_len(text: &str) -> usize {
    text.len() + 1
}

/// The `$VER:` string as its array, ending in a 0 as the Zig programs'
/// do.
#[doc(hidden)]
pub const fn version_bytes<const N: usize>(text: &str) -> [u8; N] {
    let mut out = [0u8; N];
    let bytes = text.as_bytes();
    let mut at = 0;
    while at < bytes.len() {
        out[at] = bytes[at];
        at += 1;
    }
    out
}

/// What [`entry!`](crate::entry)'s `_program_entry` does: keeps exec for
/// the panic handler and runs `main`.
///
/// # Safety
///
/// `sys` is exec's base and `args`, `len` the command line - what dos
/// hands `_program_entry`.
#[doc(hidden)]
pub unsafe fn start(sys: *mut ExecBase, args: *const u8, len: usize, main: fn(&Exec, &[u8]) -> i32) -> i32 {
    let Some(base) = NonNull::new(sys) else { return crate::dos::RETURN_FAIL };
    SYS.store(sys, Ordering::Release);
    // SAFETY: the caller's.
    let exec = unsafe { Exec::from_raw(base) };
    let args = if args.is_null() || len == 0 {
        &[][..]
    } else {
        // SAFETY: dos's command line, `len` bytes, which outlives the run.
        unsafe { core::slice::from_raw_parts(args, len) }
    };
    main(&exec, args)
}

/// The panic handler, a program's own: not a std program's, whose std has
/// one.
#[cfg(feature = "rt")]
mod handler {
    use core::ffi::CStr;
    use core::fmt::{self, Write};
    use core::panic::PanicInfo;
    use core::ptr::NonNull;

    use super::sys;
    use crate::exec::{AN_PROGRAM_PANIC, AT_DEAD_END, Exec};

    /// The Guru's text: as many bytes as a Zig program's (panic.zig's
    /// `text_size`), the last a 0.
    const TEXT_SIZE: usize = 112;

    /// A line of text cut at the Guru's width, always ending in a 0.
    struct Text {
        bytes: [u8; TEXT_SIZE],
        len: usize,
    }

    impl Write for Text {
        fn write_str(&mut self, s: &str) -> fmt::Result {
            let room = TEXT_SIZE - 1 - self.len;
            let take = s.len().min(room);
            self.bytes[self.len..self.len + take].copy_from_slice(&s.as_bytes()[..take]);
            self.len += take;
            Ok(())
        }
    }

    #[panic_handler]
    #[inline(never)]
    fn panic(info: &PanicInfo) -> ! {
        // The address the panic came from, for the Guru's second number:
        // exec names the load file it is in and the offset, which addr2line
        // takes on the ELF file. It is in core's panic machinery (panic_fmt),
        // linked into the program, so the file is the program's; the text
        // has the check's own file and line. It is where the handler returns
        // to, past the call: the call itself is 4 bytes before it, which is
        // the address to give addr2line. Read first, before any call
        // changes the link register: without `nomem` the read is not moved
        // past the calls that format the text.
        let from: usize;
        // SAFETY: reads the link register, nothing more.
        unsafe { core::arch::asm!("mov {}, x30", out(reg) from, options(nostack, preserves_flags)) };

        let mut text = Text { bytes: [0; TEXT_SIZE], len: 0 };
        if let Some(at) = info.location() {
            let file = at.file().rsplit('/').next().unwrap_or(at.file());
            let _ = write!(text, "{}:{}: ", file, at.line());
        }
        let _ = write!(text, "{}", info.message());
        text.bytes[text.len] = 0;

        if let Some(base) = NonNull::new(sys()) {
            // SAFETY: what the entry kept, exec's base.
            let exec = unsafe { Exec::from_raw(base) };
            let message = CStr::from_bytes_until_nul(&text.bytes).ok();
            exec.alert_at(AT_DEAD_END | AN_PROGRAM_PANIC, from, message);
        }
        // A dead-end alert does not come back.
        loop {
            core::hint::spin_loop();
        }
    }
}
