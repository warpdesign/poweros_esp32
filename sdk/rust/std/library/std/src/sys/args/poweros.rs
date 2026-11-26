//! The arguments: the program's name (`GetProgramName`, the command it
//! was started as), then the rest of the command line dos handed the
//! entry, split as the shell splits it.
//!
//! Words are split at spaces and tabs; a word in double quotes keeps its
//! spaces. Inside quotes, `*"` is a quote, `**` a star, `*N` a newline
//! and `*E` an escape, as dos's ReadArgs reads them. The line's newline
//! is left off.

pub use super::common::Args;
use crate::ffi::OsString;
use crate::sync::atomic::Ordering;
use crate::sys::pal::{self, abi};
use crate::vec::Vec;

pub fn args() -> Args {
    let mut args = Vec::new();
    let mut name = [0u8; 256];
    // SAFETY: a buffer of its size.
    if unsafe { abi::get_program_name(name.as_mut_ptr(), name.len() as u32) } {
        let len = name.iter().position(|&b| b == 0).unwrap_or(name.len());
        args.push(os_string(name[..len].to_vec()));
    } else {
        args.push(OsString::new());
    }
    let start = pal::ARGS.load(Ordering::Acquire);
    let len = pal::ARGS_LEN.load(Ordering::Acquire);
    if !start.is_null() && len > 0 {
        // SAFETY: the command line dos handed the entry, which outlives
        // the program.
        let line = unsafe { crate::slice::from_raw_parts(start, len) };
        for word in split(line) {
            args.push(os_string(word));
        }
    }
    Args::new(args)
}

fn os_string(bytes: Vec<u8>) -> OsString {
    // SAFETY: on this target an OsString is any bytes.
    unsafe { OsString::from_encoded_bytes_unchecked(bytes) }
}

/// The line's words.
fn split(line: &[u8]) -> Vec<Vec<u8>> {
    let mut words = Vec::new();
    let mut at = 0;
    while at < line.len() {
        match line[at] {
            b' ' | b'\t' | b'\n' | b'\r' => at += 1,
            b'"' => {
                at += 1;
                let mut word = Vec::new();
                while at < line.len() && line[at] != b'"' {
                    if line[at] == b'*' && at + 1 < line.len() {
                        at += 1;
                        word.push(match line[at] {
                            b'N' | b'n' => b'\n',
                            b'E' | b'e' => 0x1B,
                            other => other,
                        });
                    } else {
                        word.push(line[at]);
                    }
                    at += 1;
                }
                at += 1;
                words.push(word);
            }
            _ => {
                let from = at;
                while at < line.len() && !matches!(line[at], b' ' | b'\t' | b'\n' | b'\r') {
                    at += 1;
                }
                words.push(line[from..at].to_vec());
            }
        }
    }
    words
}
