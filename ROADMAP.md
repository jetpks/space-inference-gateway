# ROADMAP

## Recently landed (context)

- **Loopback shim retired (unused as of 2027-01).** The laptop-side
  `forward_tls.py` — a stdlib-only Python forwarder that exploited the macOS
  Local Network privacy gate's exemptions (loopback destinations and
  Apple-platform binaries) to carry `pi`/`opencode` traffic across the VLAN —
  is no longer used; clients connect to the gateway's URL directly. Its
  how-to, the architecture explanation's TCC-gate section, and the open item
  to vendor it went with it.
- **2026-12 — tensorfold fleet.** The `tensorfold` engine (Zig, serves MLX
  checkpoints from the HF cache with no Python) joined the supervisor's
  engine set (2026-11-21) and became the current serving frontier: the
  flash-next arms (default `tf-qwen3.8-flash-next-4bit` on the TFQ-Balanced
  repack, 262k context, 24 GiB prompt cache), the measured parallel-decode
  ladder (`parallel2`/`parallel4-131k`/`parallel8-64k`/`parallel16-32k`,
  2026-12-02), and the Qwen4-35B-A3B arms (TF 1.4.2, 2026-12-11).
  `TensorfoldFlags` owns that engine's argv vocabulary and rejects other
  engines' keys at load; `OaiNormalizer` forwards TF's runtime-metadata
  object verbatim.
- **2026-11-30 — guarded wait queue (I11).** An alias that declares
  `wait_depth` holds streaming requests beyond `max_streams` in a bounded
  FIFO — `200` + keepalives up front, mint-on-release inside the gate,
  abandoned/drained/expired outcomes in `sig_wait_*`. Default 0 keeps the
  prompt 429 for every alias that doesn't opt in.
- **2026-11-28 — admission + per-stream isolation (the shakedown).**
  `max_streams` (default 1) replaced the silent queue-behind-the-stream
  with a prompt `429 at_capacity`; generation bookkeeping became a token →
  alias map (self-healing on teardown); every stream got a private
  `RawCompletionsStreamer::Session` (pipe, drain task, client) after
  cross-wired state and a pool-drain wait wedged teardown. Ruby 4.0.10
  floor (4.0.9 vulnerable, refused by the gemspec).
- **2026-10 — single wire.** The synthesized second-wire layer — the
  Anthropic `/v1/messages` surface, its normalizer, request translation,
  token-count estimate, and error-relay arms, plus the now-redundant
  per-client metric label — is removed entirely (decision record: BRIEF
  §2). pi is the client of record and speaks the OpenAI wire. Future
  second-wire support would be a `fast-messages` sibling gem, not in-gateway
  synthesis.
- **2026-10 — fast-completions raw surface (I06/BRIEF §3).** The streaming
  leg rides `Client#raw_stream`: one SSE codec with pi, no chat
  accumulation, no auto-retry, parameterized TTFB + inactivity watchdog.
- **2026-09-01 — strict model resolution.** Unknown alias → `404
  model_not_found`, absent → `400`. The old serve-whatever-is-running
  fallback was a measurement hazard (a sweep written against the wrong
  weights) and rested on a premise clients had already outgrown.
- **2026-08-05 — single-flight swap + wedge-proof supervision (I01/I02).**
  Engine transitions (active/busy check, swap, generation reservation) are
  atomic behind one gate, closing the swap TOCTOU and the cross-alias
  busy-guard race. Kills are verified (TERM→KILL, bounded waits, port
  confirmed released); the supervisor reaps stale listeners on its engine
  port itself (`lsof`, engine-agnostic — the launcher's optiq-only `pkill`
  is gone); the zombie watchdog also feeds from buffered (non-stream)
  requests; the bin traps SIGTERM/SIGINT and tears the engine down on exit;
  big models get per-model `readiness_timeout` budgets.
- **2026-08 — inference telemetry.** Prometheus `/metrics` with generation
  phases, TTFT, verbatim usage; Grafana dashboard in `deploy/observability/`.
- **2026-07 — engine re-home: llama.cpp → mlx/optiq, then mlx-vlm.** The
  gateway began supervising `mlx_lm.server` and `optiq serve` (both
  OpenAI-HTTP upstreams) and synthesized a second client wire on top of them
  (removed 2026-10). mlx-vlm followed as the workhorse for thinking and
  vision models. `ErrorRelay::Oai` and the `spec/fixtures/llamacpp/`
  captures were deliberately retained so a future llama-server registry
  entry works again without archaeology.
- **2026-07 — Ansible deploy.** `deploy/run.sh` → `ansible-pull` replaced the
  rsync + manual-launchctl workflow. See
  [deploy/ansible/README.md](deploy/ansible/README.md).

## Open

- **TensorFold is outside the playbook.** `brew install
  ashhart/tensorfold/tensorfold` is a manual step on a new box and a manual
  upgrade; the `tf-` arms are qualified against specific TF releases (the
  registry comments say which). The playbook should install it and the
  registry (or a role default) should pin the release.
- **Gemspec `spec.files` omits `config/models.yml`** even though
  `ModelRegistry::DEFAULT_CONFIG_PATH` points into the gem. Harmless while we
  run from a checkout; wrong the day the gem is installed standalone.
- **`ADVERTISED_MODEL` is vestigial.** Under strict resolution the response
  `model` is always the request's registered alias; the constant is read
  but never reaches a 2xx body. Remove it (and the `effective_model`
  fallback) once nothing external sets it.
- **The `mlx` engine has no registered user.** `~/.venv-vllm-metal` is
  provisioned by the playbook for an engine with zero aliases. Keep it
  (it's the fallback for architectures mlx-vlm doesn't implement) or drop
  the venv from the playbook — but decide.
- **No context-window knob outside tensorfold.** The llama.cpp-era `ctx`/
  `parallel` tuning has no mlx/optiq analogue exposed in the registry;
  `extra_args` is the escape hatch. Tensorfold has `context:`. Add
  first-class keys elsewhere if a real need shows up.
- **Shared fixture-path constant.** The normalizer spec defines a top-level
  `LLAMACPP_FIXTURE_PATH`; harmless, but hoist to a shared spec helper if
  another spec ever needs it.
