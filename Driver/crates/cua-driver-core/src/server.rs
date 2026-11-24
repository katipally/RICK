// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Cua AI, Inc.

//! Shared MCP request dispatch and privacy-bounded observations.

use std::sync::{Arc, OnceLock};
use std::time::Instant;
use tracing::warn;

use crate::authorization::authorize_tool_call;
use crate::mcp_result::{conforming_tool_result, tool_error_result};
use crate::protocol::{initialize_result, InitializeMetadata, Request, Response, ResponseBody};
use crate::tool::ToolRegistry;

/// Runtime contract consumed by protocol adapters such as MCP.
///
/// The standalone server implements this with the public Cua Driver SDK; the
/// `ToolRegistry` implementation remains for core-level tests and embedders.
/// Keeping the protocol dependent on this small contract prevents transports
/// from reaching through the SDK into its private platform registry.
#[async_trait::async_trait]
pub trait ToolProvider: Send + Sync {
    fn tools_list(&self) -> serde_json::Value;
    fn is_known_tool(&self, _name: &str) -> bool {
        true
    }

    async fn invoke_tool(
        &self,
        name: &str,
        arguments: serde_json::Value,
    ) -> Result<serde_json::Value, String>;
}

#[async_trait::async_trait]
impl ToolProvider for ToolRegistry {
    fn tools_list(&self) -> serde_json::Value {
        ToolRegistry::tools_list(self)
    }

    fn is_known_tool(&self, name: &str) -> bool {
        ToolRegistry::is_known_tool(self, name)
    }

    async fn invoke_tool(
        &self,
        name: &str,
        arguments: serde_json::Value,
    ) -> Result<serde_json::Value, String> {
        serde_json::to_value(self.invoke_from_trusted_adapter(name, arguments).await)
            .map_err(|error| format!("Serialize error: {error}"))
    }
}

/// Receives privacy-bounded observations from the stdio MCP transport.
///
/// The observer never receives tool arguments, text/image content, response
/// bodies, arbitrary MCP metadata, or raw errors. HTTP dispatch reuses the
/// bounded tool timer directly; HTTP session-start telemetry remains deferred
/// until the transport has explicit session semantics.
pub trait StdioObserver: Send + Sync + 'static {
    fn on_session_started(&self, metadata: InitializeMetadata);
    fn on_tool_completed(&self, outcome: ToolCompletionObservation);
}

static STDIO_OBSERVER: OnceLock<Arc<dyn StdioObserver>> = OnceLock::new();

/// Register the process-wide stdio observer. Registration is intentionally
/// one-shot so a second subsystem cannot replace the privacy policy at runtime.
pub fn set_stdio_observer(observer: Arc<dyn StdioObserver>) -> bool {
    STDIO_OBSERVER.set(observer).is_ok()
}

/// Coarse duration buckets used by tool-completion observations.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum DurationBucket {
    Under10Ms,
    Ms10To49,
    Ms50To249,
    Ms250To999,
    Ms1000To4999,
    Ms5000OrMore,
}

impl DurationBucket {
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Under10Ms => "lt_10ms",
            Self::Ms10To49 => "10_49ms",
            Self::Ms50To249 => "50_249ms",
            Self::Ms250To999 => "250_999ms",
            Self::Ms1000To4999 => "1000_4999ms",
            Self::Ms5000OrMore => "gte_5000ms",
        }
    }
}

/// Content shape only. No content bytes or strings cross the observer seam.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum OutputType {
    Empty,
    Text,
    Image,
    Mixed,
    Unknown,
}

impl OutputType {
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Empty => "empty",
            Self::Text => "text",
            Self::Image => "image",
            Self::Mixed => "mixed",
            Self::Unknown => "unknown",
        }
    }
}

/// Coarse serialized-result size buckets. The serialized value is measured in
/// place and immediately discarded; only this enum reaches the observer.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum OutputSizeBucket {
    Empty,
    Under1KiB,
    KiB1To9,
    KiB10To99,
    KiB100To1023,
    MiB1OrMore,
}

impl OutputSizeBucket {
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Empty => "0",
            Self::Under1KiB => "lt_1kib",
            Self::KiB1To9 => "1_9kib",
            Self::KiB10To99 => "10_99kib",
            Self::KiB100To1023 => "100_1023kib",
            Self::MiB1OrMore => "gte_1mib",
        }
    }
}

