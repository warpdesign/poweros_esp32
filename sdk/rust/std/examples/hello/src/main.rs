// SPDX-License-Identifier: MIT
//! Hello, world - with Rust's std: an ordinary Rust program, `fn main`
//! and all, on std's PowerOS platform (sdk/rust/std/).
//!
//! It prints, takes its arguments, counts words in a `HashMap` (whose
//! keys std makes from the machine's random number generator), times a
//! sleep with `Instant`, says the date from `SystemTime`, writes to the
//! error output, and with an argument ends in other ways:
//!
//! - `RustStd exit 7`: `std::process::exit(7)`, the return code 7;
//! - `RustStd panic`: a panic, its message on the error output, then the
//!   Guru;
//! - `RustStd ask`: reads a line from the input and says it back.

use std::collections::HashMap;
use std::io::{self, BufRead, Write};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

#[used]
#[unsafe(link_section = ".version")]
static VERSION: [u8; 34] = *b"\0$VER: RustStd 1.0 (26.11.2026)\r\n\0";

fn main() {
    println!("Hello, world, from Rust's std!");

    let args: Vec<String> = std::env::args().collect();
    println!("args: {:?}", args);

    let text = "the quick brown fox jumps over the lazy dog the end";
    let mut counts: HashMap<&str, usize> = HashMap::new();
    for word in text.split_whitespace() {
        *counts.entry(word).or_default() += 1;
    }
    let mut common: Vec<_> = counts.iter().collect();
    common.sort_by(|a, b| b.1.cmp(a.1).then(a.0.cmp(b.0)));
    println!("words: {} different, most often {:?} ({} times)", counts.len(), common[0].0, common[0].1);

    let start = Instant::now();
    std::thread::sleep(Duration::from_millis(250));
    let slept = start.elapsed();
    println!("slept 250 ms: {} ms by Instant", slept.as_millis());

    let since = SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default();
    let (year, month, day) = civil(since.as_secs() / 86_400);
    println!("today: {:04}-{:02}-{:02}, {} cores", year, month, day, std::thread::available_parallelism().map(|n| n.get()).unwrap_or(0));

    eprintln!("(this line goes to the error output)");

    match args.get(1).map(String::as_str) {
        Some("exit") => {
            let code = args.get(2).and_then(|c| c.parse().ok()).unwrap_or(7);
            println!("exiting with {}", code);
            std::process::exit(code);
        }
        Some("panic") => panic!("asked to panic, with {} arguments", args.len()),
        Some("ask") => {
            print!("Your name? ");
            io::stdout().flush().ok();
            let mut line = String::new();
            io::stdin().lock().read_line(&mut line).ok();
            println!("Hello, {}!", line.trim());
        }
        _ => {}
    }
    println!("done");
}

/// A day number since 1970 as a year, month and day.
fn civil(days: u64) -> (i64, u32, u32) {
    let z = days as i64 + 719_468;
    let era = z.div_euclid(146_097);
    let doe = z.rem_euclid(146_097);
    let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let day = (doy - (153 * mp + 2) / 5 + 1) as u32;
    let month = if mp < 10 { mp + 3 } else { mp - 9 } as u32;
    (yoe + era * 400 + i64::from(month <= 2), month, day)
}
