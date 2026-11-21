// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Cua AI, Inc.

//! What a foreground keyboard action tells the model beyond "sent".
//!
//! While Rick holds an app frontmost for the turn ([`crate::input::skylight::foreground_held_for`]),
//! a window that looks dimmed in an earlier screenshot is stale, and the focused
//! element after the keys is the plain-words proof of where they went.

use crate::ax::bindings::{copy_string_attr, focused_element_of_pid};
use core_foundation::base::{CFRelease, CFTypeRef};

pub(crate) const HELD: &str = "The target is frontmost and key: Rick keeps it in front until the task ends, so a dimmed window or grey traffic lights in an older screenshot is stale.";

/// How much of an element's text the note quotes.
const TAIL_CHARS: usize = 40;

struct Focus {
    role: String,
    label: Option<String>,
    value: Option<String>,
}

fn tail(text: &str) -> String {
    let skip = text.chars().count().saturating_sub(TAIL_CHARS);
    text.chars().skip(skip).collect()
}

fn describe(focus: Option<Focus>, typed: Option<&str>) -> String {
    let Some(focus) = focus else {
        return "No focused element is reported, so where the input went is unconfirmed; read the window.".to_owned();
    };
    let name = match &focus.label {
        Some(label) => format!("{} \"{label}\"", focus.role),
        None => focus.role.clone(),
    };
    match (typed, focus.value) {
        (Some(typed), Some(value)) if value.contains(typed) => {
            format!("Typed into {name}: the text is now present in it (ends \"{}\").", tail(&value))
        }
        (Some(_), Some(value)) => format!(
            "Focused {name} does not contain the typed text (its text ends \"{}\"): the typing may have gone elsewhere; read the window before retrying.",
            tail(&value)
        ),
        (Some(_), None) => format!("Typed into {name}, whose text is not readable; read the window to confirm."),
        (None, _) => format!("Focused element after the keys: {name}."),
    }
}

fn read_focus(pid: i32) -> Option<Focus> {
    unsafe {
        let element = focused_element_of_pid(pid)?;
        let focus = Focus {
            role: copy_string_attr(element, "AXRole").unwrap_or_else(|| "element".to_owned()),
            label: copy_string_attr(element, "AXTitle")
                .or_else(|| copy_string_attr(element, "AXDescription"))
                .filter(|label| !label.is_empty()),
            value: copy_string_attr(element, "AXValue"),
        };
        CFRelease(element as CFTypeRef);
        Some(focus)
    }
}

/// A sentence to append to a foreground keyboard result, empty unless `pid` is
/// the held target. `typed` is the text a `type_text` call just sent.
pub(crate) async fn after_keys(pid: i32, typed: Option<String>) -> String {
    let held = tokio::task::spawn_blocking(move || {
        crate::input::skylight::foreground_held_for(pid as libc::pid_t)
            .then(|| describe(read_focus(pid), typed.as_deref()))
    })
    .await
    .ok()
    .flatten();
    held.map(|focus| format!(" {HELD} {focus}"))
        .unwrap_or_default()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn focus(value: Option<&str>) -> Option<Focus> {
        Some(Focus {
            role: "AXTextArea".to_owned(),
            label: Some("Title".to_owned()),
            value: value.map(str::to_owned),
        })
    }

    #[test]
    fn typed_text_present_is_reported_plainly() {
        let note = describe(focus(Some("Rick hold test")), Some("hold"));
        assert!(note.starts_with("Typed into AXTextArea \"Title\": the text is now present"));
    }

    #[test]
    fn typed_text_missing_is_a_clear_failure() {
        let note = describe(focus(Some("other")), Some("hold"));
        assert!(note.contains("does not contain the typed text"));
        assert!(describe(focus(None), Some("hold")).contains("not readable"));
    }

    #[test]
    fn no_focus_is_unconfirmed() {
        assert!(describe(None, Some("x")).contains("unconfirmed"));
        assert!(describe(focus(None), None).contains("Focused element after the keys"));
    }

    #[test]
    fn long_text_is_quoted_by_its_tail() {
        let value = format!("{}end", "a".repeat(200));
        assert_eq!(tail(&value).chars().count(), TAIL_CHARS);
        assert!(tail(&value).ends_with("end"));
    }
}
