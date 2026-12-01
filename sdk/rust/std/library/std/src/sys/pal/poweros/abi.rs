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

/// A task's name (its Node's ln_Name, sdk/libs/exec/nodes.zig).
pub unsafe fn task_name<'a>(task: *mut c_void) -> &'a crate::ffi::CStr {
    // SAFETY: the caller's - a Task that exists, whose name is there while
    // it does.
    unsafe {
        let name = task.byte_add(24).cast::<*const crate::ffi::c_char>().read();
        if name.is_null() { c"" } else { crate::ffi::CStr::from_ptr(name) }
    }
}

/// The highest CLI number in use.
pub fn max_cli() -> u32 {
    let dos = dos();
    // SAFETY: MaxCli, vector 130.
    unsafe { vector::<unsafe extern "C" fn(Base) -> u32>(dos, -1048)(dos) }
}

/// The CLI process with number `num`, or null: it may end as soon as this
/// returns.
pub fn find_cli_proc(num: u32) -> *mut c_void {
    let dos = dos();
    // SAFETY: FindCliProc, vector 131.
    unsafe { vector::<unsafe extern "C" fn(Base, u32) -> *mut c_void>(dos, -1056)(dos, num) }
}

/// Ctrl-C, the signal a command is asked to stop by (SIGBREAKF_CTRL_C).
pub const SIGBREAKF_CTRL_C: u32 = 1 << 12;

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

/// Where a Task keeps its stack's bounds, `tc_UserData` and its number
/// (sdk/libs/exec/tasks.zig; the generated bindings assert the same
/// offsets).
const TASK_STATE: usize = 33;
const TASK_EXCEPT_DATA: usize = 64;
const TASK_EXCEPT_CODE: usize = 72;
const TASK_SP_LOWER: usize = 104;
const TASK_SP_UPPER: usize = 112;
const TASK_USER_DATA: usize = 136;
const TASK_ID: usize = 224;

/// tc_State: a task taken away (`TaskState.removed`), or one not yet
/// made (`invalid`).
pub const TS_INVALID: u8 = 0;
pub const TS_REMOVED: u8 = 6;

/// `task`'s state (tc_State).
pub unsafe fn task_state(task: *mut c_void) -> u8 {
    // SAFETY: the caller's - a Task, or memory that was one.
    unsafe { task.byte_add(TASK_STATE).cast::<u8>().read_volatile() }
}

/// `task`'s stack, as exec knows it: its lowest address and the one past
/// its top.
pub unsafe fn task_stack(task: *mut c_void) -> (usize, usize) {
    // SAFETY: the caller's - a Task that exists.
    unsafe { (task.byte_add(TASK_SP_LOWER).cast::<usize>().read(), task.byte_add(TASK_SP_UPPER).cast::<usize>().read()) }
}

/// `task`'s tc_UserData.
pub unsafe fn task_user_data(task: *mut c_void) -> *mut c_void {
    // SAFETY: the caller's - a Task that exists.
    unsafe { task.byte_add(TASK_USER_DATA).cast::<*mut c_void>().read() }
}

/// `task`'s number, unique since the system started.
pub unsafe fn task_id(task: *mut c_void) -> u32 {
    // SAFETY: the caller's - a Task that exists.
    unsafe { task.byte_add(TASK_ID).cast::<u32>().read() }
}

/// A task's exception code (tc_ExceptCode): gets the signals that raised
/// it and tc_ExceptData; answers the signals to enable again.
pub type ExceptFn = unsafe extern "C" fn(u32, *mut c_void) -> u32;

/// `task`'s exception code and its data.
pub unsafe fn task_except(task: *mut c_void) -> (Option<ExceptFn>, *mut c_void) {
    // SAFETY: the caller's - a Task that exists.
    unsafe {
        (task.byte_add(TASK_EXCEPT_CODE).cast::<Option<ExceptFn>>().read(), task.byte_add(TASK_EXCEPT_DATA).cast::<*mut c_void>().read())
    }
}

