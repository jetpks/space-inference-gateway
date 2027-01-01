# Explanation: architecture and design

This is the understanding-oriented document — why the gateway is shaped
the way it is, and the trade-offs behind the decisions. For commands see the
[how-to guides](../how-to/install-dependencies.md); for exact contracts see
the [reference](../reference/http-api.md).

## The problem

Running a local LLM for daily use with pi and opencode hits three walls at
once:

1. **Reasoning leaks into content.** Local engines emit chain-of-thought
   either inline as `<think>…</think>` mixed into visible text, or on
   engine-specific fields no client knows about. Clients render the model's
   scratchpad as the answer.
2. **Strict parsers meet loose dialects.** OpenAI-wire clients validate
   responses strictly (opencode validates with zod; pi parses the streaming
   grammar exactly). "OpenAI-compatible" engines bolt on extra fields, ship
   every delta key as an explicit `null`, and shape errors as bare strings.
3. **The LAN is privacy-gated.** macOS blocks signed CLI binaries from
   reaching a private-IP host, so the clients can't even connect to the
   studio directly.

The gateway solves 1 and 2 in one place — a normalization proxy — so no
client needs a per-client workaround. Problem 3 is structural to macOS and
solved with a loopback shim (below), not by the proxy.

## The serving path

```
pi / opencode
   → 127.0.0.1 loopback TLS shim         (laptop; Apple python3)
   → studio.slush.systems:443            (Caddy; LE cert via DNS-01/DigitalOcean)
   → space-inference-gateway :9292       (this gem; Falcon)
   → tensorfold / mlx_vlm.server / optiq (Apple-silicon engines; spawned & supervised)
```

Each hop earns its place:

- **The loopback shim** exists only to defeat the macOS LAN gate (see below).
- **Caddy** terminates TLS with a real, auto-renewing certificate. ACME
  DNS-01 + DigitalOcean + auto-renew is a solved problem — we use Caddy
  (built with the `caddy-dns/digitalocean` plugin via `xcaddy`) rather than
  hand-rolling ACME in Ruby. Ruby is reserved for the custom normalization
  logic.
- **The gateway** is the only bespoke component: serve the OpenAI wire and
  own the model lifecycle.
- **The engine** does the inference. The gateway supervises it as a child
  process.

## One wire, one upstream protocol

The central architectural fact: **every engine and every client speaks
OpenAI HTTP**. `/v1/chat/completions` is normalize-and-forward, and the
output is *our* output — schema-conformant by construction, checked by
`dry-schema` in the suite, never at the mercy of an engine's approximation of
the SSE grammar. There is exactly one wire to capture fixtures for.

The gateway once *synthesized* a second client wire (the Anthropic
`/v1/messages` surface) on top of the same engines — request translation,
streamed event synthesis, a token-count estimate. That layer was removed
wholesale (2026-10 — decision record in the space BRIEF §2): the client of
record is pi, one wire means one translation surface to maintain, and a
future non-OpenAI client would be a `fast-messages` sibling gem, never
in-gateway synthesis again. `ErrorRelay::Oai` and the `spec/fixtures/llamacpp/`
captures are retained so a future engine can slot back in without archaeology.

The streaming completions leg rides `fast-completions`' raw surface
(`Client#raw_stream` via `RawCompletionsStreamer`, 2026-10 — BRIEF §3):
one SSE codec and one wire discipline, shared with pi. Raw body in, parsed
SSE events out, no chat accumulation, no auto-retry, parameterized watchdog
(TTFB + per-chunk inactivity re-arm). The control plane and the buffered
non-stream path stay on the internal `UpstreamClient` — out of the gem's
charter by design.

Engine quirks are absorbed at this seam too, invisibly to clients: mlx and
mlx-vlm validate the request's `model` field (and would try to fetch unknown
names from Hugging Face), so the gateway rewrites it to the loaded HF repo
id; mlx shapes errors as `{"error": "<string>"}`, so `ErrorRelay::Mlx`
reshapes them; mlx_lm 0.31.3 sometimes misses its own eos stop, so registry
`stop_tokens` are injected; modern clients send `max_completion_tokens`,
which mlx-vlm's schema ignores, so it is folded into `max_tokens`.

## Four engines, one supervisor

The registry's `engine:` key selects a child; the supervisor's job is the
same for each — build an argv and an environment, spawn, gate on `/health`,
verify the stop. Each engine's *vocabulary* (which registry keys become
which flags) lives in its own module (`MlxVlmFlags`, `TensorfoldFlags`) so
that adding a knob is a data change, not a supervision change:

| Engine | What it is | `venv:` is | Registered today |
|---|---|---|---|
| `tensorfold` | a Zig engine serving MLX checkpoints straight from the HF cache — no Python, no venv; OpenAI wire and `/health` native; one model per process, advertised under `--name` | the `tensorfold` binary | 11 arms (the flash-next fleet and Qwen4-35B) |
| `mlx-vlm` | `mlx_vlm.server` — the Python workhorse; continuous batching, speculative decoding (MTP/DFlash drafter), APC prompt cache, `thinking_budget` | the `mlx_vlm.server` console script | 24 arms |
| `optiq` | `optiq serve` — multi-token prediction, single-model mode | the `optiq` binary | 1 arm |
| `mlx` | `mlx_lm.server` — the original re-home target | the Python interpreter | 0 arms (supported, unregistered) |

Two consequences of that table are worth stating plainly. First, **the
supervisor is single-flight**: every alias shares port 8080, so loading any
one engine *is* unloading another — the flash-next fleet's 24 GiB prompt
cache goes cold the moment an opt-in Qwen4 arm loads. Second, **an engine's
keys are not interchangeable**: `TensorfoldFlags::UNSUPPORTED_KEYS` makes a
tensorfold alias carrying `apc_enabled` or `mtp` fail at registry load,
because tensorfold would silently drop them and the operator would believe
a knob was tuned. The same "refuse a key that cannot act" rule validates
`penalties`, `max_streams`, `wait_depth`, and `wait_timeout_s` for every
engine.

The `tf-` alias prefix is a convention, not a feature: the served name is
the registry key itself (tensorfold answers only for names it serves), and
the unprefixed twins keep their mlx-vlm arms for head-to-head comparison on
the same weights.

## Two orthogonal problems, never conflated

The codebase keeps two concerns strictly separate:

**Normalization** (`OaiNormalizer` + `ReasoningParser` + `Schemas`). Pure
input→output transforms over captured response shapes. Reasoning is lifted to
`reasoning_content`, and output validates against a strict `dry-schema`.
Critically, the parser is **streaming-safe**: a `<think>` tag split across
two SSE chunks must never leak a partial tag, so `ReasoningParser` holds back
the last few bytes of its buffer until it can decide.

**Model lifecycle** (`ModelController` + `InferenceServerSupervisor` +
`ModelRegistry` + the flags modules). The gateway *is* the orchestrator: it
spawns the engine, gates on readiness, swaps models, and stops them.

These never mix: normalizers don't know about processes; the supervisor
doesn't know about JSON shapes. The `App` is the thin seam that wires a
normalizer to the live upstream per request.

## Reasoning channels, per model

Where reasoning comes from is a **registry property, not a global**. The
normalizer reads `reasoning_content` first (tensorfold, llama-server, mlx-vlm
≥ 0.7 all emit it natively), then mlx's `reasoning` field, and only when
neither is present does the inline `<think>` parser run. Both paths feed the
same output channels. For models that don't reason at all
(`devstral-small-2-24b`), `supports_reasoning: false` keeps the normalizer in
passthrough so a literal `<think>` in prose is never misclassified.

A lesson that survives every engine change: **capture fixtures from a live
server, never assume field shapes.** An earlier normalizer written against
LM-Studio-shaped fixtures silently dropped thousands of characters of
reasoning and emitted schema-invalid output. Real captures closed both
defects. The rule caught a second case on 2026-10-25: mlx-vlm 0.7 ships
*every* field on every delta as an explicit `null`, so the normalizer
branches on non-nil values rather than key presence — key-presence checking
had dropped all answer text. Each engine era has left its fixture directory
(`spec/fixtures/llamacpp/`, `mlx/`, `optiq/`, `unsloth/`, `muse/`) as the
ground truth its code was written against.

## Strict model resolution