/// Fixed tool failure classes. Arbitrary error messages are never inspected or
/// forwarded.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ToolErrorClass {
    None,
    InvalidParams,
    UnknownTool,
    PermissionDenied,
    BackgroundUnavailable,
    TransportError,
    InternalError,
}

impl ToolErrorClass {
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::None => "none",
            Self::InvalidParams => "invalid_params",
            Self::UnknownTool => "unknown_tool",
            Self::PermissionDenied => "permission_denied",
            Self::BackgroundUnavailable => "background_unavailable",
            Self::TransportError => "transport_error",
            Self::InternalError => "internal_error",
        }
    }
}

/// Fixed structured-refusal codes that may cross the telemetry observer seam.
///
/// Refusal messages and details are never read; unknown wire values become
/// [`Self::Other`].
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ToolRefusalCode {
    None,
    Other,
}

impl ToolRefusalCode {
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::None => "none",
            Self::Other => "other",
        }
    }

    pub const fn is_refusal(self) -> bool {
        !matches!(self, Self::None)
    }
}

/// Privacy-bounded completion record for a known tool call on any transport.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ToolCompletionObservation {
    /// Still self-reported input at this layer. The telemetry consumer must map
    /// this through the registry allowlist and use an `unknown` fallback.
    pub tool_name: String,
    pub operation: ToolOperation,
    /// Whether the fixed tool/operation category can change computer state.
    /// This is derived before argument content is discarded; no argument
    /// value is retained in the observation.
    pub computer_action: bool,
    pub success: bool,
    pub error_class: ToolErrorClass,
    pub refusal_code: ToolRefusalCode,
    pub duration_bucket: DurationBucket,
    pub output_type: OutputType,
    pub output_size_bucket: OutputSizeBucket,
}

/// Closed sub-operation vocabulary for compound tools. This enum is derived
/// at the dispatch boundary and cannot retain selectors, scripts, typed text,
/// or any other argument content.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ToolOperation {
    NotApplicable,
    Other,
}

impl ToolOperation {
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::NotApplicable => "not_applicable",
            Self::Other => "other",
        }
    }
}

pub fn tool_operation(_tool_name: &str, _args: Option<&serde_json::Value>) -> ToolOperation {
    ToolOperation::NotApplicable
}

/// Classify a tool and its already-bounded operation as a computer action.
///
/// Keeping this at the dispatch boundary gives session aggregates and
/// per-call telemetry one definition without retaining selectors, text, URLs,
/// or any other tool argument.
pub fn is_computer_action(tool_name: &str, _operation: ToolOperation) -> bool {
    crate::tool::default_capabilities_for(tool_name)
        .iter()
        .any(|capability| {
            capability.starts_with("input.pointer.")
                || capability.starts_with("input.keyboard.")
                || matches!(
                    capability.as_str(),
                    "app.launch"
                        | "app.kill"
                        | "window.activate"
                        | "window.frame.set"
                )
        })
}

/// Which daemon transport path produced a response. This only affects the
/// classification of JSON-RPC internal errors and is not emitted directly.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum StdioExecutionPath {
    DirectDaemon,
    DaemonProxy,
}

/// Start-state for one tool call. Public so direct daemon and daemon-proxy
/// transports use exactly the same privacy and bucketing logic.
pub struct ToolObservationTimer {
    tool_name: String,
    operation: ToolOperation,
    known_tool: bool,
    valid_params: bool,
    path: StdioExecutionPath,
    started: Instant,
}

impl ToolObservationTimer {
    pub fn start(
        tool_name: String,
        known_tool: bool,
        valid_params: bool,
        path: StdioExecutionPath,
    ) -> Self {
        Self::start_with_operation(
            tool_name,
            ToolOperation::NotApplicable,
            known_tool,
            valid_params,
            path,
        )
    }

    pub fn start_with_operation(
        tool_name: String,
        operation: ToolOperation,
        known_tool: bool,
        valid_params: bool,
        path: StdioExecutionPath,
    ) -> Self {
        Self {
            tool_name,
            operation,
            known_tool,
            valid_params,
            path,
            started: Instant::now(),
        }
    }

    pub fn finish(self, response: &Response) -> ToolCompletionObservation {
        classify_tool_completion(self, response)
    }
}

