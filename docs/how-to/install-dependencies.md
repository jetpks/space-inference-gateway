# How-to: install dependencies

What has to exist on each machine before the gateway runs. The reference
deployment is a Mac Studio (`studio.slush.systems`) serving inference, with
laptops as clients.

**Most studio-side setup is automated.** The
[Ansible playbook](deploy-on-the-studio.md) installs Ruby, the engine venvs,
the MTP drafter, and the gateway's launchd agent on every apply. This page
covers the handful of manual prerequisites the playbook assumes and explains
what it installs, so you know what you're getting. The client side needs
nothing beyond the clients themselves — see
[connect clients](connect-clients.md).

## On the studio — manual prerequisites

The playbook runs user-level (no root, no `become`) and expects these on the
box already:

1. **Homebrew**, with these packages:

   ```sh
   brew install mise python@3.12 ansible
   ```

   The playbook invokes `mise` and `python3.12` at their `/opt/homebrew/bin`
   paths and uses the Homebrew `ansible` (its bundled collections cover
   everything in `deploy/ansible/requirements.yaml`).

   The playbook also builds and runs a TLS reverse proxy in front of the
   gateway. That step has needs of its own — `go` and `1password-cli` from
   Homebrew, and a service-account token file it reads at runtime — which
   belong to the proxy, not to the gateway. The playbook's own README lists
   them: [`deploy/ansible/README.md`](../../deploy/ansible/README.md).

2. **TensorFold**, for the `tensorfold` engine (see below):

   ```sh
   brew install ashhart/tensorfold/tensorfold
   ```

3. **Model artifacts** in `~/.cache/huggingface/hub`. The engines download
   models from Hugging Face automatically on first load, but the supervisor's
   readiness window won't cover a multi-GB download — pre-fetch big models
   (see the [tutorial](../tutorial.md#3-pre-fetch-the-model)) or let a
   failed first load finish downloading in the background and retry. The
   playbook pre-fetches one artifact itself (the MTP drafter, below) and
   otherwise only ensures the directory exists.

## On the studio — what the playbook installs

You don't run these by hand; this is what an apply produces, for orientation
and debugging:

| Piece | Where | Why |
|---|---|---|
| Ruby 4.0.10 via mise (the `4.0` prefix symlink — the security floor: 4.0.9 and earlier are vulnerable, the gemspec refuses them) | `~/.local/share/mise/installs/ruby/4.0/bin` | the launcher puts this on `PATH` explicitly so launchd gets the right interpreter without a login shell |
| Gateway checkout + bundle | `~/src/space-inference-gateway` | runtime checkout, pulled and `bundle install`ed on every apply |
| mlx-vlm venv | `~/.venv-mlx-vlm` (`mlx-vlm==0.7.10`) | the `mlx_vlm.server` engine — what 24 of the registry's 36 aliases run on, including the default. Its own venv, deliberately: mlx-vlm resolves its own `mlx-lm` and `transformers`, and a transitive bump inside a shared venv would put all of those aliases at risk |
| MTP drafter | `~/.cache/huggingface/hub/models--mlx-community--Qwen3.8-27B-MTP-mxfp8` | the speculative-decoding drafter the default alias launches with (`--draft-model`). A drafter that fails to load is *silent* — requests answer at baseline decode rather than erroring — so it is fetched ahead of the first launch |
| optiq venv | `~/.venv-optiq` (`mlx-optiq==0.3.5`) | the `optiq serve` engine; the binary is `~/.venv-optiq/bin/optiq`. One alias uses it |
| mlx venv | `~/.venv-vllm-metal` (`mlx-lm==0.31.3`) | the `mlx_lm.server` engine. The name is historical and no alias currently uses it, but it matches `config/models.yml` `venv:` paths — **do not rename one without the other** |

### TensorFold — the one engine the playbook does not install

The `tensorfold` engine (`brew install ashhart/tensorfold/tensorfold`) is a
Zig binary, not a Python venv, and `config/models.yml` points every `tf-`
alias at `/opt/homebrew/bin/tensorfold`. It is **not** in the playbook
today: install it by hand on a new box, and upgrade it by hand (the
registry's comments record which TF release each arm was qualified on —
1.3.2 for the first arms, 1.4.2 for the Qwen4-35B MLX arms). TensorFold
serves MLX checkpoints straight from the HF cache, so its model artifacts
are the same `~/.cache/huggingface/hub` as everyone else's; use
`tensorfold pull <repo-id>` rather than `hf download` for its repacks, since
TF ≥ 1.3.5 resolves the hub's shared blob store that older releases could
not.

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

## Verification

| Check | Expect |
|---|---|
| `mise which ruby` | `~/.local/share/mise/installs/ruby/4.0/bin/ruby` (resolves to 4.0.10) |
| `~/.venv-mlx-vlm/bin/mlx_vlm.server --help` | mlx-vlm usage text |
| `ls ~/.cache/huggingface/hub/models--mlx-community--Qwen3.8-27B-MTP-mxfp8` | the drafter's snapshot dir |
| `~/.venv-optiq/bin/optiq --help` | optiq usage text |
| `~/.venv-vllm-metal/bin/python -c 'import mlx_lm'` | exits 0 |
| `/opt/homebrew/bin/tensorfold --version` | a release ≥ the one your `tf-` arms were qualified on |
