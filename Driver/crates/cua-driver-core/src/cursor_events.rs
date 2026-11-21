// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Cua AI, Inc.

//! Best-effort semantic cursor-event fanout.
//!
//! The dispatch boundary emits these events after authorization and scope
//! validation. Platform overlays may subscribe, but failures and missing
//! subscribers are intentionally invisible to the tool result.

use cua_driver_contract::{
    classify_cursor_semantics, CursorAction, CursorDelivery, CursorMotionSelection,
    CursorSemantics, CursorThemeSelection,
};
use serde_json::Value;
use std::sync::{Arc, OnceLock, RwLock};

/// The brand every cursor pill carries.
pub const BRAND: &str = "Rick";
/// Longest target label, in characters, before it is cut with an ellipsis.
const TARGET_LABEL_CHARS: usize = 22;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CursorEventPhase {
    Begin,
    End,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum CursorEvent {
    /// The pill text beneath the cursor, such as `Rick · clicking Save`.
    SetSessionLabel {
        session: String,
        label: String,
    },
    Action {
        session: String,
        phase: CursorEventPhase,
        semantics: CursorSemantics,
    },
    SelectTheme {
        session: String,
        selection: CursorThemeSelection,
    },
    /// Initial motion from `start_session.cursor_motion`, in the field shape
    /// of `set_agent_cursor_motion` without `session`.
    SelectMotion {
        session: String,
        motion: Value,
    },
    /// Keys a key action presses together, such as `["cmd", "c"]`. Emitted
    /// after the action's `Begin` so the badge can show the combo briefly.
    KeyCombo {
        session: String,
        keys: Vec<String>,
    },
}

pub trait CursorEventSink: Send + Sync + 'static {
    fn emit(&self, event: CursorEvent);
}

impl<F> CursorEventSink for F
where
    F: Fn(CursorEvent) + Send + Sync + 'static,
{
    fn emit(&self, event: CursorEvent) {
        self(event);
    }
}

fn sink_slot() -> &'static RwLock<Option<Arc<dyn CursorEventSink>>> {
    static SLOT: OnceLock<RwLock<Option<Arc<dyn CursorEventSink>>>> = OnceLock::new();
    SLOT.get_or_init(|| RwLock::new(None))
}

/// Install the process-owned overlay sink. Reinstalling replaces a stale sink
/// from an embedded runtime that has already shut down.
pub fn install_cursor_event_sink(sink: Arc<dyn CursorEventSink>) {
    *sink_slot()
        .write()
        .unwrap_or_else(|poisoned| poisoned.into_inner()) = Some(sink);
}

pub fn clear_cursor_event_sink() {
    *sink_slot()
        .write()
        .unwrap_or_else(|poisoned| poisoned.into_inner()) = None;
}

/// Looks up the label of the element a call's `element_token` names.
pub type TargetLabelResolver = Arc<dyn Fn(&Value) -> Option<String> + Send + Sync>;

fn resolver_slot() -> &'static RwLock<Option<TargetLabelResolver>> {
    static SLOT: OnceLock<RwLock<Option<TargetLabelResolver>>> = OnceLock::new();
    SLOT.get_or_init(|| RwLock::new(None))
}

/// Install the platform's element label lookup. Reinstalling replaces the
/// previous one, like [`install_cursor_event_sink`].
pub fn install_target_label_resolver(resolver: TargetLabelResolver) {
    *resolver_slot()
        .write()
        .unwrap_or_else(|poisoned| poisoned.into_inner()) = Some(resolver);
}

fn element_label(args: &Value) -> Option<String> {
    args.get("element_token")?;
    let resolver = resolver_slot()
        .read()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
        .clone()?;
    resolver(args)
}

fn explicit_session(args: &Value) -> Option<String> {
    args.get("session")
        .or_else(|| args.get("_session_id"))
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|session| !session.is_empty())
        .map(ToOwned::to_owned)
}

/// Puts a call's pill text under its session's cursor. The dispatch calls it
/// once the call is authorized and before anything else can refuse or fail it,
/// so the pill names every attempt, not only the ones that reach the platform.
/// A step of `run_steps` is its own call and is announced the same way.
pub fn announce_tool(name: &str, args: &Value) {
    let Some(session) = explicit_session(args) else {
        return;
    };
    if classify_cursor_semantics(name, args).is_some() {
        emit(CursorEvent::SetSessionLabel {
            session,
            label: pill_label(name, args, element_label(args).as_deref()),
        });
    }
}

