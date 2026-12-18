#!/usr/bin/env bash
# Lists every Forge site in the organization (any repository) and saves the list to sites.txt.
# Read-only. Same env as forge-scheduler.sh (FORGE_API_TOKEN or ~/.forge-token, FORGE_ORG, REPO).
set -euo pipefail

DIR="$(cd "$(dirname "$0")/.." && pwd)"
REPO="${REPO:-astar092/inventory}"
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
