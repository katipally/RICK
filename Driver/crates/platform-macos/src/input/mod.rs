// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Cua AI, Inc.

//! Background input synthesis for macOS.
//!
//! Two strategies:
//! 1. **AX action** (`element_index` path): `AXUIElementPerformAction` — pure
//!    RPC, works on hidden/backgrounded windows, no cursor move, no focus steal.
//! 2. **CGEvent / SkyLight** (`x, y` path): synthesize CGEvents and post them
//!    to the target pid. Prefers `SLEventPostToPid` (SkyLight SPI) over the
//!    public `CGEventPostToPid` to reach Catalyst/Chromium apps and trigger
//!    the activity-monitor tickle required for live-input detection.

pub mod appkit_activation;
pub mod ax_actions;
pub mod electron_drag;
pub mod foreground_hold;
pub mod hover;
pub mod input_source;
pub mod interactive;
pub mod keyboard;
pub mod mouse;
pub mod pointer_toolkit;
pub mod skylight;

pub use ax_actions::perform_ax_action;
pub use interactive::{
    GesturePhase, InteractiveDeliveryMode, InteractiveInputBatch, InteractiveInputConfig,
    InteractiveInputError, InteractiveInputEvent, InteractiveInputReceipt, InteractiveInputSession,
    KeyState, Modifier, PointerButton, PointerPhase,
};
pub use keyboard::{hotkey, press_key, type_text};
pub use mouse::click_at_xy;

/// `kCGEventSourceUserData` on every CGEvent the driver posts, ASCII "RICK",
/// so a listen-only event tap can tell the driver's input from the user's.
/// Mirrored as `RICK_SYNTHETIC_EVENT_USER_DATA` in `rick_computer.h`.
pub const SYNTHETIC_EVENT_USER_DATA: i64 = 0x5249_434B;

/// Stamp `event` with [`SYNTHETIC_EVENT_USER_DATA`]. Every post path calls it.
pub(crate) fn mark_synthetic(event: &core_graphics::event::CGEvent) {
    event.set_integer_value_field(
        core_graphics::event::EventField::EVENT_SOURCE_USER_DATA,
        SYNTHETIC_EVENT_USER_DATA,
    );
}

#[cfg(test)]
mod tests {
    use core_graphics::event::{CGEvent, EventField};
    use core_graphics::event_source::{CGEventSource, CGEventSourceStateID};

    #[test]
    fn marked_events_carry_the_synthetic_user_data() {
        let source = CGEventSource::new(CGEventSourceStateID::Private).unwrap();
        let event = CGEvent::new_keyboard_event(source, 0, true).unwrap();
        super::mark_synthetic(&event);
        assert_eq!(
            event.get_integer_value_field(EventField::EVENT_SOURCE_USER_DATA),
            0x5249_434B
        );
    }
}
