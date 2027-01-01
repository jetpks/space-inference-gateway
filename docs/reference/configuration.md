# Reference: configuration

Every knob the gateway reads, and where. There are two configuration
surfaces: environment variables (process-level) and `config/models.yml`
(the model registry). A third, per-alias `env:` mapping inside the registry,
hands environment variables to the engine child.

## Environment variables

Read once at boot (`ENV.fetch` at class-definition or construction time) —
a change requires a restart.

| Var | Default | Meaning |
|---|---|---|
| `PORT` | `3001` | gateway listen port (production sets `9292` — the only var the launcher sets) |
| `MODEL_CONFIG_PATH` | `config/models.yml` (in the gem) | registry file location |
| `ENGINE_LOG_DIR` | `~/Library/Logs/space-inference-gateway` | per-alias engine child logs (`<alias>.log`) — deliberately not a tmpdir, so crash forensics have somewhere stable to look |
| `ZOMBIE_RESTART_THRESHOLD` | `2` | consecutive no-response generation failures before the watchdog restarts the child |
| `UPSTREAM_IDLE_TIMEOUT` | `1400` (s) | per-chunk inactivity gap on the streaming leg; re-armed after every body chunk, so a stream that keeps emitting never times out. Sized to cover a full 262k-token cold prefill (~1300 s at the measured ~200 tok/s) |
| `UPSTREAM_HEADERS_TIMEOUT` | `300` (s) | wall-clock bound on waiting for response headers when opening a stream — the TTFB deadline, and what catches a zombied child |
| `UPSTREAM_BUFFERED_TIMEOUT` | `1800` (s) | end-to-end deadline for a buffered (non-streaming) call; headers arrive only after full generation, so this bounds the whole request |
| `UPSTREAM_TOKEN` | *(empty)* | engine bearer token for the streaming leg; empty omits the `authorization` header entirely (local engines need none) |
| `GATEWAY_RANDOM_SEED` | *(unset)* | set to `0` to stop the per-request random `seed` injection and restore mlx-vlm's pinned-replay behaviour. An escape hatch for a future eval harness, not a tuning knob — deliberately not a per-alias key |
| `ADVERTISED_MODEL` | `local-inference` | **vestigial.** Under strict model resolution the response's `model` is always the request's registered alias, so this value never reaches a 2xx body. Kept because the constant is still read |

