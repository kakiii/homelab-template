# Verify and recover backups

Run offline verification after downloading an off-site backup. A successful upload alone does not prove that a backup can be restored.

Never test a restore against production data. Never start an existing vault with an empty `vw-data/`. Do not start a second Home Assistant with host networking: restored integrations could control real devices.

## Keep recovery credentials outside this server

Keep these in a separate password manager or offline recovery kit:

- R2 account, bucket, and read credentials; the encrypted remote's rclone configuration, original crypt password, and salt. Rclone's obscured values are recoverable secrets, not secure encryption of the configuration.
- The deployment `.env`, Cloudflare Tunnel access, and the Git commit and image digests used by each service at backup time.
- Vault master passwords and two-factor recovery codes. A database backup cannot replace these.
- Home Assistant login recovery access, `secrets.yaml`, and any integration credentials managed outside `ha-config/`.
- The server's disk recovery and SSH access details, where applicable.

Keep `.env`, rclone configuration, archives, and decrypted scratch files out of Git. Test recovery using credentials from this kit, rather than relying on the server's existing session.

## Verify downloaded archives

Download both archives through the encrypted rclone remote, into a private scratch directory. Use its decrypted names when selecting the Vaultwarden and Home Assistant pair from the same backup run. Check that the remote is `crypt`, not the underlying R2 remote. See [rclone crypt](https://rclone.org/crypt/) for password and recovery requirements.

From the repository root, with Python 3.8 or newer:

```bash
umask 077
VW_ARCHIVE=/absolute/path/to/downloaded/vaultwarden-TIMESTAMP.tar.gz
HA_ARCHIVE=/absolute/path/to/downloaded/homeassistant-TIMESTAMP.tar.gz
python3 scripts/verify-backup.py vaultwarden "$VW_ARCHIVE"
python3 scripts/verify-backup.py homeassistant "$HA_ARCHIVE"
```

The verifier extracts into a private temporary directory and removes it afterward. It rejects unsafe paths, duplicate entries, links, and special files. It checks SQLite integrity, the Vaultwarden schema, and files referenced by attachment records. For Home Assistant it checks `configuration.yaml` exists and JSON storage entries parse, including core configuration and integration entries. Integration certificates and keys (`.pem` files) are preserved without JSON validation. It does not parse YAML, authenticate users, decrypt vault items, or contact devices.

Missing RSA keys do not prevent a Vaultwarden restore, but force users to log in again. Attachments are required when referenced by the database. Recorder history is deliberately excluded from Home Assistant archives. See the [Vaultwarden backup guide](https://github.com/dani-garcia/vaultwarden/wiki/Backing-up-your-vault).

## Isolated application checks

Use a disposable Linux Docker host with enough free space for decrypted copies. Use exactly the image digests that produced the backup, before trying an upgrade. The commands below read image IDs from the running deployment; for an older backup, replace them with its recorded digests. Pull missing images before disabling container networking.

Run the verification above first. Then, in the same Bash session:

```bash
DRILL_DIR=$(mktemp -d)
VW_DRILL="vaultwarden-restore-check-$$"
VW_IMAGE=$(docker inspect vaultwarden --format '{{.Image}}')
HA_IMAGE=$(docker inspect homeassistant --format '{{.Image}}')
cleanup_drill() {
  docker rm -f "$VW_DRILL" >/dev/null 2>&1 || true
  rm -rf "$DRILL_DIR"
}
trap cleanup_drill EXIT
mkdir "$DRILL_DIR/vaultwarden" "$DRILL_DIR/homeassistant"
tar --no-same-owner --no-same-permissions -xzf "$VW_ARCHIVE" \
  -C "$DRILL_DIR/vaultwarden"
tar --no-same-owner --no-same-permissions -xzf "$HA_ARCHIVE" \
  -C "$DRILL_DIR/homeassistant"
docker run -d --name "$VW_DRILL" --network none \
  --mount "type=bind,src=$DRILL_DIR/vaultwarden/vw-data,dst=/data" \
  --env SIGNUPS_ALLOWED=false \
  "$VW_IMAGE" >/dev/null
```

After startup, run the image's health check. Repeat after a short wait if startup is still in progress; a persistent failure needs investigation. Do not paste logs or restored configuration into public issues.

```bash
docker exec "$VW_DRILL" /healthcheck.sh >/dev/null
docker run --rm --network none --entrypoint python \
  --mount "type=bind,src=$DRILL_DIR/homeassistant,dst=/config" \
  "$HA_IMAGE" -m homeassistant --config /config --script check_config \
  >"$DRILL_DIR/homeassistant-check.log" 2>&1
```

The Vaultwarden check exercises database startup and migrations on a copy. The Home Assistant command checks YAML with the matching application version without running integrations. Neither container has network access, published ports, production mounts, or a Docker socket. Custom integrations that need missing packages can fail offline; record the failure and test on a disposable host with controlled network access, never by attaching the restored instance to the production LAN.

Record the archive timestamps, source commit, image digests, each exit status, and any unresolved error. Clean up the containers and decrypted copies before ending the shell:

```bash
cleanup_drill
trap - EXIT
```

These checks do not prove login, vault decryption, attachment downloads, or live Home Assistant integrations. Complete those checks during a controlled recovery drill with the original services stopped and a rollback copy preserved. Do not mark a full restore as passed until those checks succeed.

## Recover a failed server

1. Stop the old services and preserve their disks. Verify the downloaded pair before changing any data.
2. Check out the recorded Git commit on a clean replacement host. Restore `.env` separately, with mode `600`.
3. With Home Assistant stopped, extract the verified HA archive into a new, empty `ha-config/`, preserving the old directory separately. Do not merge old and restored `.storage` files. This repository's HA archive is a plain configuration tarball, not a Supervisor backup to import through the UI.
4. Restore Vaultwarden using `./setup.sh --restore "$VW_ARCHIVE" --env-file /secure/path/deployment.env`. This starts services, including the restored Home Assistant. The target must not contain an existing vault database. Keep the old database, WAL, and attachments together as a rollback copy; never overlay a snapshot database onto an old WAL.
5. Restore only the intended production instance's network access. Confirm vault login, decrypted items, one attachment download, HA login, integrations, and representative automations before retiring the rollback copy.
6. Restore encrypted off-site backup access and external success monitoring. Run a new backup and verify the resulting off-site pair.

The deployment setup starts services. Perform recovery during a maintenance window and prevent the old instance from reconnecting. For Home Assistant configuration checks, see the [official troubleshooting guide](https://www.home-assistant.io/docs/configuration/troubleshooting/).
