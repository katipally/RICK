// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Cua AI, Inc.

//! The dialogs an app has open: sheets attached to its windows, and windows
//! that are dialogs or file panels.
//!
//! A sheet is the last child of its window, so a node-limited read of the
//! window can stop before it, and a file panel can be a window of its own.
//! Naming them lets a read point at the window to act on.
//!
//! Since macOS 27 every Open/Save panel draws its UI in
//! `com.apple.appkit.xpc.openAndSavePanelService`. The app keeps a proxy
//! window (a sheet or a window of the app's own pid) whose content window the
//! service owns; AX presses reach the controls, but key events and pixel
//! clicks posted to the app's pid never reach the service.

use core_foundation::base::{CFRelease, CFTypeRef};

use super::bindings::{
    ax_get_window_id, copy_ax_windows, copy_bool_attr, copy_children, AXIsProcessTrusted,
    AXUIElementCreateApplication, AXUIElementRef, AXUIElementSetMessagingTimeout,
};
use super::exact_target::attached_sheets;
use super::tree::top_level_candidate;
use super::window_scope::TopLevelCandidate;
use crate::windows::describe_window;

/// AX messaging timeout while listing dialogs; an unresponsive app yields none.
const DIALOG_READ_TIMEOUT_SECONDS: f32 = 0.5;

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Dialog {
    pub window_id: u32,
    /// The window a sheet hangs off; `None` for a window that is itself a dialog.
    pub parent_window_id: Option<u32>,
    pub title: String,
    pub file_panel: bool,
    /// The process that draws the dialog's content, when it is not the app.
    pub remote_pid: Option<i32>,
}

impl Dialog {
    /// Key events and pixel clicks posted to the app's pid cannot reach it.
    pub(crate) fn takes_only_foreground_input(&self) -> bool {
        self.file_panel || self.remote_pid.is_some()
    }

    /// An input aimed at `window_id` lands on this dialog: it is the dialog, or
    /// the window the dialog is modal over.
    pub(crate) fn covers(&self, window_id: u32) -> bool {
        self.window_id == window_id || self.parent_window_id == Some(window_id)
    }
}

/// The window a foreground input aimed at `window_id` has to go through, when
/// the window is, or is modal under, a file panel whose UI another process
/// draws: the dialog's root window, which stays the one WindowServer can make
/// key when the dialog is a sheet. A sheet opened over a file panel (Go to
/// Folder) belongs to the same root.
pub(crate) fn foreground_root(dialogs: &[Dialog], window_id: u32) -> Option<u32> {
    let root = |dialog: &Dialog| dialog.parent_window_id.unwrap_or(dialog.window_id);
    let remote_roots: std::collections::HashSet<u32> = dialogs
        .iter()
        .filter(|dialog| dialog.takes_only_foreground_input())
        .map(root)
        .collect();
    dialogs
        .iter()
        .find(|dialog| dialog.covers(window_id) && remote_roots.contains(&root(dialog)))
        .map(root)
}

/// The dialogs of `pid`, from its `AXWindows` and the sheets attached to them.
/// Empty when Accessibility is off or the app does not answer.
///
/// O(windows) AX reads, each bounded by [`DIALOG_READ_TIMEOUT_SECONDS`].
pub(crate) fn dialogs_of_pid(pid: i32) -> Vec<Dialog> {
    unsafe {
        if !AXIsProcessTrusted() {
            return Vec::new();
        }
        let app = AXUIElementCreateApplication(pid);
        if app.is_null() {
            return Vec::new();
        }
        AXUIElementSetMessagingTimeout(app, DIALOG_READ_TIMEOUT_SECONDS);
        let windows = copy_ax_windows(app);
        CFRelease(app as CFTypeRef);
        let mut dialogs = Vec::new();
        for &window in &windows {
            let window_id = ax_get_window_id(window);
            AXUIElementSetMessagingTimeout(window, DIALOG_READ_TIMEOUT_SECONDS);
            let candidate = top_level_candidate(window);
            if candidate.is_dialog_like() || copy_bool_attr(window, "AXModal") == Some(true) {
                dialogs.extend(dialog(pid, window, None, &candidate));
            }
            for sheet in attached_sheets(window) {
                dialogs.extend(dialog(pid, sheet, window_id, &top_level_candidate(sheet)));
                CFRelease(sheet as CFTypeRef);
            }
        }
        for window in windows {
            CFRelease(window as CFTypeRef);
        }
        dialogs
    }
}

