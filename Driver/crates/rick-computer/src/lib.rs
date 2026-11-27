// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Cua AI, Inc.

//! The driver linked into Rick's own process: no daemon, socket or MCP proxy.
//! Rick's TCC grants apply, and Rick keeps the main thread and `NSApplication`.
//!
//! The C surface is `include/rick_computer.h`. Every function catches panics
//! and answers with a status code (`0` is success). Results arrive in the
//! completion callback on a driver thread, shaped like an MCP `tools/call`
//! result.

use cua_driver_sdk::abi::{
    cua_driver_buffer_free_v1, cua_driver_destroy_v1, cua_driver_invoke_mcp_v1,
    cua_driver_operation_cancel_v1, cua_driver_operation_release_v1, cua_driver_shutdown_v1,
    CuaDriverBuffer, CuaDriverCompletionV1, CuaDriverHandle, CuaDriverOperation, CuaDriverStatus,
};
use cua_driver_sdk::rick_host::{self, HostOverlayError, RickHostOptions};
use cursor_overlay::{CursorConfig, ReducedMotion};
use serde::Deserialize;
use std::ffi::{c_char, c_void, CStr};
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::path::PathBuf;
use std::sync::Mutex;

/// The call needs the main thread.
const STATUS_WRONG_THREAD: i32 = 9;
/// No agent cursor to show: it is off, or the session has no display.
const STATUS_NO_OVERLAY: i32 = 10;
/// A log file past this size is truncated when the driver starts.
const MAX_LOG_BYTES: u64 = 5 * 1024 * 1024;

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct StartOptions {
    host_bundle_id: String,
    state_dir: PathBuf,
    /// Defaults to `computer.log` in `state_dir`.
    log_path: Option<PathBuf>,
    #[serde(default)]
    cursor: CursorOptions,
}

#[derive(Default, Deserialize)]
#[serde(default, deny_unknown_fields)]
struct CursorOptions {
    enabled: bool,
    theme_id: Option<String>,
    reduced_motion: ReducedMotion,
    /// sRGB, from the host's design tokens.
    fill: Option<[u8; 3]>,
}

enum Lifecycle {
    Idle,
    Running(*mut CuaDriverHandle),
    Stopped,
}

// The handle is only touched under the `LIFECYCLE` lock.
unsafe impl Send for Lifecycle {}

static LIFECYCLE: Mutex<Lifecycle> = Mutex::new(Lifecycle::Idle);

fn status(status: CuaDriverStatus) -> i32 {
    status as i32
}

fn guarded(operation: impl FnOnce() -> i32) -> i32 {
    catch_unwind(AssertUnwindSafe(operation)).unwrap_or(status(CuaDriverStatus::Panic))
}

fn lifecycle() -> std::sync::MutexGuard<'static, Lifecycle> {
    LIFECYCLE
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
}

unsafe fn c_str<'a>(value: *const c_char) -> Option<&'a CStr> {
    (!value.is_null()).then(|| CStr::from_ptr(value))
}

fn init_logging(path: &std::path::Path) {
    let Ok(file) = std::fs::OpenOptions::new()
        .create(true)
        .append(true)
        .open(path)
    else {
        return;
    };
    if file.metadata().is_ok_and(|meta| meta.len() > MAX_LOG_BYTES) {
        let _ = file.set_len(0);
    }
    let filter = tracing_subscriber::EnvFilter::try_from_default_env()
        .unwrap_or_else(|_| tracing_subscriber::EnvFilter::new("info"));
    let _ = tracing_subscriber::fmt()
        .with_env_filter(filter)
        .with_ansi(false)
        .with_writer(Mutex::new(file))
        .try_init();
}

