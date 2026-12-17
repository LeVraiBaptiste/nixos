# Metrics for the home server: Prometheus scrapes local exporters, Grafana shows them.
# Everything listens on 127.0.0.1; only Grafana is published, by Caddy behind Authelia.
#   node_exporter          the machine (CPU, RAM, disks, network, systemd units)
#   cAdvisor               each Docker container (CPU, RAM, network, disk I/O)
#   dockerd                the engine itself (containers by state, actions)
#   qbittorrent-exporter   transfer speeds, torrents by state
#   ipmi_exporter          the iDRAC's sensors, including the power drawn at the wall,
#                          and the size of its event log (SEL)
#   smartctl_exporter      SMART health of each physical disk, behind the PERC included
#   Caddy                  HTTP requests per site: rate, status codes, response times
#   textfile (node)        time of the last successful restic backup (backup-client.nix)
#   Loki                   its own metrics (the logs themselves: modules/nixos/logging.nix)
# Grafana alerts by email (the Gmail account Authelia sends from) when a backup is late
# or failed, and on system trouble: a failed unit, a container restarting in a loop, a
# full disk, a disk or sensor in trouble, an iDRAC event, an OOM kill, kernel errors.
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
  # the Docker engine instead (it also knows about stopped containers). Node Exporter
  # Full's top row shows the RAID's filesystem in place of the swap (barely used here):
  # its "SWAP Used" gauge becomes a copy of "Root FS Used" on /mnt/raid.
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
    disks = pkgs.writeText "disks.json" (builtins.toJSON disksDashboard);
    http = pkgs.writeText "http.json" (builtins.toJSON httpDashboard);
    backups = pkgs.writeText "backups.json" (builtins.toJSON backupsDashboard);
  };

  # Physical disks read through SMART. The RAID 5 members sit behind the PERC H730,
  # which only exposes the virtual disk: smartctl reaches them through the controller
  # (`-d megaraid,N` on SCSI host 0). Their labels become raid-N below. The system SSD
  # is on the motherboard SATA, read directly (label ssd).
  smartDevices =
    map (n: "/dev/bus/0;megaraid,${toString n}") [
      0
      1
      2
      3
    ]
    ++ [ "/dev/disk/by-id/ata-KINGSTON_SA400S37480G_50026B7380CA06D1" ];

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
            | (.panels // [] | map(select(.id == 154 and .title == "Root FS Used")) | first) as $root
            | if $root then .panels |= map(
                if .id == 21 and .title == "SWAP Used" then
                  $root | .id = 21 | .title = "RAID FS Used" | .gridPos.x = 15
                  | .description = "Used space on the RAID 5 (/mnt/raid: media, local backup)"
                  | .targets |= map(.expr |= gsub("mountpoint=\"/\""; "mountpoint=\"/mnt/raid\""))
                elif .id == 154 then .gridPos.x = 12
                else . end)
              else . end
            | del(.__inputs, .__requires, .id)' ${src} > $out/${name}.json
      '') dashboards
    )}
  '';

  # Power drawn by the server, as measured by the PSUs and reported by the iDRAC (DCMI)
  power = "ipmi_dcmi_power_consumption_watts{instance=\"server\"}";
  panel =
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
      (panel 1 "stat" "Now"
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
      (panel 2 "stat" "Average over the range"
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
      (panel 3 "stat" "Energy over the range"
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
      (panel 4 "stat" "Projected per year"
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
      (panel 5 "timeseries" "Power"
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
      (panel 6 "barchart" "Energy per day"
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

  # SMART metrics, one series per disk, named after the drive model ("TOSHIBA MG04ACA100NY
  # · raid-0"): smartctl_device carries the model as a label and is always 1
  withModel =
    expr: "${expr} * on(device) group_left(model_name) smartctl_device{instance=\"server\"}";
  smartAttr =
    name:
    withModel "smartctl_device_attribute{instance=\"server\",attribute_name=\"${name}\",attribute_value_type=\"raw\"}";
  diskLegend = "{{model_name}} · {{device}}";

  # One value per disk, colored by thresholds (or by value mappings)
  # The latest value only (an instant query): a range query aligns its points on the
  # step (20 min over 7 days), and shows nothing until a point falls after the data starts
  diskStat =
    id: title: gridPos: expr: defaults:
    panel id "stat" title gridPos {
      targets = [
        {
          refId = "A";
          inherit expr;
          legendFormat = diskLegend;
          instant = true;
          range = false;
        }
      ];
      fieldConfig.defaults = {
        noValue = "—";
      }
      // defaults;
      options = {
        reduceOptions.calcs = [ "lastNotNull" ];
        textMode = "value_and_name";
        colorMode = "background";
        graphMode = "none";
        orientation = "horizontal";
      };
    };
  thresholds = steps: {
    mode = "absolute";
    steps = map (s: {
      inherit (s) color;
      value = s.from;
    }) steps;
  };
  # A counter that must stay at 0: green, red from the first sector
  zeroOrRed = thresholds [
    {
      color = "green";
      from = null;
    }
    {
      color = "red";
      from = 1;
    }
  ];

  disksDashboard = {
    uid = "disks";
    title = "Disks";
    tags = [ "server" ];
    time = {
      from = "now-7d";
      to = "now";
    };
    refresh = "5m";
    schemaVersion = 39;
    panels = [
      (diskStat 1 "SMART health"
        {
          x = 0;
          y = 0;
          w = 8;
          h = 7;
        }
        (withModel "smartctl_device_smart_status{instance=\"server\"}")
        {
          mappings = [
            {
              type = "value";
              options = {
                "1" = {
                  text = "OK";
                  color = "green";
                };
                "0" = {
                  text = "FAILING";
                  color = "red";
                };
              };
            }
          ];
        }
      )
      (diskStat 2 "Power-on time"
        {
          x = 8;
          y = 0;
          w = 8;
          h = 7;
        }
        (withModel "smartctl_device_power_on_seconds{instance=\"server\"}")
        {
          unit = "s";
          decimals = 1;
          color.mode = "fixed";
          color.fixedColor = "blue";
        }
      )
      (diskStat 3 "Temperature"
        {
          x = 16;
          y = 0;
          w = 8;
          h = 7;
        }
        (withModel "smartctl_device_temperature{instance=\"server\",temperature_type=\"current\"}")
        {
          unit = "celsius";
          thresholds = thresholds [
            {
              color = "green";
              from = null;
            }
            {
              color = "orange";
              from = 45;
            }
            {
              color = "red";
              from = 50;
            }
          ];
        }
      )
      # The wear indicators: a disk that is going accumulates bad sectors
      (diskStat 4 "Reallocated sectors" {
        x = 0;
        y = 7;
        w = 5;
        h = 7;
      } (smartAttr "Reallocated_Sector_Ct") { thresholds = zeroOrRed; })
      (diskStat 5 "Pending sectors" {
        x = 5;
        y = 7;
        w = 5;
        h = 7;
      } (smartAttr "Current_Pending_Sector") { thresholds = zeroOrRed; })
      (diskStat 6 "Uncorrectable sectors" {
        x = 10;
        y = 7;
        w = 5;
        h = 7;
      } (smartAttr "Offline_Uncorrectable") { thresholds = zeroOrRed; })
      # Transfer errors between the disk and the backplane (cable, connector), not
      # the platters: only a count that keeps growing matters
      (diskStat 7 "Link (CRC) errors"
        {
          x = 15;
          y = 7;
          w = 5;
          h = 7;
        }
        (smartAttr "UDMA_CRC_Error_Count")
        {
          thresholds = thresholds [
            {
              color = "green";
              from = null;
            }
            {
              color = "orange";
              from = 1;
            }
            {
              color = "red";
              from = 10;
            }
          ];
        }
      )
      # Errors the disk logged itself (failed reads, timeouts, link resets): smartctl -l
      # error shows the details. A few old entries are common, new ones are not.
      (diskStat 10 "Logged errors"
        {
          x = 20;
          y = 7;
          w = 4;
          h = 7;
        }
        (withModel "smartctl_device_error_log_count{instance=\"server\",error_log_type=\"summary\"}")
        {
          thresholds = thresholds [
            {
              color = "green";
              from = null;
            }
            {
              color = "orange";
              from = 1;
            }
          ];
        }
      )
      (panel 8 "timeseries" "Temperature"
        {
          x = 0;
          y = 14;
          w = 12;
          h = 9;
        }
        {
          targets = [
            {
              refId = "A";
              expr = withModel "smartctl_device_temperature{instance=\"server\",temperature_type=\"current\"}";
              legendFormat = diskLegend;
            }
          ];
          fieldConfig.defaults.unit = "celsius";
        }
      )
      # Bad sectors and link errors over time, to spot a disk that starts degrading
      (panel 9 "timeseries" "Error counters"
        {
          x = 12;
          y = 14;
          w = 12;
          h = 9;
        }
        {
          targets = [
            {
              refId = "A";
              expr = withModel "smartctl_device_attribute{instance=\"server\",attribute_value_type=\"raw\",attribute_name=~\"Reallocated_Sector_Ct|Current_Pending_Sector|Offline_Uncorrectable|UDMA_CRC_Error_Count\"}";
              legendFormat = "{{model_name}} · {{device}} · {{attribute_name}}";
            }
          ];
          fieldConfig.defaults = {
            decimals = 0;
            custom.drawStyle = "line";
            custom.lineInterpolation = "stepAfter";
          };
        }
      )
    ];
  };

  # HTTP traffic, as seen by the server's Caddy. Every request crosses one top-level
  # "subroute" handler (the site block): filtering on it counts each request once
  # (the handlers nested inside, forward_auth included, are instrumented too).
  # A request is counted when it ends, with its whole duration: response times leave
  # out the long-lived ones, WebSockets (101, open as long as the page) and ranged
  # reads of media files (206, a video or audiobook streamed as it plays), and the ones
  # the client gave up on (499, e.g. Jellyfin's pending segments when switching videos).
  caddy = metric: filter: "${metric}{instance=\"server\",handler=\"subroute\"${filter}}";
  # assistant.example.com → assistant
  bySite = expr: "label_replace(${expr}, \"site\", \"$1\", \"host\", \"([^.]+)[.].*\")";
  requests = filter: caddy "caddy_http_request_duration_seconds_count" filter;
  latency =
    q: window: by:
    "histogram_quantile(${q}, sum by (le${by}) (rate(${caddy "caddy_http_request_duration_seconds_bucket" ",code!~\"101|206|499\""}[${window}])))";
  httpDashboard = {
    uid = "http";
    title = "HTTP";
    tags = [ "server" ];
    time = {
      from = "now-24h";
      to = "now";
    };
    refresh = "1m";
    schemaVersion = 39;
    panels = [
      # Totals over the selected range
      (panel 1 "stat" "Requests per second"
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
              expr = "sum(rate(${requests ""}[$__range]))";
              instant = true;
            }
          ];
          fieldConfig.defaults = {
            unit = "reqps";
            decimals = 2;
          };
        }
      )
      (panel 2 "stat" "Answered without a server error"
        {
          x = 6;
          y = 0;
          w = 6;
          h = 5;
        }
        {
          description = "Share of the requests not answered with a 5xx";
          targets = [
            {
              refId = "A";
              expr = "sum(increase(${requests ",code!~\"5..\""}[$__range])) / sum(increase(${requests ""}[$__range]))";
              instant = true;
            }
          ];
          fieldConfig.defaults = {
            unit = "percentunit";
            decimals = 2;
            thresholds = {
              mode = "absolute";
              steps = [
                {
                  color = "red";
                  value = null;
                }
                {
                  color = "orange";
                  value = 0.99;
                }
                {
                  color = "green";
                  value = 0.999;
                }
              ];
            };
          };
        }
      )
      (panel 3 "stat" "Median response time"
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
              expr = latency "0.5" "$__range" "";
              instant = true;
            }
          ];
          fieldConfig.defaults.unit = "s";
        }
      )
      (panel 4 "stat" "95th percentile response time"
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
              expr = latency "0.95" "$__range" "";
              instant = true;
            }
          ];
          fieldConfig.defaults.unit = "s";
        }
      )

      # Caddy, per site
      (panel 7 "timeseries" "Requests per second by site"
        {
          x = 0;
          y = 5;
          w = 12;
          h = 9;
        }
        {
          targets = [
            {
              refId = "A";
              expr = bySite "sum by (host) (rate(${requests ""}[$__rate_interval]))";
              legendFormat = "{{site}}";
            }
          ];
          fieldConfig.defaults = {
            unit = "reqps";
            custom = {
              fillOpacity = 20;
              stacking.mode = "normal";
            };
          };
        }
      )
      (panel 8 "timeseries" "Responses by status"
        {
          x = 12;
          y = 5;
          w = 12;
          h = 9;
        }
        {
          targets = [
            {
              refId = "A";
              expr = "sum by (class) (label_replace(rate(${requests ""}[$__rate_interval]), \"class\", \"$1\", \"code\", \"([0-9]).*\"))";
              legendFormat = "{{class}}xx";
            }
          ];
          fieldConfig = {
            defaults = {
              unit = "reqps";
              custom = {
                fillOpacity = 20;
                stacking.mode = "normal";
              };
            };
            overrides =
              lib.mapAttrsToList
                (class: color: {
                  matcher = {
                    id = "byName";
                    options = class;
                  };
                  properties = [
                    {
                      id = "color";
                      value = {
                        mode = "fixed";
                        fixedColor = color;
                      };
                    }
                  ];
                })
                {
                  "1xx" = "purple";
                  "2xx" = "green";
                  "3xx" = "blue";
                  "4xx" = "orange";
                  "5xx" = "red";
                };
          };
        }
      )
      (panel 9 "timeseries" "Median response time by site"
        {
          x = 0;
          y = 14;
          w = 12;
          h = 9;
        }
        {
          targets = [
            {
              refId = "A";
              expr = bySite (latency "0.5" "$__rate_interval" ", host");
              legendFormat = "{{site}}";
            }
          ];
          fieldConfig.defaults = {
            unit = "s";
            custom.scaleDistribution = {
              type = "log";
              log = 10;
            };
          };
        }
      )
      (panel 10 "timeseries" "95th percentile response time by site"
        {
          x = 12;
          y = 14;
          w = 12;
          h = 9;
        }
        {
          targets = [
            {
              refId = "A";
              expr = bySite (latency "0.95" "$__rate_interval" ", host");
              legendFormat = "{{site}}";
            }
          ];
          fieldConfig.defaults = {
            unit = "s";
            custom.scaleDistribution = {
              type = "log";
              log = 10;
            };
          };
        }
      )
      (panel 11 "timeseries" "Server errors (5xx) by site"
        {
          x = 0;
          y = 23;
          w = 12;
          h = 8;
        }
        {
          targets = [
            {
              refId = "A";
              expr = bySite "sum by (host) (rate(${requests ",code=~\"5..\""}[$__rate_interval])) > 0";
              legendFormat = "{{site}}";
            }
          ];
          fieldConfig.defaults.unit = "reqps";
        }
      )
      (panel 12 "timeseries" "Data sent by site"
        {
          x = 12;
          y = 23;
          w = 12;
          h = 8;
        }
        {
          targets = [
            {
              refId = "A";
              expr = bySite "sum by (host) (rate(${caddy "caddy_http_response_size_bytes_sum" ""}[$__rate_interval]))";
              legendFormat = "{{site}}";
            }
          ];
          fieldConfig.defaults = {
            unit = "Bps";
            custom = {
              fillOpacity = 20;
              stacking.mode = "normal";
            };
          };
        }
      )

    ];
  };

  # Restic backups (modules/nixos/backup-client.nix): hours since the last success of
  # each one. A backup that never succeeded (no metric yet, e.g. a new repository)
  # counts as a million hours, so it alerts rather than disappearing.
  backupNames = [
    "srv"
    "local"
  ];
  backupAge = lib.concatStringsSep " or " (
    [
      "max by (backup) ((time() - restic_backup_last_success_timestamp_seconds{instance=\"server\"}) / 3600)"
    ]
    ++ map (
      b: "absent(restic_backup_last_success_timestamp_seconds{instance=\"server\",backup=\"${b}\"}) * 1e6"
    ) backupNames
  );
  # Nightly, so more than a day and a bit means at least one run missed
  backupMaxAgeHours = 26;
  backupFailed = "node_systemd_unit_state{instance=\"server\",name=~\"restic-backups-.+[.]service\",state=\"failed\"}";

  backupsDashboard = {
    uid = "backups";
    title = "Backups";
    tags = [ "server" ];
    time = {
      from = "now-30d";
      to = "now";
    };
    refresh = "5m";
    schemaVersion = 39;
    panels = [
      (panel 1 "stat" "Since the last successful backup"
        {
          x = 0;
          y = 0;
          w = 12;
          h = 6;
        }
        {
          targets = [
            {
              refId = "A";
              expr = backupAge;
              legendFormat = "{{backup}}";
              instant = true;
              range = false;
            }
          ];
          fieldConfig.defaults = {
            unit = "h";
            decimals = 1;
            thresholds = {
              mode = "absolute";
              steps = [
                {
                  color = "green";
                  value = null;
                }
                {
                  color = "red";
                  value = backupMaxAgeHours;
                }
              ];
            };
          };
          options = {
            reduceOptions.calcs = [ "lastNotNull" ];
            textMode = "value_and_name";
            colorMode = "background";
            graphMode = "none";
          };
        }
      )
      (panel 2 "timeseries" "Last run failed (1 = failed)"
        {
          x = 12;
          y = 0;
          w = 12;
          h = 6;
        }
        {
          targets = [
            {
              refId = "A";
              expr = backupFailed;
              legendFormat = "{{name}}";
            }
          ];
          fieldConfig.defaults = {
            min = 0;
            max = 1;
            decimals = 0;
            custom.lineInterpolation = "stepAfter";
          };
        }
      )
    ];
  };

  # A Grafana alert rule on one instant query (PromQL, or LogQL with datasource =
  # "loki"), firing for each series above the threshold once it has lasted `for`.
  # Events (an OOM kill, a new log line) count over a window and fire at once.
  alertRule =
    {
      uid,
      title,
      expr,
      threshold,
      noData,
      summary,
      datasource ? "prometheus",
      for ? "15m",
    }:
    {
      inherit uid title;
      condition = "B";
      data = [
        {
          refId = "A";
          relativeTimeRange = {
            from = 600;
            to = 0;
          };
          datasourceUid = datasource;
          model = {
            refId = "A";
            inherit expr;
          }
          // (if datasource == "loki" then { queryType = "instant"; } else { instant = true; });
        }
        {
          refId = "B";
          datasourceUid = "__expr__";
          model = {
            refId = "B";
            type = "threshold";
            expression = "A";
            conditions = [
              {
                evaluator = {
                  type = "gt";
                  params = [ threshold ];
                };
              }
            ];
          };
        }
      ];
      noDataState = noData;
      execErrState = "Error";
      inherit for;
      annotations.summary = summary;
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
      (scrape "caddy" ports.caddy { })
      (scrape "loki" ports.loki { })
      (scrape "smartctl" ports.smartctl {
        # bus_0_megaraid_2 → raid-2 (the disk's number on the PERC)
        metric_relabel_configs = [
          {
            source_labels = [ "device" ];
            regex = "bus_0_megaraid_([0-9]+)";
            target_label = "device";
            replacement = "raid-$1";
          }
          {
            source_labels = [ "device" ];
            regex = "ata-.*";
            target_label = "device";
            replacement = "ssd";
          }
        ];
      })
    ];

    exporters.node = {
      enable = true;
      listenAddress = "127.0.0.1";
      port = ports.node;
      enabledCollectors = [ "systemd" ];
      # Written by the backup units (modules/nixos/backup-client.nix)
      extraFlags = [ "--collector.textfile.directory=/var/lib/prometheus-node-exporter-textfile" ];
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
            # Number of entries in the event log, for the alert on new ones
            "sel"
          ];
        };
      };
    };
  };

  # SMART data changes slowly: smartctl runs at most once a minute per disk, whatever
  # the scrape interval
  services.prometheus.exporters.smartctl = {
    enable = true;
    listenAddress = "127.0.0.1";
    port = ports.smartctl;
    devices = smartDevices;
  };

  # smartctl talks to the PERC through /dev/megaraid_sas_ioctl_node, a character
  # device the driver registers without creating it: smartctl looks its major number
  # up in /proc/devices and mknods it, which the sandboxed exporter cannot do (and the
  # node would be root-only). Create it at start, as root, readable by the exporter's
  # group; the ioctl itself also needs CAP_SYS_ADMIN, which the module grants.
  # The "+" only lifts the sandbox namespaces: the device cgroup still applies to the
  # whole unit, hence "m" (mknod) next to "rw". Harmless for the exporter itself, which
  # has no CAP_MKNOD.
  systemd.services.prometheus-smartctl-exporter.serviceConfig = {
    ExecStartPre = [
      "+${pkgs.writeShellScript "megaraid-ioctl-node" ''
        set -eu
        node=/dev/megaraid_sas_ioctl_node
        major=$(${lib.getExe pkgs.gawk} '$2 == "megaraid_sas_ioctl" { print $1 }' /proc/devices)
        [ -n "$major" ] || { echo "megaraid_sas_ioctl not registered" >&2; exit 1; }
        [ -c "$node" ] || ${pkgs.coreutils}/bin/mknod "$node" c "$major" 0
        ${pkgs.coreutils}/bin/chgrp smartctl-exporter-access "$node"
        ${pkgs.coreutils}/bin/chmod 0660 "$node"
      ''}"
    ];
    DeviceAllow = lib.mkOverride 50 [
      "char-megaraid_sas_ioctl rwm"
      # The SSD, a plain SATA disk (the module's default, replaced above)
      "block-sd rw"
    ];
    # smartctl reads /proc/devices to find the PERC's node
    ProcSubset = lib.mkForce "all";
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
      # Docker 29 keeps its containers in containerd, which cAdvisor's Docker factory
      # reads directly: point it at the containerd dockerd runs itself (the default,
      # /run/containerd, is a system containerd this host doesn't have). Without it the
      # factory fails to register and only the root cgroup is exported.
      "--containerd=/run/docker/containerd/containerd.sock"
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
  # Authelia's SMTP password, a second copy readable by Grafana
  sops.secrets."grafana/smtp_password" = {
    key = "authelia/smtp_password";
    owner = "grafana";
    restartUnits = [ "grafana.service" ];
  };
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
      # Tracker metrics cost one request per torrent (~550) every scrape: the scrape
      # then overran its 10 s timeout (gaps in Grafana) and kept the Web API busy
      ENABLE_TRACKER = "false";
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
        # A socket, not 127.0.0.1: the host-network apps exposed without Authelia
        # (Jellyfin, Audiobookshelf, Home Assistant) share that loopback, one compromised
        # could send Remote-User itself. Only the Caddy container mounts /run/grafana.
        protocol = "socket";
        socket = "/run/grafana/grafana.sock";
        domain = "grafana.${vars.domain}";
        root_url = "https://grafana.${vars.domain}/";
      };

      # Authelia already authenticated the user: Caddy's forward_auth sets Remote-User
      # (and strips any copy sent by the client). Only Caddy reaches the socket, so no IP
      # whitelist (a socket peer has no address, a whitelist would refuse it).
      "auth.proxy" = {
        enabled = true;
        header_name = "Remote-User";
        header_property = "username";
        headers = "Name:Remote-Name Email:Remote-Email";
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

      # Alerts, through the Gmail account Authelia sends from (implicit TLS on 465)
      smtp = {
        enabled = true;
        host = "smtp.gmail.com:465";
        user = vars.smtp.username;
        password = "$__file{${config.sops.secrets."grafana/smtp_password".path}}";
        from_address = vars.smtp.username;
        from_name = "Grafana (server)";
      };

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
      alerting = {
        contactPoints.settings = {
          apiVersion = 1;
          contactPoints = [
            {
              orgId = 1;
              name = "email";
              receivers = [
                {
                  uid = "email";
                  type = "email";
                  # The Gmail account the alerts are sent from, not the Authelia user's address
                  settings.addresses = vars.smtp.username;
                }
              ];
            }
          ];
        };
        # Every alert to that address; reminded twice a day while it lasts
        policies.settings = {
          apiVersion = 1;
          policies = [
            {
              orgId = 1;
              receiver = "email";
              group_by = [
                "grafana_folder"
                "alertname"
              ];
              repeat_interval = "12h";
            }
          ];
        };
        rules.settings = {
          apiVersion = 1;
          groups = [
            {
              orgId = 1;
              name = "backups";
              folder = "Server";
              interval = "5m";
              rules = [
                (alertRule {
                  uid = "backup-late";
                  title = "Backup late";
                  expr = backupAge;
                  threshold = backupMaxAgeHours;
                  noData = "Alerting";
                  summary = "No successful {{ $labels.backup }} backup for {{ humanize $values.A.Value }} h (restic-backups-{{ $labels.backup }}.service)";
                })
                (alertRule {
                  uid = "backup-failed";
                  title = "Backup failed";
                  expr = backupFailed;
                  threshold = 0;
                  noData = "OK";
                  summary = "{{ $labels.name }} failed: journalctl -u {{ $labels.name }}";
                })
              ];
            }
            {
              orgId = 1;
              name = "system";
              folder = "Server";
              interval = "1m";
              rules = [
                # The backups have their own rule above
                (alertRule {
                  uid = "unit-failed";
                  title = "Unit failed";
                  expr = ''max by (name) (node_systemd_unit_state{instance="server",state="failed",name!~"restic-backups-.+[.]service"})'';
                  threshold = 0;
                  noData = "OK";
                  for = "5m";
                  summary = "{{ $labels.name }} failed: journalctl -u {{ $labels.name }}";
                })
                # A restart keeps the container's cgroup, hence its series: the start
                # time changing three times in half an hour is a loop
                (alertRule {
                  uid = "container-restarting";
                  title = "Container restarting";
                  expr = ''max by (container) (changes(container_start_time_seconds{instance="server",container!=""}[30m]))'';
                  threshold = 2;
                  noData = "OK";
                  for = "0s";
                  summary = "{{ $labels.container }} restarted {{ $values.A.Value }} times in 30 min: Logs dashboard, container {{ $labels.container }}";
                })
                # The RAID holds the media library and runs around 90 %. Bind mounts of
                # the same filesystems left out.
                (alertRule {
                  uid = "filesystem-full";
                  title = "Filesystem almost full";
                  expr =
                    let
                      fs = ''instance="server",fstype=~"ext4|xfs|btrfs|vfat",mountpoint!~"/nix/store|/srv/media"'';
                    in
                    "max by (mountpoint) (100 * (1 - node_filesystem_avail_bytes{${fs}} / node_filesystem_size_bytes{${fs}}))";
                  threshold = 95;
                  noData = "OK";
                  summary = "{{ $labels.mountpoint }} is {{ humanize $values.A.Value }} % full";
                })
                (alertRule {
                  uid = "smart-failed";
                  title = "SMART check failed";
                  expr = ''1 - smartctl_device_smart_status{instance="server"}'';
                  threshold = 0;
                  noData = "OK";
                  for = "5m";
                  summary = "Disk {{ $labels.device }} fails its SMART self-assessment: replace it (Disks dashboard)";
                })
                (alertRule {
                  uid = "disk-errors";
                  title = "Disk errors";
                  expr = ''max by (device) (increase(smartctl_device_error_log_count{instance="server"}[6h]))'';
                  threshold = 0;
                  noData = "OK";
                  for = "0s";
                  summary = "Disk {{ $labels.device }} logged {{ humanize $values.A.Value }} new errors (Disks dashboard)";
                })
                # 1 = warning, 2 = critical. Presence and cable sensors left out: two
                # "Presence" sensors read critical for empty slots.
                (alertRule {
                  uid = "hardware-sensor";
                  title = "Hardware sensor out of range";
                  expr = ''max by (name, type) (ipmi_sensor_state{instance="server",type!~"Entity Presence|Cable/Interconnect"}) or max by (name) ({__name__=~"ipmi_(temperature|fan_speed|voltage|current|power)_state",instance="server"})'';
                  threshold = 0;
                  noData = "OK";
                  for = "5m";
                  summary = "{{ $labels.name }} {{ $labels.type }}: {{ if eq $values.A.Value 2.0 }}critical{{ else }}warning{{ end }} (iDRAC)";
                })
                # The iDRAC's event log (SEL): PSU, fans, memory (ECC), PERC, chassis
                (alertRule {
                  uid = "idrac-event";
                  title = "iDRAC event";
                  expr = ''delta(ipmi_sel_entries_count{instance="server"}[1h])'';
                  threshold = 0;
                  noData = "OK";
                  for = "0s";
                  summary = "{{ humanize $values.A.Value }} new entries in the iDRAC's event log: ipmi-sel, or the iDRAC's web UI";
                })
                (alertRule {
                  uid = "oom-kill";
                  title = "Out of memory";
                  expr = ''increase(node_vmstat_oom_kill{instance="server"}[1h])'';
                  threshold = 0;
                  noData = "OK";
                  for = "0s";
                  summary = "{{ humanize $values.A.Value }} processes killed for lack of memory in the last hour: journalctl -k -g oom";
                })
                # Patterns rather than every kernel error: each boot logs a few
                # harmless ones (ACPI's IPMI region, wdat_wdt, the USB Wi-Fi adapter's first probes)
                (alertRule {
                  uid = "kernel-errors";
                  title = "Kernel errors";
                  datasource = "loki";
                  expr = ''sum by (host) (count_over_time({host="server", unit="kernel"} |~ `(?i)(i/o error|medium error|critical medium|ext4-fs error|journal has aborted|remounting filesystem read-only|machine check|hardware error|edac.*error|soft lockup|hard lockup|blocked for more than|megaraid_sas.*(fault state|resetting|not operational|kill)|ata[0-9.]+: (exception|failed command|hard resetting)|segfault)` [1h]))'';
                  threshold = 0;
                  noData = "OK";
                  for = "0s";
                  summary = "{{ humanize $values.A.Value }} kernel errors in the last hour (disk, memory, filesystem, lockup): Logs dashboard, unit kernel";
                })
              ];
            }
          ];
        };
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

  # Kept across restarts: the Caddy container bind-mounts the directory, a new one would
  # leave it looking at the deleted old one
  systemd.services.grafana.serviceConfig.RuntimeDirectoryPreserve = "yes";
  systemd.tmpfiles.rules = [ "d /run/grafana 0755 grafana grafana -" ];

  systemd.services.grafana.serviceConfig.ExecStartPre = [
    (pkgs.writeShellScript "grafana-secret-key" ''
      key=${config.services.grafana.dataDir}/secret_key
      if [ ! -s "$key" ]; then
        umask 077
        ${lib.getExe pkgs.openssl} rand -hex 32 > "$key"
      fi
    '')
    # The directory outlives Grafana: a socket left by a crash would fail the next bind
    "${pkgs.coreutils}/bin/rm -f /run/grafana/grafana.sock"
  ];
}
