// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Cua AI, Inc.

use async_trait::async_trait;
use core_foundation::base::{CFRelease, CFTypeRef};
use cua_driver_contract::SetWindowFrameInput;
use cua_driver_core::{
    action_record::{
        effect_from_value_readback, ActionEvidence, ActionExecutionRecord, ActionTransport,
        ActualDelivery, EvidenceKind, RequestedDelivery,
    },
    protocol::ToolResult,
    tool::{Tool, ToolDef},
};
use serde_json::Value;

pub struct SetWindowFrameTool;

static DEF: std::sync::OnceLock<ToolDef> = std::sync::OnceLock::new();

fn def() -> &'static ToolDef {
    DEF.get_or_init(|| {
        let contract = cua_driver_contract::tool_contract("set_window_frame")
            .expect("set_window_frame contract");
        ToolDef {
            name: contract.name,
            description: contract.description,
            input_schema: contract.input_schema,
            read_only: contract.annotations.read_only,
            destructive: contract.annotations.destructive,
            idempotent: contract.annotations.idempotent,
            open_world: contract.annotations.open_world,
        }
    })
}

#[derive(Clone, Copy, Debug)]
struct Frame {
    x: f64,
    y: f64,
    width: f64,
    height: f64,
}

impl Frame {
    fn from_input(input: &SetWindowFrameInput) -> Self {
        Self {
            x: input.x,
            y: input.y,
            width: input.width,
            height: input.height,
        }
    }

    fn from_ax(rect: [f64; 4]) -> Self {
        Self {
            x: rect[0],
            y: rect[1],
            width: rect[2],
            height: rect[3],
        }
    }

    fn is_valid(self) -> bool {
        self.x.is_finite()
            && self.y.is_finite()
            && self.width.is_finite()
            && self.height.is_finite()
            && self.width > 0.0
            && self.height > 0.0
    }

    fn approximately_eq(self, other: Self, tolerance: f64) -> bool {
        self.position_approximately_eq(other, tolerance)
            && self.size_approximately_eq(other, tolerance)
    }

    fn position_approximately_eq(self, other: Self, tolerance: f64) -> bool {
        (self.x - other.x).abs() <= tolerance && (self.y - other.y).abs() <= tolerance
    }

    fn size_approximately_eq(self, other: Self, tolerance: f64) -> bool {
        (self.width - other.width).abs() <= tolerance
            && (self.height - other.height).abs() <= tolerance
    }
}

/// Each display's usable area (below the menu bar, clear of the Dock) in the
/// top-left coordinates window frames use.
fn visible_frames() -> Vec<Frame> {
    use objc2::{class, msg_send, runtime::AnyObject};
    use objc2_foundation::NSRect;
    unsafe {
        let screens: *mut AnyObject = msg_send![class!(NSScreen), screens];
        if screens.is_null() {
            return Vec::new();
        }
        let count: usize = msg_send![screens, count];
        let rects: Vec<(NSRect, NSRect)> = (0..count)
            .map(|index| {
                let screen: *mut AnyObject = msg_send![screens, objectAtIndex: index];
                (msg_send![screen, frame], msg_send![screen, visibleFrame])
            })
            .collect();
        // AppKit's origin is the primary display's bottom left, listed first.
        let Some((primary, _)) = rects.first() else {
            return Vec::new();
        };
        let top = primary.size.height;
        rects
            .iter()
            .map(|(_, visible)| Frame {
                x: visible.origin.x,
                y: top - visible.origin.y - visible.size.height,
                width: visible.size.width,
                height: visible.size.height,
            })
            .collect()
    }
}