/// Start the driver in this process. Idempotent while running; a failure is
/// logged to `log_path`. After `rick_computer_stop` it answers
/// `CUA_DRIVER_STATUS_SHUTDOWN`: the process-wide driver state is single-use.
///
/// `options_json` is a NUL-terminated UTF-8 object:
/// `{"host_bundle_id": str, "state_dir": abs path, "log_path"?: abs path,
///   "cursor"?: {"enabled"?: bool, "theme_id"?: str,
///               "reduced_motion"?: "auto"|"on"|"off", "fill"?: [r, g, b]}}`.
#[no_mangle]
pub unsafe extern "C" fn rick_computer_start(options_json: *const c_char) -> i32 {
    guarded(|| {
        let Some(json) = c_str(options_json) else {
            return status(CuaDriverStatus::NullPointer);
        };
        let Ok(options) = serde_json::from_slice::<StartOptions>(json.to_bytes()) else {
            return status(CuaDriverStatus::InvalidArgument);
        };
        if options.host_bundle_id.is_empty() || !options.state_dir.is_absolute() {
            return status(CuaDriverStatus::InvalidArgument);
        }
        let mut state = lifecycle();
        match *state {
            Lifecycle::Running(_) => return status(CuaDriverStatus::Ok),
            Lifecycle::Stopped => return status(CuaDriverStatus::Shutdown),
            Lifecycle::Idle => {}
        }
        let _ = std::fs::create_dir_all(&options.state_dir);
        init_logging(
            &options
                .log_path
                .unwrap_or_else(|| options.state_dir.join("computer.log")),
        );
        let mut cursor = CursorConfig {
            enabled: options.cursor.enabled,
            reduced_motion: options.cursor.reduced_motion,
            ..CursorConfig::default()
        };
        if let Some(theme_id) = options.cursor.theme_id {
            cursor.theme_id = theme_id;
        }
        if let Some([r, g, b]) = options.cursor.fill {
            cursor_overlay::theme::set_host_fill([r, g, b, 255]);
        }
        match rick_host::start(RickHostOptions {
            host_bundle_id: options.host_bundle_id,
            state_dir: options.state_dir,
            cursor,
        }) {
            Ok(handle) => {
                *state = Lifecycle::Running(Box::into_raw(handle));
                tracing::info!("rick-computer started");
                status(CuaDriverStatus::Ok)
            }
            Err(error) => {
                tracing::error!("rick-computer failed to start: {error}");
                status(CuaDriverStatus::RuntimeUnavailable)
            }
        }
    })
}

/// Run tool `name` with `args_json` (NUL-terminated JSON object, null for
/// `{}`). On `0` the callback fires exactly once with the MCP `tools/call`
/// result, or an error buffer, and `out_op` receives a token to cancel and
/// then release.
#[no_mangle]
pub unsafe extern "C" fn rick_computer_call(
    name: *const c_char,
    args_json: *const c_char,
    callback: Option<CuaDriverCompletionV1>,
    context: *mut c_void,
    out_op: *mut *mut CuaDriverOperation,
) -> i32 {
    guarded(|| {
        let Some(name) = c_str(name) else {
            return status(CuaDriverStatus::NullPointer);
        };
        let args = c_str(args_json).map_or(&b"{}"[..], CStr::to_bytes);
        // Held until the invoke returns: `stop` frees the handle under this
        // lock. The invoke only spawns, and its callback runs on another
        // thread, so a callback that calls back in cannot deadlock.
        let state = lifecycle();
        let handle = match *state {
            Lifecycle::Running(handle) => handle,
            Lifecycle::Idle => return status(CuaDriverStatus::RuntimeUnavailable),
            Lifecycle::Stopped => return status(CuaDriverStatus::Shutdown),
        };
        let mut error = CuaDriverBuffer::empty();
        let code = cua_driver_invoke_mcp_v1(
            handle,
            name.as_ptr().cast(),
            name.to_bytes().len(),
            args.as_ptr(),
            args.len(),
            callback,
            context,
            out_op,
            &mut error,
        );
        cua_driver_buffer_free_v1(&mut error);
        code as i32
    })
}

/// Ask an in-flight call to stop. Its callback still fires, with
/// `CUA_DRIVER_STATUS_CANCELLED`.
#[no_mangle]
pub unsafe extern "C" fn rick_computer_cancel(op: *mut CuaDriverOperation) {
    let _ = catch_unwind(AssertUnwindSafe(|| cua_driver_operation_cancel_v1(op)));
}

/// Free an operation token after its callback fired.
#[no_mangle]
pub unsafe extern "C" fn rick_computer_release(op: *mut CuaDriverOperation) {
    let mut op = op;
    let _ = catch_unwind(AssertUnwindSafe(|| {
        cua_driver_operation_release_v1(&mut op)
    }));
}

/// Stop taking calls and drain admitted ones. The
/// callback fires once with `null` as the result.
#[no_mangle]
pub unsafe extern "C" fn rick_computer_stop(
    callback: Option<CuaDriverCompletionV1>,
    context: *mut c_void,
    out_op: *mut *mut CuaDriverOperation,
) -> i32 {
    guarded(|| {
        let mut state = lifecycle();
        let Lifecycle::Running(mut handle) = *state else {
            return status(match *state {
                Lifecycle::Stopped => CuaDriverStatus::Shutdown,
                _ => CuaDriverStatus::RuntimeUnavailable,
            });
        };
        let mut error = CuaDriverBuffer::empty();
        let code = cua_driver_shutdown_v1(handle, callback, context, out_op, &mut error);
        cua_driver_buffer_free_v1(&mut error);
        if code == CuaDriverStatus::Ok {
            // The shutdown task owns its own reference to the runtime.
            cua_driver_destroy_v1(&mut handle);
            *state = Lifecycle::Stopped;
        }
        code as i32
    })
}

