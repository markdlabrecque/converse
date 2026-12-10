#!/usr/bin/env bash
# Start the Convoke server for UAT on the Mac, bound to the Tailscale IPv4 address.
set -euo pipefail
repo_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

export CONVOKE_AGENT_BASE_URL="${CONVOKE_AGENT_BASE_URL:-http://localhost:11434/v1}"
export CONVOKE_AGENT_MODEL="${CONVOKE_AGENT_MODEL:-llama3.2}"

# The server treats an empty CONVOKE_BIND_HOST as 127.0.0.1, so empty counts as unset.
if [[ -z ${CONVOKE_BIND_HOST:-} ]]; then
  command -v tailscale >/dev/null ||
    die 'tailscale not found; install/start Tailscale or set CONVOKE_BIND_HOST to the Mac tailnet IP'
  host=$(tailscale ip -4 2>/dev/null | head -n1) || true
  [[ -n $host ]] ||
    die 'Tailscale returned no IPv4 address (is it logged in and running?); or set CONVOKE_BIND_HOST'
  CONVOKE_BIND_HOST=$host
fi
export CONVOKE_BIND_HOST

if [[ -n ${CONVOKE_KOKORO_URL:-} ]]; then
  export CONVOKE_KOKORO_URL
  voice="Kokoro $CONVOKE_KOKORO_URL voice ${CONVOKE_KOKORO_VOICE:-af_heart}"
else
  unset CONVOKE_KOKORO_URL
  voice='macOS system voice'
fi

command -v swift >/dev/null || die 'Swift is required.'

printf 'Bind address: %s:8080\n' "$CONVOKE_BIND_HOST"
printf 'Agent base URL: %s\n' "$CONVOKE_AGENT_BASE_URL"
printf 'Agent model: %s\n' "$CONVOKE_AGENT_MODEL"
printf 'Voice: %s\n' "$voice"
exec swift run --package-path "$repo_dir/server" ConvokeServer serve
