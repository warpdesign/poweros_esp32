//! Commands: a line the shell runs (`SystemTagList`), as a command typed
//! at a prompt is. `Command::new("Dir").arg("SYS:")` is `Dir SYS:`: the
//! shell finds it - a built-in, a resident, in C: or the path - reads its
//! arguments with `ReadArgs`, and answers its return code (0, 5 WARN, 10
//! ERROR, 20 FAIL). An argument with a space or a character the shell or
//! `ReadArgs` would take for its own is put in quotes, with `*"`, `**`,
//! `*N`, `*E` inside them and `*$`, `` *` `` for a variable's and a
//! backquote's character; one without stays as it is, so a keyword
//! (`ALL`) is still one.
//!
//! **Waiting.** `SystemTagList` waits for the command, so a child is a
//! thread of std's that runs it and keeps its return code: `wait` joins
//! that thread. `kill` asks the command to stop - Ctrl-C, sent to the
//! shell it runs on, as `Break` sends it - which a command does where it
//! looks for it; the shell is named for the purpose (`std command <n>`,
//! which its CLI's number follows).
//!
//! **Streams.** The command reads `stdin` and writes `stdout`
//! (`SYS_Input`, `SYS_Output`): the program's own, NIL:, a file, or a
//! pipe (PIPE:, sys/pipe/poweros.rs). Its errors go where the shell
//! sends a command's - its output - unless `stderr` is NIL: or a pipe,
//! which the line names (`*>NIL:`, `*>PIPE:...`).
//!
//! The shell runs it with no limit on the return codes (`FailAt`): it does
//! not say a command failed - the program reads the code - and a `Set`
//! that fails does not keep the command from running.
//!
//! **Its environment** is the shell's local variables: one `Set` line for
//! each variable given, before the command, an `Unset` for each removed;
//! a cleared environment is not had - the global variables are dos's.
//! **Its drawer** is the program's current one, or `current_dir`'s, which
//! the shell starts in (`NP_CurrentDir`).

use super::env::{CommandEnv, CommandEnvs, CommandResolvedEnvs};
pub use crate::ffi::OsString as EnvKey;
use crate::ffi::{CString, OsStr, OsString};
use crate::num::NonZero;
use crate::os::poweros::ffi::OsStrExt;
use crate::path::Path;
use crate::process::StdioPipes;
use crate::sync::Arc;
use crate::sync::atomic::{AtomicBool, Ordering};
use crate::sys::fs::File;
use crate::sys::pal::abi;
use crate::sys::pipe::{self, Pipe};
use crate::thread::{self, JoinHandle};
use crate::{fmt, io};

////////////////////////////////////////////////////////////////////////////////
// Command
////////////////////////////////////////////////////////////////////////////////

pub struct Command {
    program: OsString,
    args: Vec<OsString>,
    env: CommandEnv,

    cwd: Option<OsString>,
    stdin: Option<Stdio>,
    stdout: Option<Stdio>,
    stderr: Option<Stdio>,
}

#[derive(Debug)]
pub enum Stdio {
    Inherit,
    Null,
    MakePipe,
    ParentStdout,
    ParentStderr,
    InheritFile(File),
    InheritPipe(Pipe),
}

/// What a command's stream is, for the thread that runs it: a handle of
/// the program's, lent, or one the thread holds until the command ends,
/// then closes - a pipe's other end, NIL:, a file.
enum Held {
    Lent(abi::FileHandle),
    Pipe(Pipe),
    File(File),
    Nil(abi::FileHandle),
}

impl Held {
    fn handle(&self) -> abi::FileHandle {
        match self {
            Held::Lent(handle) | Held::Nil(handle) => *handle,
            Held::Pipe(pipe) => pipe.handle(),
            Held::File(file) => file.handle(),
        }
    }
}

