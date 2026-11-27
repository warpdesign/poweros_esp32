//! The program's code and its unwind tables, as program_std.ld lays them
//! out (sdk/rust/std/program_std.ld): where the code starts and ends, and
//! the linker's index of the unwind tables (`.eh_frame_hdr`).
//!
//! A panic unwinds the stack by those tables: the unwinder is the
//! `unwinding` crate's (std's `unwind`, as on Xous), which asks this file
//! for the tables of each return address it meets. An address that is not
//! the program's - one in the ROM, or in a library loaded from disk - has
//! none here, and the unwinding stops there: a panic that would cross a
//! library's frames aborts, as one that crosses an `extern "C"` function
//! does.

use crate::ops::Range;

unsafe extern "C" {
    static __poweros_text_start: u8;
    static __poweros_text_end: u8;
    static __poweros_eh_frame_hdr: u8;
}

/// Where the program's code is, wherever it was loaded.
pub fn code() -> Range<usize> {
    // SAFETY: the linker script's symbols; only their addresses are taken.
    unsafe { (&raw const __poweros_text_start).addr()..(&raw const __poweros_text_end).addr() }
}

struct Tables;

// SAFETY: the index the linker made, of the program's own tables, which
// stay as long as the program's code does.
unsafe impl unwind::EhFrameFinder for Tables {
    fn find(&self, pc: usize) -> Option<unwind::FrameInfo> {
        if !code().contains(&pc) {
            return None;
        }
        // SAFETY: as above, the address only.
        let index = unsafe { (&raw const __poweros_eh_frame_hdr).addr() };
        Some(unwind::FrameInfo { text_base: None, kind: unwind::FrameInfoKind::EhFrameHdr(index) })
    }
}

static TABLES: Tables = Tables;

/// The unwinder told where the tables are: by the entry, before `main`.
pub fn init() {
    // Set once, here; a second time is the only error, and there is none.
    let _ = unwind::set_custom_eh_frame_finder(&TABLES);
}
