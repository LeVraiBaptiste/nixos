# Backups

The server's state is backed up every night with [restic](https://restic.net), twice:
off-site to remote, and locally to the server's RAID 5.

```
server ──(Nebula, REST, append-only)──▶ remote:/var/lib/restic/server ◀──(Nebula, SFTP)── desktop
 nightly backup 03:30                    encrypted repository          weekly prune + check

server (SSD) ──▶ server:/mnt/raid/backups/server     nightly backup 03:00, pruned by the server
```

| Module | Host | Role |
|---|---|---|
| `modules/nixos/backup-client.nix` | server | `restic-backups-srv` (remote) and `restic-backups-local` (RAID): stop the containers, snapshot `/srv`, restart them |
| `modules/nixos/backup-repo.nix` | remote | `restic-rest-server` on the Nebula address, append-only |
| `modules/nixos/backup-prune.nix` | desktop | `restic-prune-server`: retention and integrity check, and the `restic-server` wrapper |

## What is in it

`/srv` without what can be fetched again: the media, Jellyfin's artwork (`metadata/`), the
arr apps' `MediaCover/`, logs. The system itself is this repository.

The containers holding SQLite databases are stopped for each snapshot (about a minute,
twice a night), except caddy, gluetun and flaresolverr. Only the ones that were running
are restarted, even when the backup fails.

The local copy also holds the server's identity: its SSH host keys (the ed25519 one is
also its age key, which decrypts `secrets/server.yaml`), its Nebula key and its
`machine-id`. They stay out of remote. With them, a new SSD takes the server's place
without touching `.sops.yaml` or the Nebula certificates.

The local copy protects against the loss of the SSD (the OS and `/srv`), not of the
machine: the RAID sits in the same case. Remote covers that.

## Trust

- **remote** is internet-facing: it only stores what restic encrypted on the server. The
  password is `restic/password` in `secrets/server.yaml`.
- **server** can only add snapshots (`--append-only`): if it is compromised, its past
  backups stay intact.
- **desktop** holds the right to delete: SFTP as remote's `restic` user, with
  `~/.ssh/restic-prune`, from its Nebula address only. It reads the password with its
  personal age key. Before pruning it checks that every snapshot added since the last run
  is dated between that run and now: retention goes by the time a snapshot claims, so a
  compromised server could otherwise push future-dated or backdated snapshots and have
  the prune delete the real ones. On a mismatch nothing is deleted and
  `restic-prune-server` fails; inspect with `restic-server snapshots`.

Retention: 7 daily, 4 weekly, 6 monthly snapshots. Each prune also reads back 10% of the data.
The local repository has the same retention, applied by the server after each backup
(nothing to protect it from the server: it is on the same machine). Readable by root
only, encrypted with the same password.

## Monitoring

Each successful run writes its time to
`/var/lib/prometheus-node-exporter-textfile/restic-<name>.prom`, read by node_exporter
(`restic_backup_last_success_timestamp_seconds{backup="srv"|"local"}`). Grafana shows it
in the **Backups** dashboard and emails the Gmail account Authelia sends from
(`vars.smtp.username`, also the sender), when:

- **Backup late**: no success for more than 26 hours (a missed night, a failure, a timer
  that no longer runs). A backup that never succeeded counts as late.
- **Backup failed**: a `restic-backups-*` unit is in the failed state.

Reminders every 12 hours while it lasts. To check the mail path: Grafana > Alerting >
Contact points > email > Test.

## Common tasks

From the desktop, `restic-server` is restic already pointed at the repository:

```sh
restic-server snapshots
restic-server ls latest /srv/hass
restic-server diff <id1> <id2>

# Restore somewhere aside, then put it in place with the container stopped
restic-server restore latest --target /tmp/restore --include /srv/hass
```

On the server:

```sh
sudo systemctl start restic-backups-srv      # back up now
journalctl -u restic-backups-srv             # last runs
sudo restic-srv snapshots                    # wrapper created by the NixOS module
sudo systemctl start restic-backups-local    # local copy now
sudo restic-local snapshots
```

## Full server restore

See also [disaster-recovery.md](disaster-recovery.md).

1. Reinstall the server, update its age key (see [secrets.md](secrets.md)) and deploy.
2. `sudo systemctl stop docker-compose`
3. `sudo restic-srv restore latest --target /` (restores `/srv` in place)
4. `sudo systemctl start docker-compose`
