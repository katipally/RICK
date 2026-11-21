// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Cua AI, Inc.

//! Helpers for the persisted `~/.cua-driver/config.json` file that the
//! per-platform `set_config` / `get_config` tools read and write.

static STATE_DIR: std::sync::OnceLock<std::path::PathBuf> = std::sync::OnceLock::new();

/// Make `dir` the driver's state directory instead of `~/.cua-driver`. An
/// in-process host sets it once at startup; later calls are ignored.
pub fn set_state_dir(dir: std::path::PathBuf) {
    let _ = STATE_DIR.set(dir);
}

/// The directory an in-process host chose with [`set_state_dir`], if any.
/// Stores that have their own platform default (themes, browser profiles)
/// move under it only when this is set.
pub fn host_state_dir() -> Option<std::path::PathBuf> {
    STATE_DIR.get().cloned()
}

/// The directory driver state lives in: the host's override, else
/// `~/.cua-driver`. Resolves `$HOME` first (Unix/macOS) and falls back to
/// `%USERPROFILE%` (Windows, where `HOME` is usually unset). Returns `None`
/// when no override is set and neither is set (sandboxed CI).
pub fn state_dir() -> Option<std::path::PathBuf> {
    host_state_dir().or_else(|| {
        std::env::var_os("HOME")
            .or_else(|| std::env::var_os("USERPROFILE"))
            .map(|h| std::path::PathBuf::from(h).join(".cua-driver"))
    })
}

/// Canonical `config.json` path in the [`state_dir`], matching what the
/// per-platform `set_config` tools write to.
pub fn default_config_path() -> Option<std::path::PathBuf> {
    state_dir().map(|dir| dir.join("config.json"))
}

/// Read a single key from `~/.cua-driver/config.json` as a raw JSON value,
/// returning `None` when the file is missing/malformed or the key is absent.
/// Used by the per-platform `load_driver_config` helpers to rehydrate the
/// in-memory `DriverConfig` at process startup so `set_config` writes survive
/// across stateless `cua-driver call` invocations.
pub fn read_config_value(key: &str) -> Option<serde_json::Value> {
    let path = default_config_path()?;
    let text = std::fs::read_to_string(&path).ok()?;
    let json: serde_json::Value = serde_json::from_str(&text).ok()?;
    json.get(key).cloned()
}

/// Merge a single `key`/`value` into `~/.cua-driver/config.json`,
/// preserving any other keys that are already there. Used by the
/// per-platform `set_config` tools to persist settings so the next daemon
/// restart picks them up.
pub fn write_config_key(key: &str, value: serde_json::Value) -> Result<(), String> {
    let path = default_config_path().ok_or_else(|| "$HOME is not set".to_string())?;
    let mut json: serde_json::Value = path
        .exists()
        .then(|| std::fs::read_to_string(&path).ok())
        .flatten()
        .and_then(|t| serde_json::from_str(&t).ok())
        .unwrap_or_else(|| serde_json::json!({}));
    json[key] = value;
    if let Some(parent) = path.parent() {
        std::fs::create_dir_all(parent).map_err(|e| e.to_string())?;
    }
    let body = serde_json::to_string_pretty(&json).map_err(|e| e.to_string())?;
    std::fs::write(&path, body).map_err(|e| e.to_string())?;
    Ok(())
}