Fixed constants worth knowing (not env-tunable): SSE keepalive comments after
**8 s** of upstream silence (`App::KEEPALIVE_INTERVAL`, chosen well under
pi's 300 s idle timeout); supervisor timeouts below.

## The model registry

```yaml
default: qwen3.8-27b-mxfp8-concurrent1   # served when a request names the default alias and nothing is running

models:
  <alias>:                   # what clients send, what /v1/models lists, what responses echo
    engine: mlx | optiq | mlx-vlm | tensorfold
    model: <HF repo id>      # passed to --model verbatim (never ~-expanded)
    port: 8080               # child's listen port (always bound on 127.0.0.1)
    venv: <path>             # mlx: python interpreter; every other engine: the engine's binary
    supports_reasoning: true|false   # default true; false = normalizer passthrough
    stop_tokens: [<str>, …]          # merged into every request's stop field
    extra_args: [<str>, …]           # appended verbatim to the child argv, last — overrides typed keys
    env: { <NAME>: <value>, … }      # environment variables for the child, verbatim (engine-agnostic)
    readiness_timeout: <seconds>     # per-model readiness budget; default 120
    max_streams: <int ≥ 1>           # in-flight generation cap for this alias; default 1
    wait_depth: <int ≥ 0>            # streaming requests HELD beyond max_streams before 429; default 0
    wait_timeout_s: <int > 0>        # bound on each hold; default 900
    # request rewrites applied by the gateway (not the child):
    penalties: { repetition_penalty: 1.05, … }   # mlx-vlm request-body penalties, injected as defaults
    reasoning_effort: <str>              # fallback effort, injected per request
    reasoning_effort_values: [<str>, …]  # what this model's template accepts
    preserve_thinking: true|false        # false drops reasoning_content from assistant history
    # mlx only:
    decode_concurrency: <int>
    prompt_concurrency: <int>
    prompt_cache_size: <int>
    # optiq only:
    mtp: true|false
    mtp_depth: <int>
    max_concurrent: <int>
    # mlx-vlm only — environment-backed (no CLI flag on the child):
    apc_enabled: true|false
    apc_exact_cache_entries: <int>   # rule of thumb: 2 × concurrent conversations
    thinking_budget: <int>           # max tokens inside a think block
    max_num_seqs: <int>              # continuous-batch width
    token_queue_timeout: <seconds>   # per-token wait; raise for long prefills
    # mlx-vlm only — argv flags (see MlxVlmFlags::TUNING):
    enable_thinking: true|false
    draft_model: <HF repo id>
    draft_kind: dflash | eagle3 | mtp
    draft_block_size: <int>
    max_tokens: <int>
    prefill_step_size: <int>
    vision_cache_size: <int>
    max_kv_size: <int>               # tokens; see the caveat below
    kv_bits: <int>                   # and kv_key_bits / kv_value_bits
    kv_quant_scheme: uniform | turboquant   # and kv_key_scheme / kv_value_scheme
    kv_group_size: <int>
    quantized_kv_start: <int>
    thinking_start_token: <str>
    thinking_end_token: <str>
    # tensorfold only (see TensorfoldFlags::TUNING):
    enable_thinking: true|false      # --thinking / --no-thinking; absent = the template's own default
    thinking_budget: <int>           # --thinking-budget
    reasoning_effort: <str>          # --reasoning-effort (an ENGINE flag here, not a request rewrite)
    max_tokens: <int>                # --max-tokens: the child's default reply limit
    context: <int>                   # --context: prompt + reply window in tokens
    max_num_seqs: <int>              # --parallel: active request cap (tensorfold's `auto` asks for 8)
    draft_model: <repo id | dir>     # --drafter
```

Path-valued keys (`venv`, plus legacy `gguf`/`binary`) get `~` expanded to an
absolute path — argv goes straight to exec, which never expands a shell `~`.
`model` is deliberately **not** expanded: it's an HF repo id (or local path)
that must pass through verbatim.

### Validation at load

The registry refuses a file that reads as tuned but cannot act, naming the
offender:

- `max_streams` must be an Integer ≥ 1; `wait_depth` an Integer ≥ 0;
  `wait_timeout_s` an Integer > 0.
- `penalties` must be a mapping whose keys are a subset of
  `MlxVlmFlags::REQUEST_PENALTIES` (`repetition_penalty`,
  `repetition_context_size`, `presence_penalty`, `presence_context_size`,
  `frequency_penalty`, `frequency_context_size`) — anything else is a
  silently-dropped knob otherwise.
- A `tensorfold` entry may not carry another engine's keys:
  `TensorfoldFlags::UNSUPPORTED_KEYS` (all `apc_*`, `decode_concurrency`,
  `prompt_concurrency`, `prompt_cache_size`, `mtp`, `mtp_depth`,
  `max_concurrent`, `draft_kind`, `trust_remote_code`) raise at load.
- An unrecognized `engine:` raises when the supervisor builds the argv.

### `env:` — per-alias child environment

Some engines expose knobs only as environment variables. `env:` is an
engine-agnostic mapping merged on top of the engine's own built environment
(`MlxVlmFlags.env_for` for mlx-vlm entries); names and values pass through
verbatim as strings, so the operator owns the spelling. In practice this is
how every flash-next arm sets TensorFold's admission policy:

```yaml
    env:
      FLASHNEXT_LOAD_LIMIT_GB: "120"
```

### KV-cache keys are architecture-dependent (mlx-vlm)

`max_kv_size` and the `kv_*` family are handed to the child, but whether
they do anything depends on the model. `make_prompt_cache` defers to the
model's own `make_cache` when it defines one, **ignoring `max_kv_size`
entirely** — so on a hybrid-attention model like `qwen4_exp`
(Qwen3.8-Flash-Next), which builds its own mix of per-layer cache types,
`max_kv_size` is inert. Where it *is* honoured it is a `RotatingKVCache`:
it silently discards the oldest tokens past the bound rather than erroring.

KV quantization is **unusable on `qwen4_exp`**: with `kv_bits` set, the
continuous-batching path builds a `BatchQuantizedKVCache`, which has no
`update_indexer`, so QSA's indexer raises and every generation 500s (measured
2026-08-27 on mlx-vlm 0.6.17).

