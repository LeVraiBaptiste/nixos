# Metrics for the home server: Prometheus scrapes local exporters, Grafana shows them.
# Everything listens on 127.0.0.1; only Grafana is published, by Caddy behind Authelia.
#   node_exporter          the machine (CPU, RAM, disks, network, systemd units)
#   cAdvisor               each Docker container (CPU, RAM, network, disk I/O)
#   dockerd                the engine itself (containers by state, actions)
#   qbittorrent-exporter   transfer speeds, torrents by state
#   ipmi_exporter          the iDRAC's sensors, including the power drawn at the wall
{
  config,
  lib,
  pkgs,
  vars,
  ...
}:
let
  ports = vars.monitoring.ports;
  local = port: "127.0.0.1:${toString port}";

  # Dashboards from grafana.com (revisions are immutable). Their datasource inputs
  # (${DS_PROMETHEUS}, ...) only resolve on a manual import: point them at the
  # provisioned datasource instead. Legacy string references ("prometheus", resolved
  # by name, which is "Prometheus") become {type, uid} objects. The Docker dashboard's
  # "Running containers" counted container_last_seen, which comes back empty here: ask
  # the Docker engine instead (it also knows about stopped containers).
  grafanaDashboard =
    id: rev: sha256:
    pkgs.fetchurl {
      name = "grafana-dashboard-${toString id}-${toString rev}.json";
      url = "https://grafana.com/api/dashboards/${toString id}/revisions/${toString rev}/download";
      inherit sha256;
    };

  dashboards = {
    node-exporter-full =
      grafanaDashboard 1860 46
        "18yfc6cji2yfbcc8xsbqdxxsxmg3qf5n9aadz40wkm1mqmfxr3g5";
    docker = grafanaDashboard 15798 16 "06x00f3y10a4rcjvzk05qfhagj0fgp1sp6i4azd2psc5xmds7xhs";
    qbittorrent = "${pkgs.prometheus-qbittorrent-exporter.src}/grafana/dashboard.json";
    power = pkgs.writeText "power.json" (builtins.toJSON powerDashboard);
  };

  dashboardsDir = pkgs.runCommand "grafana-dashboards" { nativeBuildInputs = [ pkgs.jq ]; } ''
    mkdir $out
    ${lib.concatStrings (
      lib.mapAttrsToList (name: src: ''
        jq 'walk(if type == "string" and test("^\\$\\{DS_[A-Za-z_-]+\\}$"; "i") then "prometheus" else . end)
            | walk(if type == "object" and (.datasource | type) == "string"
                      and (.datasource | ascii_downcase) == "prometheus"
                   then .datasource = { type: "prometheus", uid: "prometheus" } else . end)
            | walk(if type == "string" and startswith("count(container_last_seen{")
                   then "sum(engine_daemon_container_states_containers{instance=~\"$node\",state=\"running\"})"
                   else . end)
            | del(.__inputs, .__requires, .id)' ${src} > $out/${name}.json
      '') dashboards
    )}
  '';

  # Power drawn by the server, as measured by the PSUs and reported by the iDRAC (DCMI)
  power = "ipmi_dcmi_power_consumption_watts{instance=\"server\"}";
  powerPanel =
    id: type: title: gridPos: extra:
    {
      inherit
        id
        type
        title
        gridPos
        ;
      datasource = {
        type = "prometheus";
        uid = "prometheus";
      };
    }
    // extra;
  powerDashboard = {
    uid = "power";
    title = "Power";
    tags = [ "server" ];
    time = {
      from = "now-24h";
      to = "now";
    };
    refresh = "1m";
    schemaVersion = 39;
    panels = [
      (powerPanel 1 "stat" "Now"
        {
          x = 0;
          y = 0;
          w = 6;
          h = 5;
        }
        {
          targets = [
            {
              refId = "A";
              expr = power;
            }
          ];
          fieldConfig.defaults.unit = "watt";
        }
      )
      (powerPanel 2 "stat" "Average over the range"
        {
          x = 6;
          y = 0;
          w = 6;
          h = 5;
        }
        {
          targets = [
            {
              refId = "A";
              expr = "avg_over_time(${power}[$__range])";
            }
          ];
          fieldConfig.defaults.unit = "watt";
        }
      )
      (powerPanel 3 "stat" "Energy over the range"
        {
          x = 12;
          y = 0;
          w = 6;
          h = 5;
        }
        {
          targets = [
            {
              refId = "A";
              expr = "avg_over_time(${power}[$__range]) * $__range_s / 3600 / 1000";
            }
          ];
          fieldConfig.defaults = {
            unit = "kwatth";
            decimals = 2;
          };
        }
      )
      (powerPanel 4 "stat" "Projected per year"
        {
          x = 18;
          y = 0;
          w = 6;
          h = 5;
        }
        {
          targets = [
            {
              refId = "A";
              expr = "avg_over_time(${power}[$__range]) * 24 * 365 / 1000";
            }
          ];
          fieldConfig.defaults = {
            unit = "kwatth";
            decimals = 0;
          };
        }
      )
      (powerPanel 5 "timeseries" "Power"
        {
          x = 0;
          y = 5;
          w = 24;
          h = 10;
        }
        {
          targets = [
            {
              refId = "A";
              expr = power;
              legendFormat = "server";
            }
          ];
          fieldConfig.defaults = {
            unit = "watt";
            custom.fillOpacity = 10;
          };
        }
      )
      (powerPanel 6 "barchart" "Energy per day"
        {
          x = 0;
          y = 15;
          w = 24;
          h = 8;
        }
        {
          interval = "1d";
          targets = [
            {
              refId = "A";
              expr = "avg_over_time(${power}[1d]) * 24 / 1000";
              legendFormat = "kWh";
            }
          ];
          fieldConfig.defaults = {
            unit = "kwatth";
            decimals = 2;
          };
          options.xTickLabelSpacing = 100;
        }
      )
    ];
  };

  # Fixed instance label: dashboards show "server" rather than localhost:port
  scrape =
    job: port: extra:
    {
      job_name = job;
      static_configs = [
        {
          targets = [ (local port) ];
          labels.instance = "server";
        }
      ];
    }
    // extra;
