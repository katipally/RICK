// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Cua AI, Inc.

//! Electron detection and main-process JavaScript through the Node inspector.
//! Native tools use this to reach Electron windows that drop synthetic input.

use std::time::Duration;

use futures_util::{SinkExt, StreamExt};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio_tungstenite::tungstenite::Message;

pub struct ElectronJs;

impl ElectronJs {
    /// Returns true if the process at `pid` is an Electron app.
    pub fn is_electron(pid: i32) -> bool {
        // The executable check below is cheap and decides most apps, so it
        // runs first; the answer is the same either way round.
        if exe_has_electron_framework(pid) {
            return true;
        }

        // Look up the bundle path from list_running_apps. Listing every
        // running app costs tens of milliseconds, so first ask whether this
        // pid's listed name, if it is listed at all, could lead to an Electron
        // bundle; nearly every non-Electron app is decided here.
        let could_be_electron = crate::apps::bundle_name_for_pid(pid)
            .and_then(|name| find_bundle_path_for_app(&name))
            .is_some_and(|bp| {
                std::path::Path::new(&format!(
                    "{bp}/Contents/Frameworks/Electron Framework.framework"
                ))
                .exists()
            });
        if !could_be_electron {
            return false;
        }
        let apps = crate::apps::list_running_apps();
        let app = apps.iter().find(|a| a.pid == pid);

        if let Some(app) = app {
            // Try to infer bundle path from app name.
            let bundle_path = find_bundle_path_for_app(&app.name);
            if let Some(bp) = bundle_path {
                let electron_fw = format!("{bp}/Contents/Frameworks/Electron Framework.framework");
                if std::path::Path::new(&electron_fw).exists() {
                    return true;
                }
            }
        }

        false
    }

    /// Evaluate JavaScript in the Electron app's main (Node.js) process at
    /// `pid` through its inspector, opening it with SIGUSR1 when no inspector
    /// is listening yet. Apps built with the inspector fuse off refuse.
    pub async fn execute_main(javascript: &str, pid: i32) -> anyhow::Result<String> {
        let existing_ports = listening_ports(pid).await;
        for &port in &existing_ports {
            if is_node_inspector(port).await {
                return evaluate_node(javascript, port).await;
            }
        }
        unsafe {
            libc::kill(pid, libc::SIGUSR1);
        }
        for _ in 0..10 {
            tokio::time::sleep(Duration::from_millis(200)).await;
            for port in listening_ports(pid).await {
                if !existing_ports.contains(&port) && is_node_inspector(port).await {
                    return evaluate_node(javascript, port).await;
                }
            }
        }
        anyhow::bail!("no Node inspector for Electron pid {pid} (the app may disable it)")
    }
}

/// Whether the executable itself sits in a bundle that links Electron.
fn exe_has_electron_framework(pid: i32) -> bool {
    let Some(exe) = crate::apps::process_command(pid) else {
        return false;
    };
    // e.g. /Applications/Slack.app/Contents/MacOS/Slack → look for Frameworks sibling
    std::path::Path::new(&exe)
        .parent()
        .and_then(std::path::Path::parent)
        .is_some_and(|contents| {
            contents
                .join("Frameworks/Electron Framework.framework")
                .exists()
        })
}

/// Find the .app bundle path for an app by name (searches common locations).
fn find_bundle_path_for_app(name: &str) -> Option<String> {
    let dirs = [
        "/Applications",
        "/Applications/Utilities",
        "/System/Applications",
    ];
    let home = std::env::var("HOME").unwrap_or_default();
    let user_apps = format!("{home}/Applications");

    let mut all_dirs: Vec<&str> = dirs.to_vec();
    let user_str: &str = &user_apps;
    all_dirs.push(user_str);

    for dir in all_dirs {
        let candidate = format!("{dir}/{name}.app");
        if std::path::Path::new(&candidate).exists() {
            return Some(candidate);
        }
    }
    None
}

