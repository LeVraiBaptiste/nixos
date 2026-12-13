# Nightly backups of the server's state (/srv without the media) with restic, twice:
#   - srv: to remote, off-site. The repository is append-only
#     (modules/nixos/backup-repo.nix): this host can add snapshots but not delete them,
#     the desktop prunes them.
#   - local: to the RAID 5, with the server's keys, to replace a dead SSD quickly.
# See docs/backups.md.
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
  # The SQLite databases (Home Assistant, the arr apps, Jellyfin, Authelia...) are only
  # consistent at rest: each job stops the containers for its snapshot (about a minute),
  # then restarts exactly those it stopped, even when the backup fails
  stopContainers =
    name:
    let
      stopped = "/run/restic-backups-${name}/stopped";
    in
    {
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

  # The local copy, on the RAID 5 (the OS and /srv are on the SSD)
  localRepository = "/mnt/raid/backups/server";

  # Each successful run writes its time for node_exporter's textfile collector
  # (modules/nixos/monitoring.nix): Grafana alerts when a backup is too old or failed.
  # ExecStartPost only runs once the backup (and the prune) succeeded.
  textfileDir = "/var/lib/prometheus-node-exporter-textfile";
  reportSuccess = name: {
    "restic-backups-${name}".serviceConfig.ExecStartPost =
      pkgs.writeShellScript "restic-${name}-success" ''
        file=${textfileDir}/restic-${name}.prom
        {
          echo '# HELP restic_backup_last_success_timestamp_seconds Time of the last successful restic backup.'
          echo '# TYPE restic_backup_last_success_timestamp_seconds gauge'
          echo "restic_backup_last_success_timestamp_seconds{backup=\"${name}\"} $(${pkgs.coreutils}/bin/date +%s)"
        } > "$file.tmp"
        ${pkgs.coreutils}/bin/mv "$file.tmp" "$file"
      '';
  };
in
{
  sops.secrets."restic/password" = { };

  # Off-site: remote, append-only
  services.restic.backups.srv = {
    repository = "rest:http://${vars.nebula.hosts.remote.ip}:${toString vars.backup.port}/server";
    passwordFile = config.sops.secrets."restic/password".path;
    initialize = true;
    paths = [ "/srv" ];
    inherit exclude;
    timerConfig = {
      OnCalendar = "*-*-* 03:30:00";
      Persistent = true;
    };
  }
  // stopContainers "srv";

  systemd.services = lib.mkMerge [
    {
      restic-backups-srv = {
        after = [ "nebula@homelab.service" ];
        wants = [ "nebula@homelab.service" ];
      };
      restic-backups-local.unitConfig.RequiresMountsFor = [ localRepository ];
    }
    (reportSuccess "srv")
    (reportSuccess "local")
  ];

  # Local: if the SSD dies, a new one is up again from here without the network, and
  # with the server's identity: its SSH host keys (also its age key for sops) and its
  # Nebula key, so neither secrets/server.yaml nor its Nebula certificate change. Those
  # keys stay out of the off-site copy. Pruned here: unlike remote, nothing to protect
  # it from this host.
  services.restic.backups.local = {
    repository = localRepository;
    passwordFile = config.sops.secrets."restic/password".path;
    initialize = true;
    paths = [
      "/srv"
      "/etc/ssh/ssh_host_ed25519_key"
      "/etc/ssh/ssh_host_ed25519_key.pub"
      "/etc/ssh/ssh_host_rsa_key"
      "/etc/ssh/ssh_host_rsa_key.pub"
      "/etc/ssh/ssh_host_mldsa44_ed25519_key"
      "/etc/ssh/ssh_host_mldsa44_ed25519_key.pub"
      "/etc/nebula/homelab.key"
      "/etc/machine-id"
    ];
    inherit exclude;
    # Before the off-site one, not at the same time: each stops the containers
    timerConfig = {
      OnCalendar = "*-*-* 03:00:00";
      Persistent = true;
    };
    pruneOpts = [
      "--keep-daily 7"
      "--keep-weekly 4"
      "--keep-monthly 6"
    ];
  }
  // stopContainers "local";

  systemd.tmpfiles.rules = [
    # restic creates the repository itself, readable by root only
    "d /mnt/raid/backups 0700 root root -"
    "d ${textfileDir} 0755 root root -"
  ];
}
