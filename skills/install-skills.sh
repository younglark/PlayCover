#!/usr/bin/env bash
# Install or update PlayCover companion skills across installed AI coding agents.
set -euo pipefail

SCRIPT_PATH="${BASH_SOURCE[0]:-$0}"
SCRIPT_DIR="$(cd "$(dirname "$SCRIPT_PATH")" && pwd)"

if ! command -v python3 >/dev/null 2>&1; then
  printf 'error: python3 is required to run %s/install-skills.py\n' "$SCRIPT_DIR" >&2
  exit 1
fi

exec python3 "$SCRIPT_DIR/install-skills.py" "$@"
