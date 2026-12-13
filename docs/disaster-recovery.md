# Disaster recovery

What to do when one of the four machines is lost, broken or stolen. Rebuilding is mostly
redeploying this repository: what matters is the few things that exist outside it.

## What lives where

| What | Where | If lost |
|---|---|---|
| Configuration | GitHub (`LeVraiBaptiste/nixos`) + clones on the workstations | Any clone |
| `secrets/server.yaml` | Decryptable by the desktop key, the backup key, the server host key | Any one of them |
| `private/vars.yaml` | Decryptable by the desktop key, the laptop key, the backup key | Any one of them |
| Backup age key | Password manager | Desktop key still works; create a new one |
| Nebula CA key + passphrase | Desktop `~/.config/nebula/ca.key` + password manager | New CA, re-enroll every host |
| Server state (`/srv` without media) | Server + restic repository on remote ([backups.md](backups.md)) | The other copy |
| Media (`/srv/media`) | Server only | Downloaded again by the arr apps |
| Desktop home | Desktop only, **not backed up** | Gone |

The password manager must hold: the **backup age key**, the **Nebula CA key and its
passphrase**, and the **OVH**, **GitHub** and **domain registrar** accounts. Without it, losing
the desktop and the server together is not recoverable.

## Laptop

Lowest impact: nothing exists only there.

**Broken**: reinstall, then
1. New personal age key (`age-keygen -o ~/.config/sops/age/keys.txt`), replace the laptop
   key in `.sops.yaml`, `sops updatekeys private/vars.yaml` from the desktop.
2. New Nebula key and certificate ([nebula-setup.md](nebula-setup.md), steps 3 and 4).
3. New SSH key in `modules/nixos/ssh.nix`, new `torrent-mode` key in `vars.nix`.
4. `rebuild`, then `rebuild-all` for the keys above.