/// `task`'s exception code and its data set, as a task sets its own.
pub unsafe fn set_task_except(task: *mut c_void, code: Option<ExceptFn>, data: *mut c_void) {
    // SAFETY: the caller's - its own Task, its exception signals off while
    // the two change.
    unsafe {
        task.byte_add(TASK_EXCEPT_DATA).cast::<*mut c_void>().write_volatile(data);
        task.byte_add(TASK_EXCEPT_CODE).cast::<Option<ExceptFn>>().write_volatile(code);
    }
}

pub unsafe fn signal(task: *mut c_void, signals: u32) {
    let sys = sys();
    // SAFETY: Signal, vector 43.
    unsafe { vector::<unsafe extern "C" fn(Base, *mut c_void, u32)>(sys, -352)(sys, task, signals) }
}

/// The caller's signals: `new` for the bits in `mask`; what they were.
pub fn set_signal(new: u32, mask: u32) -> u32 {
    let sys = sys();
    // SAFETY: SetSignal, vector 45.
    unsafe { vector::<unsafe extern "C" fn(Base, u32, u32) -> u32>(sys, -368)(sys, new, mask) }
}

/// A signal of the caller's own, any free one: its number, or -1.
pub fn alloc_signal() -> i8 {
    let sys = sys();
    // SAFETY: AllocSignal, vector 46.
    unsafe { vector::<unsafe extern "C" fn(Base, i8) -> i8>(sys, -376)(sys, -1) }
}

pub fn free_signal(signal: i8) {
    let sys = sys();
    // SAFETY: FreeSignal, vector 47.
    unsafe { vector::<unsafe extern "C" fn(Base, i8)>(sys, -384)(sys, signal) }
}

/// Which of the caller's signals raise its exception code: `new` for the
/// bits in `mask`; the set as it was.
pub unsafe fn set_except(new: u32, mask: u32) -> u32 {
    let sys = sys();
    // SAFETY: SetExcept, vector 49.
    unsafe { vector::<unsafe extern "C" fn(Base, u32, u32) -> u32>(sys, -400)(sys, new, mask) }
}

/// NewStackRun's code: gets its argument, answers a number.
pub type StackFn = unsafe extern "C" fn(*mut c_void) -> i32;

/// `code(arg)` on a stack of `size` bytes of its own, the task's bounds
/// moved to it meanwhile; what `code` answers, or -1 for no memory.
pub unsafe fn new_stack_run(code: StackFn, arg: *mut c_void, size: u32) -> i32 {
    let sys = sys();
    // SAFETY: NewStackRun, vector 104.
    unsafe { vector::<unsafe extern "C" fn(Base, StackFn, *mut c_void, u32) -> i32>(sys, -840)(sys, code, arg, size) }
}

/// An exec spinlock (sdk/libs/exec/locks.zig: 56 bytes, word-aligned),
/// made ready by `init_lock`. Task switching on the core stops while it is
/// held, and nothing that waits is called meanwhile.
#[repr(C, align(8))]
pub struct Lock(pub [u8; 56]);

/// A program's lock's place in exec's lock order: the first a program has.
pub const LOCKORDER_DRIVER: u32 = 1000;

pub unsafe fn init_lock(lock: *mut Lock, name: &'static crate::ffi::CStr, order: u32) {
    let sys = sys();
    // SAFETY: InitLock, vector 122.
    unsafe { vector::<unsafe extern "C" fn(Base, *mut Lock, *const u8, u32, u32)>(sys, -984)(sys, lock, name.as_ptr().cast(), order, 0) }
}

pub unsafe fn acquire_lock(lock: *mut Lock) {
    let sys = sys();
    // SAFETY: AcquireLock, vector 123.
    unsafe { vector::<unsafe extern "C" fn(Base, *mut Lock)>(sys, -992)(sys, lock) }
}

