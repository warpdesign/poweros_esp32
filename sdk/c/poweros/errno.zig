// SPDX-License-Identifier: MIT
//! Linux's error numbers, which musl's errno and strerror have, and dos's
//! codes (IoErr) as them.

const sdk = @import("sdk");
const dos = sdk.dos;

pub const E = struct {
    pub const PERM = 1;
    pub const NOENT = 2;
    pub const SRCH = 3;
    pub const INTR = 4;
    pub const IO = 5;
    pub const NXIO = 6;
    pub const @"2BIG" = 7;
    pub const NOEXEC = 8;
    pub const BADF = 9;
    pub const CHILD = 10;
    pub const AGAIN = 11;
    pub const NOMEM = 12;
    pub const ACCES = 13;
    pub const FAULT = 14;
    pub const BUSY = 16;
    pub const EXIST = 17;
    pub const XDEV = 18;
    pub const NODEV = 19;
    pub const NOTDIR = 20;
    pub const ISDIR = 21;
    pub const INVAL = 22;
    pub const NFILE = 23;
    pub const MFILE = 24;
    pub const NOTTY = 25;
    pub const FBIG = 27;
    pub const NOSPC = 28;
    pub const SPIPE = 29;
    pub const ROFS = 30;
    pub const MLINK = 31;
    pub const PIPE = 32;
    pub const RANGE = 34;
    pub const NAMETOOLONG = 36;
    pub const NOLCK = 37;
    pub const NOSYS = 38;
    pub const NOTEMPTY = 39;
    pub const LOOP = 40;
    pub const OVERFLOW = 75;
    pub const NOTSUP = 95;
    pub const TIMEDOUT = 110;
};

/// The errno for a dos code; EIO for one that has none closer.
pub fn fromDos(code: i32) isize {
    return switch (code) {
        dos.ERROR_OBJECT_NOT_FOUND, dos.ERROR_DIR_NOT_FOUND, dos.ERROR_DEVICE_NOT_MOUNTED, dos.ERROR_NO_DISK => E.NOENT,
        dos.ERROR_OBJECT_EXISTS => E.EXIST,
        dos.ERROR_OBJECT_IN_USE, dos.ERROR_LOCK_COLLISION => E.BUSY,
        dos.ERROR_DIRECTORY_NOT_EMPTY => E.NOTEMPTY,
        dos.ERROR_DISK_WRITE_PROTECTED => E.ROFS,
        dos.ERROR_WRITE_PROTECTED, dos.ERROR_DELETE_PROTECTED, dos.ERROR_READ_PROTECTED => E.ACCES,
        dos.ERROR_DISK_FULL => E.NOSPC,
        dos.ERROR_NO_FREE_STORE => E.NOMEM,
        dos.ERROR_RENAME_ACROSS_DEVICES => E.XDEV,
        dos.ERROR_OBJECT_TOO_LARGE => E.FBIG,
        dos.ERROR_TOO_MANY_LEVELS => E.LOOP,
        dos.ERROR_LINE_TOO_LONG, dos.ERROR_INVALID_COMPONENT_NAME => E.NAMETOOLONG,
        dos.ERROR_OBJECT_WRONG_TYPE => E.NOTDIR,
        dos.ERROR_SEEK_ERROR, dos.ERROR_BAD_NUMBER, dos.ERROR_INVALID_ARGUMENT => E.INVAL,
        dos.ERROR_NOT_IMPLEMENTED, dos.ERROR_ACTION_NOT_KNOWN => E.NOSYS,
        dos.ERROR_LOCK_TIMEOUT => E.TIMEDOUT,
        dos.ERROR_BREAK => E.INTR,
        dos.ERROR_BROKEN_PIPE => E.PIPE,
        dos.ERROR_IS_SOFT_LINK => E.LOOP,
        else => E.IO,
    };
}