impl Drop for Held {
    fn drop(&mut self) {
        if let Held::Nil(handle) = *self {
            crate::sys::pal::open::closed(handle);
            // SAFETY: NIL:, which `nil` opened.
            unsafe { abi::close(handle) };
        }
    }
}

fn nil(mode: i32) -> io::Result<Held> {
    // SAFETY: a C string.
    let handle = unsafe { abi::open(c"NIL:".as_ptr().cast(), mode) };
    if handle.is_null() {
        return Err(io::Error::last_os_error());
    }
    crate::sys::pal::open::opened(crate::sys::pal::open::Kind::File, handle);
    Ok(Held::Nil(handle))
}

/// A command's streams, the program's side of its pipes, and what the
/// line says of its errors.
struct Streams {
    input: Held,
    output: Held,
    /// `*>...` for its errors; none to leave them where the shell puts
    /// them.
    errors: Option<CString>,
    /// Errors' pipe: its writer done once the command is.
    errors_done: Option<Arc<AtomicBool>>,
    pipes: StdioPipes,
}

impl Stdio {
    /// A copy of one that holds nothing; None for a file or a pipe, which
    /// goes to the one command it is given to.
    fn copied(&self) -> Option<Stdio> {
        Some(match self {
            Stdio::Inherit => Stdio::Inherit,
            Stdio::Null => Stdio::Null,
            Stdio::MakePipe => Stdio::MakePipe,
            Stdio::ParentStdout => Stdio::ParentStdout,
            Stdio::ParentStderr => Stdio::ParentStderr,
            Stdio::InheritFile(_) | Stdio::InheritPipe(_) => return None,
        })
    }
}

/// What `slot` asks for, `default` if nothing: a file or a pipe is taken
/// from it, the rest copied, so the command may be spawned again.
fn pick(slot: &mut Option<Stdio>, default: Stdio) -> Stdio {
    match slot {
        None => default,
        Some(stdio) => stdio.copied().unwrap_or_else(|| slot.take().unwrap()),
    }
}

impl Command {
    pub fn new(program: &OsStr) -> Command {
        Command {
            program: program.to_owned(),
            args: vec![program.to_owned()],
            env: Default::default(),
            cwd: None,
            stdin: None,
            stdout: None,
            stderr: None,
        }
    }

    pub fn arg(&mut self, arg: &OsStr) {
        self.args.push(arg.to_owned());
    }

    pub fn env_mut(&mut self) -> &mut CommandEnv {
        &mut self.env
    }

    pub fn cwd(&mut self, dir: &OsStr) {
        self.cwd = Some(dir.to_owned());
    }

    pub fn stdin(&mut self, stdin: Stdio) {
        self.stdin = Some(stdin);
    }

    pub fn stdout(&mut self, stdout: Stdio) {
        self.stdout = Some(stdout);
    }

    pub fn stderr(&mut self, stderr: Stdio) {
        self.stderr = Some(stderr);
    }

    pub fn get_program(&self) -> &OsStr {
        &self.program
    }