pub unsafe fn release_lock(lock: *mut Lock) {
    let sys = sys();
    // SAFETY: ReleaseLock, vector 125.
    unsafe { vector::<unsafe extern "C" fn(Base, *mut Lock)>(sys, -1008)(sys, lock) }
}

/// Something a task waits for with a time limit (sdk/libs/exec/waitables.zig):
/// signalled - and every task waiting on it woken - by `signal_waitable`.
#[repr(C)]
pub struct Waitable {
    pub signalled: u32,
    pub pad: u32,
}

impl Waitable {
    pub const fn new() -> Waitable {
        Waitable { signalled: 0, pad: 0 }
    }
}

/// `wait_for_any`'s time limit for none, and its answer when the time ran
/// out.
pub const WAIT_FOREVER: u64 = u64::MAX;
pub const WAIT_TIMEOUT: i32 = -1;

pub unsafe fn signal_waitable(waitable: *mut Waitable) {
    let sys = sys();
    // SAFETY: SignalWaitable, vector 140.
    unsafe { vector::<unsafe extern "C" fn(Base, *mut Waitable)>(sys, -1128)(sys, waitable) }
}

/// Waits until `waitable` is signalled or `timeout_us` has gone by (to the
/// system tick); WAIT_TIMEOUT for the time.
pub unsafe fn wait_for(waitable: *mut Waitable, timeout_us: u64) -> i32 {
    let sys = sys();
    let list = [waitable];
    // SAFETY: WaitForAny, vector 142.
    unsafe { vector::<unsafe extern "C" fn(Base, *const *mut Waitable, u32, u64) -> i32>(sys, -1144)(sys, list.as_ptr(), 1, timeout_us) }
}

/// Waits until one of `waitables` is signalled - its index - or
/// `timeout_us` has gone by: WAIT_TIMEOUT.
pub unsafe fn wait_for_any(waitables: &[*mut Waitable], timeout_us: u64) -> i32 {
    let sys = sys();
    // SAFETY: WaitForAny, vector 142.
    unsafe {
        vector::<unsafe extern "C" fn(Base, *const *mut Waitable, u32, u64) -> i32>(sys, -1144)(
            sys,
            waitables.as_ptr(),
            waitables.len() as u32,
            timeout_us,
        )
    }
}

/// Microseconds since the machine came up.
pub fn uptime_us() -> u64 {
    let sys = sys();
    // SAFETY: UptimeUs, vector 149.
    unsafe { vector::<unsafe extern "C" fn(Base) -> u64>(sys, -1200)(sys) }
}

/// Ends `task` from outside it, whatever it is doing; false for one that
/// has ended.
pub unsafe fn kill_task(task: *mut c_void) -> bool {
    let sys = sys();
    // SAFETY: KillTask, vector 153.
    unsafe { vector::<unsafe extern "C" fn(Base, *mut c_void) -> bool>(sys, -1232)(sys, task) }
}

/// An exec message (sdk/libs/exec/ports.zig: its Node, the reply port, the
/// length; 48 bytes).
#[repr(C)]
pub struct Message {
    pub node: [usize; 4],
    pub reply_port: *mut c_void,
    pub length: u16,
    pub pad: [u8; 6],
}

/// A port of the caller's, signalling it.
pub fn create_msg_port() -> *mut c_void {
    let sys = sys();
    // SAFETY: CreateMsgPort, vector 57.
    unsafe { vector::<unsafe extern "C" fn(Base) -> *mut c_void>(sys, -464)(sys) }
}

pub unsafe fn delete_msg_port(port: *mut c_void) {
    let sys = sys();
    // SAFETY: DeleteMsgPort, vector 58.
    unsafe { vector::<unsafe extern "C" fn(Base, *mut c_void)>(sys, -472)(sys, port) }
}

/// The next message on `port`, or null.
pub unsafe fn get_msg(port: *mut c_void) -> *mut Message {
    let sys = sys();
    // SAFETY: GetMsg, vector 51.
    unsafe { vector::<unsafe extern "C" fn(Base, *mut c_void) -> *mut Message>(sys, -416)(sys, port) }
}

