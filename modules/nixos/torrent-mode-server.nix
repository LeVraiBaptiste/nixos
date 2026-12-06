# Torrent profiles (pause / slow / limited / full) for the whole qBittorrent instance.
# `torrent-mode <profile|status>` on the server; the workstations call it over SSH from
# their GNOME quick settings (modules/nixos/torrent-mode-gnome.nix) as the torrent-mode
# user, whose keys can only run this script.
{ pkgs, vars, ... }:
let
  inherit (vars.torrentMode) limits;

  torrentMode = pkgs.writeShellApplication {
    name = "torrent-mode";
    runtimeInputs = [
      pkgs.docker
      pkgs.jq
    ];
    text = ''
      # Called from inside gluetun's network namespace so LocalHostAuth=false skips the login
      api() {
        if [ $# -gt 1 ]; then
          docker exec homelab-gluetun-1 wget -qO- --post-data "$2" \
            "http://127.0.0.1:${toString vars.services.qbittorrent.port}/api/v2/$1"
        else
          docker exec homelab-gluetun-1 wget -qO- \
            "http://127.0.0.1:${toString vars.services.qbittorrent.port}/api/v2/$1"
        fi
      }

      # Profile from the torrent states and the global limits (transfer/info in $1)
      profile() {
        # pause: every torrent is stopped (errored ones cannot be started anyway)
        if api torrents/info | jq -e 'length > 0 and all(.[]; .state | test("^(stopped|paused|error|missingFiles)"))' >/dev/null; then
          echo pause
          return
        fi
        # The alternative limits (turtle in the WebUI) override the global ones
        if [ "$(api transfer/speedLimitsMode)" = 1 ]; then
          echo custom
          return
        fi
        case "$(jq -r '"\(.dl_rate_limit) \(.up_rate_limit)"' <<<"$1")" in
          "0 0") echo full ;;
          "${toString limits.slow} ${toString limits.slow}") echo slow ;;
          "${toString limits.limited} ${toString limits.limited}") echo limited ;;
          *) echo custom ;;
        esac
      }

      apply() {
        api transfer/setDownloadLimit "limit=$1"
        api transfer/setUploadLimit "limit=$1"
        if [ "$(api transfer/speedLimitsMode)" = 1 ]; then
          api transfer/toggleSpeedLimitsMode ""
        fi
        api torrents/start hashes=all
      }

      # Over SSH, the forced command gets the requested profile in SSH_ORIGINAL_COMMAND
      # (never word-split nor evaluated: only the exact words below are accepted)
      cmd="''${1:-''${SSH_ORIGINAL_COMMAND:-status}}"
      case "$cmd" in
        status) ;;
        pause) api torrents/stop hashes=all ;;
        slow) apply ${toString limits.slow} ;;
        limited) apply ${toString limits.limited} ;;
        full) apply 0 ;;
        *)
          echo "usage: torrent-mode [status|pause|slow|limited|full]" >&2
          exit 2
          ;;
      esac

      # Prints "<profile> <download> <upload>", current speeds in bytes/s. A new profile is
      # printed as requested: the torrent states only refresh a moment later.
      info=$(api transfer/info)
      if [ "$cmd" = status ]; then
        mode=$(profile "$info")
      else
        mode=$cmd
      fi
      echo "$mode $(jq -r '"\(.dl_info_speed) \(.up_info_speed)"' <<<"$info")"
    '';
  };
in
{
  environment.systemPackages = [ torrentMode ];

  # Only reachable from each workstation's Nebula IP (bound to its certificate)
  users.users.torrent-mode = {
    isSystemUser = true;
    group = "torrent-mode";
    extraGroups = [ "docker" ];
    shell = pkgs.bash;
    openssh.authorizedKeys.keys = builtins.attrValues (
      builtins.mapAttrs (
        host: key:
        ''restrict,from="${vars.nebula.hosts.${host}.ip}",command="${torrentMode}/bin/torrent-mode" ${key}''
      ) vars.torrentMode.keys
    );
  };
  users.groups.torrent-mode = { };
}