    pub fn get_args(&self) -> CommandArgs<'_> {
        let mut iter = self.args.iter();
        iter.next();
        CommandArgs { iter }
    }

    pub fn get_envs(&self) -> CommandEnvs<'_> {
        self.env.iter()
    }

    pub fn get_env_clear(&self) -> bool {
        self.env.does_clear()
    }

    pub fn get_resolved_envs(&self) -> CommandResolvedEnvs {
        CommandResolvedEnvs::new(self.env.capture())
    }

    pub fn get_current_dir(&self) -> Option<&Path> {
        self.cwd.as_ref().map(|cs| Path::new(cs))
    }

    /// The lines the shell runs: a `Set` or an `Unset` for each variable
    /// changed, then the command and its arguments, then where its
    /// errors go.
    fn line(&self, errors: Option<&CString>) -> io::Result<CString> {
        // No line's return code stops the lines after it, nor makes the
        // shell say it failed: the program reads the code.
        let mut line = b"FailAt 2147483647\n".to_vec();
        for (key, value) in self.env.iter() {
            match value {
                Some(value) => {
                    line.extend_from_slice(b"Set ");
                    quote(&mut line, key.as_bytes());
                    line.push(b' ');
                    quote(&mut line, value.as_bytes());
                }
                None => {
                    line.extend_from_slice(b"Unset ");
                    quote(&mut line, key.as_bytes());
                }
            }
            line.push(b'\n');
        }
        for (i, arg) in self.args.iter().enumerate() {
            if i > 0 {
                line.push(b' ');
            }
            quote(&mut line, if i == 0 { self.program.as_bytes() } else { arg.as_bytes() });
        }
        if let Some(errors) = errors {
            line.extend_from_slice(b" *>");
            line.extend_from_slice(errors.as_bytes());
        }
        line.push(b'\n');
        CString::new(line).map_err(|_| io::const_error!(io::ErrorKind::InvalidInput, "a command with a NUL in it"))
    }

    /// The command's streams, from what was asked or `default`.
    fn streams(&mut self, default: Stdio, needs_stdin: bool) -> io::Result<Streams> {
        let mut pipes = StdioPipes { stdin: None, stdout: None, stderr: None };
        let default_is_pipe = matches!(default, Stdio::MakePipe);
        let stdin_default = if !needs_stdin {
            Stdio::Null
        } else if default_is_pipe {
            Stdio::MakePipe
        } else {
            Stdio::Inherit
        };
        let input = match pick(&mut self.stdin, stdin_default) {
            Stdio::Inherit => Held::Lent(abi::input()),
            Stdio::Null => nil(abi::MODE_OLDFILE)?,
            Stdio::MakePipe => {
                let (reader, writer) = pipe::pipe()?;
                pipes.stdin = Some(writer);
                Held::Pipe(reader)
            }
            Stdio::ParentStdout => Held::Lent(abi::output()),
            Stdio::ParentStderr => Held::Lent(error_output()),
            Stdio::InheritFile(file) => Held::File(file),
            Stdio::InheritPipe(pipe) => Held::Pipe(pipe),
        };
        let output = match pick(&mut self.stdout, default) {
            Stdio::Inherit | Stdio::ParentStdout => Held::Lent(abi::output()),
            Stdio::Null => nil(abi::MODE_NEWFILE)?,
            Stdio::MakePipe => {
                let (reader, writer) = pipe::pipe()?;
                pipes.stdout = Some(reader);
                Held::Pipe(writer)
            }
            Stdio::ParentStderr => Held::Lent(error_output()),
            Stdio::InheritFile(file) => Held::File(file),
            Stdio::InheritPipe(pipe) => Held::Pipe(pipe),
        };
        let stderr = pick(&mut self.stderr, if default_is_pipe { Stdio::MakePipe } else { Stdio::Inherit });
        let (errors, errors_done) = match stderr {
            Stdio::Null => (Some(CString::from(c"NIL:")), None),
            Stdio::MakePipe => {
                let name = pipe::new_name();
                let done = Arc::new(AtomicBool::new(false));
                pipes.stderr = Some(Pipe::reader_for(&name, Arc::clone(&done))?);
                (Some(name), Some(done))
            }
            // The shell's own: its output, which is the command's.
            _ => (None, None),
        };
        Ok(Streams { input, output, errors, errors_done, pipes })
    }

    pub fn spawn(&mut self, default: Stdio, needs_stdin: bool) -> io::Result<(Process, StdioPipes)> {
        let streams = self.streams(default, needs_stdin)?;
        let line = self.line(streams.errors.as_ref())?;
        let cwd = match &self.cwd {
            None => None,
            Some(dir) => Some(crate::sys::helpers::run_path_with_cstr(Path::new(dir), &|name| {
                // SAFETY: a C string.
                let lock = unsafe { abi::lock(name.as_ptr().cast(), abi::SHARED_LOCK) };
                if lock.is_null() { Err(io::Error::last_os_error()) } else { Ok(Lock(lock)) }
            })?),
        };
        let Streams { input, output, errors_done, pipes, .. } = streams;
        static COUNT: crate::sync::atomic::AtomicU32 = crate::sync::atomic::AtomicU32::new(0);
        let name = CString::new(crate::format!("std command {}-{}", getpid(), COUNT.fetch_add(1, Ordering::Relaxed))).unwrap();
        let run = Run { line, input, output, cwd, errors_done, name: name.clone() };
        let thread = thread::Builder::new().name("std command waiter".into()).stack_size(32 * 1024).spawn(move || run.run())?;
        let id = thread.thread().id().as_u64().get() as u32;
        Ok((Process { thread: Some(thread), status: None, id, name }, pipes))
    }
}