/// Waits for a message on `port`, a port of the caller's.
pub unsafe fn wait_port(port: *mut c_void) {
    let sys = sys();
    // SAFETY: WaitPort, vector 53.
    unsafe { vector::<unsafe extern "C" fn(Base, *mut c_void) -> *mut Message>(sys, -432)(sys, port) };
}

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
#[derive(Clone, Copy, Debug)]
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

// dos.library's files, locks and names, for std::fs. A name is a C
// string; a lock and a file handle are dos's, to be given back.

/// A dos lock (sdk/libs/dos/dosextens.zig's FileLock).
pub type FileLock = *mut c_void;

pub const MODE_OLDFILE: i32 = 1005;
pub const MODE_NEWFILE: i32 = 1006;
pub const MODE_READWRITE: i32 = 1004;
pub const OFFSET_BEGINNING: i32 = -1;
pub const OFFSET_CURRENT: i32 = 0;
pub const OFFSET_END: i32 = 1;
pub const SHARED_LOCK: i32 = -2;
pub const EXCLUSIVE_LOCK: i32 = -1;

/// What Examine tells of a file or a drawer (sdk/libs/dos/dos.zig's
/// FileInfoBlock: 392 bytes, its sizes 64 bits on a 4-byte boundary).
#[repr(C, align(8))]
pub struct FileInfoBlock {
    pub disk_key: usize,
    pub dir_entry_type: i32,
    pub file_name: [u8; 256],
    pub protection: u32,
    pub entry_type: i32,
    size: [u32; 2],
    num_blocks: [u32; 2],
    pub date: DateStamp,
    pub comment: [u8; 80],
    pub owner_uid: u16,
    pub owner_gid: u16,
}

const _: () = assert!(crate::mem::size_of::<FileInfoBlock>() == 392);
const _: () = assert!(crate::mem::offset_of!(FileInfoBlock, size) == 276);
const _: () = assert!(crate::mem::offset_of!(FileInfoBlock, date) == 292);

impl FileInfoBlock {
    pub const fn new() -> FileInfoBlock {
        FileInfoBlock {
            disk_key: 0,
            dir_entry_type: 0,
            file_name: [0; 256],
            protection: 0,
            entry_type: 0,
            size: [0; 2],
            num_blocks: [0; 2],
            date: DateStamp { days: 0, minute: 0, tick: 0 },
            comment: [0; 80],
            owner_uid: 0,
            owner_gid: 0,
        }
    }

    /// The size in bytes: two words, low first, as AArch64 lays a u64.
    pub fn size(&self) -> u64 {
        self.size[0] as u64 | (self.size[1] as u64) << 32
    }

    /// The name, up to its NUL.
    pub fn name(&self) -> &[u8] {
        let len = self.file_name.iter().position(|&b| b == 0).unwrap_or(self.file_name.len());
        &self.file_name[..len]
    }
}

pub unsafe fn lock(name: *const u8, mode: i32) -> FileLock {
    let dos = dos();
    // SAFETY: Lock, vector 35.
    unsafe { vector::<unsafe extern "C" fn(Base, *const u8, i32) -> FileLock>(dos, -288)(dos, name, mode) }
}

pub unsafe fn unlock(lock: FileLock) {
    let dos = dos();
    // SAFETY: UnLock, vector 36.
    unsafe { vector::<unsafe extern "C" fn(Base, FileLock)>(dos, -296)(dos, lock) }
}

pub unsafe fn dup_lock(lock: FileLock) -> FileLock {
    let dos = dos();
    // SAFETY: DupLock, vector 37.
    unsafe { vector::<unsafe extern "C" fn(Base, FileLock) -> FileLock>(dos, -304)(dos, lock) }
}

/// The process's current drawer made `lock`: the one it had, which is
/// now the caller's.
pub unsafe fn current_dir(lock: FileLock) -> FileLock {
    let dos = dos();
    // SAFETY: CurrentDir, vector 40.
    unsafe { vector::<unsafe extern "C" fn(Base, FileLock) -> FileLock>(dos, -328)(dos, lock) }
}

