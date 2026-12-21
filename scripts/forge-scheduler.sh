#!/usr/bin/env bash
# Adds Laravel's scheduler cron (`artisan schedule:run`, hourly by default) to every
# Forge site deployed from REPO. Sites from any other repository are never touched.
#
#   scripts/forge-scheduler.sh list              read-only: every site in the org, any repository (* = from REPO)
#   scripts/forge-scheduler.sh                   plan: read-only, prints what exists and what would be added
#   scripts/forge-scheduler.sh apply-one SITE_ID add the job for one site (do this first)
#   scripts/forge-scheduler.sh apply-server SERVER  add the job for every site on one server (id or exact name)
#   scripts/forge-scheduler.sh apply-all         add the job for every site that is missing it
#
# Env (also read from the repo's .env; the shell wins):
#   FORGE_API_TOKEN  API token (otherwise read from ~/.forge-token, chmod 600)
#   FORGE_ORG        organization slug (optional if the token sees exactly one org)
#   REPO             repository to match (default astar092/inventory)
#   FREQUENCY        hourly (default, runs at minute :00) or minutely. schedule:run only runs tasks due
#                    in the minute it is called, so with hourly every scheduled task must fall on :00
#
# API helpers, .env loading and the token: scripts/lib/forge.sh.
# Works with macOS's bash 3.2: no associative arrays.
set -euo pipefail

. "$(dirname "$0")/lib/forge.sh"

MODE="${1:-plan}"
ONLY_SITE=""; ONLY_SERVER=""
case "$MODE" in apply-one) ONLY_SITE="${2:-}" ;; apply-server) ONLY_SERVER="${2:-}" ;; esac
FREQUENCY="${FREQUENCY:-hourly}"
case "$FREQUENCY" in hourly|minutely) ;; *) echo "FREQUENCY must be hourly or minutely" >&2; exit 1 ;; esac

case "$MODE" in
  list|plan|apply-all) ;;
  apply-one) [[ "$ONLY_SITE" =~ ^[0-9]+$ ]] || { echo "usage: $0 apply-one SITE_ID" >&2; exit 1; } ;;
  apply-server) [[ -n "$ONLY_SERVER" ]] || { echo "usage: $0 apply-server SERVER_ID_OR_NAME" >&2; exit 1; } ;;
  *) echo "usage: $0 [list | plan | apply-one SITE_ID | apply-server SERVER | apply-all]" >&2; exit 1 ;;
esac

forge_init
echo "Organization: $ORG | repository: $REPO | mode: $MODE | frequency: $FREQUENCY"
echo

# --- sites from REPO ------------------------------------------------------
all_sites="$(api_all "/orgs/$ORG/sites?include=server")"

repo_sites "$all_sites" > "$TMP/sites.tsv"

total_in_org="$(jq '.data | length' <<<"$all_sites")"
matched="$(wc -l < "$TMP/sites.tsv" | tr -d ' ')"

