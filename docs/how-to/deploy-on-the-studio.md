# How-to: deploy on the studio

Run the gateway on `studio.slush.systems` under launchd: a runtime checkout
and one user agent with `KeepAlive`. User-level — no root — and no
automation: a clone, a plist, and that's it. The
[dependencies](install-dependencies.md) must exist first.

## 1. The runtime checkout

```sh
git clone https://github.com/jetpks/space-inference-gateway.git ~/src/space-inference-gateway
cd ~/src/space-inference-gateway && bundle install
```

## 2. The launcher

`run-gateway.sh` at the repo root comes with the checkout — nothing to
write:

```sh
#!/bin/bash
export PORT=9292
RUBYBIN="$HOME/.local/share/mise/installs/ruby/4.0/bin"
export PATH="$RUBYBIN:/opt/homebrew/bin:/usr/sbin:/sbin:/usr/bin:/bin"
cd "$(dirname "$0")" || exit 1
exec env -u RUBYOPT bundle exec ruby bin/space-inference-gateway
```

Every line earns its place: launchd provides no login shell, so the mise
Ruby (`4.0` is the prefix symlink — stable across patch releases) and
Homebrew go on `PATH` explicitly; `cd "$(dirname "$0")"` lands in the
checkout wherever it lives, so the same script works by hand; `env -u
RUBYOPT` clears any inherited `RUBYOPT`; and `PORT=9292` is the only
[env var](../reference/configuration.md#environment-variables) production
sets — every other one runs at its code default.

## 3. The launchd agent

`~/Library/LaunchAgents/com.slushsystems.space-inference-gateway.plist`
(plists take literal absolute paths — `~` is not expanded):

```xml
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>com.slushsystems.space-inference-gateway</string>
  <key>ProgramArguments</key>
  <array>
    <string>/bin/bash</string>
    <string>/Users/eric/src/space-inference-gateway/run-gateway.sh</string>
  </array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>StandardOutPath</key><string>/Users/eric/Library/Logs/space-inference-gateway.log</string>
  <key>StandardErrorPath</key><string>/Users/eric/Library/Logs/space-inference-gateway.log</string>
</dict>
</plist>
```

Register it once:

```sh
mkdir -p ~/Library/Logs ~/Library/LaunchAgents
launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/com.slushsystems.space-inference-gateway.plist
```

`bootstrap` refuses if the agent is already loaded — that's fine; it means a
previous boot registered it, and `KeepAlive` has been keeping it up.

## What ends up running

| | |
|---|---|
| label | `com.slushsystems.space-inference-gateway` |
| runs | `~/src/space-inference-gateway/run-gateway.sh` |
| listens | `127.0.0.1:9292` |
| log | `~/Library/Logs/space-inference-gateway.log` |
| engine children | `~/Library/Logs/space-inference-gateway/<alias>.log` |

Orphan cleanup needs no launcher help: the supervisor reaps any stale
listener on the engine port before its first spawn, and the gateway tears
its engine child down on SIGTERM/SIGINT. The gateway itself is plain HTTP on
loopback; whatever terminates TLS in front of it has to stream responses
unbuffered, or SSE completions arrive in bursts or not at all — the one
requirement the gateway places on its fronting proxy.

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

- **Update.** `bundle install` is load-bearing and must run *before* the
  restart — a checkout whose gems the running process hasn't loaded will
  crash-loop under `KeepAlive`:

  ```sh
  cd ~/src/space-inference-gateway && git pull && bundle install
  launchctl kickstart -k gui/$(id -u)/com.slushsystems.space-inference-gateway
  ```

- **Restart** (the escape hatch when nothing changed):

  ```sh
  launchctl kickstart -k gui/$(id -u)/com.slushsystems.space-inference-gateway
  ```

- **Stop it, and keep it stopped.** `KeepAlive` means a killed gateway
  respawns instantly and lazily reloads an engine on the next request —
  wrong while measuring a model that can exhaust memory. The
  [launchd-vs-nohup](../reference/configuration.md#launchd-vs-nohup) recipe
  in the configuration reference covers bootout/disable and running the
  same launcher under `nohup`.

- **Logs.** Gateway stdout/stderr:
  `~/Library/Logs/space-inference-gateway.log`. Each engine child gets its
  own file: `~/Library/Logs/space-inference-gateway/<alias>.log` (dots in
  the alias become underscores — spawn output, model load progress,
  per-request engine logs).

- **Swap the served model.** `POST /v1/load` with any registered alias; the
  supervisor stops the running child (verified), spawns the new one, and
  gates on `/health`. Every alias shares port 8080 — this is a swap, never a
  second concurrent engine. Swap while a generation is in flight and you get
  a `409 model_busy`.

## Common pitfalls

- **`launchctl` answers `125: Domain does not support specified action`.**
  The `gui/$(id -u)` domain is only reachable from a login-session shell;
  an SSH session or agent context can't address it. Run `launchctl` from a
  terminal on the box.
- **Orphaned engine child holding `:8080` after a hard crash.** Handled
  automatically: the supervisor reaps any pre-existing listener on the engine
  port (via `lsof`, engine-agnostic) before its first spawn, and confirms the
  port is released before starting a successor. If you ever see a persistent
  502 anyway, check `lsof -i tcp:8080` by hand.
- **First request hangs a minute or more.** That's the lazy engine spawn
  plus the `/health` readiness poll — up to the model's readiness budget:
  120 s default, 600 s for the 100 GB-class mlx-vlm arms, 900 s for the
  flash-next fleet (whose cold load is a minute even from a warm page cache).
  Preload with `POST /v1/load` after a restart.
- **A `tf-` alias 504s on every load after a TensorFold upgrade.** TensorFold
  checks quant mode and tensor shape at *serve* time (`tensorfold info`
  validates only the index), and the registry's `tf-` arms are qualified
  against specific TF releases. Read the alias's comment block in
  `config/models.yml` and the engine log; the usual fix is `tensorfold pull`
  of the repack the comment names, or rolling TF back to the qualified
  release.