pub unsafe fn create_dir(name: *const u8) -> FileLock {
    let dos = dos();
    // SAFETY: CreateDir, vector 41.
    unsafe { vector::<unsafe extern "C" fn(Base, *const u8) -> FileLock>(dos, -336)(dos, name) }
}

pub unsafe fn delete_file(name: *const u8) -> bool {
    let dos = dos();
    // SAFETY: DeleteFile, vector 42.
    unsafe { vector::<unsafe extern "C" fn(Base, *const u8) -> bool>(dos, -344)(dos, name) }
}

pub unsafe fn open(name: *const u8, mode: i32) -> FileHandle {
    let dos = dos();
    // SAFETY: Open, vector 47.
    unsafe { vector::<unsafe extern "C" fn(Base, *const u8, i32) -> FileHandle>(dos, -384)(dos, name, mode) }
}

pub unsafe fn close(file: FileHandle) -> bool {
    let dos = dos();
    // SAFETY: Close, vector 48.
    unsafe { vector::<unsafe extern "C" fn(Base, FileHandle) -> bool>(dos, -392)(dos, file) }
}

/// The position before the move, or -1.
pub unsafe fn seek(file: FileHandle, position: i64, mode: i32) -> i64 {
    let dos = dos();
    // SAFETY: Seek, vector 51.
    unsafe { vector::<unsafe extern "C" fn(Base, FileHandle, i64, i32) -> i64>(dos, -416)(dos, file, position, mode) }
}

pub unsafe fn examine(lock: FileLock, fib: *mut FileInfoBlock) -> bool {
    let dos = dos();
    // SAFETY: Examine, vector 57.
    unsafe { vector::<unsafe extern "C" fn(Base, FileLock, *mut FileInfoBlock) -> bool>(dos, -464)(dos, lock, fib) }
}

pub unsafe fn ex_next(lock: FileLock, fib: *mut FileInfoBlock) -> bool {
    let dos = dos();
    // SAFETY: ExNext, vector 58.
    unsafe { vector::<unsafe extern "C" fn(Base, FileLock, *mut FileInfoBlock) -> bool>(dos, -472)(dos, lock, fib) }
}

pub unsafe fn examine_fh(file: FileHandle, fib: *mut FileInfoBlock) -> bool {
    let dos = dos();
    // SAFETY: ExamineFH, vector 59.
    unsafe { vector::<unsafe extern "C" fn(Base, FileHandle, *mut FileInfoBlock) -> bool>(dos, -480)(dos, file, fib) }
}

pub unsafe fn get_current_dir_name(buffer: *mut u8, size: u32) -> bool {
    let dos = dos();
    // SAFETY: GetCurrentDirName, vector 76.
    unsafe { vector::<unsafe extern "C" fn(Base, *mut u8, u32) -> bool>(dos, -616)(dos, buffer, size) }
}

pub unsafe fn name_from_lock(lock: FileLock, buffer: *mut u8, size: u32) -> bool {
    let dos = dos();
    // SAFETY: NameFromLock, vector 77.
    unsafe { vector::<unsafe extern "C" fn(Base, FileLock, *mut u8, u32) -> bool>(dos, -624)(dos, lock, buffer, size) }
}

pub unsafe fn rename(from: *const u8, to: *const u8) -> bool {
    let dos = dos();
    // SAFETY: Rename, vector 86.
    unsafe { vector::<unsafe extern "C" fn(Base, *const u8, *const u8) -> bool>(dos, -696)(dos, from, to) }
}

pub unsafe fn set_protection(name: *const u8, bits: u32) -> bool {
    let dos = dos();
    // SAFETY: SetProtection, vector 87.
    unsafe { vector::<unsafe extern "C" fn(Base, *const u8, u32) -> bool>(dos, -704)(dos, name, bits) }
}

