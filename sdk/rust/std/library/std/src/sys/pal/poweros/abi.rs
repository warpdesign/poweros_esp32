//! The system calls std makes on PowerOS, through the libraries' jump
//! tables.
//!
//! A library's base has its jump table in front of it: vector `n` is the
//! function pointer `(n + 1) * 8` bytes below the base, its LVO the
//! negative offset. Every function is a C function whose first argument
//! is the base. The offsets here are those of the SDK's interfaces
//! (sdk/interface/exec.zig, dos.zig, crypto.zig; the `Vector n (LVO -x)`
//! of each in sdk/rust/poweros/src/sys/interface/), which a new revision of
//! a library keeps: vectors are only ever added at the end.
//!
//! What a program needs of exec, dos and crypto is kept here from the
//! entry on: exec's base, which `_program_entry` is handed; dos.library,
//! opened then; the program's memory pool; crypto.library, opened when
//! random bytes are first asked for.

use crate::ffi::c_void;
use crate::mem::transmute_copy;
use crate::ptr;
use crate::sync::atomic::{AtomicPtr, Ordering};

/// A library's base.
pub type Base = *mut c_void;

/// exec's base, as the entry was handed it.
pub static SYS: AtomicPtr<c_void> = AtomicPtr::new(ptr::null_mut());
/// dos.library, opened by the entry.
pub static DOS: AtomicPtr<c_void> = AtomicPtr::new(ptr::null_mut());
/// The memory pool every allocation of the program comes from, deleted
/// - with whatever is left in it - when the program ends.
pub static POOL: AtomicPtr<c_void> = AtomicPtr::new(ptr::null_mut());
/// crypto.library, opened on the first random bytes.
pub static CRYPTO: AtomicPtr<c_void> = AtomicPtr::new(ptr::null_mut());

/// The function at `lvo` in `base`'s jump table.
#[inline(always)]
unsafe fn vector<F: Copy>(base: Base, lvo: isize) -> F {
    // SAFETY: the caller's - `base` an open library's, `lvo` one of its
    // vectors and `F` the type of the function there.
    unsafe { transmute_copy::<*const c_void, F>(&*(base.byte_offset(lvo) as *const *const c_void)) }
}

pub fn sys() -> Base {
    SYS.load(Ordering::Acquire)
}

pub fn dos() -> Base {
    DOS.load(Ordering::Acquire)
}

// exec.library.

pub unsafe fn open_library(name: &crate::ffi::CStr, version: u32) -> Base {
    let sys = sys();
    // SAFETY: OpenLibrary, vector 7.
    unsafe { vector::<unsafe extern "C" fn(Base, *const u8, u32) -> Base>(sys, -64)(sys, name.as_ptr().cast(), version) }
}

pub unsafe fn close_library(library: Base) {
    let sys = sys();
    // SAFETY: CloseLibrary, vector 8.
    unsafe { vector::<unsafe extern "C" fn(Base, Base)>(sys, -72)(sys, library) }
}

/// The caller's own Task.
pub fn find_self() -> *mut c_void {
    let sys = sys();
    // SAFETY: FindTask(null), vector 41.
    unsafe { vector::<unsafe extern "C" fn(Base, *const u8) -> *mut c_void>(sys, -336)(sys, ptr::null()) }
}

/// How many cores the machine runs.
pub fn core_count() -> u32 {
    let sys = sys();
    // SAFETY: CoreCount, vector 147.
    unsafe { vector::<unsafe extern "C" fn(Base) -> u32>(sys, -1184)(sys) }
}

pub unsafe fn create_pool(requirements: u32, puddle: usize, threshold: usize) -> *mut c_void {
    let sys = sys();
    // SAFETY: CreatePool, vector 111.
    unsafe { vector::<unsafe extern "C" fn(Base, u32, usize, usize) -> *mut c_void>(sys, -896)(sys, requirements, puddle, threshold) }
}

pub unsafe fn delete_pool(pool: *mut c_void) {
    let sys = sys();
    // SAFETY: DeletePool, vector 112.
    unsafe { vector::<unsafe extern "C" fn(Base, *mut c_void)>(sys, -904)(sys, pool) }
}

pub unsafe fn alloc_pooled(pool: *mut c_void, size: usize) -> *mut u8 {
    let sys = sys();
    // SAFETY: AllocPooled, vector 113.
    unsafe { vector::<unsafe extern "C" fn(Base, *mut c_void, usize) -> *mut u8>(sys, -912)(sys, pool, size) }
}

pub unsafe fn free_pooled(pool: *mut c_void, block: *mut u8, size: usize) {
    let sys = sys();
    // SAFETY: FreePooled, vector 114.
    unsafe { vector::<unsafe extern "C" fn(Base, *mut c_void, *mut u8, usize)>(sys, -920)(sys, pool, block, size) }
}

