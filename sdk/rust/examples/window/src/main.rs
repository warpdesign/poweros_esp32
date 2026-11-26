// SPDX-License-Identifier: MIT
//! Hello, world - in a window: the Zig guide's second program
//! (sdk/docs/guides/programs.md), in Rust, through the generated bindings
//! (`poweros::sys`) as they are - intuition.library, graphics.library and
//! layers.library by their own calls, tag lists of `TagItem`s.
//!
//! A window on the default screen, the words drawn into its RastPort with
//! its layer held, and its messages waited for until the close gadget is
//! used or Ctrl-C comes.

#![no_std]
#![no_main]

use core::ptr;

use poweros::dos;
use poweros::exec::Exec;
use poweros::sys;
use poweros::sys::interface::graphics::GraphicsBase;
use poweros::sys::interface::intuition::IntuitionBase;
use poweros::sys::interface::layers::LayersBase;
use poweros::sys::intuition::windows as wn;
use poweros::sys::utility::TagItem;

poweros::entry!(main);
poweros::version!("RustWindow", "1.0", "26.11.2026");

fn tag(tag: u32, data: usize) -> TagItem {
    TagItem { tag, data }
}

fn main(sys: &Exec, _args: &[u8]) -> i32 {
    let Some(int_lib) = sys.open_library(sys::intuition::INTUITIONNAME, 0) else { return dos::RETURN_FAIL };
    let Some(gfx_lib) = sys.open_library(sys::graphics::GRAPHICSNAME, 0) else { return dos::RETURN_FAIL };
    let Some(layers_lib) = sys.open_library(sys::layers::LAYERSNAME, 0) else { return dos::RETURN_FAIL };
    // SAFETY: each opened by its interface's name.
    let (ib, gb, lb) = unsafe { (int_lib.sys::<IntuitionBase>(), gfx_lib.sys::<GraphicsBase>(), layers_lib.sys::<LayersBase>()) };

    // A window on the default screen, with a close gadget that tells us
    // so, and the program's name and version in the screen's title while
    // it is the active window.
    let tags = [
        tag(wn::WA_Title, c"Hello from Rust".as_ptr() as usize),
        tag(wn::WA_ScreenTitle, c"RustWindow 1.0".as_ptr() as usize),
        tag(wn::WA_InnerWidth, 280),
        tag(wn::WA_InnerHeight, 60),
        tag(wn::WA_CloseGadget, 1),
        tag(wn::WA_DragBar, 1),
        tag(wn::WA_DepthGadget, 1),
        tag(wn::WA_Activate, 1),
        tag(wn::WA_IDCMP, wn::IDCMP_CLOSEWINDOW as usize),
        TagItem::default(),
    ];
    // SAFETY: a tag list ended by TAG_DONE, its strings alive as long as
    // the window.
    let w = unsafe { ib.OpenWindowTagList(tags.as_ptr()) };
    if w.is_null() {
        return dos::RETURN_FAIL;
    }

    // The window's RastPort and layer, and where the inside starts.
    let mut rp: *mut sys::graphics::RastPort = ptr::null_mut();
    let mut layer: *mut sys::layers::Layer = ptr::null_mut();
    let mut left: usize = 0;
    let mut top: usize = 0;
    let attrs = [
        tag(wn::WA_RastPort, &mut rp as *mut _ as usize),
        tag(wn::WA_Layer, &mut layer as *mut _ as usize),
        tag(wn::WA_BorderLeft, &mut left as *mut _ as usize),
        tag(wn::WA_BorderTop, &mut top as *mut _ as usize),
        TagItem::default(),
    ];
    // SAFETY: the window just opened; each tag's data a word to write.
    unsafe { ib.GetWindowAttrs(w, attrs.as_ptr()) };

    // The words, in the screen's text pen, with the window's layer held:
    // intuition draws the border and the gadgets from its own task.
    let text = "Hello, world, from Rust!";
    // SAFETY: the window's own RastPort and layer, while it is open.
    unsafe {
        lb.LockLayer(layer);
        gb.Move(rp, left as i32 + 20, top as i32 + 35);
        gb.Text(rp, text.as_ptr(), text.len() as u32);
        lb.UnlockLayer(layer);
    }

    // Wait until the close gadget is used, or Ctrl-C comes.
    let code = loop {
        // SAFETY: the open window; its messages replied to as they are
        // taken.
        let got = unsafe { ib.WaitIMsg(w, sys::exec::SIGBREAKF_CTRL_C) };
        if got & sys::exec::SIGBREAKF_CTRL_C != 0 {
            break dos::RETURN_WARN;
        }
        let mut close = false;
        loop {
            // SAFETY: as above.
            let msg = unsafe { ib.GetIMsg(w) };
            if msg.is_null() {
                break;
            }
            // SAFETY: a message intuition sent, read before it goes back.
            let class = unsafe { (*msg).class };
            unsafe { ib.ReplyIMsg(msg) };
            close |= class == wn::IDCMP_CLOSEWINDOW;
        }
        if close {
            break dos::RETURN_OK;
        }
    };
    // SAFETY: the window this opened, closed once.
    unsafe { ib.CloseWindow(w) };
    code
}
