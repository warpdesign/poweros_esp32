// SPDX-License-Identifier: MIT
//! A window drawn into and clicked on, through `poweros::gui` alone - no
//! `unsafe`.
//!
//! The window can be dragged and resized; it is drawn again at its new
//! size. A click inside it leaves a dot there, which it keeps and draws
//! again; `c` clears them, and `q`, the close gadget or Ctrl-C ends it.
//! Each click is said on the output too, where it was.

#![no_std]
#![no_main]

extern crate alloc;

use alloc::vec::Vec;
use core::fmt::Write;

use poweros::dos::{self, Dos};
use poweros::exec::Exec;
use poweros::gui::{Gui, Window};
use poweros::sys::intuition::windows as wn;
use poweros::tags;

poweros::entry!(main);
poweros::version!("RustDraw", "1.0", "26.11.2026");

const INK: u32 = 0xFF20_2830;
const PANEL: u32 = 0xFFE8_ECF0;
const BLUE: u32 = 0xFF2F_6FDB;
const ORANGE: u32 = 0xFFE0_7A1F;
const GREEN: u32 = 0xFF2E_9E5B;

fn main(sys: &Exec, _args: &[u8]) -> i32 {
    let Some(dos) = Dos::open(sys) else { return dos::RETURN_FAIL };
    let mut out = dos.output();
    let Some(gui) = Gui::open(sys) else { return dos::RETURN_FAIL };
    let Some(window) = Window::open(&gui, &tags![
        wn::WA_Title => c"Rust draws",
        wn::WA_ScreenTitle => c"RustDraw 1.0",
        wn::WA_Left => 80,
        wn::WA_Top => 60,
        wn::WA_InnerWidth => 360,
        wn::WA_InnerHeight => 220,
        wn::WA_MinWidth => 200,
        wn::WA_MinHeight => 140,
        wn::WA_CloseGadget => true,
        wn::WA_DragBar => true,
        wn::WA_DepthGadget => true,
        wn::WA_SizeGadget => true,
        wn::WA_Activate => true,
        wn::WA_IDCMP => wn::IDCMP_CLOSEWINDOW | wn::IDCMP_MOUSEBUTTONS | wn::IDCMP_NEWSIZE | wn::IDCMP_VANILLAKEY,
    ]) else {
        let _ = writeln!(out, "RustDraw: no window");
        return dos::RETURN_FAIL;
    };

    let mut dots: Vec<(i32, i32)> = Vec::new();
    draw(&window, &dots);
    loop {
        let signals = window.wait(poweros::sys::exec::SIGBREAKF_CTRL_C);
        if Window::ctrl_c(signals) {
            return dos::RETURN_WARN;
        }
        let mut again = false;
        for msg in window.messages() {
            match msg.class {
                wn::IDCMP_CLOSEWINDOW => return dos::RETURN_OK,
                wn::IDCMP_VANILLAKEY if msg.code == u32::from(b'q') => return dos::RETURN_OK,
                wn::IDCMP_VANILLAKEY if msg.code == u32::from(b'c') => {
                    dots.clear();
                    again = true;
                }
                wn::IDCMP_NEWSIZE => again = true,
                wn::IDCMP_MOUSEBUTTONS if msg.code == wn::SELECTDOWN => {
                    let (w, h) = window.inner_size();
                    if msg.x >= 0 && msg.y >= 0 && msg.x < w && msg.y < h {
                        dots.push((msg.x, msg.y));
                        let _ = writeln!(out, "click at {},{} ({} dots)", msg.x, msg.y, dots.len());
                        dot(&window, msg.x, msg.y, dots.len());
                    }
                }
                _ => {}
            }
        }
        if again {
            draw(&window, &dots);
        }
    }
}

/// The whole inside: a panel, shapes, the words, and the dots.
fn draw(window: &Window, dots: &[(i32, i32)]) {
    let mut p = window.paint();
    let (w, h) = p.size();
    p.clear();
    p.color(PANEL).fill(8, 8, w - 9, h - 9);
    p.color(INK).frame(8, 8, w - 9, h - 9);

    // Three shapes across the top.
    p.color(BLUE).fill(24, 24, 84, 74);
    p.color(ORANGE).circle(130, 49, 25).circle(130, 49, 18);
    p.color(GREEN).move_to(180, 74).line_to(210, 24).line_to(240, 74).line_to(180, 74);

    let text = "Hello from Rust: click to draw";
    let width = p.text_width(text);
    p.color(INK).move_to((w - width) / 2, 104).text(text);
    p.move_to(24, h - 24).text("c clears, q quits");
    drop(p);

    for (n, &(x, y)) in dots.iter().enumerate() {
        dot(window, x, y, n + 1);
    }
}

/// One dot, coloured by its number.
fn dot(window: &Window, x: i32, y: i32, n: usize) {
    let colour = [BLUE, ORANGE, GREEN][n % 3];
    window.paint().color(colour).fill(x - 4, y - 4, x + 4, y + 4);
}
