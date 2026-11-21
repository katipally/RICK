// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Cua AI, Inc.

//! macOS TCC permission checks: [`status`] holds the Accessibility and Screen
//! Recording probes and requests. Prompts belong to the host app.

pub mod status;

pub use status::{current_status, MissingPermission, PermissionsStatus};

/// Crate-wide lock serializing tests that mutate process-global env vars.
/// Per-module locks are not enough: `health_report` and `check_permissions`
/// tests share `CUA_DRIVER_EMBEDDED`.
#[cfg(test)]
pub(crate) fn test_env_lock() -> std::sync::MutexGuard<'static, ()> {
    static LOCK: std::sync::OnceLock<std::sync::Mutex<()>> = std::sync::OnceLock::new();
    // Poison carries no stale invariant (tests restore the vars they touch).
    LOCK.get_or_init(|| std::sync::Mutex::new(()))
        .lock()
        .unwrap_or_else(|e| e.into_inner())
}
