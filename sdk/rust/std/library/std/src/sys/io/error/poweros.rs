//! dos's errors as std's: the code a failed call leaves (`IoErr`) is the
//! OS error's number, its kind told from the code, its text dos's own
//! (`Fault`).

use crate::fmt;
use crate::io::ErrorKind;
use crate::sys::pal::abi;

// dos's codes (sdk/libs/dos/dos.zig's ERROR_*).
const ERROR_NO_FREE_STORE: i32 = 103;
const ERROR_BAD_TEMPLATE: i32 = 114;
const ERROR_BAD_NUMBER: i32 = 115;
const ERROR_REQUIRED_ARG_MISSING: i32 = 116;
const ERROR_LINE_TOO_LONG: i32 = 120;
const ERROR_OBJECT_IN_USE: i32 = 202;
const ERROR_OBJECT_EXISTS: i32 = 203;
const ERROR_DIR_NOT_FOUND: i32 = 204;
const ERROR_OBJECT_NOT_FOUND: i32 = 205;
const ERROR_OBJECT_TOO_LARGE: i32 = 207;
const ERROR_ACTION_NOT_KNOWN: i32 = 209;
const ERROR_INVALID_COMPONENT_NAME: i32 = 210;
const ERROR_OBJECT_WRONG_TYPE: i32 = 212;
const ERROR_DISK_WRITE_PROTECTED: i32 = 214;
const ERROR_RENAME_ACROSS_DEVICES: i32 = 215;
const ERROR_DIRECTORY_NOT_EMPTY: i32 = 216;
const ERROR_TOO_MANY_LEVELS: i32 = 217;
const ERROR_DEVICE_NOT_MOUNTED: i32 = 218;
const ERROR_SEEK_ERROR: i32 = 219;
const ERROR_DISK_FULL: i32 = 221;
const ERROR_DELETE_PROTECTED: i32 = 222;
const ERROR_WRITE_PROTECTED: i32 = 223;
const ERROR_READ_PROTECTED: i32 = 224;
const ERROR_NOT_IMPLEMENTED: i32 = 236;
const ERROR_LOCK_COLLISION: i32 = 241;
const ERROR_LOCK_TIMEOUT: i32 = 242;
const ERROR_BREAK: i32 = 304;

/// The code the caller's last failed dos call left.
pub fn errno() -> i32 {
    abi::io_err()
}

/// Ctrl-C: dos's break, which a call that is stopped by it says.
pub fn is_interrupted(code: i32) -> bool {
    code == ERROR_BREAK
}

pub fn decode_error_kind(code: i32) -> ErrorKind {
    match code {
        ERROR_OBJECT_NOT_FOUND | ERROR_DIR_NOT_FOUND | ERROR_DEVICE_NOT_MOUNTED => ErrorKind::NotFound,
        ERROR_OBJECT_EXISTS => ErrorKind::AlreadyExists,
        ERROR_OBJECT_IN_USE | ERROR_LOCK_COLLISION => ErrorKind::ResourceBusy,
        ERROR_DIRECTORY_NOT_EMPTY => ErrorKind::DirectoryNotEmpty,
        ERROR_DISK_WRITE_PROTECTED => ErrorKind::ReadOnlyFilesystem,
        ERROR_WRITE_PROTECTED | ERROR_DELETE_PROTECTED | ERROR_READ_PROTECTED => ErrorKind::PermissionDenied,
        ERROR_DISK_FULL => ErrorKind::StorageFull,
        ERROR_NO_FREE_STORE => ErrorKind::OutOfMemory,
        ERROR_RENAME_ACROSS_DEVICES => ErrorKind::CrossesDevices,
        ERROR_OBJECT_TOO_LARGE => ErrorKind::FileTooLarge,
        ERROR_TOO_MANY_LEVELS => ErrorKind::FilesystemLoop,
        ERROR_LINE_TOO_LONG | ERROR_INVALID_COMPONENT_NAME => ErrorKind::InvalidFilename,
        ERROR_BAD_TEMPLATE | ERROR_BAD_NUMBER | ERROR_REQUIRED_ARG_MISSING | ERROR_OBJECT_WRONG_TYPE | ERROR_SEEK_ERROR => {
            ErrorKind::InvalidInput
        }
        ERROR_NOT_IMPLEMENTED | ERROR_ACTION_NOT_KNOWN => ErrorKind::Unsupported,
        ERROR_LOCK_TIMEOUT => ErrorKind::TimedOut,
        ERROR_BREAK => ErrorKind::Interrupted,
        _ => ErrorKind::Uncategorized,
    }
}

/// dos's text for `code` (`Fault`), "dos error" where it has none.
pub fn format_error(code: i32, f: &mut fmt::Formatter<'_>) -> fmt::Result {
    let mut text = [0u8; 128];
    // SAFETY: a buffer of that length.
    let len = unsafe { abi::fault(code, text.as_mut_ptr(), text.len() as i32) };
    let len = (len.max(0) as usize).min(text.len());
    match crate::str::from_utf8(&text[..len]) {
        Ok(said) if !said.is_empty() => f.write_str(said),
        _ => f.write_str("dos error"),
    }
}
