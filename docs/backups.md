# Backups

The server's state is backed up every night to remote with [restic](https://restic.net).

```
server ──(Nebula, REST, append-only)──▶ remote:/var/lib/restic/server ◀──(Nebula, SFTP)── desktop
 nightly backup 03:30                    encrypted repository          weekly prune + check
```

| Module | Host | Role |
|---|---|---|
| `modules/nixos/backup-client.nix` | server | `restic-backups-srv`: stops the containers, snapshots `/srv`, restarts them |
| `modules/nixos/backup-repo.nix` | remote | `restic-rest-server` on the Nebula address, append-only |
| `modules/nixos/backup-prune.nix` | desktop | `restic-prune-server`: retention and integrity check, and the `restic-server` wrapper |

## What is in it

`/srv` without what can be fetched again: the media, Jellyfin's artwork (`metadata/`), the
arr apps' `MediaCover/`, logs. The system itself is this repository.

The containers holding SQLite databases are stopped for the snapshot (about a minute a
night), except caddy, gluetun and flaresolverr. Only the ones that were running are
restarted, even when the backup fails.

## Trust

- **remote** is internet-facing: it only stores what restic encrypted on the server. The
  password is `restic/password` in `secrets/server.yaml`.
- **server** can only add snapshots (`--append-only`): if it is compromised, its past
  backups stay intact.
- **desktop** holds the right to delete: SFTP as remote's `restic` user, with
  `~/.ssh/restic-prune`, from its Nebula address only. It reads the password with its
  personal age key.

Retention: 7 daily, 4 weekly, 6 monthly snapshots. Each prune also reads back 10% of the data.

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
```

## Full server restore

See also [disaster-recovery.md](disaster-recovery.md).

1. Reinstall the server, update its age key (see [secrets.md](secrets.md)) and deploy.
2. `sudo systemctl stop docker-compose`
3. `sudo restic-srv restore latest --target /` (restores `/srv` in place)
4. `sudo systemctl start docker-compose`