/// The frames macOS may land a window on when asked for `requested`: it keeps
/// a window below the menu bar and inside the visible area of the display the
/// request overlaps most, either by sliding the window or by cutting its size.
fn clamped_frames(requested: Frame, visible: &[Frame]) -> Vec<Frame> {
    let overlap = |area: &Frame| {
        let across = (requested.x + requested.width).min(area.x + area.width)
            - requested.x.max(area.x);
        let down = (requested.y + requested.height).min(area.y + area.height)
            - requested.y.max(area.y);
        across.max(0.0) * down.max(0.0)
    };
    let Some(area) = visible
        .iter()
        .max_by(|a, b| overlap(a).total_cmp(&overlap(b)))
    else {
        return Vec::new();
    };
    let width = requested.width.min(area.width);
    let height = requested.height.min(area.height);
    let slid = Frame {
        x: requested.x.clamp(area.x, area.x + area.width - width),
        y: requested.y.clamp(area.y, area.y + area.height - height),
        width,
        height,
    };
    let top = requested.y.max(area.y);
    let below_top = Frame {
        y: top,
        height: (requested.y + requested.height - top).min(area.y + area.height - top),
        ..requested
    };
    let kept_size = Frame {
        y: top,
        ..requested
    };
    vec![slid, below_top, kept_size]
}

/// A refusal with a stable code, or an uncoded failure.
#[derive(Debug)]
struct FrameError {
    code: Option<&'static str>,
    message: String,
}

impl From<String> for FrameError {
    fn from(message: String) -> Self {
        Self {
            code: None,
            message,
        }
    }
}

impl FrameError {
    fn coded(code: &'static str, message: String) -> Self {
        Self {
            code: Some(code),
            message,
        }
    }
}

/// The size an app held a window to instead of the requested one, per axis.
/// A bound is only set on an axis the app actually moved.
#[derive(Clone, Copy, Debug, Default, PartialEq)]
struct SizeLimit {
    min_width: Option<f64>,
    min_height: Option<f64>,
    max_width: Option<f64>,
    max_height: Option<f64>,
}

#[derive(Debug)]
struct FrameOutcome {
    requested: Frame,
    observed: Option<Frame>,
    confirmed: bool,
    /// Confirmed at the visible-area equivalent, not at the request itself.
    clamped: bool,
    changed: bool,
    /// The window landed where asked but at a size the app limits.
    size_limit: Option<SizeLimit>,
    mutation_errors: Vec<String>,
}

/// How `observed` differs from `requested` in size when the position is where
/// it should be: the app held an axis at its minimum (observed larger than
/// asked) or maximum (smaller). `None` when the position is off or the size
/// matches.
fn size_limit(requested: Frame, observed: Frame, reachable: &[Frame]) -> Option<SizeLimit> {
    const TOLERANCE: f64 = 2.0;
    let positioned = requested.position_approximately_eq(observed, TOLERANCE)
        || reachable
            .iter()
            .any(|frame| frame.position_approximately_eq(observed, TOLERANCE));
    if !positioned || requested.size_approximately_eq(observed, TOLERANCE) {
        return None;
    }
    let axis = |asked: f64, got: f64| {
        if got > asked + TOLERANCE {
            (Some(got), None)
        } else if got < asked - TOLERANCE {
            (None, Some(got))
        } else {
            (None, None)
        }
    };
    let (min_width, max_width) = axis(requested.width, observed.width);
    let (min_height, max_height) = axis(requested.height, observed.height);
    Some(SizeLimit {
        min_width,
        min_height,
        max_width,
        max_height,
    })
}

impl SizeLimit {
    fn describe(self) -> String {
        let bound = |label: &str, width: Option<f64>, height: Option<f64>| {
            let parts: Vec<String> = [("width", width), ("height", height)]
                .into_iter()
                .filter_map(|(axis, value)| value.map(|value| format!("{axis} {value}")))
                .collect();
            (!parts.is_empty()).then(|| format!("{label} {}", parts.join(", ")))
        };
        [
            bound("minimum", self.min_width, self.min_height),
            bound("maximum", self.max_width, self.max_height),
        ]
        .into_iter()
        .flatten()
        .collect::<Vec<_>>()
        .join("; ")
    }

