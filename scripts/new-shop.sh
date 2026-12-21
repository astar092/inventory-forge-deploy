#!/usr/bin/env bash
# Creates a new shop client: generates its files, then (as a separate step) sets it up on Forge.
#
#   scripts/new-shop.sh [KEY EMAIL PHONE] [options]   generate shops/KEY/; changes nothing on Forge.
#                                                     Asks for whatever is missing.
#   scripts/new-shop.sh apply KEY [SITE_ID]           create the shop on Forge from shops/KEY/. With SITE_ID, use
#                                                     that site, made by hand in Forge, instead of creating one
#
#   KEY     short name, e.g. dordoi-aibek: names the domain, database and S3 folder. Not SHOP_KEY,
#           which is a secret and is generated.
#   EMAIL   the client's login; "apply" creates the user as administrator and the app emails the password
#   PHONE   printed on receipts, e.g. 0555123456 or +996555123456
#
# The shop number (APP_SHOP_ID, the prefix of the shop's product barcodes) is the one in last-shop-id.txt
# plus 1. Generating a shop takes the number and updates that file: commit it.
#
# Options:
#   --number N           use this shop number instead, e.g. to share one between shops of a chain;
#                        last-shop-id.txt only changes if N is higher
#   --server ID_OR_NAME  Forge server to put the shop on
#   --name "NAME"        shop name, APP_NAME in .env: shown in the app, on receipts and in emails.
#                        Asked for if left out
#   --domain DOMAIN      e.g. aibek.abshop.kg; default: abshop-KEY.on-forge.com. A custom domain needs an
#                        A record pointing at the server before "apply"
#
# Files in shops/KEY/ (gitignored, they hold secrets):
#   .env               the site's environment
#   deploy.sh          Forge deployment script, copied from the newest shop
#   first-install.sh   commands run once after the first deployment: seed the database, create the client
#   message.txt        WhatsApp message for the client with links and login; "apply" prints it at the end
#   shop.json          the answers above, plus the Forge ids once created
#
# Passwords shared between shops are read from live shops, never stored in this repo: DB_* from the newest
# shop on the same server, S3 and mail from the newest shop anywhere.
#
# "apply" can be rerun after a failure: it continues where it stopped. It only ever seeds a database
# that it created itself.
#
# API helpers, .env loading and the token: scripts/lib/forge.sh. Works with macOS's bash 3.2.
set -euo pipefail
umask 077

DIR="$(cd "$(dirname "$0")/.." && pwd)"
. "$DIR/scripts/lib/forge.sh"
SHOPS_DIR="${SHOPS_DIR:-$DIR/shops}"
POLL="${POLL:-5}"
WAIT_TIMEOUT="${WAIT_TIMEOUT:-600}"
LAST_ID_FILE="${LAST_ID_FILE:-$DIR/last-shop-id.txt}"

die() { echo "$*" >&2; exit 1; }
usage() { die "usage: $0 [KEY EMAIL PHONE] [--server S] [--name N] [--domain D] [--number N]   |   $0 apply KEY [SITE_ID]"; }

valid_key() {
  [[ "$1" =~ ^[a-z0-9]+(-[a-z0-9]+)*$ && "${#1}" -le 40 && "$1" != apply ]] ||
    die "KEY must be lowercase letters, digits and single dashes (max 40), e.g. dordoi-aibek"
}

# --- generate ---------------------------------------------------------------

ask() {  # VARIABLE PROMPT: asks only if it is empty and there is a terminal
  [[ -n "${!1}" ]] && return 0
  [[ -t 0 ]] || die "Missing: $2"
  local reply
  read -r -p "$2: " reply
  printf -v "$1" '%s' "$reply"
}

normalise_phone() {  # -> +996 555 123 456, the format the other shops use
  local d
  [[ "$1" =~ ^[+0-9\ \(\)-]+$ ]] || return 1
  d="$(tr -cd '0-9' <<<"$1")"
  case "${#d}" in
    9) d="996$d" ;;
    10) [[ "$d" == 0* ]] || return 1; d="996${d#0}" ;;
  esac
  [[ "$d" =~ ^996([0-9]{3})([0-9]{3})([0-9]{3})$ ]] || return 1
  echo "+996 ${BASH_REMATCH[1]} ${BASH_REMATCH[2]} ${BASH_REMATCH[3]}"
}

