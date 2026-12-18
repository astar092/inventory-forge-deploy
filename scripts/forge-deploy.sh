#!/usr/bin/env bash
# Deploys every Forge site that is deployed from REPO on BRANCH, found through the Forge API,
# so new shops are picked up without editing a list. Sites from any other repository are never touched.
#
#   scripts/forge-deploy.sh                      plan: read-only, prints which sites would be deployed
#   scripts/forge-deploy.sh apply-one SITE_ID    deploy one site and wait for it
#   scripts/forge-deploy.sh apply-server SERVER  deploy every site on one server (id or exact name)
#   scripts/forge-deploy.sh apply-all            deploy every site: the canary server first, then the rest
#
# Sites on one server deploy one after another (PER_SERVER at a time); servers run in parallel.
# Each deployment is followed until Forge reports it finished or failed. Exit code is non-zero
# if any deployment failed, timed out or could not be started.
#
# Env (also read from the repo's .env; the shell wins):
#   FORGE_API_TOKEN  API token (otherwise read from ~/.forge-token, chmod 600)
#   FORGE_ORG        organization slug (optional if the token sees exactly one org)
#   REPO             repository to match (default astar092/inventory)
#   BRANCH           branch to match (default main); sites on other branches are listed and skipped
#   DEPLOY_EXCLUDE   site ids never to deploy, separated by commas or spaces (default: the 4 sites
#                    below that nothing has ever deployed; set it empty to deploy every site)
#   CANARY_SERVER    server (id or exact name) whose sites deploy first in apply-all; the other sites
#                    deploy only if all of them finish (default 992004, ABShop-BUM-All; empty to skip)
#   PER_SERVER       deployments running at once on one server (default 1)
#   POLL             seconds between status checks (default 20)
#   DEPLOY_TIMEOUT   seconds to wait for one deployment before calling it timed out (default 1800)
#
# Forge API: POST /orgs/{org}/servers/{server}/sites/{site}/deployments        (202, returns the deployment)
#            GET  /orgs/{org}/servers/{server}/sites/{site}/deployments/{id}   (status: pending, queued,
#                 deploying, finished, failed, failed-build, cancelled)
#            GET  .../deployments/{id}/log                                    (output, printed on failure)
# API helpers, .env loading and the token: scripts/lib/forge.sh. Works with macOS's bash 3.2.
set -euo pipefail

. "$(dirname "$0")/lib/forge.sh"

MODE="${1:-plan}"
ONLY_SITE=""; ONLY_SERVER=""
case "$MODE" in
  plan|apply-all) ;;
  apply-one) ONLY_SITE="${2:-}"; [[ "$ONLY_SITE" =~ ^[0-9]+$ ]] || { echo "usage: $0 apply-one SITE_ID" >&2; exit 1; } ;;
  apply-server) ONLY_SERVER="${2:-}"; [[ -n "$ONLY_SERVER" ]] || { echo "usage: $0 apply-server SERVER_ID_OR_NAME" >&2; exit 1; } ;;
  *) echo "usage: $0 [plan | apply-one SITE_ID | apply-server SERVER | apply-all]" >&2; exit 1 ;;
esac

BRANCH="${BRANCH:-main}"
CANARY_SERVER="${CANARY_SERVER-992004}"
PER_SERVER="${PER_SERVER:-1}"
POLL="${POLL:-20}"
DEPLOY_TIMEOUT="${DEPLOY_TIMEOUT:-1800}"
# Sites nothing deployed before this script (no deploy hook, quick deploy off); remove an id to start deploying it:
# 3109861 fabrika-schastya-bum.abshop.kg, 3113480 abshop-domosfera-toktogul, 3133611 abshop-ecoglow,
# 3354392 ak-orgo-baby-star-2.abshop.kg
DEPLOY_EXCLUDE="${DEPLOY_EXCLUDE-3109861 3113480 3133611 3354392}"
EXCLUDE=" $(tr ',' ' ' <<<"$DEPLOY_EXCLUDE" | tr -s '[:space:]' ' ') "
for n in "$PER_SERVER" "$POLL" "$DEPLOY_TIMEOUT"; do
  [[ "$n" =~ ^[1-9][0-9]*$ ]] || { echo "PER_SERVER, POLL and DEPLOY_TIMEOUT must be positive integers" >&2; exit 1; }
done

forge_init
echo "Organization: $ORG | repository: $REPO | branch: $BRANCH | mode: $MODE | per server: $PER_SERVER"
[[ -n "${DEPLOY_EXCLUDE:-}" ]] && echo "Excluded: ${DEPLOY_EXCLUDE}"
echo

# --- sites from REPO ------------------------------------------------------
all_sites="$(api_all "/orgs/$ORG/sites?include=server")"
total_in_org="$(jq '.data | length' <<<"$all_sites")"

