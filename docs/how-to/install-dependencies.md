# How-to: install dependencies

What has to exist on each machine before the gateway runs. The reference
deployment is a Mac Studio (`studio.slush.systems`) serving inference, with
laptops as clients. Nothing here is automated — every step is a command run
once by hand. The paths matter: `config/models.yml` names them, so install
where it expects or edit its `venv:` keys to match.

## On the studio

### 1. Homebrew, mise, Ruby

```sh
brew install mise python@3.12
mise use -g ruby@4.0.10      # anything ≥ 4.0.10; 4.0.9 and earlier are vulnerable and the gemspec refuses them
```

`mise` installs the latest 4.0.x and keeps a `4.0` symlink under
`~/.local/share/mise/installs/ruby/` — the path the
[launcher](deploy-on-the-studio.md#2-the-launcher) puts on `PATH`.

### 2. The engines

Each engine is installed on its own; the registry's `venv:` key points at
exactly the path shown.

| Engine | Install | Path the registry expects | Registered users |
|---|---|---|---|
| `mlx-vlm` | `/opt/homebrew/bin/python3.12 -m venv ~/.venv-mlx-vlm` then `~/.venv-mlx-vlm/bin/pip install 'mlx-vlm==0.7.10'` | `~/.venv-mlx-vlm/bin/mlx_vlm.server` | 24 of 36 aliases, including the default |
| `optiq` | `/opt/homebrew/bin/python3.12 -m venv ~/.venv-optiq` then `~/.venv-optiq/bin/pip install 'mlx-optiq==0.3.5'` | `~/.venv-optiq/bin/optiq` | 1 alias |
| `mlx` | `/opt/homebrew/bin/python3.12 -m venv ~/.venv-vllm-metal` then `~/.venv-vllm-metal/bin/pip install 'mlx-lm==0.31.3'` | `~/.venv-vllm-metal/bin/python` | 0 aliases today |
| `tensorfold` | `brew install ashhart/tensorfold/tensorfold` | `/opt/homebrew/bin/tensorfold` | 11 aliases |

Three things to know:

- **mlx-vlm gets its own venv, deliberately.** It resolves its own `mlx-lm`
  and `transformers`; a transitive bump inside a shared venv would put all
  24 aliases that run on it at risk. The `~/.venv-vllm-metal` name is
  historical (it predates the mlx-vlm split) and no alias uses it today —
  but it matches `config/models.yml`, so don't rename one without the other.
- **TensorFold is a Zig binary, not a venv.** It serves MLX checkpoints
  straight from the HF cache with no Python. Upgrade it by hand, and read
  the registry's `tf-` comments first: each arm records the TF release it
  was qualified on (1.3.2 for the first arms, 1.4.2 for the Qwen4-35B MLX
  arms), and TF checks quant mode and tensor shape at *serve* time, so an
  upgrade can turn a working alias into one that 504s on every load.
- **0.7.10 is the mlx-vlm version the normalizer is written against.** Its
  0.7 wire ships every delta key as an explicit `null`; earlier releases
  shaped deltas differently.

### 3. Model artifacts

```sh
mkdir -p ~/.cache/huggingface/hub
```

Engines download from Hugging Face on first load, but the supervisor's
readiness window (120 s default, up to 900 s) won't cover a multi-GB
download — pre-fetch anything big. Two artifacts are worth naming:

```sh
# The default alias's speculative-decoding drafter (--draft-model). A
# drafter that fails to load is SILENT — requests answer at baseline decode
# rather than erroring — so fetch it before the first launch:
~/.venv-mlx-vlm/bin/hf download mlx-community/Qwen3.8-27B-MTP-mxfp8

# The default alias's own checkpoint:
~/.venv-mlx-vlm/bin/hf download mlx-community/Qwen3.8-27B-mxfp8
```

TensorFold's own repacks are pulled with `tensorfold pull <repo-id>`. TF
≥ 1.3.5 also reads what `hf download` put in the hub cache (it resolves the
hub's shared blob store; 1.3.2 could not). The tutorial's
[pre-fetch step](../tutorial.md#3-pre-fetch-the-model) covers the rest.

## On a dev machine

```sh
brew install mise
mise use -g ruby@4.0.10    # anything ≥ 4.0.10 works; this matches production
bundle install
bundle exec rspec && bundle exec rubocop
```

The suite runs entirely against fake upstreams — no engine or model required.
Running the real thing locally additionally needs the mlx-vlm venv and a
model (tutorial, "What you need").

## On a client laptop

Nothing beyond the clients themselves — see
[connect clients](connect-clients.md).

## Verification

| Check | Expect |
|---|---|
| `mise which ruby` | `~/.local/share/mise/installs/ruby/4.0/bin/ruby` (resolves to 4.0.10) |
| `~/.venv-mlx-vlm/bin/mlx_vlm.server --help` | mlx-vlm usage text |
| `ls ~/.cache/huggingface/hub/models--mlx-community--Qwen3.8-27B-MTP-mxfp8` | the drafter's snapshot dir |
| `~/.venv-optiq/bin/optiq --help` | optiq usage text |
| `~/.venv-vllm-metal/bin/python -c 'import mlx_lm'` | exits 0 |
| `/opt/homebrew/bin/tensorfold --version` | a release ≥ the one your `tf-` arms were qualified on |
