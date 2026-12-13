# Logs for the home server: Alloy reads the systemd journal and ships it to Loki,
# Grafana (modules/nixos/monitoring.nix) queries it and alerts on it.
# The journal already holds everything: system units, the kernel, and the containers
# (NixOS runs Docker with the journald log driver). Everything listens on 127.0.0.1.
#
# Labels on each stream, kept few so that streams stay few:
#   host       the machine (server)
#   unit       the systemd unit; "kernel" for the kernel ring buffer; every SSH
#              session lands in "session.scope" rather than one stream per session
#   container  the compose service (sonarr), for the containers' output
#   level      the journal priority (emerg ... info). Containers have no notion of it:
#              Docker writes stdout as "info" and stderr as "err", whatever it says.
{
  config,
  pkgs,
  vars,
  ...
}:
let
  ports = vars.monitoring.ports;
  lokiDir = config.services.loki.dataDir;

  # Every log line, filtered by host, unit, container, level and text
  logsDashboard =
    let
      ds = {
        type = "loki";
        uid = "loki";
      };
      variable = name: label: {
        inherit name label;
        type = "query";
        datasource = ds;
        query = "label_values(${name})";
        refresh = 2;
        includeAll = true;
        multi = true;
        # Matches streams without the label too (the containers have no unit of their
        # own, the units no container)
        allValue = ".*";
        current = {
          text = "All";
          value = "$__all";
        };
      };
      selector = ''{host=~"$host", unit=~"$unit", container=~"$container", level=~"$level"} |~ "(?i)$search"'';
      bars = {
        drawStyle = "bars";
        fillOpacity = 80;
        stacking.mode = "normal";
      };
    in
    {
      uid = "logs";
      title = "Logs";
      tags = [ "server" ];
      time = {
        from = "now-6h";
        to = "now";
      };
      refresh = "1m";
      schemaVersion = 39;
      templating.list = [
        # Loki wants at least one matcher that excludes the empty value: this one
        ((variable "host" "Host") // { allValue = ".+"; })
        (variable "unit" "Unit")
        (variable "container" "Container")
        (variable "level" "Level")
        {
          name = "search";
          label = "Search (regex)";
          type = "textbox";
          query = "";
          current = {
            text = "";
            value = "";
          };
        }
      ];
      panels = [
        {
          id = 1;
          type = "timeseries";
          title = "Lines by level";
          datasource = ds;
          gridPos = {
            x = 0;
            y = 0;
            w = 12;
            h = 7;
          };
          targets = [
            {
              refId = "A";
              datasource = ds;
              expr = "sum by (level) (count_over_time(${selector} [$__auto]))";
              legendFormat = "{{level}}";
            }
          ];
          fieldConfig.defaults.custom = bars;
        }
        {
          id = 2;
          type = "timeseries";
          title = "Lines by source (top 10)";
          datasource = ds;
          gridPos = {
            x = 12;
            y = 0;
            w = 12;
            h = 7;
          };
          targets = [
            {
              refId = "A";
              datasource = ds;
              expr = "topk(10, sum by (unit, container) (count_over_time(${selector} [$__auto])))";
              legendFormat = "{{unit}} {{container}}";
            }
          ];
          fieldConfig.defaults.custom = bars;
        }
        {
          id = 3;
          type = "logs";
          title = "Logs";
          datasource = ds;
          gridPos = {
            x = 0;
            y = 7;
            w = 24;
            h = 20;
          };
          targets = [
            {
              refId = "A";
              datasource = ds;
              expr = selector;
            }
          ];
          options = {
            showTime = true;
            wrapLogMessage = true;
            enableLogDetails = true;
            sortOrder = "Descending";
          };
        }
      ];
    };
in
{
  services.loki = {
    enable = true;
    configuration = {
      # Single tenant, single process
      auth_enabled = false;
      server = {
        http_listen_address = "127.0.0.1";
        http_listen_port = ports.loki;
        grpc_listen_address = "127.0.0.1";
        grpc_listen_port = ports.lokiGrpc;
        log_level = "warn";
      };
      common = {
        path_prefix = lokiDir;
        instance_addr = "127.0.0.1";
        replication_factor = 1;
        ring.kvstore.store = "inmemory";
        storage.filesystem = {
          chunks_directory = "${lokiDir}/chunks";
          rules_directory = "${lokiDir}/rules";
        };
      };
      schema_config.configs = [
        {
          from = "2026-12-01";
          store = "tsdb";
          object_store = "filesystem";
          schema = "v13";
          index = {
            prefix = "index_";
            period = "24h";
          };
        }
      ];
      # Same history as Prometheus. Volume queries feed the histogram above the logs
      # in Explore.
      limits_config = {
        retention_period = "30d";
        volume_enabled = true;
      };
      # Retention is applied by the compactor
      compactor = {
        working_directory = "${lokiDir}/compactor";
        retention_enabled = true;
        delete_request_store = "filesystem";
      };
      analytics.reporting_enabled = false;
    };
  };

  # Alloy reads the journal (the module adds it to systemd-journal) and remembers its
  # position in its state directory. On a first start it goes back a day.
  services.alloy = {
    enable = true;
    extraFlags = [
      "--server.http.listen-addr=127.0.0.1:${toString ports.alloy}"
      "--disable-reporting"
    ];
  };
  environment.etc."alloy/config.alloy".text = ''
    loki.relabel "journal" {
      forward_to = []

      rule {
        source_labels = ["__journal__systemd_unit"]
        target_label  = "unit"
      }
      rule {
        source_labels = ["__journal__systemd_unit"]
        regex         = "session-[0-9]+\\.scope"
        target_label  = "unit"
        replacement   = "session.scope"
      }
      rule {
        source_labels = ["__journal__transport"]
        regex         = "kernel"
        target_label  = "unit"
        replacement   = "kernel"
      }

      // homelab-sonarr-1 → sonarr, as cAdvisor's metrics name it; other containers
      // keep their full name
      rule {
        source_labels = ["__journal_container_name"]
        target_label  = "container"
      }
      rule {
        source_labels = ["__journal_container_name"]
        regex         = "homelab-(.+)-[0-9]+"
        target_label  = "container"
      }

      rule {
        source_labels = ["__journal_priority_keyword"]
        target_label  = "level"
      }
      rule {
        source_labels = ["__journal_priority_keyword"]
        regex         = "debug"
        action        = "drop"
      }
    }

    loki.source.journal "system" {
      forward_to    = [loki.write.local.receiver]
      relabel_rules = loki.relabel.journal.rules
      labels        = { host = "server" }
      max_age       = "24h"
    }

    loki.write "local" {
      endpoint {
        url = "http://127.0.0.1:${toString ports.loki}/loki/api/v1/push"
      }
    }
  '';

  services.grafana.provision = {
    datasources.settings.datasources = [
      {
        name = "Loki";
        type = "loki";
        uid = "loki";
        url = "http://127.0.0.1:${toString ports.loki}";
        jsonData.maxLines = 1000;
      }
    ];
    dashboards.settings.providers = [
      {
        name = "logs";
        options.path = pkgs.writeTextDir "logs.json" (builtins.toJSON logsDashboard);
      }
    ];
  };
}