pub unsafe fn alert_at(alert: u32, at: usize, text: *const u8) {
    let sys = sys();
    // SAFETY: AlertAt, vector 115.
    unsafe { vector::<unsafe extern "C" fn(Base, u32, usize, *const u8)>(sys, -928)(sys, alert, at, text) }
}

/// An alert that does not come back, and a program's failed check.
pub const AT_DEAD_END: u32 = 0x8000_0000;
pub const AN_PROGRAM_PANIC: u32 = 0x0100_0101;

// dos.library.

pub type FileHandle = *mut c_void;

pub unsafe fn read(file: FileHandle, buffer: *mut u8, length: isize) -> isize {
    let dos = dos();
    // SAFETY: Read, vector 49.
    unsafe { vector::<unsafe extern "C" fn(Base, FileHandle, *mut u8, isize) -> isize>(dos, -400)(dos, file, buffer, length) }
}

pub unsafe fn write(file: FileHandle, buffer: *const u8, length: isize) -> isize {
    let dos = dos();
    // SAFETY: Write, vector 50.
    unsafe { vector::<unsafe extern "C" fn(Base, FileHandle, *const u8, isize) -> isize>(dos, -408)(dos, file, buffer, length) }
}

/// Where a FileHandle keeps its read-ahead (sdk/libs/dos/dosextens.zig's
/// `fh_Buf`, `fh_Pos`, `fh_End`; the generated bindings assert the same
/// offsets).
pub const FH_BUF: usize = 24;
pub const FH_POS: usize = 36;
pub const FH_END: usize = 40;

/// The bytes `file` has read ahead and not yet given out.
pub unsafe fn read_ahead<'a>(file: FileHandle) -> &'a [u8] {
    // SAFETY: the caller's - an open FileHandle, read before anything
    // else reads it.
    unsafe {
        let fh = file.cast::<u8>();
        let buf = fh.add(FH_BUF).cast::<*const u8>().read();
        let pos = fh.add(FH_POS).cast::<u32>().read() as usize;
        let end = fh.add(FH_END).cast::<u32>().read() as usize;
        if buf.is_null() || end <= pos { &[] } else { crate::slice::from_raw_parts(buf.add(pos), end - pos) }
    }
}

pub fn input() -> FileHandle {
    let dos = dos();
    // SAFETY: Input, vector 52.
    unsafe { vector::<unsafe extern "C" fn(Base) -> FileHandle>(dos, -424)(dos) }
}

pub fn output() -> FileHandle {
    let dos = dos();
    // SAFETY: Output, vector 53.
    unsafe { vector::<unsafe extern "C" fn(Base) -> FileHandle>(dos, -432)(dos) }
}

pub fn error_output() -> FileHandle {
    let dos = dos();
    // SAFETY: ErrorOutput, vector 64.
    unsafe { vector::<unsafe extern "C" fn(Base) -> FileHandle>(dos, -520)(dos) }
}

pub fn io_err() -> i32 {
    let dos = dos();
    // SAFETY: IoErr, vector 11.
    unsafe { vector::<unsafe extern "C" fn(Base) -> i32>(dos, -96)(dos) }
}

/// dos's date: days since 1 January 1978, minutes into the day, ticks
/// (1/50 s) into the minute.
#[repr(C)]
pub struct DateStamp {
    pub days: i32,
    pub minute: i32,
    pub tick: i32,
}

pub fn date_stamp() -> DateStamp {
    let mut date = DateStamp { days: 0, minute: 0, tick: 0 };
    let dos = dos();
    // SAFETY: DateStamp, vector 43.
    unsafe { vector::<unsafe extern "C" fn(Base, *mut DateStamp) -> *mut DateStamp>(dos, -352)(dos, &mut date) };
    date
}

/// The command the program was started as, into `buffer`; false if it
/// was started as none (from the desktop, say).
pub unsafe fn get_program_name(buffer: *mut u8, size: u32) -> bool {
    let dos = dos();
    // SAFETY: GetProgramName, vector 72.
    unsafe { vector::<unsafe extern "C" fn(Base, *mut u8, u32) -> bool>(dos, -584)(dos, buffer, size) }
}

/// Waits `ticks` fiftieths of a second, giving the core to others.
pub fn delay(ticks: u32) {
    let dos = dos();
    // SAFETY: Delay, vector 127.
    unsafe { vector::<unsafe extern "C" fn(Base, u32)>(dos, -1024)(dos, ticks) }
}

// crypto.library.

/// `length` bytes from the machine's random number generator.
pub unsafe fn random_bytes(crypto: Base, buffer: *mut u8, length: u32) {
    // SAFETY: RandomBytes, vector 4.
    unsafe { vector::<unsafe extern "C" fn(Base, *mut u8, u32)>(crypto, -40)(crypto, buffer, length) }
}
