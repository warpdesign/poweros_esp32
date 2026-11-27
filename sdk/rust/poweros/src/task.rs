// SPDX-License-Identifier: MIT
//! Tasks: a closure run as a process of its own, on whichever core is
//! free (or the one it is kept to), and waited for with
//! [`JoinHandle::join`].
//!
//! **How.** `spawn` boxes the closure and starts a process with dos's
//! `CreateNewProc`. Its entry is a function of this crate, the box is the
//! process's `tc_UserData` (`NP_UserData`), and it is handed the
//! program's output and input, which it does not close. The closure's
//! result goes back into the box.
//!
//! **Joining.** The process is created with an end message (`NP_EndMsg`),
//! which dos replies to a port of the spawner's once the process has
//! ended and nothing runs on its stack any more. That is the moment the
//! program's code - which the process ran - may go, so the handle waits
//! for it. Dropping the handle without `join` waits too: the program's
//! code is unloaded when the program ends, and a process still running
//! it then would run into freed memory. A handle is its spawner's, whose
//! port gets the message (not `Send`).
//!
//! **What a task may take.** The closure is `Send + 'static`: it runs on
//! another core at the same time as the spawner. A library is opened and
//! closed by the task that uses it, so a task opens its own (`Dos::open`
//! in the closure); `Exec` may be taken along.
//!
//! A panic in a task is a Guru, as anywhere else - in a program of this
//! crate's; in a std program it is std's, which unwinds as far as the
//! task's own frames go and aborts there.

use alloc::boxed::Box;
use core::ffi::CStr;
use core::marker::PhantomData;
use core::ptr::{self, NonNull};
use core::sync::atomic::{Ordering, fence};

use crate::dos::Dos;
use crate::exec::{Exec, ExecBase};
use crate::fs::{Error, Result};
use crate::sys;
use crate::sys::libs::dos::dosextens::Process;
use crate::sys::libs::exec::ports::{Message, MsgPort};
use crate::sys::utility::TagItem;

/// The stack a task gets unless told otherwise: Rust's frames are wider
/// than dos's default of 8 KiB allows for.
pub const DEFAULT_STACK: usize = 64 * 1024;

/// What a spawned process and its handle share: the end message first,
/// then the closure going in and its result coming out.
struct Packet<T> {
    end_msg: Message,
    run: Option<Box<dyn FnOnce() -> T + Send>>,
    result: Option<T>,
}

/// How a task is started: its name, stack, core and priority.
#[derive(Clone, Copy)]
pub struct Builder<'n> {
    name: &'n CStr,
    stack_size: usize,
    core: Option<u32>,
    priority: Option<i8>,
}

impl Default for Builder<'_> {
    fn default() -> Self {
        Builder::new()
    }
}

impl<'n> Builder<'n> {
    /// A task called "Rust task", on [`DEFAULT_STACK`], on any core, at
    /// the spawner's priority.
    pub const fn new() -> Builder<'n> {
        Builder { name: c"Rust task", stack_size: DEFAULT_STACK, core: None, priority: None }
    }

    /// Its name, as `ShowInfo TASKS` lists it (dos copies it).
    pub const fn name(mut self, name: &'n CStr) -> Builder<'n> {
        self.name = name;
        self
    }

    /// Its stack, in bytes.
    pub const fn stack_size(mut self, bytes: usize) -> Builder<'n> {
        self.stack_size = bytes;
        self
    }

    /// The core it is kept to, from 0 (`CoreCount` says how many there
    /// are); without it, whichever is free.
    pub const fn core(mut self, core: u32) -> Builder<'n> {
        self.core = Some(core);
        self
    }

    /// Its priority, -128 to 127.
    pub const fn priority(mut self, priority: i8) -> Builder<'n> {
        self.priority = Some(priority);
        self
    }

    /// `f` started as a process of its own; its handle, to wait for its
    /// result with.
    pub fn spawn<F, T>(self, dos: &Dos, f: F) -> Result<JoinHandle<T>>
    where
        F: FnOnce() -> T + Send + 'static,
        T: Send + 'static,
    {
        let exec = exec();
        // SAFETY: no arguments; the port is this task's, its signal too.
        let port = NonNull::new(unsafe { exec.sys().CreateMsgPort() }).ok_or(Error(sys::dos::ERROR_NO_FREE_STORE))?;
        let packet = Box::into_raw(Box::new(Packet::<T> {
            end_msg: Message { reply_port: port.as_ptr(), length: core::mem::size_of::<Message>() as u16, ..Message::default() },
            run: Some(Box::new(f)),
            result: None,
        }));
        // SAFETY: no arguments; the program's own streams, lent.
        let (output, input) = unsafe { (dos.sys().Output(), dos.sys().Input()) };
        let entry: sys::exec::TaskFn = entry::<T>;
        let tags = [
            TagItem { tag: sys::dos::NP_Entry, data: entry as usize },
            TagItem { tag: sys::dos::NP_Name, data: self.name.as_ptr() as usize },
            TagItem { tag: sys::dos::NP_StackSize, data: self.stack_size },
            TagItem { tag: sys::dos::NP_UserData, data: packet as usize },
            // SAFETY: the packet is the handle's until the end message
            // comes back.
            TagItem { tag: sys::dos::NP_EndMsg, data: unsafe { ptr::addr_of_mut!((*packet).end_msg) } as usize },
            TagItem { tag: sys::dos::NP_Output, data: output as usize },
            TagItem { tag: sys::dos::NP_CloseOutput, data: 0 },
            TagItem { tag: sys::dos::NP_Input, data: input as usize },
            TagItem { tag: sys::dos::NP_CloseInput, data: 0 },
            TagItem { tag: sys::dos::NP_Affinity, data: self.core.unwrap_or(sys::exec::ANY_CORE) as usize },
            match self.priority {
                Some(priority) => TagItem { tag: sys::dos::NP_Priority, data: priority as isize as usize },
                None => TagItem { tag: sys::utility::TAG_IGNORE, data: 0 },
            },
            TagItem::default(),
        ];
        // The closure and what it took are the new process's from here.
        fence(Ordering::Release);
        // SAFETY: a tag list ended by TAG_DONE.
        let process = unsafe { dos.sys().CreateNewProc(tags.as_ptr()) };
        let Some(process) = NonNull::new(process) else {
            let err = Error(unsafe { dos.sys().IoErr() });
            // SAFETY: nothing started, so the packet and the port are
            // this task's still.
            unsafe {
                drop(Box::from_raw(packet));
                exec.sys().DeleteMsgPort(port.as_ptr());
            }
            return Err(err);
        };
        Ok(JoinHandle { packet: Some(NonNull::new(packet).unwrap()), port, process, _not_send: PhantomData })
    }
}