site_env() {  # server_id site_id -> .env content
  api GET "/orgs/$ORG/servers/$1/sites/$2/environment" | jq -r '.data.attributes.content'
}

env_value() {  # FILE KEY -> the value as written, quotes included; fails if missing or empty
  local v
  v="$(tr -d '\r' < "$1" | awk -v k="$2=" 'index($0, k) == 1 {v = substr($0, length(k) + 1)} END {print v}')"
  [[ -n "$v" && "$v" != '""' && "$v" != null ]] || { echo "$2 is not set in the shop it is copied from" >&2; return 1; }
  printf '%s' "$v"
}

random_string() {  # LENGTH -> letters and digits
  local s=""
  while [[ "${#s}" -lt "$1" ]]; do s="$s$(openssl rand -base64 48 | tr -cd 'A-Za-z0-9')"; done
  printf '%s' "${s:0:$1}"
}

random_password() {  # -> e.g. maple-rocket-violin-47, easy to read out and type on a phone
  local words=() w n out=""
  while read -r -a w; do words+=("${w[@]}"); done < "$DIR/scripts/lib/words.txt"
  for _ in 1 2 3; do n="$(od -An -N4 -tu4 /dev/urandom | tr -d ' ')"; out="$out${words[$((n % ${#words[@]}))]}-"; done
  n="$(od -An -N4 -tu4 /dev/urandom | tr -d ' ')"
  printf '%s%s' "$out" "$((n % 90 + 10))"
}

