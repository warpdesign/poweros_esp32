//! dos's paths, as far as std's `Path` can take them: `SYS:C/Dir`, where
//! `/` separates the parts and a name ending in `:` is a volume, a device
//! or an assign. A path with one before its first `/` is absolute - it
//! names its place whatever the current drawer is - and one pushed onto
//! another replaces it, as on other systems; nothing is put between a
//! `:` and what follows it (`RAM:` and `x` are `RAM:x`).
//!
//! The rest of `Path` is std's own rules: it splits at `/` only, so the
//! volume stays in the first part (`SYS:C`), and a `/` at the start - for
//! dos the parent of the current drawer - is a root to it. The calls that
//! use a path hand dos its bytes as they are, so what a path means is
//! always what dos makes of it.

use crate::ffi::OsStr;
use crate::path::{Path, PathBuf, Prefix};
use crate::{env, io};

path_separator_bytes!(b'/');

#[inline]
pub const fn is_verbatim_sep(b: u8) -> bool {
    is_sep_byte(b)
}

#[inline]
pub fn parse_prefix(_: &OsStr) -> Option<Prefix<'_>> {
    None
}

pub const HAS_PREFIXES: bool = false;

/// Whether `path` names a volume, a device or an assign: a `:` before
/// its first `/`.
pub(crate) fn is_absolute(path: &Path) -> bool {
    let bytes = path.as_os_str().as_encoded_bytes();
    let first_part = bytes.split(|&b| b == b'/').next().unwrap_or(&[]);
    first_part.contains(&b':')
}

/// `path` from the current drawer, if it is not absolute already: the
/// current drawer's name in front (`GetCurrentDirName`).
pub(crate) fn absolute(path: &Path) -> io::Result<PathBuf> {
    if is_absolute(path) {
        return Ok(path.to_path_buf());
    }
    let mut whole = env::current_dir()?;
    whole.push(path);
    Ok(whole)
}
