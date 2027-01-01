# How-to: deploy on the studio

Deploy the gateway on `studio.slush.systems` (macOS, user-level launchd —
no root, no `become`). The whole deploy is one Ansible playbook; the
[manual prerequisites](install-dependencies.md) (Homebrew packages,
TensorFold) must exist first.

## Deploy

```sh
# from anywhere, no checkout needed:
ssh eric@studio.slush.systems 'bash -s' < deploy/run.sh

# or on the studio, from a clone:
./deploy/run.sh
```

That's the entire procedure — edit config, commit, push, run it again to
roll out. Details of the machinery are in
[deploy/ansible/README.md](../../deploy/ansible/README.md); the short version:

- `deploy/run.sh` wraps **`ansible-pull`**, which clones the repo into a fresh
  temp checkout and runs the playbook from *there* — not from
  `~/src/space-inference-gateway`, which the playbook itself updates
  (avoiding the self-modifying-playbook problem).
- Concurrent runs are serialized by an atomic-`mkdir` lock at
  `~/.deploy-run.lock` (macOS has no `flock(1)`); a dead holder's lock is
  reclaimed automatically.
- A small controller venv (`~/.venv-ansible`) is bootstrapped on first run —
  Homebrew's Pythons are PEP-668 externally-managed, so the modules ansible
  needs (`packaging`, `virtualenv`) get their own interpreter.
- `force_handlers = True`: a mid-run failure still flushes restarts rather
  than leaving stale config running.
- Overrides: `GATEWAY_REPO=…` for the repo URL, `ANSIBLE_EXTRA='-e k=v'` for
  extra vars.

An apply converges, in order: Homebrew `PATH` in `~/.zprofile` → Ruby 4.0
via mise (resolves to the `.ruby-version` floor, 4.0.10) → git pull of
`~/src/space-inference-gateway` → **`bundle install`** (load-bearing: always
before a gateway restart) → engine venvs (`~/.venv-optiq`,
`~/.venv-vllm-metal`, `~/.venv-mlx-vlm`) → HF cache dir and the MTP drafter
pre-fetch → gateway launchd agent. Restarts only fire on change, via
handlers. (The playbook then also provisions a TLS reverse proxy in front of
the gateway on `:443`; that is the proxy's concern and is documented only in
the playbook's README.)

## What ends up running

One launchd user agent, `RunAtLoad` + `KeepAlive`:

| | |
|---|---|
| label | `com.slushsystems.space-inference-gateway` |
| runs | `~/src/space-inference-gateway/run-gateway.sh` |
| listens | `127.0.0.1:9292` |
| log | `~/Library/Logs/space-inference-gateway.log` |

**`run-gateway.sh`** (templated by the playbook) puts the mise Ruby and
Homebrew on `PATH` explicitly (launchd provides no login shell), exports
`PORT=9292`, and `exec env -u RUBYOPT bundle exec ruby bin/space-inference-gateway`.
Only `PORT` is set — every other [env var](../reference/configuration.md)
runs at its code default in production. Orphan cleanup needs no launcher
help: the supervisor reaps any stale listener on the engine port before its
first spawn, and the gateway tears its engine child down on SIGTERM/SIGINT.

The gateway itself is plain HTTP on loopback. Whatever terminates TLS in
front of it has to stream responses unbuffered — SSE completions will
otherwise arrive in bursts or not at all — and that is the one requirement
the gateway places on its fronting proxy.

## Verify

Direct, on the studio:

```sh
curl -s http://127.0.0.1:9292/v1/models | jq
launchctl print gui/$(id -u)/com.slushsystems.space-inference-gateway | grep state
```

Then from a client, through whatever fronts it:

```sh
curl -s https://studio.slush.systems/v1/models | jq
```

Then take the cold start off the first real request by loading whichever
alias the box should wake up serving:

```sh
curl -s -X POST https://studio.slush.systems/v1/load \
  -H 'content-type: application/json' -d '{"model":"qwen3.8-27b-mxfp8-concurrent1"}'
```

(The registry's `default:` is what a request naming *that* alias gets; an
explicit load is what puts a model in memory before the first client
arrives.)

## Operating it

- **Manual restart** (the escape hatch when you don't want a full apply):

  ```sh
  launchctl kickstart -k gui/$(id -u)/com.slushsystems.space-inference-gateway
  ```

  First-time registration, if the agent was never loaded:
  `launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/com.slushsystems.space-inference-gateway.plist`.

- **Logs.** Gateway stdout/stderr:
  `~/Library/Logs/space-inference-gateway.log`. Each engine child gets its own
  file: `~/Library/Logs/space-inference-gateway/<alias>.log` (dots in the
  alias become underscores — spawn output, model load progress, per-request
  engine logs).

- **Swapping the served model.** `POST /v1/load` with any registered alias;
  the supervisor stops the running child (verified), spawns the new one, and
  gates on `/health`. Every alias shares port 8080 — this is a swap, never a
  second concurrent engine. Swap while a generation is in flight and you get
  a `409 model_busy`.

## Common pitfalls

- **Orphaned engine child holding `:8080` after a hard crash.** Handled
  automatically: the supervisor reaps any pre-existing listener on the engine
  port (via `lsof`, engine-agnostic) before its first spawn, and confirms the
  port is released before starting a successor. If you ever see a persistent
  502 anyway, check `lsof -i tcp:8080` by hand.
- **First request hangs a minute or more.** That's the lazy engine spawn
  plus the `/health` readiness poll — up to the model's readiness budget:
  120 s default, 600 s for the 100 GB-class mlx-vlm arms, 900 s for the
  flash-next fleet (whose cold load is a minute even from a warm page cache).
  Preload with `POST /v1/load` after deploys.
- **A `tf-` alias 504s on every load after a TensorFold upgrade.** TensorFold
  checks quant mode and tensor shape at *serve* time (`tensorfold info`
  validates only the index), and the registry's `tf-` arms are qualified
  against specific TF releases. Read the alias's comment block in
  `config/models.yml` and the engine log; the usual fix is `tensorfold pull`
  of the repack the comment names, or rolling TF back to the qualified
  release.