generate() {
  local key="" number="" email="" phone="" server="" name="" domain="" n=0
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --server|--name|--domain|--number) [[ $# -ge 2 && -n "$2" ]] || usage; printf -v "${1#--}" '%s' "$2"; shift 2 ;;
      -*) usage ;;
      *) n=$((n + 1))
         case "$n" in 1) key="$1" ;; 2) email="$1" ;; 3) phone="$1" ;; *) usage ;; esac
         shift ;;
    esac
  done

  ask key "Key (e.g. dordoi-aibek)"
  key="${key#abshop-}"; valid_key "$key"
  local out="$SHOPS_DIR/$key"
  [[ ! -e "$out" ]] || die "$out already exists. Delete it to generate again, or run: $0 apply $key"
  local last_id
  last_id="$(tr -d '[:space:]' < "$LAST_ID_FILE")" || die "Cannot read $LAST_ID_FILE"
  [[ "$last_id" =~ ^[1-9][0-9]{0,4}$ ]] || die "$LAST_ID_FILE must hold the last used shop number"
  [[ -n "$number" ]] || number=$((last_id + 1))
  [[ "$number" =~ ^[1-9][0-9]{0,4}$ ]] || die "Shop number must be 1-99999"
  ask email "Client email"
  [[ "$email" =~ ^[A-Za-z0-9._%+-]+@[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+$ ]] || die "Not an email address: $email"
  ask phone "Client phone"
  local raw_phone="$phone"
  phone="$(normalise_phone "$raw_phone")" || die "Not a Kyrgyz phone number (0555123456 or +996555123456): $raw_phone"
  if [[ -z "$name" ]]; then
    local suggested
    suggested="$(tr '-' ' ' <<<"$key" | awk '{for (i = 1; i <= NF; i++) $i = toupper(substr($i, 1, 1)) substr($i, 2); print}')"
    [[ -t 0 ]] || die "Missing: shop name (--name \"$suggested\")"
    ask name "Shop name, shown to customers (Enter for \"$suggested\")"
    [[ -n "$name" ]] || name="$suggested"
  fi
  [[ "$name" != *[\"\\\$\`]* && "$name" != *$'\n'* ]] || die 'The name must not contain " \ $ or `'
  [[ -n "$domain" ]] || domain="abshop-$key.on-forge.com"
  [[ "$domain" =~ ^[a-z0-9-]+(\.[a-z0-9-]+)+$ ]] || die "Not a domain: $domain"

  forge_init
  local sites servers
  sites="$(api_all "/orgs/$ORG/sites?include=server")"
  servers="$(api_all "/orgs/$ORG/servers")"
  # newest first: site_id server_id server_name php_version created_at; servers with shops only
  jq -r --arg repo "$REPO" --argjson servers "$(jq -c '.data | map({key: .id, value: .attributes.name}) | from_entries' <<<"$servers")" '
    def norm: ascii_downcase | sub("^(https?://|git@)[^/:]+[/:]"; "") | sub("\\.git$"; "") | sub("/+$"; "");
    [.data[] | select(((.attributes.repository.url // "") | norm) == ($repo | norm))]
    | sort_by(.attributes.created_at) | reverse[]
    | .relationships.server.data.id as $s | [.id, $s, ($servers[$s] // "?"), .attributes.php_version, .attributes.created_at] | @tsv' \
    <<<"$sites" > "$TMP/shops.tsv"
  [[ -s "$TMP/shops.tsv" ]] || die "No existing shops from $REPO to copy settings from"

  if [[ -z "$server" && -t 0 ]]; then
    echo "Servers with shops:"
    awk -F'\t' '{c[$2 "\t" $3]++} END {for (s in c) print s "\t" c[s] " shops"}' "$TMP/shops.tsv" | sort -t$'\t' -k2 | column -t -s $'\t'
  fi
  ask server "Server (id or name)"
  local db_site server_id server_name php_version shared_site shared_server
  IFS=$'\t' read -r db_site server_id server_name php_version _ < <(awk -F'\t' -v s="$server" '$2 == s || $3 == s' "$TMP/shops.tsv") ||
    die "No server '$server' with shops from $REPO"
  IFS=$'\t' read -r shared_site shared_server _ < "$TMP/shops.tsv"

  local server_ip database="forge_${key//-/_}" existing_dbs
  server_ip="$(jq -r --arg s "$server_id" '.data[] | select(.id == $s) | .attributes.ip_address' <<<"$servers")"
  if jq -e --arg d "$domain" 'any(.data[]; .attributes.name == $d)' <<<"$sites" >/dev/null; then die "A site named $domain already exists on Forge"; fi
  existing_dbs="$(api_all "/orgs/$ORG/servers/$server_id/database/schemas")"
  if jq -e --arg d "$database" 'any(.data[]; .attributes.name == $d)' <<<"$existing_dbs" >/dev/null; then die "Database $database already exists on $server_name"; fi

  site_env "$server_id" "$db_site" > "$TMP/db.env"
  site_env "$shared_server" "$shared_site" > "$TMP/shared.env"
  api GET "/orgs/$ORG/servers/$shared_server/sites/$shared_site/deployments/script" | jq -j '.data.attributes.content // empty' > "$TMP/deploy.sh"
  [[ -s "$TMP/deploy.sh" ]] || die "Shop $shared_site has no deployment script to copy"

  # Assigned one by one so that a missing value stops the script
  local db_user db_password mail_user mail_password mail_from aws_id aws_secret aws_region aws_bucket
  db_user="$(env_value "$TMP/db.env" DB_USERNAME)"
  db_password="$(env_value "$TMP/db.env" DB_PASSWORD)"
  mail_user="$(env_value "$TMP/shared.env" MAIL_USERNAME)"
  mail_password="$(env_value "$TMP/shared.env" MAIL_PASSWORD)"
  mail_from="$(env_value "$TMP/shared.env" MAIL_FROM_ADDRESS)"
  aws_id="$(env_value "$TMP/shared.env" AWS_ACCESS_KEY_ID)"
  aws_secret="$(env_value "$TMP/shared.env" AWS_SECRET_ACCESS_KEY)"
  aws_region="$(env_value "$TMP/shared.env" AWS_DEFAULT_REGION)"
  aws_bucket="$(env_value "$TMP/shared.env" AWS_BUCKET)"

  local work="$TMP/shop"
  mkdir "$work"
  cat > "$work/.env" <<ENV
APP_NAME="$name"
APP_TELEPHONE="$phone"
APP_ENV=production
APP_KEY=base64:$(openssl rand -base64 32)
APP_DEBUG=false
APP_URL="https://$domain"

SHOP_KEY=$(random_string 24)
APP_SHOP_ID=$number
MEDIA_DISK=s3
PUBLIC_ROOT_ENABLED=false

LOG_CHANNEL=stack
LOG_DEPRECATIONS_CHANNEL=null
LOG_LEVEL=debug

DB_CONNECTION=mysql
DB_HOST=127.0.0.1
DB_PORT=3306
DB_DATABASE=$database
DB_USERNAME=$db_user
DB_PASSWORD=$db_password

BROADCAST_DRIVER=log
CACHE_DRIVER=file
FILESYSTEM_DISK=local
QUEUE_CONNECTION=sync
SESSION_DRIVER=file
SESSION_LIFETIME=120

MAIL_MAILER=smtp
MAIL_HOST=$(env_value "$TMP/shared.env" MAIL_HOST)
MAIL_PORT=$(env_value "$TMP/shared.env" MAIL_PORT)
MAIL_USERNAME=$mail_user
MAIL_PASSWORD=$mail_password
MAIL_ENCRYPTION=$(env_value "$TMP/shared.env" MAIL_ENCRYPTION)
MAIL_FROM_ADDRESS=$mail_from
MAIL_FROM_NAME="\${APP_NAME}"

AWS_ACCESS_KEY_ID=$aws_id
AWS_SECRET_ACCESS_KEY=$aws_secret
AWS_DEFAULT_REGION=$aws_region
AWS_BUCKET=$aws_bucket
AWS_USE_PATH_STYLE_ENDPOINT=false
AWS_PROJECT_KEY="abshop_${key//-/_}"

ANTHROPIC_API_KEY=
ANTHROPIC_MODEL=claude-opus-5
ANTHROPIC_EFFORT=medium
ANTHROPIC_MAX_TOOL_ITERATIONS=8
ANTHROPIC_BOT_ENABLED=false
ANTHROPIC_WEB_SEARCH_ENABLED=false
# Claude bot spend per month for the whole shop, in USD; 0 = no limit
ANTHROPIC_MONTHLY_BUDGET_USD=10

# SELECT-only MySQL user for the AI bot's SQL fallback
DB_READONLY_USERNAME=
DB_READONLY_PASSWORD=

TELEGRAM_BOT_TOKEN=
TELEGRAM_BOT_USERNAME=
ENV
  cp "$TMP/deploy.sh" "$work/deploy.sh"

  # The client is created by the app's own code, as the admin page does it: it also registers them on the
  # authorization shop (abshop.kg) and emails the password. The name goes in as base64, so no quoting issues.
  local php password; password="$(random_password)"
  php='\Illuminate\Support\Facades\Auth::onceUsingId(1); $e = "'"$email"'";'
  php="$php"' if (!\App\Models\User::where("email", $e)->exists()) { app(\App\Modules\User\UserFacade::class)->createUser(['
  php="$php"'"name" => base64_decode("'"$(printf '%s' "$name" | base64 | tr -d '\n')"'"), "email" => $e, "password" => "'"$password"'", "phone_number" => "'"$phone"'", "is_active" => 1,'
  php="$php"' "role_id" => \Spatie\Permission\Models\Role::where("name", "Администратор")->value("id")]); } echo "SHOP_"."STEP_OK";'
  {
    echo "# Run once, in order, by: scripts/new-shop.sh apply $key. The first one ERASES the shop's database."
    echo 'php artisan migrate:fresh --seed --force && php artisan db:seed --class=NewPermissionSeeder --force && echo SHOP_STEP_OK'
    echo "php artisan tinker --execute='$php'"
  } > "$work/first-install.sh"

  cat > "$work/message.txt" <<MESSAGE
Здравствуйте! Ваш магазин «${name}» в AB Shop готов.

Войти в программу можно через веб-версию или мобильное приложение:

Веб-версия: https://$domain/
iPhone: https://apps.apple.com/kg/app/ab-shop/id6449993066
Android: https://play.google.com/store/apps/details?id=com.ab_shop.mobile

Данные для входа:
Логин: $email
Пароль: $password

После первого входа рекомендуем сменить пароль.

Кроме того, в AB Shop бесплатно входит онлайн-каталог вашего магазина. Его можно отправлять клиентам:
https://$domain/catalog

Если появятся вопросы, пишите, я на связи.
MESSAGE

  jq -n --arg key "$key" --argjson number "$number" --arg email "$email" --arg phone "$phone" --arg name "$name" \
    --arg domain "$domain" --arg database "$database" --arg server_id "$server_id" --arg server_name "$server_name" \
    --arg server_ip "$server_ip" --arg php "$(tr -cd '0-9' <<<"$php_version")" \
    '{key: $key, number: $number, email: $email, phone: $phone, name: $name, domain: $domain, database: $database,
      server_id: $server_id, server_name: $server_name, server_ip: $server_ip, php_version: ("php" + $php)}' > "$work/shop.json"

  mkdir -p "$SHOPS_DIR"
  mv "$work" "$out"
  if [[ "$number" -gt "$last_id" ]]; then echo "$number" > "$LAST_ID_FILE"; fi

  echo "Generated $out: .env, deploy.sh, first-install.sh, message.txt, shop.json"
  echo
  jq -r '"  Name      \(.name)\n  Number    \(.number)\n  Client    \(.email), \(.phone)\n  URL       https://\(.domain)\n  Server    \(.server_name) (\(.server_id), \(.server_ip))\n  Database  \(.database)"' "$out/shop.json"
  echo
  [[ "$domain" == *.on-forge.com ]] || echo "First add a DNS record: $domain  A  $server_ip"
  echo "Nothing is on Forge yet. Check the files, then create the shop: $0 apply $key"
}

# --- apply --------------------------------------------------------------------

get() { jq -r --arg k "$1" '.[$k] // empty' "$SHOP/shop.json"; }
save() {  # KEY VALUE
  jq --arg k "$1" --arg v "$2" '.[$k] = $v' "$SHOP/shop.json" > "$TMP/shop.json" && cp "$TMP/shop.json" "$SHOP/shop.json"
}

# wait_for LABEL PATH JQ_STATUS OK_REGEX [FAILED_REGEX]
wait_for() {
  local started status; started="$(date +%s)"
  while :; do
    status="$(api GET "$2" | jq -r "$3")" || status="unknown"
    [[ "$status" =~ ^($4)$ ]] && { echo "= $1: $status"; return 0; }
    [[ -n "${5:-}" && "$status" =~ ^($5)$ ]] && { echo "! $1: $status" >&2; return 1; }
    [[ $(($(date +%s) - started)) -lt "$WAIT_TIMEOUT" ]] || { echo "! $1: still '$status' after ${WAIT_TIMEOUT}s" >&2; return 1; }
    sleep "$POLL"
  done
}

# Runs a command on the site once. An earlier run that worked, or is still going, is found on Forge and not repeated.
run_once() {  # LABEL COMMAND
  local commands id="" cid output
  commands="$(api_all "$SITE_PATH/commands")"
  for cid in $(jq -r --arg c "$2" '.data[] | select(.attributes.command == $c and (.attributes.status | IN("waiting", "running", "finished"))) | .id' <<<"$commands"); do
    wait_for "$1" "$SITE_PATH/commands/$cid" '.data.attributes.status' 'finished|failed|timeout' || return 1
    output="$(api GET "$SITE_PATH/commands/$cid/output" | jq -r '.data.attributes.output // empty')"
    [[ "$output" == *SHOP_STEP_OK* ]] && { echo "= $1: already done"; return 0; }
  done
  id="$(api POST "$SITE_PATH/commands" "$(jq -cn --arg c "$2" '{command: $c}')" | jq -r '.data.id // empty')"
  if [[ -z "$id" ]]; then   # the response may not carry the id: find the command we just started
    id="$(api_all "$SITE_PATH/commands" | jq -r --arg c "$2" '[.data[] | select(.attributes.command == $c)] | max_by(.id | tonumber) | .id // empty')"
  fi
  [[ -n "$id" ]] || die "! $1: Forge did not return the command; check the site's Commands page before rerunning"
  wait_for "$1" "$SITE_PATH/commands/$id" '.data.attributes.status' 'finished|failed|timeout'
  output="$(api GET "$SITE_PATH/commands/$id/output" | jq -r '.data.attributes.output // empty')"
  # tinker can exit 0 after an exception, so success is the marker the command prints last
  [[ "$output" == *SHOP_STEP_OK* ]] || { tail -n 25 <<<"$output" | sed 's/^/    | /' >&2; die "! $1 failed"; }
}

apply() {
  [[ $# -eq 1 || ( $# -eq 2 && "$2" =~ ^[0-9]+$ ) ]] || usage
  local key="${1#abshop-}"; valid_key "$key"
  SHOP="$SHOPS_DIR/$key"
  local f
  for f in .env deploy.sh first-install.sh shop.json; do [[ -s "$SHOP/$f" ]] || die "Missing $SHOP/$f. Generate the shop first: $0 $key"; done
  [[ -z "$(get done_at)" ]] || die "$key was already set up on $(get done_at). Nothing done."
  local server_id domain database server
  server_id="$(get server_id)"; domain="$(get domain)"; database="$(get database)"

  if [[ "$domain" != *.on-forge.com ]]; then
    command -v dig >/dev/null || die "dig is required to check the DNS of $domain"
    dig +short A "$domain" | grep -qxF "$(get server_ip)" || die "$domain does not point at $(get server_name) yet. Add the DNS record: $domain  A  $(get server_ip)"
  fi

  forge_init
  server="/orgs/$ORG/servers/$server_id"
  echo "Creating $domain on $(get server_name)"

  # 1. database. One that this script did not create is never used: the first install erases it.
  local id
  if [[ -z "$(get database_id)" ]]; then
    id="$(api_all "$server/database/schemas" | jq -r --arg d "$database" '.data[] | select(.attributes.name == $d) | .id')"
    [[ -z "$id" ]] || die "Database $database already exists (id $id) and shop.json does not say this script created it. Nothing done."
    id="$(api POST "$server/database/schemas" "$(jq -cn --arg n "$database" '{name: $n}')" | jq -r '.data.id // empty')"
    [[ -n "$id" ]] || die "Forge did not return the database id. Check the server's databases before rerunning."
    save database_id "$id"
  fi
  wait_for "database $database" "$server/database/schemas/$(get database_id)" '.data.attributes.status' installed

  # 2. site
  if [[ -n "${2:-}" && "${2:-}" != "$(get site_id)" ]]; then
    [[ -z "$(get deployed)" ]] || die "$key is already deployed to site $(get site_id). Nothing done."
    api_all "$server/sites" | jq -e --arg id "$2" --arg d "$domain" 'any(.data[]; .id == $id and .attributes.name == $d)' >/dev/null ||
      die "Site $2 is not $domain on $(get server_name). Nothing done."
    save site_id "$2"
  fi
  if [[ -z "$(get site_id)" ]]; then
    local mode=custom site_name="$domain" body
    [[ "$domain" == *.on-forge.com ]] && { mode=on-forge; site_name="${domain%.on-forge.com}"; }
    id="$(api_all "$server/sites" | jq -r --arg d "$domain" '.data[] | select(.attributes.name == $d) | .id')"
    [[ -z "$id" ]] || die "Site $domain already exists (id $id) and shop.json does not say this script created it. Nothing done."
    body="$(jq -cn --arg name "$site_name" --arg mode "$mode" --arg php "$(get php_version)" --arg repo "$REPO" --argjson db "$(get database_id)" '
      {type: "custom", domain_mode: $mode, name: $name, www_redirect_type: "from-www", allow_wildcard_subdomains: false,
       web_directory: "/public", is_isolated: false, php_version: $php, zero_downtime_deployments: true,
       shared_paths: [{from: "storage", to: "storage"}], source_control_provider: "github", repository: $repo, branch: "main",
       database_id: $db, install_composer_dependencies: false, push_to_deploy: false}')"
    id="$(api POST "$server/sites" "$body" | jq -r '.data.id // empty')"
    [[ -n "$id" ]] || die "Forge did not return the site id. Check the server's sites before rerunning."
    save site_id "$id"
  fi
  local site_id; site_id="$(get site_id)"
  SITE_PATH="$server/sites/$site_id"
  # a single site is read at the organization level; under the server that path only takes PUT and DELETE
  local site_read="/orgs/$ORG/sites/$site_id"
  wait_for "site $site_id" "$site_read" '.data.attributes | if .repository.status == "installed" then .status else (if .status == "failed" then .status else "installing" end) end' \
    'installed|deployed|never-deployed' failed

  # Stop if Forge set it up differently from the other shops, before anything is deployed to it
  local actual want="$domain /home/forge/$domain/current/public true"
  actual="$(api GET "$site_read" | jq -r '.data.attributes | "\(.name) \(.web_directory) \(.zero_downtime_deployments)"')"
  if [[ "$actual" != "$want" ]]; then
    cat >&2 <<MSG
! Site $site_id is not set up like the other shops, so nothing was deployed and no email was sent.
    want: $want
    got:  $actual   (name, web directory, zero-downtime)
  Forge can only turn on zero-downtime when a site is created. In Forge, on $(get server_name):
    1. delete site $site_id, but keep the database $database
    2. create the site again: $domain, $REPO, branch main, web directory /public, zero-downtime on,
       database $database, push to deploy off
    3. run: $0 apply $key NEW_SITE_ID
MSG
    exit 1
  fi

  # 3. HTTPS for a custom domain; on-forge.com has it already
  if [[ "$domain" != *.on-forge.com ]]; then
    local record certs
    record="$(api_all "$SITE_PATH/domains" | jq -r --arg d "$domain" '.data[] | select(.attributes.name == $d) | .id')"
    [[ -n "$record" ]] || die "Forge has no domain record for $domain"
    certs="$SITE_PATH/domains/$record/certificates"
    if [[ "$(api_all "$certs" | jq '.data | length')" == 0 ]]; then
      api POST "$certs" '{"type":"letsencrypt","letsencrypt":{"verification_method":"http-01","key_type":"ecdsa"}}' >/dev/null
    fi
    wait_for "certificate" "$certs" 'if any(.data[]; .attributes.active) then "active" else (.data[0].attributes.status // "pending") end' active failed
  fi

  # 4. deployment retention, script and environment, 5. first deployment
  if [[ -z "$(get deployed)" ]]; then
    # keep 1 release like the other shops; Forge's default is 4
    api PUT "$SITE_PATH" '{"deployment_retention":1}' >/dev/null
    wait_for "deployment retention" "$site_read" '.data.attributes.deployment_retention' 1
    api PUT "$SITE_PATH/deployments/script" "$(jq -Rsc '{content: ., auto_source: false}' "$SHOP/deploy.sh")" >/dev/null
    echo "= deployment script set"
    api PUT "$SITE_PATH/environment" "$(jq -Rsc '{environment: .}' "$SHOP/.env")" >/dev/null
    wait_for "environment" "$SITE_PATH/environment" ".data.attributes.content // \"\" | if contains(\"DB_DATABASE=$database\") then \"set\" else \"pending\" end" set
    "$DIR/scripts/forge-deploy.sh" apply-one "$site_id"
    save deployed yes
  fi

  # 6. seed the database and create the client
  local commands=() line
  while IFS= read -r line || [[ -n "$line" ]]; do
    [[ -z "$line" || "$line" == \#* ]] || commands+=("$line")
  done < "$SHOP/first-install.sh"
  [[ "${#commands[@]}" -eq 2 ]] || die "$SHOP/first-install.sh must have exactly 2 commands"
  if [[ -z "$(get seeded)" ]]; then run_once "database seed" "${commands[0]}"; save seeded yes; fi
  run_once "client user" "${commands[1]}"

  # 7. scheduler cron
  "$DIR/scripts/forge-scheduler.sh" apply-one "$site_id"

  save done_at "$(date '+%Y-%m-%d %H:%M')"
  echo
  echo "Done: https://$domain (site $site_id). The app emailed the password to $(get email)."
  echo "The built-in admin@test.com user has SHOP_KEY from $SHOP/.env as its password."
  echo "Refresh the site list with: scripts/list-sites.sh"
  if [[ -s "$SHOP/message.txt" ]]; then
    echo
    echo "If the client already had an abshop.kg account, the mobile app still takes their old password: adjust the message."
    echo "Message for the client ($SHOP/message.txt):"
    echo "----------------------------------------"
    cat "$SHOP/message.txt"
    echo "----------------------------------------"
  fi
}

case "${1:-}" in
  apply) shift; apply "$@" ;;
  -h|--help) awk 'NR > 1 { if (!/^#/) exit; sub(/^# ?/, ""); print }' "$0" ;;
  *) generate "$@" ;;
esac