An unknown alias is a `404`, not a fallback. The reasoning is in the
[HTTP API reference](../reference/http-api.md#why-this-is-strict); the
architectural point is that **the alias is the unit of identity**. The
request names it, the response echoes it, the registry entry it selects
governs the rewrites, and the weights behind it are the ones that loaded.
That is what makes an alias a safe thing for a client to pin a tier to, and
what makes a metrics label (`sig_active_model_info{alias=…}`) mean something.

## The pivots: how the shape emerged

The gateway has survived three engine pivots, and its shape is largely the
residue of what each one taught:

1. **Orchestrator → supervisor.** Originally model swaps were driven through
   Unsloth Studio's HTTP load API. That API was unusable on this box
   (auth-walled; its load orchestration wedged), and since it merely
   orchestrated `llama-server` underneath, the orchestration moved into the
   Ruby app. That's why the gateway supervises its engine directly and no
   external orchestrator exists.
2. **llama.cpp → mlx/optiq.** Apple-silicon-native engines (mlx-lm, then
   optiq with multi-token prediction, then mlx-vlm for vision and thinking
   models) replaced `llama-server`. Because the supervisor/normalizer split
   already existed, the re-home was mostly a new argv builder — the registry
   grew an `engine:` key and each entry carries its engine's launch recipe.
3. **Python engines → tensorfold.** In 2026-11 a Zig engine arrived that
   serves the same MLX checkpoints with no Python and no venv, with
   `reasoning_content` native on the wire. It slotted into the same
   single-flight hot-swap with no translation layer of its own, which is the
   cleanest proof that the engine seam is real. The current registry's
   recent work — the flash-next parallel-decode ladder, the Qwen4-35B arms —
   all runs on it.

The trace of pivot 1 still matters operationally: swaps are in-process, so
a gateway crash could orphan an engine child holding `:8080`. Two mechanisms
close that: the bin traps SIGTERM/SIGINT and tears the child down before
exit, and the supervisor reaps any stale listener on its engine port (via
`lsof`, engine-agnostic) before its first spawn — so even a hard kill leaves
nothing a restart can't recover from.

## Supervision and the control plane

The supervisor spawns the engine per its registry entry and polls its
`/health` with a raw `TCPSocket` (chosen to sidestep a client-pool drain
hang and stay fiber-scheduler-friendly) for up to the model's readiness
budget — 120 s default, raised per-model via `readiness_timeout:` for models
a flat budget would kill mid-load (600 s for the 100 GB-class mlx-vlm arms,
900 s for the flash-next fleet whose cold load is a minute or more). Every
probe is itself bounded, so a child that accepts TCP but never answers can't
park the readiness loop. Stops are **verified**: TERM, then KILL, with
bounded waits — signals go to the whole process group (`async-process`
spawns with `pgroup: true` and signals `-pid`) — and finally the port itself
is confirmed released, so a successor never spawns onto a port a corpse
still holds.

Swap policy lives in `ModelController`, and every engine transition is
**single-flight**: one gate makes the active/busy check, the swap, and the
generation reservation atomic, so concurrent same-alias requests coalesce
onto one transition and no request can slip through the gap between "not
busy" and "generation counted" (a TOCTOU diagnosed live on the studio).
Swaps are refused with 409 while generations are in flight — or while
waiters are queued, since a swap would strand them against a different
child — never cancelling work.

### Admission is guarded, not silent

Generation bookkeeping is a **token → alias map**, not a counter. A counter
leaks permanently when a release never fires (client gone mid-stream,
wedged teardown); a token set is self-healing — every engine teardown clears
it, and a late release of a cleared token is a no-op. Swap-busy is "the set
is non-empty"; per-alias admission is "the set has reached the alias's
`max_streams`".

The cap exists because queueing *behind the live stream* was the worst
failure mode the gateway had: a second request would wait on the engine,
the engine would serialize, and when the first client abandoned, the second
waited on a connection nobody was reading (the 2026-11-28 shakedown, which
wedged kquest sessions behind abandoned upstreams). So the default is a
prompt `429 at_capacity`, and **only** an alias that declares `wait_depth`
opts into holding.

The queue only ORDERS; the gate still GRANTS: a released generation slot
mints the head waiter's token inside the gate, so a slot freed between a
refusal and an enqueue can never be handed to a new arrival ahead of the
queued order. A held request gets its `200` + SSE headers immediately and
`: keepalive` comments while it waits; a client close abandons the waiter;
every engine teardown drains the queue; and `wait_timeout_s` bounds every
hold — each ending the already-200'd stream with the existing silent-EOF
shape. Waiting is streaming-only: a buffered request has no keepalive
channel, so it is always refused promptly.

### The zombie watchdog

A wedged engine child fails in the worst possible way: it accepts TCP, still
answers `/health`, but never writes a generation response — its generate
thread died. Liveness can't be probed from the outside, so the watchdog
counts *request-path* evidence, stream-agnostic: a streaming open that
times out before headers, or a buffered call that times out with no
response, is a strike; any real response resets the streak. Two strikes
(`ZOMBIE_RESTART_THRESHOLD`) and the supervisor restarts the child,
deliberately bypassing the busy guard (a zombied child has doomed its
in-flight generations anyway).

## Streaming resilience

Streaming is where local inference actually breaks, so several mechanisms
exist purely to keep long generations alive and observable:

- **Keepalive comments.** Engines can spend minutes in prompt prefill
  emitting zero bytes; client HTTP idle timers (pi defaults to 300 s) would
  abort the stream. After 8 s of upstream silence the gateway emits a
  `: keepalive` SSE comment — spec-legal, and verified ignored by the OpenAI
  SDK decoders.
- **Two-phase upstream timeouts.** Opening a stream is bounded by a headers
  timeout (300 s — this is what catches zombies); once streaming, only an
  idle *gap* over 1400 s times out — sized so a full 262k-token cold prefill
  at ~200 tok/s fits inside one gap, because a cancelled prefill stores no
  cache snapshot and every retry would restart from zero. A mid-stream
  timeout can't carry a 5xx on an already-200 SSE response, so it ends
  silently on the wire but is counted in `sig_upstream_errors_total` —
  observable even when invisible.
- **Per-stream session isolation.** Every `#open` returns a private
  `Session` owning its own pipe, drain task, response handle, and upstream
  client. An earlier streamer kept this state in ivars on the shared
  instance, so concurrent opens stomped each other — cross-wired pipes, a
  close that tore down the other stream's client, and a cross-task
  `Client#close` that waited on a busy pool (the unbounded "Waiting for …
  pool to drain" hang that wedged teardown and leaked the generation
  counter). One connection per stream; the pool-drain wait is gone entirely.
- **Stream lifetime is the unit of accounting.** Falcon consumes a streaming
  body lazily *after* the handler returns, so the in-flight generation count
  is held from stream open until the body's idempotent `close` — teardown
  aborts the session (which closes the upstream response before the client,
  so pool drain doesn't hang), observes duration, and releases the token
  exactly once.
- **The pipe trick.** The normalizer drains in a scheduler fiber writing to
  an `IO.pipe`, and the Rack body reads it with `IO.select` timeouts —
  because Falcon drives the body from an Enumerator fiber where
  `Async::Task.current` doesn't exist. `IO.select` works in any fiber on the
  scheduler's thread; an `Async::Notification` wouldn't.

## Why a loopback shim — the TCC gate {#the-tcc-gate}

macOS Tahoe's Local Network privacy gate keys on the **destination IP being
private**. `studio.slush.systems` resolves to a LAN address, so the signed
`pi` binary is blocked regardless of hostname or TLS — the reverse proxy
does **not** fix this. Two facts make the shim work:

- **Loopback (`127.0.0.1`) is exempt.** Client → shim plaintext is fine.
- **The exemption is per-binary-identity, and Apple-platform binaries are
  exempt** on the LAN. `/usr/bin/python3` qualifies; a Ruby/mise forwarder
  would itself be gated.

So the shim is `forward_tls.py` — stdlib-only (so it runs under the system
`python3`), HTTP-aware, keep-alive, SSE-streaming. It rewrites the request
`Host:` to `studio.slush.systems` (Caddy matches on the HTTP `Host` header,
not just SNI — a mismatched Host yields an empty 200) and originates TLS to
`:443`. The clients talk plaintext to loopback; the shim carries the bytes,
encrypted, across the VLAN. This is the one piece that can't move to Ruby.

## Concurrency model: fibers, not threads

Everything async-owned is cooperative concurrency on fibers (`async`,
`async-http`, `async-process`, Falcon) — one process, no threads in our code.
Model swaps are serialized with `Async::Semaphore(1)`; the metrics registry
(`fast-prometheus`) guards each store at the metric boundary, so the
single-reactor model needs no global store configuration. Control-plane flow
uses `dry-monads` `Result` (`Success`/`Failure(:busy)`/`Failure(:overloaded)`/
`Failure(:unknown_model)`/`Failure(:timeout)`) rather than
exceptions-as-control-flow, and `App` maps failures to HTTP status in one
place (`swap_error_response`). This is the house style: confident,
declarative Ruby with the type/coercion boilerplate pushed to the edges.

## Non-goals (deliberately out of scope)

- **Auth beyond the VLAN.** The private ~3-host VLAN plus TLS is the
  responsible bar; the dummy API key the clients send is ignored (and
  `/metrics` is likewise open inside the boundary).
- **Clients beyond pi + opencode.** The surface is general (standard
  OpenAI), but only these two are validated end-to-end.
- **A second client wire, ever again.** The synthesis layer was
  removed (2026-10 — BRIEF §2); if a non-OpenAI-wire client is ever needed
  it becomes a `fast-messages` sibling gem in the fast-llm monorepo, not
  in-gateway translation.
- **Rewriting the Python shim in Ruby.** It can't be — the TCC exemption is
  per-binary (see above).
- **Context-window tuning as a first-class key.** The llama.cpp-era `ctx`
  knob has no mlx-family analogue; `context:` exists only for tensorfold
  (which has `--context`), and `extra_args` is the escape hatch elsewhere.

## Where to go next

- Stand it up locally: the [tutorial](../tutorial.md).
- Exact endpoint and config contracts: the
  [HTTP API](../reference/http-api.md),
  [configuration](../reference/configuration.md), and
  [metrics](../reference/metrics.md) references.
- What's planned: the [ROADMAP](../../ROADMAP.md).
