// SPDX-License-Identifier: MIT
//! Windows, safely: intuition.library's windows and their messages, and
//! drawing into them with graphics.library under layers.library's lock.
//!
//! ```ignore
//! let gui = Gui::open(sys)?;
//! let window = Window::open(&gui, &tags![
//!     wn::WA_Title => c"Hello",
//!     wn::WA_InnerWidth => 240,
//!     wn::WA_InnerHeight => 80,
//!     wn::WA_CloseGadget => true,
//!     wn::WA_DragBar => true,
//!     wn::WA_IDCMP => wn::IDCMP_CLOSEWINDOW,
//! ])?;
//! window.paint().color(0xFF00_0000).move_to(10, 20).text("Hello");
//! loop {
//!     window.wait(0);
//!     if window.messages().any(|m| m.class == wn::IDCMP_CLOSEWINDOW) {
//!         break;
//!     }
//! }
//! ```
//!
//! **Drawing.** A window's inside is drawn into through its RastPort while
//! its layer is held: intuition draws the border and the gadgets from a
//! task of its own, and the lock keeps the two apart. [`Window::paint`]
//! takes the lock and brackets the drawing with `BeginDraw` and
//! `EndDraw`, so the display gets it in one piece. The [`Painter`] gives
//! both back when dropped. Its coordinates are the inside's: (0, 0) is
//! its top left corner, inside the border.
//!
//! **Colours** are 32-bit, `0xAARRGGBB`: the system's graphics are true
//! colour.
//!
//! **Messages.** [`Window::messages`] takes each message waiting at the
//! window's port and replies to it at once, answering a copy
//! ([`Message`]): nothing is held across the loop body.

use core::ffi::c_void;
use core::ptr::NonNull;

use crate::exec::{Exec, OpenLibrary};
use crate::sys;
use crate::sys::graphics::{RastPort, Rect};
use crate::sys::interface::graphics::GraphicsBase;
use crate::sys::interface::intuition::IntuitionBase;
use crate::sys::interface::layers::LayersBase;
use crate::sys::intuition::windows as wn;
use crate::sys::layers::Layer;
use crate::tags::{self, TagItem};

/// intuition.library, graphics.library and layers.library, opened
/// together; closed again when this is dropped.
pub struct Gui {
    intuition: OpenLibrary,
    graphics: OpenLibrary,
    layers: OpenLibrary,
}

impl Gui {
    /// The three libraries opened, any version. None if one is not there.
    pub fn open(exec: &Exec) -> Option<Gui> {
        Some(Gui {
            intuition: exec.open_library(sys::intuition::INTUITIONNAME, 0)?,
            graphics: exec.open_library(sys::graphics::GRAPHICSNAME, 0)?,
            layers: exec.open_library(sys::layers::LAYERSNAME, 0)?,
        })
    }

    /// intuition's base, whose methods are all its calls.
    pub fn intuition(&self) -> &IntuitionBase {
        // SAFETY: opened by intuition's name.
        unsafe { self.intuition.sys::<IntuitionBase>() }
    }

    /// graphics' base.
    pub fn graphics(&self) -> &GraphicsBase {
        // SAFETY: opened by graphics' name.
        unsafe { self.graphics.sys::<GraphicsBase>() }
    }

    /// layers' base.
    pub fn layers(&self) -> &LayersBase {
        // SAFETY: opened by layers' name.
        unsafe { self.layers.sys::<LayersBase>() }
    }
}

/// A window, closed when it is dropped.
pub struct Window<'g> {
    gui: &'g Gui,
    window: NonNull<wn::Window>,
}

impl<'g> Window<'g> {
    /// A window opened as `tags` say (`WA_*`, sys::intuition::windows), on
    /// the default screen unless they name another. None if intuition
    /// could not open it.
    ///
    /// What the tags point at - the title above all - has to live as long
    /// as the window does: intuition keeps the pointers.
    ///
    /// # Panics
    ///
    /// If `tags` does not end with `TAG_DONE` ([`tags!`](crate::tags!) ends
    /// it).
    pub fn open(gui: &'g Gui, tags: &[TagItem]) -> Option<Window<'g>> {
        assert!(tags::is_ended(tags), "a window's tag list ends with TAG_DONE");
        // SAFETY: a tag list ended by TAG_DONE.
        let window = unsafe { gui.intuition().OpenWindowTagList(tags.as_ptr()) };
        NonNull::new(window).map(|window| Window { gui, window })
    }

    /// The window, for an intuition call this has no method for. It stays
    /// this one's: closing it is the drop's.
    pub fn as_ptr(&self) -> *mut wn::Window {
        self.window.as_ptr()
    }

    /// The libraries it was opened with.
    pub fn gui(&self) -> &'g Gui {
        self.gui
    }

