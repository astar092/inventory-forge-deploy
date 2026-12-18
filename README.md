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


The scheduler cron is `php<version> /home/<user>/<site>/artisan schedule:run`, hourly at :00. Tasks not scheduled on the hour won't run; use `FREQUENCY=minutely` if needed.