**`prefill_step_size` is the memory lever that actually works there.** Peak
memory on this architecture is dominated by prefill working buffers. Measured
on Flash-Next oQ3, same prompts:

| prompt | `prefill_step_size` 2048 (default) | 512 |
|---|---|---|
| 8k | 95.06 GiB | 87.97 GiB |
| 32k | 120.53 GiB — over the wired limit | 95.15 GiB |
| 64k | — | 104.65 GiB |

Prefill throughput did not suffer for the reduction. Lower it before
reaching for anything else when a long-context alias runs out of headroom.

### Reasoning controls

`reasoning_effort` is passed by mlx-vlm straight into `apply_chat_template`,
so the accepted vocabulary belongs to the **model's template**, not OpenAI.
Qwen3.8-Flash-Next accepts only `xhigh`/`medium`/`low` and raises on anything
else, which turns a stock client's `reasoning_effort: "high"` into a 500. An
entry declares what its template accepts (`reasoning_effort_values`) and what
to fall back to (`reasoning_effort`); the gateway coerces anything outside
the set, rewriting both the flat field and the nested `reasoning: {effort:}`
form, since mlx-vlm reads the nested one first. Efforts meaning "off" (`none`,
`off`, `disabled`, `false`, `0`) pass through so a client can still disable
thinking. Entries with no `reasoning_effort` are untouched.

Muse Glimmer is the cautionary template: it renders "Reasoning strength:
<v>." unconditionally, so `none` is *not* an off mode and `max` is an
untrained rung — its aliases declare `[xhigh, high, medium, low]` and drop
both. Read the registry comments before trusting a vocabulary.

`preserve_thinking: false` drops `reasoning_content` from assistant history
before forwarding. Qwen templates otherwise replay every prior turn's full
chain-of-thought into the prompt, growing context by reasoning rather than by
answers; mlx-vlm does not forward the template's own `preserve_thinking`, so
the gateway does the equivalent.

`supports_reasoning: false` is for models whose chat template emits content
only (`devstral-small-2-24b`): it keeps the normalizer from misreading a
literal `<think>` in ordinary output. `stop_tokens` exists for the mlx_lm
0.31.3 eos-stop bug (Llama-3.3-tokenizer models generate past `<|eot_id|>`),
and `readiness_timeout` for models the flat 120 s budget would kill mid-load
— the 120B entries use 600 s, the flash-next fleet 900 s.

### Request rewrites the gateway applies

For every engine in `OAI_UPSTREAM_ENGINES` (all four), before forwarding:

- `max_completion_tokens` → `max_tokens` when the latter is absent (mlx-vlm's
  schema only reads `max_tokens` and silently defaults to 2048).
- `developer`-role messages → `system`.
- The entry's `stop_tokens` merged into `stop` (de-duplicated).
- `reasoning_effort` coerced to `reasoning_effort_values`, defaulting to the
  entry's `reasoning_effort`.
- `penalties` injected fill-if-absent — defaults, not overrides; a client
  that states its own keeps it. Note this happens *after* the client has
  logged what it sent: an eval harness comparing runs must read penalties
  from the registry, not its own request log.
- A random `seed` injected fill-if-absent (see `GATEWAY_RANDOM_SEED`).
- `reasoning_content` stripped from assistant history when
  `preserve_thinking: false`.

For `mlx` and `mlx-vlm` only: the `model` field is rewritten to the entry's
HF repo id — both engines validate it against the loaded model and try to
fetch unknown names from Hugging Face. `optiq` single-model mode accepts any
value, and `tensorfold` is served under the alias itself (`--name`), so the
alias is forwarded unrewritten.

## How the engine command line is built

`mlx` (`venv` is a Python interpreter):