**Stolen**: same, but revoke first, from the desktop:
1. Nebula: add the laptop certificate fingerprint to `pki.blocklist`
   ([nebula-setup.md](nebula-setup.md#revoking-a-host)). It is in the `workstation` group:
   SSH and HTTPS to the server.
2. Remove its SSH key (`modules/nixos/ssh.nix`) and its `torrent-mode` key (`vars.nix`).
3. Remove its age key from `.sops.yaml`, `sops updatekeys private/vars.yaml`. It never
   decrypted `secrets/server.yaml`; the personal values it could read are not secrets.
4. `rebuild-all`.

## Desktop

The desktop home is not backed up: whatever is not elsewhere (git remotes, cloud) is gone.

1. Get a clone of the repository (from the laptop, or GitHub).
2. Secrets: the backup age key from the password manager decrypts both files. Put it in
   `~/.config/sops/age/keys.txt` on the new desktop, or create a new personal key, add it
   to `.sops.yaml` and `sops updatekeys` both files.
3. Nebula CA: restore `~/.config/nebula/ca.key` from the password manager. Then a new key
   and certificate for the desktop ([nebula-setup.md](nebula-setup.md), steps 3 and 4).
4. SSH: new key in `modules/nixos/ssh.nix`; new `torrent-mode` key in `vars.nix`.
5. Backups: new prune key (`ssh-keygen -t ed25519 -N "" -C restic-prune@desktop -f
   ~/.ssh/restic-prune`) in `vars.backup.pruneKey`. Until then, the server keeps backing
   up; only the weekly prune is missing, which is harmless for weeks.
6. `rebuild`, then `rebuild remote` and `rebuild server`.

If the desktop was **stolen**, also revoke as for the laptop, and treat the CA key as
leaked only if its passphrase could be too (then: new CA, re-enroll every host).

## Server

Everything at home stops (Home Assistant, Thread, media, Authelia) until the restore.

### SSD lost, RAID intact

The OS, `/nix/store`, Docker and `/srv` are on the SSD (Kingston A400, motherboard SATA);
the media and the local backup are on the RAID 5. The server's keys are in the local
backup, so nothing changes in the repository.

1. Put in a new SSD and install NixOS on it (from the installer: GPT with a 1 MiB BIOS
   boot partition, ext4 for `/`), with SSH access for `bat`.
2. In `hosts/server/hardware-configuration.nix`, the UUID of the new `/`; in
   `hosts/server/default.nix`, the new SSD's `/dev/disk/by-id/` path for GRUB, the write
   cache rule and `smartDevices` (`modules/nixos/monitoring.nix`).
3. Restore the keys before deploying, so sops can decrypt the secrets:
   ```sh
   sudo mkdir -p /mnt/raid && sudo mount /dev/disk/by-uuid/975502a9-0f78-4e7c-93c5-cbda62706a69 /mnt/raid
   sudo nix-shell -p restic --run 'restic -r /mnt/raid/backups/server restore latest --target / --include /etc/ssh --include /etc/nebula --include /etc/machine-id'
   sudo systemctl restart sshd
   ```
   (restic asks for the password: `restic/password` in `secrets/server.yaml`, read it on
   the desktop with `sops -d`.) Then `ssh-keygen -R 10.20.0.3` on the workstations is
   not needed: the host key is the old one.
4. `rebuild server`, then restore `/srv`:
   ```sh
   ssh -t server 'sudo systemctl stop docker-compose && sudo restic-local restore latest --target / --include /srv && sudo systemctl start docker-compose'
   ```
   At most a day of state is lost (local backup at 03:00).
5. BIOS: hard-disk sequence with the SSD first.

### Machine lost

1. Install NixOS on the new machine (or disk), with `hosts/server/hardware-configuration.nix`
   regenerated if the hardware changed, and SSH access for `bat`.
2. Its SSH host key is new, so is its age key (`ssh-keyscan -t ed25519 <ip> | ssh-to-age`):
   replace the server key in `.sops.yaml`, `sops updatekeys secrets/server.yaml`.
3. Nebula: new key and certificate for the server ([nebula-setup.md](nebula-setup.md)).
4. If the Thread dongle was replaced: its `/dev/serial/by-id/` path in
   `hosts/server/default.nix` (`otbr_rcp_device`). The dongle only carries the radio
   firmware (OpenThread RCP, flash it if new); the network credentials are in `/srv/otbr`.
5. `rebuild server`, then stop the services and restore the state:
   ```sh
   ssh -t server 'sudo systemctl stop docker-compose && sudo restic-srv restore latest --target / && sudo systemctl start docker-compose'
   ```
   At most a day of state is lost (nightly backup at 03:30).
6. Media: the restored arr apps list what is missing; search it again from Sonarr/Radarr.
7. Accept the new host key on the workstations (`ssh-keygen -R 10.20.0.3`).

## Remote

No data is lost (the backups are a copy of the server), but everything from outside stops:
public access to Home Assistant and Jellyfin, and the Nebula lighthouse and relay. Away
from home, the laptop and the phone reach nothing; at home, use the LAN addresses
(`192.168.1.x`) once the existing tunnels drop. The server's copy of the public
certificates keeps LAN HTTPS working 30 to 60 days.

1. New server at OVH, NixOS installed with disko (`hosts/remote/disk-config.nix`).
2. If its address changed: `remote.ipv4`, `ipv6`, gateways and MAC in `private/vars.yaml`,
   the DNS records at the registrar, the Nebula lighthouse address in Mobile Nebula.
3. Its SSH host key: `vars.edgeCerts.remoteHostKey` (also pinned by the desktop's prune).
4. Nebula: new key and certificate for remote, first ([nebula-setup.md](nebula-setup.md)).
5. `rebuild remote`, then `rebuild-all` (static host map, pinned host key).
6. Backups: the repository starts empty; the next run (or `sudo systemctl start
   restic-backups-srv` on the server) makes a full snapshot.

## House lost (fire, burglary)

Desktop, server and probably laptop at once. What is left: remote, GitHub, the password
manager.

1. A new workstation: clone the repository, the backup age key as personal key, the
   Nebula CA key from the password manager. Enroll it (Nebula, SSH, age), as for the desktop.
2. A new server: as above, restoring `/srv` from remote.
3. Revoke the lost workstations if they may have been stolen.

Lost for good: the desktop home and the media (downloaded again).

## Checks worth repeating

- Once a year, restore a sample and check it ([backups.md](backups.md#common-tasks)):
  `restic-server restore latest --target /tmp/restore --include /srv/hass`, then
  `sqlite3 <db> 'PRAGMA integrity_check;'`.
- After changing the backup age key: decrypt with it alone from the laptop
  (`SOPS_AGE_KEY_FILE=<file> sops -d secrets/server.yaml`; the laptop key cannot).