/// A lock for the command's drawer, which its shell takes over.
struct Lock(abi::FileLock);

/// What the thread that runs a command takes with it.
struct Run {
    line: CString,
    input: Held,
    output: Held,
    cwd: Option<Lock>,
    errors_done: Option<Arc<AtomicBool>>,
    /// The shell's process's name, for `kill`.
    name: CString,
}

// SAFETY: dos's handles and lock, used by the one thread they go to.
unsafe impl Send for Run {}

impl Run {
    /// The command run: its return code, or the error it could not start
    /// with. Its streams are closed once it has ended - the end of its
    /// pipes for the program.
    fn run(self) -> Result<i32, i32> {
        let tag = |tag, data| abi::TagItem { tag, data };
        let mut tags = [
            tag(abi::SYS_INPUT, self.input.handle() as usize),
            tag(abi::SYS_OUTPUT, self.output.handle() as usize),
            tag(abi::NP_NAME, self.name.as_ptr() as usize),
            tag(abi::TAG_IGNORE, 0),
            tag(abi::TAG_DONE, 0),
        ];
        if let Some(lock) = &self.cwd {
            tags[3] = tag(abi::NP_CURRENT_DIR, lock.0 as usize);
        }
        // SAFETY: a C string and a tag list ended by TAG_DONE; the streams
        // and the lock are there until the call returns, and the lock is the
        // shell's then.
        let rc = unsafe { abi::system_tag_list(self.line.as_ptr().cast(), tags.as_ptr()) };
        let result = if rc < 0 { Err(abi::io_err()) } else { Ok(rc) };
        if rc < 0 {
            if let Some(lock) = &self.cwd {
                // SAFETY: the lock, which no shell took.
                unsafe { abi::unlock(lock.0) };
            }
        }
        if let Some(done) = &self.errors_done {
            done.store(true, Ordering::Release);
        }
        result
    }
}

fn error_output() -> abi::FileHandle {
    let errors = abi::error_output();
    if errors.is_null() { abi::output() } else { errors }
}

/// `arg` onto `line` as the shell and ReadArgs take it back: as it is
/// where nothing in it is theirs, else in quotes.
fn quote(line: &mut Vec<u8>, arg: &[u8]) {
    const SPECIAL: &[u8] = b" \t\n\x1b\";<>|$`*+=";
    if !arg.is_empty() && !arg.iter().any(|b| SPECIAL.contains(b)) {
        line.extend_from_slice(arg);
        return;
    }
    line.push(b'"');
    for &b in arg {
        match b {
            b'"' => line.extend_from_slice(b"*\""),
            b'*' => line.extend_from_slice(b"**"),
            b'\n' => line.extend_from_slice(b"*N"),
            0x1b => line.extend_from_slice(b"*E"),
            b'$' => line.extend_from_slice(b"*$"),
            b'`' => line.extend_from_slice(b"*`"),
            _ => line.push(b),
        }
    }
    line.push(b'"');
}

