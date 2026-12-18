# Docker Compose deployment — single compose project per host
{
  config,
  lib,
  pkgs,
  ...
}:
{
  options.homelab.compose.files = lib.mkOption {
    type = lib.types.attrsOf lib.types.path;
    description = "Files to include in /etc/docker-compose (name → path)";
  };

  config = {
    environment.etc."docker-compose".source = pkgs.linkFarm "compose" (
      lib.mapAttrsToList (name: path: { inherit name path; }) config.homelab.compose.files
    );

    systemd.services.docker-compose = {
      description = "Docker Compose services";
      after = [ "docker.service" ];
      requires = [ "docker.service" ];
      wantedBy = [ "multi-user.target" ];

      # A reload rather than a restart: `up -d` recreates only the containers whose
      # definition changed, where a restart (down then up) stops the whole stack. Config
      # files must be mounted by store path for their changes to show in the definition.
      reloadTriggers = lib.attrValues config.homelab.compose.files;

      serviceConfig =
        let
          up = "${pkgs.docker}/bin/docker compose -p homelab up -d --remove-orphans";
        in
        {
          Type = "oneshot";
          RemainAfterExit = true;
          WorkingDirectory = "/etc/docker-compose";
          ExecStart = up;
          ExecReload = up;
          ExecStop = "${pkgs.docker}/bin/docker compose -p homelab down";
        };
    };

    # The images use floating tags (latest, stable): without a pull they stay at the version
    # of the first deployment. Weekly, early Monday: after the nightly backup (03:30), so a
    # snapshot of the state always predates an update.
    systemd.services.docker-compose-update = {
      description = "Pull the Docker Compose images and recreate the updated containers";
      after = [
        "docker-compose.service"
        "network-online.target"
      ];
      requires = [ "docker-compose.service" ];
      wants = [ "network-online.target" ];
      serviceConfig = {
        Type = "oneshot";
        WorkingDirectory = "/etc/docker-compose";
      };
      # A registry rate limit (seen on lscr.io: all the images pulled at once) used to stop
      # the script at the pull, so no container was updated that week, not even the ones
      # whose image had come down. Fewer pulls at once, retried; whatever was pulled is
      # applied anyway, and the unit still fails afterwards so the Grafana alert fires.
      script = ''
        compose="${pkgs.docker}/bin/docker compose -p homelab"
        pulled=false
        for attempt in 1 2 3; do
          if $compose --parallel 4 pull --quiet; then
            pulled=true
            break
          fi
          echo "pull failed (attempt $attempt), retrying in a minute"
          sleep 60
        done
        $compose up -d --remove-orphans
        # The replaced images, now untagged
        ${pkgs.docker}/bin/docker image prune --force
        $pulled || { echo "some images could not be pulled, see above"; exit 1; }
      '';
    };

    systemd.timers.docker-compose-update = {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = "Mon 05:00";
        Persistent = true;
      };
    };
  };
}
