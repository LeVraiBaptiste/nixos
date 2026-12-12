# Nightly backup of the server's state (/srv without the media) to remote, with restic.
# The repository is append-only (modules/nixos/backup-repo.nix): this host can add
# snapshots but not delete them, the desktop prunes them. See docs/backups.md.
{
  config,
  lib,
  pkgs,
  vars,
  ...
}:
let
  docker = "${pkgs.docker}/bin/docker";
  # Compose services left running: nothing worth keeping in /srv, and stopping gluetun
  # would detach the containers that share its network
  keepRunning = [
    "caddy"
    "gluetun"
    "flaresolverr"
  ];
  # Containers stopped for the snapshot, to restart exactly those afterwards
  stopped = "/run/restic-backups-srv/stopped";
in
{
  sops.secrets."restic/password" = { };

  services.restic.backups.srv = {
    repository = "rest:http://${vars.nebula.hosts.remote.ip}:${toString vars.backup.port}/server";
    passwordFile = config.sops.secrets."restic/password".path;
    initialize = true;

    paths = [ "/srv" ];
    exclude = [
      # Downloaded again if lost
      "/srv/media"
      # Artwork, caches and logs: fetched or written again
      "/srv/jellyfin/config/metadata"
      "/srv/jellyfin/config/log"
      "/srv/*/MediaCover"
      "/srv/*/logs"
      # History of the former GitHub backup of the Home Assistant config
      "/srv/hass/config/.git"
    ];

    timerConfig = {
      OnCalendar = "*-*-* 03:30:00";
      Persistent = true;
    };

    # The SQLite databases (Home Assistant, the arr apps, Jellyfin, Authelia...) are only
    # consistent at rest: stop the containers for the snapshot, about a minute a night.
    # The cleanup runs even when the backup fails.
    backupPrepareCommand = ''
      ${docker} ps --filter label=com.docker.compose.project=homelab \
        --format '{{.Label "com.docker.compose.service"}} {{.Names}}' \
        | grep -vE '^(${lib.concatStringsSep "|" keepRunning}) ' \
        | cut -d' ' -f2 > ${stopped}
      xargs -r ${docker} stop < ${stopped}
    '';
    backupCleanupCommand = ''
      if [ -f ${stopped} ]; then
        xargs -r ${docker} start < ${stopped}
      fi
    '';
  };

  systemd.services.restic-backups-srv = {
    after = [ "nebula@homelab.service" ];
    wants = [ "nebula@homelab.service" ];
  };
}