if [[ "$MODE" == "list" ]]; then
  jq -r --arg repo "$REPO" '
    def norm: ascii_downcase | sub("^(https?://|git@)[^/:]+[/:]"; "") | sub("\\.git$"; "") | sub("/+$"; "");
    (.included // [] | map(select(.type == "servers") | {key: .id, value: .attributes.name}) | from_entries) as $servers
    | ["INV", "SITE_ID", "SERVER", "SITE", "REPOSITORY", "BRANCH", "USER", "PHP", "ZERO_DOWNTIME"],
      ( .data
        | map((.relationships.server.data.id // "") as $sid
              | ((.attributes.repository.url // "") | norm) as $r
              | [ (if $r == ($repo | norm) then "*" else "-" end), .id, ($servers[$sid] // ("server " + $sid)),
                  .attributes.name, (if $r == "" then "-" else $r end), (.attributes.repository.branch // "-"),
                  (.attributes.user // "-"), (.attributes.php_version // "-"),
                  (if .attributes.zero_downtime_deployments then "yes" else "no" end) ])
        | sort_by(.[2], .[3])[] )
    | @tsv' <<<"$all_sites" | column -t -s $'\t'
  echo
  echo "Sites in org: $total_in_org | from $REPO (*): $matched | API requests: $(api_requests)"
  exit 0
fi

if [[ -n "$ONLY_SITE" ]]; then
  awk -F'\t' -v id="$ONLY_SITE" '$1 == id' "$TMP/sites.tsv" > "$TMP/selected.tsv"
  if [[ ! -s "$TMP/selected.tsv" ]]; then
    echo "Site $ONLY_SITE is not one of the $matched sites deployed from $REPO. Nothing done." >&2
    exit 1
  fi
elif [[ -n "$ONLY_SERVER" ]]; then
  awk -F'\t' -v s="$ONLY_SERVER" '$2 == s || $3 == s' "$TMP/sites.tsv" > "$TMP/selected.tsv"
  if [[ ! -s "$TMP/selected.tsv" ]]; then
    echo "No sites from $REPO on server '$ONLY_SERVER' (give its id or exact name, see 'list'). Nothing done." >&2
    exit 1
  fi
else
  cp "$TMP/sites.tsv" "$TMP/selected.tsv"
fi

# php83 / 8.3 / PHP 8.3 -> php8.3, so the cron uses the site's PHP rather than the server's default CLI.
php_binary() {
  local v="$1"
  if [[ "$v" =~ ^php([0-9])([0-9]+)$ ]]; then echo "php${BASH_REMATCH[1]}.${BASH_REMATCH[2]}"
  elif [[ "$v" =~ ^([Pp][Hh][Pp][[:space:]]*)?([0-9]+)\.([0-9]+)$ ]]; then echo "php${BASH_REMATCH[2]}.${BASH_REMATCH[3]}"   # "8.3", "PHP 8.3" (what the API returns)
  else echo "php"
  fi
}

# Jobs of a server, fetched once per server and cached in $TMP.
server_jobs() {
  local sid="$1" f="$TMP/jobs-server-$1.json"
  [[ -f "$f" ]] || api_all "/orgs/$ORG/servers/$sid/scheduled-jobs" > "$f" || { rm -f "$f"; return 1; }
  cat "$f"
}

existing=0; would_add=0; added=0; failed=0; total=0; warnings=0

while IFS=$'\t' read -r site_id server_id server_name site_name user php_version zdd root_dir; do
  [[ -n "$site_id" ]] || continue
  total=$((total + 1))
  label="$server_name / $site_name (site $site_id)"

  if [[ -z "$server_id" || -z "$user" ]]; then
    failed=$((failed + 1))
    echo "! $label: missing server id or user in API response; skipped"
    continue
  fi

  path="/home/$user/$site_name"
  [[ "$zdd" == "true" ]] && app_dir="$path/current" || app_dir="$path"
  php_bin="$(php_binary "$php_version")"
  command="$php_bin $app_dir/artisan schedule:run"
  note=""
  [[ "$php_bin" == "php" ]] && { note=" [php version '${php_version}' unknown: using default php]"; warnings=$((warnings + 1)); }
  [[ -n "$root_dir" && "$root_dir" != "/" && "$root_dir" != "$path" && "$root_dir" != "$app_dir" ]] && note="$note [root_directory: $root_dir]"

  # Existing job: any job on the server or the site that runs this site's artisan schedule:run.
  if ! sjobs="$(server_jobs "$server_id")" || ! sitejobs="$(api_all "/orgs/$ORG/servers/$server_id/sites/$site_id/scheduled-jobs")"; then
    failed=$((failed + 1))
    echo "! $label: could not read scheduled jobs; skipped"
    continue
  fi
  # both job lists go in on stdin, not as arguments (Linux limits one argument to 128 KB)
  match="$(printf '%s\n%s\n' "$sjobs" "$sitejobs" | jq -rs --arg p1 "$path/artisan schedule:run" --arg p2 "$path/current/artisan schedule:run" '
    [(.[0].data + .[1].data)[] | select((.attributes.command // "") | contains($p1) or contains($p2))]
    | unique_by(.id) | map("job \(.id) [\(.attributes.frequency), \(.attributes.user), \(.attributes.status)] \(.attributes.command)") | join("; ")')"
  if [[ -n "$match" ]]; then
    existing=$((existing + 1))
    echo "= $label: already has $match"
    continue
  fi

  if [[ "$MODE" == "plan" ]]; then
    would_add=$((would_add + 1))
    echo "+ $label: would add '$command' as $user, $FREQUENCY$note"
    continue
  fi

  body="$(jq -cn --arg c "$command" --arg u "$user" --arg f "$FREQUENCY" '{name: "Laravel scheduler", command: $c, user: $u, frequency: $f}')"
  if result="$(api POST "/orgs/$ORG/servers/$server_id/sites/$site_id/scheduled-jobs" "$body")"; then
    added=$((added + 1))
    echo "+ $label: added job $(jq -r '.data.id // "?"' <<<"$result") '$command' as $user$note"
  else
    failed=$((failed + 1))
    echo "! $label: FAILED to add '$command' as $user"
  fi
done < "$TMP/selected.tsv"

echo
echo "Sites in org: $total_in_org | from $REPO: $matched | checked: $total"
echo "Already scheduled: $existing | would add: $would_add | added: $added | failed: $failed | php warnings: $warnings | API requests: $(api_requests)"
[[ "$failed" -eq 0 ]]