    fn code(self) -> &'static str {
        if self.min_width.is_some() || self.min_height.is_some() {
            "min_size_enforced"
        } else {
            "max_size_enforced"
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum FrameMutation {
    Position,
    Size,
}

// Position must precede size. On macOS Tahoe, writing AXPosition immediately
// after AXSize can silently restore the window's previous size even though both
// accessibility writes return success.
const FRAME_MUTATION_ORDER: [FrameMutation; 2] = [FrameMutation::Position, FrameMutation::Size];

const POSITION_ONLY: [FrameMutation; 1] = [FrameMutation::Position];
const SIZE_ONLY: [FrameMutation; 1] = [FrameMutation::Size];

fn corrective_mutations(requested: Frame, observed: Frame) -> &'static [FrameMutation] {
    const TOLERANCE: f64 = 2.0;
    match (
        requested.position_approximately_eq(observed, TOLERANCE),
        requested.size_approximately_eq(observed, TOLERANCE),
    ) {
        (true, true) => &[],
        (false, true) => &POSITION_ONLY,
        (true, false) => &SIZE_ONLY,
        (false, false) => &FRAME_MUTATION_ORDER,
    }
}

// A window whose size cannot be set, such as Calculator's, can still be moved. Writing the
// size only when it changes keeps AXSize out of the request, so such a window only needs a
// settable AXPosition.
fn initial_mutations(requested: Frame, current: Frame) -> &'static [FrameMutation] {
    const TOLERANCE: f64 = 2.0;
    if requested.size_approximately_eq(current, TOLERANCE) {
        &POSITION_ONLY
    } else {
        &FRAME_MUTATION_ORDER
    }
}

fn window_server_frame(window_id: u32) -> Option<Frame> {
    crate::windows::window_bounds_by_id(window_id).map(|bounds| Frame {
        x: bounds.x,
        y: bounds.y,
        width: bounds.width,
        height: bounds.height,
    })
}

/// True when the tool targets a window in the driver's own process.
///
/// AX writes to same-process windows run inline on the calling thread instead
/// of IPC to the target's main thread. `mutate_and_verify` runs on a tokio
/// `spawn_blocking` worker, so writing `AXPosition`/`AXSize` on our own window
/// trips AppKit's main-thread assertion and takes the daemon down (see #4323).
/// Refusing is consistent with pre-0.30.3 behavior, which rejected these
/// windows via the then-unconditional settable-`AXSize` check.
fn is_self_process_target(pid: u32) -> bool {
    pid == std::process::id()
}

fn other_space(window_id: u32) -> FrameError {
    FrameError::coded(
        "window_on_other_space",
        format!(
            "window_id {window_id} is on another Space, so macOS does not let its frame change \
             from here. Bring it to the current Space first (bring_to_front, only if the user \
             allows the window to come forward), then retry."
        ),
    )
}

fn unsettable(attribute: &str, window_id: u32, off_space: bool) -> FrameError {
    if off_space {
        return other_space(window_id);
    }
    FrameError::coded(
        "window_frame_not_settable",
        format!(
            "window_id {window_id} does not expose a settable {attribute}; the app does not let \
             this window be moved or resized through accessibility."
        ),
    )
}

