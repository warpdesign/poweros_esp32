// SPDX-License-Identifier: MIT
//! `alloc` on exec's memory (poweros::heap): a `Vec` grown a word at a
//! time, `String`s made with `format!`, a `BTreeMap`, a `Box` aligned to
//! 64 bytes - more than exec's blocks are - and, once they are dropped,
//! the memory free again as it was before.
//!
//! `RustHeap <n>` makes the vector n long (default 10000).

#![no_std]
#![no_main]

extern crate alloc;

use alloc::boxed::Box;
use alloc::collections::BTreeMap;
use alloc::format;
use alloc::string::String;
use alloc::vec::Vec;
use core::fmt::Write;

use poweros::dos::{self, Dos};
use poweros::exec::{Exec, MEMF_ANY};

poweros::entry!(main);
poweros::version!("RustHeap", "1.0", "26.11.2026");

/// Aligned past exec's 16 bytes, which the allocator has to see to.
#[repr(C, align(64))]
struct Line([u8; 64]);

fn main(sys: &Exec, args: &[u8]) -> i32 {
    let Some(dos) = Dos::open(sys) else { return dos::RETURN_FAIL };
    let mut out = dos.output();
    let count = core::str::from_utf8(args).ok().and_then(|text| text.trim().parse::<usize>().ok()).unwrap_or(10_000);

    let before = sys.avail_mem(MEMF_ANY);
    let failed = {
        let mut failed = 0;

        let mut numbers: Vec<u64> = Vec::new();
        for n in 0..count as u64 {
            numbers.push(n * n);
        }
        let sum: u64 = numbers.iter().sum();
        let expected = (0..count as u64).map(|n| n * n).fold(0u64, |a, b| a.wrapping_add(b));
        let good = sum == expected;
        failed += usize::from(!good);
        let _ = writeln!(out, "Vec: {} squares, their sum {} ({})", numbers.len(), sum, if good { "right" } else { "WRONG" });

        let mut words: Vec<String> = (1..=5).map(|n| format!("word{}", n * 7 % 5)).collect();
        words.sort();
        words.dedup();
        let joined = words.join(", ");
        let good = joined == "word0, word1, word2, word3, word4";
        failed += usize::from(!good);
        let _ = writeln!(out, "String: {} ({})", joined, if good { "right" } else { "WRONG" });

        let mut counts: BTreeMap<char, usize> = BTreeMap::new();
        for c in "the quick brown fox jumps over the lazy dog".chars().filter(|c| c.is_alphabetic()) {
            *counts.entry(c).or_default() += 1;
        }
        let good = counts.len() == 26 && counts[&'o'] == 4;
        failed += usize::from(!good);
        let _ = writeln!(out, "BTreeMap: {} letters, 'o' {} times ({})", counts.len(), counts[&'o'], if good { "right" } else { "WRONG" });

        let lines: Vec<Box<Line>> = (0..8u8).map(|n| Box::new(Line([n; 64]))).collect();
        let aligned = lines.iter().all(|line| (&**line as *const Line as usize) % 64 == 0);
        let kept = lines.iter().enumerate().all(|(n, line)| line.0.iter().all(|&b| b == n as u8));
        let good = aligned && kept;
        failed += usize::from(!good);
        let _ = writeln!(out, "Box: 8 lines aligned to 64 bytes, their contents kept ({})", if good { "right" } else { "WRONG" });

        failed
    };
    let after = sys.avail_mem(MEMF_ANY);
    let good = after == before;
    let _ = writeln!(out, "Memory free: {} bytes before, {} after ({})", before, after, if good { "all given back" } else { "NOT all given back" });

    if failed == 0 && good { dos::RETURN_OK } else { dos::RETURN_ERROR }
}
