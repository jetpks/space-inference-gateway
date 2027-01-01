# How-to: connect pi and opencode

Point your clients at the deployed gateway. The gateway speaks the OpenAI
wire (`/v1/chat/completions`); the client of record is **pi**, and opencode
works the same way. This is laptop-side work. It assumes the gateway is
[deployed behind Caddy](deploy-on-the-studio.md) at
`https://studio.slush.systems`.

## Why a loopback shim (the one-paragraph version)

macOS's Local Network privacy gate blocks signed CLI binaries (`pi`,
`opencode`) from connecting to a **private LAN IP** — and the studio resolves
to one. The block keys on the destination IP and on the binary's identity, so
no hostname or TLS trick gets `pi` itself onto the LAN. The escape:
**loopback is exempt**, and **Apple's `/usr/bin/python3` is exempt** from the
LAN gate. So the clients talk plaintext to `127.0.0.1`, and a tiny Python
forwarder running under the system interpreter carries the bytes over TLS to
the studio. Full reasoning in the
[architecture explanation](../explanation/architecture.md#the-tcc-gate).

```
pi / opencode → 127.0.0.1:3001 → forward_tls.py ─TLS→ studio.slush.systems:443 → Caddy → gateway
```

## 1. Install the loopback TLS shim

`forward_tls.py` is an HTTP-aware, stdlib-only async forwarder. It frames each
request/response (Content-Length / chunked / read-until-close), keeps the
connection alive, streams SSE, and **rewrites the request `Host:` header** to
`studio.slush.systems` (Caddy needs it — see the deploy pitfalls).

> The script is not yet vendored in this repo (a
> [roadmap](../../ROADMAP.md) item) — copy it from your existing install or
> from wherever you keep it.

Install it where the launcher expects it:

```sh
mkdir -p ~/.config/local-proxy
cp forward_tls.py ~/.config/local-proxy/forward_tls.py
```

It takes `<listen-port> <upstream-host> <upstream-port>` and must be run with
the system Python:

```sh
/usr/bin/python3 ~/.config/local-proxy/forward_tls.py 3001 studio.slush.systems 443
```

You won't normally run it by hand — the fish functions below start it on demand.

## 2. The fish functions

Three small functions wire it together. Drop them in
`~/.config/fish/functions/`.

**`ensure-local-proxy.fish`** — starts the shim if `127.0.0.1:3001` isn't
already listening:

```fish
function ensure-local-proxy --description 'Ensure the loopback->studio TLS forwarder is up'
    set -l proxy_py /Users/eric/.config/local-proxy/forward_tls.py
    set -l proxy_log /Users/eric/.config/local-proxy/proxy.log
    set -l listen 3001
    if not nc -z 127.0.0.1 $listen 2>/dev/null
        echo "ensure-local-proxy: starting 127.0.0.1:$listen -> tls://studio.slush.systems:443" >&2
        nohup /usr/bin/python3 $proxy_py $listen studio.slush.systems 443 >>$proxy_log 2>&1 &
        disown
        for x in 1 2 3 4 5 6
            nc -z 127.0.0.1 $listen 2>/dev/null; and break
            sleep 0.5
        end
    end
end
```

**`pi-local.fish`** — runs pi against the gateway's OpenAI surface:

```fish
function pi-local --description 'Run pi against the local inference gateway'
    ensure-local-proxy
    env OPENAI_BASE_URL=http://127.0.0.1:3001/v1 \
        OPENAI_API_KEY=local-proxy \
        pi $argv
end
```

The API key is a dummy — the VLAN plus TLS is the security boundary, not a
bearer token (see [non-goals](../explanation/architecture.md#non-goals-deliberately-out-of-scope)).

Two operational notes for any client pointed at the gateway:

- **Pin every tier to one alias.** The supervisor is single-flight: distinct
  aliases share port 8080 and swap the child process (seconds to a minute
  each, and the running model's prompt cache goes cold). Letting a
  background classifier or subagent tier land on a different alias thrashes
  the supervisor mid-session. An unregistered alias is a `404`, not a silent
  fallback, so an unmapped tier fails loudly — which is the point.
- **The Anthropic surface is gone.** The de-anthropic modernization removed
  `/v1/messages`; the gateway serves the OpenAI wire only. Anthropic-protocol
  clients (claude code and friends) need a translation proxy in front, or a
  client that speaks OpenAI natively.

**`opencode-local.fish`** — runs opencode (which reads its base URL from
`opencode.jsonc`) with the shim guaranteed up:

```fish
function opencode-local --description 'Run opencode against the local inference gateway'
    ensure-local-proxy
    command opencode $argv
end
```

## 3. Point opencode at the gateway

opencode reads its provider base URL from config, not the environment. In your
`opencode.jsonc`, point the local provider's `baseURL` at the shim:

```jsonc
{
  "provider": {
    "local": {
      "options": { "baseURL": "http://127.0.0.1:3001/v1" }
    }
  }
}
```

opencode then hits `127.0.0.1:3001/v1/chat/completions`, which the shim
carries to the studio. Use whatever alias you've registered — the default
alias is `qwen3.8-27b-mxfp8-concurrent1`; the flash-next fleet
(`tf-qwen3.8-flash-next-4bit` and its `parallel*` siblings) is the current
tensorfold serving point. Since 2026-09-01 an unregistered id is a `404`,
not a silent fallback — name an alias `GET /v1/models` lists (see the
[HTTP API reference](../reference/http-api.md#model-resolution)).

## 4. Use it

```sh
pi-local                                      # interactive pi on local inference
pi-local -p "What is 17 times 23?"            # one-shot
opencode-local                                # opencode on local inference
```

Reasoning shows up separated (`reasoning_content` deltas), with no
client-side parse errors.

## Troubleshooting

- **`Connection refused` on 3001.** The shim isn't up. Run `ensure-local-proxy`
  and check `~/.config/local-proxy/proxy.log`.
- **Empty replies / 200 with no body.** The `Host` header isn't being rewritten
  — make sure you're on `forward_tls.py`, not a raw byte-pipe forwarder.
- **`pi` hangs or is blocked reaching the LAN.** You bypassed the shim
  (pointed `OPENAI_BASE_URL` at the studio directly). It must point at
  `127.0.0.1:3001`; only `/usr/bin/python3` may cross the LAN gate.
- **`404 model_not_found`.** The client named an alias the registry doesn't
  have — a typo, or a tier pinned to a retired alias. `curl
  https://studio.slush.systems/v1/models` is the list.
- **`429 at_capacity`.** The alias is at its `max_streams` and either has no
  `wait_depth` or its queue is full. Either wait, or pin the tier to an
  alias that declares a queue.
- **TLS/cert errors.** Check the cert at the edge:
  `curl -sv https://studio.slush.systems/v1/models`. If the cert is bad, look
  at `~/Library/Logs/caddy.log` on the studio (ACME/DNS-01).