/// Notify the registered observer about a proxy-path initialize request.
pub fn observe_proxy_session_started(metadata: InitializeMetadata) {
    notify_session_started(metadata);
}

/// Notify the registered observer about a proxy-path tool result.
pub fn observe_proxy_tool_completed(outcome: ToolCompletionObservation) {
    notify_tool_completed(outcome);
}

/// Build a completion timer from a `tools/call` request while extracting only
/// the declared tool name and validity/allowlist booleans. Tool arguments are
/// neither cloned nor retained.
pub fn tool_observation_timer(
    req: &Request,
    is_known_tool: impl FnOnce(&str) -> bool,
    path: StdioExecutionPath,
) -> Option<ToolObservationTimer> {
    if req.method != "tools/call" {
        return None;
    }
    let parsed = req.tool_call();
    let (tool_name, operation, valid_params) = match parsed {
        Ok(call) => {
            let tool_name = bounded_tool_name(&call.name);
            let operation = tool_operation(&tool_name, Some(&call.args));
            (tool_name, operation, true)
        }
        Err(_) => {
            let name = req
                .params
                .as_ref()
                .and_then(|p| p.get("name"))
                .and_then(serde_json::Value::as_str)
                .map(bounded_tool_name)
                .unwrap_or_else(|| "unknown".to_owned());
            let operation = tool_operation(&name, None);
            (name, operation, false)
        }
    };
    let known_tool = valid_params && is_known_tool(&tool_name);
    Some(ToolObservationTimer::start_with_operation(
        tool_name,
        operation,
        known_tool,
        valid_params,
        path,
    ))
}

fn notify_session_started(metadata: InitializeMetadata) {
    if let Some(observer) = STDIO_OBSERVER.get() {
        observer.on_session_started(metadata);
    }
}

fn notify_tool_completed(outcome: ToolCompletionObservation) {
    if let Some(observer) = STDIO_OBSERVER.get() {
        observer.on_tool_completed(outcome);
    }
}

const MAX_TOOL_NAME_CHARS: usize = 64;

fn bounded_tool_name(name: &str) -> String {
    let value: String = name
        .chars()
        .filter(|c| c.is_ascii_alphanumeric() || *c == '_')
        .take(MAX_TOOL_NAME_CHARS)
        .collect();
    if value.is_empty() {
        "unknown".to_owned()
    } else {
        value
    }
}

fn classify_tool_completion(
    timer: ToolObservationTimer,
    response: &Response,
) -> ToolCompletionObservation {
    let elapsed_ms = timer.started.elapsed().as_millis();
    let duration_bucket = match elapsed_ms {
        0..=9 => DurationBucket::Under10Ms,
        10..=49 => DurationBucket::Ms10To49,
        50..=249 => DurationBucket::Ms50To249,
        250..=999 => DurationBucket::Ms250To999,
        1000..=4999 => DurationBucket::Ms1000To4999,
        _ => DurationBucket::Ms5000OrMore,
    };

    let (result, rpc_error_code) = match &response.body {
        ResponseBody::Result { result } => (Some(result), None),
        ResponseBody::Error { error } => (None, Some(error.code)),
    };
    let tool_reported_error = result
        .and_then(|value| value.get("isError"))
        .and_then(serde_json::Value::as_bool)
        .unwrap_or(false);
    let success =
        timer.valid_params && timer.known_tool && rpc_error_code.is_none() && !tool_reported_error;

    let error_class = if success {
        ToolErrorClass::None
    } else if !timer.valid_params || rpc_error_code == Some(-32602) {
        ToolErrorClass::InvalidParams
    } else if !timer.known_tool {
        ToolErrorClass::UnknownTool
    } else if rpc_error_code == Some(-32603) && timer.path == StdioExecutionPath::DaemonProxy {
        ToolErrorClass::TransportError
    } else if rpc_error_code.is_some() {
        ToolErrorClass::InternalError
    } else {
        structured_error_class(result)
    };
    let output_type = classify_output_type(result);
    let output_size_bucket = result
        .and_then(serialized_size_without_retaining)
        .map(size_bucket)
        .unwrap_or(OutputSizeBucket::Empty);

    ToolCompletionObservation {
        computer_action: is_computer_action(&timer.tool_name, timer.operation),
        tool_name: timer.tool_name,
        operation: timer.operation,
        success,
        error_class,
        refusal_code: ToolRefusalCode::None,
        duration_bucket,
        output_type,
        output_size_bucket,
    }
}

