# How-to: add and tune models

Register a new model, pick the right engine, tune what the engine and the
gateway each control, and roll it out. The registry is
[`config/models.yml`](../../config/models.yml); the alias key is what clients
pass in the request's `model` field, what `GET /v1/models` lists, and what
responses echo back. The full key schema lives in the
[configuration reference](../reference/configuration.md#the-model-registry).

## Pick the engine

Four engines, one supervisor. Pick by what the checkpoint is:

| Engine | Use it when | `venv:` is |
|---|---|---|
| `tensorfold` | an MLX-format checkpoint you want served with no Python — fastest decode on the box, `reasoning_content` native, but it qualifies checkpoints per release (check the registry's loader findings before assuming one loads) | the `tensorfold` binary |
| `mlx-vlm` | the default choice for thinking and vision models; continuous batching, speculative decoding, APC prompt cache, `thinking_budget` | the `mlx_vlm.server` console script |
| `optiq` | a single dense model you want multi-token prediction on | the `optiq` binary |
| `mlx` | a plain text model mlx-vlm doesn't implement the architecture for | the Python interpreter |

Every alias shares port 8080 and the supervisor is single-flight: loading
any one *is* unloading another. An engine's keys are its own — a
tensorfold alias carrying `apc_enabled` or `mtp` fails at registry load
(`TensorfoldFlags::UNSUPPORTED_KEYS`), because tensorfold would silently
drop them.

## Add a tensorfold model

```yaml
models:
  tf-my-model:                               # the tf- prefix is convention; the key IS the served name
    engine: tensorfold
    model: TensorFold/Some-Model-MLX-4bit    # an MLX checkpoint; pull repacks with `tensorfold pull`
    port: 8080
    venv: /opt/homebrew/bin/tensorfold
    enable_thinking: true                    # --thinking; false → --no-thinking; absent → the template's default
    supports_reasoning: true
    max_tokens: 32768                        # --max-tokens: the child's default reply limit
    max_num_seqs: 1                          # --parallel: TF's `auto` asks for 8 — pin 1 for the single-stream point
    context: 262144                          # --context: prompt + reply window
    readiness_timeout: 900                   # cold loads are a minute or more at this size
    extra_args: ["--prompt-cache-gib", "24"]
    env:
      FLASHNEXT_LOAD_LIMIT_GB: "120"         # decimal GB — TF's reports are GiB; see the units note below
```

The `tf-` prefix exists so an unprefixed mlx-vlm twin of the same weights
can coexist for head-to-head comparison; it is not required. What *is*
required is that the key is the served name: the gateway forwards the alias
unrewritten and TensorFold answers only for names it serves (`--name`).

Two tensorfold-specific things to know before you trust a number:

- **`tensorfold info` validates only the index.** Quant mode and tensor
  shape are checked at *serve* — a checkpoint can list fine and refuse to
  load with `BadAffine`, `UnqualifiedQwenShape`, `UnsupportedQuantization`,
  or `NoSafetensors`. Probe with a headless `tensorfold serve` on a spare
  port before registering; the registry's `tf-` block records which cached
  community checkpoints failed which way.
- **`FLASHNEXT_LOAD_LIMIT_GB` is decimal gigabytes**, while TF's own reports
  are GiB. `120` is a 111.8 GiB budget. The wired limit stays the real,
  untouched bound; the env var only raises TF's conservative 70 %-of-RAM
  admission policy.

## Add an mlx-vlm model

```yaml
models:
  my-mlx-vlm-model:
    engine: mlx-vlm
    model: mlx-community/Some-Model-4bit      # HF repo id, passed to --model verbatim
    port: 8080
    venv: ~/.venv-mlx-vlm/bin/mlx_vlm.server   # the console script, NOT a python interpreter
    enable_thinking: true
    supports_reasoning: true
    max_num_seqs: 1
```

Then decide three things:

**1. Does it reason, and how does its template say "off"?** mlx-vlm splits
thinking server-side for `<think>`-style and `<|think|>`-style templates
alike, so `supports_reasoning: true` (the default) is right for any thinking
model. If it's a plain instruct model whose chat template emits content only
(`devstral-small-2-24b`), set `supports_reasoning: false` so a literal
`<think>` in ordinary output isn't misclassified.

If the model takes a `reasoning_effort`, declare what its **template**
accepts — not OpenAI's vocabulary. mlx-vlm passes the field straight into
`apply_chat_template`; Qwen3.8-Flash-Next raises on anything but
`xhigh`/`medium`/`low`, turning a stock client's `"high"` into a 500:

```yaml
    reasoning_effort: medium                  # the fallback
    reasoning_effort_values: [xhigh, high, medium, low]
```

Test the vocabulary rather than assuming it. Muse Glimmer, for instance,
renders "Reasoning strength: <v>." unconditionally — `none` is not an off
mode and `max` is an untrained rung, so its aliases list neither.

**2. Does thinking need a budget?** Left unbounded, a thinking model can
spend the whole reply inside the think block. `thinking_budget` forces the
close tag once the thinking span exceeds it, leaving the answer unbounded:

```yaml
    thinking_budget: 4096                    # environment-only on mlx-vlm (no CLI flag)
    max_tokens: 32768                        # engine default when the client omits it — mlx's 2048 starves thinking models
```

`thinking_budget` and `draft_model` are mutually exclusive per request on
mlx-vlm — pick one. The default alias runs a drafter; the `-concurrent4`
twin runs a budget.

**3. Do you want a prompt cache?** APC is environment-only and silently off
unless both keys are set:

```yaml
    apc_enabled: true
    apc_exact_cache_entries: 4               # 2 snapshots × concurrent conversations; the ceiling is memory, not slots
```

Undersizing degrades to a 0 % hit rate silently; oversizing at depth
exhausts Metal memory mid-decode. Size it to the alias's own `max_num_seqs`.

## Add an optiq or mlx model

```yaml
models:
  my-optiq-model:
    engine: optiq
    model: mlx-community/Some-Model-OptiQ-4bit
    port: 8080
    venv: ~/.venv-optiq/bin/optiq             # NB: the optiq BINARY, not a python
    mtp: true                                  # multi-token prediction
    mtp_depth: 2
    max_concurrent: 8
  my-mlx-model:
    engine: mlx
    model: mlx-community/Some-Model-4bit
    port: 8080
    venv: ~/.venv-vllm-metal/bin/python       # the interpreter that runs mlx_lm.server
    decode_concurrency: 32
    prompt_concurrency: 8
```

Note the `venv` asymmetry: for mlx it's a Python interpreter (the supervisor
runs `<venv> -m mlx_lm.server …`); for optiq it's the optiq binary itself
(`<venv> serve …`). The supervisor always adds `--no-auth` for optiq.

The `mlx` engine has one quirk the others don't: mlx_lm 0.31.3 has a bug
where the `eos_token_id`-based stop doesn't fire for some tokenizers —
observed with Llama-3.3-tokenizer models, which generate straight past
`<|eot_id|>`. String-based stop detection is unaffected, so inject the eos
token as an explicit stop sequence:

```yaml
    stop_tokens:
      - <|eot_id|>
```

The gateway merges `stop_tokens` into every request's `stop` field
(de-duplicated) for that model.

## Know the model-field semantics per engine

- **mlx and mlx-vlm validate the request's `model` field** against what they
  loaded — and try to *fetch unknown names from Hugging Face*. So the gateway
  rewrites the field to the entry's HF repo id before forwarding; your alias
  never reaches the engine.
- **optiq's single-model mode accepts any value** — the field is a label, no
  rewrite needed.
- **tensorfold is served under the alias** (`--name <alias>`), and the
  gateway forwards the alias unrewritten. Rename an alias and every client
  pinned to it gets a 404 — alias keys are load-bearing.

## Tune concurrency — two layers, both must agree

Concurrency is controlled in two places and the lower one wins:

| Layer | Key | Meaning |
|---|---|---|
| **gateway** | `max_streams` | how many in-flight generations the gateway admits for this alias (default 1); beyond it, `429 at_capacity` |
| **gateway** | `wait_depth` | how many *streaming* requests may wait in FIFO beyond `max_streams` before the 429 (default 0 — no queueing) |
| **gateway** | `wait_timeout_s` | bound on each hold (default 900) |
| tensorfold | `max_num_seqs` | `--parallel`: active request cap. **On Metal, `--parallel ≥ 2` splits the decode round across streams** — a lone stream is full-rate, each of N concurrent streams decodes at roughly 1/N, aggregate caps ~+10 % over serial |
| tensorfold | `context` | prompt + reply window; each parallel stream wires its own KV session against the load limit, so context buys streams (262k → 2, 131k → 4, 64k → 8, 32k → 16) |
| mlx-vlm | `max_num_seqs` | continuous-batch width |
| mlx-vlm | `draft_model`, `draft_kind` | speculative decoding (MTP / DFlash / Eagle3 drafter) — competes with batching for compute slack |
| mlx-vlm | `apc_*` | prompt cache |
| optiq | `max_concurrent`, `mtp`, `mtp_depth` | total concurrent requests; multi-token prediction |
| mlx | `decode_concurrency`, `prompt_concurrency`, `prompt_cache_size` | parallel decode / prefill slots |
| all | `readiness_timeout` | per-model readiness budget in seconds (default 120); 600 for the 100 GB-class arms, 900 for flash-next |
| all | `extra_args` | verbatim extra argv for anything else |

**`max_streams` must match `max_num_seqs`** on a multi-stream arm or the
gateway serializes at 1 before the engine ever sees the overlap. Raise
`max_streams` *only* with an engine that actually serves the overlap — the
children, not the gateway, remain the real concurrency limit. The registry's
flash-next ladder is the worked example: each arm pins `max_streams`,
`wait_depth`, and `max_num_seqs` to the same N for its context budget.

Current practice from the registry: mlx-vlm arms run `max_num_seqs: 1` (the
default alias) or `4` (the `-concurrent4` batch twin); tensorfold flash-next
arms run the measured `--parallel` ladder above; `wait_depth` is declared on
the flash-next and Qwen4 arms so a second conversation waits its turn rather
than getting a 429.

## Roll it out

```sh
bundle exec rspec                      # the registry is loaded by the suite; typos surface here
git commit -am 'registry: add my-model'
git push
```

Then on the studio, update the runtime checkout and restart (the
[deploy how-to](deploy-on-the-studio.md#operating-it)):

```sh
cd ~/src/space-inference-gateway && git pull && bundle install
launchctl kickstart -k gui/$(id -u)/com.slushsystems.space-inference-gateway
```

(Local escape hatch: edit `~/src/space-inference-gateway/config/models.yml`
on the studio and kickstart — but a later `git pull` that touches the file
will refuse rather than overwrite it. Commit registry changes instead.)

## Verify

```sh
curl -s https://studio.slush.systems/v1/models | jq            # alias listed?
curl -s -X POST https://studio.slush.systems/v1/load \
  -H 'content-type: application/json' -d '{"model":"my-model"}'
```

Watch the child boot in
`~/Library/Logs/space-inference-gateway/my_model.log` on the studio (dots
become underscores). First load of an uncached model downloads from HF and
will likely 504 the readiness gate — pre-fetch with `hf download <repo-id>`
(or `tensorfold pull` for TF repacks), or let the download finish and load
again. Then send a real generation and check the reasoning separation looks
right for your `supports_reasoning` choice. The active model is also visible
in the metrics: `sig_active_model_info{alias="my-model",engine="mlx-vlm"} 1`.

## Change the default

The `default:` key at the top of the registry names the alias served when a
request names *it* and nothing is running yet — the lazy-load path for that
one alias. (It is **not** a fallback for unknown names; those are a 404.)
Point it at whatever the studio should wake up serving.