unsafe fn dialog(
    pid: i32,
    element: AXUIElementRef,
    parent_window_id: Option<u32>,
    candidate: &TopLevelCandidate,
) -> Option<Dialog> {
    let window_id = candidate.ax_window_id?;
    let remote_pid = copy_children(element).into_iter().find_map(|child| {
        let content = ax_get_window_id(child).filter(|id| *id != window_id);
        CFRelease(child as CFTypeRef);
        content
            .and_then(describe_window)
            .map(|window| window.pid)
            .filter(|owner| *owner != pid)
    });
    Some(Dialog {
        window_id,
        parent_window_id,
        title: describe_window(window_id)
            .map(|window| window.title)
            .unwrap_or_default(),
        file_panel: candidate.is_file_panel(),
        remote_pid,
    })
}

pub(crate) fn dialogs_json(pid: i32, dialogs: &[Dialog]) -> serde_json::Value {
    dialogs
        .iter()
        .map(|dialog| {
            serde_json::json!({
                "window_id": dialog.window_id,
                "pid": pid,
                "title": dialog.title,
                "parent_window_id": dialog.parent_window_id,
                "file_panel": dialog.file_panel,
            })
        })
        .collect()
}

/// The line a window read opens with when dialogs other than that window are
/// up, so a truncated or narrowed read still says what blocks it.
pub(crate) fn dialogs_note(pid: i32, dialogs: &[Dialog]) -> Option<String> {
    if dialogs.is_empty() {
        return None;
    }
    let rows: Vec<String> = dialogs
        .iter()
        .map(|dialog| {
            let title = if dialog.title.is_empty() {
                String::new()
            } else {
                format!(" \"{}\"", dialog.title)
            };
            let sheet = dialog
                .parent_window_id
                .map(|parent| format!(", sheet of window {parent}"))
                .unwrap_or_default();
            let panel = if dialog.file_panel {
                ", file panel"
            } else {
                ""
            };
            format!(
                "window_id={}{title} (pid {pid}{sheet}{panel})",
                dialog.window_id
            )
        })
        .collect();
    Some(format!(
        "Dialog open: {}. It blocks this window: read and act on the dialog's window_id; \
         a file panel takes cmd+shift+g, a typed path and Return.",
        rows.join("; ")
    ))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn sheet(window_id: u32, parent: u32, file_panel: bool, remote_pid: Option<i32>) -> Dialog {
        Dialog {
            window_id,
            parent_window_id: Some(parent),
            title: "Open Folder".into(),
            file_panel,
            remote_pid,
        }
    }

    #[test]
    fn a_file_panel_sheet_needs_foreground_input_for_itself_and_its_window() {
        let dialogs = [sheet(7, 3, true, Some(900))];
        assert_eq!(foreground_root(&dialogs, 7), Some(3));
        assert_eq!(foreground_root(&dialogs, 3), Some(3));
        assert_eq!(foreground_root(&dialogs, 4), None);
    }

    #[test]
    fn a_sheet_over_a_file_panel_is_covered_with_it() {
        let dialogs = [sheet(7, 3, true, Some(900)), sheet(8, 3, false, None)];
        assert_eq!(foreground_root(&dialogs, 8), Some(3));
    }

    #[test]
    fn a_dialog_the_app_draws_itself_takes_background_input() {
        let dialogs = [sheet(7, 3, false, None)];
        assert_eq!(foreground_root(&dialogs, 7), None);
        assert_eq!(foreground_root(&dialogs, 3), None);
    }

    #[test]
    fn content_drawn_by_another_process_needs_foreground_input_without_a_panel_identifier() {
        let dialogs = [sheet(7, 3, false, Some(900))];
        assert_eq!(foreground_root(&dialogs, 7), Some(3));
    }

    #[test]
    fn a_standalone_file_panel_window_covers_only_itself() {
        let panel = Dialog {
            window_id: 9,
            parent_window_id: None,
            title: "Open".into(),
            file_panel: true,
            remote_pid: Some(900),
        };
        assert_eq!(foreground_root(std::slice::from_ref(&panel), 9), Some(9));
        assert_eq!(foreground_root(&[panel], 3), None);
    }

    #[test]
    fn no_dialogs_say_nothing() {
        assert_eq!(dialogs_note(1, &[]), None);
        assert_eq!(foreground_root(&[], 3), None);
    }

    #[test]
    fn the_note_names_each_dialog_with_its_window_and_kind() {
        let note = dialogs_note(
            42,
            &[
                sheet(7, 3, true, Some(900)),
                Dialog {
                    window_id: 9,
                    parent_window_id: None,
                    title: String::new(),
                    file_panel: false,
                    remote_pid: None,
                },
            ],
        )
        .expect("dialogs are open");
        assert!(note.contains(
            "window_id=7 \"Open Folder\" (pid 42, sheet of window 3, file panel); window_id=9 (pid 42)"
        ));
    }
}