/// Evaluate JavaScript in the Node.js main process behind an inspector port
/// (Electron's SIGUSR1 inspector), whose `/json` lists a `node` target and no
/// page. The socket is loopback-only: the URL comes from the port we found.
async fn evaluate_node(javascript: &str, port: u16) -> anyhow::Result<String> {
    let targets: serde_json::Value = serde_json::from_str(&http_get_json(port).await?)
        .map_err(|e| anyhow::anyhow!("inspector /json parse error: {e}"))?;
    let ws_url = node_target_ws_url(&targets)
        .ok_or_else(|| anyhow::anyhow!("no node target on inspector port {port}"))?;
    if !is_loopback_ws_url(&ws_url) {
        anyhow::bail!("inspector endpoint is not loopback: {ws_url}");
    }
    tokio::time::timeout(Duration::from_secs(10), async {
        let (mut socket, _) = tokio_tungstenite::connect_async(&ws_url)
            .await
            .map_err(|e| anyhow::anyhow!("WebSocket connect failed: {e}"))?;
        let request = serde_json::json!({
            "id": 1,
            "method": "Runtime.evaluate",
            "params": {
                "expression": javascript,
                "returnByValue": true,
                "awaitPromise": true
            }
        });
        socket.send(Message::Text(request.to_string())).await?;
        while let Some(message) = socket.next().await {
            let Message::Text(text) = message? else {
                continue;
            };
            let reply: serde_json::Value = serde_json::from_str(&text)?;
            if reply["id"] == 1 {
                return parse_cdp_result(&reply);
            }
        }
        anyhow::bail!("inspector closed before answering")
    })
    .await
    .map_err(|_| anyhow::anyhow!("inspector evaluate timed out after 10s"))?
}

/// Whether `port` serves a Node inspector (a `node` target).
async fn is_node_inspector(port: u16) -> bool {
    http_get_json(port)
        .await
        .ok()
        .and_then(|json| serde_json::from_str::<serde_json::Value>(&json).ok())
        .is_some_and(|targets| node_target_ws_url(&targets).is_some())
}

fn is_loopback_ws_url(url: &str) -> bool {
    let Some(rest) = url.strip_prefix("ws://") else {
        return false;
    };
    let authority = rest.split('/').next().unwrap_or("");
    let host = match authority.strip_prefix('[') {
        Some(bracketed) => bracketed.split(']').next().unwrap_or(""),
        None => authority.rsplit_once(':').map_or(authority, |(h, _)| h),
    };
    matches!(host, "127.0.0.1" | "::1" | "localhost")
}

/// The debugger WebSocket URL of the first `node` target in an inspector's
/// `/json` listing.
fn node_target_ws_url(targets: &serde_json::Value) -> Option<String> {
    targets
        .as_array()?
        .iter()
        .find(|t| t.get("type").and_then(|v| v.as_str()) == Some("node"))?
        .get("webSocketDebuggerUrl")?
        .as_str()
        .map(str::to_owned)
}

fn parse_cdp_result(reply: &serde_json::Value) -> anyhow::Result<String> {
    if let Some(err) = reply.get("error") {
        let msg = err
            .get("message")
            .and_then(|v| v.as_str())
            .unwrap_or("unknown error");
        anyhow::bail!("CDP error: {msg}");
    }
    let result = &reply["result"]["result"];
    if let Some(v) = result.get("value") {
        return Ok(match v {
            serde_json::Value::String(s) => s.clone(),
            serde_json::Value::Null => "null".to_owned(),
            other => other.to_string(),
        });
    }
    if let Some(desc) = result.get("description").and_then(|v| v.as_str()) {
        return Ok(desc.to_owned());
    }
    Ok("undefined".to_owned())
}

/// Return TCP listening ports for a process via `lsof`.
async fn listening_ports(pid: i32) -> Vec<u16> {
    let out = tokio::process::Command::new("lsof")
        .args([
            // `-a` ANDs the selection criteria together — without it, lsof
            // ORs `-p` with `-iTCP -sTCP:LISTEN`, returning every listening
            // port on the whole system in addition to this pid's fds.
            "-a",
            "-p",
            &pid.to_string(),
            "-iTCP",
            "-sTCP:LISTEN",
            "-Fn",
            "-P",
        ])
        .output()
        .await;

    let Ok(out) = out else { return vec![] };
    let text = String::from_utf8_lossy(&out.stdout);

    let mut ports = Vec::new();
    for line in text.lines() {
        // Lines starting with 'n' contain the address e.g. n*:9222 or n127.0.0.1:9222
        let trimmed = line.trim();
        if !trimmed.starts_with('n') {
            continue;
        }
        if let Some(colon_pos) = trimmed.rfind(':') {
            let port_str = &trimmed[colon_pos + 1..];
            if let Ok(p) = port_str.parse::<u16>() {
                ports.push(p);
            }
        }
    }
    ports
}