    /// One word of what intuition knows of the window (`WA_*` that
    /// `GetWindowAttrs` answers).
    pub fn attr(&self, tag: u32) -> usize {
        let mut value: usize = 0;
        let list = [tags::tag(tag, &mut value), TagItem { tag: tags::TAG_DONE, data: 0 }];
        // SAFETY: this open window; the tag's data a word to write.
        unsafe { self.gui.intuition().GetWindowAttrs(self.as_ptr(), list.as_ptr()) };
        value
    }

    /// The inside's width and height, in pixels, inside the border.
    pub fn inner_size(&self) -> (i32, i32) {
        (self.attr(wn::WA_InnerWidth) as i32, self.attr(wn::WA_InnerHeight) as i32)
    }

    /// Drawing into the inside: the window's layer held, and the drawing
    /// gathered for the display until the painter is dropped.
    pub fn paint(&self) -> Painter<'_> {
        let rp = self.attr(wn::WA_RastPort) as *mut RastPort;
        let layer = self.attr(wn::WA_Layer) as *mut Layer;
        let left = self.attr(wn::WA_BorderLeft) as i32;
        let top = self.attr(wn::WA_BorderTop) as i32;
        let (width, height) = self.inner_size();
        // SAFETY: the window's own layer and RastPort, while it is open.
        unsafe {
            self.gui.layers().LockLayer(layer);
            self.gui.graphics().BeginDraw(rp);
        }
        Painter { gfx: self.gui.graphics(), layers: self.gui.layers(), rp, layer, left, top, width, height }
    }

    /// Waits for a message at the window's port, or for one of `others`
    /// of the task's signals (`SIGBREAKF_CTRL_C`): which signals came.
    pub fn wait(&self, others: u32) -> u32 {
        // SAFETY: this open window.
        unsafe { self.gui.intuition().WaitIMsg(self.as_ptr(), others) }
    }

    /// Whether `signals`, as [`wait`](Window::wait) answered them, have
    /// Ctrl-C among them.
    pub fn ctrl_c(signals: u32) -> bool {
        signals & sys::exec::SIGBREAKF_CTRL_C != 0
    }

    /// The messages waiting at the window's port, each taken, copied and
    /// replied to.
    pub fn messages(&self) -> Messages<'_, 'g> {
        Messages { window: self }
    }
}

impl Drop for Window<'_> {
    fn drop(&mut self) {
        // SAFETY: this window, closed once; its port's messages with it.
        unsafe { self.gui.intuition().CloseWindow(self.as_ptr()) };
    }
}

/// What one of a window's messages said (`IntuiMessage`).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Message {
    /// What it is about: `IDCMP_*`.
    pub class: u32,
    /// The class's detail: a key's code, `SELECTDOWN`, a menu's number.
    pub code: u32,
    /// The qualifier keys and buttons held (`IEQUALIFIER_*`).
    pub qualifier: u32,
    /// What it is about, a gadget for one.
    pub iaddress: *mut c_void,
    /// Where the pointer was, from the inside's top left corner.
    pub x: i32,
    pub y: i32,
    /// When: seconds, and microseconds into the second.
    pub seconds: u32,
    pub micros: u32,
}

/// A window's waiting messages ([`Window::messages`]).
pub struct Messages<'w, 'g> {
    window: &'w Window<'g>,
}

impl Iterator for Messages<'_, '_> {
    type Item = Message;

    fn next(&mut self) -> Option<Message> {
        let ib = self.window.gui.intuition();
        // SAFETY: this open window's port.
        let msg = NonNull::new(unsafe { ib.GetIMsg(self.window.as_ptr()) })?;
        // SAFETY: a message intuition sent, read before it goes back.
        let m = unsafe { msg.as_ref() };
        let left = self.window.attr(wn::WA_BorderLeft) as i32;
        let top = self.window.attr(wn::WA_BorderTop) as i32;
        let copy = Message {
            class: m.class,
            code: m.code,
            qualifier: m.qualifier,
            iaddress: m.iaddress,
            x: m.mouse_x - left,
            y: m.mouse_y - top,
            seconds: m.seconds,
            micros: m.micros,
        };
        // SAFETY: the message just taken, replied once.
        unsafe { ib.ReplyIMsg(msg.as_ptr()) };
        Some(copy)
    }
}

