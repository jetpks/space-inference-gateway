# Reference: HTTP API

Exact request/response contracts. Base URL in production:
`https://studio.slush.systems` (TLS fronted → gateway on `127.0.0.1:9292`); local
dev: `http://localhost:3001`. All bodies are JSON. **No authentication** — any
bearer token or API key sent is ignored; the VLAN plus TLS is the boundary.

| Method | Path | Purpose |
|---|---|---|
| POST | `/v1/chat/completions` | OpenAI chat-completion generation (stream + non-stream) |
| GET  | `/v1/models` | list registry aliases |
| POST | `/v1/load` | explicitly load/swap to an alias |
| POST | `/v1/unload` | stop the running engine child |
| GET  | `/v1/load-progress` | readiness of the active child |
| GET  | `/metrics` | Prometheus exposition ([metrics reference](metrics.md)) |

Anything else — including the former `/v1/messages` — is `404` with an
OpenAI-shaped error body. The gateway serves the OpenAI wire only.

## Model resolution

Every generation request resolves its `model` field against the registry.
Resolution is **strict** (since 2026-09-01):

- **Known alias** → lazy auto-swap: if it isn't the active model, the gateway
  stops the current child and starts that one before serving (see the
  concurrency rules below).
- **Unknown** → `404`, `invalid_request_error`, `param: "model"`,
  `code: "model_not_found"`. The alias is never substituted.
- **Absent or blank** → `400`, `invalid_request_error`, `param: "model"`.
- The response's `model` field echoes the request's alias, which is always
  a registered one on a 2xx.

`POST /v1/load` rejects unknown aliases with `422`.

### Why this is strict

This used to fall back: an unknown or absent alias was served by whatever was
running, on the argument that "real clients send their own model names which
won't match your aliases." That turned out to be both a measurement hazard
and a false premise.

The hazard: a request naming an unregistered alias got a **200 and a coherent
completion from a different model**, with nothing in the response saying so.
The echoed `model`, the registry entry consulted for rewrites, and the
weights that actually answered could all disagree at once. Measured
2026-09-01: an eval sweep for an alias the running gateway predated wrote 19
records answered by a different checkpoint before it was caught in the
engine log.

The premise: clients are expected to pin every tier — foreground, background
classifiers, subagents — to one registered alias, precisely so a background
call cannot land on a different alias and thrash the single-flight supervisor.
Strictness *defends* that invariant: an unmapped tier fails loudly instead of
silently swapping the child.

## POST /v1/chat/completions