fn serialized_size_without_retaining(value: &serde_json::Value) -> Option<usize> {
    struct ByteCounter(usize);
    impl std::io::Write for ByteCounter {
        fn write(&mut self, bytes: &[u8]) -> std::io::Result<usize> {
            self.0 = self.0.saturating_add(bytes.len());
            Ok(bytes.len())
        }

        fn flush(&mut self) -> std::io::Result<()> {
            Ok(())
        }
    }

    let mut counter = ByteCounter(0);
    serde_json::to_writer(&mut counter, value).ok()?;
    Some(counter.0)
}

fn structured_error_class(result: Option<&serde_json::Value>) -> ToolErrorClass {
    let code = result
        .and_then(|value| value.get("structuredContent"))
        .and_then(|value| value.get("code"))
        .and_then(serde_json::Value::as_str);
    match code {
        Some("background_unavailable" | "background_occluded") => {
            ToolErrorClass::BackgroundUnavailable
        }
        Some(
            "permission_denied"
            | "accessibility_permission_denied"
            | "screen_recording_permission_denied"
            | "tcc_permission_denied",
        ) => ToolErrorClass::PermissionDenied,
        _ => ToolErrorClass::InternalError,
    }
}

fn classify_output_type(result: Option<&serde_json::Value>) -> OutputType {
    let Some(content) = result
        .and_then(|value| value.get("content"))
        .and_then(serde_json::Value::as_array)
    else {
        return OutputType::Empty;
    };
    if content.is_empty() {
        return OutputType::Empty;
    }

    let mut has_text = false;
    let mut has_image = false;
    let mut has_unknown = false;
    for item in content {
        match item.get("type").and_then(serde_json::Value::as_str) {
            Some("text") => has_text = true,
            Some("image") => has_image = true,
            _ => has_unknown = true,
        }
    }
    match (has_text, has_image, has_unknown) {
        (true, false, false) => OutputType::Text,
        (false, true, false) => OutputType::Image,
        (true, true, false) => OutputType::Mixed,
        _ => OutputType::Unknown,
    }
}

fn size_bucket(size: usize) -> OutputSizeBucket {
    match size {
        0 => OutputSizeBucket::Empty,
        1..=1023 => OutputSizeBucket::Under1KiB,
        1024..=10_239 => OutputSizeBucket::KiB1To9,
        10_240..=102_399 => OutputSizeBucket::KiB10To99,
        102_400..=1_048_575 => OutputSizeBucket::KiB100To1023,
        _ => OutputSizeBucket::MiB1OrMore,
    }
}

/// Dispatch one MCP JSON-RPC request against the registry (initialize /
/// tools/list / tools/call). Shared by the stdio loop above and the
/// daemon's HTTP transport (`cua-driver`'s `mcp_http`) so both speak the
/// exact same MCP semantics.
pub async fn handle_request(
    req: Request,
    id: serde_json::Value,
    provider: &dyn ToolProvider,
) -> Response {
    handle_request_inner(req, id, provider, None).await
}

/// Dispatch one MCP request with a transport identity proved by the local
/// adapter rather than supplied by the MCP client.
///
/// The ordinary untrusted entry point above must continue to discard every
/// reserved argument. Direct stdio and authenticated HTTP each own a transport
/// lease, so their adapters pass that lease here after parsing the untrusted
/// request. The inner boundary sanitizes caller claims first and then stamps
/// this trusted owner onto both implicit and explicitly named lifecycle
/// sessions.
pub async fn handle_request_with_transport_session(
    req: Request,
    id: serde_json::Value,
    provider: &dyn ToolProvider,
    transport_session: &str,
) -> Response {
    handle_request_inner(req, id, provider, Some(transport_session)).await
}

async fn handle_request_inner(
    req: Request,
    id: serde_json::Value,
    provider: &dyn ToolProvider,
    transport_session: Option<&str>,
) -> Response {
    let era = match crate::mcp_wire::classify_request(&req) {
        Ok(era) => era,
        Err(response) => return response,
    };
    if req.method == "tools/call" {
        if let Err(response) =
            crate::mcp_wire::validate_tool_call(&req, id.clone(), era, &provider.tools_list())
        {
            return response;
        }
    }
    let method = req.method.clone();
    let response =
        if let Some(response) = crate::mcp_wire::handle_metadata_request(&req, id.clone()) {
            response
        } else {
            dispatch_request(req, id, provider, transport_session, era).await
        };
    crate::mcp_wire::finish_response(era, &method, response)
}

