# Shared, non-secret values (committed). Secrets live in secrets/*.yaml (sops).
# Personal values (domain, public IP, identities) are merged on top from private/ (see flake.nix).
{
  timezone = "Europe/Paris";

  # Nebula mesh (modules/nixos/nebula.nix). Groups are baked into each certificate by
  # scripts/nebula-cert.sh: changing them means signing the host again.
  nebula = {
    port = 4242;
    lan = "192.168.1.0/24";
    hosts = {
      remote = {
        ip = "10.20.0.1";
        groups = [ "lighthouse" ];
      };
      desktop = {
        ip = "10.20.0.2";
        groups = [ "workstation" ];
      };
      server = {
        ip = "10.20.0.3";
        groups = [ "server" ];
      };
      phone = {
        ip = "10.20.0.4";
        groups = [ "phone" ];
      };
      laptop = {
        ip = "10.20.0.5";
        groups = [ "workstation" ];
      };
    };
  };

  # Public certificates: remote's Caddy obtains them (Let's Encrypt), the server pulls a
  # copy over Nebula so LAN clients can reach it directly (modules/nixos/edge-certs.nix)
  edgeCerts = {
    # The server's pull key (private part in secrets/server.yaml)
    clientKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIEkNjxaFXh5qQ8L5myIWuhSuzxsM6OYi3474GDKxs/x9 edge-certs@server";
    # remote's SSH host key, pinned by the server
    remoteHostKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIPc84sS3+X2y37sWX7zQAJY9q1YJnvR2v0E03DXhkg10";
  };

  # Server backups to remote with restic (modules/nixos/backup-*.nix, docs/backups.md)
  backup = {
    port = 8000;
    # The desktop's key to prune them over SFTP (~/.ssh/restic-prune, no passphrase)
    pruneKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIFhXQAaU6ogJ5U8s4XImaEqpNzF+3JDxTJvZREKDmC4B restic-prune@desktop";
  };

  services = {
    homeassistant.port = 8123;
    # Thread border router (REST API used by Home Assistant, web UI) and Matter controller,
    # all on 127.0.0.1
    otbr.restPort = 8081;
    otbr.webPort = 8082; # not its default 8080, taken by qBittorrent
    matter.port = 5580;
    jellyfin.port = 8096;
    filebrowser.port = 8090;
    authelia.port = 9091;
    qbittorrent.port = 8080;
    prowlarr.port = 9696;
    sonarr.port = 8989;
    radarr.port = 7878;
    bazarr.port = 6767;
    cleanuparr.port = 11011;
    autobrr.port = 7474;
    shelfarr.port = 5056;
    audiobookshelf.port = 13378;
  };

  # Prometheus and its exporters, all on 127.0.0.1 (modules/nixos/monitoring.nix)
  monitoring.ports = {
    prometheus = 9090;
    node = 9100;
    cadvisor = 9338;
    docker = 9323;
    qbittorrent = 9352;
    ipmi = 9290;
    smartctl = 9633;
    # Metrics of the server's Caddy (config/server/Caddyfile), its admin API is on a socket
    caddy = 2019;
    # Not 3000: Shelfarr (host network) runs Puma on 3000 behind Thruster
    grafana = 3030;
    # Logs (modules/nixos/logging.nix): Loki stores them, Alloy ships the journal
    loki = 3100;
    lokiGrpc = 9096;
    alloy = 12345;
  };

  # ProtonVPN via gluetun (private key lives in secrets/server.yaml)
  gluetun = {
    vpnServiceProvider = "protonvpn";
    vpnType = "wireguard";
    wireguardAddresses = "10.2.0.2/32";
    # Filter, not a single server: gluetun picks a random match on each (re)connect
    serverCountries = "Netherlands,Switzerland,Sweden";
  };

  # Torrent profiles switched from the GNOME quick settings (modules/nixos/torrent-mode-*.nix).
  # Global qBittorrent limits in bytes/s, applied to download and upload alike.
  torrentMode = {
    limits = {
      slow = 1048576; # 1 MiB/s
      limited = 5242880; # 5 MiB/s
    };
    # Per-workstation keys without passphrase (~/.ssh/torrent-mode), only allowed to run
    # torrent-mode on the server. Create one with:
    #   ssh-keygen -t ed25519 -N "" -C torrent-mode@<host> -f ~/.ssh/torrent-mode
    keys = {
      desktop = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIPGvfCIlmBvRcwDt9HCZToIbDKMD/ywdi7sF1sB9xWk9 torrent-mode@desktop";
      laptop = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAWR744Y5eyhE3BUpzMx3CIfn+FvdajU9amgxAh1iLq8 torrent-mode@laptop";
    };
  };

  authelia.users.bat = {
    displayname = "Bat";
  };
}