Standard OpenAI chat-completion request. Before forwarding, the gateway
rewrites it (the full list is in the
[configuration reference](configuration.md#request-rewrites-the-gateway-applies));
the ones a client will notice:

- **`mlx` / `mlx-vlm` only:** the `model` field is replaced with the entry's
  HF repo id (both validate the field and try to fetch unknown names from
  HF). `optiq` and `tensorfold` receive the alias as sent.
- `max_completion_tokens` is folded into `max_tokens` when the latter is
  absent (an explicit `max_tokens` always wins).
- `developer`-role messages are normalized to `system`.
- `reasoning_effort` outside the alias's `reasoning_effort_values` is coerced
  to the alias's declared fallback.
- A random `seed` is injected when the client sent none.

**Non-stream response** — a conformant `chat.completion` object, validated
against a strict `dry-schema`. `choices[].message` carries `role`, `content`
(`null` when the model emitted only reasoning), `refusal`, plus
`reasoning_content` when reasoning was separated and `tool_calls` when
present. `usage` is exactly `prompt_tokens` / `completion_tokens` /
`total_tokens`, plus the upstream's `prompt_tokens_details` verbatim when it
sent one (mlx-vlm's `cached_tokens`). A top-level `tensorfold` object, when a
TensorFold upstream sends one, is forwarded verbatim as engine runtime
metadata. Other engine extras are stripped.

**Streaming** (`"stream": true`) — `text/event-stream` of
`chat.completion.chunk` objects; reasoning arrives as `reasoning_content`
deltas, text as `content` deltas, `tool_calls` deltas pass through verbatim,
then a `finish_reason` chunk, an optional terminal `choices: []` chunk
carrying `usage` (when the client asked for `stream_options.include_usage`
and the upstream sent it), and `data: [DONE]`. All chunks share the
upstream's first chunk id.

## GET /v1/models

```json
{ "object": "list",
  "data": [ { "id": "qwen3.8-27b-mxfp8-concurrent1", "object": "model", "created": 0, "owned_by": "local" }, … ] }
```

One entry per registry alias, active or not — in registry order.

## POST /v1/load

Body: `{"model": "<alias>"}` (`model_path` accepted as a legacy synonym).
Swaps to the alias — stop current child (verified, port confirmed released),
spawn, block until its `/health` readiness poll passes (up to the model's
readiness budget: 120 s default, per-model `readiness_timeout`) — and
returns:

```json
{ "status": "loaded", "model_path": "mlx-community/Qwen3.8-27B-mxfp8" }
```

`model_path` is the entry's HF repo id. Unknown alias → 422; swap refused
while a generation is in flight (or a waiter is queued) → 409; readiness
timeout → 504.

A load that fails leaves nothing running: the child is stopped, the active
alias cleared, and the next request lazy-loads again.

## POST /v1/unload

Body optional (a `model_path` is accepted and echoed). Stops the child:

```json
{ "status": "unloaded", "model_path": "…" }
```

Unload is never refused for busyness — the in-flight generations and queued
waiters die with the child and their bookkeeping is cleared.

## GET /v1/load-progress

Synthesized from supervisor state (the engines expose no byte-level load
progress; byte counts are placeholders):

```json
{ "phase": "ready", "bytes_loaded": 0, "bytes_total": 0, "fraction": 1.0 }
{ "phase": null,    "bytes_loaded": 0, "bytes_total": 0, "fraction": 0.0 }
```

## Concurrency and streaming semantics

- **Swap decisions are single-flight and never cancel work**: the active/busy
  check, the swap, and the generation reservation happen atomically behind
  one gate, so concurrent requests for the same alias coalesce onto a single
  transition, and a swap requested while any generation is in flight (or
  any waiter is queued) is refused with 409. The in-flight count is held
  for the *entire* stream lifetime — from stream open to the client closing
  the response body.
- **`max_streams`** caps an alias's in-flight generations (default 1,
  streaming and buffered alike). A request beyond the cap is **refused
  promptly** with `429 at_capacity` — unless the alias declares a
  `wait_depth`, in which case a *streaming* request may be held instead.
- **The guarded wait queue** (`wait_depth`, `wait_timeout_s`): an alias may
  declare `wait_depth` (Integer ≥ 0, default 0) and `wait_timeout_s`
  (Integer > 0, default 900 s) in its registry entry. A streaming request
  that would overflow `max_streams` is HELD rather than refused while the
  alias's FIFO queue is below `wait_depth`: the request gets its `200` + SSE
  headers immediately, receives `: keepalive` comment lines at the ≤ 8 s
  cadence while it waits, and when a running generation ends the head waiter
  is admitted (inside the same single-flight gate) and its stream continues
  exactly as if it had been served immediately — same bytes, same
  `data: [DONE]` ending. The default `wait_depth: 0` means no behavior
  change: capacity overflow is the prompt refusal.
- **Every hold ends honestly**: a client that closes while waiting is
  abandoned (the queue shrinks, nothing is admitted); an engine teardown
  (unload, stop, zombie restart) drains every queue; a hold older than the
  alias's `wait_timeout_s` expires. In all three cases the already-200'd
  SSE stream simply ENDS — the same silent-EOF shape as a mid-stream
  failure, never a new error kind — and the outcome is counted in
  `sig_wait_admissions_total` (`outcome` ∈ `admitted`/`abandoned`/
  `drained`/`expired`) and `sig_wait_hold_seconds`.
- **Non-streaming requests never wait**: a buffered request has no
  keepalive channel, so beyond the cap it is refused immediately — waiting
  is SSE-only.
- **SSE keepalive**: after 8 s of upstream silence the gateway emits a
  `: keepalive` comment line (SSE-legal; ignored by the OpenAI SDK decoders).
  Engines can spend minutes in prompt prefill emitting zero bytes; without
  this, client idle timers (pi defaults to 300 s) would abort the stream.
  The same comment carries a held request through its wait.
- **Upstream timeouts**: a streaming open that receives no response headers
  within `UPSTREAM_HEADERS_TIMEOUT` (300 s) fails 504; a buffered call that
  times out with no response likewise. Both feed the
  [zombie watchdog](configuration.md#supervisor-timeouts-and-the-zombie-watchdog).
  Mid-stream, an idle gap over `UPSTREAM_IDLE_TIMEOUT` (1400 s) ends the
  stream; the SSE response is already 200, so the end is silent on the wire
  but counted as a 504 in `sig_upstream_errors_total`.
- **Downstream close cancels the upstream.** Closing the client response
  body closes the upstream connection first — the engine's
  cancel-generation signal — so an abandoned stream stops costing decode.

## Status codes

| Code | When | Body |
|---|---|---|
| 200 | success | per-endpoint shape above |
| 400 | `model` absent or blank on a generation request | `type: "invalid_request_error"`, `param: "model"` |
| 404 | unknown path; unknown alias on a generation request | `type: "invalid_request_error"` (+ `code: "model_not_found"` for an alias) |
| 409 | swap refused, generation in flight or waiters queued | `type: "model_busy"` |
| 422 | unknown alias on explicit load | `type: "invalid_request_error"` |
| 429 | at capacity: `max_streams` reached and the wait queue full (or the alias opted out with `wait_depth` 0, or a non-stream request) | `type: "rate_limit_error"`, `code: "at_capacity"` |
| 502 | engine connection/spawn failure, or `POST /v1/load-progress` with no reachable child | `type: "upstream_error"` |
| 504 | readiness or headers timeout | `type: "upstream_error"` |
| 500 | gateway bug | `type: "internal_error"` |

Engine-originated errors are relayed at their upstream status as conformant
OpenAI error objects — `{"error":{"message","type"}}` with the type mapped
from status (401 → `authentication_error`, 403 → `permission_error`,
429 → `rate_limit_error`, 529 → `overloaded_error`, 5xx → `api_error`, else
`invalid_request_error`). mlx's nonconformant `{"error": "<string>"}` bodies
are detected and reshaped before relay.