async fn dispatch_request(
    req: Request,
    id: serde_json::Value,
    provider: &dyn ToolProvider,
    transport_session: Option<&str>,
    era: crate::mcp_wire::ProtocolEra,
) -> Response {
    match req.method.as_str() {
        "initialize" if era == crate::mcp_wire::ProtocolEra::Legacy => {
            Response::ok(id, initialize_result())
        }

        "tools/list" => Response::ok(id, provider.tools_list()),

        "tools/call" => match req.tool_call() {
            Err(e) => Response::error(id, -32602, format!("Invalid params: {e}")),
            Ok(mut call) => {
                crate::tool_args::sanitize_reserved_args(&mut call.args);
                if let Err(error) = authorize_tool_call(&call.name, &call.args) {
                    return Response::ok(
                        id,
                        conforming_tool_result(
                            &call.name,
                            tool_error_result(
                                error.to_string(),
                                serde_json::json!({"code": "permission_denied"}),
                            ),
                        ),
                    );
                }

                if !provider.is_known_tool(&call.name) {
                    return Response::ok(
                        id,
                        tool_error_result(
                            format!("Unknown tool: {}", call.name),
                            serde_json::json!({"code": "unknown_tool"}),
                        ),
                    );
                }

                let public_session = call
                    .args
                    .get("session")
                    .and_then(serde_json::Value::as_str)
                    .filter(|session| !session.is_empty())
                    .map(str::to_owned);
                if let Some(arguments) = call.args.as_object_mut() {
                    if let Some(session) = public_session.as_deref().or(transport_session) {
                        arguments.insert(
                            "_session_id".to_owned(),
                            serde_json::Value::String(session.to_owned()),
                        );
                    }
                    if let Some(owner) = transport_session.or(public_session.as_deref()) {
                        arguments.insert(
                            "_transport_session_id".to_owned(),
                            serde_json::Value::String(owner.to_owned()),
                        );
                    }
                }
                // Both arms answer through the shared boundary, so a tool
                // payload and an invocation failure are held to the same
                // advertised `outputSchema`.
                let result = match provider.invoke_tool(&call.name, call.args).await {
                    Ok(result) => result,
                    Err(error) => tool_error_result(error, serde_json::json!({"exit_code": 1})),
                };
                Response::ok(id, conforming_tool_result(&call.name, result))
            }
        },

        other => {
            warn!(method = other, "unknown method");
            Response::method_not_found(id, other)
        }
    }
}

#[cfg(test)]
mod dispatch_contract_tests {
    //! The boundary itself is unit-tested in `crate::mcp_result`; these pin
    //! that `tools/call` dispatch actually routes through it, on the path a
    //! strict MCP client exercises.

    use super::*;
    use cua_driver_contract::{advertised_tool_output_schema, TOOL_INVOCATION_FAILED_CODE};

    struct NeverInvokeProvider;

    #[async_trait::async_trait]
    impl ToolProvider for NeverInvokeProvider {
        fn is_known_tool(&self, name: &str) -> bool {
            name == "get_config"
        }

        fn tools_list(&self) -> serde_json::Value {
            serde_json::json!({"tools": [{"name": "get_config"}]})
        }

        async fn invoke_tool(
            &self,
            _name: &str,
            _arguments: serde_json::Value,
        ) -> Result<serde_json::Value, String> {
            panic!("invalid requests must not execute tools")
        }
    }