/// Drawing into a window's inside ([`Window::paint`]), its layer held
/// until this is dropped. Each call answers the painter, so they chain.
pub struct Painter<'w> {
    gfx: &'w GraphicsBase,
    layers: &'w LayersBase,
    rp: *mut RastPort,
    layer: *mut Layer,
    left: i32,
    top: i32,
    width: i32,
    height: i32,
}

impl Painter<'_> {
    /// The inside's width and height.
    pub fn size(&self) -> (i32, i32) {
        (self.width, self.height)
    }

    /// The RastPort, for a graphics call this has no method for, in the
    /// window's own coordinates (the border's included).
    pub fn rast_port(&self) -> *mut RastPort {
        self.rp
    }

    fn rect(&self, x0: i32, y0: i32, x1: i32, y1: i32) -> Rect {
        Rect { min_x: self.left + x0, min_y: self.top + y0, max_x: self.left + x1, max_y: self.top + y1 }
    }

    /// The pen drawn with from here on: `0xAARRGGBB`.
    pub fn color(&mut self, argb: u32) -> &mut Self {
        let list = crate::tags![sys::graphics::RPTAG_APen => argb];
        // SAFETY: the window's RastPort, while the layer is held.
        unsafe { self.gfx.SetRPAttrs(self.rp, list.as_ptr()) };
        self
    }

    /// The pen moved to (x, y) without drawing: where text and lines start.
    pub fn move_to(&mut self, x: i32, y: i32) -> &mut Self {
        // SAFETY: as above.
        unsafe { self.gfx.Move(self.rp, self.left + x, self.top + y) };
        self
    }

    /// A line from the pen to (x, y), where the pen is left.
    pub fn line_to(&mut self, x: i32, y: i32) -> &mut Self {
        // SAFETY: as above.
        unsafe { self.gfx.Draw(self.rp, self.left + x, self.top + y) };
        self
    }

    /// `text` at the pen, its baseline there, in the RastPort's font; the
    /// pen moves on past it.
    pub fn text(&mut self, text: &str) -> &mut Self {
        // SAFETY: as above; the bytes are there for the call.
        unsafe { self.gfx.Text(self.rp, text.as_ptr(), text.len() as u32) };
        self
    }

    /// How wide `text` is in the RastPort's font.
    pub fn text_width(&self, text: &str) -> i32 {
        // SAFETY: as above.
        unsafe { self.gfx.TextLength(self.rp, text.as_ptr(), text.len() as u32) }
    }

    /// The rectangle from (x0, y0) to (x1, y1), both included, filled.
    pub fn fill(&mut self, x0: i32, y0: i32, x1: i32, y1: i32) -> &mut Self {
        let area = self.rect(x0, y0, x1, y1);
        // SAFETY: as above; the rectangle is there for the call.
        unsafe { self.gfx.RectFill(self.rp, &area) };
        self
    }

    /// The rectangle's outline.
    pub fn frame(&mut self, x0: i32, y0: i32, x1: i32, y1: i32) -> &mut Self {
        let area = self.rect(x0, y0, x1, y1);
        // SAFETY: as above.
        unsafe { self.gfx.DrawRect(self.rp, &area) };
        self
    }

    /// A circle around (x, y).
    pub fn circle(&mut self, x: i32, y: i32, radius: i32) -> &mut Self {
        // SAFETY: as above.
        unsafe { self.gfx.DrawCircle(self.rp, self.left + x, self.top + y, radius) };
        self
    }

    /// The rectangle filled with the window's own ground, as intuition
    /// clears it.
    pub fn erase(&mut self, x0: i32, y0: i32, x1: i32, y1: i32) -> &mut Self {
        let area = self.rect(x0, y0, x1, y1);
        // SAFETY: as above.
        unsafe { self.gfx.EraseRect(self.rp, &area) };
        self
    }

    /// The whole inside cleared to the window's ground.
    pub fn clear(&mut self) -> &mut Self {
        let (w, h) = (self.width, self.height);
        self.erase(0, 0, w - 1, h - 1)
    }
}

impl Drop for Painter<'_> {
    fn drop(&mut self) {
        // SAFETY: what paint began and took, ended and given back.
        unsafe {
            self.gfx.EndDraw(self.rp);
            self.layers.UnlockLayer(self.layer);
        }
    }
}
