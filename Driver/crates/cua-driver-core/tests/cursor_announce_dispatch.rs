// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Cua AI, Inc.

//! Every call that passes authorization puts its pill text under the session's
//! cursor first, ahead of the begin and end of its action, so a failing call
//! still changes what the pill says.

use cua_driver_core::authorization::PermissionMode;
use cua_driver_core::cursor_events::{
    clear_cursor_event_sink, install_cursor_event_sink, CursorEvent, CursorEventPhase,
};
use cua_driver_core::protocol::ToolResult;
use cua_driver_core::session_authorization::{
    EffectiveAuthorizationContext, SessionAuthorizationRegistry, SessionModeCeiling,
};
use cua_driver_core::tool::{Tool, ToolDef, ToolRegistry};
use serde_json::{json, Value};
use std::sync::{Arc, Mutex};
use std::time::Duration;

struct Failing(ToolDef);

#[async_trait::async_trait]
impl Tool for Failing {
    fn def(&self) -> &ToolDef {
        &self.0
    }

    async fn invoke(&self, _args: Value) -> ToolResult {
        ToolResult::error("the window is gone")
    }
}

fn context() -> Arc<EffectiveAuthorizationContext> {
    let ceiling = SessionModeCeiling::for_trusted_sessions(
        [PermissionMode::Unrestricted],
        true,
        Duration::from_secs(60),
        Duration::from_secs(30),
    )
    .unwrap();
    SessionAuthorizationRegistry::with_ceiling(ceiling)
        .compatibility_context(PermissionMode::Unrestricted, None)
        .unwrap()
}

fn registry_with(names: &[&str]) -> Arc<ToolRegistry> {
    let mut registry = ToolRegistry::new();
    for name in names {
        registry.register(Box::new(Failing(ToolDef {
            name: (*name).to_owned(),
            description: "stub".to_owned(),
            input_schema: json!({"type": "object", "additionalProperties": true}),
            read_only: false,
            destructive: false,
            idempotent: false,
            open_world: false,
        })));
    }
    let registry = Arc::new(registry);
    registry.init_self_weak();
    registry
}

#[tokio::test]
async fn a_failing_call_still_says_what_it_tried_before_it_begins() {
    let events = Arc::new(Mutex::new(Vec::new()));
    let captured = Arc::clone(&events);
    install_cursor_event_sink(Arc::new(move |event| captured.lock().unwrap().push(event)));

    let registry = registry_with(&["hotkey", "type_text"]);
    for (name, args) in [
        ("hotkey", json!({"session": "announce", "keys": ["cmd", "n"]})),
        ("type_text", json!({"session": "announce", "text": "hi"})),
    ] {
        let result = registry.invoke_with_context(name, args, context()).await;
        assert_eq!(result.is_error, Some(true), "{name}");
    }
    clear_cursor_event_sink();

    let events = events.lock().unwrap();
    let story: Vec<String> = events
        .iter()
        .filter_map(|event| match event {
            CursorEvent::SetSessionLabel { label, .. } => Some(label.clone()),
            CursorEvent::Action { phase, .. } => Some(match phase {
                CursorEventPhase::Begin => "begin".to_owned(),
                CursorEventPhase::End => "end".to_owned(),
            }),
            _ => None,
        })
        .collect();
    assert_eq!(
        story,
        [
            "Rick · pressing ⌘N",
            "begin",
            "end",
            "Rick · typing",
            "begin",
            "end"
        ],
        "{story:?}"
    );
}
