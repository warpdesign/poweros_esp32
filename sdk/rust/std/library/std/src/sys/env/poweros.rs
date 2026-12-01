//! The environment: dos's variables. `var` is what the shell's `$name`
//! is - the calling process's local variable (`Set`), else the global
//! one in ENV: (`Setenv`) - and `vars` lists both, a local one hiding a
//! global one of the same name.
//!
//! `set_var` and `remove_var` change the calling thread's local ones:
//! each thread is a dos process with variables of its own, copied from
//! the thread that started it, and so are the commands it runs
//! (`process::Command`). The global ones are the machine's, kept in
//! files, and stay as they are. A variable removed while a global one has
//! its name is hidden from `var` and `vars` from then on, until it is set
//! again; a command started after still sees the global one.
//!
//! The main task's variables are the shell's: a command runs on the
//! shell's process. So what the program set or removed there is put back
//! as it was as the program ends.

use crate::ffi::{CStr, CString, OsStr, OsString};
use crate::os::poweros::ffi::{OsStrExt, OsStringExt};
use crate::sync::Mutex;
use crate::sys::pal::{abi, threads};
use crate::{fmt, io, vec};

pub struct Env {
    iter: vec::IntoIter<(OsString, OsString)>,
}

impl fmt::Debug for Env {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_list().entries(self.iter.as_slice()).finish()
    }
}

impl Iterator for Env {
    type Item = (OsString, OsString);
    fn next(&mut self) -> Option<(OsString, OsString)> {
        self.iter.next()
    }
    fn size_hint(&self) -> (usize, Option<usize>) {
        self.iter.size_hint()
    }
}

/// What the program changed of the main task's variables: each name's
/// local value before the first change, to be put back; and the names
/// removed, whose global value `var` no longer answers.
struct Changes {
    saved: Vec<(CString, Option<Vec<u8>>)>,
    hidden: Vec<CString>,
}

static CHANGES: Mutex<Changes> = Mutex::new(Changes { saved: Vec::new(), hidden: Vec::new() });

fn changes() -> crate::sync::MutexGuard<'static, Changes> {
    CHANGES.lock().unwrap_or_else(|poisoned| poisoned.into_inner())
}

fn name_of(key: &OsStr) -> io::Result<CString> {
    if key.is_empty() || key.as_bytes().contains(&b'=') {
        return Err(io::const_error!(io::ErrorKind::InvalidInput, "a variable's name is not empty and has no '='"));
    }
    CString::new(key.as_bytes()).map_err(|_| io::const_error!(io::ErrorKind::InvalidInput, "a variable's name with a NUL in it"))
}

/// `name`'s value as `GetVar` answers it with `flags`: as long as it is.
fn get(name: &CStr, flags: u32) -> Option<Vec<u8>> {
    let mut size = 256usize;
    loop {
        let mut buf = vec![0u8; size];
        // SAFETY: a C string, a buffer of that size.
        let got = unsafe { abi::get_var(name.as_ptr().cast(), buf.as_mut_ptr(), size as isize, flags | abi::LV_VAR) };
        if got < 0 {
            return None;
        }
        let whole = abi::io_err().max(0) as usize;
        if whole < size {
            buf.truncate(got as usize);
            return Some(buf);
        }
        size = whole + 1;
    }
}

pub fn getenv(key: &OsStr) -> Option<OsString> {
    let name = CString::new(key.as_bytes()).ok()?;
    let local = get(&name, abi::GVF_LOCAL_ONLY);
    if local.is_some() {
        return local.map(OsString::from_vec);
    }
    if changes().hidden.iter().any(|hidden| *hidden == name) {
        return None;
    }
    get(&name, abi::GVF_GLOBAL_ONLY).map(OsString::from_vec)
}

/// On the main task, `name`'s local value kept before its first change.
fn save(name: &CString) {
    if !threads::on_main() {
        return;
    }
    let mut changes = changes();
    if changes.saved.iter().all(|(saved, _)| saved != name) {
        let before = get(name, abi::GVF_LOCAL_ONLY);
        changes.saved.push((name.clone(), before));
    }
}