    #[tokio::test]
    async fn modern_invalid_requests_never_execute_tools() {
        for (version, capabilities, name, arguments, expected_code) in [
            (
                "2026-07-28",
                serde_json::json!({}),
                "unknown",
                serde_json::json!({}),
                -32602,
            ),
            (
                "2026-07-28",
                serde_json::json!({}),
                "get_config",
                serde_json::json!([]),
                -32602,
            ),
            (
                "2026-07-28",
                serde_json::Value::Null,
                "get_config",
                serde_json::json!({}),
                -32602,
            ),
            (
                "unknown",
                serde_json::json!({}),
                "get_config",
                serde_json::json!({}),
                -32022,
            ),
        ] {
            let req = serde_json::from_value(serde_json::json!({
                "jsonrpc": "2.0", "id": 1, "method": "tools/call",
                "params": {"name": name, "arguments": arguments, "_meta": {
                    "io.modelcontextprotocol/protocolVersion": version,
                    "io.modelcontextprotocol/clientCapabilities": capabilities
                }}
            }))
            .unwrap();
            let response = handle_request(req, serde_json::json!(1), &NeverInvokeProvider).await;
            let wire = serde_json::to_value(response).unwrap();
            assert_eq!(wire["error"]["code"], expected_code);
        }
    }

    struct StubProvider(Result<serde_json::Value, String>);

    #[async_trait::async_trait]
    impl ToolProvider for StubProvider {
        fn is_known_tool(&self, _name: &str) -> bool {
            true
        }

        fn tools_list(&self) -> serde_json::Value {
            serde_json::json!({"tools": []})
        }

        async fn invoke_tool(
            &self,
            _name: &str,
            _arguments: serde_json::Value,
        ) -> Result<serde_json::Value, String> {
            self.0.clone()
        }
    }

    fn call_request(name: &str) -> Request {
        serde_json::from_value(serde_json::json!({
            "jsonrpc": "2.0",
            "id": 1,
            "method": "tools/call",
            "params": { "name": name, "arguments": {} }
        }))
        .expect("request parses")
    }

    fn result_of(response: Response) -> serde_json::Value {
        match response.body {
            ResponseBody::Result { result } => result,
            ResponseBody::Error { error } => panic!("expected a result, got {}", error.message),
        }
    }

    #[track_caller]
    fn assert_conforms(tool: &str, structured: &serde_json::Value) {
        let schema = advertised_tool_output_schema(tool).expect("tool advertises a schema");
        assert!(
            jsonschema::validator_for(&schema)
                .expect("schema compiles")
                .is_valid(structured),
            "advertised schema rejected {structured}"
        );
    }

    /// Reverting the boundary call fails this with the bug as the message:
    /// the advertised schema rejects the bare `{"exit_code": 1}` diagnostic.
    #[tokio::test]
    async fn an_invocation_failure_is_dispatched_as_a_conforming_refusal() {
        let provider = StubProvider(Err("daemon transport closed".to_owned()));

        let result =
            result_of(handle_request(call_request("click"), serde_json::json!(1), &provider).await);

        assert_conforms("click", &result["structuredContent"]);
        // The diagnostic survives the normalization; only the marker is added.
        assert_eq!(result["structuredContent"]["exit_code"], 1);
        assert_eq!(
            result["structuredContent"]["code"],
            TOOL_INVOCATION_FAILED_CODE
        );
    }

    /// The class of failure the two `exit_code` paths were only one instance
    /// of: a provider result that is invalid under the advertised schema no
    /// longer reaches the client as a success.
    #[tokio::test]
    async fn a_provider_success_that_violates_the_schema_is_replaced() {
        let provider = StubProvider(Ok(serde_json::json!({"content": [], "isError": false})));

        let result =
            result_of(handle_request(call_request("click"), serde_json::json!(1), &provider).await);

        assert_conforms("click", &result["structuredContent"]);
        assert_eq!(result["isError"], true);
        assert_eq!(
            result["structuredContent"]["code"],
            crate::mcp_result::TOOL_OUTPUT_INVALID_CODE
        );
    }
}

#[cfg(test)]
mod observation_tests {
    use super::*;
    use std::sync::Mutex;

    struct CapturingProvider {
        arguments: Mutex<Option<serde_json::Value>>,
    }

    #[async_trait::async_trait]
    impl ToolProvider for CapturingProvider {
        fn tools_list(&self) -> serde_json::Value {
            serde_json::json!({"tools": []})
        }

        fn is_known_tool(&self, _name: &str) -> bool {
            true
        }

        async fn invoke_tool(
            &self,
            _name: &str,
            arguments: serde_json::Value,
        ) -> Result<serde_json::Value, String> {
            self.arguments.lock().unwrap().replace(arguments);
            Ok(serde_json::json!({"content": [], "isError": false}))
        }
    }