pub unsafe fn set_file_date(name: *const u8, date: *const DateStamp) -> bool {
    let dos = dos();
    // SAFETY: SetFileDate, vector 89.
    unsafe { vector::<unsafe extern "C" fn(Base, *const u8, *const DateStamp) -> bool>(dos, -720)(dos, name, date) }
}

/// The new size, or -1.
pub unsafe fn set_file_size(file: FileHandle, offset: i64, mode: i32) -> i64 {
    let dos = dos();
    // SAFETY: SetFileSize, vector 91.
    unsafe { vector::<unsafe extern "C" fn(Base, FileHandle, i64, i32) -> i64>(dos, -736)(dos, file, offset, mode) }
}

pub unsafe fn name_from_fh(file: FileHandle, buffer: *mut u8, size: u32) -> bool {
    let dos = dos();
    // SAFETY: NameFromFH, vector 94.
    unsafe { vector::<unsafe extern "C" fn(Base, FileHandle, *mut u8, u32) -> bool>(dos, -760)(dos, file, buffer, size) }
}

pub unsafe fn flush(file: FileHandle) -> bool {
    let dos = dos();
    // SAFETY: Flush, vector 100.
    unsafe { vector::<unsafe extern "C" fn(Base, FileHandle) -> bool>(dos, -808)(dos, file) }
}

/// `code`'s text into `buffer`, without a header: its length, 0 for none.
pub unsafe fn fault(code: i32, buffer: *mut u8, len: i32) -> i32 {
    let dos = dos();
    // SAFETY: Fault, vector 120.
    unsafe { vector::<unsafe extern "C" fn(Base, i32, *const u8, *mut u8, i32) -> i32>(dos, -968)(dos, code, ptr::null(), buffer, len) }
}

/// The drawer the program was loaded from (PROGDIR:): dos's, not to be
/// given back; null when it has none.
pub fn get_program_dir() -> FileLock {
    let dos = dos();
    // SAFETY: GetProgramDir, vector 69.
    unsafe { vector::<unsafe extern "C" fn(Base) -> FileLock>(dos, -560)(dos) }
}

pub fn set_io_err(code: i32) -> i32 {
    let dos = dos();
    // SAFETY: SetIoErr, vector 12.
    unsafe { vector::<unsafe extern "C" fn(Base, i32) -> i32>(dos, -104)(dos, code) }
}

/// SystemTagList's tags (sdk/libs/dos/dostags.zig): its streams.
const SYS_DUMMY: u32 = 0x8000_0000 + 32;
pub const SYS_INPUT: u32 = SYS_DUMMY + 1;
pub const SYS_OUTPUT: u32 = SYS_DUMMY + 2;

/// `command` - a line, or several - run in a new shell, waited for: the
/// last line's return code, or -1 (IoErr) when it cannot start. Without
/// SYS_Asynch the streams stay the caller's; CreateNewProc's tags pass
/// through.
pub unsafe fn system_tag_list(command: *const u8, tags: *const TagItem) -> i32 {
    let dos = dos();
    // SAFETY: SystemTagList, vector 133.
    unsafe { vector::<unsafe extern "C" fn(Base, *const u8, *const TagItem) -> i32>(dos, -1072)(dos, command, tags) }
}

// dos's variables: a process's local ones, and the global ones in ENV:
// (sdk/libs/dos/var.zig).

pub const LV_VAR: u32 = 0;
pub const GVF_GLOBAL_ONLY: u32 = 0x100;
pub const GVF_LOCAL_ONLY: u32 = 0x200;

pub unsafe fn set_var(name: *const u8, buffer: *const u8, size: isize, flags: u32) -> bool {
    let dos = dos();
    // SAFETY: SetVar, vector 122.
    unsafe { vector::<unsafe extern "C" fn(Base, *const u8, *const u8, isize, u32) -> bool>(dos, -984)(dos, name, buffer, size, flags) }
}