pub fn begin_tool(name: &str, args: &Value) -> Option<(String, CursorAction)> {
    let session = explicit_session(args)?;
    if name == "start_session" {
        if let Some(selection) = args
            .get("cursor_theme")
            .cloned()
            .and_then(|value| serde_json::from_value::<CursorThemeSelection>(value).ok())
        {
            emit(CursorEvent::SelectTheme {
                session: session.clone(),
                selection,
            });
        }
        if let Some(motion) = args.get("cursor_motion").filter(|value| value.is_object()) {
            if serde_json::from_value::<CursorMotionSelection>(motion.clone()).is_ok() {
                emit(CursorEvent::SelectMotion {
                    session: session.clone(),
                    motion: motion.clone(),
                });
            }
        }
    }
    let mut semantics = classify_cursor_semantics(name, args)?;
    if semantics.delivery.is_none() && brings_app_to_front(name) {
        semantics.delivery = Some(CursorDelivery::Foreground);
    }
    emit(CursorEvent::Action {
        session: session.clone(),
        phase: CursorEventPhase::Begin,
        semantics,
    });
    if semantics.action == CursorAction::Key {
        let keys = pressed_keys(args);
        if keys.len() > 1 {
            emit(CursorEvent::KeyCombo {
                session: session.clone(),
                keys,
            });
        }
    }
    Some((session, semantics.action))
}

/// The pill text for a tool call: `Rick · clicking Save`, or just `Rick`
/// when the call has no action to name. `element` is the label of the
/// element the call targets, when the platform could resolve one.
pub fn pill_label(name: &str, args: &Value, element: Option<&str>) -> String {
    match action_phrase(name, args, element) {
        Some(phrase) => format!("{BRAND} · {phrase}"),
        None => BRAND.to_owned(),
    }
}

fn action_phrase(name: &str, args: &Value, element: Option<&str>) -> Option<String> {
    let target = || {
        element
            .or_else(|| args.get("name").and_then(Value::as_str))
            .and_then(trim_label)
    };
    let with_target = |verb: &str| match target() {
        Some(label) => format!("{verb} {label}"),
        None => verb.to_owned(),
    };
    let app = || {
        let named = args.get("name").and_then(Value::as_str);
        let bundle = args
            .get("bundle_id")
            .and_then(Value::as_str)
            .and_then(|id| id.rsplit('.').next());
        named.or(bundle).and_then(trim_label)
    };
    Some(match name {
        "click"
        | "double_click"
        | "right_click"
        | "browser_click"
        | "browser_double_click"
        | "browser_right_click" => with_target("clicking"),
        "type_text" | "set_value" | "browser_type" | "browser_fill" => match target() {
            Some(label) => format!("typing in {label}"),
            None => "typing".to_owned(),
        },
        "press_key" | "hotkey" | "browser_press_key" | "browser_hotkey" => {
            match key_chord(&pressed_keys(args)) {
                Some(chord) => format!("pressing {chord}"),
                None => "pressing keys".to_owned(),
            }
        }
        "scroll" | "browser_scroll" => with_target("scrolling"),
        "drag" | "browser_drag" => with_target("dragging"),
        "launch_app" => match app() {
            Some(app) => format!("opening {app}"),
            None => "opening an app".to_owned(),
        },
        "activate_app" | "bring_to_front" | "browser_activate" => "switching apps".to_owned(),
        "kill_app" => "closing an app".to_owned(),
        "invoke_menu" => match args
            .get("path")
            .and_then(Value::as_array)
            .map(|path| {
                path.iter()
                    .filter_map(Value::as_str)
                    .collect::<Vec<_>>()
                    .join(" > ")
            })
            .and_then(|path| trim_label(&path))
        {
            Some(path) => format!("choosing {path}"),
            None => "choosing a menu item".to_owned(),
        },
        "set_window_frame" => "moving window".to_owned(),
        "get_desktop_state"
        | "screenshot"
        | "browser_screenshot"
        | "get_screen_size"
        | "get_cursor_position" => "reading screen".to_owned(),
        "get_window_state"
        | "zoom"
        | "get_accessibility_tree"
        | "get_ax_tree"
        | "browser_get_state"
        | "browser_snapshot"
        | "browser_tabs"
        | "browser_get_tabs" => "reading window".to_owned(),
        "list_apps" | "list_windows" => "looking around".to_owned(),
        "move_cursor" => "moving the pointer".to_owned(),
        "browser_navigate" | "browser_go_back" | "browser_go_forward" | "browser_reload"
        | "browser_new_tab" | "browser_close_tab" | "browser_select_tab" => "browsing".to_owned(),
        "upload_file" | "download_file" | "copy_file" | "move_file" => "moving files".to_owned(),
        "start_recording" | "stop_recording" | "get_recording_state" | "replay_trajectory" => {
            "recording".to_owned()
        }
        _ => return None,
    })
}

