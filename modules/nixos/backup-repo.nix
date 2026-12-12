# Backup repository on remote: a restic REST server, reachable over Nebula only.
# The server pushes its state there every night (modules/nixos/backup-client.nix), the
# desktop prunes it every week (modules/nixos/backup-prune.nix). See docs/backups.md.
#
# remote is internet-facing, so it only ever holds ciphertext: restic encrypts on the
# client side, the password stays in secrets/server.yaml.
{ vars, ... }:
let
  b = vars.backup;
in
{
  services.restic.server = {
    enable = true;
    # Nebula address only (the module's socket is FreeBind: it does not wait for the interface)
    listenAddress = "${vars.nebula.hosts.remote.ip}:${toString b.port}";
    # Snapshots can be added, never deleted or rewritten: a compromised server cannot take
    # its backups down with it. Deleting goes through SFTP, from the desktop only (below).
    appendOnly = true;
    # Access control is Nebula's firewall, by certificate group (the server only)
    extraFlags = [ "--no-auth" ];
  };

  homelab.nebula.inbound = [
    {
      inherit (b) port;
      proto = "tcp";
      group = "server";
    }
    # SFTP for the desktop's prune, restricted by the key below
    {
      port = 22;
      proto = "tcp";
      group = "workstation";
    }
  ];

  # The desktop prunes as the repository owner (rest-server runs as restic), SFTP only
  users.users.restic.openssh.authorizedKeys.keys = [
    ''restrict,from="${vars.nebula.hosts.desktop.ip}" ${b.pruneKey}''
  ];
  services.openssh.extraConfig = ''
    Match User restic
      ForceCommand internal-sftp
      AllowTcpForwarding no
      X11Forwarding no
  '';
}