in
{
  services.prometheus = {
    enable = true;
    listenAddress = "127.0.0.1";
    port = ports.prometheus;
    retentionTime = "30d";
    globalConfig.scrape_interval = "30s";

    scrapeConfigs = [
      (scrape "prometheus" ports.prometheus { })
      (scrape "node" ports.node { })
      (scrape "cadvisor" ports.cadvisor {
        # The Docker dashboard filters on `service` and `container`: both take the
        # compose service name (qbittorrent rather than homelab-qbittorrent-1)
        metric_relabel_configs = [
          {
            source_labels = [ "container_label_com_docker_compose_service" ];
            target_label = "service";
          }
          {
            source_labels = [ "container_label_com_docker_compose_service" ];
            target_label = "container";
          }
          {
            action = "labeldrop";
            regex = "container_label_com_docker_compose_service";
          }
        ];
      })
      (scrape "docker" ports.docker { })
      (scrape "qbittorrent" ports.qbittorrent { })
      # Reading the BMC takes a few seconds
      (scrape "ipmi" ports.ipmi { scrape_timeout = "25s"; })
    ];

    exporters.node = {
      enable = true;
      listenAddress = "127.0.0.1";
      port = ports.node;
      enabledCollectors = [ "systemd" ];
    };

    # Local BMC through /dev/ipmi0 (FreeIPMI): sensors (temperatures, fans, PSUs) and
    # the DCMI power reading
    exporters.ipmi = {
      enable = true;
      listenAddress = "127.0.0.1";
      port = ports.ipmi;
      configFile = (pkgs.formats.yaml { }).generate "ipmi-exporter.yml" {
        modules.default = {
          # Straight to /dev/ipmi0, without probing the other in-band drivers
          driver = "OPENIPMI";
          collectors = [
            "ipmi"
            "dcmi"
          ];
        };
      };
    };
  };

  # The exporter is denied every device by default: let it open the BMC, through a
  # group rather than as root. FreeIPMI keeps its SDR cache in $HOME.
  boot.kernelModules = [
    "ipmi_si"
    "ipmi_devintf"
  ];
  users.groups.ipmi = { };
  services.udev.extraRules = ''
    KERNEL=="ipmi[0-9]*", GROUP="ipmi", MODE="0660"
  '';
  systemd.services.prometheus-ipmi-exporter = {
    environment.HOME = "/var/cache/prometheus-ipmi-exporter";
    serviceConfig = {
      PrivateDevices = false;
      DeviceAllow = lib.mkForce [ "/dev/ipmi0 rw" ];
      SupplementaryGroups = [ "ipmi" ];
      CacheDirectory = "prometheus-ipmi-exporter";
    };
  };

  # The engine's own metrics endpoint (changing it restarts dockerd, and the containers)
  virtualisation.docker.daemon.settings.metrics-addr = local ports.docker;

  services.cadvisor = {
    enable = true;
    listenAddress = "127.0.0.1";
    port = ports.cadvisor;
    extraOptions = [
      "--docker_only=true"
      "--housekeeping_interval=30s"
      # Docker labels become Prometheus labels: keep only the compose service name
      # (the linuxserver images carry dozens of them)
      "--store_container_labels=false"
      "--whitelisted_container_labels=com.docker.compose.service"
      "--disable_metrics=advtcp,cpu_topology,cpuset,hugetlb,memory_numa,percpu,process,referenced_memory,resctrl,sched,tcp,udp"
    ];
  };

  # qBittorrent's Web UI is published by gluetun on localhost. The password stays in
  # sops, handed to the unit as a credential.
  sops.secrets."qbittorrent/password" = { };
  systemd.services.prometheus-qbittorrent-exporter = {
    description = "Prometheus exporter for qBittorrent";
    wantedBy = [ "multi-user.target" ];
    after = [
      "network.target"
      "docker-compose.service"
    ];
    environment = {
      QBITTORRENT_BASE_URL = "http://localhost:${toString vars.services.qbittorrent.port}";
      QBITTORRENT_USERNAME = "bat";
      QBITTORRENT_PASSWORD_FILE = "%d/password";
      # qBittorrent >= 5.2 names its session cookie after the Web UI port (the
      # exporter defaults to the old "SID" and every request then gets a 403)
      QBITTORRENT_COOKIE_NAME = "QBT_SID_${toString vars.services.qbittorrent.port}";
      EXPORTER_HOST = "127.0.0.1";
      EXPORTER_PORT = toString ports.qbittorrent;
    };
    serviceConfig = {
      ExecStart = lib.getExe pkgs.prometheus-qbittorrent-exporter;
      LoadCredential = "password:${config.sops.secrets."qbittorrent/password".path}";
      DynamicUser = true;
      Restart = "on-failure";
      RestartSec = 30;
      NoNewPrivileges = true;
      ProtectSystem = "strict";
      ProtectHome = true;
      PrivateTmp = true;
      PrivateDevices = true;
      RestrictAddressFamilies = [
        "AF_INET"
        "AF_INET6"
      ];
    };
  };

  services.grafana = {
    enable = true;
    settings = {
      server = {
        http_addr = "127.0.0.1";
        http_port = ports.grafana;
        domain = "grafana.${vars.domain}";
        root_url = "https://grafana.${vars.domain}/";
      };

      # Authelia already authenticated the user: Caddy's forward_auth sets Remote-User
      # (and strips any copy sent by the client). Only Caddy, on localhost, is trusted.
      "auth.proxy" = {
        enabled = true;
        header_name = "Remote-User";
        header_property = "username";
        headers = "Name:Remote-Name Email:Remote-Email";
        whitelist = "127.0.0.1, ::1";
        auto_sign_up = true;
      };
      # No other way in: no login form, no basic auth on the API
      auth.disable_login_form = true;
      "auth.basic".enabled = false;
      users.allow_sign_up = false;

      security = {
        # The Authelia user (vars.authelia.users) is Grafana's built-in server admin. Its password is never
        # used (no login form), the default stays.
        admin_user = "bat";
        # Generated on first start, see ExecStartPre below
        secret_key = "$__file{${config.services.grafana.dataDir}/secret_key}";
        cookie_secure = true;
      };

      # Open on the server overview rather than the welcome page
      dashboards.default_home_dashboard_path = "${dashboardsDir}/node-exporter-full.json";

      analytics = {
        reporting_enabled = false;
        check_for_updates = false;
        check_for_plugin_updates = false;
      };
    };

    provision = {
      enable = true;
      datasources.settings = {
        apiVersion = 1;
        datasources = [
          {
            name = "Prometheus";
            type = "prometheus";
            uid = "prometheus";
            url = "http://${local ports.prometheus}";
            isDefault = true;
            jsonData.timeInterval = "30s";
          }
        ];
      };
      dashboards.settings = {
        apiVersion = 1;
        providers = [
          {
            name = "homelab";
            options.path = dashboardsDir;
          }
        ];
      };
    };
  };

  systemd.services.grafana.serviceConfig.ExecStartPre = [
    (pkgs.writeShellScript "grafana-secret-key" ''
      key=${config.services.grafana.dataDir}/secret_key
      if [ ! -s "$key" ]; then
        umask 077
        ${lib.getExe pkgs.openssl} rand -hex 32 > "$key"
      fi
    '')
  ];
}