/// One line of a control's label: whitespace collapsed, controls dropped, and
/// cut to [`TARGET_LABEL_CHARS`] characters with an ellipsis. `None` when
/// nothing visible is left.
fn trim_label(raw: &str) -> Option<String> {
    let line = raw
        .split_whitespace()
        .map(|word| word.chars().filter(|c| !c.is_control()).collect::<String>())
        .filter(|word| !word.is_empty())
        .collect::<Vec<_>>()
        .join(" ");
    if line.is_empty() {
        return None;
    }
    let mut chars = line.chars();
    let mut label: String = chars.by_ref().take(TARGET_LABEL_CHARS).collect();
    if chars.next().is_some() {
        label.pop();
        label.push('…');
    }
    Some(label)
}

/// Keys as a macOS chord: modifiers as ⌃⌥⇧⌘ glyphs in display order, then
/// the key (`⌘N`, `⇧⌘Z`, `Return`). `None` for no keys.
fn key_chord(keys: &[String]) -> Option<String> {
    let mut modifiers = [false; 4];
    let mut main = None;
    for key in keys {
        let key = key.trim();
        match key.to_ascii_lowercase().as_str() {
            "" => {}
            "ctrl" | "control" => modifiers[0] = true,
            "alt" | "option" | "opt" => modifiers[1] = true,
            "shift" => modifiers[2] = true,
            "cmd" | "command" | "meta" | "super" | "win" | "windows" => modifiers[3] = true,
            _ => main = Some(key),
        }
    }
    let mut chord: String = ['⌃', '⌥', '⇧', '⌘']
        .into_iter()
        .zip(modifiers)
        .filter_map(|(glyph, held)| held.then_some(glyph))
        .collect();
    if let Some(key) = main {
        let mut chars = key.chars();
        match (chars.next(), chars.next()) {
            (Some(only), None) => chord.extend(only.to_uppercase()),
            (Some(first), Some(_)) => {
                chord.extend(first.to_uppercase());
                chord.push_str(&key[first.len_utf8()..].replace(['_', '-'], " "));
            }
            _ => {}
        }
    }
    (!chord.is_empty()).then_some(chord)
}

/// Tools whose whole job is to bring an app or window to the foreground.
fn brings_app_to_front(name: &str) -> bool {
    matches!(name, "bring_to_front" | "activate_app" | "browser_activate")
}

/// The keys a key tool presses together: `hotkey`'s `keys` (an array, or a
/// `cmd+c` string), or `press_key`'s `modifiers` plus `key`.
fn pressed_keys(args: &Value) -> Vec<String> {
    let strings = |value: Option<&Value>| -> Vec<String> {
        match value {
            Some(Value::Array(items)) => items
                .iter()
                .filter_map(Value::as_str)
                .map(str::to_owned)
                .collect(),
            Some(Value::String(text)) => text
                .split('+')
                .map(str::trim)
                .filter(|part| !part.is_empty())
                .map(str::to_owned)
                .collect(),
            _ => Vec::new(),
        }
    };
    let keys = strings(args.get("keys"));
    if !keys.is_empty() {
        return keys;
    }
    let mut keys = strings(args.get("modifiers"));
    keys.extend(strings(args.get("key")));
    keys
}

pub fn end_tool(active: Option<(String, CursorAction)>) {
    let Some((session, action)) = active else {
        return;
    };
    emit(CursorEvent::Action {
        session,
        phase: CursorEventPhase::End,
        semantics: CursorSemantics::new(action),
    });
}