fn mutate_and_verify(input: &SetWindowFrameInput) -> Result<FrameOutcome, FrameError> {
    use crate::{
        ax::bindings::{
            ax_get_window_id, copy_ax_windows_including, element_screen_rect,
            is_attribute_settable, kAXErrorSuccess, set_point_attr, set_size_attr,
            AXUIElementCreateApplication, AXUIElementSetMessagingTimeout,
        },
        windows::WindowOwner,
    };

    let pid = i32::try_from(input.pid)
        .map_err(|_| format!("pid {} is out of range on macOS", input.pid))?;
    let window_id = u32::try_from(input.window_id)
        .map_err(|_| format!("window_id {} is out of range on macOS", input.window_id))?;
    let requested = Frame::from_input(input);
    if !requested.is_valid() {
        return Err("x/y must be finite and width/height must be finite positive numbers"
            .to_owned()
            .into());
    }

    // Same-process AX writes run inline on this `spawn_blocking` worker thread,
    // tripping AppKit's main-thread assertion (SIGTRAP, daemon down). Refuse
    // before touching WindowServer/AX state.
    if is_self_process_target(input.pid) {
        return Err(format!(
            "refusing to move window_id {window_id} in the driver's own process (pid {}): AppKit window writes must run on the main thread",
            input.pid
        )
        .into());
    }

    match crate::windows::resolve_window_owner(pid, window_id) {
        WindowOwner::SamePid => {}
        WindowOwner::ForeignPid {
            owner_pid,
            owner_app_name,
        } => {
            return Err(format!(
                "window_id {window_id} belongs to pid {owner_pid} ({owner_app_name}), not pid {pid}"
            )
            .into());
        }
        WindowOwner::Unknown => {
            return Err(format!(
                "window_id {window_id} is closed, stale, or unknown to WindowServer"
            )
            .into());
        }
    }

    unsafe {
        let app = AXUIElementCreateApplication(pid);
        if app.is_null() {
            return Err(format!(
                "could not create an accessibility element for pid {pid}"
            )
            .into());
        }
        AXUIElementSetMessagingTimeout(app, 2.0);
        let windows = copy_ax_windows_including(app, pid, window_id);
        let target = windows
            .iter()
            .copied()
            .find(|window| ax_get_window_id(*window) == Some(window_id));

        let off_space = crate::windows::window_on_current_space_by_id(window_id) == Some(false);
        let result = if let Some(target) = target {
            AXUIElementSetMessagingTimeout(target, 2.0);
            let before = window_server_frame(window_id);
            let mutations = before.map_or(&FRAME_MUTATION_ORDER[..], |before| {
                initial_mutations(requested, before)
            });
            if !is_attribute_settable(target, "AXPosition") {
                Err(unsettable("AXPosition", window_id, off_space))
            } else if mutations.contains(&FrameMutation::Size)
                && !is_attribute_settable(target, "AXSize")
            {
                Err(unsettable("AXSize", window_id, off_space))
            } else {
                let before = before.ok_or_else(|| {
                    FrameError::from(format!(
                        "could not read the current WindowServer frame of window_id {window_id}"
                    ))
                });
                before.map(|before| {
                    let mut mutation_errors = Vec::new();
                    let apply_mutations = |mutations: &[FrameMutation]| {
                        let mut errors = Vec::new();
                        for mutation in mutations {
                            let (attribute, error) = match mutation {
                                FrameMutation::Position => (
                                    "AXPosition",
                                    set_point_attr(target, "AXPosition", requested.x, requested.y),
                                ),
                                FrameMutation::Size => (
                                    "AXSize",
                                    set_size_attr(
                                        target,
                                        "AXSize",
                                        requested.width,
                                        requested.height,
                                    ),
                                ),
                            };
                            if error != kAXErrorSuccess {
                                errors
                                    .push(format!("{attribute} was rejected with AXError {error}"));
                            }
                        }
                        errors
                    };
                    mutation_errors.extend(apply_mutations(mutations));

                    let clamped_to = clamped_frames(requested, &visible_frames());
                    let lands_on = |frame: Frame| {
                        frame.approximately_eq(requested, 2.0)
                            || clamped_to.iter().any(|ok| frame.approximately_eq(*ok, 2.0))
                    };
                    let mut observed = None;
                    for attempt in 0..20 {
                        std::thread::sleep(std::time::Duration::from_millis(50));

                        // Tahoe can settle either mutation while rolling the other one
                        // back. Correct only the component that still differs so the two
                        // writes converge instead of continually undoing each other.
                        if attempt < 6 {
                            if let Some(rect) = element_screen_rect(target) {
                                let corrections =
                                    corrective_mutations(requested, Frame::from_ax(rect));
                                mutation_errors.extend(apply_mutations(corrections));
                            }
                        }

                        // Confirmation comes from WindowServer, not the AX values written
                        // above. This is also the coordinate source exposed by list_windows.
                        if let Some(frame) = window_server_frame(window_id) {
                            observed = Some(frame);
                            if lands_on(frame) {
                                break;
                            }
                        }
                    }
                    let confirmed = observed.is_some_and(lands_on);
                    let clamped =
                        confirmed && observed.is_some_and(|frame| !frame.approximately_eq(requested, 2.0));
                    let changed =
                        observed.is_some_and(|frame| !frame.approximately_eq(before, 2.0));
                    let size_limit = observed
                        .filter(|_| !confirmed)
                        .and_then(|frame| size_limit(requested, frame, &clamped_to));
                    FrameOutcome {
                        requested,
                        observed,
                        confirmed,
                        clamped,
                        changed,
                        size_limit,
                        mutation_errors,
                    }
                })
                .and_then(|outcome| {
                    if off_space && !outcome.confirmed && !outcome.changed {
                        Err(other_space(window_id))
                    } else {
                        Ok(outcome)
                    }
                })
            }
        } else if off_space {
            Err(other_space(window_id))
        } else {
            Err(format!(
                "window_id {window_id} belongs to pid {pid} in WindowServer but has no matching AXWindow"
            )
            .into())
        };

        for window in windows {
            CFRelease(window as CFTypeRef);
        }
        CFRelease(app as CFTypeRef);
        result
    }
}