/// `f` started as a process of its own, as [`Builder::new`] starts one.
pub fn spawn<F, T>(dos: &Dos, f: F) -> Result<JoinHandle<T>>
where
    F: FnOnce() -> T + Send + 'static,
    T: Send + 'static,
{
    Builder::new().spawn(dos, f)
}

/// What a spawned process starts at: its closure, from its tc_UserData,
/// run, and its result put back.
unsafe extern "C" fn entry<T: Send + 'static>(sys: *mut ExecBase) {
    // SAFETY: what dos hands an entry: exec's base.
    let exec = unsafe { Exec::from_raw(NonNull::new_unchecked(sys)) };
    fence(Ordering::Acquire);
    // SAFETY: this process's own Task, whose tc_UserData spawn set to the
    // packet, which the handle keeps until this has ended.
    let packet = unsafe {
        let me = exec.sys().FindTask(ptr::null());
        (*me).user_data as *mut Packet<T>
    };
    let run = unsafe { (*packet).run.take() }.expect("a task's closure, run once");
    let value = run();
    unsafe { (*packet).result = Some(value) };
    // The handle reads it once dos has replied the end message, after
    // this has returned.
    fence(Ordering::Release);
}

/// A spawned task, to wait for. Dropping it waits too.
pub struct JoinHandle<T> {
    packet: Option<NonNull<Packet<T>>>,
    port: NonNull<MsgPort>,
    process: NonNull<Process>,
    _not_send: PhantomData<*mut ()>,
}

impl<T> JoinHandle<T> {
    /// The process, while it runs: its `Task` is its first field. Gone
    /// once it has ended.
    pub fn process(&self) -> *mut Process {
        self.process.as_ptr()
    }

    /// Waits for the task to end; what its closure answered. A task that
    /// was ended before it answered - killed - is a panic.
    pub fn join(mut self) -> T {
        self.wait().expect("a task's result: it was ended before it answered")
    }

    /// Waits for the end message, then takes the result and gives back
    /// the packet and the port.
    fn wait(&mut self) -> Option<T> {
        let packet = self.packet.take()?;
        let exec = exec();
        // SAFETY: the packet's end message, which dos replies to the port.
        let end_msg = unsafe { ptr::addr_of_mut!((*packet.as_ptr()).end_msg) };
        loop {
            // SAFETY: this task's port: wait for a message, take it.
            unsafe { exec.sys().WaitPort(self.port.as_ptr()) };
            let got = unsafe { exec.sys().GetMsg(self.port.as_ptr()) };
            if got == end_msg {
                break;
            }
        }
        fence(Ordering::Acquire);
        // SAFETY: the process is gone, so the packet and the port are this
        // task's alone again.
        unsafe {
            exec.sys().DeleteMsgPort(self.port.as_ptr());
            let mut packet = Box::from_raw(packet.as_ptr());
            packet.result.take()
        }
    }
}

impl<T> Drop for JoinHandle<T> {
    fn drop(&mut self) {
        drop(self.wait());
    }
}

/// The task this runs in.
pub fn current() -> *mut sys::libs::exec::tasks::Task {
    // SAFETY: null asks for the caller's own task.
    unsafe { exec().sys().FindTask(ptr::null()) }
}

/// The core this task is on now, from 0.
pub fn current_core() -> u32 {
    // SAFETY: the caller's own task, which is there while it runs.
    unsafe { (*current()).owner }
}

/// How many cores the machine runs.
pub fn core_count() -> u32 {
    // SAFETY: no arguments.
    unsafe { exec().sys().CoreCount() }
}

/// Waits `ticks` fiftieths of a second, giving the core to others.
pub fn delay(dos: &Dos, ticks: u32) {
    // SAFETY: a number of ticks.
    unsafe { dos.sys().Delay(ticks) }
}

fn exec() -> Exec {
    let base = NonNull::new(crate::rt::sys()).expect("exec, kept by the program's entry (or rt::set_exec)");
    // SAFETY: what the entry kept, exec's base.
    unsafe { Exec::from_raw(base) }
}
