#!/usr/bin/env bash
# ADMIN DEMO ONLY. Starts the keeper and mock-oracle MCP server.
# Sources .env when present. Does not print the key.
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ -f .env ]]; then
  set -a
  # shellcheck disable=SC1091
  source .env
  set +a
fi
exec python3 mcp/admin_server.py
