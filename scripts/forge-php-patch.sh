#!/usr/bin/env bash
# Updates one PHP version (default 8.3) to its latest patch release on the Forge servers that host
# sites from REPO (e.g. 8.3.14 -> 8.3.latest). It never switches a site to another PHP version.
# Servers with no site from REPO are never touched.
#
#   scripts/forge-php-patch.sh                    plan: read-only, prints each server's installed patch
#   scripts/forge-php-patch.sh apply-one SERVER   update one server (id or exact name; do this first)
#   scripts/forge-php-patch.sh apply-all          update every server, one at a time
#
# Each update restarts PHP-FPM on that server (a brief blip for its sites). Forge runs it in the
# background; the script waits for each server to finish (up to WAIT_SECONDS) before the next one.
#
# Env (also read from the repo's .env; the shell wins):
#   PHP            version to update: 8.3 (default), or php83
#   WAIT_SECONDS   how long to wait for each server's update to finish (default 600)
#   FORGE_API_TOKEN, FORGE_ORG, REPO: see scripts/lib/forge.sh
#
# API: GET  /orgs/{org}/servers/{server}/php/versions           (installed versions and their ids)
#      PUT  /orgs/{org}/servers/{server}/php/versions/{id}      (update to the latest patch, async, 202)
set -euo pipefail

. "$(dirname "$0")/lib/forge.sh"

MODE="${1:-plan}"
ONLY_SERVER=""
PHP="${PHP:-8.3}"
WAIT_SECONDS="${WAIT_SECONDS:-600}"

# php83 / PHP 8.3 / 8.3 -> 8.3 (the "version" attribute of the API)
if [[ "$PHP" =~ ^[Pp][Hh][Pp][[:space:]]*([0-9])\.?([0-9]+)$ || "$PHP" =~ ^([0-9])\.([0-9]+)$ ]]; then
  PHP="${BASH_REMATCH[1]}.${BASH_REMATCH[2]}"
else
  echo "PHP must look like 8.3 or php83, not '$PHP'" >&2; exit 1
fi
[[ "$WAIT_SECONDS" =~ ^[0-9]+$ ]] || { echo "WAIT_SECONDS must be a number" >&2; exit 1; }

case "$MODE" in
  plan|apply-all) ;;
  apply-one) ONLY_SERVER="${2:-}"; [[ -n "$ONLY_SERVER" ]] || { echo "usage: $0 apply-one SERVER_ID_OR_NAME" >&2; exit 1; } ;;
  *) echo "usage: $0 [plan | apply-one SERVER | apply-all]" >&2; exit 1 ;;
esac
[[ "$MODE" == plan ]] && export FORGE_READ_ONLY=1   # plan never writes, even by mistake

forge_init
echo "Organization: $ORG | repository: $REPO | PHP: $PHP | mode: $MODE"
echo

# Servers that host at least one site from REPO: server_id server_name site_count
repo_sites "$(api_all "/orgs/$ORG/sites?include=server")" \
  | awk -F'\t' '{n[$2]++; name[$2]=$3} END {for (s in n) print s "\t" name[s] "\t" n[s]}' \
  | sort -t$'\t' -k2,2 > "$TMP/servers.tsv"

if [[ -n "$ONLY_SERVER" ]]; then
  awk -F'\t' -v s="$ONLY_SERVER" '$1 == s || $2 == s' "$TMP/servers.tsv" > "$TMP/selected.tsv"
  if [[ ! -s "$TMP/selected.tsv" ]]; then
    echo "No server '$ONLY_SERVER' with sites from $REPO (give its id or exact name; see scripts/list-sites.sh). Nothing done." >&2
    exit 1
  fi
else
  cp "$TMP/servers.tsv" "$TMP/selected.tsv"
fi

# php_entry SERVER_ID -> "id<TAB>patch_version<TAB>package_version<TAB>status" for $PHP, empty if not installed
php_entry() {
  local versions
  versions="$(api_all "/orgs/$ORG/servers/$1/php/versions")" || return 1
  jq -r --arg v "$PHP" '.data[] | select(.attributes.version == $v)
    | [.id, (.attributes.patch_version // "?"), (.attributes.package_version // "?"), (.attributes.status // "?")] | @tsv' <<<"$versions" | head -1
}

ok=0; would=0; updated=0; missing=0; failed=0; total=0

while IFS=$'\t' read -r server_id server_name site_count; do
  [[ -n "$server_id" ]] || continue
  total=$((total + 1))
  label="$server_name (server $server_id, $site_count sites)"

  if ! entry="$(php_entry "$server_id")"; then
    failed=$((failed + 1)); echo "! $label: could not read PHP versions"; continue
  fi
  if [[ -z "$entry" ]]; then
    missing=$((missing + 1)); echo "- $label: PHP $PHP is not installed; skipped"; continue
  fi
  IFS=$'\t' read -r php_id patch package status <<<"$entry"
  before="$patch (package $package, $status)"

  if [[ "$MODE" == "plan" ]]; then
    would=$((would + 1)); echo "~ $label: PHP $before; would update to the latest $PHP patch"
    continue
  fi

  echo "~ $label: PHP $before; updating…"
  if ! api PUT "/orgs/$ORG/servers/$server_id/php/versions/$php_id" >/dev/null; then
    failed=$((failed + 1)); echo "! $label: FAILED to start the update"; continue
  fi

  # Wait until Forge reports the version installed again; give up after WAIT_SECONDS.
  # Forge may not have picked the job up yet on the first checks, so "installed" with the old
  # package only counts as done once the job was seen running or a minute has passed.
  old_package="$package"; waited=0; seen_busy=0; status="updating"
  while (( waited < WAIT_SECONDS )); do
    sleep 10; waited=$((waited + 10))
    entry="$(php_entry "$server_id")" || continue
    IFS=$'\t' read -r php_id patch package status <<<"$entry"
    if [[ "$status" != "installed" ]]; then seen_busy=1; continue; fi
    [[ "$seen_busy" == 1 || "$package" != "$old_package" || "$waited" -ge 60 ]] && break
    status="waiting"
  done
  if [[ "$status" == "installed" ]]; then
    if [[ "$before" == "$patch (package $package, installed)" ]]; then
      ok=$((ok + 1)); echo "= $label: already the latest: PHP $patch (package $package)"
    else
      updated=$((updated + 1)); echo "+ $label: now PHP $patch (package $package)"
    fi
  else
    failed=$((failed + 1)); echo "! $label: not finished after ${WAIT_SECONDS}s (status: $status); check it in Forge"
  fi
done < "$TMP/selected.tsv"

echo
echo "Servers: $total | planned: $would | updated: $updated | already latest: $ok | no PHP $PHP: $missing | failed: $failed | API requests: $(api_requests)"
[[ "$failed" -eq 0 ]]
