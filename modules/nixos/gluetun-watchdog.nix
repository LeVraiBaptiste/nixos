# Repairs the VPN torrent stack when gluetun silently loses its forwarded port (port file
# back to 0, unreachable peers, upload stuck around 100 KB/s), or when a gluetun restart
# leaves the containers sharing its network namespace detached (up but unreachable).
{ pkgs, vars, ... }:
let
  # Containers with network_mode "service:gluetun" in config/server/docker-compose.yml
  dependents = [
    "qbittorrent"
    "prowlarr"
    "flaresolverr"
  ];

  watchdog = pkgs.writeShellApplication {
    name = "gluetun-watchdog";
    runtimeInputs = [
      pkgs.docker
      pkgs.jq
      pkgs.coreutils
      pkgs.gawk
      pkgs.gnugrep
    ];
    text = ''
      gluetun=homelab-gluetun-1
      dependents=(${toString (map (s: "homelab-${s}-1") dependents)})
      # Leave time to connect and forward a port (or for qBittorrent to start) after a restart
      grace=180

      running() {
        [ "$(docker inspect -f '{{.State.Running}}' "$1" 2>/dev/null)" = true ]
      }

      uptime_of() {
        echo $(($(date +%s) - $(date -d "$(docker inspect -f '{{.State.StartedAt}}' "$1")" +%s)))
      }

      # Run from inside gluetun's namespace: the same one qBittorrent should be in
      qbit() {
        local endpoint=$1
        shift
        docker exec "$gluetun" wget -qO- -T 5 "$@" \
          "http://127.0.0.1:${toString vars.services.qbittorrent.port}/api/v2/app/$endpoint" 2>/dev/null
      }

      push_port() {
        for _ in $(seq 30); do
          if qbit setPreferences --post-data "json={\"listen_port\":$1}" >/dev/null; then
            echo "qBittorrent now listens on the forwarded port $1"
            return 0
          fi
          sleep 2
        done
        echo "could not push port $1 to qBittorrent" >&2
        return 1
      }

      # Not started yet, or stopped on purpose: docker-compose.service owns that
      if ! running "$gluetun" || ! running homelab-qbittorrent-1; then
        exit 0
      fi
      if [ "$(uptime_of "$gluetun")" -lt "$grace" ] || [ "$(uptime_of homelab-qbittorrent-1)" -lt "$grace" ]; then
        exit 0
      fi

      port=$(docker exec "$gluetun" cat /tmp/gluetun/forwarded_port 2>/dev/null || echo 0)
      if ! [[ "$port" =~ ^[0-9]+$ ]] || [ "$port" -eq 0 ]; then
        # gluetun's port forwarding loop gave up: a restart asks ProtonVPN for a new port, and
        # its up command pushes it to qBittorrent. The dependents must follow it, or they stay
        # in the old namespace.
        echo "no forwarded port, restarting gluetun and ''${dependents[*]}"
        docker restart "$gluetun" >/dev/null
        docker restart "''${dependents[@]}" >/dev/null
        exit 0
      fi

      if ! prefs=$(qbit preferences); then
        # gluetun was restarted alone (manually, or by docker after a crash)
        echo "qBittorrent unreachable from gluetun, restarting ''${dependents[*]}"
        docker restart "''${dependents[@]}" >/dev/null
        push_port "$port"
        exit $?
      fi

      listen=$(jq -r .listen_port <<<"$prefs")
      if [ "$listen" != "$port" ]; then
        echo "qBittorrent listens on $listen instead of the forwarded port $port"
        push_port "$port"
        exit $?
      fi

      # Right port, but not bound on the tunnel: qBittorrent keeps its other sockets
      # when this one fails ("Address in use" on a port change), so it stays firewalled
      # and its outgoing traffic is dropped by gluetun's firewall. Changing the port and
      # back makes it rebind.
      tun_ip=$(docker exec "$gluetun" ip -4 -o addr show tun0 | awk '{split($4, a, "/"); print a[1]}')
      if [ -n "$tun_ip" ] &&
        ! docker exec homelab-qbittorrent-1 netstat -tln | grep -q " $tun_ip:$port "; then
        echo "qBittorrent is not listening on the tunnel ($tun_ip:$port), rebinding"
        qbit setPreferences --post-data 'json={"listen_port":0}' >/dev/null
        sleep 5
        push_port "$port"
      fi
    '';
  };
in
{
  environment.systemPackages = [ watchdog ];

  systemd.services.gluetun-watchdog = {
    description = "Repair gluetun port forwarding and its dependent containers";
    after = [ "docker-compose.service" ];
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${watchdog}/bin/gluetun-watchdog";
    };
  };

  systemd.timers.gluetun-watchdog = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "10min";
      OnUnitActiveSec = "5min";
    };
  };
}
