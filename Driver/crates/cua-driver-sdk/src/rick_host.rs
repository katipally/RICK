// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Cua AI, Inc.

//! Start a driver linked into a host app's own process (`rick-computer`).
//!
//! The host owns the process, its TCC grants and `NSApplication`. This
//! creates the runtime with an explicit `standard` authorization ceiling and
//! the host's state directory, reading neither the authorization environment
//! variables nor the command line.

use crate::abi::CuaDriverHandle;
use crate::runtime::{DriverRuntime, RuntimeOptions};
use cua_driver_core::{authorization::PermissionMode, session_authorization::SessionModeCeiling};
use cursor_overlay::CursorConfig;
use std::path::PathBuf;
use std::time::Duration;

/// Draw the agent cursor in the host's own windows, on the main thread, and
/// take it down again.
#[cfg(target_os = "macos")]
pub use platform_macos::cursor::overlay::{
    attach_to_host_app, detach_from_host_app, HostOverlayError,
};

pub struct RickHostOptions {
    /// The host app's own `CFBundleIdentifier`.
    pub host_bundle_id: String,
    /// Where config, cursor themes and browser profiles live instead of
    /// `~/.cua-driver`.
    pub state_dir: PathBuf,
    pub cursor: CursorConfig,
}

const MAX_SESSION_TTL: Duration = Duration::from_secs(24 * 60 * 60);
const MAX_IDLE_TTL: Duration = Duration::from_secs(60 * 60);

/// Create the in-process runtime. Process-wide state (state directory, host
/// identity) is set once, so the first call's options win.
pub fn start(options: RickHostOptions) -> Result<Box<CuaDriverHandle>, String> {
    std::fs::create_dir_all(&options.state_dir)
        .map_err(|error| format!("create state dir {}: {error}", options.state_dir.display()))?;
    cua_driver_core::config_file::set_state_dir(options.state_dir);
    cua_driver_core::set_in_process_host(&options.host_bundle_id);
    cursor_overlay::motion_defaults::load_active();
    cursor_overlay::badge_mode::load_active();
    cursor_overlay::cursor_options::load_active();
    let ceiling = SessionModeCeiling::for_trusted_sessions(
        [PermissionMode::Standard],
        false,
        MAX_SESSION_TTL,
        MAX_IDLE_TTL,
    )?;
    let runtime = DriverRuntime::create(RuntimeOptions::in_host_process(
        options.host_bundle_id,
        options.cursor,
        ceiling,
    ))
    .map_err(|error| error.to_string())?;
    Ok(Box::new(CuaDriverHandle::new(runtime)))
}