/// Free a result or error buffer from a completion callback.
#[no_mangle]
pub unsafe extern "C" fn rick_computer_buffer_free(buffer: *mut CuaDriverBuffer) {
    cua_driver_buffer_free_v1(buffer);
}

fn overlay_status(error: HostOverlayError) -> i32 {
    tracing::warn!("agent cursor overlay: {error:?}");
    match error {
        HostOverlayError::NotMainThread => STATUS_WRONG_THREAD,
        HostOverlayError::NotInitialized => status(CuaDriverStatus::RuntimeUnavailable),
        HostOverlayError::Disabled
        | HostOverlayError::NoGraphicAccess
        | HostOverlayError::NoDisplay => STATUS_NO_OVERLAY,
        HostOverlayError::AlreadyAttached => status(CuaDriverStatus::RuntimeConflict),
        HostOverlayError::NotAttached => status(CuaDriverStatus::Ok),
        HostOverlayError::DetachTimedOut => status(CuaDriverStatus::Internal),
    }
}

/// Show the agent cursor in Rick's own windows. Main thread only, after
/// `NSApp` exists, once the driver runs with the cursor enabled. It adds
/// borderless windows and a render thread; Rick keeps its activation policy and
/// its event loop.
#[no_mangle]
pub extern "C" fn rick_computer_attach_overlay() -> i32 {
    guarded(|| {
        match *lifecycle() {
            Lifecycle::Running(_) => {}
            Lifecycle::Idle => return status(CuaDriverStatus::RuntimeUnavailable),
            Lifecycle::Stopped => return status(CuaDriverStatus::Shutdown),
        }
        rick_host::attach_to_host_app().map_or_else(overlay_status, |()| {
            tracing::info!("agent cursor overlay attached");
            status(CuaDriverStatus::Ok)
        })
    })
}

/// Remove the agent cursor from Rick's windows. Main thread only; waits up to
/// a second for the render thread. Succeeds when nothing is attached.
#[no_mangle]
pub extern "C" fn rick_computer_detach_overlay() -> i32 {
    guarded(|| {
        rick_host::detach_from_host_app()
            .map_or_else(overlay_status, |()| status(CuaDriverStatus::Ok))
    })
}

#[cfg(all(test, target_os = "macos"))]
mod tests {
    use super::*;
    use serde_json::Value;
    use std::ffi::CString;
    use std::sync::mpsc;
    use std::time::Duration;

    type Completion = (i32, String, String);

    unsafe fn take(buffer: &mut CuaDriverBuffer) -> String {
        let text = if buffer.data.is_null() {
            String::new()
        } else {
            String::from_utf8_lossy(std::slice::from_raw_parts(buffer.data, buffer.len))
                .into_owned()
        };
        rick_computer_buffer_free(buffer);
        text
    }

    extern "C" fn complete(
        context: *mut c_void,
        status: CuaDriverStatus,
        mut result: CuaDriverBuffer,
        mut error: CuaDriverBuffer,
    ) {
        let sender = unsafe { Box::from_raw(context.cast::<mpsc::Sender<Completion>>()) };
        let completion = unsafe { (status as i32, take(&mut result), take(&mut error)) };
        let _ = sender.send(completion);
    }

    fn call(name: &str, args: &str) -> Completion {
        let (sender, receiver) = mpsc::channel();
        let (name, args) = (CString::new(name).unwrap(), CString::new(args).unwrap());
        let mut op = std::ptr::null_mut();
        let code = unsafe {
            rick_computer_call(
                name.as_ptr(),
                args.as_ptr(),
                Some(complete),
                Box::into_raw(Box::new(sender)).cast(),
                &mut op,
            )
        };
        assert_eq!(code, 0);
        let completion = receiver.recv_timeout(Duration::from_secs(60)).unwrap();
        unsafe { rick_computer_release(op) };
        completion
    }

    fn mcp_result(name: &str, args: &str) -> Value {
        let (status, result, error) = call(name, args);
        assert_eq!((status, error.as_str()), (0, ""), "{name} failed");
        serde_json::from_str(&result).unwrap()
    }

