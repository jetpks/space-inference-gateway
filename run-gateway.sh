#!/bin/bash
# Production launcher — what the launchd agent executes, and what to run by
# hand for the same environment. The supervisor reaps any pre-existing
# listener on the engine port itself (engine-agnostic, before its first
# spawn), so there is no launcher-side cleanup to do.
#
# launchd provides no login shell, so the mise Ruby and Homebrew go on PATH
# explicitly. `cd "$(dirname "$0")"` lands in the checkout wherever it lives,
# so this works by hand as well as under launchd. `env -u RUBYOPT` clears any
# inherited RUBYOPT. PORT=9292 is the only env var production sets; every
# other one runs at its code default (see docs/reference/configuration.md).
export PORT=9292
RUBYBIN="$HOME/.local/share/mise/installs/ruby/4.0/bin"
export PATH="$RUBYBIN:/opt/homebrew/bin:/usr/sbin:/sbin:/usr/bin:/bin"
cd "$(dirname "$0")" || exit 1
exec env -u RUBYOPT bundle exec ruby bin/space-inference-gateway
