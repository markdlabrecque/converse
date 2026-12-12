#!/usr/bin/env bash
# Start the Converse server for UAT on the Mac, bound to the Tailscale IPv4 address.
set -euo pipefail
repo_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

export CONVERSE_AGENT_BASE_URL="${CONVERSE_AGENT_BASE_URL:-http://localhost:11434/v1}"
export CONVERSE_AGENT_MODEL="${CONVERSE_AGENT_MODEL:-llama3.2}"
# Each phone's persistent history; the default directory is git-ignored.
export CONVERSE_HISTORY_DIR="${CONVERSE_HISTORY_DIR:-$repo_dir/server/.history}"
mkdir -p -- "$CONVERSE_HISTORY_DIR" || die "cannot create CONVERSE_HISTORY_DIR $CONVERSE_HISTORY_DIR"

# The server treats an empty CONVERSE_BIND_HOST as 127.0.0.1, so empty counts as unset.
if [[ -z ${CONVERSE_BIND_HOST:-} ]]; then
  command -v tailscale >/dev/null ||
    die 'tailscale not found; install/start Tailscale or set CONVERSE_BIND_HOST to the Mac tailnet IP'
  host=$(tailscale ip -4 2>/dev/null | head -n1) || true
  [[ -n $host ]] ||
    die 'Tailscale returned no IPv4 address (is it logged in and running?); or set CONVERSE_BIND_HOST'
  CONVERSE_BIND_HOST=$host
fi
export CONVERSE_BIND_HOST

if [[ -n ${CONVERSE_KOKORO_URL:-} ]]; then
  export CONVERSE_KOKORO_URL
  voice="Kokoro $CONVERSE_KOKORO_URL voice ${CONVERSE_KOKORO_VOICE:-af_heart}"
else
  unset CONVERSE_KOKORO_URL
  voice='macOS system voice'
fi

command -v swift >/dev/null || die 'Swift is required.'

printf 'Bind address: %s:8080\n' "$CONVERSE_BIND_HOST"
printf 'Agent base URL: %s\n' "$CONVERSE_AGENT_BASE_URL"
printf 'Agent model: %s\n' "$CONVERSE_AGENT_MODEL"
printf 'Voice: %s\n' "$voice"
printf 'History directory: %s\n' "$CONVERSE_HISTORY_DIR"
exec swift run --package-path "$repo_dir/server" ConverseServer serve
