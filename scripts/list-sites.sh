#!/usr/bin/env bash
# Lists every Forge site in the organization (any repository) and saves the list to sites.txt.
# Read-only. Same settings as forge-scheduler.sh (.env, FORGE_API_TOKEN or ~/.forge-token).
set -euo pipefail

DIR="$(cd "$(dirname "$0")/.." && pwd)"
REPO="${REPO:-astar092/inventory}"
export FORGE_SLEEP="${FORGE_SLEEP:-0}"   # only ~5 requests, far below the 60/min limit; 429s are still retried
TMP="$(mktemp)"
trap 'rm -f "$TMP"' EXIT

{
  echo "# All Forge sites, generated $(date '+%Y-%m-%d %H:%M') with: scripts/list-sites.sh"
  echo "# INV '*' = deployed from $REPO"
  echo
  "$DIR/scripts/forge-scheduler.sh" list
} > "$TMP"

chmod 644 "$TMP"
mv "$TMP" "$DIR/sites.txt"
trap - EXIT
cat "$DIR/sites.txt"