fn action_record(outcome: &FrameOutcome) -> ActionExecutionRecord {
    let effect = effect_from_value_readback(
        outcome.confirmed || outcome.size_limit.is_some(),
        outcome.changed,
        outcome.observed.is_some(),
    );
    let mut builder = ActionExecutionRecord::builder(
        effect,
        ActionTransport::MacosAxWindowFrame,
        RequestedDelivery::NotApplicable,
    )
    .actual_delivery(ActualDelivery::NotApplicable)
    .detail(format!(
        "requested={:?} observed={:?} mutation_errors={:?}",
        outcome.requested, outcome.observed, outcome.mutation_errors,
    ));
    if outcome.observed.is_some() {
        builder = builder.evidence(ActionEvidence {
            kind: EvidenceKind::ValueReadback,
            detail: if let Some(limit) = outcome.size_limit {
                format!(
                    "{}: the position matches and the app held the size to the closest frame it allows ({})",
                    limit.code(),
                    limit.describe()
                )
            } else if outcome.clamped {
                "WindowServer matched the requested frame clamped to the visible area".into()
            } else if outcome.confirmed {
                "WindowServer matched the requested frame within 2 points".into()
            } else {
                "WindowServer returned a frame that did not match the request".into()
            },
        });
    }
    builder.build().expect("set_window_frame record is valid")
}

#[async_trait]
impl Tool for SetWindowFrameTool {
    fn def(&self) -> &ToolDef {
        def()
    }