fn emit(event: CursorEvent) {
    let sink = sink_slot()
        .read()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
        .clone();
    if let Some(sink) = sink {
        sink.emit(event);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    use std::sync::Mutex;

    fn test_sink_guard() -> std::sync::MutexGuard<'static, ()> {
        static TEST_SINK: Mutex<()> = Mutex::new(());
        TEST_SINK
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
    }

    #[test]
    fn emits_only_for_explicit_session_and_known_tool() {
        let _guard = test_sink_guard();
        let events = Arc::new(Mutex::new(Vec::new()));
        let captured = Arc::clone(&events);
        install_cursor_event_sink(Arc::new(move |event| {
            captured
                .lock()
                .unwrap_or_else(|poisoned| poisoned.into_inner())
                .push(event);
        }));

        assert!(begin_tool("click", &json!({"x":1,"y":2})).is_none());
        assert!(begin_tool("unknown", &json!({"session":"run"})).is_none());
        let args = json!({"session":"run","x":1,"y":2,"delivery_mode":"background"});
        announce_tool("click", &args);
        let active = begin_tool("click", &args);
        end_tool(active);

        clear_cursor_event_sink();
        let events = events
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        assert_eq!(events.len(), 3);
        assert!(matches!(events[0], CursorEvent::SetSessionLabel { .. }));
        assert!(matches!(
            events[1],
            CursorEvent::Action {
                phase: CursorEventPhase::Begin,
                ..
            }
        ));
        assert!(matches!(
            events[2],
            CursorEvent::Action {
                phase: CursorEventPhase::End,
                ..
            }
        ));
    }

    fn capture(run: impl FnOnce()) -> Vec<CursorEvent> {
        let events = Arc::new(Mutex::new(Vec::new()));
        let captured = Arc::clone(&events);
        install_cursor_event_sink(Arc::new(move |event| {
            captured
                .lock()
                .unwrap_or_else(|poisoned| poisoned.into_inner())
                .push(event);
        }));
        run();
        clear_cursor_event_sink();
        let events = events
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        events.clone()
    }

    #[test]
    fn key_combos_follow_their_action_and_bare_keys_emit_none() {
        let _guard = test_sink_guard();
        let events = capture(|| {
            begin_tool("hotkey", &json!({"session":"run","keys":["cmd","c"]}));
            begin_tool(
                "press_key",
                &json!({"session":"run","key":"v","modifiers":["cmd"]}),
            );
            begin_tool("press_key", &json!({"session":"run","key":"return"}));
            begin_tool("type_text", &json!({"session":"run","text":"cmd+c"}));
        });
        let combos: Vec<_> = events
            .iter()
            .filter_map(|event| match event {
                CursorEvent::KeyCombo { keys, .. } => Some(keys.clone()),
                _ => None,
            })
            .collect();
        assert_eq!(
            combos,
            vec![
                vec!["cmd".to_owned(), "c".to_owned()],
                vec!["cmd".to_owned(), "v".to_owned()],
            ]
        );
        assert!(matches!(
            events[0],
            CursorEvent::Action {
                phase: CursorEventPhase::Begin,
                ..
            }
        ));
        assert!(matches!(events[1], CursorEvent::KeyCombo { .. }));
    }

    #[test]
    fn bringing_an_app_forward_is_a_foreground_moment() {
        let _guard = test_sink_guard();
        let events = capture(|| {
            begin_tool("bring_to_front", &json!({"session":"run","pid":1}));
            begin_tool("launch_app", &json!({"session":"run","bundle_id":"x"}));
        });
        let deliveries: Vec<_> = events
            .iter()
            .filter_map(|event| match event {
                CursorEvent::Action { semantics, .. } => Some(semantics.delivery),
                _ => None,
            })
            .collect();
        assert_eq!(deliveries, vec![Some(CursorDelivery::Foreground), None]);
    }

    #[test]
    fn start_session_cursor_motion_is_emitted_before_the_cursor_is_shown() {
        let _guard = test_sink_guard();
        let events = Arc::new(Mutex::new(Vec::new()));
        let captured = Arc::clone(&events);
        install_cursor_event_sink(Arc::new(move |event| {
            captured
                .lock()
                .unwrap_or_else(|poisoned| poisoned.into_inner())
                .push(event);
        }));

        begin_tool(
            "start_session",
            &json!({"session":"run","cursor_motion":{"style":"spring_settle"}}),
        );
        // An invalid selection never reaches the overlay.
        begin_tool(
            "start_session",
            &json!({"session":"run","cursor_motion":{"style":7}}),
        );

        clear_cursor_event_sink();
        let events = events
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        let selected: Vec<_> = events
            .iter()
            .filter(|event| matches!(event, CursorEvent::SelectMotion { .. }))
            .collect();
        assert_eq!(
            selected,
            vec![&CursorEvent::SelectMotion {
                session: "run".into(),
                motion: json!({"style":"spring_settle"}),
            }]
        );
        // The motion is queued ahead of the action that first shows the cursor.
        assert!(matches!(events[0], CursorEvent::SelectMotion { .. }));
    }

    #[test]
    fn the_pill_is_branded_and_ignores_the_session_id_and_public_label() {
        let _guard = test_sink_guard();
        let events = capture(|| {
            let args = json!({
                "session":"__cua_runtime_private:research",
                "_public_session_label":"Research run",
                "x":1,
                "y":2
            });
            announce_tool("click", &args);
            let active = begin_tool("click", &args);
            end_tool(active);
        });
        assert_eq!(
            events[0],
            CursorEvent::SetSessionLabel {
                session: "__cua_runtime_private:research".into(),
                label: "Rick · clicking".into(),
            }
        );
        assert!(matches!(
            &events[1],
            CursorEvent::Action { session, .. }
                if session == "__cua_runtime_private:research"
        ));
        assert_eq!(
            events
                .iter()
                .filter(|event| matches!(event, CursorEvent::SetSessionLabel { .. }))
                .count(),
            1
        );
    }

    #[test]
    fn the_pill_names_the_target_the_platform_resolves() {
        let _guard = test_sink_guard();
        install_target_label_resolver(Arc::new(|args| {
            (args["element_token"] == "s1:4").then(|| "Save".to_owned())
        }));
        let events = capture(|| {
            announce_tool("click", &json!({"session":"run","element_token":"s1:4"}));
            announce_tool("click", &json!({"session":"run","element_token":"s1:9"}));
        });
        *resolver_slot().write().unwrap() = None;
        let labels: Vec<_> = events
            .iter()
            .filter_map(|event| match event {
                CursorEvent::SetSessionLabel { label, .. } => Some(label.as_str()),
                _ => None,
            })
            .collect();
        assert_eq!(labels, ["Rick · clicking Save", "Rick · clicking"]);
    }

    #[test]
    fn a_call_is_announced_before_it_can_be_refused_and_begins_without_a_second_label() {
        let _guard = test_sink_guard();
        let events = capture(|| {
            announce_tool("hotkey", &json!({"session":"run","keys":["cmd","n"]}));
            announce_tool("type_text", &json!({"session":"run","text":"hi"}));
            announce_tool("hotkey", &json!({"keys":["cmd","n"]}));
            announce_tool("run_steps", &json!({"session":"run","steps":[]}));
            announce_tool("unknown", &json!({"session":"run"}));
        });
        let labels: Vec<_> = events
            .iter()
            .map(|event| match event {
                CursorEvent::SetSessionLabel { label, .. } => label.as_str(),
                other => panic!("an announcement is only a label: {other:?}"),
            })
            .collect();
        assert_eq!(labels, ["Rick · pressing ⌘N", "Rick · typing"]);

        let begun = capture(|| {
            begin_tool("click", &json!({"session":"run","x":1,"y":2}));
        });
        assert!(
            begun
                .iter()
                .all(|event| !matches!(event, CursorEvent::SetSessionLabel { .. })),
            "the label is the announcement's, so a call that begins does not repeat it"
        );
    }

    #[test]
    fn every_step_of_a_batch_in_turn_changes_the_pill() {
        let _guard = test_sink_guard();
        let events = capture(|| {
            for (name, args) in [
                ("click", json!({"session":"run","name":"New page"})),
                ("type_text", json!({"session":"run"})),
                ("hotkey", json!({"session":"run","keys":["cmd","s"]})),
                ("get_window_state", json!({"session":"run"})),
            ] {
                announce_tool(name, &args);
                end_tool(begin_tool(name, &args));
            }
        });
        let labels: Vec<_> = events
            .iter()
            .filter_map(|event| match event {
                CursorEvent::SetSessionLabel { label, .. } => Some(label.as_str()),
                _ => None,
            })
            .collect();
        assert_eq!(
            labels,
            [
                "Rick · clicking New page",
                "Rick · typing",
                "Rick · pressing ⌘S",
                "Rick · reading window"
            ]
        );
    }

    fn pill(name: &str, args: Value) -> String {
        pill_label(name, &args, None)
    }

    #[test]
    fn every_action_has_its_verb() {
        let cases = [
            ("click", json!({}), "Rick · clicking"),
            ("double_click", json!({}), "Rick · clicking"),
            ("right_click", json!({}), "Rick · clicking"),
            ("type_text", json!({}), "Rick · typing"),
            ("set_value", json!({}), "Rick · typing"),
            ("scroll", json!({}), "Rick · scrolling"),
            ("drag", json!({}), "Rick · dragging"),
            (
                "launch_app",
                json!({"name":"Spotify"}),
                "Rick · opening Spotify",
            ),
            (
                "launch_app",
                json!({"bundle_id":"com.apple.Notes"}),
                "Rick · opening Notes",
            ),
            ("launch_app", json!({}), "Rick · opening an app"),
            (
                "invoke_menu",
                json!({"path":["File","Save As..."]}),
                "Rick · choosing File > Save As...",
            ),
            ("invoke_menu", json!({}), "Rick · choosing a menu item"),
            (
                "invoke_menu",
                json!({"path":[]}),
                "Rick · choosing a menu item",
            ),
            ("get_window_state", json!({}), "Rick · reading window"),
            ("zoom", json!({}), "Rick · reading window"),
            ("get_desktop_state", json!({}), "Rick · reading screen"),
            ("set_window_frame", json!({}), "Rick · moving window"),
            ("list_apps", json!({}), "Rick · looking around"),
            ("move_cursor", json!({}), "Rick · moving the pointer"),
            ("browser_navigate", json!({}), "Rick · browsing"),
            ("start_session", json!({}), "Rick"),
            ("run_steps", json!({}), "Rick"),
        ];
        for (name, args, expected) in cases {
            assert_eq!(pill(name, args), expected, "{name}");
        }
    }

    #[test]
    fn key_presses_show_their_chord_in_glyphs() {
        let cases = [
            ("hotkey", json!({"keys":["cmd","n"]}), "Rick · pressing ⌘N"),
            (
                "hotkey",
                json!({"keys":"shift+cmd+z"}),
                "Rick · pressing ⇧⌘Z",
            ),
            (
                "hotkey",
                json!({"keys":["cmd","alt","ctrl","shift","k"]}),
                "Rick · pressing ⌃⌥⇧⌘K",
            ),
            (
                "press_key",
                json!({"key":"v","modifiers":["command"]}),
                "Rick · pressing ⌘V",
            ),
            (
                "press_key",
                json!({"key":"return"}),
                "Rick · pressing Return",
            ),
            (
                "press_key",
                json!({"key":"page_down"}),
                "Rick · pressing Page down",
            ),
            ("press_key", json!({}), "Rick · pressing keys"),
        ];
        for (name, args, expected) in cases {
            assert_eq!(pill(name, args), expected, "{name} {expected}");
        }
    }

    #[test]
    fn targets_follow_the_verb_and_are_trimmed() {
        assert_eq!(
            pill_label("click", &json!({}), Some("Save")),
            "Rick · clicking Save"
        );
        assert_eq!(
            pill_label("type_text", &json!({}), Some("Search")),
            "Rick · typing in Search"
        );
        assert_eq!(
            pill_label("scroll", &json!({"name":"Inbox"}), None),
            "Rick · scrolling Inbox",
            "a batch step names its target"
        );
        assert_eq!(
            pill_label("click", &json!({"name":"Inbox"}), Some("Save")),
            "Rick · clicking Save",
            "the resolved element wins"
        );
        assert_eq!(
            pill_label("click", &json!({}), Some("  \n ")),
            "Rick · clicking"
        );
        assert_eq!(
            pill_label("click", &json!({}), Some("Save\u{7}  the\n document")),
            "Rick · clicking Save the document"
        );
    }

    #[test]
    fn long_targets_are_cut_with_an_ellipsis_at_the_limit() {
        let exact = "a".repeat(TARGET_LABEL_CHARS);
        assert_eq!(trim_label(&exact).as_deref(), Some(exact.as_str()));
        let cut = trim_label(&"b".repeat(TARGET_LABEL_CHARS + 1)).unwrap();
        assert_eq!(cut.chars().count(), TARGET_LABEL_CHARS);
        assert!(cut.ends_with('…'));
        // Multi-byte text is cut on characters, never inside one.
        let wide = trim_label(&"界".repeat(40)).unwrap();
        assert_eq!(wide.chars().count(), TARGET_LABEL_CHARS);
        assert_eq!(trim_label(" \t\n"), None);
    }
}
