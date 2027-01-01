# How-to: connect pi and opencode

Point your clients at the gateway. It speaks the OpenAI wire
(`/v1/chat/completions`); the client of record is **pi**, opencode works the
same way, and any OpenAI-compatible client will too. This is client-side
configuration only. It assumes the gateway is
[deployed](deploy-on-the-studio.md) at `https://studio.slush.systems`, or
running locally at `http://localhost:3001` (the tutorial's base URL).

No authentication: the gateway ignores any API key sent. The VLAN plus TLS
is the boundary, not a bearer token (see
[non-goals](../explanation/architecture.md#non-goals-deliberately-out-of-scope)).

## 1. pi

pi reads `OPENAI_BASE_URL` and `OPENAI_API_KEY` from the environment:

```sh
export OPENAI_BASE_URL=https://studio.slush.systems/v1
export OPENAI_API_KEY=local          # a dummy — the gateway ignores it
pi
```

A fish function keeps it out of the rest of your shell:

```fish
function pi-local --description 'Run pi against the local inference gateway'
    env OPENAI_BASE_URL=https://studio.slush.systems/v1 \
        OPENAI_API_KEY=local \
        pi $argv
end
```

## 2. opencode

opencode reads its provider base URL from config, not the environment. In
your `opencode.jsonc`, point the local provider's `baseURL` at the gateway:

```jsonc
{
  "provider": {
    "local": {
      "options": { "baseURL": "https://studio.slush.systems/v1" }
    }
  }
}
```

opencode then hits `/v1/chat/completions` on the gateway directly.

## 3. Name a registered alias

Clients send a `model` field, and the gateway resolves it **strictly**: an
unregistered alias is a `404 model_not_found`, never a silent fallback (see
[model resolution](../reference/http-api.md#model-resolution)). Use an alias
`GET /v1/models` lists — the default alias is
`qwen3.8-27b-mxfp8-concurrent1`; the flash-next fleet
(`tf-qwen3.8-flash-next-4bit` and its `parallel*` siblings) is the current
tensorfold serving point.

**Pin every tier to one alias.** The supervisor is single-flight: distinct
aliases share port 8080 and swap the child process (seconds to a minute
each, and the running model's prompt cache goes cold). Letting a background
classifier or subagent tier land on a different alias thrashes the
supervisor mid-session — or, while a generation is in flight, gets a
`409 model_busy`. An unmapped tier fails loudly, which is the point.

**The Anthropic surface is gone.** The gateway serves the OpenAI wire only;
`/v1/messages` is a `404`. Anthropic-protocol clients (claude code and
friends) need a translation proxy in front, or a client that speaks OpenAI
natively.

## 4. Use it

```sh
pi-local                                      # interactive pi on local inference
pi-local -p "What is 17 times 23?"            # one-shot
opencode                                      # opencode on local inference
```

Reasoning shows up separated (`reasoning_content` deltas), with no
client-side parse errors.

## Troubleshooting

Start with the gateway itself — if this answers, the problem is client
configuration:

```sh
curl -s https://studio.slush.systems/v1/models | jq
```

- **Can't connect.** The gateway — or whatever fronts it — is down. On the
  studio:
  `launchctl print gui/$(id -u)/com.slushsystems.space-inference-gateway | grep state`.
- **`404 model_not_found`.** The client named an alias the registry doesn't
  have — a typo, or a tier pinned to a retired alias. `/v1/models` is the list.
- **`429 at_capacity`.** The alias is at its `max_streams` and either has no
  `wait_depth` or its queue is full. Either wait, or pin the tier to an
  alias that declares a queue.
- **`409 model_busy`.** A request named a different alias than the one
  serving while a generation was in flight. Pin every tier to one alias.
