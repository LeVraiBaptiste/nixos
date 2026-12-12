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
    };
    script = ''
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
