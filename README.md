# inventory-forge-deploy

Ops scripts for the shop sites on Laravel Forge. Each shop is a separate Forge site deployed from [`astar092/inventory`](https://github.com/astar092/inventory); the scripts find those sites through the Forge API by repository, so sites from other repositories are never changed.

Needs `bash`, `curl` and `jq`, plus a Forge API token in `FORGE_API_TOKEN` or `~/.forge-token` (`pbpaste > ~/.forge-token && chmod 600 ~/.forge-token`). Settings such as `FORGE_ORG=astar` go in `.env` (gitignored; see [`.env.example`](.env.example)); variables set in the shell override it. Never commit the token.

## Commands

| Command | What it does |
|---|---|
| `scripts/list-sites.sh` | List every site in the organization (any repository, `*` = inventory) and save it to [`sites.txt`](sites.txt). Read-only. |
| `scripts/forge-scheduler.sh` | Plan: show which inventory sites have the Laravel scheduler cron and which would get it. Read-only. |
| `scripts/forge-scheduler.sh apply-one <site_id>` | Add the scheduler cron to one site. |
| `scripts/forge-scheduler.sh apply-server <server_id_or_name>` | Add it to every inventory site on one server. |
| `scripts/forge-scheduler.sh apply-all` | Add it to every inventory site that is missing it. Safe to rerun. |
| `scripts/forge-php-patch.sh` | Plan: show the installed PHP 8.3 patch on each server with inventory sites. Read-only. |
| `scripts/forge-php-patch.sh apply-one <server_id_or_name>` | Update PHP 8.3 to its latest patch on one server, and wait until it's done. |
| `scripts/forge-php-patch.sh apply-all` | Do the same on every such server, one at a time. Safe to rerun. Set `PHP=8.2` for another version. |
| `scripts/forge-deploy.sh` | Plan: list the inventory sites on `main` that would be deployed, flagging ones with Forge quick deploy on. Read-only. |
| `scripts/forge-deploy.sh apply-one <site_id>` | Deploy one site and wait for it. |
| `scripts/forge-deploy.sh apply-server <server_id_or_name>` | Deploy every inventory site on one server. |
| `scripts/forge-deploy.sh apply-all` | Deploy every site on the canary server (`CANARY_SERVER`, default 992004, ABShop-BUM-All) first, then the rest only if they all finished. |

Deploys run one at a time per server (`PER_SERVER`) with servers in parallel, and each one is followed until Forge reports `finished` or a failure; a failure prints the end of its log and makes the exit code non-zero. `DEPLOY_EXCLUDE` skips sites; its default, listed at the top of the script, holds the 4 sites nothing has ever deployed.

Deploys are manual: nothing deploys on a push to `astar092/inventory`, and Forge quick deploy is off on these sites. Run the script locally, or use **Actions → Deploy inventory sites → Run workflow** in this repo, which runs the same script on GitHub. The workflow needs the secret `FORGE_API_TOKEN` in a `production` environment limited to the `main` branch; use a Forge token made for it, not your `~/.forge-token`.

The scheduler cron is `php<version> /home/<user>/<site>/artisan schedule:run`, hourly at :00. Tasks not scheduled on the hour won't run; use `FREQUENCY=minutely` if needed.
