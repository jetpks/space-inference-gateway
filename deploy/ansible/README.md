# deploy/ansible

Ansible playbook to deploy and keep the gateway alive on `studio.slush.systems`
(macOS, user-level, no root/become). Replaced the retired rsync + manual
launchctl workflow; the operator-facing guide is
[`docs/how-to/deploy-on-the-studio.md`](../../docs/how-to/deploy-on-the-studio.md).

## Pre-requisites (operator, one-time)

1. **1Password CLI auth** — place a service-account token at
   `~/.config/secret/op` (mode 0600) as a shell snippet:
   `export OP_SERVICE_ACCOUNT_TOKEN=ops_...`. `op` does not read this file
   automatically, so `run-caddy.sh` sources it to load the token before
   calling `op read 'op://...'`. The playbook does not create or read this
   file; it only verifies `op` is reachable.
2. **TensorFold** — `brew install ashhart/tensorfold/tensorfold`. The
   playbook does not install it (it's a Zig binary, not a venv), and every
   `tf-` alias in `config/models.yml` points at `/opt/homebrew/bin/tensorfold`.
3. **HF model cache** — model artifacts live in `~/.cache/huggingface/hub`.
   The playbook ensures the directory exists and pre-fetches the MTP drafter
   the default alias launches with; the served checkpoints themselves are
   fetched by first load or by hand (`hf download` / `tensorfold pull`).

## Ansible collections

`deploy/ansible/requirements.yaml` lists `ansible.posix` and
`community.general` for explicitness. Both ship with `brew install ansible`,
which is how the studio gets them — no `ansible-galaxy collection install`
step is needed on a Homebrew box. Run it only if your ansible came from
somewhere else.

## How to apply

Use the wrapper at `deploy/run.sh`, which invokes `ansible-pull` so the
playbook runs from a fresh clone rather than the live `~/src/space-inference-gateway`
checkout it is itself updating (avoids the self-modifying-playbook problem):

```sh
# from anywhere on the studio (no local checkout needed):
ssh eric@studio.slush.systems 'bash -s' < deploy/run.sh

# or, after a clone:
./deploy/run.sh
```

The wrapper bootstraps a small controller venv (`~/.venv-ansible`) for
`packaging`/`virtualenv` (Homebrew's pythons are PEP-668 externally-managed),
prepends `/opt/homebrew/bin` to PATH for non-interactive SSH, and pins
`ansible_python_interpreter` to that venv. Override the repo with
`GATEWAY_REPO=…` or pass extra vars with `ANSIBLE_EXTRA=…`.

## What the playbook manages

| Scope item | Result |
|---|---|
| Homebrew PATH | `/opt/homebrew/bin` added to `~/.zprofile` |
| op CLI | verified on PATH; service-account token sourced at apply time from `~/.config/secret/op` (operator-managed) |
| mise + Ruby | `ruby@4.0` (prefix — latest 4.0.x) installed and set as global via mise; the repo's `.ruby-version` (4.0.10) is the floor the gemspec enforces |
| Gateway checkout | `~/src/space-inference-gateway` cloned/pulled each apply (runtime checkout; the playbook itself runs from the ansible-pull clone) |
| bundle install | runs before every gateway restart (load-bearing guard) |
| mlx-vlm venv | `~/.venv-mlx-vlm` with `mlx-vlm==0.7.10` — the engine the default alias and 20 others run on (path matches `config/models.yml`) |
| MTP drafter | `mlx-community/Qwen3.8-27B-MTP-mxfp8` pre-fetched into the HF cache — a drafter that fails to load is silent, so it is provisioned before the first launch |
| optiq venv | `~/.venv-optiq` with `mlx-optiq==0.3.5` (path matches `config/models.yml`) |
| mlx venv | `~/.venv-vllm-metal` with `mlx-lm==0.31.3` (path matches `config/models.yml`; no alias currently uses it — see ROADMAP) |
| HF cache dir | `~/.cache/huggingface/hub` created, ownership set |
| Gateway launchd agent | `com.slushsystems.space-inference-gateway` on port 9292, KeepAlive |
| Caddy | xcaddy build with DO plugin → `~/caddy-build/caddy`; `com.slushsystems.caddy` launchd agent on :443 |

Not managed: TensorFold (above), the served checkpoints, and the
`~/.config/secret/op` token file.

## Caddy vhost routing

`Caddyfile.j2` path-routes `studio.slush.systems`: `/v1/* /metrics` goes to
the gateway (`reverse_proxy` with `flush_interval -1` so streaming completions
aren't buffered), and everything else falls through to
`import {{ caddy_config_dir }}/caddy.d/*.caddy` — a glob import that is a
no-op until another role drops a `*.caddy` snippet (e.g. a catch-all `handle`
for a separate app) into `~/.config/caddy/caddy.d/`. The playbook ensures
that directory exists so the import always has a home, even before any
snippet is present.

## Secrets

No secret values are committed. The DigitalOcean API key for Caddy's DNS-01
challenge is fetched at runtime via `op read '{{ caddy_do_api_key_ref }}'`
in `run-caddy.sh`. Override `caddy_do_api_key_ref` in a vars file if the
1Password item path differs.