# site_id server_id server_name site_name branch quick_deploy, sorted by server then site name
jq -r --arg repo "$REPO" '
  def norm: ascii_downcase | sub("^(https?://|git@)[^/:]+[/:]"; "") | sub("\\.git$"; "") | sub("/+$"; "");
  (.included // [] | map(select(.type == "servers") | {key: .id, value: .attributes.name}) | from_entries) as $servers
  | [ .data[]
      | select(((.attributes.repository.url // "") | norm) == ($repo | norm))
      | (.relationships.server.data.id // "") as $sid
      | [ .id, $sid, ($servers[$sid] // ("server " + $sid)), .attributes.name,
          (.attributes.repository.branch // ""), (.attributes.quick_deploy // false) ] ]
  | sort_by(.[2], .[3])[] | @tsv' <<<"$all_sites" > "$TMP/repo.tsv"
matched="$(wc -l < "$TMP/repo.tsv" | tr -d ' ')"

: > "$TMP/selected.tsv"
skipped=0; excluded=0; quick=0
while IFS=$'\t' read -r site_id server_id server_name site_name branch quick_deploy; do
  [[ -n "$site_id" ]] || continue
  [[ -n "$ONLY_SITE" && "$site_id" != "$ONLY_SITE" ]] && continue
  [[ -n "$ONLY_SERVER" && "$server_id" != "$ONLY_SERVER" && "$server_name" != "$ONLY_SERVER" ]] && continue
  label="$server_name / $site_name (site $site_id)"
  if [[ "$EXCLUDE" == *" $site_id "* ]]; then
    excluded=$((excluded + 1)); echo "- $label: excluded by DEPLOY_EXCLUDE"; continue
  fi
  if [[ "$branch" != "$BRANCH" ]]; then
    skipped=$((skipped + 1)); echo "- $label: on branch '${branch:-none}', not $BRANCH; skipped"; continue
  fi
  if [[ -z "$server_id" ]]; then
    skipped=$((skipped + 1)); echo "! $label: no server id in API response; skipped"; continue
  fi
  note=""
  [[ "$quick_deploy" == "true" ]] && { quick=$((quick + 1)); note=" [quick deploy is on: a push also deploys it]"; }
  [[ "$MODE" == plan ]] && echo "+ $label: would deploy$note"
  printf '%s\t%s\t%s\n' "$server_id" "$site_id" "$label" >> "$TMP/selected.tsv"
done < "$TMP/repo.tsv"
selected="$(wc -l < "$TMP/selected.tsv" | tr -d ' ')"

if [[ "$selected" -eq 0 ]]; then
  if [[ -n "$ONLY_SITE" ]]; then echo "Site $ONLY_SITE is not one of the sites to deploy from $REPO ($BRANCH). Nothing done." >&2
  elif [[ -n "$ONLY_SERVER" ]]; then echo "No sites to deploy from $REPO ($BRANCH) on server '$ONLY_SERVER'. Nothing done." >&2
  else echo "No sites to deploy. Nothing done." >&2; fi
  exit 1
fi

if [[ "$MODE" == plan ]]; then
  echo
  echo "Sites in org: $total_in_org | from $REPO: $matched | would deploy: $selected | other branch: $skipped | excluded: $excluded"
  [[ "$quick" -gt 0 ]] && echo "Quick deploy is on for $quick of them: they also deploy on push, so running this too deploys them twice."
  echo "API requests: $(api_requests)"
  exit 0
fi

# --- deploying ------------------------------------------------------------
# Work files, one line each:  queue: server_id site_id label
#   active:  server_id site_id deployment_id started_epoch label
#   results: outcome seconds label
: > "$TMP/active"; : > "$TMP/results"
cp "$TMP/selected.tsv" "$TMP/queue"

record() { printf '%s\t%s\t%s\n' "$1" "$2" "$3" >> "$TMP/results"; }

start_deploy() {  # server_id site_id label -> appends to active, or records start-failed
  local res id
  if res="$(api POST "/orgs/$ORG/servers/$1/sites/$2/deployments")" && id="$(jq -r '.data.id // empty' <<<"$res")" && [[ -n "$id" ]]; then
    printf '%s\t%s\t%s\t%s\t%s\n' "$1" "$2" "$id" "$(date +%s)" "$3" >> "$TMP/active"
    echo "> $3: started deployment $id"
  else
    record start-failed 0 "$3"
    echo "! $3: could not start a deployment"
  fi
}

show_log() {  # server_id site_id deployment_id: last lines of the deployment output
  local out
  out="$(api GET "/orgs/$ORG/servers/$1/sites/$2/deployments/$3/log" 2>/dev/null | jq -r '.data.attributes.output // empty' 2>/dev/null)" || return 0
  [[ -n "$out" ]] && tail -n 25 <<<"$out" | sed 's/^/    | /'
  return 0
}

# One round: check every active deployment, then fill free per-server slots from the queue.
poll_active() {
  local now status elapsed
  : > "$TMP/active.next"
  while IFS=$'\t' read -r -u 3 sid site dep started label; do
    [[ -n "$sid" ]] || continue
    now="$(date +%s)"; elapsed=$((now - started))
    status="$(api GET "/orgs/$ORG/servers/$sid/sites/$site/deployments/$dep" | jq -r '.data.attributes.status // empty')" || status=""
    case "$status" in
      finished)
        record ok "$elapsed" "$label"; echo "= $label: finished in ${elapsed}s" ;;
      failed|failed-build|cancelled)
        record "$status" "$elapsed" "$label"; echo "! $label: $status after ${elapsed}s"; show_log "$sid" "$site" "$dep" ;;
      *)
        if [[ "$elapsed" -ge "$DEPLOY_TIMEOUT" ]]; then
          record timeout "$elapsed" "$label"; echo "! $label: still '${status:-unknown}' after ${elapsed}s; stopped waiting (it may still finish in Forge)"
        else
          printf '%s\t%s\t%s\t%s\t%s\n' "$sid" "$site" "$dep" "$started" "$label" >> "$TMP/active.next"
        fi ;;
    esac
  done 3< "$TMP/active"
  mv "$TMP/active.next" "$TMP/active"
}

fill_slots() {
  local running
  : > "$TMP/queue.next"
  while IFS=$'\t' read -r -u 3 sid site label; do
    [[ -n "$sid" ]] || continue
    running="$(awk -F'\t' -v s="$sid" '$1 == s' "$TMP/active" | wc -l | tr -d ' ')"
    if [[ "$running" -lt "$PER_SERVER" ]]; then
      start_deploy "$sid" "$site" "$label"
    else
      printf '%s\t%s\t%s\n' "$sid" "$site" "$label" >> "$TMP/queue.next"
    fi
  done 3< "$TMP/queue"
  mv "$TMP/queue.next" "$TMP/queue"
}

run_until_done() {
  fill_slots
  while [[ -s "$TMP/active" || -s "$TMP/queue" ]]; do
    sleep "$POLL"
    poll_active
    fill_slots
  done
}

failed_count() { awk -F'\t' '$1 != "ok"' "$TMP/results" | wc -l | tr -d ' '; }

aborted=0
CANARY_MATCH='$1 == c || index($3, c " / ") == 1'   # server id, or the server name that starts the label
if [[ "$MODE" == apply-all && -n "$CANARY_SERVER" ]] && awk -F'\t' -v c="$CANARY_SERVER" "$CANARY_MATCH {f=1} END {exit !f}" "$TMP/queue"; then
  awk -F'\t' -v c="$CANARY_SERVER" "$CANARY_MATCH" "$TMP/selected.tsv" > "$TMP/queue"
  canaries="$(wc -l < "$TMP/queue" | tr -d ' ')"
  echo "Canary first: the $canaries sites on server $CANARY_SERVER"
  run_until_done
  if [[ "$(failed_count)" -gt 0 ]]; then
    aborted=1
    echo "! Canary server did not finish cleanly: not deploying the other $((selected - canaries)) sites."
  else
    awk -F'\t' -v c="$CANARY_SERVER" "!($CANARY_MATCH)" "$TMP/selected.tsv" > "$TMP/queue"
    echo; echo "Canary server finished; deploying the other $((selected - canaries)) sites"
  fi
fi
[[ "$aborted" -eq 1 ]] || run_until_done

# --- summary --------------------------------------------------------------
ok="$(awk -F'\t' '$1 == "ok"' "$TMP/results" | wc -l | tr -d ' ')"
bad="$(failed_count)"
echo
echo "Sites in org: $total_in_org | from $REPO: $matched | selected: $selected | deployed: $ok | failed: $bad | not run: $((selected - ok - bad)) | API requests: $(api_requests)"
if [[ "$bad" -gt 0 ]]; then
  echo "Failed:"
  awk -F'\t' '$1 != "ok" {print "  " $1 ": " $3}' "$TMP/results"
fi

if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
  {
    echo "### Forge deploy: $ok of $selected deployed, $bad failed"
    [[ "$aborted" -eq 1 ]] && echo && echo "A site on the canary server failed, so the other sites were not deployed."
    echo
    echo "| Result | Time | Site |"
    echo "|---|---|---|"
    sort "$TMP/results" | awk -F'\t' '{print "| " $1 " | " $2 "s | " $3 " |"}'
  } >> "$GITHUB_STEP_SUMMARY"
fi

[[ "$bad" -eq 0 && "$aborted" -eq 0 ]]
