# space-inference-gateway

A small, fast **Falcon/async-Ruby gateway in front of local Apple-silicon
inference engines**. It supervises an engine process, swaps models on
demand, and serves the **OpenAI wire** — the client of record is **pi** —
lifting chain-of-thought onto the proper reasoning channel and conforming
every response to the strict schema OpenAI clients parse.

```
pi / opencode
   → 127.0.0.1:3001 loopback TLS shim     (laptop; Apple python3, TCC-exempt)
   → studio.slush.systems:443             (Caddy, Let's Encrypt cert, DNS-01/DigitalOcean)
   → space-inference-gateway :9292        (this gem — Falcon; OpenAI wire)
   → tensorfold / mlx_vlm.server / optiq  (Apple-silicon engines; spawned & supervised)
```

The gateway is the box you build and run. Caddy and the loopback shim are
solved-problem infrastructure documented in the how-to guides.

## What it does

- **Supervises the engine** — spawns the engine per registry entry →
  readiness-gates on `GET /health` → exposes its base URL → TERM/KILL the
  process group on stop → serialized, single-flight model swaps
  (`Async::Semaphore(1)`). No external orchestrator.
- **Four engines, one wire.** `tensorfold` (Zig; serves MLX checkpoints
  straight from the HF cache — no Python), `mlx-vlm`, `optiq`, and `mlx`
  (`mlx_lm.server`) all speak OpenAI HTTP natively, so `/v1/chat/completions`
  is normalize-and-forward and each engine slots into the same hot-swap. The
  current registry is 24 mlx-vlm arms, 11 tensorfold arms, 1 optiq, 0 mlx
  (the mlx engine is supported but unregistered — see
  [`config/models.yml`](config/models.yml)).
- **Strict model resolution.** A request's `model` must name a registered
  alias: unknown → `404 model_not_found`, absent → `400`. Nothing is ever
  served by "whatever happens to be running" — a request, the echoed
  `model`, and the weights that answer always agree.
- **Separated reasoning** — a native `reasoning_content` (tensorfold,
  mlx-vlm ≥ 0.7) or `reasoning` (mlx) field is passed through; inline
  `<think>…</think>` is lifted split-tag-safely across SSE chunks. Gated per
  alias by `supports_reasoning`.
- **Schema conformance** — output validates against a strict `dry-schema`;
  engine quirks (string-shaped mlx errors, the `max_completion_tokens` fold,
  `developer`-role normalization, template-specific `reasoning_effort`
  vocabularies) are absorbed here, not in the clients.
- **A model control plane** — lazy auto-swap on the request's `model` field,
  plus `GET /v1/models`, `POST /v1/load`, `POST /v1/unload`,
  `GET /v1/load-progress`; a friendly alias registry (`config/models.yml`);
  a zombie watchdog that restarts a wedged engine child.
- **Admission + wait queue.** Every streaming request owns a private
  session; downstream abandonment cancels the upstream immediately. An
  alias's in-flight generations are capped by `max_streams` (default 1).
  Beyond the cap, an alias that declares `wait_depth` holds streaming
  requests in a bounded FIFO queue — `200` + SSE headers up front,
  `: keepalive` comments while waiting, abandoned safely on client close,
  bounded by `wait_timeout_s` (default 900 s). Beyond the bound the gateway
  refuses promptly with `429 rate_limit_error` / `code: "at_capacity"` —
  never a silent queue behind the live stream.
- **Observability** — Prometheus `/metrics` (`sig_*` families: traffic,
  child health, generation phases, time-to-first-token, verbatim token
  usage, wait-queue outcomes) plus a Grafana dashboard under
  `deploy/observability/`.

## Stack

Modern async Ruby (`async`, `async-http`, `async-process`, `falcon`) + `dry-rb`
(`dry-schema`, `dry-monads`) + `fast-completions` (the streaming completions
leg) + `fast-prometheus`. Fibers, not threads.
**Ruby ≥ 4.0.10** — the gemspec refuses 4.0.9 and earlier (critical
vulnerability). See
[`docs/explanation/architecture.md`](docs/explanation/architecture.md) for the why.

## Quick start (local dev)

```sh
bundle install
bundle exec rspec        # the suite — fake upstreams, no engine or model needed
bundle exec rubocop      # the linter/formatter gate

# run it (needs an engine + model on this machine — see the tutorial)
PORT=3001 bundle exec ruby bin/space-inference-gateway
```

For an end-to-end first run (venv, model, gateway, a real request) start
with the **tutorial**.

## Documentation

Organized by the [Diátaxis](https://diataxis.fr) framework:

| If you want to… | Read |
|---|---|
| Learn by doing — first end-to-end run | [Tutorial](docs/tutorial.md) |
| Install the dependencies (brew, mise, venvs, tensorfold) | [How-to: install dependencies](docs/how-to/install-dependencies.md) |
| Deploy on the studio (Ansible + launchd + Caddy) | [How-to: deploy on the studio](docs/how-to/deploy-on-the-studio.md) |
| Point clients (pi, opencode) at it | [How-to: connect clients](docs/how-to/connect-clients.md) |
| Add a model, pick an engine, tune concurrency | [How-to: add & tune models](docs/how-to/add-and-tune-models.md) |
| Look up an endpoint, status code, or streaming rule | [Reference: HTTP API](docs/reference/http-api.md) |
| Look up an env var or registry key | [Reference: configuration](docs/reference/configuration.md) |
| Look up a metric or wire up scraping | [Reference: metrics](docs/reference/metrics.md) |
| Understand the design and the trade-offs | [Explanation: architecture](docs/explanation/architecture.md) |
| See what landed and what's open | [ROADMAP](ROADMAP.md) |

## Status

Deployed and working: TLS-terminated local inference that pi and opencode
consume with no per-client workarounds. The gateway supervises the engine
child directly — today the default alias is an mlx-vlm arm and the fleet's
recent work runs on tensorfold; nothing else is in the serving path.
