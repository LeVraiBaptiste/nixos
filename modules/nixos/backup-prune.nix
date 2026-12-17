# Weekly cleanup of the server's backups on remote (modules/nixos/backup-repo.nix).
# The server can only append to its repository; the desktop holds the right to delete,
# over SFTP as remote's restic user. See docs/backups.md.
#
# `restic-server` is also the way in by hand: `restic-server snapshots`, `restic-server
# restore latest --target /tmp/restore --include /srv/hass`.
{ pkgs, vars, ... }:
let
  remoteIp = vars.nebula.hosts.remote.ip;
  knownHosts = pkgs.writeText "remote-known-hosts" "${remoteIp} ${vars.edgeCerts.remoteHostKey}\n";
  # Created with: ssh-keygen -t ed25519 -N "" -C restic-prune@desktop -f ~/.ssh/restic-prune
  key = "$HOME/.ssh/restic-prune";
  # The password is read from the secrets of the deployed configuration (the copy in the
  # store, encrypted), with the personal age key in ~/.config/sops/age/keys.txt
  secrets = ../../secrets/server.yaml;

  restic-server = pkgs.writeShellApplication {
    name = "restic-server";
    runtimeInputs = [
      pkgs.restic
      pkgs.sops
      pkgs.openssh
    ];
    text = ''
      export RESTIC_REPOSITORY="sftp:restic@${remoteIp}:/var/lib/restic/server"
      exec restic \
        -o sftp.command="ssh -i ${key} -o IdentitiesOnly=yes -o BatchMode=yes -o StrictHostKeyChecking=yes -o UserKnownHostsFile=${knownHosts} restic@${remoteIp} -s sftp" \
        --password-command "sops -d --extract '[\"restic\"][\"password\"]' ${secrets}" \
        "$@"
    '';
  };

  # forget keeps snapshots by the time they claim, which the server sets (--time): a
  # compromised server could push snapshots dated in the future, or backdated into each
  # past week and month, and have this prune delete the real ones. Every snapshot that
  # appeared since the last run must be dated between that run and now, else nothing is
  # deleted and the unit fails. The state is the list checked last time; the first run
  # trusts what is there (only the future check applies).
  guard = pkgs.writeShellApplication {
    name = "restic-prune-guard";
    runtimeInputs = [
      restic-server
      pkgs.jq
      pkgs.coreutils
    ];
    text = ''
      state="$STATE_DIRECTORY/checked"
      now=$(date +%s)
      # Clock skew; backward, also a backup still running during the last check (its
      # snapshot carries its start time)
      ahead=3600
      behind=21600

      snapshots=$(restic-server snapshots --json | jq -r '.[] | "\(.id) \(.time)"')

      [ -f "$state" ] || echo 0 > "$state"
      last=$(head -n1 "$state")
      bad=0
      while read -r id time; do
        [ -n "$id" ] || continue
        grep -qxF "$id" <(tail -n +2 "$state") && continue
        t=$(date -d "$time" +%s)
        if [ "$t" -gt $((now + ahead)) ] || [ "$t" -lt $((last - behind)) ]; then
          echo "Suspicious snapshot $id dated $time (last check $(date -d "@$last" -Is))"
          bad=1
        fi
      done <<<"$snapshots"

      if [ "$bad" -ne 0 ]; then
        echo "Refusing to prune: check with 'restic-server snapshots', remove the bad ones by hand"
        exit 2
      fi
      { echo "$now"; cut -d' ' -f1 <<<"$snapshots"; } > "$state"
    '';
  };
in
{
  environment.systemPackages = [ restic-server ];

  systemd.services.restic-prune-server = {
    description = "Prune the server's backups on remote";
    after = [
      "network-online.target"
      "nebula@homelab.service"
    ];
    wants = [ "network-online.target" ];
    serviceConfig = {
      Type = "oneshot";
      User = "bat";
      StateDirectory = "restic-prune-server";
    };
    script = ''
      ${guard}/bin/restic-prune-guard
      ${restic-server}/bin/restic-server forget --prune \
        --keep-daily 7 --keep-weekly 4 --keep-monthly 6
      # Also reads back a tenth of the data, to catch corruption on remote's disk
      ${restic-server}/bin/restic-server check --read-data-subset 10%
    '';
  };

  systemd.timers.restic-prune-server = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      # Away from the server's nightly backup, which would hold the lock
      OnCalendar = "Sun 14:00";
      Persistent = true;
    };
  };
}
