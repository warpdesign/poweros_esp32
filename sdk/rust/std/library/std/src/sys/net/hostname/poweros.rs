//! The machine's name: bsdsocket.library's (GetHostName) - the one in
//! ENVARC:Sys/net/hostname, or "poweros" without one.

use crate::ffi::OsString;
use crate::io;
use crate::os::poweros::ffi::OsStringExt;
use crate::sys::net::with_own_base;
use crate::sys::pal::abi;

pub fn hostname() -> io::Result<OsString> {
    with_own_base(|sb| {
        let mut name = [0u8; 256];
        // SAFETY: the base, on this task; a buffer of that length.
        if unsafe { abi::get_host_name(sb, name.as_mut_ptr(), name.len() as u32) } < 0 {
            // SAFETY: as above.
            return Err(io::Error::from_raw_os_error(unsafe { abi::socket_errno(sb) }));
        }
        let length = name.iter().position(|&byte| byte == 0).unwrap_or(name.len());
        Ok(OsString::from_vec(name[..length].to_vec()))
    })
}