async fn http_get_json(port: u16) -> anyhow::Result<String> {
    // The whole round-trip is timeout-guarded as one unit, not just the
    // connect — see the read loop below for why a bare `read_to_end` isn't
    // safe here.
    tokio::time::timeout(Duration::from_secs(5), async {
        let mut stream = tokio::net::TcpStream::connect(format!("127.0.0.1:{port}"))
            .await
            .map_err(|e| anyhow::anyhow!("TCP connect error: {e}"))?;

        let req =
            format!("GET /json HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nConnection: close\r\n\r\n");
        stream.write_all(req.as_bytes()).await?;

        // The inspector's HTTP server ignores our `Connection: close` request
        // and keeps the socket open, replying with `Content-Length` instead
        // — so `read_to_end` (which waits for the peer to close, i.e. EOF)
        // hangs forever. Read incrementally until the header block is
        // complete, parse `Content-Length`, then read exactly that many
        // body bytes.
        let mut buf = Vec::new();
        let header_end = loop {
            let mut chunk = [0u8; 4096];
            let n = stream.read(&mut chunk).await?;
            if n == 0 {
                anyhow::bail!("connection closed before HTTP headers completed");
            }
            buf.extend_from_slice(&chunk[..n]);
            if let Some(pos) = buf.windows(4).position(|w| w == b"\r\n\r\n") {
                break pos + 4;
            }
        };

        let headers = String::from_utf8_lossy(&buf[..header_end]);
        let content_length: usize = headers
            .lines()
            .find_map(|l| {
                let (name, value) = l.split_once(':')?;
                name.trim()
                    .eq_ignore_ascii_case("content-length")
                    .then(|| value.trim().parse().unwrap_or(0))
            })
            .unwrap_or(0);

        let mut body = buf[header_end..].to_vec();
        while body.len() < content_length {
            let mut chunk = [0u8; 4096];
            let n = stream.read(&mut chunk).await?;
            if n == 0 {
                break;
            }
            body.extend_from_slice(&chunk[..n]);
        }
        if content_length > 0 && body.len() > content_length {
            body.truncate(content_length);
        }
        Ok(String::from_utf8_lossy(&body).to_string())
    })
    .await
    .map_err(|_| anyhow::anyhow!("HTTP request to inspector port {port} timed out after 5s"))?
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn node_target_is_picked_from_an_inspector_listing() {
        let listing = serde_json::json!([
            {"type": "page", "webSocketDebuggerUrl": "ws://127.0.0.1:9222/devtools/page/1"},
            {"type": "node", "webSocketDebuggerUrl": "ws://127.0.0.1:9229/abc"}
        ]);
        assert_eq!(
            node_target_ws_url(&listing).as_deref(),
            Some("ws://127.0.0.1:9229/abc")
        );
        let pages_only = serde_json::json!([{"type": "page", "webSocketDebuggerUrl": "ws://x"}]);
        assert!(node_target_ws_url(&pages_only).is_none());
    }

    #[test]
    fn only_loopback_inspector_sockets_are_dialed() {
        for ok in ["ws://127.0.0.1:9229/abc", "ws://[::1]:9229/abc", "ws://localhost/x"] {
            assert!(is_loopback_ws_url(ok), "{ok}");
        }
        for bad in ["ws://10.0.0.5:9229/abc", "wss://127.0.0.1/x", "http://127.0.0.1/x"] {
            assert!(!is_loopback_ws_url(bad), "{bad}");
        }
    }

    #[test]
    fn evaluate_results_unwrap_values_and_surface_errors() {
        let value = serde_json::json!({"id": 1, "result": {"result": {"value": "ok"}}});
        assert_eq!(parse_cdp_result(&value).unwrap(), "ok");
        let error = serde_json::json!({"id": 1, "error": {"message": "boom"}});
        assert!(parse_cdp_result(&error).unwrap_err().to_string().contains("boom"));
    }
}
