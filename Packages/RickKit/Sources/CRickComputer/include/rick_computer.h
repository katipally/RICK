/* SPDX-License-Identifier: MIT */

#ifndef RICK_COMPUTER_H
#define RICK_COMPUTER_H

/*
 * The computer-use driver linked into Rick's own process (librick_computer.a).
 * Mirrors crates/rick-computer/src/lib.rs.
 *
 * Every function returns a status code (RICK_STATUS_OK is 0) and never throws.
 * Results arrive in the completion callback on a driver thread. The result
 * buffer holds the JSON an MCP `tools/call` returns (`content[]`, optional
 * `isError`, `structuredContent`). Free both buffers with
 * rick_computer_buffer_free, and release every operation token.
 */

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef enum RickStatus {
  RICK_STATUS_OK = 0,
  RICK_STATUS_INVALID_ARGUMENT = 1,
  RICK_STATUS_NULL_POINTER = 2,
  /* Not started, or the driver failed to start (see the log file). */
  RICK_STATUS_RUNTIME_UNAVAILABLE = 3,
  /* Stopped. The driver is single-use per process. */
  RICK_STATUS_SHUTDOWN = 4,
  RICK_STATUS_CANCELLED = 5,
  RICK_STATUS_INTERNAL = 6,
  RICK_STATUS_PANIC = 7,
  RICK_STATUS_RUNTIME_CONFLICT = 8,
  /* Called off the main thread. */
  RICK_STATUS_WRONG_THREAD = 9,
  /* No agent cursor to show: it is off, or the session has no display. */
  RICK_STATUS_NO_OVERLAY = 10,
} RickStatus;

/*
 * kCGEventSourceUserData (CGEventField 42) on every CGEvent the driver posts:
 * ASCII "RICK". A listen-only event tap compares the field with this value to
 * tell the driver's input from the user's. Mirrors
 * platform-macos input::SYNTHETIC_EVENT_USER_DATA.
 */
#define RICK_SYNTHETIC_EVENT_USER_DATA 0x5249434BLL

/* Caller-owned bytes (UTF-8 JSON, or an error message). Not NUL-terminated. */
typedef struct RickBuffer {
  uint8_t *data;
  size_t len;
  size_t cap;
} RickBuffer;

/* One asynchronous call. Cancel while in flight, release after completion. */
typedef struct RickOperation RickOperation;

/* Called exactly once. `status` is a RickStatus. On RICK_STATUS_OK `result`
 * holds the JSON and `error` is empty; otherwise the reverse. */
typedef void (*RickCompletion)(void *context, int32_t status, RickBuffer result,
                               RickBuffer error);

/*
 * Start the driver. Idempotent while running. `options_json` is a
 * NUL-terminated UTF-8 JSON object:
 *   {
 *     "host_bundle_id": "<the host app's CFBundleIdentifier>",   required
 *     "state_dir": "/absolute/path",                             required
 *     "log_path": "/absolute/path/computer.log",   default <state_dir>/computer.log
 *     "cursor": {
 *       "enabled": false,
 *       "theme_id": "<installed theme id>",
 *       "reduced_motion": "auto" | "on" | "off",
 *       "fill": [r, g, b]      sRGB 0-255, the host's cursor color; default near-black
 *     }
 *   }
 * Unknown keys are rejected. After rick_computer_stop it returns
 * RICK_STATUS_SHUTDOWN.
 */
int32_t rick_computer_start(const char *options_json);

/*
 * Run tool `name` with `args_json` (a NUL-terminated JSON object; NULL means
 * "{}"). On RICK_STATUS_OK the completion fires once and `*out_op` receives
 * the token. On any other status neither happens.
 */
int32_t rick_computer_call(const char *name, const char *args_json,
                           RickCompletion completion, void *context,
                           RickOperation **out_op);

/* Ask an in-flight call to stop; its completion still fires (CANCELLED). */
void rick_computer_cancel(RickOperation *op);

/* Free a token after its completion fired. */
void rick_computer_release(RickOperation *op);

/* Stop taking calls, drain admitted ones. The completion's result is "null". */
int32_t rick_computer_stop(RickCompletion completion, void *context,
                           RickOperation **out_op);

/* Free a result or error buffer. Freeing an empty buffer is harmless. */
void rick_computer_buffer_free(RickBuffer *buffer);

/*
 * Agent cursor in Rick's own NSApplication. Main thread only, after NSApp
 * exists and the driver started with "cursor.enabled". Attaching adds
 * borderless click-through windows and a render thread; the host keeps its
 * activation policy and event loop.
 *   RICK_STATUS_WRONG_THREAD      not the main thread
 *   RICK_STATUS_RUNTIME_UNAVAILABLE  the driver is not started
 *   RICK_STATUS_SHUTDOWN          the driver stopped
 *   RICK_STATUS_NO_OVERLAY        the cursor is off, or no display session
 *   RICK_STATUS_RUNTIME_CONFLICT  already attached
 * Detaching waits up to a second for the render thread (RICK_STATUS_INTERNAL if
 * it does not exit) and succeeds when nothing is attached.
 */
int32_t rick_computer_attach_overlay(void);
int32_t rick_computer_detach_overlay(void);

#ifdef __cplusplus
}
#endif

#endif /* RICK_COMPUTER_H */