    async fn invoke(&self, args: Value) -> ToolResult {
        let input: SetWindowFrameInput =
            match cua_driver_core::tool_args::parse_typed_input("set_window_frame", args) {
                Ok(input) => input,
                Err(result) => return result,
            };
        let outcome = match tokio::task::spawn_blocking(move || mutate_and_verify(&input)).await {
            Ok(Ok(outcome)) => outcome,
            Ok(Err(error)) => {
                let result = ToolResult::error(format!("set_window_frame: {}", error.message));
                return match error.code {
                    Some(code) => result.with_structured(
                        serde_json::json!({ "code": code, "effect": "refused" }),
                    ),
                    None => result,
                };
            }
            Err(error) => {
                return ToolResult::error(format!(
                    "set_window_frame: blocking task failed: {error}"
                ));
            }
        };
        ToolResult::text(if let (Some(limit), Some(applied)) = (outcome.size_limit, outcome.observed) {
            format!(
                "{}: the app limits this window's size, so the closest frame it allows was applied instead of the request ({}): applied x={} y={} width={} height={}. Choose a layout that fits within this limit.",
                limit.code(),
                limit.describe(),
                applied.x, applied.y, applied.width, applied.height
            )
        } else if let (true, Some(applied)) = (outcome.clamped, outcome.observed) {
            format!(
                "Set and verified the window frame, clamped by macOS to the visible area (menu bar/dock): applied x={} y={} width={} height={}.",
                applied.x, applied.y, applied.width, applied.height
            )
        } else if outcome.confirmed {
            "Set and verified the requested window frame.".into()
        } else {
            match outcome.observed {
                None => "The native window mutation was attempted, but its resulting frame could not be read back.".into(),
                Some(applied) => format!(
                    "The window frame did not settle at the requested geometry; it is x={} y={} width={} height={}.",
                    applied.x, applied.y, applied.width, applied.height
                ),
            }
        })
        .with_action_record(action_record(&outcome))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn frame_validation_rejects_non_positive_or_non_finite_size() {
        assert!(Frame {
            x: 0.0,
            y: 0.0,
            width: 800.0,
            height: 600.0,
        }
        .is_valid());
        assert!(!Frame {
            x: 0.0,
            y: 0.0,
            width: 0.0,
            height: 600.0,
        }
        .is_valid());
        assert!(!Frame {
            x: f64::NAN,
            y: 0.0,
            width: 800.0,
            height: 600.0,
        }
        .is_valid());
    }

    #[test]
    fn frame_readback_uses_small_platform_tolerance() {
        let requested = Frame {
            x: 10.0,
            y: 20.0,
            width: 800.0,
            height: 600.0,
        };
        assert!(requested.approximately_eq(
            Frame {
                x: 11.5,
                y: 19.0,
                width: 799.0,
                height: 601.0,
            },
            2.0
        ));
        assert!(!requested.approximately_eq(
            Frame {
                x: 13.0,
                ..requested
            },
            2.0
        ));
    }

    #[test]
    fn macos_applies_position_before_size_to_avoid_size_rollback() {
        assert_eq!(
            FRAME_MUTATION_ORDER,
            [FrameMutation::Position, FrameMutation::Size]
        );
    }

    #[test]
    fn initial_pass_writes_the_size_only_when_it_changes() {
        let current = Frame {
            x: 414.0,
            y: 560.0,
            width: 230.0,
            height: 408.0,
        };
        assert_eq!(
            initial_mutations(
                Frame {
                    x: 454.0,
                    y: 600.0,
                    ..current
                },
                current
            ),
            &POSITION_ONLY
        );
        assert_eq!(
            initial_mutations(
                Frame {
                    width: 500.0,
                    ..current
                },
                current
            ),
            &FRAME_MUTATION_ORDER
        );
    }

    #[test]
    fn corrective_pass_updates_only_the_component_that_did_not_settle() {
        let requested = Frame {
            x: 10.0,
            y: 20.0,
            width: 800.0,
            height: 600.0,
        };
        assert_eq!(
            corrective_mutations(
                requested,
                Frame {
                    x: 30.0,
                    y: 40.0,
                    ..requested
                }
            ),
            &POSITION_ONLY
        );
        assert_eq!(
            corrective_mutations(
                requested,
                Frame {
                    width: 900.0,
                    height: 700.0,
                    ..requested
                }
            ),
            &SIZE_ONLY
        );
    }

    #[test]
    fn self_process_target_matches_only_the_driver_pid() {
        let own = std::process::id();
        assert!(is_self_process_target(own));
        assert!(!is_self_process_target(own.wrapping_add(1)));
    }

    #[test]
    fn set_window_frame_refuses_windows_in_the_driver_process() {
        // Must fail before any WindowServer/AX access, so this runs without
        // Accessibility permissions or a visible window.
        let input = SetWindowFrameInput {
            pid: std::process::id(),
            window_id: 1,
            x: 0.0,
            y: 0.0,
            width: 800.0,
            height: 600.0,
            session: None,
        };
        let error = mutate_and_verify(&input).expect_err("own-process target must be refused");
        assert!(
            error.message.contains("own process"),
            "unexpected refusal message: {}",
            error.message
        );
    }

    #[test]
    fn missing_frame_readback_is_unverifiable_without_fabricated_evidence() {
        let frame = Frame {
            x: 10.0,
            y: 20.0,
            width: 800.0,
            height: 600.0,
        };
        let record = action_record(&FrameOutcome {
            requested: frame,
            observed: None,
            confirmed: false,
            clamped: false,
            changed: false,
            size_limit: None,
            mutation_errors: vec!["AXPosition timed out".into()],
        });
        let projection = record.stable_projection().expect("valid projection");
        assert_eq!(
            projection.effect,
            cua_driver_core::action_record::ActionEffect::Unverifiable
        );
        assert_eq!(projection.evidence, None);
    }

    fn frame(x: f64, y: f64, width: f64, height: f64) -> Frame {
        Frame {
            x,
            y,
            width,
            height,
        }
    }

    #[test]
    fn a_minimum_width_is_reported_with_the_applied_size() {
        let requested = frame(0.0, 30.0, 560.0, 870.0);
        let applied = frame(0.0, 30.0, 800.0, 870.0);
        let limit = size_limit(requested, applied, &[]).expect("size is limited");
        assert_eq!(limit.min_width, Some(800.0));
        assert_eq!(limit.min_height, None);
        assert_eq!(limit.code(), "min_size_enforced");
        assert_eq!(limit.describe(), "minimum width 800");
    }

    #[test]
    fn a_maximum_height_and_a_wrong_position_are_told_apart() {
        let requested = frame(0.0, 30.0, 560.0, 2000.0);
        let limit = size_limit(requested, frame(0.0, 30.0, 560.0, 1200.0), &[]).unwrap();
        assert_eq!(limit.code(), "max_size_enforced");
        assert_eq!(limit.max_height, Some(1200.0));
        assert_eq!(size_limit(requested, frame(40.0, 30.0, 560.0, 1200.0), &[]), None);
        assert_eq!(size_limit(requested, requested, &[]), None);
    }

    #[test]
    fn a_full_height_request_is_met_by_the_frame_below_the_menu_bar() {
        // 1440x900 display: menu bar 30pt, Dock 60pt, both in visible.
        let visible = [frame(0.0, 30.0, 1440.0, 810.0)];
        let requested = frame(0.0, 0.0, 800.0, 900.0);
        let reachable = clamped_frames(requested, &visible);
        let lands = |observed: Frame| reachable.iter().any(|ok| observed.approximately_eq(*ok, 2.0));
        assert!(lands(frame(0.0, 30.0, 800.0, 810.0)));
        assert!(lands(frame(0.0, 30.0, 800.0, 900.0)));
        assert!(!lands(frame(0.0, 100.0, 800.0, 810.0)));
        assert!(!lands(frame(40.0, 30.0, 800.0, 810.0)));
    }

    #[test]
    fn a_request_inside_the_visible_area_has_no_other_frame_to_land_on() {
        let visible = [frame(0.0, 30.0, 1440.0, 810.0)];
        let requested = frame(100.0, 100.0, 800.0, 600.0);
        assert!(clamped_frames(requested, &visible)
            .iter()
            .all(|ok| ok.approximately_eq(requested, 2.0)));
    }

    #[test]
    fn the_display_the_request_overlaps_most_sets_the_clamp() {
        let visible = [
            frame(0.0, 30.0, 1440.0, 810.0),
            frame(1440.0, 0.0, 1920.0, 1050.0),
        ];
        let requested = frame(1500.0, 0.0, 800.0, 1080.0);
        let reachable = clamped_frames(requested, &visible);
        assert!(reachable
            .iter()
            .any(|ok| ok.approximately_eq(frame(1500.0, 0.0, 800.0, 1050.0), 2.0)));
    }
}
