// SPDX-License-Identifier: MIT
//! Tag lists: the `TagItem` arrays, ended by `TAG_DONE`, that most of the
//! system's calls take (`OpenWindowTagList`, `CreateNewProc`,
//! `SetRPAttrs`).
//!
//! ```ignore
//! use poweros::tags;
//! use poweros::sys::intuition::windows as wn;
//!
//! let list = tags![
//!     wn::WA_Title => c"Hello",
//!     wn::WA_InnerWidth => 240,
//!     wn::WA_CloseGadget => true,
//! ];
//! ```
//!
//! A tag's data is a word: a number, a flag, or a pointer. [`TagData`]
//! makes one of each kind. A pointer in a list - a string, a structure -
//! has to stay alive as long as whoever was given the list keeps it: a
//! window's title as long as the window, for one.

use core::ffi::CStr;

pub use crate::sys::utility::TagItem;

/// The tag that ends a list.
pub const TAG_DONE: u32 = crate::sys::utility::TAG_DONE;

/// What a tag's data may be made from.
pub trait TagData {
    /// The word the tag list holds.
    fn into_data(self) -> usize;
}

macro_rules! number {
    ($($t:ty),*) => {$(
        impl TagData for $t {
            fn into_data(self) -> usize {
                // A signed number goes in sign-extended: the callee reads
                // it back as its own width.
                self as usize
            }
        }
    )*};
}
number!(u8, u16, u32, u64, usize, i8, i16, i32, i64, isize);

impl TagData for bool {
    fn into_data(self) -> usize {
        usize::from(self)
    }
}

impl TagData for &CStr {
    fn into_data(self) -> usize {
        self.as_ptr() as usize
    }
}

impl<T> TagData for *const T {
    fn into_data(self) -> usize {
        self as usize
    }
}

impl<T> TagData for *mut T {
    fn into_data(self) -> usize {
        self as usize
    }
}

impl<T> TagData for &T {
    fn into_data(self) -> usize {
        self as *const T as usize
    }
}

impl<T> TagData for &mut T {
    fn into_data(self) -> usize {
        self as *mut T as usize
    }
}

/// One tag and its data.
pub fn tag(tag: u32, data: impl TagData) -> TagItem {
    TagItem { tag, data: data.into_data() }
}

/// A tag list: `tag => data` pairs, and the `TAG_DONE` that ends them,
/// as an array of `TagItem`s.
#[macro_export]
macro_rules! tags {
    ($($tag:expr => $data:expr),* $(,)?) => {
        [$($crate::tags::tag($tag, $data),)* $crate::tags::TagItem { tag: $crate::tags::TAG_DONE, data: 0 }]
    };
}

/// Whether `list` ends with `TAG_DONE` - what every call taking one needs.
pub fn is_ended(list: &[TagItem]) -> bool {
    list.last().is_some_and(|last| last.tag == TAG_DONE)
}
