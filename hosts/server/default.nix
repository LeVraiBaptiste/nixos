# Dell T330 — headless Docker host, managed via SSH
{
  config,
  lib,
  pkgs,
  vars,
  ...
}:
{
  imports = [
    ./hardware-configuration.nix
    ../../modules/nixos/nix.nix
    ../../modules/nixos/locale.nix
    ../../modules/nixos/network.nix
    ../../modules/nixos/nebula.nix
    ../../modules/nixos/ssh.nix
    ../../modules/nixos/docker.nix
    ../../modules/nixos/docker-compose.nix
    ../../modules/nixos/edge-certs.nix
    ../../modules/nixos/server-network.nix
    ../../modules/nixos/monitoring.nix
    ../../modules/nixos/logging.nix
    ../../modules/nixos/torrent-mode-server.nix
    ../../modules/nixos/gluetun-watchdog.nix
    ../../modules/nixos/backup-client.nix
  ];

  # Legacy BIOS boot with GRUB (not UEFI)
  boot.loader.systemd-boot.enable = false;
  boot.loader.efi.canTouchEfiVariables = false;
  boot.loader.grub = {
    enable = true;
    # The SSD, by its serial: /dev/sdX letters shift with the disks present. The BIOS
    # hard-disk sequence must list it first; the RAID's own GRUB (the former system,
    # on the PERC virtual disk) stays as a fallback.
    device = "/dev/disk/by-id/ata-KINGSTON_SA400S37480G_50026B7380CA06D1";
  };

  # The SSD came with its write cache off: SQLite commits (write + fsync) run at about
  # half speed without it (508 vs 956 IOPS measured on the raw drive). Safe: on fsync
  # the kernel sends a FLUSH. Set through the SCSI layer rather than hdparm, so the
  # kernel knows too.
  services.udev.extraRules = ''
    ACTION=="add", SUBSYSTEM=="block", ENV{DEVTYPE}=="disk", ENV{ID_SERIAL}=="KINGSTON_SA400S37480G_50026B7380CA06D1", RUN+="${pkgs.writeShellScript "ssd-write-cache" ''
      for f in /sys/block/"$1"/device/scsi_disk/*/cache_type; do
        echo "write back" > "$f"
      done
    ''} %k"
  '';

  # Weekly TRIM of the SSD (filesystems on devices without discard are skipped)
  services.fstrim.enable = true;

  # Docker restarts the containers itself when it starts, before docker-compose.service:
  # without the RAID mounted they would download and seed into an empty /srv/media,
  # on the SSD
  systemd.services.docker.unitConfig.RequiresMountsFor = [ "/srv/media" ];

  # Kernel tuning — PCIe power saving, disable NMI watchdog
  boot.kernelParams = [ "pcie_aspm.policy=powersave" ];
  boot.kernel.sysctl = {
    # The Thread border router (otbr in docker-compose.yml) routes between wpan0 and the LAN.
    # NetworkManager handles router advertisements itself, so SLAAC keeps working.
    "net.ipv6.conf.all.forwarding" = 1;
    "kernel.nmi_watchdog" = 0;
    "vm.dirty_writeback_centisecs" = 1500;
  };

  # CPU governor — bias toward lower frequencies
  powerManagement.cpuFreqGovernor = "powersave";
  powerManagement.powertop.enable = true;

  # IPMI fan control — dynamic speed based on CPU temp
  systemd.services.ipmi-fan-control = {
    description = "Dynamic IPMI fan control for Dell T330";
    wantedBy = [ "multi-user.target" ];
    after = [ "network.target" ];
    path = [
      pkgs.ipmitool
      pkgs.gawk
    ];
    serviceConfig = {
      ExecStart = "${pkgs.bash}/bin/bash ${../../scripts/ipmi-fan-control.sh}";
      ExecStop = "${pkgs.ipmitool}/bin/ipmitool raw 0x30 0x30 0x01 0x01";
      Restart = "on-failure";
      RestartSec = 10;
    };
  };

  # autobrr's torrents are ratio seeding only: once qbit_manage drops them
  # (config/server/qbit-manage/config.yml), their files go straight away
  # instead of sitting 2 days in the recycle bin
  systemd.services.autobrr-recycle-purge = {
    description = "Empty the recycle bin of autobrr's dropped torrents";
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${pkgs.coreutils}/bin/rm -rf /srv/media/downloads/.RecycleBin/autobrr";
    };
  };

  systemd.timers.autobrr-recycle-purge = {
    wantedBy = [ "timers.target" ];
    timerConfig.OnCalendar = "*:0/15";
  };

  # Nebula: SSH for workstations; Caddy for workstations and for the edge on remote
  homelab.nebula.inbound = [
    {
      port = 22;
      proto = "tcp";
      group = "workstation";
    }
    {
      port = 443;
      proto = "tcp";
      group = "workstation";
    }
    {
      port = 443;
      proto = "tcp";
      group = "lighthouse";
    }
  ];

  # Service directories
  systemd.tmpfiles.rules = [
    "d /srv/filebrowser/data 0755 1000 1000 -"
    "d /srv/filebrowser/database 0755 1000 1000 -"
    "d /srv/filebrowser/config 0755 1000 1000 -"
    "d /srv/authelia/data 0755 root root -"
    # matterjs-server runs as node (1000)
    "d /srv/matter 0755 1000 1000 -"
    # Media directories
    "d /srv/media/downloads 0755 1000 1000 -"
    "d /srv/media/tv 0755 1000 1000 -"
    "d /srv/media/movies 0755 1000 1000 -"
    # Arr stack config
    "d /srv/gluetun 0755 1000 1000 -"
    "d /srv/qbittorrent 0755 1000 1000 -"
    "d /srv/prowlarr 0755 1000 1000 -"
    "d /srv/sonarr 0755 1000 1000 -"
    "d /srv/radarr 0755 1000 1000 -"
    "d /srv/bazarr 0755 1000 1000 -"
    "d /srv/cleanuparr 0755 1000 1000 -"
    "d /srv/cross-seed 0755 1000 1000 -"
    # cross-seed's hardlinks (same filesystem as the downloads)
    "d /srv/media/cross-seed 0755 1000 1000 -"
    "d /srv/autobrr 0755 1000 1000 -"
    # autobrr's C411 grabs (qBittorrent category autobrr, 100 GB budget)
    "d /srv/media/autobrr 0755 1000 1000 -"
    "d /srv/qbit_manage 0755 1000 1000 -"
    "d /srv/shelfarr 0755 1000 1000 -"
    "d /srv/media/ebooks 0755 1000 1000 -"
    "d /srv/audiobookshelf/config 0755 1000 1000 -"
    "d /srv/audiobookshelf/metadata 0755 1000 1000 -"
    "d /srv/media/audiobooks 0755 1000 1000 -"
  ];

  # Jellyfin branding (custom CSS: ElegantFin theme), declared here instead of in
  # the dashboard. Copied rather than bind-mounted read-only so Jellyfin can still
  # rewrite its own config file; changes made in the dashboard are overwritten
  # the next time this file changes. The container restarts only on a change.
  systemd.services.jellyfin-branding =
    let
      branding = ../../config/server/jellyfin/branding.xml;
    in
    {
      description = "Apply the declared Jellyfin branding (ElegantFin theme)";
      after = [ "docker-compose.service" ];
      requires = [ "docker-compose.service" ];
      wantedBy = [ "multi-user.target" ];
      restartTriggers = [ branding ];
      path = [
        pkgs.docker
        pkgs.diffutils
      ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        WorkingDirectory = "/etc/docker-compose";
      };
      script = ''
        dest=/srv/jellyfin/config/config/branding.xml
        if ! cmp -s ${branding} "$dest"; then
          install -D -m 0644 ${branding} "$dest"
          docker compose -p homelab restart jellyfin
        fi
      '';
    };

  homelab.compose.files = {
    "docker-compose.yml" = pkgs.replaceVars ../../config/server/docker-compose.yml {
      inherit (vars) timezone;
      filebrowser_port = toString vars.services.filebrowser.port;
      # Thread / Matter
      # By id: ttyUSBn numbering is not stable across replugs
      otbr_rcp_device = "/dev/serial/by-id/usb-Itead_Sonoff_Zigbee_3.0_USB_Dongle_Plus_V2_0a6a568b8311f011a1023007773d9da9-if00-port0";
      # Powerline rather than Wi-Fi (modules/nixos/server-network.nix): always up, and its
      # name does not depend on a USB port
      otbr_infra_if = "eno2";
      otbr_rest_port = toString vars.services.otbr.restPort;
      otbr_web_port = toString vars.services.otbr.webPort;
      matter_port = toString vars.services.matter.port;
      # Arr stack
      qbittorrent_port = toString vars.services.qbittorrent.port;
      gluetun_vpn_service_provider = vars.gluetun.vpnServiceProvider;
      gluetun_vpn_type = vars.gluetun.vpnType;
      gluetun_wireguard_addresses = vars.gluetun.wireguardAddresses;
      gluetun_server_countries = vars.gluetun.serverCountries;
      prowlarr_port = toString vars.services.prowlarr.port;
      cleanuparr_port = toString vars.services.cleanuparr.port;
      autobrr_port = toString vars.services.autobrr.port;
      # Run by the container's sh, so a plain file rather than a Nix shell script
      c411_check = ../../config/server/autobrr/c411-check.sh;
      qbit_manage_config = pkgs.replaceVars ../../config/server/qbit-manage/config.yml {
        qbittorrent_port = toString vars.services.qbittorrent.port;
      };
      shelfarr_port = toString vars.services.shelfarr.port;
      audiobookshelf_port = toString vars.services.audiobookshelf.port;
      # Mounted by their store path, not from /etc/docker-compose: a change then changes
      # docker-compose.yml, and `up -d` recreates only caddy or authelia
      caddyfile = pkgs.replaceVars ../../config/server/Caddyfile {
        inherit (vars) domain;
        edge_ip = vars.nebula.hosts.remote.ip;
        authelia_port = toString vars.services.authelia.port;
        ha_port = toString vars.services.homeassistant.port;
        jellyfin_port = toString vars.services.jellyfin.port;
        filebrowser_port = toString vars.services.filebrowser.port;
        # Arr stack
        qbittorrent_port = toString vars.services.qbittorrent.port;
        prowlarr_port = toString vars.services.prowlarr.port;
        sonarr_port = toString vars.services.sonarr.port;
        radarr_port = toString vars.services.radarr.port;
        bazarr_port = toString vars.services.bazarr.port;
        cleanuparr_port = toString vars.services.cleanuparr.port;
        autobrr_port = toString vars.services.autobrr.port;
        shelfarr_port = toString vars.services.shelfarr.port;
        audiobookshelf_port = toString vars.services.audiobookshelf.port;
        caddy_admin_port = toString vars.monitoring.ports.caddy;
      };
      authelia_config = pkgs.replaceVars ../../config/server/authelia/configuration.yml {
        inherit (vars) domain;
        authelia_port = toString vars.services.authelia.port;
        smtp_username = vars.smtp.username;
        smtp_sender = vars.smtp.sender;
      };
    };
  };

  # Secrets — encrypted in secrets/server.yaml, decrypted with this host's SSH key
  # at activation into /run/secrets (never in the Nix store). Edit with:
  #   sops secrets/server.yaml
  sops = {
    defaultSopsFile = ../../secrets/server.yaml;
    age.sshKeyPaths = [ "/etc/ssh/ssh_host_ed25519_key" ];

    secrets = {
      "authelia/jwt_secret" = { };
      "authelia/session_secret" = { };
      "authelia/storage_encryption_key" = { };
      "authelia/smtp_password" = { };
      "authelia/users/bat/password_hash" = { };
      "gluetun/wireguard_private_key" = { };
    };

    # Rendered files referenced by absolute path from docker-compose.yml
    templates = {
      "authelia.env" = {
        content = ''
          AUTHELIA_IDENTITY_VALIDATION_RESET_PASSWORD_JWT_SECRET="${
            config.sops.placeholder."authelia/jwt_secret"
          }"
          AUTHELIA_SESSION_SECRET="${config.sops.placeholder."authelia/session_secret"}"
          AUTHELIA_STORAGE_ENCRYPTION_KEY="${config.sops.placeholder."authelia/storage_encryption_key"}"
          AUTHELIA_NOTIFIER_SMTP_PASSWORD="${config.sops.placeholder."authelia/smtp_password"}"
        '';
        restartUnits = [ "docker-compose.service" ];
      };
      "gluetun.env" = {
        content = ''
          WIREGUARD_PRIVATE_KEY="${config.sops.placeholder."gluetun/wireguard_private_key"}"
        '';
        restartUnits = [ "docker-compose.service" ];
      };
      # Generate the password hash with:
      #   docker run --rm authelia/authelia:latest authelia crypto hash generate argon2 --password 'YOUR_PASSWORD'
      "authelia-users.yml" = {
        content = ''
          users:
            bat:
              displayname: "${vars.authelia.users.bat.displayname}"
              password: "${config.sops.placeholder."authelia/users/bat/password_hash"}"
              email: ${vars.authelia.users.bat.email}
              groups:
                - admins
        '';
        restartUnits = [ "docker-compose.service" ];
      };
    };
  };

  networking.hostName = "server";

  # Firewall
  networking.firewall = {
    enable = true;
    allowedTCPPorts = [
      22
      80
      443
    ];
    # mDNS: the border router and the Matter devices are discovered over it
    allowedUDPPorts = [ 5353 ];
    trustedInterfaces = [
      "docker0"
      "br-+"
      # Thread mesh: Matter devices send their subscription reports back unsolicited
      "wpan0"
    ];
  };

  # User account (bash shell required for nixos-rebuild --target-host)
  # Deployed with nixos-rebuild --target-host: the closure is copied as bat, unsigned
  nix.settings.trusted-users = [ "bat" ];

  users.users.bat = {
    isNormalUser = true;
    description = "bat";
    shell = pkgs.bash;
    extraGroups = [
      "networkmanager"
      "wheel"
      "docker"
    ];
  };

  # Fish shell + starship for server
  programs.fish.enable = true;
  programs.starship.enable = true;
  programs.starship.settings = {
    add_newline = false;
    format = "$shell$username$hostname$nix_shell$git_branch$git_commit$git_state$git_status$directory$jobs$cmd_duration$character";
    shell = {
      disabled = false;
      format = "$indicator";
      fish_indicator = "[FISH](bright-blue) ";
      bash_indicator = "[BASH](bright-white) ";
    };
    username = {
      disabled = false;
      style_user = "bright-white bold";
      style_root = "bright-red bold";
    };
    hostname = {
      disabled = false;
      style = "bright-white bold";
    };
  };

  environment.systemPackages = with pkgs; [
    # Fish plugins
    fishPlugins.done
    fishPlugins.fzf-fish
    fishPlugins.forgit
    fishPlugins.hydro
    fishPlugins.autopair
    fishPlugins.bass
    fishPlugins.grc
    fishPlugins.z

    # Terminal compatibility
    kitty.terminfo

    # CLI tools
    fzf
    grc
    ripgrep
    bat
    fd
    jq
    git
    htop
    curl
    wget
    tmux
    ipmitool
    docker-compose
    wol
  ];

  programs.fish.shellAliases = {
    rebuild-server = "/etc/nixos/scripts/rebuild.sh";
  };

  system.stateVersion = "24.11";
}