    /// One test: the driver's process-wide state is single-use.
    #[test]
    fn runs_tools_in_process_with_mcp_shaped_results() {
        let dir = std::env::temp_dir().join(format!("rick-computer-test-{}", std::process::id()));
        let options = serde_json::json!({
            "host_bundle_id": "com.katipally.rick.test",
            "state_dir": dir,
            "cursor": {"enabled": true, "reduced_motion": "on"},
        });
        let options = CString::new(options.to_string()).unwrap();
        assert_eq!(unsafe { rick_computer_start(options.as_ptr()) }, 0);
        assert_eq!(unsafe { rick_computer_start(options.as_ptr()) }, 0);
        assert!(dir.join("computer.log").exists());
        // Not the main thread: a refusal, never a window.
        assert_eq!(rick_computer_attach_overlay(), STATUS_WRONG_THREAD);
        assert_eq!(rick_computer_detach_overlay(), STATUS_WRONG_THREAD);

        let screen = mcp_result("get_screen_size", "{}");
        assert_ne!(screen["isError"], true, "{screen}");
        assert!(screen["content"].as_array().is_some_and(|c| !c.is_empty()));
        assert!(screen["structuredContent"].is_object(), "{screen}");

        let apps = mcp_result("list_apps", "{}");
        assert_ne!(apps["isError"], true, "{apps}");
        assert!(apps["structuredContent"].is_object(), "{apps}");

        // Reserved `_` arguments never reach the tool.
        let reserved = mcp_result("get_screen_size", r#"{"_session_id": "spoof"}"#);
        assert_ne!(reserved["isError"], true, "{reserved}");

        // The host's TCC grants answer, and the driver never prompts.
        let permissions = mcp_result("check_permissions", r#"{"prompt": false}"#);
        assert_eq!(
            permissions["structuredContent"]["source"]["attribution"],
            "host"
        );

        // A refusal is conformed into the MCP error arm.
        let refused = mcp_result("no_such_tool", "{}");
        assert_eq!(refused["isError"], true, "{refused}");
        assert!(refused["structuredContent"].is_object(), "{refused}");

        let bad = CString::new("{").unwrap();
        let name = CString::new("list_apps").unwrap();
        let mut op = std::ptr::null_mut();
        let code = unsafe {
            rick_computer_call(
                name.as_ptr(),
                bad.as_ptr(),
                Some(complete),
                std::ptr::null_mut(),
                &mut op,
            )
        };
        assert_eq!(code, status(CuaDriverStatus::InvalidArgument));

        // Calls racing `stop` reach a live handle (a null callback is refused
        // after the handle is read) or see `Shutdown`, never a freed handle.
        let racer = std::thread::spawn(|| {
            let name = CString::new("list_apps").unwrap();
            let mut op = std::ptr::null_mut();
            loop {
                let code = unsafe {
                    rick_computer_call(
                        name.as_ptr(),
                        std::ptr::null(),
                        None,
                        std::ptr::null_mut(),
                        &mut op,
                    )
                };
                if code == status(CuaDriverStatus::Shutdown) {
                    break;
                }
                assert_eq!(code, status(CuaDriverStatus::NullPointer));
                std::thread::yield_now();
            }
        });
        let (sender, receiver) = mpsc::channel::<Completion>();
        let mut op = std::ptr::null_mut();
        let code = unsafe {
            rick_computer_stop(
                Some(complete),
                Box::into_raw(Box::new(sender)).cast(),
                &mut op,
            )
        };
        assert_eq!(code, 0);
        assert_eq!(receiver.recv_timeout(Duration::from_secs(30)).unwrap().0, 0);
        unsafe { rick_computer_release(op) };
        racer.join().unwrap();
        // A second stop is refused before it touches the freed handle.
        assert_eq!(
            unsafe { rick_computer_stop(None, std::ptr::null_mut(), &mut op) },
            status(CuaDriverStatus::Shutdown)
        );
        let name = CString::new("list_apps").unwrap();
        let code = unsafe {
            rick_computer_call(
                name.as_ptr(),
                std::ptr::null(),
                None,
                std::ptr::null_mut(),
                &mut op,
            )
        };
        assert_eq!(code, status(CuaDriverStatus::Shutdown));
        assert_eq!(
            unsafe { rick_computer_start(options.as_ptr()) },
            status(CuaDriverStatus::Shutdown)
        );
        let _ = std::fs::remove_dir_all(dir);
    }
}
