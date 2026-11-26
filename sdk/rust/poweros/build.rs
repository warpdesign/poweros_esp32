// SPDX-License-Identifier: MIT
//! Puts the SDK's own folder on the linker's search path, so that the
//! programs' `-Tprogram_a64psci.ld` (.cargo/config.toml) finds the same
//! linker script Zig's programs are linked with. A search path a
//! dependency's build script gives is passed on to every program linked
//! against it.

use std::env;
use std::path::PathBuf;

fn main() {
    let manifest = PathBuf::from(env::var_os("CARGO_MANIFEST_DIR").expect("CARGO_MANIFEST_DIR"));
    let sdk = manifest.join("../..").canonicalize().expect("the SDK's folder, two above poweros");
    println!("cargo:rustc-link-search=native={}", sdk.display());
    println!("cargo:rerun-if-changed={}", sdk.join("program_a64psci.ld").display());
    println!("cargo:rerun-if-changed=build.rs");
}