pub fn output(cmd: &mut Command) -> io::Result<(ExitStatus, Vec<u8>, Vec<u8>)> {
    let (mut process, mut pipes) = cmd.spawn(Stdio::MakePipe, false)?;
    drop(pipes.stdin.take());
    let (mut stdout, mut stderr) = (Vec::new(), Vec::new());
    match (pipes.stdout.take(), pipes.stderr.take()) {
        (None, None) => {}
        (Some(out), None) => {
            out.read_to_end(&mut stdout)?;
        }
        (None, Some(err)) => {
            err.read_to_end(&mut stderr)?;
        }
        (Some(out), Some(err)) => read_output(out, &mut stdout, err, &mut stderr)?,
    }
    let status = process.wait()?;
    Ok((status, stdout, stderr))
}

impl From<ChildPipe> for Stdio {
    fn from(pipe: ChildPipe) -> Stdio {
        Stdio::InheritPipe(pipe)
    }
}

impl From<io::Stdout> for Stdio {
    fn from(_: io::Stdout) -> Stdio {
        Stdio::ParentStdout
    }
}

impl From<io::Stderr> for Stdio {
    fn from(_: io::Stderr) -> Stdio {
        Stdio::ParentStderr
    }
}

impl From<File> for Stdio {
    fn from(file: File) -> Stdio {
        Stdio::InheritFile(file)
    }
}

impl fmt::Debug for Command {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        if f.alternate() {
            let mut debug_command = f.debug_struct("Command");
            debug_command.field("program", &self.program).field("args", &self.args);
            if !self.env.is_unchanged() {
                debug_command.field("env", &self.env);
            }
            if self.cwd.is_some() {
                debug_command.field("cwd", &self.cwd);
            }
            if self.stdin.is_some() {
                debug_command.field("stdin", &self.stdin);
            }
            if self.stdout.is_some() {
                debug_command.field("stdout", &self.stdout);
            }
            if self.stderr.is_some() {
                debug_command.field("stderr", &self.stderr);
            }
            debug_command.finish()
        } else {
            match self.line(None) {
                Ok(line) => f.write_str(&crate::string::String::from_utf8_lossy(line.as_bytes()).trim_end().replace('\n', "; ")),
                Err(_) => write!(f, "{:?}", self.args),
            }
        }
    }
}

/// A command's return code: 0 when it went well, 5 (WARN), 10 (ERROR),
/// 20 (FAIL) - or any other a program gives.
#[derive(PartialEq, Eq, Clone, Copy, Debug, Default)]
pub struct ExitStatus(i32);

impl ExitStatus {
    pub fn exit_ok(&self) -> Result<(), ExitStatusError> {
        match NonZero::new(self.0) {
            None => Ok(()),
            Some(code) => Err(ExitStatusError(code)),
        }
    }

    pub fn code(&self) -> Option<i32> {
        Some(self.0)
    }
}

impl fmt::Display for ExitStatus {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "return code: {}", self.0)
    }
}

#[derive(PartialEq, Eq, Clone, Copy, Debug)]
pub struct ExitStatusError(NonZero<i32>);

impl Into<ExitStatus> for ExitStatusError {
    fn into(self) -> ExitStatus {
        ExitStatus(self.0.get())
    }
}

impl ExitStatusError {
    pub fn code(self) -> Option<NonZero<i32>> {
        Some(self.0)
    }
}

#[derive(PartialEq, Eq, Clone, Copy, Debug)]
pub struct ExitCode(u8);

impl ExitCode {
    pub const SUCCESS: ExitCode = ExitCode(0);
    pub const FAILURE: ExitCode = ExitCode(1);

    pub fn as_i32(&self) -> i32 {
        self.0 as i32
    }
}

impl From<u8> for ExitCode {
    fn from(code: u8) -> Self {
        Self(code)
    }
}

/// A command running: the thread of std's that waits for it.
pub struct Process {
    thread: Option<JoinHandle<Result<i32, i32>>>,
    status: Option<ExitStatus>,
    id: u32,
    /// The name of the shell that runs it.
    name: CString,
}