```
<venv> -m mlx_lm.server --model <model> --host 127.0.0.1 --port <port>
       [--decode-concurrency N] [--prompt-concurrency N] [--prompt-cache-size N] <extra_args…>
```

`optiq` (`venv` is the optiq binary):

```
<venv> serve --model <model> --host 127.0.0.1 --port <port>
       [--mtp [--mtp-depth N]] --no-auth [--max-concurrent N] <extra_args…>
```

`mlx-vlm` (`venv` is the `mlx_vlm.server` console script, invoked directly):

```
<venv> --model <model> --host 127.0.0.1 --port <port>
       [--enable-thinking] [--draft-model X] [--draft-kind K]
       [tuning flags, in MlxVlmFlags::TUNING order] <extra_args…>
```

`tensorfold` (`venv` is the `tensorfold` binary):

```
<venv> serve <model> --host 127.0.0.1 --port <port> --name <alias>
       [--thinking | --no-thinking]
       [--thinking-budget N] [--reasoning-effort E] [--max-tokens N]
       [--context N] [--parallel N] [--drafter X] <extra_args…>
```

`--name` is load-bearing: the app layer forwards the gateway alias as the
request's `model` unrewritten, and TensorFold answers only for names it
serves. `enable_thinking` maps both ways around an absent-key third state
(the chat template's own default, which varies per checkpoint).

`extra_args` is appended last for every engine, so it overrides anything the
typed keys emitted — the escape hatch for a flag the registry has no key for
(`--ple-on-ssd`, `--prompt-cache-gib`, `--keep-warm` on tensorfold).

Children always bind loopback. stdout+stderr append to
`$ENGINE_LOG_DIR/<alias>.log` (dots in the alias become `_`).

## Supervisor timeouts, and the zombie watchdog

`InferenceServerSupervisor::Timeouts.default` — not env-configurable;
override by constructing a `Timeouts` in tests:

| | Default | Meaning |
|---|---|---|
| `readiness` | 120 s | max wait for the child's `/health` to answer 200 after spawn; expiry → the child is stopped and the load fails 504. Overridable per model via `readiness_timeout:` |
| `stop_grace` | 5 s | after TERM, before escalating to KILL (signals go to the whole process group — `async-process` spawns with `pgroup: true` and kills `-pid`) |
| `kill_grace` | = `stop_grace` | post-KILL reap wait, and the wait for the port to be confirmed released |
| `probe_timeout` | 5 s | connect+read bound on a single `/health` or port-liveness check — no probe can park the readiness loop (or a swap holding the semaphore) indefinitely |
| `poll_interval` | 0.5 s | poll cadence for readiness and the bounded waits above (raw `TCPSocket`, fiber-friendly) |

Stops are **verified**: TERM, bounded wait; KILL if still running, bounded
wait; then the port itself is confirmed released — not just that the child
object believes itself dead. A successor is only spawned once its port is
verified free, so readiness can never be satisfied by a still-alive
predecessor. On the first spawn to a given port, the supervisor also reaps
any pre-existing listener there (via `lsof`, engine-agnostic, once per port
per process) — covering a prior gateway's orphaned engine child after a
crash-restart.

**Zombie watchdog** (request-path): a wedged engine child can accept TCP and
still answer `/health`, but never write a generation response — its generate
thread died. So the watchdog counts request-path evidence, stream-agnostic:
a streaming open that times out before headers, or a buffered call that
times out with no response, is a strike; any real response (any status,
either path) resets the streak. At `ZOMBIE_RESTART_THRESHOLD` consecutive
strikes the active child is restarted (bypassing the 409-busy guard — a
zombied child dooms in-flight generations anyway). Restarts appear in
`sig_child_zombie_restarts_total`.

## Process and file layout (production)

| Path | What |
|---|---|
| `~/src/space-inference-gateway` | runtime checkout |
| `~/src/space-inference-gateway/run-gateway.sh` | launcher (gitignored; sets `PORT=9292`) — contents in the [deploy how-to](../how-to/deploy-on-the-studio.md#2-the-launcher) |
| `~/Library/LaunchAgents/com.slushsystems.space-inference-gateway.plist` | launchd agent — installed, but see below |
| `~/Library/Logs/space-inference-gateway.log` | gateway stdout/stderr under launchd |
| `~/Library/Logs/space-inference-gateway-nohup.log` | gateway stdout/stderr under nohup |
| `~/Library/Logs/space-inference-gateway/<alias>.log` | engine child logs |
| `~/.venv-optiq`, `~/.venv-vllm-metal`, `~/.venv-mlx-vlm` | engine venvs (paths matched by `models.yml`) |
| `/opt/homebrew/bin/tensorfold` | TensorFold (brew; no venv) |
| `~/.cache/huggingface/hub` | model artifacts |

### launchd vs. nohup

The plist sets `KeepAlive: true`, which is right for unattended serving and
wrong while measuring a model that can exhaust memory: an OOM-kill gets an
instant respawn, and the respawned gateway lazily loads an engine again on
the next request that names one. For that work, bootout the job and run the
same launcher under `nohup` instead, so a stopped gateway stays stopped:

```sh
launchctl bootout gui/$(id -u)/com.slushsystems.space-inference-gateway
launchctl disable gui/$(id -u)/com.slushsystems.space-inference-gateway
cd ~/src/space-inference-gateway && nohup ./run-gateway.sh \
  > ~/Library/Logs/space-inference-gateway-nohup.log 2>&1 &
```

`launchctl enable` + `bootstrap gui/$(id -u) <plist>` puts it back. Note the
`gui/` domain is only reachable from a login-session shell — an agent or a
non-GUI context gets `125: Domain does not support specified action`.

## Boot path

Production runs `bundle exec ruby bin/space-inference-gateway` — Falcon
embedded, not `falcon serve`:

```ruby
server = Falcon::Server.new(Falcon::Server.middleware(app, cache: false), endpoint)
```

`cache: false` is load-bearing: `Async::HTTP::Cache::General` would replay
cacheable GETs (`/v1/models`, `/v1/load-progress`) with an empty body. The
bin traps SIGTERM/SIGINT (raising `Interrupt` on the main thread) and tears
the engine child down in an `at_exit` reactor (`App#shutdown`), so a gateway
restart doesn't orphan a ~tens-of-GiB engine process. A `config.ru` exists
for rack-compatible tooling but is not the production path.

## Component map

| Class | Job |
|---|---|
| `App` | Rack seam: routing, model resolution, request rewrites, admission, error mapping, stream + hold lifecycle (`StreamBody`, `WaitBody`) |
| `ModelRegistry` | loads `models.yml`, validates keys at load, resolves aliases, `~`-expands path keys |
| `ModelController` | single-flight engine transitions (one `Async::Semaphore(1)` gate makes the active/busy check, swap, and generation reservation atomic), `max_streams` admission, the per-alias wait queue, zombie-strike accounting |
| `InferenceServerSupervisor` | spawn/stop/swap the engine child; readiness gate; verified kill + port-release confirmation; stale-listener reap; child env |
| `MlxVlmFlags` | mlx-vlm's CLI vocabulary (`TUNING`), environment mapping, the `REQUEST_PENALTIES` allowlist |
| `TensorfoldFlags` | tensorfold's CLI vocabulary (`TUNING`), `serve_argv`, the unsupported-key rejection |
| `UpstreamClient` | async-http client for the control plane and buffered path (idle + headers + buffered timeouts) |
| `RawCompletionsStreamer` | the streaming leg on `fast-completions`' raw surface; one isolated `Session` per stream (pipe, drain task, private client) |
| `OaiNormalizer` | strict-schema output conformance; reasoning lifting (non-stream + SSE); usage-details and tensorfold-metadata passthrough |
| `ReasoningParser` | streaming-safe `<think>` extraction (holds back partial tags across chunk boundaries) |
| `ErrorRelay::Oai` / `::Mlx` | upstream error relay; `Mlx` reshapes string-shaped errors (`Oai` retained for true-OAI upstreams) |
| `Schemas` | dry-schema output contracts |
| `Metrics` / `GenerationObserver` | Prometheus registry; per-generation phase/TTFT/usage taps ([metrics reference](metrics.md)) |