/// The bytes copied, or -1; IoErr is the value's whole length.
pub unsafe fn get_var(name: *const u8, buffer: *mut u8, size: isize, flags: u32) -> isize {
    let dos = dos();
    // SAFETY: GetVar, vector 123.
    unsafe { vector::<unsafe extern "C" fn(Base, *const u8, *mut u8, isize, u32) -> isize>(dos, -992)(dos, name, buffer, size, flags) }
}

pub unsafe fn delete_var(name: *const u8, flags: u32) -> bool {
    let dos = dos();
    // SAFETY: DeleteVar, vector 124.
    unsafe { vector::<unsafe extern "C" fn(Base, *const u8, u32) -> bool>(dos, -1000)(dos, name, flags) }
}

/// Where a Process keeps its local variables (pr_LocalVars, a MinList),
/// and what a LocalVar holds (sdk/libs/dos/var.zig): its type, its
/// flags, its name, its value and the value's length.
pub const PROCESS_LOCAL_VARS: usize = 824;
pub const LOCAL_VAR_TYPE: usize = 16;
pub const LOCAL_VAR_NAME: usize = 24;
pub const LOCAL_VAR_VALUE: usize = 32;
pub const LOCAL_VAR_LEN: usize = 40;
/// A LocalVar's type bit that hides it (LVF_IGNORE).
pub const LVF_IGNORE: u8 = 1 << 7;
/// A Task's node type (ln_Type, after the two links) and a process's.
pub const TASK_NODE_TYPE: usize = 16;
pub const NT_PROCESS: u8 = 13;

/// Waits `ticks` fiftieths of a second, giving the core to others.
pub fn delay(ticks: u32) {
    let dos = dos();
    // SAFETY: Delay, vector 127.
    unsafe { vector::<unsafe extern "C" fn(Base, u32)>(dos, -1024)(dos, ticks) }
}

/// A tag and its data (sdk/libs/utility/tagitem.zig).
#[repr(C)]
pub struct TagItem {
    pub tag: u32,
    pub data: usize,
}

pub const TAG_DONE: u32 = 0;
pub const TAG_IGNORE: u32 = 1;
const NP_DUMMY: u32 = 0x8000_0000 + 1000;
pub const NP_ENTRY: u32 = NP_DUMMY + 3;
pub const NP_INPUT: u32 = NP_DUMMY + 4;
pub const NP_OUTPUT: u32 = NP_DUMMY + 5;
pub const NP_CLOSE_INPUT: u32 = NP_DUMMY + 6;
pub const NP_CLOSE_OUTPUT: u32 = NP_DUMMY + 7;
pub const NP_ERROR: u32 = NP_DUMMY + 8;
pub const NP_CLOSE_ERROR: u32 = NP_DUMMY + 9;
pub const NP_CURRENT_DIR: u32 = NP_DUMMY + 10;
pub const NP_STACK_SIZE: u32 = NP_DUMMY + 11;
pub const NP_NAME: u32 = NP_DUMMY + 12;
pub const NP_USER_DATA: u32 = NP_DUMMY + 26;
pub const NP_END_MSG: u32 = NP_DUMMY + 28;

/// A process's code: it gets exec's base.
pub type TaskFn = unsafe extern "C" fn(Base);

/// A new process, as `tags` describe it; its Task (a Process's first
/// field), or null.
pub unsafe fn create_new_proc(tags: *const TagItem) -> *mut c_void {
    let dos = dos();
    // SAFETY: CreateNewProc, vector 13.
    unsafe { vector::<unsafe extern "C" fn(Base, *const TagItem) -> *mut c_void>(dos, -112)(dos, tags) }
}

// crypto.library.

/// `length` bytes from the machine's random number generator.
pub unsafe fn random_bytes(crypto: Base, buffer: *mut u8, length: u32) {
    // SAFETY: RandomBytes, vector 4.
    unsafe { vector::<unsafe extern "C" fn(Base, *mut u8, u32)>(crypto, -40)(crypto, buffer, length) }
}