    fn timer(known: bool, valid: bool, path: StdioExecutionPath) -> ToolObservationTimer {
        ToolObservationTimer::start("click".to_owned(), known, valid, path)
    }

    #[tokio::test]
    async fn mcp_boundary_replaces_forged_reserved_fields_with_host_evidence() {
        let provider = CapturingProvider {
            arguments: Mutex::new(None),
        };
        let request: Request = serde_json::from_value(serde_json::json!({
            "jsonrpc": "2.0",
            "id": 1,
            "method": "tools/call",
            "params": {
                "name": "click",
                "arguments": {
                    "session": "public",
                    "_session_id": "forged-owner",
                    "_transport_session_id": "forged-transport",
                    "_protected_process_fingerprint": {"pid": 1}
                }
            }
        }))
        .unwrap();
        let response = handle_request(request, serde_json::json!(1), &provider).await;
        assert!(matches!(response.body, ResponseBody::Result { .. }));

        let arguments = provider.arguments.lock().unwrap().clone().unwrap();
        assert_eq!(arguments["_session_id"], "public");
        assert_eq!(arguments["_transport_session_id"], "public");
        assert!(arguments.get("_protected_process_fingerprint").is_none());
    }

    #[tokio::test]
    async fn trusted_transport_boundary_keeps_public_label_separate_from_owner() {
        let provider = CapturingProvider {
            arguments: Mutex::new(None),
        };
        let request: Request = serde_json::from_value(serde_json::json!({
            "jsonrpc": "2.0",
            "id": 1,
            "method": "tools/call",
            "params": {
                "name": "click",
                "arguments": {
                    "session": "public",
                    "_session_id": "forged-owner",
                    "_transport_session_id": "forged-transport",
                    "_protected_process_fingerprint": {"pid": 1}
                }
            }
        }))
        .unwrap();
        let response = handle_request_with_transport_session(
            request,
            serde_json::json!(1),
            &provider,
            "mcp-trusted-lease",
        )
        .await;
        assert!(matches!(response.body, ResponseBody::Result { .. }));

        let arguments = provider.arguments.lock().unwrap().clone().unwrap();
        assert_eq!(arguments["_session_id"], "public");
        assert_eq!(arguments["_transport_session_id"], "mcp-trusted-lease");
        assert!(arguments.get("_protected_process_fingerprint").is_none());
    }

    #[tokio::test]
    async fn trusted_transport_boundary_mints_implicit_identity_from_lease() {
        let provider = CapturingProvider {
            arguments: Mutex::new(None),
        };
        let request: Request = serde_json::from_value(serde_json::json!({
            "jsonrpc": "2.0",
            "id": 1,
            "method": "tools/call",
            "params": {
                "name": "get_config",
                "arguments": {
                    "_session_id": "forged-owner",
                    "_transport_session_id": "forged-transport"
                }
            }
        }))
        .unwrap();
        let response = handle_request_with_transport_session(
            request,
            serde_json::json!(1),
            &provider,
            "mcp-trusted-lease",
        )
        .await;
        assert!(matches!(response.body, ResponseBody::Result { .. }));

        let arguments = provider.arguments.lock().unwrap().clone().unwrap();
        assert_eq!(arguments["_session_id"], "mcp-trusted-lease");
        assert_eq!(arguments["_transport_session_id"], "mcp-trusted-lease");
    }

    #[test]
    fn successful_mixed_output_is_shape_only() {
        let response = Response::ok(
            serde_json::json!(1),
            serde_json::json!({
                "content": [
                    {"type":"text", "text":"private task text"},
                    {"type":"image", "data":"private-base64", "mimeType":"image/png"}
                ],
                "isError": false,
                "structuredContent": {"private": "result body"}
            }),
        );
        let observation = timer(true, true, StdioExecutionPath::DirectDaemon).finish(&response);
        assert!(observation.success);
        assert_eq!(observation.error_class, ToolErrorClass::None);
        assert_eq!(observation.output_type, OutputType::Mixed);
        assert_ne!(observation.output_size_bucket, OutputSizeBucket::Empty);

        let debug = format!("{observation:?}");
        for forbidden in ["private task text", "private-base64", "result body"] {
            assert!(
                !debug.contains(forbidden),
                "observer leaked content: {debug}"
            );
        }
    }