pub unsafe fn setenv(key: &OsStr, value: &OsStr) -> io::Result<()> {
    let name = name_of(key)?;
    save(&name);
    let value = value.as_bytes();
    // SAFETY: a C string, and the value's bytes.
    if !unsafe { abi::set_var(name.as_ptr().cast(), value.as_ptr(), value.len() as isize, abi::GVF_LOCAL_ONLY | abi::LV_VAR) } {
        return Err(io::Error::last_os_error());
    }
    if threads::on_main() {
        changes().hidden.retain(|hidden| *hidden != name);
    }
    Ok(())
}

pub unsafe fn unsetenv(key: &OsStr) -> io::Result<()> {
    let name = name_of(key)?;
    save(&name);
    // SAFETY: a C string. A variable that is not there is not an error.
    unsafe { abi::delete_var(name.as_ptr().cast(), abi::GVF_LOCAL_ONLY | abi::LV_VAR) };
    if threads::on_main() && get(&name, abi::GVF_GLOBAL_ONLY).is_some() {
        let mut changes = changes();
        if changes.hidden.iter().all(|hidden| *hidden != name) {
            changes.hidden.push(name);
        }
    }
    Ok(())
}

/// The calling process's local variables, by its pr_LocalVars, and the
/// global ones in ENV: whose names they do not have.
pub fn env() -> Env {
    let mut all: Vec<(OsString, OsString)> = Vec::new();
    let me = abi::find_self();
    // SAFETY: the caller's own Task, and its list of variables, which only
    // its own task changes.
    unsafe {
        if me.byte_add(abi::TASK_NODE_TYPE).cast::<u8>().read() == abi::NT_PROCESS {
            let list = me.byte_add(abi::PROCESS_LOCAL_VARS);
            let mut node = list.cast::<*mut u8>().read();
            loop {
                let next = node.cast::<*mut u8>().read();
                if next.is_null() {
                    break;
                }
                let var_type = node.add(abi::LOCAL_VAR_TYPE).read();
                if var_type & !abi::LVF_IGNORE == abi::LV_VAR as u8 && var_type & abi::LVF_IGNORE == 0 {
                    let name = CStr::from_ptr(node.add(abi::LOCAL_VAR_NAME).cast::<*const crate::ffi::c_char>().read());
                    let value = node.add(abi::LOCAL_VAR_VALUE).cast::<*const u8>().read();
                    let len = node.add(abi::LOCAL_VAR_LEN).cast::<u32>().read() as usize;
                    let value = if value.is_null() { &[][..] } else { crate::slice::from_raw_parts(value, len) };
                    all.push((OsString::from_vec(name.to_bytes().to_vec()), OsString::from_vec(value.to_vec())));
                }
                node = next;
            }
        }
    }
    let hidden: Vec<CString> = changes().hidden.clone();
    if let Ok(entries) = crate::fs::read_dir("ENV:") {
        for entry in entries.flatten() {
            if !entry.file_type().is_ok_and(|t| t.is_file()) {
                continue;
            }
            let key = entry.file_name();
            if all.iter().any(|(name, _)| *name == key) {
                continue;
            }
            let Ok(name) = CString::new(key.as_bytes()) else { continue };
            if hidden.contains(&name) {
                continue;
            }
            if let Some(value) = get(&name, abi::GVF_GLOBAL_ONLY) {
                all.push((key, OsString::from_vec(value)));
            }
        }
    }
    Env { iter: all.into_iter() }
}

/// The program's end, on the main task: each local variable it changed
/// put back as it was - the shell's own.
pub fn restore_main() {
    let saved = match CHANGES.try_lock() {
        Ok(mut changes) => crate::mem::take(&mut changes.saved),
        Err(crate::sync::TryLockError::Poisoned(p)) => crate::mem::take(&mut p.into_inner().saved),
        Err(crate::sync::TryLockError::WouldBlock) => return,
    };
    for (name, before) in saved {
        // SAFETY: C strings and the values' bytes.
        unsafe {
            match before {
                Some(value) => {
                    abi::set_var(name.as_ptr().cast(), value.as_ptr(), value.len() as isize, abi::GVF_LOCAL_ONLY | abi::LV_VAR);
                }
                None => {
                    abi::delete_var(name.as_ptr().cast(), abi::GVF_LOCAL_ONLY | abi::LV_VAR);
                }
            }
        }
    }
}