impl Process {
    /// The number of the thread that runs it.
    pub fn id(&self) -> u32 {
        self.id
    }

    /// Ctrl-C to the shell that runs the command, which the command stops
    /// by where it looks for it; nothing for one that has ended.
    pub fn kill(&mut self) -> io::Result<()> {
        if self.status.is_some() || self.thread.as_ref().is_none_or(|t| t.is_finished()) {
            return Ok(());
        }
        // The shell's CLI: the one whose process is called the name given
        // it, with the CLI's number after it ("std command 3-0 [4]").
        let wanted = self.name.as_bytes();
        for num in 1..=abi::max_cli() {
            let shell = abi::find_cli_proc(num);
            if shell.is_null() {
                continue;
            }
            // SAFETY: a CLI's process, read and signalled at once.
            unsafe {
                let name = abi::task_name(shell).to_bytes();
                if name.starts_with(wanted) && name[wanted.len()..].starts_with(b" [") {
                    abi::signal(shell, abi::SIGBREAKF_CTRL_C);
                    break;
                }
            }
        }
        Ok(())
    }

    pub fn wait(&mut self) -> io::Result<ExitStatus> {
        if let Some(status) = self.status {
            return Ok(status);
        }
        let thread = self.thread.take().ok_or(io::const_error!(io::ErrorKind::Other, "the command could not start"))?;
        match thread.join() {
            Ok(Ok(rc)) => {
                let status = ExitStatus(rc);
                self.status = Some(status);
                Ok(status)
            }
            Ok(Err(code)) => Err(io::Error::from_raw_os_error(code)),
            Err(_) => Err(io::const_error!(io::ErrorKind::Other, "the thread that ran the command panicked")),
        }
    }

    pub fn try_wait(&mut self) -> io::Result<Option<ExitStatus>> {
        if self.status.is_some() || self.thread.as_ref().is_some_and(|t| t.is_finished()) {
            return self.wait().map(Some);
        }
        Ok(None)
    }
}

pub struct CommandArgs<'a> {
    iter: crate::slice::Iter<'a, OsString>,
}

impl<'a> Iterator for CommandArgs<'a> {
    type Item = &'a OsStr;
    fn next(&mut self) -> Option<&'a OsStr> {
        self.iter.next().map(|os| &**os)
    }
    fn size_hint(&self) -> (usize, Option<usize>) {
        self.iter.size_hint()
    }
}

impl<'a> ExactSizeIterator for CommandArgs<'a> {
    fn len(&self) -> usize {
        self.iter.len()
    }
    fn is_empty(&self) -> bool {
        self.iter.is_empty()
    }
}

impl<'a> fmt::Debug for CommandArgs<'a> {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_list().entries(self.iter.clone()).finish()
    }
}

pub type ChildPipe = crate::sys::pipe::Pipe;

/// Both of a command's output pipes read to their ends at once: its
/// errors on a thread of their own, so neither fills while the other is
/// read.
pub fn read_output(out: ChildPipe, stdout: &mut Vec<u8>, err: ChildPipe, stderr: &mut Vec<u8>) -> io::Result<()> {
    let errors = thread::Builder::new().name("std command errors".into()).stack_size(32 * 1024).spawn(move || {
        let mut read = Vec::new();
        err.read_to_end(&mut read).map(|_| read)
    })?;
    let out_result = out.read_to_end(stdout);
    let err_result = errors.join().unwrap_or_else(|_| Err(io::const_error!(io::ErrorKind::Other, "reading the errors panicked")));
    out_result?;
    stderr.extend(err_result?);
    Ok(())
}

/// The program's number: the main task's (`Task.id`).
pub fn getpid() -> u32 {
    // SAFETY: the main task's Task, there as long as the program.
    unsafe { abi::task_id(crate::sys::pal::threads::main_task()) }
}