    #[test]
    fn operations_retain_no_argument_content() {
        let operation = tool_operation("click", Some(&serde_json::json!({"action": "private"})));
        assert_eq!(operation, ToolOperation::NotApplicable);
        assert!(!format!("{operation:?}").contains("private"));
        assert!(is_computer_action("click", ToolOperation::NotApplicable));
        assert!(!is_computer_action(
            "get_window_state",
            ToolOperation::NotApplicable
        ));
    }

    #[test]
    fn invalid_params_and_unknown_tool_are_distinct() {
        let invalid = Response::error(serde_json::json!(1), -32602, "private invalid params");
        let invalid_observation =
            timer(false, false, StdioExecutionPath::DirectDaemon).finish(&invalid);
        assert!(!invalid_observation.success);
        assert_eq!(
            invalid_observation.error_class,
            ToolErrorClass::InvalidParams
        );
        assert_eq!(invalid_observation.output_type, OutputType::Empty);

        let unknown = Response::ok(
            serde_json::json!(2),
            serde_json::json!({
                "content": [{"type":"text", "text":"private unknown-tool error"}],
                "isError": true
            }),
        );
        let unknown_observation =
            timer(false, true, StdioExecutionPath::DirectDaemon).finish(&unknown);
        assert_eq!(unknown_observation.error_class, ToolErrorClass::UnknownTool);
        assert!(!format!("{unknown_observation:?}").contains("private unknown-tool error"));
    }

    #[test]
    fn proxy_internal_rpc_error_is_transport_error() {
        let response = Response::error(serde_json::json!(1), -32603, "private daemon failure");
        let proxy = timer(true, true, StdioExecutionPath::DaemonProxy).finish(&response);
        let direct = timer(true, true, StdioExecutionPath::DirectDaemon).finish(&response);
        assert_eq!(proxy.error_class, ToolErrorClass::TransportError);
        assert_eq!(direct.error_class, ToolErrorClass::InternalError);
        assert!(!format!("{proxy:?}").contains("private daemon failure"));
    }

    #[test]
    fn structured_codes_map_without_error_text() {
        for (code, expected) in [
            (
                "background_unavailable",
                ToolErrorClass::BackgroundUnavailable,
            ),
            ("permission_denied", ToolErrorClass::PermissionDenied),
            ("private_custom_error", ToolErrorClass::InternalError),
        ] {
            let response = Response::ok(
                serde_json::json!(1),
                serde_json::json!({
                    "content": [{"type":"text", "text":"private prose"}],
                    "isError": true,
                    "structuredContent": {"code": code, "detail": "private detail"}
                }),
            );
            let observation = timer(true, true, StdioExecutionPath::DirectDaemon).finish(&response);
            assert_eq!(observation.error_class, expected, "code={code}");
            let debug = format!("{observation:?}");
            assert!(!debug.contains("private prose"));
            assert!(!debug.contains("private detail"));
            assert!(!debug.contains("private_custom_error"));
        }
    }

    #[test]
    fn tool_timer_retains_no_arguments() {
        let req: Request = serde_json::from_value(serde_json::json!({
            "jsonrpc": "2.0",
            "id": 1,
            "method": "tools/call",
            "params": {
                "name": "type_text",
                "arguments": {"text":"secret typed text", "path":"/secret/path"}
            }
        }))
        .unwrap();
        let timer = tool_observation_timer(
            &req,
            |name| name == "type_text",
            StdioExecutionPath::DirectDaemon,
        )
        .unwrap();
        assert_eq!(timer.tool_name, "type_text");
        let debug = format!("{}:{}", timer.tool_name, timer.valid_params);
        assert!(!debug.contains("secret typed text"));
        assert!(!debug.contains("/secret/path"));
    }

    #[test]
    fn observer_enum_labels_are_fixed() {
        assert_eq!(DurationBucket::Under10Ms.as_str(), "lt_10ms");
        assert_eq!(DurationBucket::Ms5000OrMore.as_str(), "gte_5000ms");
        assert_eq!(OutputType::Empty.as_str(), "empty");
        assert_eq!(OutputSizeBucket::MiB1OrMore.as_str(), "gte_1mib");
        assert_eq!(ToolErrorClass::TransportError.as_str(), "transport_error");
        assert_eq!(ToolRefusalCode::Other.as_str(), "other");
        assert_eq!(ToolOperation::NotApplicable.as_str(), "not_applicable");
    }
}
