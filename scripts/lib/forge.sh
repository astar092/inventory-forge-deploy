# Shared Forge API helpers. Source it from a script in scripts/ (bash 3.2 compatible):
#   . "$(dirname "$0")/lib/forge.sh"   then   forge_init
#
# Uses the current Forge API (https://forge.laravel.com/api, org-scoped, JSON:API,
# cursor pagination), checked against https://forge.laravel.com/api/docs.openapi.

# Load KEY=VALUE lines from the repo's .env (gitignored). Variables already set in the shell win.
# Parsed, not sourced, so the file can't run commands.
ENV_FILE="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)/.env"
if [[ -f "$ENV_FILE" ]]; then
  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line%$'\r'}"
    [[ "$line" =~ ^[[:space:]]*(export[[:space:]]+)?([A-Za-z_][A-Za-z0-9_]*)=(.*)$ ]] || continue
    key="${BASH_REMATCH[2]}"; val="${BASH_REMATCH[3]}"
    [[ "$val" =~ ^\"(.*)\"$ || "$val" =~ ^\'(.*)\'$ ]] && val="${BASH_REMATCH[1]}"
    [[ -z "${!key+x}" ]] && export "$key=$val"
  done < "$ENV_FILE"
fi

REPO="${REPO:-astar092/inventory}"
API="${FORGE_API_URL:-https://forge.laravel.com/api}"
SLEEP="${FORGE_SLEEP:-1.1}"   # Forge allows 60 requests/minute per user

# forge_init: checks tools, reads the token, makes $TMP, resolves $ORG.
forge_init() {
  command -v jq >/dev/null || { echo "jq is required" >&2; exit 1; }

  TOKEN="${FORGE_API_TOKEN:-}"
  if [[ -z "$TOKEN" && -f "$HOME/.forge-token" ]]; then
    TOKEN="$(tr -d '[:space:]' < "$HOME/.forge-token")"
  fi
  [[ -n "$TOKEN" ]] || { echo "No token: set FORGE_API_TOKEN or create ~/.forge-token (chmod 600)" >&2; exit 1; }

  TMP="$(mktemp -d)"
  trap 'rm -rf "$TMP"' EXIT
  echo -n > "$TMP/requests"   # one byte per request; a file, because api() mostly runs in subshells

  ORG="${FORGE_ORG:-}"
  if [[ -z "$ORG" ]]; then
    local orgs count
    orgs="$(api_all /orgs)"
    count="$(jq '.data | length' <<<"$orgs")"
    if [[ "$count" != 1 ]]; then
      echo "The token sees $count organizations; set FORGE_ORG to one of:" >&2
      jq -r '.data[] | "  \(.attributes.slug)  (\(.attributes.name))"' <<<"$orgs" >&2
      exit 1
    fi
    ORG="$(jq -r '.data[0].attributes.slug' <<<"$orgs")"
  fi
}

api_requests() { wc -c < "$TMP/requests" | tr -d ' '; }

# api METHOD PATH [JSON_BODY] -> response body on stdout; HTTP errors go to stderr, return 1.
# With FORGE_READ_ONLY=1 anything but GET is refused before it is sent.
# The token is passed to curl through a config on a file descriptor, so it never shows up in `ps`.
api() {
  local method="$1" path="$2" body="${3:-}" attempt code
  if [[ "${FORGE_READ_ONLY:-0}" == 1 && "$method" != GET ]]; then
    echo "  ! $method $path -> refused: read-only mode (FORGE_READ_ONLY=1)" >&2; return 1
  fi
  for attempt in 1 2 3 4; do
    sleep "$SLEEP"
    printf . >> "$TMP/requests"
    local args=(-sS -X "$method" -o "$TMP/body" -D "$TMP/headers" -w '%{http_code}'
                -H "Accept: application/json" -H "Content-Type: application/json")
    # like the token, the body stays out of `ps`: a site's .env goes through here
    [[ -n "$body" ]] && { printf '%s' "$body" > "$TMP/request"; args+=(--data-binary "@$TMP/request"); }
    code="$(curl "${args[@]}" -K <(printf 'header = "Authorization: Bearer %s"\n' "$TOKEN") "$API$path")" || {
      # network error: retry reads only; a write may have gone through, and a retry could repeat it
      if [[ "$method" == GET && "$attempt" -lt 4 ]]; then echo "  … network error on $method $path, retrying" >&2; sleep 3; continue; fi
      echo "  ! $method $path -> curl failed" >&2; return 1; }

    if [[ "$code" == 429 ]]; then
      local wait
      wait="$(tr -d '\r' < "$TMP/headers" | awk -F': *' 'tolower($1)=="retry-after"{print $2}')"
      [[ "$wait" =~ ^[0-9]+$ ]] || wait=60
      echo "  … rate limited, waiting ${wait}s" >&2
      sleep "$wait"
      continue
    fi
    if [[ "$code" -lt 200 || "$code" -ge 300 ]]; then
      echo "  ! $method $path -> HTTP $code: $(head -c 400 "$TMP/body")" >&2
      return 1
    fi
    cat "$TMP/body"
    return 0
  done
  echo "  ! $method $path -> still rate limited after retries" >&2
  return 1
}

# api_all PATH_WITH_QUERY -> one JSON object {data: [...], included: [...]} from every page.
# Pages are kept in files and merged by jq reading them, never passed as arguments:
# Linux limits one argument to 128 KB, and a page of sites with their servers passes that.
api_all() {
  local path="$1" sep cursor="" pages
  [[ "$path" == *\?* ]] && sep='&' || sep='?'
  pages="$(mktemp -d "$TMP/pages.XXXXXX")"
  local n=0
  while :; do
    local url="$path${sep}page%5Bsize%5D=100"
    [[ -n "$cursor" ]] && url="$url&page%5Bcursor%5D=$(jq -rn --arg c "$cursor" '$c|@uri')"
    n=$((n + 1))
    api GET "$url" > "$pages/$(printf '%05d' "$n").json" || { rm -rf "$pages"; return 1; }
    cursor="$(jq -r '.meta.next_cursor // empty' "$pages/$(printf '%05d' "$n").json")"
    [[ -n "$cursor" ]] || break
  done
  jq -cs '{data: (map(.data // []) | add), included: (map(.included // []) | add | unique_by([.type, .id]))}' "$pages"/*.json
  rm -rf "$pages"
}

# repo_sites ALL_SITES_JSON -> TSV, one site from REPO per line:
# site_id server_id server_name site_name user php_version zero_downtime root_directory
# The repository URL may be "owner/repo", an https URL or an ssh URL: normalised to owner/repo.
repo_sites() {
  jq -r --arg repo "$REPO" '
    def norm: ascii_downcase | sub("^(https?://|git@)[^/:]+[/:]"; "") | sub("\\.git$"; "") | sub("/+$"; "");
    (.included // [] | map(select(.type == "servers") | {key: .id, value: .attributes.name}) | from_entries) as $servers
    | .data[]
    | select(((.attributes.repository.url // "") | norm) == ($repo | norm))
    | (.relationships.server.data.id // "") as $sid
    | [ .id, $sid, ($servers[$sid] // ("server " + $sid)), .attributes.name, (.attributes.user // ""),
        (.attributes.php_version // ""), (.attributes.zero_downtime_deployments // false), (.attributes.root_directory // "") ]
    | @tsv' <<<"$1"
}
