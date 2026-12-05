# Quick settings tile (top right) to switch the server's torrent profile:
# pause / slow / limited / full (modules/nixos/torrent-mode-server.nix).
# Needs ~/.ssh/torrent-mode on this host, its public key in vars.torrentMode.keys,
# and the extension enabled once (GNOME keeps the enabled list per user):
#   gnome-extensions enable torrent-mode@levraibaptiste.github.io
{ pkgs, vars, ... }:
let
  uuid = "torrent-mode@levraibaptiste.github.io";
  src = ../../config/gnome-torrent-mode;

  extension = pkgs.runCommand "gnome-shell-extension-torrent-mode" { } ''
    dir=$out/share/gnome-shell/extensions/${uuid}
    mkdir -p $dir
    cp ${src}/metadata.json $dir/
    substitute ${src}/extension.js $dir/extension.js \
      --subst-var-by ssh ${pkgs.openssh}/bin/ssh \
      --subst-var-by target torrent-mode@${vars.nebula.hosts.server.ip} \
      --subst-var-by slow ${toString vars.torrentMode.limits.slow} \
      --subst-var-by limited ${toString vars.torrentMode.limits.limited}
  '';
in
{
  environment.systemPackages = [ extension ];
}
