# homelab-template

A homelab template: Vaultwarden behind an outbound-only Cloudflare Tunnel,
Home Assistant, a LAN dashboard, and nightly local + Cloudflare R2 backups.

## Use this template

1. Click **Use this template** on GitHub. Keep your copy private: your
   deployment settings live in it.
2. Create a Cloudflare Tunnel with a public hostname for Vaultwarden (service
   `http://vaultwarden:80`), and an R2 bucket for off-site backups.
3. Pass your own Vaultwarden URL with `--domain` (or set `DOMAIN` in `.env`).
   There is no default; setup stops without it.
4. Set `HOMEPAGE_WEATHER_*` in `.env` for your location (see
   `.env.example`); the default is Greenwich. Push notifications use the EU Bitwarden relay
   (`api.bitwarden.eu`); change `PUSH_RELAY_URI` and `PUSH_IDENTITY_URI` in
   `docker-compose.yml` if your installation ID is from the US region.
5. Optional, for automatic Dependabot merges: templates do not copy branch
   protection, so add it yourself. Rulesets on private repositories need a
   paid GitHub plan.

   ```bash
   gh api -X POST repos/OWNER/REPO/rulesets --input .github/rulesets/require-ci.json
   gh repo edit --enable-auto-merge
   gh variable set DEPENDABOT_AUTOMERGE --body true
   ```

   Without the variable, the auto-merge workflow does nothing.

## How to start

On a Debian/Ubuntu host, restore an existing vault:

```bash
./setup.sh \
  --restore ~/vaultwarden-latest.tar.gz \
  --env-file ~/.vaultwarden.env \
  --rclone-config ~/.config/rclone/rclone.conf
```

Or create a brand-new empty vault:

```bash
./setup.sh --fresh --domain https://vault.example.com
```

A fresh vault allows signups. Create the first account, then set
`SIGNUPS_ALLOWED=false` in `.env` and run `./setup.sh` again. Until you do,
anyone who reaches the site can register.

Never run `docker compose up -d` against an existing vault with an empty
`vw-data/`. Always restore first.

Backups run nightly. Uploads require the `backup-crypt` rclone remote from
`rclone.conf.example`; the script refuses unencrypted uploads. Missing R2
configuration or a failed Home Assistant backup returns a failure while
preserving verified local archives. Setup on a new Home Assistant instance
skips its initial backup test until onboarding is complete, including when
restoring Vaultwarden. Setup without R2 also skips that test and warns that
off-site protection is not configured.

Create `backup-crypt` with `rclone config`, wrapping
`r2:vaultwarden/encrypted-backups`, with standard filename encryption. Keep
the crypt password and salt outside the server before using it. Run
`./scripts/backup.sh` to verify the path.

Each archive is checked offline before upload: SQLite integrity and referenced
attachments for Vaultwarden, core storage JSON for Home Assistant. These
checks do not replace an application restore drill. See
[backup verification and recovery](docs/recovery.md) for the recovery kit,
isolated application checks, and replacement-host recovery steps.

For backup failure and missed-run alerts, create a separate daily check in
Healthchecks and set `BACKUP_HEALTHCHECKS_URL` in `.env`. Allow 26 hours
between successes. Keep the existing `HEALTHCHECKS_URL` for the deployment
timer; its frequent successes must not hide a failed daily backup. Without
the backup URL, failures are logged but no external alert is sent.

Day-to-day commands:

```bash
./setup.sh --check    # verify an installed deployment without changing it
docker compose up -d  # start an already set-up deployment
./scripts/check.sh    # run the full validation suite (syntax, ShellCheck, compose config)
./setup.sh --help     # all options
```

## What to expect

| Service | Container | Host port | Purpose | Project |
| --- | --- | --- | --- | --- |
| Vaultwarden | `vaultwarden` | none, only reachable through the tunnel | Bitwarden-compatible password manager | [dani-garcia/vaultwarden](https://github.com/dani-garcia/vaultwarden) |
| Cloudflare Tunnel | `cloudflare-tunnel` | none, outbound connection only | The only HTTPS way in to Vaultwarden | [cloudflare/cloudflared](https://github.com/cloudflare/cloudflared) |
| Home Assistant | `homeassistant` | `8123` (LAN) | Home automation | [home-assistant/core](https://github.com/home-assistant/core) |
| Homepage | `homepage` | `3000` (LAN) | Dashboard: weather, host metrics, container status | [gethomepage/homepage](https://github.com/gethomepage/homepage) |
| Dozzle | `dozzle` | `8080` (LAN) | Live container log viewer | [amir20/dozzle](https://github.com/amir20/dozzle) |
| Glances | `glances` | none, Compose network only (`61208`) | Host metrics API for the dashboard | [nicolargo/glances](https://github.com/nicolargo/glances) |

Default LAN URLs: <http://homelab.local:3000> (dashboard),
<http://homelab.local:8080> (logs), <http://homelab.local:8123> (Home
Assistant). The `homelab.local` name works after running
`sudo ./scripts/configure-local-hostname.sh` once on the server; until then
use the server's IP address. The dashboard rejects IP requests by default:
set `HOMEPAGE_ALLOWED_HOSTS` (and `HOMEPAGE_LAN_HOST`) in `.env` to reach it
by IP.

Only Vaultwarden is meant to be reachable from the internet, and only through
the Cloudflare Tunnel. The other services bind to all host interfaces and
rely on your router or firewall keeping the server LAN-only; do not put the
host on a publicly routed network.

Dozzle, Homepage, and Glances use a Docker API proxy on a separate internal
network. Only the proxy mounts `docker.sock`; writes and unneeded API groups
are denied. The proxy uses Tecnativa's `3.4` image (HAProxy 3.4 branch, rebuilt
weekly), pinned by digest and verified on 2026-11-30. This dependency enforces
API restrictions that a read-only socket mount cannot provide. Read access
still includes container metadata and logs; keep dashboard and log access
limited to trusted users.

`./setup.sh --check` checks all enabled services and the public Vaultwarden
endpoint. A failed check prevents automatic deployment from recording success.

## Licence

MIT, see [LICENSE](LICENSE). `docker-socket-proxy/haproxy.cfg` is based on
[Tecnativa/docker-socket-proxy](https://github.com/Tecnativa/docker-socket-proxy),
licensed under Apache-2.0.
